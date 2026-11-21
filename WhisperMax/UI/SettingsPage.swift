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
    var renderLogin: Bool?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                row("Shortcut", "Tap twice to start, once to stop.") {
                    Button(action: toggleShortcutRecording) {
                        if controller.isRecordingShortcut {
                            Text("Press a modifier key…")
                        } else {
                            ShortcutKeycaps(modifier: controller.shortcutModifier)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(controller.isRecordingShortcut ? "Cancel recording shortcut"
                                        : "Change shortcut, currently \(controller.shortcutModifier.title)")
                    .help("Option, Command, Control, Shift or Fn")
                }
                row("Microphone", microphoneDetail) {
                    microphonePicker
                }
                hairline
                row("Learn from my corrections") {
                    settingsToggle("Learn from my corrections", $learnFromCorrections)
                }
                row("Restore my clipboard after pasting") {
                    settingsToggle("Restore my clipboard after pasting", $restoreClipboard)
                }
                row("Open at login") {
                    settingsToggle("Open at login", Binding(get: { renderLogin ?? openAtLogin }, set: { changeLogin($0) }))
                }
                hairline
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
                    .font(WindowStyle.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 8)
                hairline
                row("Fluid Speech Pro", "The speech model. Runs entirely on this Mac.") {
                    if controller.isDownloading {
                        ProgressView(value: controller.downloadProgress)
                            .frame(width: 84)
                            .accessibilityLabel("Speech model download")
                    } else if controller.modelPreparationError != nil {
                        Text("Unavailable")
                    } else if controller.phase == .loadingModel {
                        ProgressView().controlSize(.small).accessibilityLabel("Loading speech model")
                    } else {
                        Text("Ready")
                    }
                }
                row("whispermax \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")") {
                    EmptyView()
                }
            }
            .frame(maxWidth: WindowStyle.width)
            .padding(.horizontal, 24)
            .padding(.top, 6)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity)
        }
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

    private var microphoneDetail: String? {
        controller.prefersSystemDefaultInput && controller.defaultInputIsBluetooth
            ? "Uses the built-in mic while AirPods are connected." : nil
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
        .fixedSize()
    }

    private func row<Control: View>(_ title: String, _ detail: String? = nil, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(WindowStyle.body)
                if let detail {
                    Text(detail).font(WindowStyle.small).foregroundStyle(WindowStyle.tertiary)
                }
            }
            Spacer(minLength: 0)
            control()
                .font(.system(size: 13))
                .foregroundStyle(WindowStyle.secondary)
        }
        .padding(.vertical, 7)
        .frame(minHeight: 42)
    }

    private var hairline: some View {
        Rectangle().fill(WindowStyle.hairline).frame(height: 1).padding(.vertical, 6)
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
