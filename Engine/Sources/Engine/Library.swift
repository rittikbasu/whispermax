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

public struct RecognitionRecording: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date

    fileprivate var filename: String { "recovery-\(id.uuidString)-\(createdAt.timeIntervalSinceReferenceDate).wav" }

    fileprivate init(id: UUID, createdAt: Date) {
        self.id = id
        self.createdAt = createdAt
    }

    fileprivate init?(filename: String) {
        guard filename.hasPrefix("recovery-"), filename.hasSuffix(".wav") else { return nil }
        let tail = filename.dropFirst("recovery-".count).dropLast(4)
        guard let id = UUID(uuidString: String(tail.prefix(36))), tail.dropFirst(36).first == "-",
              let time = Double(tail.dropFirst(37)), time.isFinite else { return nil }
        self.init(id: id, createdAt: Date(timeIntervalSinceReferenceDate: time))
        guard self.filename == filename else { return nil }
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

    public func cutoff(from now: Date) -> Date? { cutoff(from: now, calendar: .current) }

    func cutoff(from now: Date, calendar: Calendar) -> Date? {
        switch self {
        case .forever: return nil
        case .never: return .distantFuture
        case .threeMonths, .oneMonth:
            let start = calendar.startOfDay(for: now)
            guard let shifted = calendar.date(byAdding: .month, value: self == .oneMonth ? -1 : -3, to: start),
                  let day = calendar.dateInterval(of: .day, for: shifted) else { return nil }
            // When several days clamp to the same shorter month, the cutoff must not roll
            // back to that day's morning on the second pass, including after sleep.
            if calendar.component(.day, from: start) > calendar.component(.day, from: day.start) {
                return day.end
            }
            // Elapsed time since local midnight never runs backward during a repeated hour.
            // Clamping at the end of a short day also avoids jumping across a missing hour.
            return min(day.start + now.timeIntervalSince(start), day.end)
        }
    }

    func expiry(of date: Date, calendar: Calendar = .current) -> Date? {
        guard self == .oneMonth || self == .threeMonths else { return nil }
        let start = calendar.startOfDay(for: date)
        guard let projected = calendar.date(byAdding: .month, value: self == .oneMonth ? 1 : 3, to: start),
              let day = calendar.dateInterval(of: .day, for: projected) else { return nil }
        if calendar.component(.day, from: start) > calendar.component(.day, from: day.start) { return day.end }
        return min(day.start + date.timeIntervalSince(start) + 0.001, day.end)
    }
}

public final class Library {
    private let directory: URL
    private let clock: @Sendable () -> Date
    private let defersPrivacyMarkerRemoval: Bool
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

