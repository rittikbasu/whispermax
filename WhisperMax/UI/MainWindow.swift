import AppKit
import SwiftUI

struct MainWindow: View {
    @Environment(AppController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var fixedDate: Date?
    @State private var today = Date()
    var scene = HistoryScene()
    var openDictionaryEntry: UUID?
    var renderLogin: Bool?
    var renderUpdate: (version: String, restart: () -> Void)?
    var updates: AppUpdateController?
    @State var query = ""
    @State private var dictionaryDraft: DictionaryPage.Draft?
    @State private var historyCorrection: HistoryCorrection?
    @State private var completedSearch: SearchResults?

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
        .foregroundStyle(WindowStyle.primary)
        .tint(WindowStyle.filled)
        .overlay(alignment: .bottomTrailing) {
            VStack(alignment: .trailing, spacing: 6) {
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
        .frame(width: 580)
        .frame(minHeight: 480 - (controller.onboarding.isComplete ? 52 : 32),
               maxHeight: controller.onboarding.isComplete ? .infinity : 448)
        .onChange(of: controller.onboarding.isComplete) { _, complete in
            guard complete, let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) else { return }
            // The next turn has the new maximum height.
            Task { @MainActor in
                var frame = window.frame
                frame.origin.y -= 720 - frame.height
                frame.size.height = 720
                window.setFrame(frame, display: true, animate: !reduceMotion)
            }
        }
        .background(WindowStyle.background.ignoresSafeArea())
        .toolbar {
            if controller.onboarding.isComplete {
                ToolbarItem(placement: .navigation) {
                    HStack(spacing: 18) {
                        tab("History", page: .home, shortcut: "⌘1")
                        tab("Dictionary", page: .dictionary, shortcut: "⌘2")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible)
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 14) {
                        if controller.sidebarSelection != .settings { search }
                        ToolbarButton(label: "Settings", hint: "Settings (⌘,)",
                                      selected: controller.sidebarSelection == .settings, hoverColor: WindowStyle.primary) {
                            controller.sidebarSelection = controller.sidebarSelection == .settings ? controller.previousPage : .settings
                        } content: {
                            Image(systemName: "gearshape")
                        }
                    }
                    .font(.system(size: 13))
                    .fixedSize()
                    .padding(.trailing, 31)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .windowFullScreenBehavior(.disabled)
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
            if (notification.object as? NSWindow)?.identifier?.rawValue == "main" {
                controller.holdDeletionNotice(false)
                controller.isSearchingHistory = false
                historyCorrection = nil
            }
        }
        .onExitCommand(perform: handleExitCommand)
        .onChange(of: controller.isSearchingHistory) { _, searching in
            if !searching {
                query = ""
                historyCorrection = nil
            }
        }
    }

    private func handleExitCommand() {
        if historyCorrection != nil { historyCorrection = nil }
        else if controller.isSearchingHistory { controller.isSearchingHistory = false }
        else if controller.sidebarSelection == .settings { controller.sidebarSelection = controller.previousPage }
    }

    private func tab(_ label: String, page: SidebarSelection, shortcut: String) -> some View {
        ToolbarButton(label: label, hint: "\(label) (\(shortcut))",
                      selected: controller.sidebarSelection == page, hoverColor: WindowStyle.secondary) {
            controller.sidebarSelection = page
        } content: {
            Text(label)
        }
    }

    private var search: some View {
        let expanded = controller.isSearchingHistory
        let label = controller.previousPage == .dictionary ? "Search Dictionary" : "Search History"
        return HStack(spacing: 8) {
            if expanded {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(WindowStyle.tertiary)
                    .accessibilityHidden(true)
                SearchInput(label: label, query: $query, controller: controller, onExit: handleExitCommand)
                ToolbarButton(label: "Close search", hint: "Close search (Esc)", hoverColor: WindowStyle.primary) {
                    controller.isSearchingHistory = false
                } content: {
                    Image(systemName: "xmark").font(.system(size: 10))
                }
            } else {
                ToolbarButton(label: label, hint: "\(label) (⌘F)", hoverColor: WindowStyle.primary) {
                    controller.isSearchingHistory = true
                } content: {
                    Image(systemName: "magnifyingglass")
                }
            }
        }
        .padding(.horizontal, expanded ? 9 : 0)
        .frame(width: expanded ? 214 : 16, height: 28)
        .background(WindowStyle.searchFill.opacity(expanded ? 1 : 0), in: RoundedRectangle(cornerRadius: 8))
        .clipped()
        // Keep the toolbar item's width stable while the field grows toward the tabs.
        .frame(width: 214, alignment: .trailing)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: expanded)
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

private struct SearchInput: View {
    let label: String
    @Binding var query: String
    let controller: AppController
    let onExit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $query, prompt: Text(label).foregroundStyle(WindowStyle.tertiary))
            .labelsHidden()
            .textFieldStyle(.plain)
            .tint(WindowStyle.filled)
            .foregroundStyle(WindowStyle.primary)
            .autocorrectionDisabled()
            .focused($focused)
            .task {
                let focus = $focused
                controller.focusSearchField = { focus.wrappedValue = true }
                focus.wrappedValue = true
            }
            .onDisappear { controller.focusSearchField = nil }
            .onExitCommand(perform: onExit)
    }
}

private struct ToolbarButton<Content: View>: View {
    let label: String
    let hint: String
    var selected = false
    let hoverColor: Color
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            content()
                .foregroundStyle(selected ? WindowStyle.primary : hovered ? hoverColor : WindowStyle.tertiary)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(hint)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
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
