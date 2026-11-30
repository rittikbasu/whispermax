import Foundation

public enum ShortcutModifier: String, CaseIterable, Sendable {
    case option, command, control, shift, fn

    public var title: String { self == .fn ? "Fn" : rawValue.capitalized }

    public var symbol: String {
        switch self {
        case .option: "⌥"
        case .command: "⌘"
        case .control: "⌃"
        case .shift: "⇧"
        case .fn: "Fn"
        }
    }
}

public struct ModifierTapDetector {
    public enum Action: Equatable {
        case start, stop
    }

    public var modifier: ShortcutModifier {
        didSet { if modifier != oldValue { self = Self(modifier: modifier) } }
    }

    private var isDown = false
    private var pressedAt: TimeInterval?
    private var lastTapAt: TimeInterval?

    public var pendingTapDeadline: TimeInterval? { lastTapAt.map { $0 + 0.35 } }

    public init(modifier: ShortcutModifier) {
        self.modifier = modifier
    }

    public mutating func modifiersChanged(
        to modifiers: Set<ShortcutModifier>, key: ShortcutModifier, at timestamp: TimeInterval, recording: Bool
    ) -> Action? {
        let wasDown = isDown
        isDown = !modifiers.isEmpty

        if !wasDown, modifiers == [modifier], key == modifier {
            pressedAt = timestamp
            return nil
        }

        guard wasDown, modifiers.isEmpty, key == modifier, let pressedAt, timestamp - pressedAt <= 0.30 else {
            otherInputOccurred()
            return nil
        }

        self.pressedAt = nil
        if recording {
            lastTapAt = nil
            return .stop
        }
        if let pendingTapDeadline, timestamp <= pendingTapDeadline {
            self.lastTapAt = nil
            return .start
        }
        lastTapAt = timestamp
        return nil
    }

    public mutating func otherInputOccurred() {
        pressedAt = nil
        lastTapAt = nil
    }
}
