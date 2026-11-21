import Foundation

public enum InsertionOutcome: String, Codable, Equatable, Sendable {
    case pasted, notLanded

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        switch try container.decode(String.self) {
        case "pasted", "accessibility", "clipboard", "Direct Insert", "Clipboard Fallback":
            self = .pasted
        case "notLanded", "copied", "Copied to Clipboard":
            self = .notLanded
        default:
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown insertion outcome")
        }
    }
}

public struct TranscriptEntry: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let text: String
    public let createdAt: Date
    public let duration: TimeInterval
    public let outcome: InsertionOutcome
    public let insertionTargetName: String?
    public let insertionTargetBundleIdentifier: String?
    public let modelName: String

    private enum CodingKeys: String, CodingKey {
        case id, text, createdAt, duration, insertionTargetName, insertionTargetBundleIdentifier, modelName
        case outcome = "insertionMethod"
    }

    public init(
        id: UUID,
        text: String,
        createdAt: Date,
        duration: TimeInterval,
        outcome: InsertionOutcome,
        insertionTargetName: String?,
        insertionTargetBundleIdentifier: String?,
        modelName: String
    ) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
        self.duration = duration
        self.outcome = outcome
        self.insertionTargetName = insertionTargetName
        self.insertionTargetBundleIdentifier = insertionTargetBundleIdentifier
        self.modelName = modelName
    }
}

public struct DailyTotal: Codable, Equatable {
    public var words: Int
    public var seconds: Double
    public var dictations: Int

    public init(words: Int, seconds: Double, dictations: Int) {
        self.words = words
        self.seconds = seconds
        self.dictations = dictations
    }
}

public enum HistoryRetention: String, CaseIterable {
    case forever, threeMonths, oneMonth, never

    public var title: String {
        switch self {
        case .forever: "Forever"
        case .threeMonths: "3 months"
        case .oneMonth: "1 month"
        case .never: "Never"
        }
    }

    public func cutoff(from now: Date) -> Date? {
        switch self {
        case .forever: nil
        case .threeMonths: Calendar.current.date(byAdding: .month, value: -3, to: now)
        case .oneMonth: Calendar.current.date(byAdding: .month, value: -1, to: now)
        case .never: .distantFuture
        }
    }
}

public final class Library {
    private let directory: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let fileManager = FileManager.default
    private let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
    private var historyURL: URL { directory.appendingPathComponent("history.jsonl") }
    private var totalsURL: URL { directory.appendingPathComponent("daily-totals.json") }

    public var recordingsDirectory: URL { directory.appendingPathComponent("Recordings", isDirectory: true) }

