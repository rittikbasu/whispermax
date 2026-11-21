import AppKit
import CoreText

enum RecorderPanelState: Equatable {
    case hidden, listening, transcribing, pasted(NSImage?), copied
    case missed(Int?, recovery: Bool = false), learned(String), problem(String, action: String? = "Settings")

    var label: String {
        switch self {
        case .hidden: ""
        case .listening: "Listening"
        case .transcribing: "Transcribing"
        case .pasted: "Pasted"
        case .copied: "Copied"
        case .missed: "Didn't land."
        case .learned(let word): "Learned \(word)"
        case .problem(let message, _): message
        }
    }

    var isSuccess: Bool {
        switch self {
        case .pasted, .copied: true
        default: false
        }
    }

    var action: String? {
        switch self {
        case .learned: "Undo"
        case .missed(_, true): "Copy"
        case .problem(_, let action): action
        default: nil
        }
    }
}

/// All display coordinates here are AppKit points. The faux center on an unnotched display
/// preserves the same spacing without applying any mask to that display.
struct RecorderPanelGeometry {
    static let shoulder: CGFloat = 8
    let centerX: CGFloat
    let topY: CGFloat
    let width: CGFloat
    let earHeight: CGFloat

    init(screen: CGRect, safeTop: CGFloat = 0, left: CGRect? = nil, right: CGRect? = nil) {
        topY = screen.maxY
        if safeTop > 0, let left, let right, !left.isEmpty, !right.isEmpty, left.maxX < right.minX {
            centerX = (left.maxX + right.minX) / 2
            width = right.minX - left.maxX + 92
            earHeight = safeTop
        } else {
            centerX = screen.midX
            width = 300
            earHeight = 28
        }
    }

    var frame: CGRect {
        CGRect(x: centerX - width / 2 - Self.shoulder, y: topY - earHeight - 55,
               width: width + 2 * Self.shoulder, height: earHeight + 55)
    }
}

@MainActor
final class RecorderPanelView: NSView {
    override var isFlipped: Bool { true }

