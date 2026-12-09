import AppKit
import ServiceManagement
import SwiftUI

struct SettingsPage: View {
    @Environment(AppController.self) private var controller
    @AppStorage("LearnFromCorrections") private var learnFromCorrections = true
    @AppStorage("RestoreClipboard") private var restoreClipboard = true
    @State private var loginStatus: SMAppService.Status = .notRegistered
    @State private var loginChangeFailed = false
    @State private var confirmClear = false
    @State private var diagnosticsFeedback: String?
    @State private var copyingDiagnostics = false
    @State private var shortcutMonitor: Any?
    @State private var candidate: UInt16?
    @ScaledMetric(relativeTo: .body) private var bodySize = WindowStyle.bodySize
    @ScaledMetric(relativeTo: .caption) private var smallSize: CGFloat = 12
    var renderLogin: Bool?
    var renderDiagnosticsCopied = false
    var update: (version: String, restart: () -> Void)?
    var updates: AppUpdateController?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                heading("Dictating")
                row("Shortcut", shortcutDetail) {
                    if controller.usesOptionTapShortcut {
                        Button(action: toggleShortcutRecording) {
                            if controller.isRecordingShortcut { Text("Press a modifier key…") }
                            else { ShortcutKeycaps(modifier: controller.shortcutModifier) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(controller.isRecordingShortcut ? "Cancel recording shortcut"
                                            : "Change shortcut, currently \(controller.shortcutModifier.title)")
                        .help("Option, Command, Control, Shift or Fn")
                    } else {
                        Text(controller.hotkeyDisplay == "Menu Bar" ? "Menu bar" : controller.hotkeyDisplay)
                    }
                }
                row("Microphone", microphoneDetail) { microphonePicker }

                heading("Afterwards").padding(.top, 28)
                row("Learn from my corrections") {
                    settingsToggle("Learn from my corrections", $learnFromCorrections)
                }
                row("Restore my clipboard after pasting") {
                    settingsToggle("Restore my clipboard after pasting", $restoreClipboard)
                }
                row("Keep what I said", "Daily totals hold numbers, not words. Audio is kept only when a dictation couldn't be transcribed, so you can retry it.") {
                    Picker("Keep what I said", selection: Binding(
                        get: { controller.historyRetention },
                        set: { controller.setHistoryRetention($0) }
                    )) {
                        ForEach(HistoryRetention.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .padding(.trailing, -6)
                }
                Button("Clear history…") { confirmClear = true }
                    .buttonStyle(QuietLinkStyle())
                    .font(.system(size: smallSize))
                    .frame(maxWidth: .infinity, alignment: .leading)

                heading("On this Mac").padding(.top, 28)
                row("Open at login", loginDetail) {
                    if renderLogin == nil, let approve = LoginItem.main.approvalAction(for: loginStatus) {
                        Button("Open System Settings", action: approve)
                            .controlSize(.small)
                    } else {
                        settingsToggle("Open at login", Binding(get: {
                            renderLogin ?? (loginStatus == .enabled)
                        }, set: { changeLogin($0) }))
                        .disabled(loginStatus == .notFound)
                    }
                }
                row(controller.modelDisplayName, modelDetail) {
                    if let download = controller.modelDownload {
                        ProgressView(value: Double(download.received), total: Double(download.total))
                            .frame(width: 72)
                            .accessibilityLabel("Speech model download progress")
                    } else if controller.modelFailure != nil || controller.modelSetup == .missing || controller.modelSetup == .failed {
                        Button("Retry", action: controller.retryModelPreparation).controlSize(.small)
                    } else {
                        Text(controller.modelSetup == .ready ? "Ready" : "Preparing")
                    }
                }
                row("whispermax \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")",
                    update.map { "Version \($0.version) is downloaded." }
                    ?? updates?.availableUpdate.map { "Version \($0.version) is available." }) {
                    if let update {
                        Button("Restart to update", action: update.restart).controlSize(.small)
                    } else if let updates, updates.isStarted {
                        Button(updates.availableUpdate == nil ? "Check for updates…" : "Update…", action: updates.checkForUpdates)
                            .controlSize(.small)
                            .disabled(!updates.canCheckForUpdates)
                    }
                }
                copyDiagnosticsButton
            }
            .frame(maxWidth: WindowStyle.width)
            .padding(.horizontal, 24)
            .padding(.top, 6)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity)
        }
        .windowScrollFade()
        .alert("Clear history?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear history", role: .destructive) { controller.clearHistory() }
        } message: {
            Text("This deletes your transcripts and recordings. Your daily totals stay.")
        }
        .onAppear {
            controller.audioInput.refresh()
            refreshLogin()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLogin()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if controller.isRecordingShortcut { stopShortcutRecording() }
        }
        .onDisappear(perform: stopShortcutRecording)
    }

    private static let copiedDiagnostics = "Copied"

    private var copyDiagnosticsButton: some View {
        Button(action: copyDiagnostics) {
            // The longest label holds the width, so the result text swaps in place without shifting anything.
            Text("Nothing to copy yet")
                .hidden()
                .overlay(alignment: .leading) {
                    Text(renderDiagnosticsCopied ? Self.copiedDiagnostics : diagnosticsFeedback ?? "Copy diagnostics")
                }
        }
        .buttonStyle(QuietLinkStyle())
        .font(.system(size: smallSize))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("Copy diagnostics")
        .help("For bug reports: app names and timings from the last day, never what you said.")
    }

    private func copyDiagnostics() {
        guard !copyingDiagnostics else { return }
        copyingDiagnostics = true
        Task {
            let feedback: String
            switch await controller.diagnostics.export() {
            case .rows(let report):
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(report, forType: .string)
                feedback = Self.copiedDiagnostics
            case .empty: feedback = "Nothing to copy yet"
            case .unreadable: feedback = "Couldn't copy"
            }
            diagnosticsFeedback = feedback
            if let app = NSApp {
                NSAccessibility.post(element: app, notification: .announcementRequested,
                                     userInfo: [.announcement: feedback, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
            try? await Task.sleep(for: .seconds(2))
            diagnosticsFeedback = nil
            copyingDiagnostics = false
        }
    }

    private var shortcutDetail: String {
        if controller.usesOptionTapShortcut { return "Tap twice to start, once to stop." }
        if controller.hotkeyDisplay == "Menu Bar" { return "Start from the menu bar. Allow Accessibility to paste into apps." }
        return "Press once to start or stop. Allow Accessibility to paste into apps."
    }

    private var microphoneDetail: String? {
        controller.audioInput.usesBuiltInInputFallback ? "Uses the built-in mic instead of Bluetooth." : nil
    }

    private var microphonePicker: some View {
        Picker("Microphone", selection: Binding<String?>(
            get: {
                if controller.audioInput.prefersSystemDefaultInput { return nil }
                return controller.audioInput.devices.first(where: controller.audioInput.isPreferredInput)?.uid ?? ""
            },
            set: { uid in
                if let uid {
                    if let device = controller.audioInput.devices.first(where: { $0.uid == uid }) {
                        controller.chooseAudioInput(device)
                    }
                } else {
                    controller.chooseAudioInput(nil)
                }
            }
        )) {
            Text("Automatic").tag(nil as String?)
            ForEach(controller.audioInput.devices) { Text($0.name).tag(Optional($0.uid)) }
            if let pinned = controller.audioInput.preferredPinnedInput, !controller.audioInput.devices.contains(where: pinned.matches) {
                Text("\(pinned.name) unavailable").tag(Optional("")).disabled(true)
            }
        }
        .labelsHidden()
        .buttonStyle(.borderless)
        .frame(maxWidth: 190, alignment: .trailing)
        .padding(.trailing, -6)
    }

    private func row<Control: View>(_ title: String, _ detail: String? = nil, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: bodySize))
                if let detail {
                    Text(detail).font(.system(size: smallSize)).foregroundStyle(WindowStyle.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            control()
                .font(.system(size: smallSize + 1))
                .foregroundStyle(WindowStyle.secondary)
        }
        .padding(.vertical, 7)
        .frame(minHeight: 38)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: smallSize, weight: .medium))
            .foregroundStyle(WindowStyle.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
            .padding(.bottom, 7)
    }

    private func settingsToggle(_ title: String, _ value: Binding<Bool>) -> some View {
        Toggle(title, isOn: value)
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
    }

    private var loginDetail: String? {
        if loginStatus == .requiresApproval { return "Off. Enable in System Settings to open at login." }
        if loginStatus == .notFound { return "Unavailable on this Mac." }
        if loginChangeFailed { return "Couldn’t change whether whispermax opens at login." }
        return nil
    }

    private var modelDetail: String {
        if let download = controller.modelDownloadDetail { return download }
        if let failure = controller.modelFailure { return failure }
        switch controller.modelSetup {
        case .missing, .failed: return "Couldn’t prepare the speech model."
        default: return "The speech model. Runs entirely on this Mac."
        }
    }

    private func refreshLogin() {
        if renderLogin == nil { loginStatus = LoginItem.main.status() }
    }

    private func changeLogin(_ enabled: Bool) {
        guard renderLogin == nil else { return }
        do {
            try LoginItem.main.setEnabled(enabled)
            loginChangeFailed = false
        } catch {
            loginChangeFailed = true
        }
        refreshLogin()
    }

    private func toggleShortcutRecording() {
        if controller.isRecordingShortcut {
            stopShortcutRecording()
            return
        }
        controller.isRecordingShortcut = true
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { event in
            if event.type == .keyDown {
                candidate = nil
                if event.keyCode == 53 { stopShortcutRecording() }
                return nil
            }
            guard let modifier = ShortcutModifier(keyCode: event.keyCode) else { candidate = nil; return event }
            let flags = event.modifierFlags.intersection([.option, .command, .control, .shift, .function])
            if flags == modifier.eventFlag, candidate == nil {
                candidate = event.keyCode
            } else if flags.isEmpty, candidate == event.keyCode {
                controller.shortcutModifier = modifier
                stopShortcutRecording()
            } else {
                candidate = nil
            }
            return nil
        }
    }

    private func stopShortcutRecording() {
        if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
        shortcutMonitor = nil
        candidate = nil
        controller.isRecordingShortcut = false
    }
}

struct ShortcutKeycaps: View {
    let modifier: ShortcutModifier

    var body: some View {
        HStack(spacing: 4) {
            Keycap(modifier.symbol, size: 12)
            Keycap(modifier.symbol, size: 12)
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// Quiet text actions: tertiary at rest, brighter on hover or press, like the window's tabs.
private struct QuietLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration) }

    private struct Label: View {
        let configuration: Configuration
        @State private var hovered = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovered || configuration.isPressed ? WindowStyle.primary : WindowStyle.tertiary)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}
