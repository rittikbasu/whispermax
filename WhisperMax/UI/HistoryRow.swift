import AppKit
import SwiftUI

struct HistoryRow: View {
    @Environment(AppController.self) private var controller
    let entry: TranscriptEntry
    let scene: HistoryScene
    var query = ""

    @State private var hovered = false
    @State private var hasMore = false
    @State private var expanded = false
    @State private var choosingWords = false
    @State private var selection: NSRange?
    @State private var replacement = ""
    @State private var saveError: String?
    @ScaledMetric(relativeTo: .body) private var bodySize = WindowStyle.bodySize
    @ScaledMetric(relativeTo: .caption) private var smallSize: CGFloat = 12
    @ScaledMetric(relativeTo: .caption) private var timeSize: CGFloat = 11.5
    @FocusState private var editing: Bool
    @FocusState private var focusedAction: Action?
    private enum Action { case copy, fix, delete }

    private var range: NSRange? { selection ?? scene.correction }
    private var raised: Bool { hovered || scene.hovered != nil || range != nil || choosingWords || focusedAction != nil }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(entry.createdAt.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute(.twoDigits)))
                .font(.system(size: timeSize, design: .monospaced))
                .foregroundStyle(WindowStyle.tertiary)
                .frame(width: max(46, timeSize * 4), height: bodySize * 1.5, alignment: .leading)

            VStack(alignment: .leading, spacing: 5) {
                TranscriptText(text: entry.text, query: query, bodySize: bodySize, expanded: expanded || choosingWords,
                               choosingWords: choosingWords, selection: range, hasMore: $hasMore,
                               onSelection: select, onCancel: cancel, actions: menuActions)
                if hasMore && !choosingWords && range == nil {
                    Button(expanded ? "Show less" : "Show all") { expanded.toggle() }
                        .buttonStyle(.plain)
                        .foregroundStyle(WindowStyle.secondary)
                        .font(.system(size: smallSize))
                }
                if let range, let old = Range(range, in: entry.text) {
                    correction(String(entry.text[old]), range: range)
                        .padding(.top, 4)
                    if let saveError {
                        Text(saveError).font(.system(size: smallSize)).foregroundStyle(WindowStyle.secondary)
                    }
                } else if choosingWords {
                    HStack {
                        Text("Hold Shift and use the arrow keys to select words, then press Return.")
                        Spacer()
                        Button("Cancel", action: cancel).buttonStyle(.plain)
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
                    }
                    Spacer(minLength: 8)
                    if range == nil && !choosingWords {
                        HStack(spacing: 14) {
                            Button("Fix a Word…", action: beginChoosing)
                                .focusable()
                                .focused($focusedAction, equals: .fix)
                                .opacity(focusedAction == .fix ? 1 : 0)
                            Button("Copy") { controller.copy(entry) }
                                .focused($focusedAction, equals: .copy)
                            Button("Delete", role: .destructive) { controller.deleteEntry(entry) }
                                .foregroundStyle(raised ? WindowStyle.secondary : WindowStyle.tertiary)
                                .focused($focusedAction, equals: .delete)
                                .accessibilityLabel("Delete transcript")
                                .help("Delete this transcript")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(WindowStyle.secondary)
                    }
                }
                .font(.system(size: smallSize))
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
        .accessibilityAction(named: Text("Fix a Word")) { beginChoosing() }
        .accessibilityAction(named: Text("Delete")) { controller.deleteEntry(entry) }
        .onAppear {
            if scene.correction != nil { replacement = scene.replacement }
        }
    }

    private func menuActions() -> [TranscriptMenuAction] {
        var actions = [TranscriptMenuAction(title: "Fix a Word…", run: beginChoosing)]
        if !query.isEmpty { actions.insert(.init(title: "Copy", run: { controller.copy(entry) }), at: 0) }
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
                    saveError = controller.fixWord(in: entry, range: range, replacement: replacement)
                    if saveError == nil { cancel() }
                }
                .onExitCommand(perform: cancel)
            Text("from now on")
                .font(.system(size: smallSize))
                .fixedSize()
            Image(systemName: "return")
                .font(.system(size: 9, weight: .medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(WindowStyle.raised, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityHidden(true)
        }
        .font(.system(size: bodySize - 1))
        .foregroundStyle(WindowStyle.tertiary)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(WindowStyle.background, in: RoundedRectangle(cornerRadius: 8))
    }

    private func beginChoosing() {
        if range == nil {
            if hasMore { expanded = true }
            choosingWords = true
        } else { editing = true }
    }

    private func cancel() {
        editing = false
        choosingWords = false
        selection = nil
        saveError = nil
    }

    private func select(_ selected: NSRange) {
        guard let range = Range(selected, in: entry.text),
              let first = entry.text[range].firstIndex(where: { !$0.isWhitespace }),
              let last = entry.text[range].lastIndex(where: { !$0.isWhitespace }) else { return }
        selection = NSRange(first...last, in: entry.text)
        replacement = ""
        saveError = nil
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
    let query: String
    let bodySize: CGFloat
    let expanded: Bool
    let choosingWords: Bool
    let selection: NSRange?
    @Binding var hasMore: Bool
    let onSelection: (NSRange) -> Void
    let onCancel: () -> Void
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
        view.onCancel = onCancel
        view.actions = actions
        if view.choosingWords != choosingWords {
            view.choosingWords = choosingWords
            if choosingWords {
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
    var bodySize: CGFloat = 0
    fileprivate var actions: (() -> [TranscriptMenuAction])?
    var onOverflow: ((Bool) -> Void)?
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
        switch event.keyCode {
        case 36, 76: reportSelection()
        case 53:
            if choosingWords { onCancel?() }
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
