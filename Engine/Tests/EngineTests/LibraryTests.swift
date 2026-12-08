import Foundation
import os
import Testing
@testable import Engine

private struct HistoryFixture {
    let files = FileManager.default
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    var library: Library { Library(directory: directory, clock: { [now] in now }) }
    var database: URL { url("history.sqlite3") }

    init() throws {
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
}

@Test func transcriptAndTotalsRollBackTogether() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library
    library.load()
    let db = try HistoryStorage(f.database)
    try db.run("CREATE TRIGGER reject_total BEFORE INSERT ON totals BEGIN SELECT RAISE(ABORT,'fixture'); END")
    let row = f.row()
    #expect(!library.append(row))
    #expect(library.appendFailed && library.count == 0 && library.totals().isEmpty)
    #expect(try db.integer("SELECT count(*) FROM history") == 0)
    try db.run("DROP TRIGGER reject_total")
    library.prune(retention: .forever)
    #expect(!library.appendFailed && library.page(at: 0) == [row])
    #expect(library.totals().values.first == DailyTotal(words: 2, seconds: 1.5, dictations: 1))
    #expect(!f.exists("Recordings"))
}

@Test(arguments: [false, true])
func aWriteLockKeepsTextInMemory(retryOnNextSave: Bool) throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library
    library.load()
    let other = try HistoryStorage(f.database)
    try other.run("BEGIN IMMEDIATE")
    let first = f.row("Buffered transcript")
    let second = f.row("Next transcript", date: f.now + 1)
    #expect(!library.append(first))
    #expect(library.appendFailed && library.count == 0 && library.totals().isEmpty)
    try other.run("ROLLBACK")
    if retryOnNextSave { #expect(library.append(second)) }
    else { library.prune(retention: .forever) }
    #expect(!library.appendFailed && !library.cleanupFailed)
    let reopened = f.library
    #expect(reopened.load() == (retryOnNextSave ? [second, first] : [first]))
    #expect(reopened.totals().values.first?.dictations == (retryOnNextSave ? 2 : 1))
    #expect(!f.exists("Recordings"))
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

@Test func agePruneRemovesExpiredTextAndFailedAudio() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let clock = OSAllocatedUnfairLock(initialState: f.now)
    let library = Library(directory: f.directory, clock: { clock.withLock { $0 } })
    let cutoff = try #require(HistoryRetention.oneMonth.cutoff(from: f.now))
    let expired = f.row("Expired row", date: cutoff - 1)
    let boundary = f.row("Boundary row", date: cutoff)
    let failed = UUID()
    library.append(expired)
    library.append(boundary)
    #expect(library.keepRecognitionRecording([0.5], id: failed, at: cutoff))
    let totals = library.totals()
    #expect(library.load(retention: .oneMonth) == [boundary])
    #expect(library.recognitionRecordings().map(\.id) == [failed])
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
    #expect(url == f.wav(id) && bytes.starts(with: "RIFF".utf8) && library.totals().isEmpty)
    let other = try HistoryStorage(f.database)
    try other.run("BEGIN IMMEDIATE")
    #expect(!library.finishRecognitionRecording(failed, text: "recovered words", duration: 1, modelName: "Fixture"))
    #expect(library.hasPendingRecognitionRetry(failed) && library.recognitionRecordings() == [failed])
    #expect(try Data(contentsOf: url) == bytes)
    #expect(library.totals().isEmpty && library.entry(id: id) == nil)
    try other.run("ROLLBACK")
    library.prune(retention: .forever)
    #expect(library.recognitionRecordings().isEmpty)
    #expect(library.entry(id: id)?.text == "recovered words")
    #expect(library.totals().values.first == DailyTotal(words: 2, seconds: 1, dictations: 1))
    #expect(!f.files.fileExists(atPath: url.path))
    #expect(!library.deleteRecognitionRecording(failed))
    #expect(try other.integer("SELECT count(*) FROM failed") == 0)
    let discarded = UUID()
    #expect(library.keepRecognitionRecording([0.25], id: discarded, at: f.now))
    let otherRecording = try #require(library.recognitionRecordings().first)
    #expect(library.deleteRecognitionRecording(otherRecording))
    #expect(!f.files.fileExists(atPath: f.wav(discarded).path))
}

@Test func pruneKeepsAllFailedWAVsAndRemovesOrphans() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library, row = f.row()
    #expect(library.append(row))
    for _ in 0..<21 { #expect(library.keepRecognitionRecording([0.5], id: UUID(), at: f.now)) }
    let orphans = [f.url("Recordings/unknown.wav"), f.wav(row.id)]
    for orphan in orphans { try Data("synthetic orphan".utf8).write(to: orphan) }
    let reopened = f.library
    #expect(reopened.load() == [row])
    #expect(orphans.allSatisfy { !f.files.fileExists(atPath: $0.path) })
    #expect(reopened.recognitionRecordings().count == 21)
    #expect(try f.files.contentsOfDirectory(atPath: reopened.recordingsDirectory.path).count == 21)
}

