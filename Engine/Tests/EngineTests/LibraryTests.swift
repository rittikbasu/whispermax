import Engine
import Foundation
import Testing

@Test
func loadsAppendedHistoryNewestFirstAcrossInstances() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let entries = (1...3).map { index in
        TranscriptEntry(id: UUID(), text: "Entry \(index)", createdAt: Date(timeIntervalSince1970: Double(index)),
                        duration: 1, outcome: .pasted, insertionTargetName: "Notes",
                        insertionTargetBundleIdentifier: "com.apple.Notes", modelName: "Model")
    }

    for entry in entries { library.append(entry) }

    #expect(library.load() == Array(entries.reversed()))
    #expect(Library(directory: directory).load() == Array(entries.reversed()))
}

@Test
func migratesLegacyHistoryAndSeedsTotalsOnce() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let day = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12)))
    let entries = [2, 1].map { index in
        TranscriptEntry(id: UUID(), text: "Legacy entry", createdAt: day.addingTimeInterval(Double(index)),
                        duration: 1.5, outcome: .notLanded, insertionTargetName: nil,
                        insertionTargetBundleIdentifier: nil, modelName: "Model")
    }
    let legacyURL = directory.appendingPathComponent("history.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(entries).write(to: legacyURL)

    #expect(library.load() == entries)
    #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
    #expect(library.totals()["2026-03-10"]?.words == 4)
    #expect(library.totals()["2026-03-10"]?.seconds == 3)
    #expect(library.totals()["2026-03-10"]?.dictations == 2)
    #expect(library.load() == entries)
    #expect(library.totals()["2026-03-10"]?.dictations == 2)

    let archive = directory.appendingPathComponent("history-migrated.json")
    try encoder.encode(entries).write(to: legacyURL)
    try encoder.encode(entries).write(to: archive)
    let reopened = Library(directory: directory)
    #expect(reopened.load(retention: .oneMonth, now: day) == entries)
    #expect(!FileManager.default.fileExists(atPath: legacyURL.path) && !FileManager.default.fileExists(atPath: archive.path))
    #expect(reopened.totals() == library.totals())
}

@Test
func decodesLegacyInsertionMethods() throws {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let legacy: [(String, InsertionOutcome)] = [
        ("accessibility", .pasted), ("clipboard", .pasted), ("copied", .notLanded),
        ("pasted", .pasted), ("notLanded", .notLanded), ("copiedWithoutTarget", .copied), ("notSent", .notSent),
        ("Direct Insert", .pasted), ("Clipboard Fallback", .pasted), ("Copied to Clipboard", .notLanded),
    ]
    for (method, expected) in legacy {
        let json = """
        {"id":"D6CD027C-1595-4A0E-8A82-E3C2335A3996","text":"Legacy entry","createdAt":"2026-03-10T12:00:00Z",
         "duration":1.5,"insertionMethod":"\(method)","modelName":"Model"}
        """
        let entry = try decoder.decode(TranscriptEntry.self, from: Data(json.utf8))
        #expect(entry.outcome == expected)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any]
        #expect(encoded?["insertionMethod"] as? String == expected.rawValue)
    }
}

@Test
func skipsGarbageHistoryLines() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let historyURL = directory.appendingPathComponent("history.jsonl")
    let entry = TranscriptEntry(id: UUID(), text: "Readable", createdAt: Date(timeIntervalSince1970: 1),
                                duration: 1, outcome: .pasted, insertionTargetName: nil,
                                insertionTargetBundleIdentifier: nil, modelName: "Model")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let line = try encoder.encode(entry) + Data([0x0A])
    let bytes = Data([0xFF, 0x0A]) + line + line + Data("{\"text\":\"Private fragment\"".utf8)
    try bytes.write(to: historyURL)
    #expect(library.load() == [entry, entry] && library.cleanupFailed)
    let new = makeEntry(entry.createdAt.addingTimeInterval(1))
    library.append(new)
    #expect(library.page(at: 0) == [new, entry, entry])
    for (retention, limit): (HistoryRetention, Int?) in [(.forever, 3), (.oneMonth, nil)] {
        library.prune(retention: retention, limit: limit, now: entry.createdAt)
        #expect(library.page(at: 0) == [new, entry, entry] && library.cleanupFailed)
        let reopened = Library(directory: directory)
        #expect(reopened.load(retention: retention, limit: limit, now: entry.createdAt) == [new, entry, entry])
        #expect(reopened.cleanupFailed && reopened.totalsFailed && reopened.totals().isEmpty)
        #expect(try Data(contentsOf: historyURL) == bytes)
    }
    let reopened = Library(directory: directory)
    #expect(reopened.load() == [new, entry, entry] && reopened.cleanupFailed)
    #expect(reopened.delete(entry) == nil)
    let undo = try #require(reopened.delete(new))
    #expect(reopened.restore([undo], retention: .forever, limit: nil))
    #expect(reopened.change(new, text: "Longer edited value"))
    #expect(!reopened.clearHistory() && reopened.cleanupFailed)
    #expect(try Data(contentsOf: historyURL) == bytes)
    try (line + line).write(to: historyURL)
    let repaired = Library(directory: directory)
    #expect(repaired.clearHistory() && !repaired.cleanupFailed)
    #expect(repaired.totals().values.first == DailyTotal(words: 3, seconds: 2.5, dictations: 2))
    #expect(Library(directory: directory).load().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: historyURL.path))
}

