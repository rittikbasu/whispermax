import Foundation
import os
import Testing
@testable import Engine

private struct HistoryFixture {
    let files = FileManager.default
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let encoder = JSONEncoder()
    var library: Library { Library(directory: directory, clock: { [now] in now }) }
    var database: URL { url("history.sqlite3") }

    init() throws {
        encoder.dateEncodingStrategy = .iso8601
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func remove() { try? files.removeItem(at: directory) }
    func url(_ name: String) -> URL { directory.appendingPathComponent(name) }
    func wav(_ id: UUID) -> URL { url("Recordings/\(id.uuidString).wav") }
    func exists(_ name: String) -> Bool { files.fileExists(atPath: url(name).path) }
    func row(_ text: String = "Two words", date: Date? = nil) -> TranscriptEntry {
        .init(id: UUID(), text: text, createdAt: date ?? now, duration: 1.5, outcome: .pasted,
              insertionTargetName: nil, insertionTargetBundleIdentifier: nil, modelName: "Fixture")
    }
    func v1(_ row: TranscriptEntry) throws {
        let db = try HistoryStorage(database)
        try db.transaction {
            try db.create()
            try db.run("DROP TABLE totals")
            try db.run("DROP TABLE failed")
            try db.insert(row)
            try db.run("PRAGMA user_version=1")
        }
    }
}

@Test func transcriptAndTotalsRollBackTogether() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library
    library.load()
    let db = try HistoryStorage(f.database)
    try db.run("CREATE TRIGGER reject_total BEFORE INSERT ON totals BEGIN SELECT RAISE(ABORT,'fixture'); END")
    let row = f.row()
    #expect(!library.append(row, samples: [0.25]))
    #expect(library.appendFailed && library.count == 0 && library.totals().isEmpty)
    #expect(try db.integer("SELECT count(*) FROM history") == 0)
    try db.run("DROP TRIGGER reject_total")
    library.prune(retention: .forever)
    #expect(!library.appendFailed && library.page(at: 0) == [row])
    #expect(library.totals().values.first == DailyTotal(words: 2, seconds: 1.5, dictations: 1))
    #expect(try Data(contentsOf: f.wav(row.id)).starts(with: "RIFF".utf8))
}

@Test(arguments: [false, true])
func aWriteLockKeepsTextAndSamplesInMemory(retryOnNextSave: Bool) throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library
    library.load()
    let other = try HistoryStorage(f.database)
    try other.run("BEGIN IMMEDIATE")
    let first = f.row("Buffered transcript")
    let second = f.row("Next transcript", date: f.now + 1)
    #expect(!library.append(first, samples: [0.5]))
    #expect(library.appendFailed && library.count == 0 && library.totals().isEmpty)
    try other.run("ROLLBACK")
    if retryOnNextSave { #expect(library.append(second)) }
    else { library.prune(retention: .forever) }
    #expect(!library.appendFailed && !library.cleanupFailed)
    let reopened = f.library
    #expect(reopened.load() == (retryOnNextSave ? [second, first] : [first]))
    #expect(reopened.totals().values.first?.dictations == (retryOnNextSave ? 2 : 1))
    let pcm = try Data(contentsOf: f.wav(first.id))
    #expect(pcm.starts(with: "RIFF".utf8) && pcm.suffix(2) == Data([0, 64]))
}

@Test func editsAndUndoPreserveOrderAndOriginalTotals() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library
    let first = f.row(), newest = f.row("Second")
    library.append(first)
    library.append(newest)
    let totals = library.totals()
    #expect(totals.values.first == DailyTotal(words: 3, seconds: 3, dictations: 2))
    #expect(library.change(first, text: "Longer edited transcript"))
    let edited = try #require(library.entry(id: first.id))
    #expect(edited.text == "Longer edited transcript")
    let undo = try #require(library.delete(edited))
    #expect(library.page(at: 0) == [newest] && library.totals() == totals)
    #expect(library.restore([undo]))
    #expect(!library.restore([undo]))
    #expect(library.page(at: 0) == [newest, edited] && library.totals() == totals)
}