    public init(directory: URL, clock: @escaping @Sendable () -> Date = { .now }, defersPrivacyMarkerRemoval: Bool = false) {
        self.directory = directory
        self.clock = clock
        self.defersPrivacyMarkerRemoval = defersPrivacyMarkerRemoval
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public private(set) var cleanupFailed = false
    public private(set) var totalsFailed = false
    public private(set) var totalsIncomplete = false
    public private(set) var clearNeedsTotalsConfirmation = false
    public private(set) var privacyErasurePending = false
    private var totalsNeedRecovery = false
    private var needsIncompleteTotalsDiagnostic = false
    private var privateHistoryErased = false
    public var appendFailed: Bool { !pendingText.isEmpty }
    private var pendingText: [TranscriptEntry] = []
    private struct BufferedRecording {
        let samples: [Float]
        let transcriptDate: Date
        let savedAt: Date
    }
    private var pendingRecordings: [UUID: BufferedRecording] = [:]
    private static let recordingLimit = 20
    private var bufferedTotals: [String: DailyTotal] = [:]
    private var bufferedTotalsIncomplete = false
    private var bufferedIDs: Set<UUID> = []
    private var lastTotals: [String: DailyTotal] = [:]
    private var legacyURL: URL { directory.appendingPathComponent("history.json") }
    private var archiveURL: URL { directory.appendingPathComponent("history-migrated.json") }
    private var retryURL: URL { directory.appendingPathComponent("daily-totals-retry.json") }
    public static let privacyErasureFileName = "history-erasure-pending"
    public static let incompleteTotalsFileName = "daily-totals-incomplete"
    private static let incompleteErasureMarker = Data([1])
    private var privacyURL: URL { directory.appendingPathComponent(Self.privacyErasureFileName) }
    private var incompleteTotalsURL: URL { directory.appendingPathComponent(Self.incompleteTotalsFileName) }
    private var sourceIDs: Set<UUID> = []
    private var unknownSourceThrough = 0
    private var reader: HistoryStorage?
    private var pages: [Int: [TranscriptEntry]] = [:]
    private var retention: HistoryRetention = .forever
    private var appliedCutoff = -Double.infinity
    private var observedCutoff = -Double.infinity
    private var cutoff: Double {
        guard !privacyErasurePending else { return .infinity }
        observedCutoff = max(observedCutoff, clockCutoff(clock()))
        return observedCutoff
    }
    private var limit = Int.max
    private var historyVersion = 0
    public static let pageSize = 32

    private struct TotalsRetry: Codable {
        var pending: [String: DailyTotal] = [:]
        var commit: [String: DailyTotal]?
        var pendingIDs: Set<UUID>?
    }

    private struct Readable<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) { value = try? Value(from: decoder) }
    }

    private typealias ReadableDays = [String: Readable<DailyTotal>]

    private struct RecoveryReceipt: Decodable {
        var pending: Readable<ReadableDays>?
        var commit: Readable<ReadableDays>?
        var pendingIDs: Readable<[Readable<UUID>]>?
    }

    private var historySources: [URL] { [linesURL, legacyURL, archiveURL] }
    private func erasureSources() throws -> [URL] {
        let backups = try fileManager.contentsOfDirectory(atPath: directory.path).filter { name in
            guard name.hasPrefix("history-corrupt-"),
                  name.range(of: #"^history-corrupt-[0-9]{8}-[0-9]{6}(?:-(?:[2-9]|[1-9][0-9]+))?\.json\z"#,
                             options: .regularExpression) != nil else { return false }
            return try fileManager.attributesOfItem(atPath: directory.appendingPathComponent(name).path)[.type]
                as? FileAttributeType == .typeRegular
        }
        return historySources + backups.map { directory.appendingPathComponent($0) }
    }
    private var hasLegacyHistory: Bool { historySources.contains { fileManager.fileExists(atPath: $0.path) } }
    public var hasDurablePrivacyErasureRequest: Bool { fileManager.fileExists(atPath: privacyURL.path) }
    public var hasPrivacyErasureRequest: Bool { privacyErasurePending || hasDurablePrivacyErasureRequest }

    public var needsPreparation: Bool {
        hasLegacyHistory || (fileManager.fileExists(atPath: databaseURL.path) && !fileManager.fileExists(atPath: totalsURL.path))
    }

    public func load(retention: HistoryRetention = .forever, limit: Int? = nil, now: Date? = nil) -> [TranscriptEntry] {
        prune(retention: retention, limit: limit, now: now)
        return page(at: 0)
    }

    public func page(at offset: Int) -> [TranscriptEntry] {
        guard offset >= 0, offset < limit else { return [] }
        let size = Self.pageSize
        let start = offset / size * size
        let cutoff = cutoff
        if let page = pages[start] {
            // Age only removes a suffix of the history, so page offsets still line up.
            if page.last?.createdAt.timeIntervalSinceReferenceDate ?? .infinity >= cutoff { return page }
            return Array(page.prefix { $0.createdAt.timeIntervalSinceReferenceDate >= cutoff })
        }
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

    public func keepsText(createdAt date: Date) -> Bool { date.timeIntervalSinceReferenceDate >= cutoff }

    private func clockCutoff(_ now: Date) -> Double {
        if retention == .never { return .infinity }
        return retention.cutoff(from: now)?.timeIntervalSinceReferenceDate ?? -.infinity
    }

    /// The next wall-clock deadline for retained text, including anything still held for Undo.
    public func nextExpiry(alsoKeeping deleted: [DeletedTranscript] = []) -> Date? {
        guard retention == .oneMonth || retention == .threeMonths else { return nil }
        let cutoff = cutoff
        var oldest: Date?
        try? reader?.run("SELECT created FROM history WHERE created>=? ORDER BY created ASC, seq ASC LIMIT 1", [appliedCutoff]) {
            oldest = Date(timeIntervalSinceReferenceDate: sqlite3_column_double($0, 0))
            return true
        }
        let oldestRecording = readRecordingFiles().compactMap { $0.recovery?.createdAt }
            .filter { $0.timeIntervalSinceReferenceDate >= appliedCutoff }.min()
        guard let date = (deleted.map(\.entry.createdAt) + pendingText.map(\.createdAt)
                          + [oldest, oldestRecording].compactMap { $0 }).min() else { return nil }
        let now = clock()
        if date.timeIntervalSinceReferenceDate < cutoff { return now }
        return retention.expiry(of: date)
    }

    /// Event-driven upkeep. A failed trim still hides old text; explicit Retry can try again.
    public func expireHistory(scheduledFor deadline: Date? = nil) {
        if let deadline, deadline <= clock() { observedCutoff = max(observedCutoff, clockCutoff(deadline)) }
        let cutoff = cutoff
        guard cutoff.isFinite, cutoff > appliedCutoff else { return }
        prune(retention: retention, limit: limit == Int.max ? nil : limit)
    }

    public struct SearchHit: Equatable, Sendable {
        public let number: Int
        public let date: Date
    }

    public nonisolated(nonsending) func search(_ query: String) async -> [SearchHit] {
        let url = databaseURL, cutoff = cutoff, limit = limit, version = historyVersion
        guard cutoff != .infinity else { return [] }
        let task = Task.detached(priority: .userInitiated) { @Sendable in
            Library.matches(query, database: url, cutoff: cutoff, limit: limit)
        }
        let hits = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, version == historyVersion else { return [] }
        let latest = self.cutoff
        if hits.last?.date.timeIntervalSinceReferenceDate ?? .infinity >= latest { return hits }
        return Array(hits.prefix { $0.date.timeIntervalSinceReferenceDate >= latest })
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
        let url = databaseURL, limit = limit, version = historyVersion
        while !Task.isCancelled {
            let cutoff = max(self.cutoff, start?.timeIntervalSinceReferenceDate ?? -.infinity)
            guard cutoff != .infinity else { return nil }
            let task = Task.detached { @Sendable () -> (app: String?, oldest: Double)? in
                guard let reader = try? HistoryStorage(url, readOnly: true) else { return nil }
                let result = try? reader.scan("CASE WHEN outcome='pasted' THEN app END", cutoff: cutoff, limit: limit,
                    into: (counts: [String: Int](), oldest: Double.infinity), read: {
                        (HistoryStorage.text($0, 2), sqlite3_column_double($0, 1))
                    }) { result, _, row in
                        if let app = row.0 {
                            result.counts[app, default: 0] += 1
                            result.oldest = row.1
                        }
                    }
                guard let result else { return nil }
                let app = result.counts.filter { $0.value > 1 }.min {
                    $0.value == $1.value ? $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) : $0.value > $1.value
                }?.key
                return (app, result.oldest)
            }
            let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, version == historyVersion, let result else { return nil }
            if result.oldest >= self.cutoff { return result.app }
        }
        return nil
    }

    private typealias Source = (data: Data, rows: [TranscriptEntry], complete: Bool)
    private typealias Estimate = (totals: [String: DailyTotal], complete: Bool)

    private func readSources(_ urls: [URL]) -> [URL: Result<Source, Error>] {
        var sources: [URL: Result<Source, Error>] = [:]
        for url in urls {
            do {
                guard let data = try dataIfPresent(url, options: .mappedIfSafe) else { continue }
                if url.lastPathComponent == linesURL.lastPathComponent {
                    let lines = data.split(separator: 0x0A)
                    let rows = lines.compactMap { try? decoder.decode(TranscriptEntry.self, from: $0) }
                    sources[url] = .success((data, rows, rows.count == lines.count))
                } else {
                    let entries = try? decoder.decode([Readable<TranscriptEntry>].self, from: data)
                    let rows = entries?.compactMap(\.value) ?? []
                    sources[url] = .success((data, rows, rows.count == entries?.count))
                }
            } catch { sources[url] = .failure(error) }
        }
        return sources
    }

    private func estimateTotals(db: HistoryStorage?, databaseReadable: Bool, urls: [URL],
                                sources: [URL: Result<Source, Error>], excluding pendingIDs: Set<UUID>) -> Estimate {
        var complete = databaseReadable
        var seen: [UUID: TranscriptEntry] = [:], authoritative: Set<UUID> = [], ambiguous: Set<UUID> = []
        func count(_ entry: TranscriptEntry, fromDatabase: Bool = false) {
            guard !pendingIDs.contains(entry.id) else { return }
            guard entry.createdAt.timeIntervalSinceReferenceDate.isFinite, entry.duration.isFinite, entry.duration >= 0 else {
                complete = false
                return
            }
            if let previous = seen[entry.id], previous != entry {
                complete = false
                if fromDatabase || !authoritative.contains(entry.id) { ambiguous.insert(entry.id) }
            } else {
                seen[entry.id] = entry
                if fromDatabase { authoritative.insert(entry.id) }
            }
        }
        do {
            try db?.run("SELECT \(HistoryStorage.columns) FROM history") {
                if let entry = try? HistoryStorage.entry($0) { count(entry, fromDatabase: true) }
                else { complete = false }
                return true
            }
        } catch { complete = false }
        for url in urls {
            guard let result = sources[url] else { continue }
            guard let source = try? result.get() else { complete = false; continue }
            complete = complete && source.complete
            for entry in source.rows { count(entry) }
        }
        var totals: [String: DailyTotal] = [:]
        for entry in seen.values where !ambiguous.contains(entry.id) {
            if !add(entry, to: &totals) { complete = false }
        }
        return (totals, complete)
    }

    private func prepare(clearing sourcesToErase: [URL]? = nil, allowingIncompleteTotals: Bool = false)
        throws -> (db: HistoryStorage, saved: Bool, clean: Bool) {
        let clearing = sourcesToErase != nil
        let db = try HistoryStorage(databaseURL)
        let fresh = try db.integer("PRAGMA user_version") == 0
        let urls = sourcesToErase ?? historySources
        var sources = !clearing && hasLegacyHistory ? readSources(urls) : [:]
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
        let baseline: (Set<UUID>) -> Estimate = { pendingIDs in
            if clearing { sources = self.readSources(urls) }
            return self.estimateTotals(db: fresh && clearing ? nil : db, databaseReadable: true,
                                       urls: urls, sources: sources, excluding: pendingIDs)
        }
        var saved = saveTotals(seeding: baseline)
        if clearing {
            if !saved && totalsNeedRecovery && allowingIncompleteTotals { saved = recoverTotals(seeding: baseline) }
            if fresh && (saved || allowingIncompleteTotals) { try create([]) }
            return (db, saved, true)
        }

        sourceIDs.removeAll(keepingCapacity: true)
        unknownSourceThrough = 0
        var clean = true
        if !sources.isEmpty {
            try db.run("CREATE TABLE IF NOT EXISTS history_source (name TEXT PRIMARY KEY, digest TEXT, through INTEGER)")
        }
        let cutoff = appliedCutoff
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

    public func prune(retention: HistoryRetention, limit: Int? = nil, now: Date? = nil) {
        let privacyRequested = hasPrivacyErasureRequest
        if self.retention != retention { observedCutoff = -.infinity }
        self.retention = retention
        observedCutoff = max(observedCutoff, clockCutoff(now ?? clock()))
        totalsIncomplete = fileManager.fileExists(atPath: incompleteTotalsURL.path)
        self.limit = limit ?? Int.max
        historyVersion += 1
        pages.removeAll(keepingCapacity: true)
        if privacyRequested || retention == .never {
            if privacyRequested || !privateHistoryErased { clearHistory(includingRecordings: true) }
            else if !bufferedTotals.isEmpty || bufferedTotalsIncomplete || totalsFailed {
                let erased: (Set<UUID>) -> Estimate = { _ in ([:], true) }
                if !saveTotals(seeding: erased) && totalsNeedRecovery { _ = recoverTotals(seeding: erased) }
            }
            // A reopen with a pending request first erases the old history, even if the preference is now looser.
            return
        }
        privateHistoryErased = false
        let cutoff = observedCutoff
        appliedCutoff = cutoff
        pendingText.removeAll { $0.createdAt.timeIntervalSinceReferenceDate < cutoff }
        pendingRecordings = pendingRecordings.filter { $0.value.transcriptDate.timeIntervalSinceReferenceDate >= cutoff }
        defer { reader = try? HistoryStorage(databaseURL, readOnly: true) }
        do {
            let (db, saved, clean) = try prepare()
            let recordingsClean = reconcileRecoveryRecordings(db: db, before: cutoff)
            let trim = try db.integer("SELECT EXISTS(SELECT 1 FROM history WHERE created < ?)", [cutoff]) != 0
                || (limit != nil && db.integer("SELECT count(*) FROM history") + pendingText.count > self.limit)
            cleanupFailed = !clean || !recordingsClean || (trim && !saved)
            // The DB row distinguishes a committed retry from an orphaned hard link.
            // Keep it until reconciliation has removed the recovery name.
            if (recordingsClean && saved && trim) || (!trim && !pendingText.isEmpty && bufferedTotals.isEmpty) {
                try db.transaction {
                    for row in pendingText { try db.insert(row) }
                    if saved && trim { try db.trim(cutoff: cutoff, limit: self.limit) }
                }
                pendingText.removeAll()
            }
            if !flushBufferedRecordings(db: db) { cleanupFailed = true }
        } catch {
            if !totalsFailed || !bufferedTotals.isEmpty { _ = saveTotals(seeding: nil) }
            _ = reconcileRecoveryRecordings(db: nil, before: cutoff)
            cleanupFailed = true
        }
    }

    /// Record the request before starting or waiting for any disk cleanup.
    public func requestPrivacyErasure() {
        privacyErasurePending = true
        privateHistoryErased = false
        pendingText.removeAll()
        pendingRecordings.removeAll()
        pages.removeAll(keepingCapacity: true)
        historyVersion += 1
        guard !fileManager.fileExists(atPath: privacyURL.path) else { return }
        do { try Data().write(to: privacyURL, options: .atomic) }
        catch { cleanupFailed = true }
    }

    /// The app calls this only after the Never preference has been durably saved.
    public func completePrivacyErasure() {
        guard privateHistoryErased, privacyErasurePending else { return }
        privacyErasurePending = !(unlink(privacyURL.path) == 0 || errno == ENOENT)
        cleanupFailed = privacyErasurePending
    }

    @discardableResult
    public func clearHistory(includingRecordings: Bool = false, allowingIncompleteTotals: Bool = false) -> Bool {
        let privateErase = includingRecordings || privacyErasurePending || fileManager.fileExists(atPath: privacyURL.path)
        clearNeedsTotalsConfirmation = false
        if privateErase {
            requestPrivacyErasure()
            if needsIncompleteTotalsDiagnostic || (try? dataIfPresent(privacyURL)) == Self.incompleteErasureMarker {
                preserveIncompleteTotalsDiagnostic()
            }
        }
        reader = nil
        defer { reader = try? HistoryStorage(databaseURL, readOnly: true) }
        let sources = try? erasureSources()
        let urls = sources ?? historySources
        var attemptedTotals = false
        let textRemoved = (try? { () throws -> Bool in
            let (db, saved, _) = try prepare(clearing: urls,
                                            allowingIncompleteTotals: privateErase || allowingIncompleteTotals)
            attemptedTotals = true
            guard saved || privateErase else {
                clearNeedsTotalsConfirmation = totalsNeedRecovery && !allowingIncompleteTotals
                return false
            }
            if !saved { preserveIncompleteTotalsDiagnostic() }
            guard privateErase || reconcileRecoveryRecordings(db: db, before: cutoff) else { return false }
            pendingText.removeAll()
            pendingRecordings.removeAll()
            // Switching out of WAL checkpoints any pages that would otherwise retain old text.
            try db.run("PRAGMA journal_mode=DELETE") {
                guard HistoryStorage.text($0, 0) == "delete" else { throw CocoaError(.fileLocking) }
                return true
            }
            try db.transaction {
                try db.run("DELETE FROM history")
                try db.run("CREATE TABLE IF NOT EXISTS history_erasure (through INTEGER NOT NULL)")
                try db.run("DELETE FROM history_erasure")
                try db.run("INSERT INTO history_erasure SELECT coalesce((SELECT seq FROM sqlite_sequence WHERE name='history'),0)")
            }
            pages.removeAll(keepingCapacity: true)
            historyVersion += 1
            return true
        }()) ?? false
        // A failed SQLite write must not hold up independent parts of a Never request.
        if privateErase && !attemptedTotals {
            let baseline: (Set<UUID>) -> Estimate = { pendingIDs in
                let input = try? HistoryStorage(self.databaseURL, readOnly: true)
                let version = try? input?.integer("PRAGMA user_version")
                return self.estimateTotals(db: version == 1 ? input : nil, databaseReadable: version == 0 || version == 1,
                                           urls: urls, sources: self.readSources(urls), excluding: pendingIDs)
            }
            if !saveTotals(seeding: baseline) && !(totalsNeedRecovery && recoverTotals(seeding: baseline)) {
                preserveIncompleteTotalsDiagnostic()
            }
        }
        let sourcesRemoved = (privateErase || textRemoved)
            && urls.map { unlink($0.path) == 0 || errno == ENOENT }.allSatisfy { $0 } && sources != nil
        let audioRemoved = !privateErase || [recordingsDirectory, directory.appendingPathComponent("DebugRecordings")].map(remove).allSatisfy { $0 }
        let removed = textRemoved && sourcesRemoved && audioRemoved
        cleanupFailed = !removed
        if privateErase {
            privateHistoryErased = removed && !needsIncompleteTotalsDiagnostic
            cleanupFailed = !privateHistoryErased
            if !defersPrivacyMarkerRemoval { completePrivacyErasure() }
        }
        return !cleanupFailed
    }

    private func preserveIncompleteTotalsDiagnostic() {
        do {
            try markTotalsIncomplete()
            needsIncompleteTotalsDiagnostic = false
        } catch {
            needsIncompleteTotalsDiagnostic = true
            // Keep evidence of the loss in the pending request if its own file is blocked.
            try? Self.incompleteErasureMarker.write(to: privacyURL, options: .atomic)
        }
    }

    private func remove(_ url: URL) -> Bool {
        do { try fileManager.removeItem(at: url); return true }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return true }
        catch { return false }
    }

    public func append(_ entry: TranscriptEntry, retention: HistoryRetention = .forever, limit: Int? = nil, now: Date? = nil) {
        if retention != .never && !privacyErasurePending && !fileManager.fileExists(atPath: privacyURL.path) {
            pendingText.append(entry)
            bufferedIDs.insert(entry.id)
        }
        countDictation(words: entry.text.split(whereSeparator: \.isWhitespace).count, seconds: entry.duration,
                       at: entry.createdAt, retention: retention, limit: limit, now: now)
    }

    public func countDictation(words: Int, seconds: Double, at date: Date, retention: HistoryRetention,
                               limit: Int?, now: Date? = nil) {
        let day = date.timeIntervalSinceReferenceDate.isFinite ? dayFormatter.string(from: date) : ""
        if !merge(DailyTotal(words: words, seconds: seconds, dictations: 1), day: day, into: &bufferedTotals) {
            bufferedTotalsIncomplete = true
        }
        prune(retention: retention, limit: limit, now: now)
    }

    public func contains(_ entry: TranscriptEntry) -> Bool {
        keepsText(createdAt: entry.createdAt) && ((try? reader?.contains(entry)) ?? false)
    }

    public struct DeletedTranscript: Equatable {
        let entry: TranscriptEntry
        let number: Int
        public var createdAt: Date { entry.createdAt }
    }

    public func change(_ entry: TranscriptEntry, text: String? = nil) -> Bool { modify(entry, text: text) != nil }

    public func delete(_ entry: TranscriptEntry) -> DeletedTranscript? {
        modify(entry, text: nil).map { DeletedTranscript(entry: entry, number: $0) }
    }

    private func modify(_ entry: TranscriptEntry, text: String?) -> Int? {
        guard entry.createdAt.timeIntervalSinceReferenceDate >= cutoff else { return nil }
        var number = 0
        let changed = mutate { db in
            if text == nil {
                guard reconcileRecoveryRecordings(db: db, before: cutoff) else {
                    cleanupFailed = true
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            number = try db.integer("SELECT seq FROM history WHERE id=?", [entry.id.uuidString])
            let rows = try db.entries("WHERE id=?", [entry.id.uuidString])
            guard rows == [entry], canEdit(entry.id, number: number) else { throw CocoaError(.fileWriteUnknown) }
            if let text { try db.run("UPDATE history SET body=? WHERE id=?", [text, entry.id.uuidString]) }
            else { try db.run("DELETE FROM history WHERE id=?", [entry.id.uuidString]) }
        }
        return changed ? number : nil
    }

    public func restore(_ deletions: [DeletedTranscript], retention: HistoryRetention, limit: Int?, now: Date? = nil) -> Bool {
        let requested = retention.cutoff(from: now ?? clock())?.timeIntervalSinceReferenceDate ?? -.infinity
        let cutoff = max(self.cutoff, requested)
        let kept = deletions.filter { retention != .never && $0.entry.createdAt.timeIntervalSinceReferenceDate >= cutoff }
        if kept.isEmpty { return true }
        return mutate { db in
            let hasErasure = try db.integer("SELECT count(*) FROM sqlite_master WHERE name='history_erasure'") != 0
            let clearedThrough = try hasErasure ? db.integer("SELECT through FROM history_erasure") : 0
            for deletion in kept {
                let entry = deletion.entry
                guard deletion.number > clearedThrough, canEdit(entry.id, number: deletion.number),
                      try db.integer("SELECT count(*) FROM history WHERE id=?", [entry.id.uuidString]) == 0
                else { throw CocoaError(.fileWriteUnknown) }
                try db.insert(entry, number: deletion.number)
            }
            if let limit {
                guard reconcileRecoveryRecordings(db: db, before: cutoff) else {
                    cleanupFailed = true
                    throw CocoaError(.fileWriteUnknown)
                }
                try db.trim(cutoff: -.infinity, limit: limit)
            }
        }
    }

    private func canEdit(_ id: UUID, number: Int) -> Bool {
        number > unknownSourceThrough && !sourceIDs.contains(id)
    }

    private func mutate(_ work: (HistoryStorage) throws -> Void) -> Bool {
        guard !privacyErasurePending && retention != .never else { return false }
        do {
            let db: HistoryStorage
            if hasLegacyHistory { db = try prepare().db }
            else {
                sourceIDs.removeAll()
                unknownSourceThrough = 0
                db = try HistoryStorage(databaseURL)
            }
            try db.transaction { try work(db) }
            pages.removeAll(keepingCapacity: true)
            historyVersion += 1
            return true
        } catch { return false }
    }

    public func totals() -> [String: DailyTotal] {
        if let stored = try? readTotals() { lastTotals = stored }
        return lastTotals
    }

    @discardableResult
    private func add(_ entry: TranscriptEntry, to totals: inout [String: DailyTotal]) -> Bool {
        let total = DailyTotal(words: entry.text.split(whereSeparator: \.isWhitespace).count,
                               seconds: entry.duration, dictations: 1)
        return merge(total, day: dayFormatter.string(from: entry.createdAt), into: &totals)
    }

    private func valid(_ total: DailyTotal, day: String) -> Bool {
        day.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}\z"#, options: .regularExpression) != nil
            && total.words >= 0 && total.dictations >= 0 && total.seconds.isFinite && total.seconds >= 0
    }

    private func checked(_ totals: [String: DailyTotal]) throws -> [String: DailyTotal] {
        guard totals.allSatisfy({ valid($0.value, day: $0.key) }) else { throw CocoaError(.fileReadCorruptFile) }
        return totals
    }

    private func merge(_ total: DailyTotal, day: String, into totals: inout [String: DailyTotal]) -> Bool {
        guard valid(total, day: day) else { return false }
        if let previous = totals[day] {
            let (words, wordsOverflow) = previous.words.addingReportingOverflow(total.words)
            let (dictations, dictationsOverflow) = previous.dictations.addingReportingOverflow(total.dictations)
            let seconds = previous.seconds + total.seconds
            guard !wordsOverflow, !dictationsOverflow, seconds.isFinite else { return false }
            totals[day] = DailyTotal(words: words, seconds: seconds, dictations: dictations)
        } else { totals[day] = total }
        return true
    }

    private func merge(_ additions: [String: DailyTotal], into totals: inout [String: DailyTotal]) -> Bool {
        var complete = true
        for (day, total) in additions where !merge(total, day: day, into: &totals) { complete = false }
        return complete
    }

    private func saveTotals(writeOptions: Data.WritingOptions = .atomic,
                            seeding baseline: ((Set<UUID>) -> Estimate)?) -> Bool {
        totalsFailed = true
        totalsNeedRecovery = false
        do {
            var retry = try dataIfPresent(retryURL).map { try decoder.decode(TotalsRetry.self, from: $0) } ?? TotalsRetry()
            _ = try checked(retry.pending)
            let commit = try retry.commit.map(checked)
            if bufferedTotalsIncomplete {
                try markTotalsIncomplete(writeOptions: writeOptions)
                bufferedTotalsIncomplete = false
            }
            if !bufferedTotals.isEmpty {
                guard merge(bufferedTotals, into: &retry.pending) else { throw CocoaError(.fileReadCorruptFile) }
                retry.pendingIDs = (retry.pendingIDs ?? []).union(bufferedIDs)
                try encoder.encode(retry).write(to: retryURL, options: writeOptions)
                bufferedTotals.removeAll()
                bufferedIDs.removeAll()
            }
            let stored = try commit ?? readTotals()
            var result: [String: DailyTotal]
            if let stored { result = stored }
            else {
                guard let seed = baseline?(retry.pendingIDs ?? []) else { return false }
                guard seed.complete else { throw CocoaError(.fileReadCorruptFile) }
                result = seed.totals
            }
            if !retry.pending.isEmpty {
                guard merge(retry.pending, into: &result) else { throw CocoaError(.fileReadCorruptFile) }
                // Replay an absolute total after interruption.
                try encoder.encode(TotalsRetry(commit: result)).write(to: retryURL, options: writeOptions)
            }
            if stored == nil || retry.commit != nil || !retry.pending.isEmpty {
                try encoder.encode(result).write(to: totalsURL, options: writeOptions)
            }
            lastTotals = result
            totalsFailed = !remove(retryURL)
            return !totalsFailed
        } catch {
            totalsNeedRecovery = error is DecodingError || (error as? CocoaError)?.code == .fileReadCorruptFile
            return false
        }
    }

    private func recoverTotals(writeOptions: Data.WritingOptions = .atomic,
                               seeding baseline: (Set<UUID>) -> Estimate) -> Bool {
        do {
            let receiptData = try dataIfPresent(retryURL)
            let receipt = receiptData.flatMap { try? decoder.decode(RecoveryReceipt.self, from: $0) }
            let data = try dataIfPresent(totalsURL)
            let disk = data.flatMap { try? decoder.decode(ReadableDays.self, from: $0) }
            let absolute = receipt?.commit?.value
            let stored = readableDays(disk), commit = readableDays(absolute)
            let pending = readableDays(receipt?.pending?.value)
            var result: [String: DailyTotal]
            if let absolute, commit.count == absolute.count { result = commit }
            else if let disk, stored.count == disk.count { result = stored.merging(commit) { _, absolute in absolute } }
            else {
                result = stored.merging(commit) { _, absolute in absolute }
                let ids = receipt?.pendingIDs?.value
                let known = Set(ids?.compactMap(\.value) ?? [])
                let unknownOverlap = receipt?.pendingIDs != nil && (ids == nil || ids?.contains { $0.value == nil } == true)
                // A damaged identity list cannot establish that pending counts and surviving rows are disjoint.
                let seed = baseline(known.union(bufferedIDs)).totals
                let estimates = lastTotals.merging(seed.filter { !unknownOverlap || pending[$0.key] == nil }) { cached, rows in
                    // Both estimates may include the same dictations. Keep the stronger lower bounds without adding them.
                    DailyTotal(words: max(cached.words, rows.words), seconds: max(cached.seconds, rows.seconds),
                               dictations: max(cached.dictations, rows.dictations))
                }
                result.merge(estimates) { known, _ in known }
            }
            _ = merge(pending, into: &result)
            _ = merge(bufferedTotals, into: &result)
            // Leave a numeric-only recovery receipt and a durable diagnostic, never a copy of damaged bytes.
            try markTotalsIncomplete(writeOptions: writeOptions)
            try encoder.encode(TotalsRetry(commit: result)).write(to: retryURL, options: writeOptions)
            bufferedTotals.removeAll()
            bufferedIDs.removeAll()
            bufferedTotalsIncomplete = false
            return saveTotals(writeOptions: writeOptions, seeding: nil)
        } catch { return false }
    }

    private func readableDays(_ entries: ReadableDays?) -> [String: DailyTotal] {
        (entries ?? [:]).compactMapValues(\.value).filter { valid($0.value, day: $0.key) }
    }

    private func markTotalsIncomplete(writeOptions: Data.WritingOptions = .atomic) throws {
        totalsIncomplete = true
        try Data().write(to: incompleteTotalsURL, options: writeOptions)
    }

    private func readTotals() throws -> [String: DailyTotal]? {
        try dataIfPresent(totalsURL).map { try checked(decoder.decode([String: DailyTotal].self, from: $0)) }
    }

    private func dataIfPresent(_ url: URL, options: Data.ReadingOptions = []) throws -> Data? {
        do { return try Data(contentsOf: url, options: options) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    public func keepRecording(_ samples: [Float], id: UUID, retention: HistoryRetention = .forever) {
        guard retention != .never, self.retention != .never, !hasPrivacyErasureRequest else { return }
        _ = writeRecording(samples, named: "\(id.uuidString).wav")
    }

    /// Preserve the audio of a buffered transcript without publishing a WAV for a row
    /// that might still be discarded by retention or Never.
    public func keepTranscriptRecording(_ samples: [Float], id: UUID) {
        guard !hasPrivacyErasureRequest, retention != .never, !samples.isEmpty else { return }
        if entry(id: id) != nil {
            keepRecording(samples, id: id, retention: retention)
        } else if let row = pendingText.first(where: { $0.id == id }), keepsText(createdAt: row.createdAt) {
            pendingRecordings[id] = BufferedRecording(samples: samples, transcriptDate: row.createdAt, savedAt: clock())
            if pendingRecordings.count > Self.recordingLimit, let oldest = pendingRecordings.min(by: {
                ($0.value.savedAt, $0.key.uuidString) < ($1.value.savedAt, $1.key.uuidString)
            })?.key {
                pendingRecordings.removeValue(forKey: oldest)
            }
        }
    }

    private func flushBufferedRecordings(db: HistoryStorage) -> Bool {
        var clean = true
        let waiting = Set(pendingText.map(\.id))
        for (id, recording) in pendingRecordings where !waiting.contains(id) {
            do {
                if try hasRecordingTranscript(id, in: db),
                   !writeRecording(recording.samples, named: "\(id.uuidString).wav", savedAt: recording.savedAt) {
                    clean = false
                    continue
                }
                pendingRecordings.removeValue(forKey: id)
            } catch { clean = false }
        }
        return clean
    }

    @discardableResult
    public func keepRecognitionRecording(_ samples: [Float], id: UUID, at date: Date) -> Bool {
        let recording = RecognitionRecording(id: id, createdAt: date)
        guard !hasPrivacyErasureRequest, keepsText(createdAt: date) else { return false }
        return writeRecording(samples, named: recording.filename)
    }

    public func recognitionRecordings() -> [RecognitionRecording] {
        guard retention != .never, !hasPrivacyErasureRequest else { return [] }
        return readRecordingFiles().compactMap(\.recovery)
            .filter { keepsText(createdAt: $0.createdAt) && entry(id: $0.id) == nil }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func recognitionRecordingURL(_ recording: RecognitionRecording) -> URL? {
        guard !hasPrivacyErasureRequest, keepsText(createdAt: recording.createdAt), entry(id: recording.id) == nil else { return nil }
        let url = recordingsDirectory.appendingPathComponent(recording.filename)
        do {
            guard let directory = try fileInfo(recordingsDirectory) else { return nil }
            guard directory.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadUnknown) }
            return try recordingInfo(url) != nil ? url : nil
        } catch {
            cleanupFailed = true
            return nil
        }
    }

    public func deleteRecognitionRecording(_ recording: RecognitionRecording) -> Bool {
        guard let url = recognitionRecordingURL(recording) else { return false }
        do {
            let db = try? HistoryStorage(databaseURL, readOnly: true)
            try reconcileRecovery(recording, source: url, db: db, removeSource: true)
            return true
        } catch {
            cleanupFailed = true
            return false
        }
    }

    /// Save one transcript for this capture. Keep the recovery playable if saving fails.
    public func finishRecognitionRecording(_ recording: RecognitionRecording, text: String,
                                           duration: Double, modelName: String) -> Bool {
        guard !text.isEmpty, duration.isFinite, duration > 0,
              let source = recognitionRecordingURL(recording) else { return false }
        let row = TranscriptEntry(id: recording.id, text: text, createdAt: clock(),
                                  duration: duration, outcome: .notSent, insertionTargetName: nil,
                                  insertionTargetBundleIdentifier: nil, modelName: modelName)
        let destination = recordingsDirectory.appendingPathComponent("\(row.id.uuidString).wav")
        do {
            let (db, saved, _) = try prepare()
            guard saved, reconcileRecoveryRecordings(db: db, before: cutoff),
                  try !hasRecordingTranscript(row.id, in: db) else { return false }
            guard let original = try recordingInfo(source) else { return false }
            try fileManager.linkItem(at: source, to: destination)
            do {
                try db.transaction {
                    try db.insert(row)
                    try db.trim(cutoff: cutoff, limit: limit)
                }
            } catch {
                // Leave the source if rollback or removal fails. Reopen can still identify
                // both names as belonging to the same capture.
                if try !hasRecordingTranscript(row.id, in: db), let alias = try recordingInfo(destination),
                   sameInode(original, alias) {
                    try unlinkRecording(destination)
                }
                return false
            }
        } catch { return false }
        // The row now owns the canonical name. Normal upkeep can retry a failed unlink.
        try? unlinkRecording(source)
        bufferedIDs.insert(row.id)
        countDictation(words: text.split(whereSeparator: \.isWhitespace).count, seconds: duration, at: row.createdAt,
                       retention: retention, limit: limit == Int.max ? nil : limit)
        return true
    }

    private struct RecordingFile {
        let url: URL
        let info: stat
        var recovery: RecognitionRecording? { RecognitionRecording(filename: url.lastPathComponent) }
        var modified: (Int, Int) { (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec) }
    }

    private func fileInfo(_ url: URL) throws -> stat? {
        var info = stat()
        guard lstat(url.path, &info) != 0 else { return info }
        let error = errno
        if error == ENOENT { return nil }
        throw POSIXError(.init(rawValue: error) ?? .EIO)
    }

    private func recordingInfo(_ url: URL) throws -> stat? {
        guard let info = try fileInfo(url), info.st_mode & S_IFMT == S_IFREG else { return nil }
        return info
    }

    private func sameInode(_ first: stat, _ second: stat) -> Bool {
        (first.st_dev, first.st_ino) == (second.st_dev, second.st_ino)
    }

    private func unlinkRecording(_ url: URL) throws {
        guard unlink(url.path) != 0 else { return }
        let error = errno
        if error != ENOENT { throw POSIXError(.init(rawValue: error) ?? .EIO) }
    }

    private func hasRecordingTranscript(_ id: UUID, in db: HistoryStorage) throws -> Bool {
        try db.integer("SELECT EXISTS(SELECT 1 FROM history WHERE id=?)", [id.uuidString]) == 1
    }

    private func reconcileRecovery(_ recording: RecognitionRecording, source: URL, db: HistoryStorage?,
                                   removeSource: Bool) throws {
        // Use the unfiltered row, including rows about to expire. Age or a hidden page
        // cannot turn a committed recording into an uncommitted retry.
        let committed = try db.map { try hasRecordingTranscript(recording.id, in: $0) }
        if committed == true {
            try unlinkRecording(source)
            return
        }
        let canonical = recordingsDirectory.appendingPathComponent("\(recording.id.uuidString).wav")
        guard let original = try recordingInfo(source) else { return }
        if let alias = try recordingInfo(canonical), sameInode(original, alias) {
            guard committed == false else { throw CocoaError(.fileReadUnknown) }
            // Drop the alias first. If that fails, keep the identifying recovery name
            // so a later retry can still find and reconcile the pair.
            try unlinkRecording(canonical)
        }
        if removeSource { try unlinkRecording(source) }
    }

    private func reconcileRecoveryRecordings(db: HistoryStorage?, before cutoff: Double) -> Bool {
        do {
            var clean = true
            let files = try recordingFiles()
            for file in files {
                guard let recording = file.recovery else { continue }
                do {
                    try reconcileRecovery(recording, source: file.url, db: db,
                                          removeSource: recording.createdAt.timeIntervalSinceReferenceDate < cutoff)
                } catch { clean = false }
            }
            if files.count > Self.recordingLimit, clean { try trimRecordings() }
            return clean
        } catch { return false }
    }

    private func readRecordingFiles() -> [RecordingFile] {
        do { return try recordingFiles() }
        catch { cleanupFailed = true; return [] }
    }

    private func recordingFiles() throws -> [RecordingFile] {
        let directory = recordingsDirectory
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd == -1 {
            let error = errno
            if error == ENOENT { return [] }
            throw POSIXError(.init(rawValue: error) ?? .EIO)
        }
        guard let entries = fdopendir(fd) else {
            let error = errno
            close(fd)
            throw POSIXError(.init(rawValue: error) ?? .EIO)
        }
        defer { closedir(entries) }
        var files: [RecordingFile] = []
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                let error = errno
                if error == 0 { return files }
                throw POSIXError(.init(rawValue: error) ?? .EIO)
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                String(validatingCString: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            guard let name else { continue }
            guard name.hasSuffix(".wav"),
                  RecognitionRecording(filename: name) != nil || UUID(uuidString: String(name.dropLast(4))) != nil else { continue }
            var info = stat()
            if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                let error = errno
                if error == ENOENT { continue } // It was removed after reading the directory entry.
                throw POSIXError(.init(rawValue: error) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFREG else { continue }
            files.append(RecordingFile(url: directory.appendingPathComponent(name), info: info))
        }
    }

    private func trimRecordings(keeping newest: URL? = nil) throws {
        let files = try recordingFiles()
        for file in files.sorted(by: {
            if $0.url == newest { return $1.url != newest }
            if $1.url == newest { return false }
            return ($0.modified.0, $0.modified.1, $0.url.lastPathComponent) >
                   ($1.modified.0, $1.modified.1, $1.url.lastPathComponent)
        }).dropFirst(Self.recordingLimit) {
            try unlinkRecording(file.url)
        }
    }

    private func writeRecording(_ samples: [Float], named name: String, savedAt: Date? = nil) -> Bool {
        guard !samples.isEmpty, samples.count <= Int((UInt32.max - 36) / 2) else { return false }
        let dataSize = UInt32(samples.count * 2)
        var wav = Data("RIFF".utf8)
        withUnsafeBytes(of: (36 + dataSize).littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "WAVEfmt ".utf8)
        let format: [UInt32] = [16, 0x0001_0001, 16_000, 32_000, 0x0010_0002]
        format.map(\.littleEndian).withUnsafeBytes { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataSize.littleEndian) { wav.append(contentsOf: $0) }
        let pcm = samples.map { input in
            let sample = input.isFinite ? input : 0
            return Int16(clamping: Int(min(1, max(-1, sample)) * 32_768)).littleEndian
        }
        pcm.withUnsafeBytes { wav.append(contentsOf: $0) }

        let url = recordingsDirectory.appendingPathComponent(name)
        do {
            try fileManager.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
            let files = try recordingFiles()
            if files.count >= Self.recordingLimit {
                // Remove any prior aliases before considering either name for eviction.
                let db = try? HistoryStorage(databaseURL, readOnly: true)
                guard reconcileRecoveryRecordings(db: db, before: cutoff) else {
                    cleanupFailed = true
                    return false
                }
            }
            try wav.write(to: url, options: .atomic)
            if let savedAt {
                do { try fileManager.setAttributes([.modificationDate: savedAt], ofItemAtPath: url.path) }
                catch {
                    try unlinkRecording(url)
                    throw error
                }
            }
            do { try trimRecordings(keeping: savedAt == nil ? url : nil) }
            catch {
                try unlinkRecording(url)
                throw error
            }
        } catch {
            cleanupFailed = true
            return false
        }
        return true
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
        var sourceComplete = true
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
        case json, lines:
            guard let url = histories.first, let input = try library.readSources([url])[url]?.get(),
                  input.complete || retention == .never else { throw CocoaError(.fileReadCorruptFile) }
            sourceComplete = input.complete
            rows = url == lines ? input.rows.reversed() : input.rows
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
        let baseline: (Set<UUID>) -> Estimate = { pendingIDs in
            var totals: [String: DailyTotal] = [:]
            var complete = sourceComplete
            for row in rows where !pendingIDs.contains(row.id) && !library.add(row, to: &totals) { complete = false }
            return (totals, complete)
        }
        if !library.saveTotals(writeOptions: [], seeding: baseline) {
            guard retention == .never, library.totalsNeedRecovery, library.recoverTotals(writeOptions: [], seeding: baseline)
            else { throw CocoaError(.fileWriteUnknown) }
        }
        if retention == .never, try library.dataIfPresent(source.appendingPathComponent(Self.privacyErasureFileName)) == Self.incompleteErasureMarker {
            try library.markTotalsIncomplete(writeOptions: [])
        }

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
