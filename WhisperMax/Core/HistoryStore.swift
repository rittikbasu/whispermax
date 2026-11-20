import Foundation

enum HistoryRetentionLimit: Int, CaseIterable, Identifiable {
    case oneHundred = 100
    case fiveHundred = 500
    case oneThousand = 1000

    var id: Int { rawValue }

    var title: String {
        "\(rawValue)"
    }

    static let defaultLimit: HistoryRetentionLimit = .oneThousand
    private static let retentionLimitKey = "HistoryRetentionLimit"

    static func loadRetentionLimit() -> HistoryRetentionLimit {
        let rawValue = UserDefaults.standard.integer(forKey: retentionLimitKey)
        return HistoryRetentionLimit(rawValue: rawValue) ?? .defaultLimit
    }

    static func saveRetentionLimit(_ limit: HistoryRetentionLimit) {
        UserDefaults.standard.set(limit.rawValue, forKey: retentionLimitKey)
    }
}
