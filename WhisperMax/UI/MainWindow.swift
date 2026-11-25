import AppKit
import SwiftUI

struct MainWindow: View {
    @Environment(AppController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var fixedDate: Date?
    @State private var today = Date()
    var scene = HistoryScene()
    var openDictionaryEntry: UUID?
    var chrome: MainWindowChrome?
    var renderLogin: Bool?
    var renderUpdate: (version: String, restart: () -> Void)?
    var updates: AppUpdateController?
    @State var query = ""
    @State private var dictionaryDraft: DictionaryPage.Draft?
    @State private var historyCorrection: HistoryCorrection?
    @State private var completedSearch: SearchResults?
    @State private var confirmIncompleteClear = false
    @State private var titlebarHeight: CGFloat = 0

    var body: some View {
        Group {
            if !controller.storageReady {
                VStack(spacing: 12) {
                    if let message = controller.modelFailure {
                        Text(message).multilineTextAlignment(.center)
                        Button("Retry", action: controller.retryModelPreparation)
                    } else {
                        Text("Preparing local storage…")
                    }
                }
                .padding(24)
            } else if controller.onboarding.isComplete {
                pages
            } else {
                OnboardingView()
            }
        }
        .windowFullScreenBehavior(.disabled)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .background(WindowStyle.background.ignoresSafeArea())
        .foregroundStyle(WindowStyle.primary)
        .tint(WindowStyle.filled)
        .background {
            ConnectWindow(controller: controller, chrome: chrome, onboarded: controller.onboarding.isComplete,
                          selection: controller.sidebarSelection, searching: controller.isSearchingHistory,
                          query: $query, titlebarHeight: $titlebarHeight)
        }
        .overlay(alignment: .bottomTrailing) {
            VStack(alignment: .trailing, spacing: 6) {
                if controller.historyClearNeedsConfirmation {
                    HStack {
                        Text("Daily totals couldn’t be fully recovered. History hasn’t been cleared.")
                            .frame(maxWidth: 300, alignment: .leading)
                        Button("Review…") { confirmIncompleteClear = true }
                    }
                    .padding(10).background(WindowStyle.raised, in: WindowStyle.row)
                }
                if let message = controller.historyStorageMessage {
                    Text(message).padding(10).background(WindowStyle.raised, in: WindowStyle.row)
                }
                if let message = controller.historyRetryMessage, !controller.onboarding.trialNeedsSave {
                    HStack {
                        Text(message).frame(maxWidth: 300, alignment: .leading)
                        Button("Retry", action: controller.retryHistoryCleanup)
                    }
                    .padding(10).background(WindowStyle.raised, in: WindowStyle.row)
                }
                if let message = controller.dictionaryStorageMessage { Text(message).padding(10).background(WindowStyle.raised, in: WindowStyle.row) }
                if controller.dictionaryCleanupNeeded {
                    HStack {
                        Text("Could not remove old dictionary learning data.")
                        Button("Retry", action: controller.retryDictionaryCleanup)
                    }
                    .padding(10).background(WindowStyle.raised, in: WindowStyle.row)
                }
            }
            .font(WindowStyle.small)
            .padding(16)
        }
        .alert("Clear text anyway?", isPresented: $confirmIncompleteClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear text", role: .destructive) { controller.clearHistory(allowingIncompleteTotals: true) }
        } message: {
            Text("This deletes your saved transcript text and keeps your recordings. We’ll keep the daily totals we can recover, but some totals may be missing or incomplete.")
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let deletion = controller.pendingTranscriptDeletion {
                    DeletionNotice(deletion: deletion, editing: historyCorrection != nil || dictionaryDraft != nil, undo: controller.undoPendingDeletion,
                                   interaction: controller.holdDeletionNotice)
                        .transition(reduceMotion ? .opacity : .offset(y: 5).combined(with: .opacity))
                }
            }
            .animation(controller.historyStorageMessage == nil ? .easeOut(duration: reduceMotion ? 0.12 : 0.18) : nil,
                       value: controller.pendingTranscriptDeletion != nil)
        }
        .frame(minWidth: MainWindowChrome.minimumSize.width, maxWidth: .infinity,
               minHeight: MainWindowChrome.minimumSize.height - titlebarHeight,
               maxHeight: .infinity)
        .onChange(of: controller.pendingTranscriptDeletion?.title) { _, _ in
            if let deletion = controller.pendingTranscriptDeletion, let window = NSApp.keyWindow {
                NSAccessibility.post(element: window, notification: .announcementRequested,
                                     userInfo: [.announcement: deletion.title + (deletion.restoreFailed ? ". Try again." : ". Undo available."),
                                                .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))) { _ in today = Date() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if (notification.object as? NSWindow)?.toolbar?.identifier == "MainWindow" {
                controller.holdDeletionNotice(false)
                controller.isSearchingHistory = false
                historyCorrection = nil
            }
        }
        .onExitCommand {
            if historyCorrection != nil { historyCorrection = nil }
            else if controller.isSearchingHistory { controller.isSearchingHistory = false }
            else if controller.sidebarSelection == .settings { controller.sidebarSelection = controller.previousPage }
        }
        .onChange(of: controller.isSearchingHistory) { _, searching in
            if !searching {
                query = ""
                historyCorrection = nil
            }
        }
    }

    private var pages: some View {
        let settings = controller.sidebarSelection == .settings
        let term = controller.isSearchingHistory ? query.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let dictionary = controller.previousPage == .dictionary
        let request = settings || dictionary || term.isEmpty ? nil :
            SearchResults.Request(query: term, revision: controller.historyRevision, calendar: .current)
        let results = completedSearch.flatMap { completed in
            request?.revision == completed.request.revision && request?.calendar == completed.request.calendar ? completed : nil
        }
        let backgroundHidden = settings || results != nil
        return ZStack {
            Group {
                if dictionary {
                    DictionaryPage(now: fixedDate ?? today, openEntry: openDictionaryEntry, query: term, draft: $dictionaryDraft)
                } else {
                    HistoryPage(now: fixedDate ?? today, scene: scene,
                                correction: backgroundHidden ? .constant(nil) : $historyCorrection,
                                awaitingSearch: request != nil && results == nil)
                }
            }
            .opacity(backgroundHidden ? 0 : 1)
            .allowsHitTesting(!backgroundHidden)
            .disabled(backgroundHidden)
            .accessibilityHidden(backgroundHidden)

            if settings {
                SettingsPage(renderLogin: renderLogin, update: renderUpdate, updates: updates)
            } else if let results {
                HistoryPage(now: fixedDate ?? today, scene: scene, correction: $historyCorrection, results: results,
                            awaitingSearch: results.request != request)
                    .background(WindowStyle.background.ignoresSafeArea())
            }
        }
        .onChange(of: controller.historyRevision) {
            if let draft = historyCorrection, !controller.containsHistoryEntry(draft.entry) { historyCorrection = nil }
        }
        .onChange(of: controller.sidebarSelection) { historyCorrection = nil }
        .onChange(of: term) { historyCorrection = nil }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            guard let request else { completedSearch = nil; return }
            let hits = await controller.searchHistory(request.query)
            guard !Task.isCancelled, controller.isSearchingHistory, controller.sidebarSelection == .home,
                  request.revision == controller.historyRevision, request.calendar == .current,
                  request.query == query.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            let results = SearchResults(request: request, hits: hits)
            completedSearch = results
#if DEBUG
            scene.searchCompleted?(results)
#endif
        }
    }
}

