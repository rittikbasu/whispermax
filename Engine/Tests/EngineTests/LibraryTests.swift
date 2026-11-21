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

    var history: [TranscriptEntry] = []
    for entry in entries { library.append(entry, to: &history) }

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
}

@Test
func decodesLegacyInsertionMethods() throws {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let legacy: [(String, InsertionOutcome)] = [
        ("accessibility", .pasted), ("clipboard", .pasted), ("copied", .notLanded),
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
    try Data([0xFF, 0x0A]).write(to: historyURL)
    var history: [TranscriptEntry] = []
    library.append(entry, to: &history)
    library.append(entry, to: &history)

    #expect(library.load() == [entry, entry])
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
    let entries = [threeMonthsAgo.addingTimeInterval(-1), threeMonthsAgo, monthAgo].map(makeEntry)
    var history: [TranscriptEntry] = []
    for entry in entries { library.append(entry, to: &history) }

    let totals = library.totals()
    history = library.load(retention: .threeMonths, now: now)
    #expect(history == [entries[2], entries[1]])
    #expect(Library(directory: directory).load() == history)
    #expect(library.totals() == totals)

    let newest = makeEntry(now)
    library.append(newest, to: &history, retention: .oneMonth, now: now.addingTimeInterval(1))
    #expect(history == [newest])
    #expect(Library(directory: directory).load() == [newest])
    #expect(library.totals().values.reduce(0) { $0 + $1.dictations } == 4)
}

@Test
func neverRemovesTextAndAudioAndStillCountsDictations() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let entry = makeEntry(Date(timeIntervalSince1970: 100))
    var history: [TranscriptEntry] = []
    library.append(entry, to: &history)
    library.keepRecording([0.5], id: entry.id)
    let oldArchive = directory.appendingPathComponent("history-migrated.json")
    try Data(entry.text.utf8).write(to: oldArchive)

    history = library.load(retention: .never)
    #expect(history.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: library.recordingsDirectory.path))
    #expect(!FileManager.default.fileExists(atPath: oldArchive.path))

    library.append(entry, to: &history, retention: .never)
    library.keepRecording([0.5], id: entry.id, retention: .never)
    #expect(history.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("history.jsonl").path))
    #expect(!FileManager.default.fileExists(atPath: library.recordingsDirectory.path))
    #expect(library.totals().values.first == DailyTotal(words: 4, seconds: 3, dictations: 2))
}

private func makeEntry(_ date: Date) -> TranscriptEntry {
    TranscriptEntry(id: UUID(), text: "Two words", createdAt: date, duration: 1.5, outcome: .pasted,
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

    var history: [TranscriptEntry] = []
    for (date, text, duration) in [(first, "one\ttwo", 1.25), (first, "  three\nfour five ", 2.75), (second, "six", 0.5)] {
        library.append(TranscriptEntry(id: UUID(), text: text, createdAt: date, duration: duration,
                                       outcome: .pasted, insertionTargetName: nil,
                                       insertionTargetBundleIdentifier: nil, modelName: "Model"), to: &history)
    }

    #expect(Library(directory: directory).totals() == [
        "2026-03-10": DailyTotal(words: 5, seconds: 4, dictations: 2),
        "2026-03-11": DailyTotal(words: 1, seconds: 0.5, dictations: 1)
    ])
}

@Test
func replacesHistoryWithoutChangingTotals() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Library(directory: directory)
    let entries = (1...2).map { index in
        TranscriptEntry(id: UUID(), text: "Entry \(index)", createdAt: Date(timeIntervalSince1970: Double(index)),
                        duration: 1, outcome: .pasted, insertionTargetName: nil,
                        insertionTargetBundleIdentifier: nil, modelName: "Model")
    }
    var history: [TranscriptEntry] = []
    for entry in entries { library.append(entry, to: &history) }
    let totals = library.totals()

    library.replace(with: [entries[0]])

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