@Test
func prunesByCalendarMonthsWhenLoadingAndSaving() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let calendar = Calendar.current
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 31, hour: 12)))
    let monthAgo = try #require(calendar.date(byAdding: .month, value: -1, to: now))
    let threeMonthsAgo = try #require(calendar.date(byAdding: .month, value: -3, to: now))
    let entries = [threeMonthsAgo.addingTimeInterval(-1), threeMonthsAgo, monthAgo].map { makeEntry($0) }
    for entry in entries { library.append(entry) }

    let totals = library.totals()
    let history = library.load(retention: .threeMonths, now: now)
    #expect(history == [entries[2], entries[1]])
    #expect(Library(directory: directory).load() == history)
    #expect(library.totals() == totals)

    let newest = makeEntry(now)
    library.append(newest, retention: .oneMonth, now: now.addingTimeInterval(1))
    #expect(library.page(at: 0) == [newest])
    #expect(Library(directory: directory).load() == [newest])
    #expect(library.totals().values.reduce(0) { $0 + $1.dictations } == 4)
}

@Test
func neverRemovesTextAndAudioAndStillCountsDictations() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let entry = makeEntry(Date(timeIntervalSince1970: 100))
    library.append(entry)
    library.keepRecording([0.5], id: entry.id)
    let oldArchive = directory.appendingPathComponent("history-migrated.json")
    try Data(entry.text.utf8).write(to: oldArchive)

    #expect(library.load(retention: .never).isEmpty)
    #expect(library.page(at: 0).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: library.recordingsDirectory.path))
    #expect(!FileManager.default.fileExists(atPath: oldArchive.path))

    library.append(entry, retention: .never)
    library.keepRecording([0.5], id: entry.id, retention: .never)
    #expect(library.page(at: 0).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.jsonl").path))
    #expect(!FileManager.default.fileExists(atPath: library.recordingsDirectory.path))
    #expect(library.totals().values.first == DailyTotal(words: 4, seconds: 3, dictations: 2))
}

private func makeEntry(_ date: Date, id: UUID = UUID(), text: String = "Two words") -> TranscriptEntry {
    TranscriptEntry(id: id, text: text, createdAt: date, duration: 1.5, outcome: .pasted,
                    insertionTargetName: nil, insertionTargetBundleIdentifier: nil, modelName: "Model")
}

@Test
func accumulatesTotalsAcrossLocalDays() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let calendar = Calendar(identifier: .gregorian)
    let first = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 23, minute: 59)))
    let second = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 11, minute: 1)))

    for (date, text, duration) in [(first, "one\ttwo", 1.25), (first, "  three\nfour five ", 2.75), (second, "six", 0.5)] {
        library.append(TranscriptEntry(id: UUID(), text: text, createdAt: date, duration: duration,
                                       outcome: .pasted, insertionTargetName: nil,
                                       insertionTargetBundleIdentifier: nil, modelName: "Model"))
    }

    #expect(Library(directory: directory).totals() == [
        "2026-03-10": DailyTotal(words: 5, seconds: 4, dictations: 2),
        "2026-03-11": DailyTotal(words: 1, seconds: 0.5, dictations: 1)
    ])
}