    private static let ink = NSColor(srgbRed: 0.949, green: 0.949, blue: 0.949, alpha: 1)
    private final class NoticeButton: NSButton {
        var textLine: CTLine?
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            guard let textLine else { return }
            RecorderPanelView.drawLine(textLine, at: bounds.midX - RecorderPanelView.lineWidth(textLine) / 2,
                                       midY: bounds.midY, font: RecorderPanelView.buttonFont)
        }
    }
    private static let buttonFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private let noticeButton = NoticeButton()
    var button: NSButton { noticeButton }
    var onAction: (() -> Void)?
    var geometry = RecorderPanelGeometry(screen: .zero)
    var reduceMotion = false
    var increaseContrast = false
    var stillOwnsCopy = false {
        didSet { if oldValue != stillOwnsCopy { setAccessibilityLabel(spokenLabel) } }
    }
    var level: CGFloat = 0
    var elapsed: TimeInterval = 0

    private(set) var state: RecorderPanelState = .hidden
    var spokenLabel: String {
        if case .missed = state, stillOwnsCopy { return state.label + " It's on your clipboard, press Command V." }
        return state.label
    }
    private var previous: RecorderPanelState = .hidden
    private var changedAt: TimeInterval = 0
    private var previousChangedAt: TimeInterval = 0
    private var now: TimeInterval = 0
    private var fromHeight: CGFloat = 0
    private var fromLevel: CGFloat = 0
    private var listeningAt: TimeInterval = 0
    private var previousElapsed: TimeInterval = 0
    private var progress: Double { max(0, now - changedAt) }
    private var targetHeight: CGFloat { height(for: state) }
    private var shapeHeight: CGFloat {
        if reduceMotion { return max(targetHeight, progress < 0.15 ? fromHeight : 0) }
        let t = min(1, progress / 0.35)
        let remaining = t == 1 ? 0 : (1 + 8 * t) * exp(-8 * t)
        return targetHeight + (fromHeight - targetHeight) * remaining
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 10.5
        button.target = self
        button.action = #selector(performAction)
        button.isHidden = true
        addSubview(button)
    }

    required init?(coder: NSCoder) { nil }

    func present(_ next: RecorderPanelState, at time: TimeInterval) {
        guard next != state else { return }
        now = time
        fromHeight = state == .hidden && next != .hidden ? geometry.earHeight - 4 : shapeHeight
        fromLevel = level
        previousElapsed = elapsed
        previous = state
        previousChangedAt = changedAt
        state = next
        changedAt = time
        if next == .listening { listeningAt = time }
        setAccessibilityElement(next != .hidden)
        setAccessibilityRole(.group)
        setAccessibilityLabel(spokenLabel)
        if let action = next.action {
            let line = Self.textLine(action, font: Self.buttonFont)
            noticeButton.textLine = line
            noticeButton.needsDisplay = true
            button.setAccessibilityLabel(action)
            let width = ceil(Self.lineWidth(line)) + 18
            button.frame = CGRect(x: bounds.width - RecorderPanelGeometry.shoulder - 15 - width,
                                  y: geometry.earHeight + 2, width: width, height: 21)
        }
        advance(to: time)
    }

    @discardableResult
    func advance(to time: TimeInterval) -> Bool {
        now = time
        button.isHidden = state.action == nil || shapeHeight < button.frame.maxY + 2
        if !button.isHidden {
            button.alphaValue = min(1, progress / 0.15)
            button.layer?.backgroundColor = NSColor(white: increaseContrast ? 0.26 : 0.12, alpha: 1).cgColor
        }
        needsDisplay = true
        return progress < (reduceMotion ? 0.15 : 0.35) || (!reduceMotion && (state == .listening || state == .transcribing))
    }

    var canHitButton: Bool { !button.isHidden && button.alphaValue > 0.5 }

    func hitButton(at point: CGPoint) -> Bool {
        let rect = button.frame
        guard canHitButton, rect.contains(point) else { return false }
        let radius = rect.height / 2
        let x = min(max(point.x, rect.minX + radius), rect.maxX - radius)
        return hypot(point.x - x, point.y - rect.midY) <= radius
    }

    @objc private func performAction() {
        guard canHitButton else { return }
        onAction?()
    }

    func hideImmediately() {
        state = .hidden
        previous = .hidden
        fromHeight = 0
        button.isHidden = true
        setAccessibilityElement(false)
        needsDisplay = true
    }

    private func height(for state: RecorderPanelState) -> CGFloat {
        switch state {
        case .hidden: 0
        case .learned, .problem, .missed: geometry.earHeight + 35
        default: geometry.earHeight
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        guard shapeHeight > 0.1 else { return }
        let fade = min(1, progress / 0.15)
        let context = NSGraphicsContext.current!.cgContext
        context.saveGState()
        if reduceMotion && (state == .hidden || previous == .hidden) {
            context.setAlpha(state == .hidden ? 1 - fade : fade)
        }
        NSColor.black.setFill()
        let s = RecorderPanelGeometry.shoulder
        let right = bounds.width - s
        let h = shapeHeight
        let r = min(h / 2, 11 + 7 * max(0, min(1, (h - geometry.earHeight) / 35)))
        let path = NSBezierPath()
        path.move(to: .zero)
        path.curve(to: CGPoint(x: s, y: s), controlPoint1: CGPoint(x: s * 0.55, y: 0),
                   controlPoint2: CGPoint(x: s, y: s * 0.45))
        path.line(to: CGPoint(x: s, y: h - r))
        path.curve(to: CGPoint(x: s + r, y: h), controlPoint1: CGPoint(x: s, y: h - r * 0.45),
                   controlPoint2: CGPoint(x: s + r * 0.45, y: h))
        path.line(to: CGPoint(x: right - r, y: h))
        path.curve(to: CGPoint(x: right, y: h - r), controlPoint1: CGPoint(x: right - r * 0.45, y: h),
                   controlPoint2: CGPoint(x: right, y: h - r * 0.45))
        path.line(to: CGPoint(x: right, y: s))
        path.curve(to: CGPoint(x: bounds.width, y: 0), controlPoint1: CGPoint(x: right, y: s * 0.45),
                   controlPoint2: CGPoint(x: bounds.width - s * 0.55, y: 0))
        path.close()
        path.fill()
        path.addClip()
        switch (previous, state) {
        case (.hidden, _):
            draw(state, alpha: reduceMotion ? fade : 1)
        case (_, .hidden) where reduceMotion:
            draw(previous, alpha: 1 - fade, previousState: true)
        case (.listening, .transcribing) where !reduceMotion:
            draw(state, alpha: 1)
        default:
            draw(previous, alpha: 1 - fade, previousState: true)
            draw(state, alpha: fade)
        }
        context.restoreGState()
    }

    private func draw(_ item: RecorderPanelState, alpha: Double, previousState: Bool = false) {
        guard item != .hidden, alpha > 0 else { return }
        let context = NSGraphicsContext.current!.cgContext
        context.saveGState()
        context.setAlpha(alpha)
        let midY = geometry.earHeight / 2
        let x = RecorderPanelGeometry.shoulder + 13
        let right = bounds.width - x
        let symbol = CGRect(x: x, y: midY - 7.5, width: 15, height: 15)
        let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        let rightAlpha: Double
        if !reduceMotion, (previous == .transcribing || previous == .listening), state.isSuccess {
            rightAlpha = previousState ? max(0, 1 - progress / 0.075) : min(1, max(0, (progress - 0.075) / 0.075))
        } else {
            rightAlpha = alpha
        }
        switch item {
        case .listening, .transcribing:
            let age = previousState ? max(0, now - previousChangedAt) : progress
            drawRecorderMeter(at: CGPoint(x: x, y: midY), level: previousState ? fromLevel : level,
                             listeningTime: now - listeningAt, transitionTime: age,
                             rippling: item == .transcribing, fromLevel: fromLevel,
                             reduced: reduceMotion, color: Self.ink)
            context.setAlpha(rightAlpha)
            let total = Int((previousState ? previousElapsed : elapsed).rounded(.down))
            let timer = String(format: "%d:%02d", total / 60, total % 60)
            drawText(timer, at: right, midY: midY, font: mono,
                     color: Self.ink.withAlphaComponent(increaseContrast ? 1 : 0.68), trailing: true)
        case .pasted, .copied:
            drawRecorderTick(in: symbol, progress: reduceMotion || previousState ? 1 : min(1, progress / 0.20), color: Self.ink)
            context.setAlpha(rightAlpha)
            if case .pasted(let icon) = item {
                icon?.draw(in: CGRect(x: right - 15, y: symbol.minY, width: 15, height: 15),
                           from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else {
                drawText("Copied", at: right + 5, midY: midY, font: .systemFont(ofSize: 10.5, weight: .medium), trailing: true)
            }
        case .learned, .missed, .problem:
            if case .learned = item {
                let star = NSImage(systemSymbolName: "star", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))?
                    .withSymbolConfiguration(.init(paletteColors: [Self.ink]))
                star?.draw(in: symbol, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else {
                drawText("!", at: x + 1, midY: midY, font: mono)
            }
            let left = x + 2
            let available = (item.action == nil ? right - 2 : button.frame.minX - 10) - left
            let font = NSFont.systemFont(ofSize: 12.5)
            let mid = geometry.earHeight + 12.5
            if case .learned(let word) = item {
                let lead = "Learned "
                let line = Self.textLine(lead, font: font)
                let prefix = Self.lineWidth(line) + 4
                Self.drawLine(line, at: left, midY: mid, font: font)
                drawText(word, at: left + prefix, midY: mid, font: .systemFont(ofSize: 12.5, weight: .semibold),
                         width: available - prefix)
            } else {
                drawText(item.label, at: left, midY: mid, font: font, width: available)
            }
            if case .missed = item, stillOwnsCopy {
                let prefix = Self.lineWidth(Self.textLine(item.label, font: font)) + 6
                drawText("It's on your clipboard, press ⌘V.", at: left + prefix, midY: mid, font: font,
                         color: Self.ink.withAlphaComponent(increaseContrast ? 1 : 0.70), width: available - prefix)
            }
        case .hidden: break
        }
        context.restoreGState()
    }

    private func drawText(_ value: String, at x: CGFloat, midY: CGFloat, font: NSFont, color: NSColor = ink,
                          trailing: Bool = false, width: CGFloat? = nil) {
        let line = Self.textLine(value, font: font, color: color)
        let length = Self.lineWidth(line)
        if let width, width < length {
            guard width > 0, let truncated = CTLineCreateTruncatedLine(
                line, width, .end, Self.textLine("…", font: font, color: color)) else { return }
            Self.drawLine(truncated, at: x, midY: midY, font: font)
        } else {
            Self.drawLine(line, at: trailing ? x - length : x, midY: midY, font: font)
        }
    }

    private static func textLine(_ text: String, font: NSFont, color: NSColor = ink) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
    }

    private static func lineWidth(_ line: CTLine) -> CGFloat { CTLineGetTypographicBounds(line, nil, nil, nil) }

    private static func drawLine(_ line: CTLine, at x: CGFloat, midY: CGFloat, font: NSFont) {
        let context = NSGraphicsContext.current!.cgContext
        context.saveGState()
        context.translateBy(x: x, y: midY + (font.ascender + font.descender) / 2)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
