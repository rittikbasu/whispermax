import CryptoKit
import Darwin
import Foundation
import SQLite3

public enum InsertionOutcome: String, Codable, Equatable, Sendable {
    case pasted, notLanded, notSent
    case copied = "copiedWithoutTarget"

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        switch try container.decode(String.self) {
        case "pasted", "accessibility", "clipboard", "Direct Insert", "Clipboard Fallback":
            self = .pasted
        case "notLanded", "copied", "Copied to Clipboard":
            self = .notLanded
        case Self.copied.rawValue:
            self = .copied
        case Self.notSent.rawValue:
            self = .notSent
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

public enum HistoryRetention: String, CaseIterable, Sendable {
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
    private var databaseURL: URL { directory.appendingPathComponent("history.sqlite3") }
    private var linesURL: URL { directory.appendingPathComponent("history.jsonl") }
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
    private var pendingText: [TranscriptEntry] = []
    private var bufferedTotals: [String: DailyTotal] = [:]
    private var bufferedIDs: Set<UUID> = []
    private var lastTotals: [String: DailyTotal] = [:]
    private var legacyURL: URL { directory.appendingPathComponent("history.json") }
    private var archiveURL: URL { directory.appendingPathComponent("history-migrated.json") }
    private var retryURL: URL { directory.appendingPathComponent("daily-totals-retry.json") }
    private var sourceIDs: Set<UUID> = []
    private var unknownSourceThrough = 0
    private var reader: HistoryStorage?
    private var pages: [Int: [TranscriptEntry]] = [:]
    private var cutoff = -Double.infinity
    private var limit = Int.max
    public static let pageSize = 32

    private struct TotalsRetry: Codable {
        var pending: [String: DailyTotal] = [:]
        var commit: [String: DailyTotal]?
        var pendingIDs: Set<UUID>?
    }

    private var historySources: [URL] { [linesURL, legacyURL, archiveURL] }
    private var hasLegacyHistory: Bool { historySources.contains { fileManager.fileExists(atPath: $0.path) } }

    public var needsPreparation: Bool {
        hasLegacyHistory || (fileManager.fileExists(atPath: databaseURL.path) && !fileManager.fileExists(atPath: totalsURL.path))
    }

    public func load(retention: HistoryRetention = .forever, limit: Int? = nil, now: Date = Date()) -> [TranscriptEntry] {
        prune(retention: retention, limit: limit, now: now)
        return page(at: 0)
    }

    public func page(at offset: Int) -> [TranscriptEntry] {
        guard offset >= 0, offset < limit else { return [] }
        let size = Self.pageSize
        let start = offset / size * size
        if let page = pages[start] { return page }
        let page = (try? reader?.entries("WHERE created>=? \(HistoryStorage.order) LIMIT ? OFFSET ?",
                                         [cutoff, min(size, limit - start), start])) ?? []
        if pages.count == 8 { pages.removeAll(keepingCapacity: true) }
        pages[start] = page
        return page
    }

    public var count: Int {
        min(limit, (try? reader?.integer("SELECT count(*) FROM history WHERE created>=?", [cutoff])) ?? 0)
    }

    public func index(before date: Date) -> Int {
        min(limit, (try? reader?.integer("SELECT count(*) FROM history WHERE created>=?",
                                         [max(cutoff, date.timeIntervalSinceReferenceDate)])) ?? 0)
    }

    public func entry(number: Int) -> TranscriptEntry? {
        try? reader?.entries("WHERE seq=? AND created>=?", [number, cutoff]).first
    }

    public func entry(id: UUID) -> TranscriptEntry? {
        try? reader?.entries("WHERE id=? AND created>=?", [id.uuidString, cutoff]).first
    }

    public struct SearchHit: Equatable, Sendable {
        public let number: Int
        public let date: Date
    }

    public nonisolated(nonsending) func search(_ query: String) async -> [SearchHit] {
        let url = databaseURL, cutoff = cutoff, limit = limit
        let task = Task.detached(priority: .userInitiated) { @Sendable in
            Library.matches(query, database: url, cutoff: cutoff, limit: limit)
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private static func matches(_ query: String, database: URL, cutoff: Double, limit: Int) -> [SearchHit] {
        guard !query.isEmpty, let reader = try? HistoryStorage(database, readOnly: true) else { return [] }
        let asciiQuery = query.utf8.count == query.utf16.count
        var needle = query.lowercased()
        return needle.withUTF8 { needle in
            (try? reader.scan("body", cutoff: cutoff, limit: limit, batchSize: 512, into: [SearchHit](), read: {
                (HistoryStorage.text($0, 2), sqlite3_column_double($0, 1))
            }) { hits, number, row in
                guard let text = row.0 else { return }
                let contains: Bool
                if asciiQuery && text.utf8.count == text.utf16.count {
                    var body = text.lowercased()
                    contains = body.withUTF8 {
                        memmem($0.baseAddress, $0.count, needle.baseAddress, needle.count) != nil
                    }
                } else {
                    contains = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }
                if contains {
                    hits.append(SearchHit(number: number, date: Date(timeIntervalSinceReferenceDate: row.1)))
                }
            }) ?? []
        }
    }

    public nonisolated(nonsending) func mostUsedApp(since start: Date?) async -> String? {
        let url = databaseURL, cutoff = max(cutoff, start?.timeIntervalSinceReferenceDate ?? -.infinity), limit = limit
        let task = Task.detached { @Sendable () -> String? in
            guard let reader = try? HistoryStorage(url, readOnly: true) else { return nil }
            let counts = try? reader.scan("CASE WHEN outcome='pasted' THEN app END", cutoff: cutoff, limit: limit,
                                          into: [String: Int](), read: { HistoryStorage.text($0, 2) }) { counts, _, app in
                if let app { counts[app, default: 0] += 1 }
            }
            return counts?.filter { $0.value > 1 }.min {
                $0.value == $1.value ? $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) : $0.value > $1.value
            }?.key
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func prepare(clearing: Bool) throws -> (db: HistoryStorage, saved: Bool, clean: Bool) {
        let db = try HistoryStorage(databaseURL)
        let fresh = try db.integer("PRAGMA user_version") == 0
        typealias Source = (data: Data, rows: [TranscriptEntry], complete: Bool)
        var sources: [URL: Result<Source, Error>] = [:]
        func readSources() {
            for url in historySources where sources[url] == nil {
                do {
                    guard let data = try dataIfPresent(url, options: .mappedIfSafe) else { continue }
                    if url == linesURL {
                        let lines = data.split(separator: 0x0A)
                        let rows = lines.compactMap { try? decoder.decode(TranscriptEntry.self, from: $0) }
                        sources[url] = .success((data, rows, rows.count == lines.count))
                    } else {
                        let rows = try? decoder.decode([TranscriptEntry].self, from: data)
                        sources[url] = .success((data, rows ?? [], rows != nil))
                    }
                } catch { sources[url] = .failure(error) }
            }
        }

        if !clearing && hasLegacyHistory { readSources() }
        let primary = sources[linesURL] != nil ? linesURL : legacyURL
        func create(_ rows: [TranscriptEntry]) throws {
            try db.transaction {
                try db.create()
                for row in rows { try db.insert(row) }
                try db.run("PRAGMA user_version=1")
            }
        }
        if fresh && !clearing {
            let source = try sources[primary]?.get()
            if primary == legacyURL, source?.complete == false { throw CocoaError(.fileReadCorruptFile) }
            let rows = source?.rows ?? []
            try create(primary == legacyURL ? rows.reversed() : rows)
        }
        let saved = saveTotals { pendingIDs in
            readSources()
            var seen: [UUID: TranscriptEntry] = [:], totals: [String: DailyTotal] = [:]
            func count(_ entry: TranscriptEntry) throws {
                if let previous = seen[entry.id] {
                    guard previous == entry else { throw CocoaError(.fileReadCorruptFile) }
                } else {
                    seen[entry.id] = entry
                    self.add(entry, to: &totals)
                }
            }
            if !fresh || !clearing {
                try db.run("SELECT \(HistoryStorage.columns) FROM history") {
                    let entry = try HistoryStorage.entry($0)
                    if !pendingIDs.contains(entry.id) { try count(entry) }
                    return true
                }
            }
            for source in sources.values {
                let source = try source.get()
                guard source.complete else { throw CocoaError(.fileReadCorruptFile) }
                for row in source.rows { try count(row) }
            }
            return totals
        }
        if clearing {
            if fresh && saved { try create([]) }
            return (db, saved, saved && historySources.map(remove).allSatisfy { $0 })
        }

        sourceIDs.removeAll(keepingCapacity: true)
        unknownSourceThrough = 0
        var clean = true
        if !sources.isEmpty {
            try db.run("CREATE TABLE IF NOT EXISTS history_source (name TEXT PRIMARY KEY, digest TEXT, through INTEGER)")
        }
        let oldestKept = try sources.isEmpty || limit == Int.max || limit < 1 ? nil
            : db.entries("WHERE created>=? \(HistoryStorage.order) LIMIT 1 OFFSET ?", [cutoff, limit - 1]).first
        for (url, result) in sources {
            let source = try? result.get()
            let name = url.lastPathComponent, digest = source.map { SHA256.hash(data: $0.data).description } ?? ""
            let prior = try db.integer("SELECT coalesce((SELECT through FROM history_source WHERE name=? AND digest=?), -2)",
                                       [name, digest])
            if let source, source.complete {
                let verified = try prior == -1 || (fresh && url == primary) || source.rows.allSatisfy { row in
                    if row.createdAt.timeIntervalSinceReferenceDate < cutoff || oldestKept.map({ row.createdAt < $0.createdAt }) == true { return true }
                    return try db.contains(row)
                }
                if saved && verified && remove(url) {
                    try db.run("DELETE FROM history_source WHERE name=?", [name])
                    continue
                }
                if verified && prior != -1 {
                    try db.run("REPLACE INTO history_source VALUES (?,?, -1)", [name, digest])
                }
            } else {
                // A source with unknown IDs may overlap older rows, but not subsequent appends.
                let through = try prior >= 0 ? prior : db.integer("SELECT coalesce(max(seq),0) FROM history")
                if through != prior { try db.run("REPLACE INTO history_source VALUES (?,?,?)", [name, digest, through]) }
                unknownSourceThrough = max(unknownSourceThrough, through)
            }
            if let source { sourceIDs.formUnion(source.rows.lazy.map(\.id)) }
            clean = false
        }
        return (db, saved, clean)
    }

    public func prune(retention: HistoryRetention, limit: Int? = nil, now: Date = Date()) {
        cutoff = retention == .never ? .infinity : retention.cutoff(from: now)?.timeIntervalSinceReferenceDate ?? -.infinity
        self.limit = limit ?? Int.max
        pendingText.removeAll { $0.createdAt.timeIntervalSinceReferenceDate < cutoff }
        pages.removeAll(keepingCapacity: true)
        if retention == .never {
            clearHistory(includingRecordings: true)
            return
        }
        defer { reader = try? HistoryStorage(databaseURL, readOnly: true) }
        do {
            let (db, saved, clean) = try prepare(clearing: false)
            let trim = try db.integer("SELECT EXISTS(SELECT 1 FROM history WHERE created < ?)", [cutoff]) != 0
                || (limit != nil && db.integer("SELECT count(*) FROM history") + pendingText.count > self.limit)
            cleanupFailed = !clean || (trim && !saved)
            if (saved && trim) || (!pendingText.isEmpty && bufferedTotals.isEmpty && (saved || !trim)) {
                try db.transaction {
                    for row in pendingText { try db.insert(row) }
                    if saved && trim { try db.trim(cutoff: cutoff, limit: self.limit) }
                }
                pendingText.removeAll()
            }
        } catch {
            if !totalsFailed || !bufferedTotals.isEmpty { _ = saveTotals(seeding: nil) }
            cleanupFailed = true
        }
    }

    @discardableResult
    public func clearHistory(includingRecordings: Bool = false) -> Bool {
        pendingText.removeAll()
        defer { reader = try? HistoryStorage(databaseURL, readOnly: true) }
        let textRemoved = (try? { () throws -> Bool in
            let (db, _, clean) = try prepare(clearing: true)
            guard clean else { return false }
            try db.transaction { try db.run("DELETE FROM history") }
            pages.removeAll(keepingCapacity: true)
            return true
        }()) ?? false
        let audioRemoved = !includingRecordings || remove(recordingsDirectory)
        cleanupFailed = !textRemoved || !audioRemoved
        return !cleanupFailed
    }

    private func remove(_ url: URL) -> Bool {
        do { try fileManager.removeItem(at: url); return true }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return true }
        catch { return false }
    }

    public func append(_ entry: TranscriptEntry, retention: HistoryRetention = .forever, limit: Int? = nil, now: Date = Date()) {
        if retention != .never {
            pendingText.append(entry)
            bufferedIDs.insert(entry.id)
        }
        countDictation(words: entry.text.split(whereSeparator: \.isWhitespace).count, seconds: entry.duration,
                       at: entry.createdAt, retention: retention, limit: limit, now: now)
    }

    public func countDictation(words: Int, seconds: Double, at date: Date, retention: HistoryRetention,
                               limit: Int?, now: Date) {
        bufferedTotals.merge([dayFormatter.string(from: date): DailyTotal(words: words, seconds: seconds, dictations: 1)],
                             uniquingKeysWith: sum)
        prune(retention: retention, limit: limit, now: now)
    }

    public func contains(_ entry: TranscriptEntry) -> Bool {
        (try? reader?.contains(entry)) ?? false
    }

    public struct DeletedTranscript: Equatable {
        let entry: TranscriptEntry
        let number: Int
    }

    public func change(_ entry: TranscriptEntry, text: String? = nil) -> Bool { modify(entry, text: text) != nil }

    public func delete(_ entry: TranscriptEntry) -> DeletedTranscript? {
        modify(entry, text: nil).map { DeletedTranscript(entry: entry, number: $0) }
    }

    private func modify(_ entry: TranscriptEntry, text: String?) -> Int? {
        guard entry.createdAt.timeIntervalSinceReferenceDate >= cutoff else { return nil }
        var number = 0
        let changed = mutate { db in
            number = try db.integer("SELECT seq FROM history WHERE id=?", [entry.id.uuidString])
            let rows = try db.entries("WHERE id=?", [entry.id.uuidString])
            guard rows == [entry], canEdit(entry.id, number: number) else { throw CocoaError(.fileWriteUnknown) }
            if let text { try db.run("UPDATE history SET body=? WHERE id=?", [text, entry.id.uuidString]) }
            else { try db.run("DELETE FROM history WHERE id=?", [entry.id.uuidString]) }
        }
        return changed ? number : nil
    }

    public func restore(_ deletions: [DeletedTranscript], retention: HistoryRetention, limit: Int?, now: Date = Date()) -> Bool {
        let cutoff = retention.cutoff(from: now)?.timeIntervalSinceReferenceDate ?? -.infinity
        return mutate { db in
            for deletion in deletions where retention != .never && deletion.entry.createdAt.timeIntervalSinceReferenceDate >= cutoff {
                let entry = deletion.entry
                guard canEdit(entry.id, number: deletion.number),
                      try db.integer("SELECT count(*) FROM history WHERE id=?", [entry.id.uuidString]) == 0
                else { throw CocoaError(.fileWriteUnknown) }
                try db.insert(entry, number: deletion.number)
            }
            if let limit { try db.trim(cutoff: -.infinity, limit: limit) }
        }
    }

    private func canEdit(_ id: UUID, number: Int) -> Bool {
        number > unknownSourceThrough && !sourceIDs.contains(id)
    }

    private func mutate(_ work: (HistoryStorage) throws -> Void) -> Bool {
        do {
            let db: HistoryStorage
            if hasLegacyHistory { db = try prepare(clearing: false).db }
            else {
                sourceIDs.removeAll()
                unknownSourceThrough = 0
                db = try HistoryStorage(databaseURL)
            }
            try db.transaction { try work(db) }
            pages.removeAll(keepingCapacity: true)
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

    private func saveTotals(writeOptions: Data.WritingOptions = .atomic,
                            seeding baseline: ((Set<UUID>) throws -> [String: DailyTotal])?) -> Bool {
        totalsFailed = true
        do {
            var retry = try dataIfPresent(retryURL).map { try decoder.decode(TotalsRetry.self, from: $0) } ?? TotalsRetry()
            if !bufferedTotals.isEmpty {
                retry.pending.merge(bufferedTotals, uniquingKeysWith: sum)
                retry.pendingIDs = (retry.pendingIDs ?? []).union(bufferedIDs)
                try encoder.encode(retry).write(to: retryURL, options: writeOptions)
                bufferedTotals.removeAll()
                bufferedIDs.removeAll()
            }
            let existing = try readTotals()
            let stored = retry.commit ?? existing
            guard let seed = try (stored == nil ? baseline?(retry.pendingIDs ?? []) : [:]) else { return false }
            var result = stored ?? seed
            if !retry.pending.isEmpty {
                result.merge(retry.pending, uniquingKeysWith: sum)
                // Replay an absolute total after interruption.
                try encoder.encode(TotalsRetry(commit: result)).write(to: retryURL, options: writeOptions)
            }
            if stored == nil || retry.commit != nil || !retry.pending.isEmpty {
                try encoder.encode(result).write(to: totalsURL, options: writeOptions)
            }
            if stored != nil || !result.isEmpty { lastTotals = result }
            totalsFailed = !remove(retryURL)
            return !totalsFailed
        } catch { return false }
    }

    private func readTotals() throws -> [String: DailyTotal]? {
        try dataIfPresent(totalsURL).map { try decoder.decode([String: DailyTotal].self, from: $0) }
    }

    private func dataIfPresent(_ url: URL, options: Data.ReadingOptions = []) throws -> Data? {
        do { return try Data(contentsOf: url, options: options) }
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

extension Library {
    /// Imports a quiescent trial history into a private staging directory. The trial is read only.
    public static func importTrialHistory(from source: URL, into staging: URL, retention: HistoryRetention,
                                          limit: Int?, now: Date) throws -> [UUID] {
        let library = Library(directory: staging)
        let database = source.appendingPathComponent(library.databaseURL.lastPathComponent)
        let json = source.appendingPathComponent(library.legacyURL.lastPathComponent)
        let lines = source.appendingPathComponent(library.linesURL.lastPathComponent)
        let archive = source.appendingPathComponent(library.archiveURL.lastPathComponent)
        let histories = [database, json, lines].filter { library.fileManager.fileExists(atPath: $0.path) }
        // 703f77e moved the old array into an archive after writing JSON Lines. Only the
        // live JSONL or its validated SQLite successor supplies text. Never replay the archive.
        let hasArchive = library.fileManager.fileExists(atPath: archive.path)
        guard histories.count <= 1, !(hasArchive && histories == [json]) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let rows: [TranscriptEntry]
        switch histories.first {
        case database:
            let input = try HistoryStorage(database, readOnly: true)
            // A read transaction pins the schema, checks and rows to the same SQLite snapshot.
            try input.run("BEGIN")
            defer { try? input.run("ROLLBACK") }
            guard try input.integer("PRAGMA user_version") == 1 else { throw CocoaError(.fileReadCorruptFile) }
            try input.run("PRAGMA quick_check") {
                guard HistoryStorage.text($0, 0) == "ok" else { throw CocoaError(.fileReadCorruptFile) }
                return true
            }
            rows = try input.entries(HistoryStorage.order)
        case json:
            rows = try library.decoder.decode([TranscriptEntry].self, from: Data(contentsOf: json))
        case lines:
            rows = try Data(contentsOf: lines).split(separator: 0x0A).reversed().map {
                try library.decoder.decode(TranscriptEntry.self, from: $0)
            }
        default:
            rows = []
        }
        guard Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ $0.createdAt.timeIntervalSinceReferenceDate.isFinite && $0.duration.isFinite && $0.duration >= 0 })
        else { throw CocoaError(.fileReadCorruptFile) }

        // Reuse totals recovery. The directory rename publishes all staged writes together;
        // write to known filenames so a killed import leaves no untracked temporary copies.
        for target in [library.totalsURL, library.retryURL] {
            if let data = try library.dataIfPresent(source.appendingPathComponent(target.lastPathComponent)) {
                try data.write(to: target)
            }
        }
        guard library.saveTotals(writeOptions: [], seeding: { pendingIDs in
            var totals: [String: DailyTotal] = [:]
            for row in rows where !pendingIDs.contains(row.id) { library.add(row, to: &totals) }
            return totals
        }) else { throw CocoaError(.fileWriteUnknown) }

        let cutoff = retention.cutoff(from: now) ?? .distantPast
        let kept = retention == .never ? [] : Array(rows.filter { $0.createdAt >= cutoff }
            .sorted { $0.createdAt > $1.createdAt }.prefix(limit ?? Int.max))
        let output = try HistoryStorage(library.databaseURL)
        try output.transaction {
            try output.create()
            for row in kept.reversed() { try output.insert(row) }
            try output.run("PRAGMA user_version=1")
        }
        return kept.map(\.id)
    }
}
