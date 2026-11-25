import Foundation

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