private struct DeletionNotice: View {
    let deletion: PendingTranscriptDeletion
    let editing: Bool
    let undo: () -> Void
    let interaction: (Bool) -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .callout) private var size: CGFloat = 13
    @State private var hovered = false
    @FocusState private var focused: Bool
    private enum Element: Hashable { case message, action }
    @AccessibilityFocusState private var reading: Element?

    var body: some View {
        let shell = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let edge = contrast == .increased ? WindowStyle.tertiary : Color(white: 0.22)
        let actionDescription = deletion.restoreFailed ? "Retry restoring transcripts" : "Undo deletion"
        HStack(spacing: 0) {
            Text(deletion.title)
                .font(.system(size: size))
                .foregroundStyle(contrast == .increased ? WindowStyle.primary : Color(white: 0.74))
                .padding(.leading, 14)
                .padding(.trailing, 11)
                .accessibilityFocused($reading, equals: .message)
            Button(action: undo) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.uturn.backward")
                    Text(deletion.restoreFailed ? "Try again" : "Undo")
                }
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(WindowStyle.primary)
                .padding(.horizontal, 12)
                .frame(minHeight: max(36, size + 16))
                .background(Color(white: 0.15), in: UnevenRoundedRectangle(bottomTrailingRadius: 12, topTrailingRadius: 12))
                .overlay(alignment: .leading) { Rectangle().fill(edge).frame(width: 1).accessibilityHidden(true) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .keyboardShortcut(editing ? nil : KeyboardShortcut("z", modifiers: .command))
            .help(editing ? actionDescription : "\(actionDescription) (⌘Z)")
            .accessibilityLabel(actionDescription)
            .accessibilityFocused($reading, equals: .action)
        }
        .background(Color(white: 0.095), in: shell)
        .overlay { shell.strokeBorder(edge, lineWidth: 1).allowsHitTesting(false).accessibilityHidden(true) }
        .shadow(color: .black.opacity(0.3), radius: 3, y: 2)
        .onHover { hovered = $0 }
        .padding(.top, 8)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .background(WindowStyle.background)
        .onChange(of: hovered || focused || reading != nil) { _, active in interaction(active) }
        .onDisappear { interaction(false) }
    }
}

