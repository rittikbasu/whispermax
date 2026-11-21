import AppKit
import SwiftUI

struct MainWindow: View {
    @Environment(AppController.self) private var controller
    var fixedDate: Date?
    @State private var today = Date()
    var scene = HistoryScene()
    var openDictionaryEntry: UUID?
    var connectsWindow = true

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
            if connectsWindow {
                ConnectWindow(controller: controller, onboarded: controller.hasCompletedOnboarding,
                              selection: controller.sidebarSelection)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in today = Date() }
        .onExitCommand {
            if controller.sidebarSelection == .settings { controller.sidebarSelection = controller.previousPage }
        }
    }

    private var pages: some View {
        let settings = controller.sidebarSelection == .settings
        return ZStack {
            Group {
                if controller.previousPage == .dictionary {
                    DictionaryPage(now: fixedDate ?? today, openEntry: openDictionaryEntry)
                } else {
                    HistoryPage(now: fixedDate ?? today, scene: scene)
                }
            }
            .opacity(settings ? 0 : 1)
            .allowsHitTesting(!settings)
            .accessibilityHidden(settings)

            if settings {
                ScrollView {
                    SettingsSection()
                        .frame(maxWidth: WindowStyle.width)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

@MainActor
final class MainWindowChrome: NSObject, NSToolbarDelegate {
    static let initialSize = NSSize(width: 680, height: 720)
    static let minimumSize = NSSize(width: 560, height: 480)

    private let controller: AppController
    private let toolbar = NSToolbar(identifier: "MainWindow")
    private let history = NSButton(title: "History", target: nil, action: nil)
    private let dictionary = NSButton(title: "Dictionary", target: nil, action: nil)
    private let gear = NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")!,
                                target: nil, action: nil)
    private var initialFrame: NSRect?

    init(controller: AppController) {
        self.controller = controller
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsDisplayModeCustomization = false
        toolbar.allowsUserCustomization = false
        for (button, action) in [(history, #selector(showHistory)), (dictionary, #selector(showDictionary)),
                                 (gear, #selector(toggleSettings))] {
            button.isBordered = false
            button.target = self
            button.action = action
        }
        gear.setAccessibilityLabel("Settings")
    }

    func attach(to window: NSWindow, onboarded: Bool) {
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

    func updateButtons() {
        let selection = controller.sidebarSelection
        for (button, page) in [(history, SidebarSelection.home), (dictionary, .dictionary)] {
            let color = selection == page ? WindowStyle.primary : WindowStyle.tertiary
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .font: WindowStyle.tab, .foregroundColor: NSColor(color)
            ])
            button.setAccessibilitySelected(selection == page)
        }
        gear.contentTintColor = NSColor(selection == .settings ? WindowStyle.primary : WindowStyle.tertiary)
        gear.state = selection == .settings ? .on : .off
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("pages"), .flexibleSpace, .init("settings")]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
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
        } else {
            item.label = "Settings"
            gear.frame.size = NSSize(width: 28, height: 28)
            item.view = gear
        }
        item.isBordered = false
        item.style = .plain
        return item
    }

    @objc private func showHistory() { controller.sidebarSelection = .home }
    @objc private func showDictionary() { controller.sidebarSelection = .dictionary }
    @objc private func toggleSettings() {
        controller.sidebarSelection = controller.sidebarSelection == .settings ? controller.previousPage : .settings
    }
}

private struct ConnectWindow: NSViewRepresentable {
    let controller: AppController
    let onboarded: Bool
    let selection: SidebarSelection

    func makeCoordinator() -> MainWindowChrome { MainWindowChrome(controller: controller) }

    func makeNSView(context: Context) -> Connection { Connection() }

    func updateNSView(_ view: Connection, context: Context) {
        let chrome = context.coordinator
        let configure: (NSWindow) -> Void = { window in chrome.attach(to: window, onboarded: onboarded) }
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
