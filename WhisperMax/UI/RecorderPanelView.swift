import AppKit
import CoreText

enum RecorderPanelState: Equatable {
    case hidden, listening, transcribing, gettingReady, pasted(NSImage?), copied, silence
    case missed(Int?, recovery: Bool = false), learned([String]), problem(String, action: String?), noSound(String)

    var label: String {
        switch self {
        case .hidden: ""
        case .listening: "Listening"
        case .transcribing: "Transcribing"
        case .gettingReady: "Getting ready…"
        case .pasted: "Pasted"
        case .copied: "Copied"
        case .silence: RecorderIssue.noSpeechDetected.statusMessage
        case .noSound(let microphone): RecorderIssue.noSound(microphone).statusMessage
        case .missed: "Didn't land."
        case .learned(let words): "Learned \(words.joined(separator: " and "))"
        case .problem(let message, _): message
        }
    }

    var isTranscribing: Bool { self == .transcribing || self == .gettingReady }
    var hasMeter: Bool { self == .listening || isTranscribing }
    var isWide: Bool { self == .silence || self == .copied }

    var action: String? {
        switch self {
        case .learned: "Undo"
        case .missed(_, true): "Copy"
        case .problem(_, let action): action
        case .noSound: "Change"
        default: nil
        }
    }
}

/// All display coordinates here are AppKit points. The faux center on an unnotched display
/// preserves the same spacing without applying any mask to that display.
struct RecorderPanelGeometry {
    static let shoulder: CGFloat = 8
    static let expansion: CGFloat = 33
    let centerX: CGFloat
    let topY: CGFloat
    let width: CGFloat
    let earHeight: CGFloat
    let cutoutWidth: CGFloat

    init(screen: CGRect, safeTop: CGFloat = 0, left: CGRect? = nil, right: CGRect? = nil) {
        topY = screen.maxY
        if safeTop > 0, let left, let right, !left.isEmpty, !right.isEmpty, left.maxX < right.minX {
            centerX = (left.maxX + right.minX) / 2
            cutoutWidth = right.minX - left.maxX
            width = cutoutWidth + 92
            earHeight = safeTop
        } else {
            centerX = screen.midX
            cutoutWidth = 0
            width = 300
            earHeight = 28
        }
    }

    var frame: CGRect {
        let halfWidth = width / 2 + Self.shoulder + Self.expansion
        return CGRect(x: centerX - halfWidth, y: topY - earHeight - 55,
                      width: 2 * halfWidth, height: earHeight + 55)
    }
}

@MainActor
final class RecorderPanelView: NSView {
    override var isFlipped: Bool { true }

    private static let ink = NSColor(srgbRed: 0.949, green: 0.949, blue: 0.949, alpha: 1)
    private static let timerGray = gray(0xB8)
    private static let dotGray = gray(0x9A)
    private static let secondaryGray = gray(0xA5)
    private static let rowFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let noticeFont = NSFont.systemFont(ofSize: 12.5), learnedFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let timerFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    private static let rippleDelay: TimeInterval = 0.12
    private static let silenceSettle: TimeInterval = 0.25
    private static let shakeDuration: TimeInterval = 0.45

    private static func gray(_ byte: UInt8) -> NSColor {
        let value = CGFloat(byte) / 255
        return NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
    }