@MainActor
final class MainWindowChrome: NSObject, NSToolbarDelegate, NSTextFieldDelegate {
    static let initialSize = NSSize(width: 680, height: 720)
    static let minimumSize = NSSize(width: 560, height: 480)

    private static let toolbarLeading: CGFloat = 92
    private let controller: AppController
    private let toolbar = NSToolbar(identifier: "MainWindow")
    private let history = NSButton(title: "History", target: nil, action: nil)
    private let dictionary = NSButton(title: "Dictionary", target: nil, action: nil)
    private let gear = NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")!,
                                target: nil, action: nil)
    private let magnifier = NSButton(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")!,
                                     target: nil, action: nil)
    private let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close search")!,
                                 target: nil, action: nil)
    private let searchSlot = NSView(frame: NSRect(x: 0, y: 0, width: 214, height: 28))
    private let searchBox = NSView(frame: NSRect(x: 196, y: 0, width: 18, height: 28))
    private(set) lazy var searchField: NSTextField = {
        let field = NSTextField(frame: NSRect(x: 30, y: 5, width: 157, height: 18))
        field.cell = SearchFieldCell(textCell: "")
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        field.font = .systemFont(ofSize: 13)
        field.textColor = NSColor(WindowStyle.primary)
        field.lineBreakMode = .byClipping
        field.isEditable = true
        field.allowsWritingTools = false
        return field
    }()

    private final class SearchFieldCell: NSTextFieldCell {
        private lazy var editor: NSTextView = {
            let editor = NSTextView()
            editor.isFieldEditor = true
            editor.enabledTextCheckingTypes = 0
            return editor
        }()

        override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
    }
    private var query: Binding<String>?
    private var searching = false
    private var searchKeyMonitor: Any?
    private var restoreScroll: (() -> Void)?
    private weak var window: NSWindow?
    private var configuredOnboarding: Bool?
    private var displayedSelection: SidebarSelection?
    private let bar = NSView()
    private let tabs = NSStackView()
    private let tools = NSStackView()
    private lazy var barWidth = bar.widthAnchor.constraint(equalToConstant: 0)

    init(controller: AppController) {
        self.controller = controller
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsDisplayModeCustomization = false
        toolbar.allowsUserCustomization = false
        for (button, action) in [(history, #selector(showHistory)), (dictionary, #selector(showDictionary)),
                                 (magnifier, #selector(toggleSearch)), (gear, #selector(toggleSettings)), (close, #selector(toggleSearch))] {
            button.isBordered = false
            button.target = self
            button.action = action
        }
        gear.setAccessibilityLabel("Settings")
        gear.toolTip = "Settings (⌘,)"
        close.setAccessibilityLabel("Close search")
        close.toolTip = "Close search (Esc)"
        for (button, size) in [(gear, 13.0), (magnifier, 13.0), (close, 10.0)] {
            button.image = button.image?.withSymbolConfiguration(.init(pointSize: size, weight: .regular))
        }
        gear.widthAnchor.constraint(equalToConstant: 18).isActive = true
        gear.heightAnchor.constraint(equalToConstant: 28).isActive = true
        searchSlot.widthAnchor.constraint(equalToConstant: 214).isActive = true
        searchSlot.heightAnchor.constraint(equalToConstant: 28).isActive = true
        magnifier.frame = NSRect(x: 0, y: 0, width: 18, height: 28)
        searchBox.addSubview(magnifier)
        searchSlot.addSubview(searchBox)
        tools.detachesHiddenViews = false
        for (stack, views, gap) in [(tabs, [history, dictionary], 18.0), (tools, [searchSlot, gear], 14.0)] {
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = gap
            for view in views { stack.addArrangedSubview(view) }
            bar.addSubview(stack)
        }
        bar.heightAnchor.constraint(equalToConstant: 28).isActive = true
        barWidth.isActive = true
    }

    func attach(to window: NSWindow, onboarded: Bool, updateTitlebarHeight: @escaping (CGFloat) -> Void) {
        if self.window !== window {
            self.window = window
            configuredOnboarding = nil
            NotificationCenter.default.addObserver(self, selector: #selector(alignToolbar),
                                                   name: NSWindow.didResizeNotification, object: window)
        }
        if configuredOnboarding == onboarded {
            if onboarded { updateButtons() }
            return
        }
        configuredOnboarding = onboarded
        window.backgroundColor = WindowStyle.backgroundNS
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unified
        window.tabbingMode = .disallowed
        window.collectionBehavior.subtract([.fullScreenPrimary, .fullScreenAuxiliary])
        window.collectionBehavior.insert(.fullScreenNone)
        window.styleMask.insert(.fullSizeContentView)
        if onboarded {
            updateButtons()
            alignToolbar()
            window.toolbar = toolbar
            controller.focusSearchField = { [weak self] in
                guard let self else { return }
                if self.searching { self.window?.makeFirstResponder(self.searchField) }
                else { self.updateSearch() }
            }
        } else {
            window.toolbar = nil
        }

        // The host finishes attaching its content size after viewDidMoveToWindow.
        Task { @MainActor [weak self, weak window] in
            guard let self, let window, self.window === window, configuredOnboarding == onboarded else { return }
            let minimum = Self.minimumSize
            var frame = window.frame
            updateTitlebarHeight(frame.height - window.contentLayoutRect.height)
            let width = max(frame.width, minimum.width)
            let height = max(frame.height, minimum.height)
            if width != frame.width || height != frame.height {
                frame.origin.y -= height - frame.height
                frame.size = NSSize(width: width, height: height)
                window.setFrame(frame, display: false)
            }
        }
    }

    func connectQuery(_ query: Binding<String>) {
        self.query = query
        updateSearch()
    }

    private func updateSearch() {
        let open = controller.isSearchingHistory && controller.sidebarSelection != .settings
        guard open != searching else { return }
        searching = open
        if open {
            restoreScroll = bookmarkScroll()
            if searchField.superview == nil {
                searchBox.wantsLayer = true
                searchBox.layer?.cornerRadius = 8
                searchBox.layer?.masksToBounds = true
                searchBox.addSubview(searchField)
                close.frame = NSRect(x: 190, y: 0, width: 24, height: 28)
                searchBox.addSubview(close)
            }
            let label = controller.previousPage == .dictionary ? "Search Dictionary" : "Search History"
            searchField.setAccessibilityLabel(label)
            searchField.placeholderAttributedString = NSAttributedString(string: label, attributes: [
                .foregroundColor: NSColor(WindowStyle.tertiary)
            ])
            searchField.stringValue = query?.wrappedValue ?? ""
            searchField.isHidden = false
            close.isHidden = false
        } else {
            window?.makeFirstResponder(nil)
            searchField.isHidden = true
            close.isHidden = true
            if let searchKeyMonitor { NSEvent.removeMonitor(searchKeyMonitor) }
            searchKeyMonitor = nil
            restoreAfterLayout()
            restoreScroll = nil
        }
        magnifier.frame.origin.x = open ? 6 : 0
        searchBox.layer?.backgroundColor = open ? NSColor(WindowStyle.raised).cgColor : nil
        searchBox.layer?.borderColor = NSColor(WindowStyle.future).cgColor
        searchBox.layer?.borderWidth = open ? 0.5 : 0
        let target = NSRect(x: open ? 0 : 196, y: 0, width: open ? 214 : 18, height: 28)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            searchBox.animator().frame = target
        }
        if open {
            window?.makeFirstResponder(searchField)
            searchKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                return self.handleSearchUndo(event) ? nil : event
            }
        }
    }

    func handleSearchUndo(_ event: NSEvent) -> Bool {
        guard controller.pendingTranscriptDeletion != nil, event.charactersIgnoringModifiers == "z",
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return false }
        if let editor = window?.firstResponder as? NSTextView, editor.isEditable,
           editor !== searchField.currentEditor() { return false }
        controller.undoPendingDeletion()
        return true
    }

    @objc private func alignToolbar() {
        guard let window else { return }
        let margin = (window.frame.width - WindowStyle.width) / 2
        barWidth.constant = margin + WindowStyle.width - Self.toolbarLeading
        tabs.frame = NSRect(x: max(0, margin - Self.toolbarLeading), y: 0, width: tabs.fittingSize.width, height: 28)
        tools.frame = NSRect(x: barWidth.constant - 246, y: 0, width: 246, height: 28)
    }

    func controlTextDidChange(_ notification: Notification) { submitSearchTerm() }

    func submitSearchTerm() {
        guard query?.wrappedValue != searchField.stringValue else { return }
        if query?.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
           searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            restoreAfterLayout()
        }
        query?.wrappedValue = searchField.stringValue
    }

    private func bookmarkScroll() -> (() -> Void)? {
        func findScroll(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap { findScroll($0) }.first
        }
        guard let root = window?.contentView, let scroll = findScroll(root), let document = scroll.documentView else { return nil }
        let origin = scroll.contentView.bounds.origin
        let visible = scroll.documentVisibleRect
        func findTranscript(_ view: NSView) -> NSTextView? {
            if let text = view as? SelectableTranscript,
               visible.contains(text.convert(text.bounds, to: document).origin) { return text }
            return view.subviews.lazy.compactMap { findTranscript($0) }.first
        }
        let anchor = findTranscript(document)
        let y = anchor?.convert(.zero, to: document).y ?? 0
        return { [weak scroll, weak anchor] in
            guard let scroll, let document = scroll.documentView else { return }
            var point = origin
            if let anchor, anchor.isDescendant(of: document) {
                point.y += anchor.convert(.zero, to: document).y - y
            }
            scroll.contentView.scroll(to: point)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func restoreAfterLayout() {
        let restore = restoreScroll
        Task { @MainActor [weak self] in
            guard let self, !self.searching || self.query?.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true else { return }
            self.window?.contentView?.layoutSubtreeIfNeeded()
            restore?()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) { return true }
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        toggleSearch()
        return true
    }

    func updateButtons() {
        let selection = controller.sidebarSelection
        guard selection != displayedSelection else { return }
        displayedSelection = selection
        for (button, page) in [(history, SidebarSelection.home), (dictionary, .dictionary)] {
            let color = selection == page ? WindowStyle.primary : WindowStyle.tertiary
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .font: WindowStyle.tab, .foregroundColor: NSColor(color)
            ])
            button.setAccessibilitySelected(selection == page)
        }
        gear.contentTintColor = NSColor(selection == .settings ? WindowStyle.primary : WindowStyle.tertiary)
        gear.state = selection == .settings ? .on : .off
        magnifier.contentTintColor = NSColor(WindowStyle.tertiary)
        close.contentTintColor = NSColor(WindowStyle.tertiary)
        searchSlot.isHidden = selection == .settings
        let label = controller.previousPage == .dictionary ? "Search Dictionary" : "Search History"
        magnifier.setAccessibilityLabel(label)
        magnifier.toolTip = "\(label) (⌘F)"
        if searching { searchField.setAccessibilityLabel(label) }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("pages")]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "Pages and search"
        item.view = bar
        item.isBordered = false
        return item
    }

    @objc private func toggleSearch() {
        controller.isSearchingHistory.toggle()
        if !controller.isSearchingHistory { query?.wrappedValue = "" }
        updateSearch()
    }

