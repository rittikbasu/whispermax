import AppKit
import Darwin
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = AppController()
    let updates = AppUpdateController()
    private lazy var menuBar = MenuBar(controller: controller, updates: updates)
    var openWindow: ((Bool) -> Void)? { didSet { menuBar.openWindow = openWindow } }

    private var hotkeyMonitor: GlobalHotkeyMonitor?
    private var recorderPanelController: RecorderPanelController?
    private var terminationTask: Task<Void, Never>?
    private var historyObservers: [(NotificationCenter, NSObjectProtocol)] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let isPhaseResetCheck = arguments.contains("--whispermax-test-phase-reset")
        if isPhaseResetCheck {
            Task { @MainActor [weak self] in
                guard let self else { exit(EXIT_FAILURE) }
                let passed = await controller.runDelayedPhaseResetIntegrationCheck()
                let result = passed ? "passed" : "failed"
                FileHandle.standardOutput.write(Data("WhisperMax phase reset smoke \(result)\n".utf8))
                exit(passed ? EXIT_SUCCESS : EXIT_FAILURE)
            }
            return
        }
#endif

        menuBar.install()
        recorderPanelController = RecorderPanelController(controller: controller) { [weak self] issue in
            guard let self else { return }
            Self.routeRecorderAction(issue, controller: controller, openWindow: openWindow)
        }
        controller.recorderMeterDidChange = { [weak self] in self?.recorderPanelController?.updateMeter() }
        controller.recorderDidDismiss = { [weak self] in self?.recorderPanelController?.retract() }
        hotkeyMonitor = GlobalHotkeyMonitor(controller: controller)

        controller.phaseDidChange = { [weak self] phase in
            self?.hotkeyMonitor?.updateEscapeMonitor(for: phase)
            self?.menuBar.update(for: phase)
            self?.recorderPanelController?.update(for: phase)
        }

        controller.hotkeyConfigurationDidChange = { [weak self] in self?.hotkeyMonitor?.refreshModifierTapMonitoring() }
        controller.shortcutScopeDidChange = { [weak self] in self?.hotkeyMonitor?.resetTapSequence() }

#if !DEBUG
        controller.launchStorageDidLoad = { [weak self] in self?.updates.start() }
#endif
        controller.launch()
        let workspace = NSWorkspace.shared.notificationCenter
        let system = NotificationCenter.default
        for (center, event, clockChanged) in [(workspace, NSWorkspace.didWakeNotification, false),
            (system, .NSSystemClockDidChange, true), (system, .NSSystemTimeZoneDidChange, true)] {
            let observer = center.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.controller.refreshHistoryExpiry(clockChanged: clockChanged) }
            }
            historyObservers.append((center, observer))
        }
        hotkeyMonitor?.start()
    }

    static func routeRecorderAction(_ issue: RecorderIssue, controller: AppController, openWindow: ((Bool) -> Void)?) {
        switch issue {
        case .microphonePermissionRequired: controller.permissions.beginMicrophonePermissionFlow()
        case .accessibilityPermissionRequired: controller.permissions.beginAccessibilityPermissionFlow()
        case .microphoneDisconnected, .noSound where !controller.onboarding.isComplete:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension?input")!)
        case .trialDeliveryFailed:
            openWindow?(false)
            if let editor = controller.onboarding.editor { editor.window?.makeFirstResponder(editor) }
        case .unsent, .recognitionFailed(saved: true):
            controller.sidebarSelection = .home
            controller.isSearchingHistory = false
            openWindow?(false)
        default: openWindow?(true)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        controller.refreshHistoryExpiry()
        controller.permissions.refresh()
    }

    func applicationDidResignActive(_ notification: Notification) {
        if !controller.onboarding.isComplete { hotkeyMonitor?.resetTapSequence() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        hotkeyMonitor?.stop()
        controller.beginShutdown()

        guard terminationTask == nil else { return .terminateLater }
        let controller = controller
        terminationTask = Task { @MainActor [weak self] in
            await controller.shutdownTranscriptionEngineAndWait()
            self?.terminationTask = nil
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyMonitor?.stop()
        for (center, observer) in historyObservers { center.removeObserver(observer) }
        historyObservers.removeAll()
    }
}

@MainActor
struct LoginItem {
    let status: () -> SMAppService.Status
    let register: () throws -> Void
    let unregister: () throws -> Void
    var openSettings: () -> Void = SMAppService.openSystemSettingsLoginItems

    func approvalAction(for status: SMAppService.Status) -> (() -> Void)? {
        status == .requiresApproval ? openSettings : nil
    }

    static var main: Self {
#if DEBUG
        return Self(status: { .notFound }, register: {}, unregister: {}, openSettings: {})
#else
        let service = SMAppService.mainApp
        return Self(status: { service.status }, register: service.register, unregister: service.unregister)
#endif
    }

    func setEnabled(_ enabled: Bool) throws {
        switch (enabled, status()) {
        case (true, .notRegistered): try register()
        case (false, .enabled), (false, .requiresApproval): try unregister()
        default: break
        }
    }

    func applyOnboardingChoice(_ enabled: Bool) {
        do { try setEnabled(enabled) }
        catch { NSLog("Could not update Open at login: %@", error.localizedDescription) }
        if enabled { approvalAction(for: status())?() }
    }
}