@Test func agePruneRemovesExpiredTextAndBothKindsOfAudio() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let clock = OSAllocatedUnfairLock(initialState: f.now)
    let library = Library(directory: f.directory, clock: { clock.withLock { $0 } })
    let cutoff = try #require(HistoryRetention.oneMonth.cutoff(from: f.now))
    let expired = f.row("Expired row", date: cutoff - 1)
    let boundary = f.row("Boundary row", date: cutoff)
    let failed = UUID()
    library.append(expired, samples: [0.25])
    library.append(boundary, samples: [0.25])
    #expect(library.keepRecognitionRecording([0.5], id: failed, at: cutoff))
    let totals = library.totals()
    #expect(library.load(retention: .oneMonth) == [boundary])
    #expect(library.recognitionRecordings().map(\.id) == [failed])
    #expect(!f.files.fileExists(atPath: f.wav(expired.id).path))
    #expect(library.nextExpiry() == f.now + 0.001)
    clock.withLock { [now = f.now] in $0 = now + 1 }
    #expect(library.page(at: 0).isEmpty && library.recognitionRecordings().isEmpty)
    library.expireHistory()
    #expect(library.totals() == totals)
    #expect(try f.files.contentsOfDirectory(atPath: library.recordingsDirectory.path).isEmpty)
    #expect(f.library.load().isEmpty)
}

@Test func failedRecordingRetriesWithSameIDAndOneTotal() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library, id = UUID()
    #expect(library.keepRecognitionRecording([0.25], id: id, at: f.now))
    let failed = try #require(library.recognitionRecordings().first)
    let url = try #require(library.recognitionRecordingURL(failed))
    let bytes = try Data(contentsOf: url)
    #expect(url == f.wav(id) && library.totals().isEmpty)
    let other = try HistoryStorage(f.database)
    try other.run("BEGIN IMMEDIATE")
    #expect(!library.finishRecognitionRecording(failed, text: "recovered words", duration: 1, modelName: "Fixture"))
    #expect(library.hasPendingRecognitionRetry(failed) && library.recognitionRecordings() == [failed])
    #expect(library.totals().isEmpty && library.entry(id: id) == nil)
    try other.run("ROLLBACK")
    library.prune(retention: .forever)
    #expect(library.recognitionRecordings().isEmpty)
    #expect(library.entry(id: id)?.text == "recovered words")
    #expect(library.totals().values.first == DailyTotal(words: 2, seconds: 1, dictations: 1))
    #expect(try Data(contentsOf: url) == bytes)
    #expect(!library.deleteRecognitionRecording(failed))
    #expect(try Data(contentsOf: url) == bytes)
    let discarded = UUID()
    #expect(library.keepRecognitionRecording([0.25], id: discarded, at: f.now))
    let otherRecording = try #require(library.recognitionRecordings().first)
    #expect(library.deleteRecognitionRecording(otherRecording))
    #expect(!f.files.fileExists(atPath: f.wav(discarded).path))
}

@Test func pruneRemovesOrphansAndKeepsNewestTwentyWAVsAcrossBothTables() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library
    let oldest = UUID(), stillInHistory = f.row()
    #expect(library.keepRecognitionRecording([0.25], id: oldest, at: f.now))
    library.append(stillInHistory, samples: [0.25])
    for (id, date) in [(oldest, f.now - 2), (stillInHistory.id, f.now - 1)] {
        try f.files.setAttributes([.modificationDate: date], ofItemAtPath: f.wav(id).path)
    }
    for _ in 0..<20 { #expect(library.keepRecognitionRecording([0.5], id: UUID(), at: f.now)) }
    let orphan = f.url("Recordings/unknown.wav")
    try Data("synthetic orphan".utf8).write(to: orphan)
    library.prune(retention: .forever)
    #expect(!f.files.fileExists(atPath: orphan.path))
    #expect(!f.files.fileExists(atPath: f.wav(oldest).path) && !f.files.fileExists(atPath: f.wav(stillInHistory.id).path))
    #expect(library.entry(id: stillInHistory.id) == stillInHistory)
    #expect(try f.files.contentsOfDirectory(atPath: library.recordingsDirectory.path).count == 20)
    #expect(try HistoryStorage(f.database).integer("SELECT count(*) FROM failed") == 20)
}