@Test
func editsDeletesAndRestoresWithoutChangingTotals() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let entries = (1...2).map { index in
        TranscriptEntry(id: UUID(), text: "Entry \(index)", createdAt: Date(timeIntervalSince1970: Double(index)),
                        duration: 1, outcome: .pasted, insertionTargetName: nil,
                        insertionTargetBundleIdentifier: nil, modelName: "Model")
    }
    for entry in entries { library.append(entry) }
    let totals = library.totals()

    #expect(library.change(entries[1], text: "changed"))
    #expect(library.delete(entries[1]) == nil)
    let edited = library.page(at: 0)[0]
    #expect(edited.text == "changed")
    let undo = try #require(library.delete(edited))
    #expect(library.restore([undo], retention: .forever, limit: nil))
    #expect(!library.restore([undo], retention: .forever, limit: nil))
    #expect(library.delete(edited) != nil)

    let reopened = Library(directory: directory)
    #expect(reopened.load() == [entries[0]])
    #expect(reopened.totals() == totals)
}

@Test
func keepsTwentyNewestRecordingsAsPCM() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let samples: [Float] = [-2, -0.5, 0, 0.5, 2]
    let ids = (0..<21).map { _ in UUID() }
    for (index, id) in ids.enumerated() {
        library.keepRecording(samples, id: id)
        let url = library.recordingsDirectory.appendingPathComponent("\(id.uuidString).wav")
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: Double(index))], ofItemAtPath: url.path
        )
    }

    let filenames = try FileManager.default.contentsOfDirectory(atPath: library.recordingsDirectory.path)
    #expect(Set(filenames) == Set(ids.dropFirst().map { "\($0.uuidString).wav" }))
    let wav = try Data(contentsOf: library.recordingsDirectory.appendingPathComponent("\(ids[20].uuidString).wav"))
    #expect(wav.count == 44 + 2 * samples.count)
    #expect(wav.prefix(4) == Data("RIFF".utf8))
    #expect(wav[20..<36] == Data([1, 0, 1, 0, 0x80, 0x3E, 0, 0, 0, 0x7D, 0, 0, 2, 0, 16, 0]))
    #expect(wav.dropFirst(44) == Data([0, 0x80, 0, 0xC0, 0, 0, 0, 0x40, 0xFF, 0x7F]))
}

@Test
func retainsInOrderAcrossClockChangesWithoutDroppingAnInRangeEntry() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let entries = [60, 8, 50, 6, 4].map { makeEntry(now.addingTimeInterval(-Double($0) * 86_400)) }
    let library = Library(directory: directory)
    for entry in entries { library.append(entry) }

    let history = [entries[4], entries[3], entries[1], entries[2], entries[0]]
    #expect(library.page(at: 0) == history)
    #expect(library.load() == history)
    let totals = library.totals()
    let kept = [entries[4], entries[3], entries[1]]
    #expect(library.load(retention: .oneMonth, now: now) == kept)
    #expect(Library(directory: directory).load() == kept)
    #expect(library.totals() == totals)
}

@Test
func neverStopsSavingBeforeTheFailedAudioPurgeCanBeRetried() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let library = Library(directory: directory)
    defer {
        try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: library.recordingsDirectory.path)
        try? files.removeItem(at: directory)
    }
    let entry = makeEntry(Date(timeIntervalSince1970: 100))
    library.append(entry)
    library.keepRecording([0.25], id: entry.id)
    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: library.recordingsDirectory.path)

    #expect(library.load(retention: .never).isEmpty)
    #expect(library.cleanupFailed)
    #expect(library.page(at: 0).isEmpty)
    let new = makeEntry(Date(timeIntervalSince1970: 200))
    library.append(new, retention: .never)
    library.keepRecording([0.25], id: new.id, retention: .never)
    #expect(library.page(at: 0).isEmpty)
    #expect(!files.fileExists(atPath: directory.appendingPathComponent("history.jsonl").path))
    #expect(!files.fileExists(atPath: library.recordingsDirectory.appendingPathComponent("\(new.id).wav").path))

    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: library.recordingsDirectory.path)
    let reopened = Library(directory: directory)
    #expect(reopened.load(retention: .never).isEmpty)
    #expect(!reopened.cleanupFailed)
    #expect(!files.fileExists(atPath: library.recordingsDirectory.path))
    #expect(reopened.totals().values.first == DailyTotal(words: 4, seconds: 3, dictations: 2))
}

