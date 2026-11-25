import Darwin
import Foundation
import SQLite3

public final class Library {
    private let directory: URL
    private let clock: @Sendable () -> Date
    private let files = FileManager.default
    private let dayFormatter = DateFormatter()
    private var db: HistoryStorage?
    private var retention: HistoryRetention = .forever
    private var observedCutoff = -Double.infinity
    private var historyVersion = 0
    private var pages: [Int: [TranscriptEntry]] = [:]
    private var pending: [Save] = []
    private enum Save {
        case dictation(TranscriptEntry, [Float], retry: Bool)
        case totals(String, DailyTotal)
        case failed(RecognitionRecording, [Float])
    }

    public static let pageSize = 32
    public private(set) var cleanupFailed = false
    public var appendFailed: Bool { !pending.isEmpty }
    public var recordingsDirectory: URL { file("Recordings") }
    private var databaseURL: URL { file("history.sqlite3") }

    public init(directory: URL, clock: @escaping @Sendable () -> Date = { .now }) {
        self.directory = directory
        self.clock = clock
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.calendar = Calendar(identifier: .gregorian)
        dayFormatter.timeZone = .autoupdatingCurrent
        dayFormatter.dateFormat = "yyyy-MM-dd"
    }

    private func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
    private func wav(_ id: UUID) -> URL { recordingsDirectory.appendingPathComponent("\(id.uuidString).wav") }
    private func remove(_ url: URL) throws {
        do { try files.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    private func listing(_ url: URL) throws -> [URL] {
        do { return try files.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey]) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return [] }
    }

    private struct LegacyDailyTotals: Decodable {
        let pending: [String: DailyTotal]?
        let commit: [String: DailyTotal]?
    }

    private struct LegacyEntry: Decodable {
        let value: TranscriptEntry?
        init(from decoder: Decoder) { value = try? TranscriptEntry(from: decoder) }
    }