#if DEBUG
    func clickSearch() { magnifier.performClick(nil) }
    func clickCloseSearch() { close.performClick(nil) }

    func checkGeometry(window: NSWindow, settings: Bool, searching: Bool) {
        let column = (window.frame.width - WindowStyle.width) / 2
        let gearFrame = gear.convert(gear.bounds, to: nil)
        let tabFrame = history.convert(history.bounds, to: nil)
        let lightFrame = window.standardWindowButton(.zoomButton)!.convert(
            window.standardWindowButton(.zoomButton)!.bounds, to: nil
        )
        precondition(abs(gearFrame.maxX - (column + WindowStyle.width)) < 1.5,
                     "Gear does not align: \(gearFrame) / \(tools.frame)")
        precondition(abs(tabFrame.minX - max(column, Self.toolbarLeading)) < 1.5, "Tabs do not align: \(tabFrame)")
        precondition(abs(lightFrame.midY - tabFrame.midY) < 1.5)
        precondition(window.collectionBehavior.contains(.fullScreenNone) && window.styleMask.contains(.resizable))
        precondition(window.maxSize.width > 10_000 && window.maxSize.height > 10_000)
        precondition(searchSlot.isHidden == settings)
        if !settings {
            let searchFrame = searchBox.convert(searchBox.bounds, to: nil)
            precondition(abs(gearFrame.minX - searchFrame.maxX - 14) < 1.5)
            precondition(searchFrame.width == (searching ? 214 : 18))
        }
    }