    public init(directory: URL) {
        self.directory = directory
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public private(set) var cleanupFailed = false
    public private(set) var totalsFailed = false
    public var appendFailed: Bool { !pendingText.isEmpty }
    private var loadedWithBounds: Bool?
    private var pendingText: [TranscriptEntry] = []
    private var bufferedTotals: [String: DailyTotal] = [:]
    private var lastTotals: [String: DailyTotal] = [:]
    private var legacyURL: URL { directory.appendingPathComponent("history.json") }
    private var archiveURL: URL { directory.appendingPathComponent("history-migrated.json") }
    private var retryURL: URL { directory.appendingPathComponent("daily-totals-retry.json") }

    private struct TotalsRetry: Codable {
        var pending: [String: DailyTotal] = [:]
        var commit: [String: DailyTotal]?
    }

    public func load(retention: HistoryRetention = .forever, limit: Int? = nil, now: Date = Date()) -> [TranscriptEntry] {
        loadedWithBounds = nil
        var entries: [TranscriptEntry] = []
        prune(&entries, retention: retention, limit: limit, now: now)
        return entries
    }

    public func prune(_ entries: inout [TranscriptEntry], retention: HistoryRetention,
                      limit: Int? = nil, now: Date = Date()) {
        let cutoff = retention.cutoff(from: now)
        func keep(_ entry: TranscriptEntry) -> Bool {
            retention != .never && (cutoff.map { entry.createdAt >= $0 } ?? true)
        }
        pendingText.removeAll { !keep($0) }
        let bounded = cutoff != nil || limit != nil
        if loadedWithBounds == nil || cleanupFailed || totalsFailed || retention == .never || (bounded && loadedWithBounds == false) {
            let (clean, canAppend) = reconcile(&entries, clearing: retention == .never, cleanArchive: bounded,
                                               limit: limit, keep: keep)
            cleanupFailed = !clean
            if retention == .never && !remove(recordingsDirectory) { cleanupFailed = true }
            loadedWithBounds = bounded
            guard canAppend else { return }
        } else {
            let totalsSaved = saveTotals(seeding: { [] })
            if entries.count > (limit ?? Int.max) || entries.last.map({ !keep($0) }) == true {
                entries = Array(entries.lazy.filter(keep).prefix(limit ?? Int.max))
                cleanupFailed = !writeEntries(entries)
            }
            guard !cleanupFailed, totalsSaved || !lastTotals.isEmpty else { return }
        }
        while let entry = pendingText.first {
            let index = entries.firstIndex { $0.createdAt <= entry.createdAt } ?? entries.endIndex
            if let limit, entries.count == limit {
                if index < limit {
                    var kept = Array(entries.dropLast())
                    kept.insert(entry, at: index)
                    guard writeEntries(kept) else { return }
                    entries = kept
                }
            } else {
                guard appendLine(entry) else { return }
                entries.insert(entry, at: index)
            }
            pendingText.removeFirst()
        }
    }

    private func reconcile(_ entries: inout [TranscriptEntry], clearing: Bool, cleanArchive: Bool, limit: Int?,
                           keep: (TranscriptEntry) -> Bool) -> (clean: Bool, canAppend: Bool) {
        var malformed = false
        func readCanonical() throws -> [TranscriptEntry]? {
            guard let data = try dataIfPresent(historyURL) else { return nil }
            let lines = data.split(separator: 0x0A)
            let rows = lines.reversed().compactMap { try? decoder.decode(TranscriptEntry.self, from: $0) }
            malformed = rows.count != lines.count
            return rows.sorted { $0.createdAt > $1.createdAt }
        }
        var canonicalReady = false
        do {
            let canonical = clearing ? nil : try readCanonical()
            entries = Array((canonical ?? []).lazy.filter(keep).prefix(limit ?? Int.max))
            canonicalReady = canonical?.count == entries.count && !(cleanArchive && malformed)
            let legacy = try dataIfPresent(legacyURL).map { try decoder.decode([TranscriptEntry].self, from: $0) }
            let archive = try (!clearing && cleanArchive ? dataIfPresent(archiveURL) : nil)
                .map { try decoder.decode([TranscriptEntry].self, from: $0) }
            let totalsSaved = saveTotals { [self] in
                let current = try (clearing ? readCanonical() : canonical) ?? []
                let archived = try archive ?? dataIfPresent(archiveURL)
                    .map { try decoder.decode([TranscriptEntry].self, from: $0) }
                var ids: Set<UUID> = []
                return (current + (legacy ?? []) + (archived ?? [])).filter { ids.insert($0.id).inserted }
            }
            if clearing {
                return (totalsSaved && remove(archiveURL) && remove(legacyURL) && remove(historyURL), false)
            }
            let source = canonical ?? legacy?.sorted { $0.createdAt > $1.createdAt } ?? []
            let kept = Array(source.lazy.filter(keep).prefix(limit ?? Int.max))
            entries = kept
            guard !(cleanArchive && malformed) else { return (false, false) }
            if (canonical == nil && legacy != nil) || kept.count != source.count {
                guard totalsSaved, writeEntries(kept) else { return (false, false) }
            }
            let canAppend = totalsSaved || !lastTotals.isEmpty
            if (canonical != nil && legacy != nil) || archive != nil {
                let rows = Set(source)
                // A unique in-range row may be unmigrated or intentionally deleted. Keep the source for recovery.
                if ((legacy ?? []) + (archive ?? [])).contains(where: { row in
                    keep(row) && !rows.contains(row) && !(limit == kept.count && (kept.last.map { row.createdAt < $0.createdAt } ?? false))
                }) {
                    return (false, canAppend)
                }
            }
            let clean = (archive == nil || (totalsSaved && remove(archiveURL)))
                && (legacy == nil || (totalsSaved && remove(legacyURL)))
            return (clean, canAppend)
        } catch {
            let totalsSaved = saveTotals(seeding: nil)
            return (false, canonicalReady && totalsSaved)
        }
    }

    @discardableResult
    public func clearHistory(includingRecordings: Bool = false) -> Bool {
        pendingText.removeAll()
        var entries: [TranscriptEntry] = []
        let (textRemoved, _) = reconcile(&entries, clearing: true, cleanArchive: true, limit: nil, keep: { _ in false })
        loadedWithBounds = nil
        let audioRemoved = !includingRecordings || remove(recordingsDirectory)
        cleanupFailed = !textRemoved || !audioRemoved
        return !cleanupFailed
    }

    private func remove(_ url: URL) -> Bool {
        do { try fileManager.removeItem(at: url); return true }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return true }
        catch { return false }
    }

    public func append(
        _ entry: TranscriptEntry, to entries: inout [TranscriptEntry],
        retention: HistoryRetention = .forever, limit: Int? = nil, now: Date = Date()
    ) {
        if retention != .never { pendingText.append(entry) }
        add(entry, to: &bufferedTotals)
        prune(&entries, retention: retention, limit: limit, now: now)
    }

