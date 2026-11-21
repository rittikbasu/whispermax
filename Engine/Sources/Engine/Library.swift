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

    fileprivate func cutoff(from now: Date) -> Date? {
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

    public func load(retention: HistoryRetention = .forever, now: Date = Date()) -> [TranscriptEntry] {
        var entries = readEntries()
        prune(&entries, retention: retention, now: now)
        return entries
    }

#if DEBUG
    public func load(limit: Int) -> [TranscriptEntry] {
        Array(readEntries().prefix(limit))
    }
#endif

    private func readEntries() -> [TranscriptEntry] {
        let legacyURL = directory.appendingPathComponent("history.json")
        if !fileManager.fileExists(atPath: historyURL.path),
           let data = try? Data(contentsOf: legacyURL),
           let entries = try? decoder.decode([TranscriptEntry].self, from: data) {
            replace(with: entries)
            if fileManager.fileExists(atPath: historyURL.path) {
                if !fileManager.fileExists(atPath: totalsURL.path) {
                    let totals = Dictionary(grouping: entries, by: { dayFormatter.string(from: $0.createdAt) })
                        .mapValues { day in
                            DailyTotal(
                                words: day.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count },
                                seconds: day.reduce(0) { $0 + $1.duration },
                                dictations: day.count
                            )
                        }
                    if let data = try? encoder.encode(totals) {
                        try? data.write(to: totalsURL, options: .atomic)
                    }
                }
                try? fileManager.removeItem(at: legacyURL)
            }
        }

        guard let data = try? Data(contentsOf: historyURL) else { return [] }
        return data.split(separator: 0x0A).reversed().compactMap {
            try? decoder.decode(TranscriptEntry.self, from: $0)
        }
    }

    public func prune(_ entries: inout [TranscriptEntry], retention: HistoryRetention, now: Date = Date()) {
        guard let cutoff = retention.cutoff(from: now) else { return }
        try? fileManager.removeItem(at: directory.appendingPathComponent("history-migrated.json"))
        if retention == .never {
            if !entries.isEmpty { entries.removeAll() }
            try? fileManager.removeItem(at: historyURL)
            try? fileManager.removeItem(at: directory.appendingPathComponent("history.json"))
            try? fileManager.removeItem(at: recordingsDirectory)
        } else if let oldest = entries.last, oldest.createdAt < cutoff {
            var low = 0
            var high = entries.count
            while low < high {
                let middle = (low + high) / 2
                if entries[middle].createdAt >= cutoff { low = middle + 1 }
                else { high = middle }
            }
            entries.removeSubrange(low...)
            replace(with: entries)
        }
    }

    public func clearHistory() {
        replace(with: [])
        try? fileManager.removeItem(at: directory.appendingPathComponent("history.json"))
        try? fileManager.removeItem(at: directory.appendingPathComponent("history-migrated.json"))
    }

    public func append(
        _ entry: TranscriptEntry, to entries: inout [TranscriptEntry],
        retention: HistoryRetention = .forever, now: Date = Date()
    ) {
        if retention != .never, entry.createdAt >= (retention.cutoff(from: now) ?? .distantPast) {
            entries.insert(entry, at: 0)
            appendLine(entry)
        }
        prune(&entries, retention: retention, now: now)

        let day = dayFormatter.string(from: entry.createdAt)
        var totals = totals()
        var total = totals[day, default: DailyTotal(words: 0, seconds: 0, dictations: 0)]
        total.words += entry.text.split(whereSeparator: \.isWhitespace).count
        total.seconds += entry.duration
        total.dictations += 1
        totals[day] = total
        if let data = try? encoder.encode(totals) {
            try? data.write(to: totalsURL, options: .atomic)
        }
    }

    private func appendLine(_ entry: TranscriptEntry) {
        guard var line = try? encoder.encode(entry) else { return }
        line.append(0x0A)
        if !fileManager.fileExists(atPath: historyURL.path) {
            try? line.write(to: historyURL, options: .atomic)
        } else if let file = try? FileHandle(forWritingTo: historyURL) {
            defer { try? file.close() }
            if (try? file.seekToEnd()) != nil {
                try? file.write(contentsOf: line)
            }
        }
    }

    public func replace(with entries: [TranscriptEntry]) {
        var data = Data()
        for entry in entries.sorted(by: { $0.createdAt > $1.createdAt }).reversed() {
            if let line = try? encoder.encode(entry) {
                data.append(line)
                data.append(0x0A)
            }
        }
        try? data.write(to: historyURL, options: .atomic)
    }

    public func totals() -> [String: DailyTotal] {
        guard let data = try? Data(contentsOf: totalsURL) else { return [:] }
        return (try? decoder.decode([String: DailyTotal].self, from: data)) ?? [:]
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