@Test
func retriesUnreadableLegacyMigrationWithoutLosingPrivateDictationTotals() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let library = Library(directory: directory)
    defer { try? files.removeItem(at: directory) }
    let legacy = directory.appendingPathComponent("history.json")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let old = try encoder.encode([makeEntry(now), makeEntry(now)])
    try old.write(to: legacy)
    try files.setAttributes([.posixPermissions: 0], ofItemAtPath: legacy.path)
    var history = library.load(retention: .never)
    #expect(library.cleanupFailed)
    library.append(makeEntry(now), retention: .never)
    #expect(!files.fileExists(atPath: directory.appendingPathComponent("history.jsonl").path))
    let retry = try String(contentsOf: directory.appendingPathComponent("daily-totals-retry.json"), encoding: .utf8)
    #expect(!retry.contains("Two words"))

    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: legacy.path)
    try Data("broken".utf8).write(to: legacy)
    #expect(library.load(retention: .never).isEmpty)
    #expect(library.cleanupFailed)
    #expect(try Data(contentsOf: legacy) == Data("broken".utf8))
    try old.write(to: legacy)
    for _ in 0..<2 {
        let reopened = Library(directory: directory)
        #expect(reopened.load(retention: .never).isEmpty)
        #expect(!reopened.cleanupFailed)
        #expect(reopened.totals().values.first?.dictations == 3)
    }
}

@Test(arguments: [false, true], [nil, 2] as [Int?])
func appendsDespiteAnInRangeSourceConflict(legacy: Bool, limit: Int?) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let entries = [-3, -2, -1].map { makeEntry(now.addingTimeInterval(Double($0))) }
    for entry in entries { library.append(entry) }
    let kept = entries[1], old = makeEntry(kept.createdAt, id: kept.id, text: "Old content")
    #expect(library.delete(entries[2]) != nil)
    let source = directory.appendingPathComponent(legacy ? "history.json" : "history-migrated.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let bytes = try encoder.encode([legacy ? old : entries[2]])
    try bytes.write(to: source)

    #expect(library.load(retention: .oneMonth, limit: limit, now: now) == [kept, entries[0]] && library.cleanupFailed)
    let new = makeEntry(now)
    library.append(new, retention: .oneMonth, limit: limit, now: now)
    let expected = Array([new, kept, entries[0]].prefix(limit ?? 3))
    #expect(library.page(at: 0) == expected && !library.appendFailed)
    let reopened = Library(directory: directory)
    #expect(reopened.load() == expected)
    #expect(reopened.load(retention: .oneMonth, limit: limit, now: now) == expected)
    #expect(reopened.cleanupFailed && reopened.totals().values.first?.dictations == 4)
    #expect(try Data(contentsOf: source) == bytes)
}

