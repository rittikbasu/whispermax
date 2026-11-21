import AppKit
import SwiftUI

struct MainWindow: View {
    @Environment(AppController.self) private var controller
    var fixedDate: Date?
    @State private var today = Date()
    var scene = HistoryScene()
    var openDictionaryEntry: UUID?
    var chrome: MainWindowChrome?
    var renderLogin: Bool?
    var initialMatches: [Int] = []
    @State var query = ""
    @State var resultCount: Int? = nil

    var body: some View {
        Group {
            if controller.hasCompletedOnboarding {
                pages
                    .frame(minWidth: 560, minHeight: 430)
            } else {
                OnboardingView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WindowStyle.background.ignoresSafeArea())
        .foregroundStyle(WindowStyle.primary)
        .tint(WindowStyle.filled)
        .preferredColorScheme(.dark)
        .background {
            ConnectWindow(controller: controller, chrome: chrome, onboarded: controller.hasCompletedOnboarding,
                          selection: controller.sidebarSelection, searching: controller.isSearchingHistory,
                          query: $query, resultCount: $resultCount, displayedCount: resultCount)
        }
        .overlay(alignment: .bottomTrailing) {
            VStack(alignment: .trailing, spacing: 6) {
                if let message = controller.historyStorageMessage {
                    Text(message).padding(10).background(WindowStyle.raised, in: WindowStyle.row)
                }
                if let message = controller.historyRetryMessage {
                    HStack {
                        Text(message)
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
                if let deletion = controller.pendingTranscriptDeletion {
                    HStack(spacing: 12) {
                        Text(deletion.title)
                        Button("Undo", action: controller.undoPendingDeletion)
                            .keyboardShortcut("z", modifiers: .command)
                    }
                    .padding(10)
                    .background(WindowStyle.raised, in: WindowStyle.row)
                }
            }
            .font(WindowStyle.small)
            .padding(16)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in today = Date() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if (notification.object as? NSWindow)?.toolbar?.identifier == "MainWindow" {
                closeSearch()
            }
        }
        .onExitCommand {
            if controller.isSearchingHistory { closeSearch() }
            else if controller.sidebarSelection == .settings { controller.sidebarSelection = controller.previousPage }
        }
        .onChange(of: controller.isSearchingHistory) { _, searching in
            if !searching {
                query = ""
                resultCount = nil
            }
        }
    }

    private func closeSearch() {
        controller.isSearchingHistory = false
    }

    private var pages: some View {
        let settings = controller.sidebarSelection == .settings
        let searching = controller.isSearchingHistory
        return ZStack {
            Group {
                if controller.previousPage == .dictionary {
                    DictionaryPage(now: fixedDate ?? today, openEntry: openDictionaryEntry)
                } else {
                    HistoryPage(now: fixedDate ?? today, scene: scene)
                }
            }
            .opacity(settings || searching ? 0 : 1)
            .allowsHitTesting(!settings && !searching)
            .disabled(settings || searching)
            .accessibilityHidden(settings || searching)

            if searching {
                SearchResults(resultCount: $resultCount, query: query, initial: initialMatches)
            } else if settings {
                SettingsPage(renderLogin: renderLogin)
            }
        }
    }
}

@MainActor
final class MainWindowChrome: NSObject, NSToolbarDelegate, NSSearchFieldDelegate {
    static let initialSize = NSSize(width: 680, height: 720)
    static let minimumSize = NSSize(width: 560, height: 480)

    private let controller: AppController
    private let toolbar = NSToolbar(identifier: "MainWindow")
    private let history = NSButton(title: "History", target: nil, action: nil)
    private let dictionary = NSButton(title: "Dictionary", target: nil, action: nil)
    private let gear = NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")!,
                                target: nil, action: nil)
    private let magnifier = NSButton(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")!,
                                     target: nil, action: nil)
    private(set) lazy var searchField: NSSearchField = {
        let field = NSSearchField()
        field.placeholderString = "Search history"
        field.setAccessibilityLabel("Search history")
        field.delegate = self
        field.target = self
        field.action = #selector(submitSearchTerm)
        field.font = .systemFont(ofSize: 13)
        field.sendsSearchStringImmediately = true
        field.bezelStyle = .roundedBezel
        field.isBezeled = true
        field.drawsBackground = true
        return field
    }()
    private(set) lazy var searchCount: NSTextField = {
        let count = NSTextField(labelWithString: "")
        count.font = .systemFont(ofSize: 12)
        count.textColor = NSColor(WindowStyle.tertiary)
        count.setContentHuggingPriority(.required, for: .horizontal)
        return count
    }()
    private let searchItem = NSToolbarItem.Identifier("searchField")
    private var searchWidth: NSLayoutConstraint?
    private var query: Binding<String>?
    private var resultCount: Binding<Int?>?
    private var searching = false
    private var searchKeyMonitor: Any?
    private weak var window: NSWindow?
    private var initialFrame: NSRect?
    private var configuredOnboarding: Bool?
    private var displayedSelection: SidebarSelection?

    init(controller: AppController) {
        self.controller = controller
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsDisplayModeCustomization = false
        toolbar.allowsUserCustomization = false
        for (button, action) in [(history, #selector(showHistory)), (dictionary, #selector(showDictionary)),
                                 (magnifier, #selector(startSearch)), (gear, #selector(toggleSettings))] {
            button.isBordered = false
            button.target = self
            button.action = action
        }
        gear.setAccessibilityLabel("Settings")
        magnifier.setAccessibilityLabel("Search history")
        magnifier.toolTip = "Search history (⌘F)"
    }

    func attach(to window: NSWindow, onboarded: Bool) {
        if self.window !== window {
            self.window = window
            configuredOnboarding = nil
            NotificationCenter.default.addObserver(self, selector: #selector(resizeSearch),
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
        if onboarded {
            if window.toolbar !== toolbar { window.toolbar = toolbar }
            if let initialFrame {
                window.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                window.styleMask.formUnion([.resizable, .miniaturizable])
                window.collectionBehavior.remove(.fullScreenNone)
                window.collectionBehavior.insert(.fullScreenPrimary)
                window.delegate = nil
                window.minSize = Self.minimumSize
                window.setFrame(initialFrame, display: true)
                self.initialFrame = nil
            }
            window.minSize = Self.minimumSize
            updateButtons()
        } else {
            if initialFrame == nil { initialFrame = window.frame }
            window.toolbar = nil
        }
    }

    func updateSearch(searching: Bool, query: Binding<String>, count: Binding<Int?>, displayedCount: Int?) {
        guard searching || self.searching else { return }
        self.query = query
        resultCount = count
        if searchField.stringValue != query.wrappedValue { searchField.stringValue = query.wrappedValue }
        searchCount.stringValue = displayedCount.map { "\($0.formatted()) \($0 == 1 ? "result" : "results")" } ?? ""
        if searching != self.searching {
            self.searching = searching
            toolbar.items.indices.reversed().forEach { toolbar.removeItem(at: $0) }
            for (index, item) in toolbarDefaultItemIdentifiers(toolbar).enumerated() {
                toolbar.insertItem(withItemIdentifier: item, at: index)
            }
            if searching {
                window?.makeFirstResponder(searchField)
                searchKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, event.window === self.window else { return event }
                    return self.handleSearchUndo(event) ? nil : event
                }
            } else {
                if let searchKeyMonitor { NSEvent.removeMonitor(searchKeyMonitor) }
                searchKeyMonitor = nil
                self.query = nil
                resultCount = nil
                window?.makeFirstResponder(nil)
            }
        }
        resizeSearch()
    }

    func handleSearchUndo(_ event: NSEvent) -> Bool {
        guard controller.pendingTranscriptDeletion != nil, event.charactersIgnoringModifiers == "z",
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return false }
        controller.undoPendingDeletion()
        return true
    }

    @objc private func resizeSearch() {
        if let width = window?.frame.width {
            searchWidth?.constant = width - 112
        }
    }

    func controlTextDidChange(_ notification: Notification) { submitSearchTerm() }

    @objc func submitSearchTerm() {
        guard query?.wrappedValue != searchField.stringValue else { return }
        let oldTerm = query?.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if oldTerm != searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) {
            searchCount.stringValue = ""
            resultCount?.wrappedValue = nil
        }
        query?.wrappedValue = searchField.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        controller.isSearchingHistory = false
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
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        searching ? [searchItem] : [.init("pages"), .flexibleSpace, .init("settings")]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("pages"), .flexibleSpace, .init("settings"), searchItem]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        if identifier.rawValue == "pages" {
            let tabs = NSStackView(views: [history, dictionary])
            tabs.orientation = .horizontal
            tabs.alignment = .centerY
            tabs.spacing = 18
            history.setAccessibilityLabel("History")
            dictionary.setAccessibilityLabel("Dictionary")
            item.label = "Pages"
            item.view = tabs
        } else if identifier == searchItem {
            let stack = NSStackView(views: [searchField, searchCount])
            stack.spacing = 9
            stack.alignment = .centerY
            let width = stack.widthAnchor.constraint(equalToConstant: (window?.frame.width ?? Self.initialSize.width) - 112)
            width.isActive = true
            searchWidth = width
            item.label = "Search history"
            item.view = stack
        } else {
            gear.frame.size = NSSize(width: 24, height: 28)
            magnifier.frame.size = NSSize(width: 24, height: 28)
            let tools = NSStackView(views: [magnifier, gear])
            tools.spacing = 5
            tools.alignment = .centerY
            item.label = "Search and Settings"
            item.view = tools
        }
        item.isBordered = false
        item.style = .plain
        return item
    }

    @objc private func startSearch() { controller.isSearchingHistory = true }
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
    @Binding var resultCount: Int?
    let displayedCount: Int?

    func makeCoordinator() -> MainWindowChrome { chrome ?? MainWindowChrome(controller: controller) }

    func makeNSView(context: Context) -> Connection { Connection() }

    func updateNSView(_ view: Connection, context: Context) {
        let chrome = context.coordinator
        let configure: (NSWindow) -> Void = { window in
            chrome.attach(to: window, onboarded: onboarded)
            chrome.updateSearch(searching: searching, query: $query, count: $resultCount, displayedCount: displayedCount)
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
