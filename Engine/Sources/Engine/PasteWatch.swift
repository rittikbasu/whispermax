public enum PasteWatch: Equatable, Sendable {
    case landed, unknown, notLanded

    public static func decision(changed: Bool, readable: Bool, sinceRead: Duration?, elapsed: Duration) -> Self? {
        if changed { return .landed }
        if let sinceRead {
            return !readable || sinceRead >= .milliseconds(300) || elapsed >= .seconds(1) ? .unknown : nil
        }
        return elapsed >= .seconds(1) ? .notLanded : nil
    }
}
