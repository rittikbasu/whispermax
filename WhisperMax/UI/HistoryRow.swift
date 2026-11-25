import AppKit
import SwiftUI

struct HistoryCorrection {
    let entry: TranscriptEntry
    var selection: NSRange?
    var replacement = ""
    var error: String?
    var focusReplacement = true

    var original: String? {
        guard let selection, let range = Range(selection, in: entry.text) else { return nil }
        return String(entry.text[range])
    }
}

struct HistoryRow: View {
    private enum Control: Hashable { case copy, correct, delete, expand }

    @Environment(AppController.self) private var controller
    @Environment(\.locale) private var locale
    let entry: TranscriptEntry
    let scene: HistoryScene
    @Binding var correction: HistoryCorrection?
    var query = ""

    @State private var hovered = false
    @State private var hasMore = false
    @State private var expanded = false
    @State private var transcriptFocused = false
    @State private var hoveredControl: Control?
    @State private var copiedAt: ContinuousClock.Instant?
    @FocusState private var focusedControl: Control?
    @ScaledMetric(relativeTo: .body) private var bodySize = WindowStyle.bodySize
    @ScaledMetric(relativeTo: .caption) private var smallSize: CGFloat = 12
    @FocusState private var editing: Bool

    private var draft: HistoryCorrection? { correction?.entry.id == entry.id ? correction : nil }
    private var choosingWords: Bool { draft != nil && draft?.selection == nil }
    private var showsActions: Bool { hovered || scene.hovered != nil || focusedControl != nil || transcriptFocused }
    private var raised: Bool { hovered || scene.hovered != nil || draft != nil }