#endif

    @objc private func showHistory() { controller.sidebarSelection = .home }
    @objc private func showDictionary() { controller.sidebarSelection = .dictionary }
    @objc private func toggleSettings() {
        controller.sidebarSelection = controller.sidebarSelection == .settings ? controller.previousPage : .settings
    }
}

private struct ConnectWindow: NSViewRepresentable {
    let controller: AppController
    let chrome: MainWindowChrome?
    let onboarded: Bool
    let selection: SidebarSelection
    let searching: Bool
    @Binding var query: String
    @Binding var titlebarHeight: CGFloat

    func makeCoordinator() -> MainWindowChrome { chrome ?? MainWindowChrome(controller: controller) }

    func makeNSView(context: Context) -> Connection { Connection() }

    func updateNSView(_ view: Connection, context: Context) {
        let chrome = context.coordinator
        let configure: (NSWindow) -> Void = { window in
            chrome.attach(to: window, onboarded: onboarded) { height in
                if titlebarHeight != height { titlebarHeight = height }
            }
            chrome.connectQuery($query)
        }
        view.connect = configure
        if let window = view.window { configure(window) }
    }

    final class Connection: NSView {
        var connect: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { connect?(window) }
        }
    }
}

struct PageScrollVisibility: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> Bridge { Bridge() }
    func updateNSView(_ view: Bridge, context: Context) { view.pageHidden = !enabled }

    final class Bridge: NSView {
        var pageHidden = false {
            didSet { enclosingScrollView?.isHidden = pageHidden }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            enclosingScrollView?.isHidden = pageHidden
        }
    }
}