    private final class NoticeButton: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func draw(_ dirtyRect: NSRect) {}
    }
    private let noticeButton = NoticeButton()
    var button: NSButton { noticeButton }
    var onAction: (() -> Void)?
    var geometry = RecorderPanelGeometry(screen: .zero) {
        didSet {
            let reveal = max(0, fromSize.width - oldValue.cutoutWidth) / (oldValue.width - oldValue.cutoutWidth)
            let height = min(1, fromSize.height / oldValue.earHeight) * geometry.earHeight
                + max(0, fromSize.height - oldValue.earHeight)
            fromSize = CGSize(width: geometry.cutoutWidth + reveal * (geometry.width - geometry.cutoutWidth), height: geometry.cutoutWidth > 0 ? max(geometry.earHeight, height) : height)
            if let action = state.action { button.frame = actionFrame(for: action, in: state) }
        }
    }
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
        if case .learned(let words) = state { return "Learned \(learnedRow(words).text)" }
        return state.label
    }
    private struct Content {
        let state: RecorderPanelState
        let age: TimeInterval
        let listeningTime: TimeInterval
        let level: CGFloat
        let elapsed: TimeInterval
        let ownsCopy: Bool
        var inset: CGFloat
        var alpha: CGFloat
    }
    private struct Cue {
        let center: CGPoint
        var opacity: CGFloat
    }
    private var outgoing: [Content] = []
    private var outgoingCue: Cue?
    private var entryCueOpacity: CGFloat = 0
    private var now: TimeInterval = 0
    private var changedAt: TimeInterval = 0
    private var listeningAt: TimeInterval = 0
    private var transcribingAt: TimeInterval = 0
    private var fromSize: CGSize = .zero
    private var duration: TimeInterval = 0.27
    private var fadeDuration: TimeInterval = 0.14
    private var age: Double { max(0, now - changedAt) }
    private var fraction: CGFloat { min(1, age / duration) }
    private var baseLeft: CGFloat { bounds.midX - geometry.width / 2 }
    private var successDelay: TimeInterval {
        guard !reduceMotion else { return 0 }
        switch state {
        case .pasted, .copied: return 0.075
        default: return 0
        }
    }
    private var fade: CGFloat { min(1, age / fadeDuration) }
    private var size: CGSize {
        let target = size(for: state)
        let f = fraction
        if geometry.cutoutWidth > 0 {
            // The camera stays in place. Fold any message row back before drawing the ears in.
            let fold = state == .hidden && fromSize.height > geometry.earHeight
            let w = fold ? max(0, (f - 0.28) / 0.72) : f
            let h = fold ? min(1, f / 0.65) : f
            return CGSize(width: fromSize.width + (target.width - fromSize.width) * w * w * (3 - 2 * w),
                          height: fromSize.height + (target.height - fromSize.height) * h * h * (3 - 2 * h))
        }
        let t = target.height < fromSize.height ? f * f * (3 - 2 * f) : f * (2 - f)
        return CGSize(width: fromSize.width + (target.width - fromSize.width) * t,
                      height: fromSize.height + (target.height - fromSize.height) * t)
    }

    private func room(for state: RecorderPanelState) -> CGFloat {
        let target = size(for: state == .silence ? .transcribing : state)
        return max(0, min((size.width - target.width + 22) / 20, (size.height - target.height + 10) / 8))
    }

    private func rowInset(for item: RecorderPanelState) -> CGFloat {
        if case .learned(let words) = item { return 13 - (learnedRow(words).width - geometry.width) / 2 }
        let expansion = RecorderPanelGeometry.expansion
        let followsSilence = item == .silence || (!reduceMotion && state == .silence && item.isTranscribing)
        guard item.isWide || followsSilence else { return 13 }
        let outset = reduceMotion ? expansion : max(0, size.width - geometry.width) / 2
        return 13 - outset * (followsSilence ? 1 - 2 / expansion : 1)
    }

    private var incomingAlpha: CGFloat {
        // If stop interrupted the opening, don't bring in a second meter before
        // the result arrives. An already visible meter continues straight through.
        guard !reduceMotion else { return fade }
        if state.isTranscribing, !outgoing.contains(where: { $0.state == .listening || $0.state.isTranscribing }) {
            return min(room(for: state), max(0, min(1, (now - transcribingAt - Self.rippleDelay) / fadeDuration)))
        }
        let arrival = successDelay > 0 ? min(1, max(0, (age - successDelay) / 0.075)) : fade
        return min(arrival, room(for: state))
    }

    private var contents: [Content] {
        var layers = outgoing.compactMap { sample -> Content? in
            var item = sample
            item.alpha *= 1 - fade
            if !reduceMotion, state == .silence, item.state.isTranscribing {
                item.inset = rowInset(for: item.state)
            }
            if !reduceMotion { item.alpha = min(item.alpha, room(for: item.state)) }
            return item.alpha > 0 ? item : nil
        }
        let alpha = incomingAlpha
        if state != .hidden, alpha > 0 {
            let meterTime = (state.isTranscribing ? transcribingAt : now) - listeningAt
            layers.append(Content(state: state, age: state.isTranscribing ? now - transcribingAt : age,
                                  listeningTime: meterTime, level: level,
                                  elapsed: elapsed, ownsCopy: stillOwnsCopy, inset: rowInset(for: state), alpha: alpha))
        }
        return layers
    }

    private var cue: Cue? {
        guard state == .listening else {
            guard var cue = outgoingCue else { return nil }
            cue.opacity *= 1 - fade
            return cue
        }
        let meterX = baseLeft + 14.75
        let safeX = (bounds.width - geometry.cutoutWidth) / 2 - (geometry.cutoutWidth > 0 ? 4 : 7)
        let anchoredX = geometry.cutoutWidth > 0 ? safeX : bounds.midX
        let x = reduceMotion ? anchoredX : max(meterX, min(safeX, bounds.midX - size.width / 2 + 7))
        let midY = geometry.earHeight / 2
        let y = reduceMotion ? midY : min(midY, max(5, size.height / 2))
        return Cue(center: CGPoint(x: x, y: y), opacity: entryCueOpacity)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        button.isBordered = false
        button.target = self
        button.action = #selector(performAction)
        button.isHidden = true
        button.setAccessibilityElement(false)
        setAccessibilityRole(.group)
        addSubview(button)
    }

    required init?(coder: NSCoder) { nil }

    func present(_ next: RecorderPanelState, at time: TimeInterval) {
        guard next != state else { return }
        let currentSize = size
        let layers = contents
        outgoingCue = next == .listening ? nil : cue
        outgoing = layers
        fromSize = currentSize.height > 0 || next == .hidden ? currentSize
            : CGSize(width: 18, height: 5)
        let target = size(for: next)
        duration = reduceMotion ? 0.15 : (next == .hidden || target.height < currentSize.height ? 0.21 : 0.275)
        if next.isTranscribing, !state.isTranscribing { transcribingAt = time }
        state = next
        changedAt = time
        let normalFade = next == .silence ? Self.silenceSettle : (successDelay > 0 ? successDelay : 0.14)
        fadeDuration = reduceMotion ? duration : normalFade
        if next == .listening {
            listeningAt = time
            entryCueOpacity = 1
        }
        setAccessibilityElement(next != .hidden)
        setAccessibilityLabel(spokenLabel)
        if let action = next.action {
            button.setAccessibilityLabel(action)
            button.frame = actionFrame(for: action, in: next)
        }
        advance(to: time)
    }

    @discardableResult
    func advance(to time: TimeInterval) -> Bool {
        now = time
        if state == .listening { entryCueOpacity = min(entryCueOpacity, 1 - incomingAlpha) }
        let showAction = state.action != nil && incomingAlpha > 0.55
        if button.isHidden == showAction {
            button.isHidden = !showAction
            button.setAccessibilityElement(showAction)
        }
        needsDisplay = true
        if fraction == 1, fade == 1 { outgoing.removeAll(); outgoingCue = nil }
        return fraction < 1 || (!reduceMotion && (state.hasMeter || (state == .silence && age < Self.silenceSettle + Self.shakeDuration)))
    }

    var canHitButton: Bool { !button.isHidden }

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
        outgoingCue = nil
        outgoing.removeAll()
        fromSize = size(for: .hidden)
        button.isHidden = true
        button.setAccessibilityElement(false)
        setAccessibilityElement(false)
        needsDisplay = true
    }

    private func size(for state: RecorderPanelState) -> CGSize {
        switch state {
        case .hidden: CGSize(width: geometry.cutoutWidth, height: geometry.cutoutWidth > 0 ? geometry.earHeight : 0)
        case .silence, .copied: CGSize(width: geometry.width + 2 * RecorderPanelGeometry.expansion, height: geometry.earHeight)
        case .learned(let words): CGSize(width: learnedRow(words).width, height: geometry.earHeight + 35)
        case .problem, .missed, .noSound: CGSize(width: geometry.width, height: geometry.earHeight + 35)
        case .gettingReady: CGSize(width: geometry.width, height: geometry.earHeight + 25)
        default: CGSize(width: geometry.width, height: geometry.earHeight)
        }
    }

    private func learnedRow(_ words: [String]) -> (text: String, width: CGFloat) {
        let text = words.joined(separator: " and ")
        let width = ceil(Self.lineWidth(Self.textLine("Learned ", font: Self.noticeFont)) + 4
            + Self.lineWidth(Self.textLine(text, font: Self.learnedFont))) + 40 + Self.actionWidth("Undo")
        if words.count <= 2, width <= geometry.width + 2 * RecorderPanelGeometry.expansion { return (text, max(geometry.width, width)) }
        return ("\(words.count) \(words.count == 1 ? "word" : "words")", geometry.width)
    }

    private static func actionWidth(_ action: String) -> CGFloat { ceil(lineWidth(textLine(action, font: rowFont))) + 18 }
    private func actionFrame(for action: String, in item: RecorderPanelState) -> CGRect {
        let width = Self.actionWidth(action)
        return CGRect(x: geometry.frame.width / 2 + size(for: item).width / 2 - 15 - width,
                      y: geometry.earHeight + 2, width: width, height: 21)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        if state == .hidden, fraction == 1 || fromSize == size(for: .hidden) { return }
        let context = NSGraphicsContext.current!.cgContext
        context.saveGState()
        let layers = contents
        if !reduceMotion {
            let path = silhouette(size)
            NSColor.black.setFill()
            path.fill()
            path.addClip()
        }
        if !reduceMotion, layers.count == 1, let item = layers.first, item.alpha == 1 {
            draw(item)
        } else if !layers.isEmpty {
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            for item in layers {
                context.setBlendMode(.plusLighter)
                context.setAlpha(item.alpha)
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                if reduceMotion {
                    NSColor.black.setFill()
                    silhouette(size(for: item.state)).fill()
                }
                draw(item)
                context.endTransparencyLayer()
            }
            context.endTransparencyLayer()
        }
        context.restoreGState()
        if let cue, cue.opacity > 0 { drawCue(cue, in: context) }
    }

    private func drawCue(_ cue: Cue, in context: CGContext) {
        let (x, y, opacity) = (cue.center.x, cue.center.y, cue.opacity)
        context.saveGState()
        context.setBlendMode(.destinationOver)
        NSColor.black.withAlphaComponent(opacity).setFill()
        NSBezierPath(roundedRect: CGRect(x: x - 5.5, y: y - 5, width: 11, height: 10), xRadius: 5, yRadius: 5).fill()
        context.restoreGState()
        let width = 3.5 + 2.5 * opacity
        Self.ink.withAlphaComponent(opacity).setFill()
        NSBezierPath(roundedRect: CGRect(x: x - width / 2, y: y - 2, width: width, height: 4), xRadius: 2, yRadius: 2).fill()
    }

    private func silhouette(_ size: CGSize) -> NSBezierPath {
        let h = size.height
        guard h > 0 else { return NSBezierPath() }
        let left = bounds.midX - size.width / 2
        let right = bounds.midX + size.width / 2
        let spread = max(0, (size.width - geometry.cutoutWidth) / 2)
        let s = min(RecorderPanelGeometry.shoulder, h / 2, spread)
        let r = min(h / 2, size.width / 2, 11 + 7 * max(0, min(1, (h - geometry.earHeight) / 35)))
        let path = NSBezierPath()
        path.move(to: CGPoint(x: left - s, y: 0))
        path.curve(to: CGPoint(x: left, y: s), controlPoint1: CGPoint(x: left - s * 0.45, y: 0),
                   controlPoint2: CGPoint(x: left, y: s * 0.45))
        path.line(to: CGPoint(x: left, y: h - r))
        path.curve(to: CGPoint(x: left + r, y: h), controlPoint1: CGPoint(x: left, y: h - r * 0.45),
                   controlPoint2: CGPoint(x: left + r * 0.45, y: h))
        path.line(to: CGPoint(x: right - r, y: h))
        path.curve(to: CGPoint(x: right, y: h - r), controlPoint1: CGPoint(x: right - r * 0.45, y: h),
                   controlPoint2: CGPoint(x: right, y: h - r * 0.45))
        path.line(to: CGPoint(x: right, y: s))
        path.curve(to: CGPoint(x: right + s, y: 0), controlPoint1: CGPoint(x: right, y: s * 0.45),
                   controlPoint2: CGPoint(x: right + s * 0.45, y: 0))
        path.close()
        return path
    }

    private func draw(_ content: Content) {
        let context = NSGraphicsContext.current!.cgContext
        context.saveGState()
        defer { context.restoreGState() }
        if geometry.cutoutWidth > 0 {
            context.addRect(bounds)
            context.addRect(CGRect(x: bounds.midX - geometry.cutoutWidth / 2, y: 0,
                                   width: geometry.cutoutWidth, height: geometry.earHeight))
            context.clip(using: .evenOdd)
        }
        let item = content.state
        let midY = geometry.earHeight / 2
        let x = baseLeft + content.inset
        let right = bounds.width - x
        let symbol = CGRect(x: x, y: midY - 7.5, width: 15, height: 15)
        let age = content.age
        func drawTimer(inset: CGFloat = 0) {
            let total = Int(content.elapsed.rounded(.down))
            let timer = String(format: "%d:%02d", total / 60, total % 60)
            drawText(timer, at: right - inset, midY: midY, font: Self.timerFont,
                     color: increaseContrast ? Self.ink : Self.timerGray, trailing: true)
        }
        func drawDots(offset: CGFloat = 0) {
            drawRecorderMeter(at: CGPoint(x: x + offset, y: midY), level: 0, listeningTime: 0,
                             transitionTime: 0, rippling: false, reduced: false, color: Self.dotGray)
        }
        switch item {
        case .listening, .transcribing, .gettingReady:
            let rippleTime = age - Self.rippleDelay
            drawRecorderMeter(at: CGPoint(x: x, y: midY), level: content.level,
                             listeningTime: content.listeningTime, transitionTime: max(0, rippleTime),
                             rippling: item.isTranscribing && (reduceMotion || rippleTime > 0),
                             reduced: reduceMotion, color: Self.ink)
            drawTimer()
            if item == .gettingReady {
                drawText(item.label, at: x, midY: geometry.earHeight + 10, font: .systemFont(ofSize: 12),
                         color: Self.ink.withAlphaComponent(increaseContrast ? 1 : 0.68))
            }
        case .pasted, .copied:
            drawRecorderTick(in: symbol, progress: reduceMotion ? 1 : min(1, (age - 0.075) / 0.20), color: Self.ink)
            if case .pasted(let icon) = item {
                icon?.draw(in: CGRect(x: right - 15, y: symbol.minY, width: 15, height: 15),
                           from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else {
                drawText("Copied", at: right - 2, midY: midY, font: Self.rowFont, trailing: true)
            }
        case .silence:
            let shake = max(0, min(1, (age - Self.silenceSettle) / Self.shakeDuration))
            drawDots(offset: reduceMotion ? 0 : sin(shake * 4 * .pi) * 4 * (1 - shake))
            let reveal = min(1, max(0, (age - 0.10) / (reduceMotion ? 0.05 : 0.15)))
            let line = Self.textLine("No speech", font: Self.rowFont, color: Self.ink.withAlphaComponent(reveal))
            let width = Self.lineWidth(line)
            // Keep the whole phrase in the ear as it widens around the fixed cutout.
            let textX = max(right - width, bounds.midX + geometry.cutoutWidth / 2 + 1)
            if textX + width <= right + 10 {
                Self.drawLine(line, at: textX, midY: midY, font: Self.rowFont)
            }
        case .learned, .missed, .problem, .noSound:
            if case .learned = item {
                let star = NSImage(systemSymbolName: "star", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))?
                    .withSymbolConfiguration(.init(paletteColors: [Self.ink]))
                star?.draw(in: symbol, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else if case .noSound = item {
                drawDots(offset: 2)
                drawTimer(inset: 2)
            } else {
                drawText("!", at: x + 1, midY: midY, font: Self.rowFont)
            }
            let left = x + 2
            var available = right - 2 - left
            if let action = item.action {
                let frame = actionFrame(for: action, in: item)
                NSColor(white: increaseContrast ? 0.26 : 0.12, alpha: 1).setFill()
                NSBezierPath(roundedRect: frame, xRadius: 10.5, yRadius: 10.5).fill()
                let line = Self.textLine(action, font: Self.rowFont)
                Self.drawLine(line, at: frame.midX - Self.lineWidth(line) / 2, midY: frame.midY, font: Self.rowFont)
                available = frame.minX - 10 - left
            }
            let font = Self.noticeFont
            let mid = geometry.earHeight + 12.5
            if case .learned(let words) = item {
                let line = Self.textLine("Learned ", font: font)
                let prefix = Self.lineWidth(line) + 4
                Self.drawLine(line, at: left, midY: mid, font: font)
                // Names in bold, separated by a plain grey "and", so each name reads as its own.
                let row = learnedRow(words), names = row.text == words.joined(separator: " and ") ? words : [row.text]
                var x = left + prefix
                for (index, name) in names.enumerated() {
                    let part = Self.textLine((index > 0 ? " and " : ""), font: font, color: Self.secondaryGray)
                    Self.drawLine(part, at: x, midY: mid, font: font)
                    x += Self.lineWidth(part)
                    let word = Self.textLine(name, font: Self.learnedFont)
                    Self.drawLine(word, at: x, midY: mid, font: Self.learnedFont)
                    x += Self.lineWidth(word)
                }
            } else if case .noSound(let name) = item {
                let lead = Self.textLine("No sound ", font: Self.rowFont)
                let prefix = Self.lineWidth(lead)
                Self.drawLine(lead, at: left, midY: mid, font: Self.rowFont)
                drawText("from \(name.replacingOccurrences(of: " Microphone", with: ""))", at: left + prefix, midY: mid, font: .systemFont(ofSize: 12),
                         color: increaseContrast ? Self.ink : Self.secondaryGray,
                         width: available - prefix)
            } else {
                drawText(item.label, at: left, midY: mid, font: font, width: available)
            }
            if case .missed = item, content.ownsCopy {
                let prefix = Self.lineWidth(Self.textLine(item.label, font: font)) + 6
                drawText("It's on your clipboard, press ⌘V.", at: left + prefix, midY: mid, font: font,
                         color: Self.ink.withAlphaComponent(increaseContrast ? 1 : 0.70), width: available - prefix)
            }
        case .hidden: break
        }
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