    var body: some View {
        // TextKit puts the baseline at the fixed line height minus the descent.
        let baseline = bodySize * 1.5 + floor(NSFont.systemFont(ofSize: bodySize).descender)
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(entry.createdAt, format: .dateTime.hour().minute().locale(locale))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(WindowStyle.tertiary)
                .lineLimit(1)
                .frame(width: 66, alignment: .leading)

            VStack(alignment: .leading, spacing: 3) {
                TranscriptText(text: entry.text, query: query, bodySize: bodySize, expanded: expanded || draft != nil,
                               choosingWords: choosingWords, correcting: draft != nil,
                               selection: draft?.entry.text == entry.text ? draft?.selection : nil, hasMore: $hasMore,
                               onSelection: select, onCancel: cancel, actions: menuActions,
                               onFocus: { transcriptFocused = $0 })
                    .alignmentGuide(.firstTextBaseline) { _ in baseline }
                if hasMore && draft == nil {
                    Button(expanded ? "Show less" : "Show all") { expanded.toggle() }
                        .buttonStyle(.plain)
                        .foregroundStyle(WindowStyle.secondary)
                        .font(.system(size: smallSize))
                        .focused($focusedControl, equals: .expand)
                }
                if let draft, let original = draft.original {
                    editor(original, draft: draft)
                        .padding(.top, 4)
                } else if choosingWords {
                    HStack(alignment: .top, spacing: 12) {
                        Text("Select the words to correct. With the keyboard, hold Shift and use the arrows, then press Return.")
                        Spacer(minLength: 0)
                        cancelButton
                    }
                    .font(.system(size: smallSize))
                    .foregroundStyle(WindowStyle.secondary)
                    .onExitCommand(perform: cancel)
                }
                HStack(spacing: 6) {
                    if entry.outcome != .copied, let name = entry.insertionTargetName {
                        if let icon = HistoryAppIcons.icon(entry.insertionTargetBundleIdentifier) {
                            Image(nsImage: icon).resizable().frame(width: 14, height: 14).accessibilityHidden(true)
                        }
                        Text(name).foregroundStyle(WindowStyle.tertiary)
                    }
                    if entry.outcome == .notLanded {
                        Text(entry.insertionTargetName == nil ? "didn't land" : "· didn't land")
                            .foregroundStyle(WindowStyle.tertiary)
                            .fixedSize()
                    }
                    Spacer(minLength: 8)
                    if draft == nil {
                        HStack(spacing: 2) {
                            rowAction(.copy, symbol: copiedAt != nil || scene.copied ? "checkmark" : "doc.on.doc",
                                      label: "Copy", action: copy)
                            rowAction(.correct, symbol: "pencil", label: "Correct", action: beginChoosing)
                            rowAction(.delete, symbol: "trash", label: "Delete") { controller.deleteEntry(entry) }
                        }
                    }
                }
                .font(.system(size: smallSize))
                .frame(height: 24)
                .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(raised ? WindowStyle.raised : .clear, in: WindowStyle.row)
        .contentShape(Rectangle())
        .padding(.horizontal, -12)
        .onHover { hovered = $0 }
        .contextMenu {
            ForEach(menuActions(), id: \.title) { action in
                Button(action.title, action: action.run)
            }
        }
        .accessibilityAction(named: Text("Copy"), copy)
        .accessibilityAction(named: Text("Correct")) { beginChoosing() }
        .accessibilityAction(named: Text("Delete")) { controller.deleteEntry(entry) }
        .onAppear {
            if let selection = scene.correction {
                correction = HistoryCorrection(entry: entry, selection: selection, replacement: scene.replacement)
            }
        }
        .onChange(of: draft != nil) { _, active in
            if !active { editing = false }
            else { hoveredControl = nil }
        }
        .task(id: copiedAt) {
            guard let copiedAt else { return }
            try? await ContinuousClock().sleep(until: copiedAt + .seconds(1))
            if !Task.isCancelled { self.copiedAt = nil }
        }
    }

    private func rowAction(_ control: Control, symbol: String, label: String, action: @escaping () -> Void) -> some View {
        let highlighted = hoveredControl == control || (scene.hovered != nil && control == .copy)
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle((highlighted ? WindowStyle.primary : WindowStyle.secondary).opacity(showsActions ? 1 : 0))
                .frame(width: 26, height: 24)
                .background(WindowStyle.actionHover.opacity(showsActions && highlighted ? 1 : 0),
                            in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedControl, equals: control)
        .onHover { inside in
            if inside { hoveredControl = control }
            else if hoveredControl == control { hoveredControl = nil }
        }
        .accessibilityLabel(label)
        .help(label)
    }

    private func copy() {
        if controller.copy(entry) { copiedAt = .now }
    }

    private func menuActions() -> [TranscriptMenuAction] {
        var actions = [TranscriptMenuAction(title: "Copy", run: copy), .init(title: "Correct", run: beginChoosing)]
        if let url = controller.recordingURL(for: entry) {
            actions.append(.init(title: "Play Recording", run: { controller.playRecording(url) }))
        }
        actions.append(.init(title: "Delete", run: { controller.deleteEntry(entry) }))
        return actions
    }

    private var cancelButton: some View {
        HistoryAction(title: "Cancel", size: smallSize, action: cancel)
    }

    private func editor(_ original: String, draft: HistoryCorrection) -> some View {
        let replacement = Binding(get: { self.draft?.replacement ?? "" }, set: {
            guard self.draft != nil else { return }
            correction?.replacement = $0
        })
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(original).strikethrough().foregroundStyle(WindowStyle.secondary).lineLimit(1)
                    .frame(maxWidth: 124, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("Replace \(original)")
                Image(systemName: "arrow.right").font(.system(size: 9)).accessibilityHidden(true)
                TextField("Replacement", text: replacement, prompt: Text("Type what you meant").foregroundStyle(WindowStyle.tertiary))
                    .textFieldStyle(.plain)
                    .foregroundStyle(WindowStyle.primary)
                    .focused($editing)
                    .onAppear {
                        guard self.draft?.focusReplacement == true else { return }
                        correction?.focusReplacement = false
                        editing = true
                    }
                    .onSubmit(save)
            }
            HStack(spacing: 12) {
                Text("Also applies to future dictations")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                cancelButton
                HistoryAction(title: "Save", size: smallSize, color: canSave ? WindowStyle.primary : WindowStyle.placeholder, action: save)
                    .disabled(!canSave)
            }
            .font(.system(size: smallSize))
            if let error = draft.error {
                Text(error)
                    .font(.system(size: smallSize))
                    .foregroundStyle(WindowStyle.secondary)
            }
        }
        .font(.system(size: bodySize - 1))
        .foregroundStyle(WindowStyle.tertiary)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(WindowStyle.background, in: RoundedRectangle(cornerRadius: 8))
        .onExitCommand(perform: cancel)
    }

