import AppKit
import SwiftUI

struct HistoryRow: View {
    @Environment(AppController.self) private var controller
    let entry: TranscriptEntry
    let scene: HistoryScene

    @State private var hovered = false
    @State private var hasMore = false
    @State private var expanded = false
    @State private var choosingWords = false
    @State private var selection: NSRange?
    @State private var replacement = ""
    @FocusState private var editing: Bool
    @FocusState private var focusedAction: Action?
    private enum Action { case copy, paste }

    private var range: NSRange? { selection ?? scene.correction }
    private var raised: Bool { hovered || scene.hovered != nil || range != nil || choosingWords || focusedAction != nil }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(entry.createdAt.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute(.twoDigits)))
                .font(WindowStyle.time)
                .foregroundStyle(WindowStyle.tertiary)
                .frame(width: 46, height: WindowStyle.bodyLineHeight, alignment: .leading)

            VStack(alignment: .leading, spacing: 5) {
                TranscriptText(text: entry.text, expanded: expanded, selection: range, hasMore: $hasMore,
                               onSelection: select, actions: menuActions)
                if hasMore {
                    Button(expanded ? "Show less" : "Show all") { expanded.toggle() }
                        .buttonStyle(.plain)
                        .foregroundStyle(WindowStyle.secondary)
                        .font(WindowStyle.small)
                }
                if let range, let old = Range(range, in: entry.text) {
                    correction(String(entry.text[old]), range: range)
                        .padding(.top, 4)
                } else if choosingWords {
                    HStack {
                        Text("Select the word or words you want to fix.")
                        Spacer()
                        Button("Cancel") { choosingWords = false }.buttonStyle(.plain)
                    }
                    .font(WindowStyle.small)
                    .foregroundStyle(WindowStyle.secondary)
                    .onExitCommand { choosingWords = false }
                }
                HStack(spacing: 6) {
                    if let name = entry.insertionTargetName {
                        if let icon = HistoryAppIcons.icon(entry.insertionTargetBundleIdentifier) {
                            Image(nsImage: icon).resizable().frame(width: 14, height: 14).accessibilityHidden(true)
                        }
                        Text(name).foregroundStyle(WindowStyle.tertiary)
                    }
                    if entry.outcome == .notLanded {
                        Text(entry.insertionTargetName == nil ? "didn't land" : "· didn't land")
                            .foregroundStyle(WindowStyle.tertiary)
                    }
                    Spacer(minLength: 8)
                    if range == nil {
                        HStack(spacing: 14) {
                            Button("Copy") { controller.copy(entry) }
                                .focused($focusedAction, equals: .copy)
                            Button("Paste again") { controller.reinsert(entry) }
                                .focused($focusedAction, equals: .paste)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(WindowStyle.secondary)
                        .opacity(raised ? 1 : 0)
                    }
                }
                .font(WindowStyle.small)
                .frame(minHeight: 14)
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
        .accessibilityAction(named: Text("Copy")) { controller.copy(entry) }
        .accessibilityAction(named: Text("Paste again")) { controller.reinsert(entry) }
        .accessibilityAction(named: Text("Fix a Word")) { beginChoosing() }
        .accessibilityAction(named: Text("Delete")) { controller.deleteEntry(entry) }
        .onAppear {
            if scene.correction != nil { replacement = scene.replacement }
        }
    }

    private func menuActions() -> [TranscriptMenuAction] {
        var actions = [TranscriptMenuAction(title: "Fix a Word…", run: beginChoosing)]
        if let url = controller.recordingURL(for: entry) {
            actions.append(.init(title: "Play Recording", run: { controller.playRecording(url) }))
        }
        actions.append(.init(title: "Delete", run: { controller.deleteEntry(entry) }))
        return actions
    }

    private func correction(_ old: String, range: NSRange) -> some View {
        HStack(spacing: 9) {
            Text(old).strikethrough().foregroundStyle(WindowStyle.secondary).lineLimit(1)
                .accessibilityLabel("Replace \(old)")
            Image(systemName: "arrow.right").font(.system(size: 9)).accessibilityHidden(true)
            TextField("Replacement", text: $replacement, prompt: Text("Type what you meant").foregroundStyle(WindowStyle.tertiary))
                .textFieldStyle(.plain)
                .foregroundStyle(WindowStyle.primary)
                .focused($editing)
                .onSubmit {
                    guard replacement.contains(where: { !$0.isWhitespace }) else { return }
                    selection = nil
                    controller.fixWord(in: entry, range: range, replacement: replacement)
                }
                .onExitCommand { selection = nil }
            Text("from now on")
                .font(WindowStyle.small)
                .fixedSize()
            Image(systemName: "return")
                .font(.system(size: 9, weight: .medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(WindowStyle.raised, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityHidden(true)
        }
        .font(.system(size: 13))
        .foregroundStyle(WindowStyle.tertiary)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(WindowStyle.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(WindowStyle.future, lineWidth: 0.5) }
    }

    private func beginChoosing() {
        if range == nil { choosingWords = true }
        else { editing = true }
    }

    private func select(_ selected: NSRange) {
        guard let range = Range(selected, in: entry.text),
              let first = entry.text[range].firstIndex(where: { !$0.isWhitespace }),
              let last = entry.text[range].lastIndex(where: { !$0.isWhitespace }) else { return }
        selection = NSRange(first...last, in: entry.text)
        replacement = ""
        choosingWords = false
        editing = true
    }
}

private struct TranscriptMenuAction {
    let title: String
    let run: () -> Void
}

private struct TranscriptText: NSViewRepresentable {
    let text: String
    let expanded: Bool
    let selection: NSRange?
    @Binding var hasMore: Bool
    let onSelection: (NSRange) -> Void
    let actions: () -> [TranscriptMenuAction]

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
        view.actions = actions
        view.onOverflow = { hasMore = $0 }
        if view.string != text || view.highlight != selection {
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = WindowStyle.bodyLineHeight
            paragraph.maximumLineHeight = WindowStyle.bodyLineHeight
            let content = NSMutableAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: WindowStyle.bodySize),
                .foregroundColor: NSColor(WindowStyle.primary),
                .paragraphStyle: paragraph
            ])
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

private final class SelectableTranscript: NSTextView {
    var storage: NSTextStorage?
    var onSelection: ((NSRange) -> Void)?
    var actions: (() -> [TranscriptMenuAction])?
    var onOverflow: ((Bool) -> Void)?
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
        container.maximumNumberOfLines = expanded ? 0 : 8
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

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        reportSelection()
    }

    override func keyDown(with event: NSEvent) {
        super.keyDown(with: event)
        if event.modifierFlags.contains(.shift) { reportSelection() }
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