@Test(arguments: [false, true])
func clearAndNeverPurgeEveryLegacyFileAndKeepTotals(never: Bool) throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library, row = f.row()
    library.append(row, samples: [0.5])
    #expect(library.keepRecognitionRecording([0.25], id: UUID(), at: f.now))
    let names = ["history.json", "history.jsonl", "history-migrated.json", "history-corrupt-20261122-120000.json"]
    for name in names { try Data("synthetic old text".utf8).write(to: f.url(name)) }
    let totals = library.totals()
    if never { #expect(library.load(retention: .never).isEmpty && !library.cleanupFailed) }
    else { #expect(library.clearHistory()) }
    #expect(names.allSatisfy { !f.exists($0) } && !f.exists("Recordings"))
    #expect(library.count == 0 && library.recognitionRecordings().isEmpty && library.totals() == totals)
    let followup = f.row("New dictation")
    library.append(followup, retention: never ? .never : .forever)
    #expect(library.entry(id: followup.id) == (never ? nil : followup))
    #expect(library.totals().values.first?.dictations == 2)
    #expect(try Data(contentsOf: f.database).range(of: Data(row.text.utf8)) == nil)
}

@Test(arguments: ["pending", "committed", "unapplied", "missing", "unreadable"])
func upgradesVersionOneTotalsAndRecoveryFiles(mode: String) throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let row = f.row()
    try f.v1(row)
    let day = "2026-05-09", main = DailyTotal(words: 30, seconds: 9, dictations: 5)
    let pending = DailyTotal(words: 3, seconds: 2, dictations: 1)
    let committed = DailyTotal(words: 33, seconds: 11, dictations: 6)
    struct Sidecar: Encodable {
        var pending: [String: DailyTotal]? = nil
        var commit: [String: DailyTotal]? = nil
        var pendingIDs: [UUID]? = nil
    }

    if mode == "unreadable" { try Data("broken".utf8).write(to: f.url("daily-totals.json")) }
    else if mode != "missing" {
        try f.encoder.encode([day: mode == "committed" ? committed : main]).write(to: f.url("daily-totals.json"))
        let retry = mode == "pending" ? Sidecar(pending: [day: pending], pendingIDs: [UUID()])
            : Sidecar(commit: [day: committed])
        try f.encoder.encode(retry).write(to: f.url("daily-totals-retry.json"))
    }
    let id = UUID()
    let old = "Recordings/recovery-\(id.uuidString)-\(f.now.timeIntervalSinceReferenceDate).wav"
    try f.files.createDirectory(at: f.url("Recordings"), withIntermediateDirectories: true)
    try Data("synthetic recording".utf8).write(to: f.url(old))
    let library = f.library
    #expect(library.load() == [row])
    #expect(library.recognitionRecordings().map(\.id) == [id] && !f.exists(old))
    #expect(try Data(contentsOf: f.wav(id)) == Data("synthetic recording".utf8))
    let expected = mode == "missing" || mode == "unreadable" ? DailyTotal(words: 2, seconds: 1.5, dictations: 1) : committed
    #expect(library.totals().count == 1 && library.totals().values.first == expected)
    #expect(!f.exists("daily-totals.json") && !f.exists("daily-totals-retry.json"))
    let reopened = f.library
    #expect(reopened.load() == [row] && reopened.totals() == library.totals())
    #expect(try HistoryStorage(f.database).integer("PRAGMA user_version") == 2)
}

@Test(arguments: ["jsonl", "json"])
func importsVersionZeroAndSkipsOneCorruptEntry(format: String) throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let first = f.row("First line"), second = f.row("Second line")
    let a = try f.encoder.encode(first), b = try f.encoder.encode(second)
    let name = "history.\(format)"
    if format == "jsonl" {
        try (a + Data("\nnot-json\n".utf8) + b).write(to: f.url(name))
        try Data("[]".utf8).write(to: f.url("history.json"))
    } else {
        try (Data("[".utf8) + b + Data(",{}, ".utf8) + a + Data("]".utf8)).write(to: f.url(name))
        try f.encoder.encode(["2026-05-09": DailyTotal(words: 50, seconds: 30, dictations: 8)])
            .write(to: f.url("daily-totals.json"))
    }
    let library = f.library
    #expect(library.load() == [second, first])
    #expect(library.totals().values.first?.dictations == (format == "jsonl" ? 2 : 8))
    #expect(!f.exists(name) && f.exists("history-migrated.json"))
    #expect(f.library.load() == [second, first])
}