    private var canSave: Bool {
        guard let draft, let original = draft.original else { return false }
        let trimmed = draft.replacement.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return !trimmed.isEmpty && trimmed != original
    }

    private func save() {
        guard let draft, let selection = draft.selection, canSave else { return }
        if let error = controller.fixWord(in: draft.entry, range: selection, replacement: draft.replacement) {
            correction?.error = error
        } else {
            cancel()
        }
    }

    private func beginChoosing() {
        if draft == nil { correction = HistoryCorrection(entry: entry) }
        else if !choosingWords { editing = true }
    }

    private func cancel() {
        guard draft != nil else { return }
        editing = false
        correction = nil
    }

    private func select(_ selected: NSRange) {
        guard let range = Range(selected, in: entry.text),
              let first = entry.text[range].firstIndex(where: { !$0.isWhitespace }),
              let last = entry.text[range].lastIndex(where: { !$0.isWhitespace }) else { return }
        let selection = NSRange(first...last, in: entry.text)
        if draft?.selection != selection || draft?.entry != entry {
            correction = HistoryCorrection(entry: entry, selection: selection)
        }
        editing = true
    }
}

private struct HistoryAction: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    let title: String
    let size: CGFloat
    var color = WindowStyle.secondary
    let action: () -> Void

    final class Control: NSButton {
        var onPress: (() -> Void)?
        @objc func press() { onPress?() }

        override func keyDown(with event: NSEvent) {
            guard event.characters == " ",
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
                super.keyDown(with: event)
                return
            }
            if isEnabled, !event.isARepeat { performClick(nil) }
        }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, !isHiddenOrHasHiddenAncestor else { return false }
            performClick(nil)
            return true
        }
    }

    func makeNSView(context: Context) -> Control {
        let button = Control()
        button.isBordered = false
        button.setButtonType(.momentaryChange)
        button.target = button
        button.action = #selector(Control.press)
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel(title)
        return button
    }

    func updateNSView(_ button: Control, context: Context) {
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor(color)
        ])
        button.isEnabled = enabled
        button.onPress = action
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Control, context: Context) -> CGSize? {
        let label = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size)])
        return CGSize(width: ceil(label.width) + 8, height: max(20, ceil(label.height)))
    }
}

private struct TranscriptMenuAction {
    let title: String
    let run: () -> Void
}

private struct TranscriptText: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    let text: String
    let query: String
    let bodySize: CGFloat
    let expanded: Bool
    let choosingWords: Bool
    let correcting: Bool
    let selection: NSRange?
    @Binding var hasMore: Bool
    let onSelection: (NSRange) -> Void
    let onCancel: () -> Void
    let actions: () -> [TranscriptMenuAction]
    let onFocus: (Bool) -> Void

    func makeNSView(context: Context) -> SelectableTranscript {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer()
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let view = SelectableTranscript(frame: .zero, textContainer: container)
        view.storage = storage
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.setAccessibilityLabel("Transcript")
        return view
    }

    func updateNSView(_ view: SelectableTranscript, context: Context) {
        view.onSelection = onSelection
        view.onCancel = onCancel
        view.onFocus = onFocus
        view.correcting = correcting
        view.isSelectable = enabled
        view.actions = enabled ? actions : nil
        if view.choosingWords != choosingWords {
            view.choosingWords = choosingWords
            if choosingWords {
                view.setSelectedRange(NSRange(location: 0, length: 0))
                Task { @MainActor [weak view] in
                    guard let view, view.choosingWords else { return }
                    view.window?.makeFirstResponder(view)
                }
            }
        }
        view.onOverflow = { hasMore = $0 }
        if view.string != text || view.highlight != selection || view.bodySize != bodySize || view.query != query {
            view.bodySize = bodySize
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = bodySize * 1.5
            paragraph.maximumLineHeight = bodySize * 1.5
            let content = NSMutableAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: bodySize),
                .foregroundColor: NSColor(WindowStyle.primary),
                .paragraphStyle: paragraph
            ])
            var start = text.startIndex
            while !query.isEmpty, start < text.endIndex,
                  let match = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                         range: start..<text.endIndex), !match.isEmpty {
                content.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(match, in: text))
                start = match.upperBound
            }
            view.query = query
            if let selection { content.addAttribute(.backgroundColor, value: NSColor(WindowStyle.levels[1]), range: selection) }
            view.textStorage?.setAttributedString(content)
            view.measurement = nil
            view.highlight = selection
            if selection == nil { view.setSelectedRange(NSRange(location: 0, length: 0)) }
        }
        view.expanded = expanded
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SelectableTranscript, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return CGSize(width: width, height: nsView.height(at: width))
    }
}