    private func appendLine(_ entry: TranscriptEntry) -> Bool {
        do {
            var line = try encoder.encode(entry)
            line.append(0x0A)
            if !fileManager.fileExists(atPath: historyURL.path) {
                try line.write(to: historyURL, options: .atomic)
            } else {
                let file = try FileHandle(forUpdating: historyURL)
                defer { try? file.close() }
                let end = try file.seekToEnd()
                if end > 0 {
                    try file.seek(toOffset: end - 1)
                    if try file.read(upToCount: 1)?.first != 0x0A { line.insert(0x0A, at: line.startIndex) }
                }
                do { try file.write(contentsOf: line) }
                catch { try? file.truncate(atOffset: end); throw error }
            }
            return true
        } catch { return false }
    }

    @discardableResult
    public func replace(with entries: [TranscriptEntry]) -> Bool {
        !cleanupFailed && writeEntries(entries)
    }

    private func writeEntries(_ entries: [TranscriptEntry]) -> Bool {
        do {
            var data = Data()
            for entry in entries.sorted(by: { $0.createdAt > $1.createdAt }).reversed() {
                data.append(try encoder.encode(entry))
                data.append(0x0A)
            }
            try data.write(to: historyURL, options: .atomic)
            return true
        } catch { return false }
    }

    public func totals() -> [String: DailyTotal] {
        if let stored = try? readTotals() { lastTotals = stored }
        return lastTotals
    }

    private func add(_ entry: TranscriptEntry, to totals: inout [String: DailyTotal]) {
        let total = DailyTotal(words: entry.text.split(whereSeparator: \.isWhitespace).count,
                               seconds: entry.duration, dictations: 1)
        totals.merge([dayFormatter.string(from: entry.createdAt): total], uniquingKeysWith: sum)
    }

    private func sum(_ a: DailyTotal, _ b: DailyTotal) -> DailyTotal {
        DailyTotal(words: a.words + b.words, seconds: a.seconds + b.seconds, dictations: a.dictations + b.dictations)
    }

    private func saveTotals(seeding baseline: (() throws -> [TranscriptEntry])?) -> Bool {
        totalsFailed = true
        do {
            var retry = try dataIfPresent(retryURL).map { try decoder.decode(TotalsRetry.self, from: $0) } ?? TotalsRetry()
            if !bufferedTotals.isEmpty {
                retry.pending.merge(bufferedTotals, uniquingKeysWith: sum)
                try encoder.encode(retry).write(to: retryURL, options: .atomic)
                bufferedTotals.removeAll()
            }
            let stored = try retry.commit ?? readTotals()
            guard let seed = try (stored == nil ? baseline?() : []) else { return false }
            var result = stored ?? [:]
            for entry in seed { add(entry, to: &result) }
            if !retry.pending.isEmpty {
                result.merge(retry.pending, uniquingKeysWith: sum)
                // Replay an absolute total after interruption; pending additions never become part of the legacy baseline.
                try encoder.encode(TotalsRetry(commit: result)).write(to: retryURL, options: .atomic)
            }
            if retry.commit != nil || !retry.pending.isEmpty || !seed.isEmpty {
                try encoder.encode(result).write(to: totalsURL, options: .atomic)
            }
            if stored != nil || !result.isEmpty { lastTotals = result }
            totalsFailed = !remove(retryURL)
            return !totalsFailed
        } catch { return false }
    }

    private func readTotals() throws -> [String: DailyTotal]? {
        try dataIfPresent(totalsURL).map { try decoder.decode([String: DailyTotal].self, from: $0) }
    }

    private func dataIfPresent(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    public func keepRecording(_ samples: [Float], id: UUID, retention: HistoryRetention = .forever) {
        guard retention != .never else { return }
        let dataSize = UInt32(samples.count * 2)
        var wav = Data("RIFF".utf8)
        withUnsafeBytes(of: (36 + dataSize).littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "WAVEfmt ".utf8)
        let format: [UInt32] = [16, 0x0001_0001, 16_000, 32_000, 0x0010_0002]
        format.map(\.littleEndian).withUnsafeBytes { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataSize.littleEndian) { wav.append(contentsOf: $0) }
        let pcm = samples.map { sample in
            Int16(clamping: Int(min(1, max(-1, sample)) * 32_768)).littleEndian
        }
        pcm.withUnsafeBytes { wav.append(contentsOf: $0) }

        try? fileManager.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let url = recordingsDirectory.appendingPathComponent("\(id.uuidString).wav")
        guard (try? wav.write(to: url, options: .atomic)) != nil,
              let files = try? fileManager.contentsOfDirectory(
                  at: recordingsDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
              ) else { return }
        let recordings = files.filter { $0.pathExtension == "wav" }.map {
            ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for (url, _) in recordings.sorted(by: { $0.1 > $1.1 }).dropFirst(20) {
            try? fileManager.removeItem(at: url)
        }
    }
}