@Test(arguments: [false, true])
func recoversMissingTotalsBeforeErasingMigratedHistory(clear: Bool) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let entries = [makeEntry(Date(timeIntervalSince1970: 100)), makeEntry(Date(timeIntervalSince1970: 101))]
    let source = directory.appendingPathComponent("history.jsonl")
    let archive = directory.appendingPathComponent("history-migrated.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(entries).write(to: archive)
    let lines = try entries.map { try encoder.encode($0) + Data([0x0A]) }
    try lines.reduce(into: Data()) { $0.append($1) }.write(to: source)

    if clear { #expect(library.clearHistory()) }
    else { #expect(library.load(retention: .never).isEmpty) }
    #expect(!library.cleanupFailed && !library.totalsFailed)
    #expect(!FileManager.default.fileExists(atPath: archive.path))
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.jsonl").path))
    let reopened = Library(directory: directory)
    #expect(reopened.load().isEmpty && !reopened.cleanupFailed)
    #expect(reopened.totals().values.first == DailyTotal(words: 4, seconds: 3, dictations: 2))
}

@Test
func resumesMigrationAfterImportWhenSourceCleanupWasInterrupted() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let source = directory.appendingPathComponent("history.jsonl")
    let library = Library(directory: directory)
    defer {
        try? files.setAttributes([.immutable: false], ofItemAtPath: source.path)
        try? files.removeItem(at: directory)
    }
    let first = makeEntry(Date(timeIntervalSince1970: 100), text: "Interrupted migration text")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let bytes = try encoder.encode(first) + Data([0x0A])
    try bytes.write(to: source)
    try files.setAttributes([.immutable: true], ofItemAtPath: source.path)
    #expect(library.load() == [first])
    #expect(library.cleanupFailed && library.delete(first) == nil)
    #expect(try Data(contentsOf: source) == bytes)

    let second = makeEntry(Date(timeIntervalSince1970: 200))
    library.append(second)
    #expect(library.page(at: 0) == [second, first] && !library.appendFailed)
    try files.setAttributes([.immutable: false], ofItemAtPath: source.path)
    let reopened = Library(directory: directory)
    #expect(reopened.load() == [second, first])
    #expect(!reopened.cleanupFailed && !files.fileExists(atPath: source.path))
    #expect(reopened.totals().values.first?.dictations == 2)
}

@Test
func pagesSearchesAndMutatesReopenedFiftyThousandWithoutDroppingUnseenRows() async throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: directory) }
    let source = directory.appendingPathComponent("history.jsonl")
    let database = directory.appendingPathComponent("history.sqlite3")
    let now = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
    let expired = makeEntry(now.addingTimeInterval(-350 * 86_400), text: "sentinel expired vocabulary fjqolp")
    let oldest = makeEntry(expired.createdAt.addingTimeInterval(1), text: "Archives contain café vintages")
    let deleted = makeEntry(now.addingTimeInterval(10), text: "sentinel manually deleted pwkgyz")
    let edited = makeEntry(now.addingTimeInterval(11), text: "sentinel manually edited fdxzyp")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    files.createFile(atPath: source.path, contents: nil)
    let output = try FileHandle(forWritingTo: source)
    for index in 0..<50_000 {
        let row = switch index {
        case 0: expired
        case 1: oldest
        case 49_998: deleted
        case 49_999: edited
        default: makeEntry(oldest.createdAt.addingTimeInterval(Double(index) * 600), text: "Synthetic entry \(index)")
        }
        try output.write(contentsOf: encoder.encode(row) + Data([0x0A]))
    }
    try output.close()
    #expect(Library(directory: directory).load().prefix(2) == [edited, deleted][...])
    #expect(!files.fileExists(atPath: source.path))
    let reopened = Library(directory: directory)
    #expect(reopened.load().count == Library.pageSize)
    #expect(reopened.count == 50_000)
    for entry in [edited, deleted, expired] {
        #expect(try Data(contentsOf: database, options: .mappedIfSafe).range(of: Data(entry.text.utf8)) != nil)
    }
    let totals = reopened.totals()
    #expect(totals.values.reduce(0) { $0 + $1.dictations } == 50_000)
    #expect(reopened.change(edited, text: "A new spelling"))
    let undo = try #require(reopened.delete(deleted))

    let afterChanges = Library(directory: directory)
    #expect(afterChanges.load().first?.text == "A new spelling")
    #expect(afterChanges.count == 49_999)
    #expect(try Data(contentsOf: database).range(of: Data(edited.text.utf8)) == nil)
    #expect(try Data(contentsOf: database).range(of: Data(deleted.text.utf8)) == nil)
    #expect(afterChanges.restore([undo], retention: .forever, limit: nil))
    let afterUndo = Library(directory: directory)
    #expect(afterUndo.load().contains(deleted))
    #expect(afterUndo.count == 50_000 && afterUndo.totals() == totals)
    let deletedAgain = try #require(afterUndo.delete(deleted))
    #expect(afterUndo.totals() == totals)
    let matches = await afterUndo.search("CAFE VINTAGES")
    #expect(matches.compactMap { afterUndo.entry(number: $0.number) } == [oldest])
    #expect(matches.map(\.date) == [oldest.createdAt])
    let last = afterUndo.page(at: 49_999)
    #expect(last.suffix(2) == [oldest, expired][...])
    let nextDay = Calendar.current.startOfDay(for: expired.createdAt).addingTimeInterval(86_400)
    let index = afterUndo.index(before: nextDay)
    #expect(index > 49_000 && index < 49_999)
    #expect(afterUndo.page(at: index)[index % Library.pageSize].createdAt < nextDay)

    #expect(!afterUndo.load(retention: .oneMonth, now: now).isEmpty && !afterUndo.cleanupFailed)
    let afterExpiry = Library(directory: directory)
    _ = afterExpiry.load()
    #expect(afterExpiry.count < 49_999 && afterExpiry.totals() == totals)
    #expect(afterExpiry.restore([deletedAgain], retention: .oneMonth, limit: nil, now: now.addingTimeInterval(45 * 86_400)))
    #expect(!afterExpiry.contains(deleted) && !afterExpiry.contains(expired))
    #expect(await afterExpiry.search("CAFÉ VINTAGES").isEmpty)
    #expect(await afterExpiry.search("sentinel manually deleted").isEmpty)
    #expect(try Data(contentsOf: database).range(of: Data(expired.text.utf8)) == nil)
    #expect(try Data(contentsOf: database).range(of: Data(deleted.text.utf8)) == nil)
    #expect(try files.contentsOfDirectory(atPath: directory.path).sorted() == ["daily-totals.json", "history.sqlite3"])
}