@Test @MainActor func searchPagesAcrossAReopenAndRespectsLiveCutoff() async throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let cutoff = try #require(HistoryRetention.oneMonth.cutoff(from: f.now))
    let rows = [f.row("Café vintage", date: cutoff)] + (0..<512).map { f.row("Other row \($0)", date: f.now + Double($0)) }
    let data = try rows.reduce(into: Data()) { $0.append(try f.encoder.encode($1)); $0.append(0x0A) }
    try data.write(to: f.url("history.jsonl"))
    let clock = OSAllocatedUnfairLock(initialState: f.now)
    let library = Library(directory: f.directory, clock: { clock.withLock { $0 } })
    #expect(library.load(retention: .oneMonth).count == Library.pageSize)
    #expect(library.count == 513 && library.page(at: 512) == Array(rows.prefix(1)))
    let reopened = f.library
    #expect(reopened.load().count == Library.pageSize)
    let hits = await reopened.search("CAFE VINTAGE")
    #expect(hits.compactMap { reopened.entry(number: $0.number) } == [rows[0]])
    clock.withLock { [now = f.now] in $0 = now + 1 }
    #expect(await library.search("CAFE VINTAGE").isEmpty && library.page(at: 512).isEmpty)
}
@Test func calendarExpiryAgreesWithReadsThroughMissingAndRepeatedHours() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    let parser = ISO8601DateFormatter()
    func date(_ text: String) -> Date { parser.date(from: text)! }
    let retention = HistoryRetention.oneMonth
    let spring = date("2026-03-08T07:30:00Z")
    let springBoundary = date("2026-04-08T06:30:00Z")
    #expect(retention.expiry(of: spring, calendar: calendar) == springBoundary + 0.001)
    #expect(retention.cutoff(from: springBoundary, calendar: calendar) == spring)
    for now in [springBoundary + 0.001, date("2026-04-08T07:00:00Z"), date("2026-04-08T07:30:00Z")] {
        #expect(try #require(retention.cutoff(from: now, calendar: calendar)) > spring)
    }

    // The two local 01:30s are an hour apart and must expire an hour apart.
    let first = date("2026-11-01T05:30:00Z"), second = date("2026-11-01T06:30:00Z")
    let firstDeadline = try #require(retention.expiry(of: first, calendar: calendar))
    let secondDeadline = try #require(retention.expiry(of: second, calendar: calendar))
    #expect(secondDeadline.timeIntervalSince(firstDeadline) == 3600)
    #expect(try #require(retention.cutoff(from: firstDeadline, calendar: calendar)) > first)
    #expect(try #require(retention.cutoff(from: firstDeadline, calendar: calendar)) < second)
    #expect(try #require(retention.cutoff(from: secondDeadline, calendar: calendar)) > second)
    let beforeFold = try #require(retention.cutoff(from: date("2026-11-01T05:59:59Z"), calendar: calendar))
    let afterFold = try #require(retention.cutoff(from: date("2026-11-01T06:00:00Z"), calendar: calendar))
    #expect(afterFold.timeIntervalSince(beforeFold) == 1)
}

@Test func neverHidesRowsWhileLockedAndPurgesOnNextOpen() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library, row = f.row()
    library.append(row, samples: [0.5])
    let totals = library.totals()
    let other = try HistoryStorage(f.database)
    try other.run("BEGIN IMMEDIATE")
    #expect(library.load(retention: .never).isEmpty && library.cleanupFailed)
    #expect(f.files.fileExists(atPath: f.wav(row.id).path))
    try other.run("ROLLBACK")
    let reopened = f.library
    #expect(reopened.load(retention: .never).isEmpty && !reopened.cleanupFailed)
    #expect(reopened.totals() == totals && !f.exists("Recordings"))
    #expect(try other.integer("SELECT count(*) FROM history") == 0)
}