    private func open() throws -> HistoryStorage {
        if let db { return db }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let db = try HistoryStorage(databaseURL)
        let version = try db.integer("PRAGMA user_version")
        guard version == 0 || version == 1 || version == 2 else { throw CocoaError(.fileReadUnknown) }
        if version < 2 {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            func read(_ name: String) -> Data? { try? Data(contentsOf: file(name)) }
            let main = read("daily-totals.json").flatMap { try? decoder.decode([String: DailyTotal].self, from: $0) }
            let retry = version == 1 ? read("daily-totals-retry.json")
                .flatMap { try? decoder.decode(LegacyDailyTotals.self, from: $0) } : nil
            func history(_ name: String) throws -> Data? {
                do { return try Data(contentsOf: file(name)) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
            }
            var source: URL?
            // A reader must block the upgrade before it renames any recording.
            try db.transaction("EXCLUSIVE") {
                try db.create()
                if version == 0 {
                    if let lines = try history("history.jsonl") {
                        source = file("history.jsonl")
                        for line in lines.split(separator: 0x0A) {
                            if let row = try? decoder.decode(TranscriptEntry.self, from: line) { try db.insert(row) }
                        }
                    } else if let json = try history("history.json") {
                        source = file("history.json")
                        for row in (try? decoder.decode([LegacyEntry].self, from: json))?.reversed() ?? [] {
                            if let entry = row.value { try db.insert(entry) }
                        }
                    }
                }
                if let main {
                    // An old commit is an absolute snapshot and may already match the main file.
                    let totals = retry?.commit ?? main
                    for (day, total) in totals { try db.add(total, day: day) }
                } else {
                    var totals: [String: DailyTotal] = [:]
                    try db.run("SELECT \(HistoryStorage.columns) FROM history") {
                        let (day, total) = contribution(try HistoryStorage.entry($0))
                        var prior = totals[day, default: .init(words: 0, seconds: 0, dictations: 0)]
                        prior.words += total.words
                        prior.seconds += total.seconds
                        prior.dictations += total.dictations
                        totals[day] = prior
                        return true
                    }
                    for (day, total) in totals { try db.add(total, day: day) }
                }
                for (day, total) in retry?.pending ?? [:] { try db.add(total, day: day) }
                if version == 1 {
                    for url in try listing(recordingsDirectory) {
                        guard let recording = Self.legacyRecording(url.lastPathComponent) else { continue }
                        if files.fileExists(atPath: wav(recording.id).path) { try remove(url) }
                        else { try files.moveItem(at: url, to: wav(recording.id)) }
                        try db.run("INSERT OR IGNORE INTO failed SELECT ?,? WHERE NOT EXISTS (SELECT 1 FROM history WHERE id=?)",
                                   [recording.id.uuidString, recording.createdAt.timeIntervalSinceReferenceDate, recording.id.uuidString])
                    }
                    try db.run("DROP TABLE IF EXISTS history_source")
                    try db.run("DROP TABLE IF EXISTS history_erasure")
                }
                try db.run("PRAGMA user_version=2")
            }
            if let source { _ = rename(source.path, file("history-migrated.json").path) }
            try? remove(file("daily-totals.json"))
            try? remove(file("daily-totals-retry.json"))
        }
        self.db = db
        return db
    }

    private static func legacyRecording(_ filename: String) -> RecognitionRecording? {
        guard filename.hasPrefix("recovery-"), filename.hasSuffix(".wav") else { return nil }
        let tail = filename.dropFirst("recovery-".count).dropLast(4)
        guard let id = UUID(uuidString: String(tail.prefix(36))), tail.dropFirst(36).first == "-",
              let time = Double(tail.dropFirst(37)), time.isFinite else { return nil }
        return .init(id: id, createdAt: Date(timeIntervalSinceReferenceDate: time))
    }

    private func contribution(_ row: TranscriptEntry) -> (String, DailyTotal) {
        (dayFormatter.string(from: row.createdAt),
         .init(words: row.text.split(whereSeparator: \.isWhitespace).count, seconds: row.duration, dictations: 1))
    }

    private func clockCutoff(_ now: Date) -> Double {
        if retention == .never { return .infinity }
        return retention.cutoff(from: now)?.timeIntervalSinceReferenceDate ?? -.infinity
    }

    private var cutoff: Double {
        observedCutoff = max(observedCutoff, clockCutoff(clock()))
        return observedCutoff
    }

    public func keepsText(createdAt date: Date) -> Bool { date.timeIntervalSinceReferenceDate >= cutoff }

    @discardableResult
    public func load(retention: HistoryRetention = .forever, now: Date? = nil) -> [TranscriptEntry] {
        prune(retention: retention, now: now)
        return page(at: 0)
    }

    public func page(at offset: Int) -> [TranscriptEntry] {
        guard offset >= 0 else { return [] }
        let start = offset / Self.pageSize * Self.pageSize
        let cutoff = cutoff
        if let page = pages[start] { return Array(page.prefix { $0.createdAt.timeIntervalSinceReferenceDate >= cutoff }) }
        guard let page = try? db?.entries("WHERE created>=? \(HistoryStorage.order) LIMIT ? OFFSET ?", [cutoff, Self.pageSize, start]) else { return [] }
        if pages.count == 8 { pages.removeAll(keepingCapacity: true) }
        pages[start] = page
        return page
    }

    public var count: Int { index(before: .init(timeIntervalSinceReferenceDate: -.infinity)) }
    public func index(before date: Date) -> Int {
        (try? db?.integer("SELECT count(*) FROM history WHERE created>=?", [max(cutoff, date.timeIntervalSinceReferenceDate)])) ?? 0
    }

    public func entry(number: Int) -> TranscriptEntry? { try? db?.entries("WHERE seq=? AND created>=?", [number, cutoff]).first }
    public func entry(id: UUID) -> TranscriptEntry? { try? db?.entries("WHERE id=? AND created>=?", [id.uuidString, cutoff]).first }
    public func contains(_ entry: TranscriptEntry) -> Bool { self.entry(id: entry.id) == entry }

    public func nextExpiry(alsoKeeping deleted: [DeletedTranscript] = []) -> Date? {
        guard retention == .oneMonth || retention == .threeMonths else { return nil }
        var oldest: Date?
        try? db?.run("SELECT min(created) FROM (SELECT min(created) AS created FROM history UNION ALL SELECT min(created) FROM failed)") {
            if sqlite3_column_type($0, 0) != SQLITE_NULL { oldest = Date(timeIntervalSinceReferenceDate: sqlite3_column_double($0, 0)) }
            return false
        }
        let candidates = deleted.map(\.createdAt) + [oldest].compactMap { $0 }
        guard let date = candidates.min() else { return nil }
        if !keepsText(createdAt: date) { return cleanupFailed && deleted.allSatisfy { keepsText(createdAt: $0.createdAt) } ? nil : clock() }
        return retention.expiry(of: date)
    }

    public func expireHistory(scheduledFor deadline: Date? = nil) {
        if let deadline, deadline <= clock() { observedCutoff = max(observedCutoff, clockCutoff(deadline)) }
        prune(retention: retention)
    }

    public struct SearchHit: Equatable, Sendable {
        public let number: Int
        public let date: Date
    }

    public nonisolated(nonsending) func search(_ query: String) async -> [SearchHit] {
        let url = databaseURL, cutoff = cutoff, version = historyVersion
        guard cutoff != .infinity else { return [] }
        let task = Task.detached(priority: .userInitiated) { @Sendable in
            Library.matches(query, database: url, cutoff: cutoff)
        }
        let hits = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, version == historyVersion else { return [] }
        let latest = self.cutoff
        if hits.last?.date.timeIntervalSinceReferenceDate ?? .infinity >= latest { return hits }
        return Array(hits.prefix { $0.date.timeIntervalSinceReferenceDate >= latest })
    }

    private static func matches(_ query: String, database: URL, cutoff: Double) -> [SearchHit] {
        guard !query.isEmpty, let reader = try? HistoryStorage(database, readOnly: true) else { return [] }
        let asciiQuery = query.utf8.count == query.utf16.count
        var needle = query.lowercased()
        return needle.withUTF8 { needle in
            (try? reader.scan("body", cutoff: cutoff, limit: .max, batchSize: 512, into: [SearchHit](), read: {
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

    public func totals() -> [String: DailyTotal] {
        var totals: [String: DailyTotal] = [:]
        try? db?.run("SELECT day,words,seconds,dictations FROM totals") {
            if let day = HistoryStorage.text($0, 0) {
                totals[day] = .init(words: Int(sqlite3_column_int64($0, 1)), seconds: sqlite3_column_double($0, 2),
                                    dictations: Int(sqlite3_column_int64($0, 3)))
            }
            return true
        }
        return totals
    }

    @discardableResult
    public func append(_ entry: TranscriptEntry, samples: [Float] = [], retention: HistoryRetention = .forever,
                       now: Date? = nil, retainingText: Bool = true) -> Bool {
        save(retainingText ? .dictation(entry, samples, retry: false) : totalsOnly(entry), retention: retention, now: now)
    }

    private func totalsOnly(_ row: TranscriptEntry) -> Save {
        let (day, total) = contribution(row)
        return .totals(day, total)
    }

    private func save(_ item: Save, retention: HistoryRetention, now: Date? = nil) -> Bool {
        pending.append(item)
        prune(retention: retention, now: now)
        return pending.isEmpty
    }

    private func flush(_ db: HistoryStorage, before cutoff: Double) {
        pending = pending.filter { item in
            do {
                try db.transaction {
                    switch item {
                    case let .dictation(entry, samples, retry):
                        if retry { try db.run("DELETE FROM failed WHERE id=?", [entry.id.uuidString]) }
                        if entry.createdAt.timeIntervalSinceReferenceDate >= cutoff {
                            if !samples.isEmpty { try? writeRecording(samples, id: entry.id) }
                            try db.insert(entry)
                        }
                        let (day, total) = contribution(entry)
                        try db.add(total, day: day)
                    case let .totals(day, total):
                        try db.add(total, day: day)
                    case let .failed(recording, samples):
                        guard recording.createdAt.timeIntervalSinceReferenceDate >= cutoff else { return }
                        try writeRecording(samples, id: recording.id)
                        try db.run("INSERT INTO failed VALUES (?,?)", [recording.id.uuidString, recording.createdAt.timeIntervalSinceReferenceDate])
                    }
                }
                return false
            } catch { return true }
        }
    }

    public func prune(retention: HistoryRetention, now: Date? = nil) {
        if self.retention != retention { observedCutoff = -.infinity }
        self.retention = retention
        observedCutoff = max(observedCutoff, clockCutoff(now ?? clock()))
        if retention == .never { clearHistory(); return }
        let cutoff = cutoff
        cleanupFailed = !mutate { db in
            flush(db, before: cutoff)
            if retention != .forever { try remove(file("history-migrated.json")) }
            try db.transaction {
                try db.run("DELETE FROM history WHERE created < ?", [cutoff])
                try db.run("DELETE FROM failed WHERE created < ?", [cutoff])
                var kept: [(URL, Date)] = []
                for url in try listing(recordingsDirectory) where url.pathExtension.lowercased() == "wav" {
                    let id = url.deletingPathExtension().lastPathComponent
                    if try db.integer("SELECT EXISTS(SELECT 1 FROM history WHERE id=? UNION ALL SELECT 1 FROM failed WHERE id=?)", [id, id]) == 0 {
                        try remove(url)
                    } else {
                        let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
                        kept.append((url, date))
                    }
                }
                let excess = kept.sorted { $0.1 == $1.1 ? $0.0.lastPathComponent > $1.0.lastPathComponent : $0.1 > $1.1 }.dropFirst(20)
                for (url, _) in excess {
                    try db.run("DELETE FROM failed WHERE id=?", [url.deletingPathExtension().lastPathComponent])
                    try remove(url)
                }
            }
        }
    }

    @discardableResult
    public func clearHistory() -> Bool {
        pending = pending.compactMap {
            switch $0 {
            case let .dictation(row, _, _): totalsOnly(row)
            case .failed: nil
            case .totals: $0
            }
        }
        cleanupFailed = !mutate { db in
            flush(db, before: .infinity)
            try db.transaction {
                try db.run("DELETE FROM history")
                try db.run("DELETE FROM failed")
            }
            try remove(recordingsDirectory)
            for url in try listing(directory) {
                let name = url.lastPathComponent
                if ["history-migrated.json", "history.json", "history.jsonl"].contains(name)
                    || (name.hasPrefix("history-corrupt-") && url.pathExtension == "json") { try remove(url) }
            }
        }
        return !cleanupFailed
    }

    private func mutate(_ work: (HistoryStorage) throws -> Void) -> Bool {
        defer { pages.removeAll(keepingCapacity: true); historyVersion += 1 }
        do { try work(open()); return true }
        catch { return false }
    }

    public struct DeletedTranscript: Equatable {
        let entry: TranscriptEntry
        let number: Int
        public var createdAt: Date { entry.createdAt }
    }

    public func change(_ entry: TranscriptEntry, text: String) -> Bool { modify(entry, text: text) != nil }
    public func delete(_ entry: TranscriptEntry) -> DeletedTranscript? {
        modify(entry, text: nil).map { DeletedTranscript(entry: entry, number: $0) }
    }

    private func modify(_ entry: TranscriptEntry, text: String?) -> Int? {
        guard keepsText(createdAt: entry.createdAt) else { return nil }
        let id = entry.id.uuidString
        var number = 0
        let changed = mutate { db in
            try db.transaction {
                guard try db.entries("WHERE id=?", [id]) == [entry] else { throw CocoaError(.fileWriteUnknown) }
                number = try db.integer("SELECT seq FROM history WHERE id=?", [id])
                if let text { try db.run("UPDATE history SET body=? WHERE seq=?", [text, number]) }
                else { try db.run("DELETE FROM history WHERE seq=?", [number]) }
            }
        }
        return changed ? number : nil
    }

    public func restore(_ deletions: [DeletedTranscript]) -> Bool {
        mutate { db in
            try db.transaction {
                for deletion in deletions where keepsText(createdAt: deletion.createdAt) {
                    guard try db.integer("SELECT EXISTS(SELECT 1 FROM history WHERE id=?)", [deletion.entry.id.uuidString]) == 0
                    else { throw CocoaError(.fileWriteUnknown) }
                    try db.insert(deletion.entry, number: deletion.number)
                }
            }
        }
    }

    public func recognitionRecordings() -> [RecognitionRecording] {
        ((try? db?.recordings(cutoff)) ?? []).filter { files.fileExists(atPath: wav($0.id).path) }
    }

    public func recognitionRecordingURL(_ recording: RecognitionRecording) -> URL? {
        recognitionRecordings().contains(recording) ? wav(recording.id) : nil
    }

    public func keepRecognitionRecording(_ samples: [Float], id: UUID, at date: Date) -> Bool {
        guard !samples.isEmpty, keepsText(createdAt: date) else { return false }
        _ = save(.failed(.init(id: id, createdAt: date), samples), retention: retention)
        return recognitionRecordings().contains { $0.id == id }
    }

    public func deleteRecognitionRecording(_ recording: RecognitionRecording) -> Bool {
        guard let url = recognitionRecordingURL(recording) else { return false }
        return mutate { db in
            try db.transaction { try db.run("DELETE FROM failed WHERE id=?", [recording.id.uuidString]) }
            pending.removeAll { item in
                if case let .dictation(row, _, true) = item { return row.id == recording.id }
                return false
            }
            do { try remove(url) }
            catch { cleanupFailed = true; throw error }
        }
    }

    public func hasPendingRecognitionRetry(_ recording: RecognitionRecording) -> Bool {
        pending.contains { item in
            if case let .dictation(row, _, true) = item { return row.id == recording.id }
            return false
        }
    }

    public func finishRecognitionRecording(_ recording: RecognitionRecording, text: String,
                                           duration: Double, modelName: String) -> Bool {
        guard recognitionRecordingURL(recording) != nil, !text.isEmpty, duration.isFinite, duration > 0 else { return false }
        if hasPendingRecognitionRetry(recording) { prune(retention: retention) }
        else {
            let row = TranscriptEntry(id: recording.id, text: text, createdAt: clock(),
                                      duration: duration, outcome: .notSent, insertionTargetName: nil,
                                      insertionTargetBundleIdentifier: nil, modelName: modelName)
            _ = save(.dictation(row, [], retry: true), retention: retention)
        }
        return entry(id: recording.id) != nil
    }

    private func writeRecording(_ samples: [Float], id: UUID) throws {
        guard samples.count <= Int((UInt32.max - 36) / 2) else { throw CocoaError(.fileWriteUnknown) }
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
        try files.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        try wav.write(to: self.wav(id), options: .atomic)
    }
}
