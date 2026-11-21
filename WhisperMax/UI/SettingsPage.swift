import AppKit
import ServiceManagement
import SwiftUI

struct SettingsPage: View {
    @Environment(AppController.self) private var controller
    @AppStorage("LearnFromCorrections") private var learnFromCorrections = true
    @AppStorage("RestoreClipboard") private var restoreClipboard = true
    @State private var openAtLogin = false
    @State private var confirmClear = false
    @State private var shortcutMonitor: Any?
    @State private var candidate: UInt16?
    @ScaledMetric(relativeTo: .body) private var bodySize = WindowStyle.bodySize
    @ScaledMetric(relativeTo: .caption) private var smallSize: CGFloat = 12
    var renderLogin: Bool?
    var update: (version: String, restart: () -> Void)?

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
                row("Keep what I said", "Your daily totals are kept either way. They hold numbers, not words.") {
                    Picker("Keep what I said", selection: Binding(
                        get: { controller.legacyHistoryLimit == nil ? controller.historyRetention : nil },
                        set: { if let retention = $0 { controller.setHistoryRetention(retention) } }
                    )) {
                        if let limit = controller.legacyHistoryLimit { Text("Last \(limit) transcripts").tag(nil as HistoryRetention?) }
                        ForEach(HistoryRetention.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                    .labelsHidden()
                    .buttonStyle(.borderless)
                    .fixedSize()
                }
                Button("Clear history…") { confirmClear = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(WindowStyle.tertiary)
                    .font(.system(size: smallSize))
                    .frame(maxWidth: .infinity, alignment: .leading)

                heading("On this Mac").padding(.top, 28)
                row("Open at login") {
                    settingsToggle("Open at login", Binding(get: { renderLogin ?? openAtLogin }, set: { changeLogin($0) }))
                }
                row("Fluid Speech Pro", "The speech model. Runs entirely on this Mac.") {
                    if controller.isDownloading {
                        ProgressView(value: controller.downloadProgress)
                            .frame(width: 84)
                            .accessibilityLabel("Speech model download")
                    } else if controller.modelPreparationError != nil {
                        Button("Retry preparation", action: controller.retryModelPreparation).controlSize(.small)
                    } else if controller.phase == .loadingModel || controller.phase == .error(.modelLoading) {
                        Text("Preparing")
                    } else {
                        Text("Ready")
                    }
                }
                row("whispermax \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")",
                    update.map { "Version \($0.version) is downloaded." }) {
                    if let update {
                        Button("Restart to update", action: update.restart).controlSize(.small)
                    }
                }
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
            Button("Clear history", role: .destructive, action: controller.clearHistory)
        } message: {
            Text("This deletes the text of everything you have dictated. Your totals stay.")
        }
        .onAppear {
            controller.refreshInputDevices()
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

    private var shortcutDetail: String {
        if controller.usesOptionTapShortcut { return "Tap twice to start, once to stop." }
        if controller.hotkeyDisplay == "Menu Bar" { return "Choose Start Dictating in the menu bar." }
        return "Press once to start or stop. Allow Accessibility to use a tap shortcut."
    }

    private var microphoneDetail: String? {
        controller.usesBuiltInInputFallback ? "Uses the built-in mic instead of Bluetooth." : nil
    }

    private var microphonePicker: some View {
        Picker("Microphone", selection: Binding<String?>(
            get: {
                if controller.prefersSystemDefaultInput { return nil }
                return controller.inputDevices.first(where: controller.isPreferredInput)?.uid ?? ""
            },
            set: { uid in
                if let uid {
                    if let device = controller.inputDevices.first(where: { $0.uid == uid }) {
                        controller.pinInputDevice(device)
                    }
                } else {
                    controller.useSystemDefaultInput()
                }
            }
        )) {
            Text("Automatic").tag(nil as String?)
            ForEach(controller.inputDevices) { Text($0.name).tag(Optional($0.uid)) }
            if let pinned = controller.preferredPinnedInput, !controller.inputDevices.contains(where: pinned.matches) {
                Text("\(pinned.name) unavailable").tag(Optional("")).disabled(true)
            }
        }
        .labelsHidden()
        .buttonStyle(.borderless)
        .frame(maxWidth: 190, alignment: .trailing)
    }

    private func row<Control: View>(_ title: String, _ detail: String? = nil, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: bodySize))
                if let detail {
                    Text(detail).font(.system(size: smallSize)).foregroundStyle(WindowStyle.tertiary)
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

    private func refreshLogin() {
        if renderLogin == nil { openAtLogin = SMAppService.mainApp.status == .enabled }
    }

    private func changeLogin(_ enabled: Bool) {
        guard renderLogin == nil else { return }
        let service = SMAppService.mainApp
        if enabled {
            if service.status != .requiresApproval { try? service.register() }
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } else {
            try? service.unregister()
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
            ForEach(0..<2) { _ in
                Text(modifier.symbol)
                    .font(WindowStyle.small.weight(.medium))
                    .foregroundStyle(WindowStyle.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(WindowStyle.raised, in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(WindowStyle.future, lineWidth: 0.5) }
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}