@Test(arguments: [false, true])
func clearAndNeverRemoveRecordingsAndKeepTotals(never: Bool) throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library, row = f.row()
    library.append(row)
    #expect(library.keepRecognitionRecording([0.25], id: UUID(), at: f.now))
    let totals = library.totals()
    if never { #expect(library.load(retention: .never).isEmpty && !library.cleanupFailed) }
    else { #expect(library.clearHistory()) }
    #expect(!f.exists("Recordings"))
    #expect(library.count == 0 && library.recognitionRecordings().isEmpty && library.totals() == totals)
    let followup = f.row("New dictation")
    library.append(followup, retention: never ? .never : .forever)
    #expect(library.entry(id: followup.id) == (never ? nil : followup))
    #expect(library.totals().values.first?.dictations == 2)
    #expect(try Data(contentsOf: f.database).range(of: Data(row.text.utf8)) == nil)
}

@Test(arguments: [1, 3])
func rejectsUnsupportedDatabaseVersions(version: Int) throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let db = try HistoryStorage(f.database)
    try db.run("PRAGMA user_version=\(version)")
    let library = f.library
    #expect(library.load().isEmpty && library.cleanupFailed)
    #expect(try db.integer("PRAGMA user_version") == version)
    #expect(try db.integer("SELECT count(*) FROM sqlite_master") == 0)
}

@Test @MainActor func searchPagesAcrossAReopenAndRespectsLiveCutoff() async throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let cutoff = try #require(HistoryRetention.oneMonth.cutoff(from: f.now))
    let rows = [f.row("Café vintage", date: cutoff)] + (0..<512).map { f.row("Other row \($0)", date: f.now + Double($0)) }
    let seed = f.library
    seed.load()
    let db = try HistoryStorage(f.database)
    try db.transaction { for row in rows { try db.insert(row) } }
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
    library.append(row)
    let failed = UUID()
    #expect(library.keepRecognitionRecording([0.5], id: failed, at: f.now))
    let totals = library.totals()
    let other = try HistoryStorage(f.database)
    try other.run("BEGIN IMMEDIATE")
    #expect(library.load(retention: .never).isEmpty && library.cleanupFailed)
    #expect(library.recognitionRecordings().isEmpty && f.files.fileExists(atPath: f.wav(failed).path))
    try other.run("ROLLBACK")
    let reopened = f.library
    #expect(reopened.load(retention: .never).isEmpty && !reopened.cleanupFailed)
    #expect(reopened.totals() == totals && !f.exists("Recordings"))
    #expect(try other.integer("SELECT count(*) FROM history") == 0)
    #expect(try other.integer("SELECT count(*) FROM failed") == 0)
}

@Test func anEarlyRecordingHeldByALockIsWrittenOnceAndCanBeDropped() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library
    library.load()
    let other = try HistoryStorage(f.database)
    try other.run("BEGIN IMMEDIATE")
    let id = UUID(), samples = [Float](repeating: 0.1, count: 16_000)
    #expect(!library.keepRecognitionRecording(samples, id: id, at: f.now))
    #expect(!library.keepRecognitionRecording(samples, id: id, at: f.now)) // no second write queued
    #expect(library.discardRecognitionRecording(id: id))
    try other.run("ROLLBACK")
    library.prune(retention: .forever)
    #expect(!library.appendFailed && library.recognitionRecordings().isEmpty && !f.exists("Recordings/\(id.uuidString).wav"))
}

@Test func anEarlyRecordingIsWrittenOnceAfterALock() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library
    library.load()
    let other = try HistoryStorage(f.database)
    try other.run("BEGIN IMMEDIATE")
    let id = UUID(), samples = [Float](repeating: 0.1, count: 16_000)
    #expect(!library.keepRecognitionRecording(samples, id: id, at: f.now))
    try other.run("ROLLBACK")
    #expect(library.keepRecognitionRecording(samples, id: id, at: f.now)) // the waiting write goes through
    #expect(!library.appendFailed && library.recognitionRecordings().map(\.id) == [id])
}

@Test func aDroppedRecordingBlockedByALockIsDeletedOnRetry() throws {
    let f = try HistoryFixture()
    defer { f.remove() }
    let library = f.library
    library.load()
    let id = UUID()
    #expect(library.keepRecognitionRecording([Float](repeating: 0.1, count: 16_000), id: id, at: f.now))
    let other = try HistoryStorage(f.database)
    try other.run("BEGIN EXCLUSIVE")
    #expect(library.discardRecognitionRecording(id: id) && library.cleanupFailed)
    #expect(library.recognitionRecordings().isEmpty && !f.exists("Recordings/\(id.uuidString).wav"))
    try other.run("ROLLBACK")
    let relaunched = f.library
    relaunched.load()
    #expect(relaunched.recognitionRecordings().isEmpty)
    relaunched.prune(retention: .forever)
    let rows = try HistoryStorage(f.database).recordings(-.infinity)
    #expect(!relaunched.cleanupFailed && rows.isEmpty)
}