final class SelectableTranscript: NSTextView {
    var storage: NSTextStorage?
    var onSelection: ((NSRange) -> Void)?
    var onCancel: (() -> Void)?
    var choosingWords = false
    var correcting = false
    var bodySize: CGFloat = 0
    fileprivate var actions: (() -> [TranscriptMenuAction])?
    var onOverflow: ((Bool) -> Void)?
    var onFocus: ((Bool) -> Void)?
    var query = ""
    var highlight: NSRange?
    var expanded = false {
        didSet { if expanded != oldValue { measurement = nil } }
    }
    var measurement: (width: CGFloat, height: CGFloat)?
    private var overflow = false

    func height(at width: CGFloat) -> CGFloat {
        if let measurement, measurement.width == width { return measurement.height }
        let container = textContainer!
        container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        container.maximumNumberOfLines = expanded ? 0 : 4
        container.lineBreakMode = expanded ? .byWordWrapping : .byTruncatingTail
        let layout = layoutManager!
        layout.ensureLayout(for: container)
        let glyphs = layout.glyphRange(for: container)
        let truncated = expanded || (glyphs.length > 0 &&
            (glyphs.upperBound < layout.numberOfGlyphs || layout.truncatedGlyphRange(inLineFragmentForGlyphAt: glyphs.upperBound - 1).location != NSNotFound))
        if overflow != truncated {
            overflow = truncated
            Task { @MainActor [weak self] in
                guard let self else { return }
                onOverflow?(overflow)
            }
        }
        let height = ceil(layout.usedRect(for: container).height)
        measurement = (width, height)
        return height
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        reportFocus()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        reportFocus()
        return true
    }

    private func reportFocus() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            onFocus?(window?.firstResponder === self)
        }
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        reportSelection()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: reportSelection()
        case 53:
            if correcting { onCancel?() }
            else { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }

    private func reportSelection() {
        let range = selectedRange()
        if range.length > 0 { onSelection?(range) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        for action in actions?() ?? [] {
            menu.addItem(TranscriptMenuItem(action))
        }
        return menu
    }
}

private final class TranscriptMenuItem: NSMenuItem {
    private let run: () -> Void

    init(_ item: TranscriptMenuAction) {
        run = item.run
        super.init(title: item.title, action: #selector(performItem), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func performItem() { run() }
}

@MainActor
private enum HistoryAppIcons {
    private static let cache = NSCache<NSString, NSImage>()
    private static let unavailable = NSImage(size: .zero)

    static func icon(_ bundleID: String?) -> NSImage? {
        guard let bundleID else { return nil }
        let key = bundleID as NSString
        if let icon = cache.object(forKey: key) { return icon === unavailable ? nil : icon }
        let url = bundleID == Bundle.main.bundleIdentifier ? Bundle.main.bundleURL
            : NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        let icon = url.map { NSWorkspace.shared.icon(forFile: $0.path) }
        cache.setObject(icon ?? unavailable, forKey: key)
        return icon
    }
}