private func writeLines(_ rows: [TranscriptEntry], to url: URL, tail: Data = Data()) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let lines = try rows.reduce(into: Data()) { $0.append(try encoder.encode($1)); $0.append(0x0A) }
    try (lines + tail).write(to: url)
}

private func expectErased(_ texts: [String], in directory: URL) throws {
    for name in ["history.sqlite3", "history.sqlite3-journal", "history.sqlite3-wal", "history.sqlite3-shm",
                 "history.jsonl", "history.json", "history-migrated.json"] {
        let url = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) {
            let bytes = try Data(contentsOf: url)
            for text in texts { #expect(bytes.range(of: Data(text.utf8)) == nil, "Found erased text in \(name)") }
        }
    }
}

@Test(arguments: [true, false])
func appendsAndTrimsDespiteImmutableImportedLines(byAge: Bool) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let source = directory.appendingPathComponent("history.jsonl")
    let library = Library(directory: directory)
    defer {
        try? files.setAttributes([.immutable: false], ofItemAtPath: source.path)
        try? files.removeItem(at: directory)
    }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let first = makeEntry(now.addingTimeInterval(byAge ? -60 * 86_400 : -2), text: "immutable older sentinel hykfaj")
    let second = makeEntry(now.addingTimeInterval(-1))
    let third = makeEntry(now)
    let retention: HistoryRetention = byAge ? .oneMonth : .forever
    let limit = byAge ? nil : 2
    try writeLines(byAge ? [first, second] : [first], to: source)
    let bytes = try Data(contentsOf: source)
    try files.setAttributes([.immutable: true], ofItemAtPath: source.path)
    #expect(library.load(retention: retention, limit: limit, now: now) == (byAge ? [second] : [first]))
    if !byAge {
        library.append(second, retention: retention, limit: limit, now: now)
        #expect(!library.appendFailed && Library(directory: directory).load() == [second, first])
    }
    library.append(third, retention: retention, limit: limit, now: now)
    #expect(!library.appendFailed && library.cleanupFailed)
    let reopened = Library(directory: directory)
    let kept = [third, second]
    #expect(reopened.load(retention: retention, limit: limit, now: now) == kept)
    #expect(reopened.cleanupFailed && reopened.totals().values.reduce(0) { $0 + $1.dictations } == 3)
    #expect(try Data(contentsOf: source) == bytes)
    try files.setAttributes([.immutable: false], ofItemAtPath: source.path)
    let repaired = Library(directory: directory)
    #expect(repaired.load(retention: retention, limit: limit, now: now) == kept)
    #expect(!repaired.cleanupFailed && !files.fileExists(atPath: source.path))
    #expect(Library(directory: directory).load() == kept)
    #expect(repaired.totals() == reopened.totals())
    try expectErased([first.text], in: directory)
}

@Test(arguments: [true, false])
func retentionRemovesAnArchiveWhoseOnlyMissingRowIsOutOfPolicy(age: Bool) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory), now = Date(timeIntervalSince1970: 1_800_000_000)
    let old = makeEntry(now.addingTimeInterval(age ? -60 * 86400 : -1), text: "Discarded archive fixture")
    let recent = makeEntry(now)
    library.append(old)
    library.append(recent)
    #expect(library.delete(old) != nil)
    let archive = directory.appendingPathComponent("history-migrated.json"), encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode([old, recent]).write(to: archive)
    #expect(library.load(retention: age ? .oneMonth : .forever, limit: age ? nil : 1, now: now) == [recent])
    #expect(!library.cleanupFailed && !FileManager.default.fileExists(atPath: archive.path))
    #expect(Library(directory: directory).load() == [recent])
    #expect(library.totals().values.reduce(0) { $0 + $1.dictations } == 2)
}

@Test
func divergentArchiveProtectsItsIDsAndLeavesOtherRowsEditable() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let library = Library(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let ambiguous = makeEntry(now, text: "Current source spelling")
    let newer = makeEntry(now.addingTimeInterval(1), text: "Current unrelated spelling")
    library.append(ambiguous)
    let archive = directory.appendingPathComponent("history-migrated.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let bytes = try encoder.encode([makeEntry(now, id: ambiguous.id, text: "Older source spelling")])
    try bytes.write(to: archive)
    library.append(newer)
    let reopened = Library(directory: directory)
    #expect(reopened.load() == [newer, ambiguous] && reopened.cleanupFailed)
    #expect(reopened.delete(ambiguous) == nil && !reopened.change(ambiguous, text: "Blocked edit"))
    let undo = try #require(reopened.delete(newer))
    let third = Library(directory: directory)
    #expect(third.load() == [ambiguous])
    #expect(third.restore([undo], retention: .forever, limit: nil))
    #expect(third.change(newer, text: "An unrelated edit"))
    #expect(try Data(contentsOf: archive) == bytes)
    #expect(Library(directory: directory).load().map(\.text) == ["An unrelated edit", ambiguous.text])
    #expect(third.totals() == reopened.totals())
}

@Test(arguments: [true, false])
func repairedLinesSeedOmittedRowsBeforeClearOrNever(clear: Bool) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let library = Library(directory: directory)
    defer { try? files.removeItem(at: directory) }
    let source = directory.appendingPathComponent("history.jsonl")
    let totals = directory.appendingPathComponent("daily-totals.json")
    let legacy = directory.appendingPathComponent("history.json")
    let archive = directory.appendingPathComponent("history-migrated.json")
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let rows = (0..<5).map { makeEntry(date, text: "Synthetic recovery sentinel \($0)") }
    let corrupt = Data("bad existing totals".utf8)
    try corrupt.write(to: totals)
    try writeLines([rows[0]], to: source, tail: Data("{\"text\":\"unfinished fixture".utf8))
    #expect(library.load() == [rows[0]] && library.cleanupFailed && library.totalsFailed)
    library.append(rows[1])
    library.append(rows[2], retention: .never)
    #expect(library.cleanupFailed && library.totalsFailed)
    #expect(try Data(contentsOf: totals) == corrupt)
    #expect(Library(directory: directory).load() == [rows[1], rows[0]])
    try writeLines([rows[0], rows[3]], to: source)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode([rows[0], rows[4]]).write(to: legacy)
    try encoder.encode([rows[3], rows[4]]).write(to: archive)
    try files.removeItem(at: totals)
    for _ in 0..<2 {
        let reopened = Library(directory: directory)
        if clear { #expect(reopened.clearHistory()) }
        else { #expect(reopened.load(retention: .never).isEmpty) }
        #expect(!reopened.cleanupFailed && !reopened.totalsFailed)
        #expect(reopened.totals().values.first == DailyTotal(words: 20, seconds: 7.5, dictations: 5))
    }
    #expect(try files.contentsOfDirectory(atPath: directory.path).sorted() == ["daily-totals.json", "history.sqlite3"])
    try expectErased(rows.map(\.text), in: directory)
}

@Test(arguments: [true, false], [true, false])
func erasesUnreadableSourcesOnlyWithDurableTotals(clear: Bool, durable: Bool) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let library = Library(directory: directory)
    defer { try? files.removeItem(at: directory) }
    let lines = directory.appendingPathComponent("history.jsonl")
    let legacy = directory.appendingPathComponent("history.json")
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let one = makeEntry(date, text: "Unreadable lines sentinel")
    let two = makeEntry(date, text: "Unreadable legacy sentinel")
    if durable {
        let filename = directory.appendingPathComponent("daily-totals.json")
        try JSONEncoder().encode(["2027-01-15": DailyTotal(words: 6, seconds: 3, dictations: 2)]).write(to: filename)
    }
    try writeLines([one], to: lines)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode([two]).write(to: legacy)
    for url in [lines, legacy] {
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        #expect(throws: (any Error).self) { try Data(contentsOf: url) }
    }
    let reopened = Library(directory: directory)
    if clear { #expect(reopened.clearHistory() == durable) }
    else { #expect(reopened.load(retention: .never).isEmpty) }
    #expect(reopened.cleanupFailed != durable && reopened.totalsFailed != durable)
    if !durable {
        for url in [lines, legacy] {
            #expect(files.fileExists(atPath: url.path))
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        let repaired = Library(directory: directory)
        #expect(repaired.clearHistory() && !repaired.cleanupFailed)
    }
    let erased = Library(directory: directory)
    #expect(erased.load().isEmpty && erased.totals().values.first?.dictations == 2)
    #expect(try files.contentsOfDirectory(atPath: directory.path).sorted() == ["daily-totals.json", "history.sqlite3"])
    try expectErased([one.text, two.text], in: directory)
}

@Test
func missingTotalsDoNotAuthorizeErasingConflictingCopies() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let library = Library(directory: directory)
    defer { try? files.removeItem(at: directory) }
    let first = makeEntry(Date(timeIntervalSince1970: 1_800_000_000))
    let source = directory.appendingPathComponent("history.jsonl")
    let legacy = directory.appendingPathComponent("history.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try writeLines([first], to: source)
    try encoder.encode([makeEntry(first.createdAt, id: first.id, text: "Conflicting words")]).write(to: legacy)
    let old = try Data(contentsOf: legacy)
    #expect(!library.clearHistory() && library.cleanupFailed)
    let reopened = Library(directory: directory)
    #expect(reopened.load(retention: .never).isEmpty && reopened.cleanupFailed && reopened.totalsFailed)
    #expect(files.fileExists(atPath: source.path) && !files.fileExists(atPath: directory.appendingPathComponent("daily-totals.json").path))
    #expect(try Data(contentsOf: legacy) == old)
}

@Test
func undoPreservesImportedTimestampTiesAndRollsBackConflictingBatch() async throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let library = Library(directory: directory)
    defer { try? files.removeItem(at: directory) }
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let first = makeEntry(date, text: "earliest tie seed")
    let middle = makeEntry(date, text: "middle tie sentinel")
    let latest = makeEntry(date, text: "latest tie seed")
    let expired = makeEntry(date.addingTimeInterval(-60 * 86_400), text: "expired detached sentinel")
    try writeLines([expired, first, middle, latest], to: directory.appendingPathComponent("history.jsonl"))
    #expect(library.load() == [latest, middle, first, expired])
    let hits = await library.search("tie")
    let dropped = try #require(library.delete(expired))
    let deletion = try #require(library.delete(middle))
    try expectErased([middle.text, expired.text], in: directory)
    let reopened = Library(directory: directory)
    #expect(reopened.load() == [latest, first])
    #expect(reopened.restore([dropped, deletion], retention: .oneMonth, limit: 3, now: date))
    #expect(reopened.page(at: 0) == [latest, middle, first])
    #expect(await reopened.search("tie") == hits)
    let repeatDeletion = try #require(reopened.delete(middle))
    let firstDeletion = try #require(reopened.delete(first))
    reopened.append(first)
    let totals = reopened.totals()
    let conflict = Library(directory: directory)
    #expect(conflict.load(limit: 2) == [first, latest])
    #expect(!conflict.restore([repeatDeletion, firstDeletion], retention: .forever, limit: 2))
    #expect(conflict.page(at: 0) == [first, latest] && !conflict.contains(middle))
    try expectErased([middle.text, expired.text], in: directory)
    #expect(conflict.restore([repeatDeletion], retention: .forever, limit: 2))
    let capped = Library(directory: directory)
    #expect(capped.load() == [first, latest] && capped.totals() == totals)
    try expectErased([middle.text, expired.text], in: directory)
}

@Test @MainActor
func repeatedOverlappingSearchAndMoreDoNotLoseAppendedRows() async throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let writer = Library(directory: directory)
    defer { try? files.removeItem(at: directory) }
    let source = directory.appendingPathComponent("history.jsonl")
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let text = String(repeating: "Café marker ", count: 22)
    let row = { (index: Int) in
        TranscriptEntry(id: UUID(), text: text + "\(index)", createdAt: date, duration: 1, outcome: .pasted,
                        insertionTargetName: "Fixture", insertionTargetBundleIdentifier: nil, modelName: "Model")
    }
    try writeLines((0..<50_000).map(row), to: source)
    #expect(writer.load().count == Library.pageSize && !writer.cleanupFailed)
    let reader = Library(directory: directory)
    _ = reader.load()
    var appended: [TranscriptEntry] = []
    for index in 0..<6 {
        let search = Task { await reader.search("CAFE MARKER") }
        let more = Task { await reader.mostUsedApp(since: date) }
        try await Task.sleep(for: .milliseconds(8))
        let newest = row(50_000 + index)
        writer.append(newest)
        appended.append(newest)
        #expect(!writer.appendFailed && !writer.cleanupFailed)
        let matches = await search.value
        let complete = Array((1...(50_001 + index)).reversed())
        let numbers = matches.map(\.number)
        #expect(numbers == complete || numbers.elementsEqual(complete.dropFirst()))
        #expect(await more.value == "Fixture")
    }
    let cancelled = Task { await reader.search("CAFE MARKER") }
    try await Task.sleep(for: .milliseconds(8))
    cancelled.cancel()
    #expect(await cancelled.value.isEmpty)
    let reopened = Library(directory: directory)
    #expect(reopened.load().prefix(appended.count).elementsEqual(appended.reversed()))
    #expect(reopened.totals().values.first?.dictations == 50_006)
    #expect(try files.contentsOfDirectory(atPath: directory.path).sorted() == ["daily-totals.json", "history.sqlite3"])
}
