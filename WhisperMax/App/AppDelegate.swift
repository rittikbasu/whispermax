import AppKit
import Darwin

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = AppController()
    private lazy var menuBar = MenuBar(controller: controller)
    var openWindow: ((Bool) -> Void)? { didSet { menuBar.openWindow = openWindow } }

    private var hotkeyMonitor: GlobalHotkeyMonitor?
    private var recorderPanelController: RecorderPanelController?
    private var terminationTask: Task<Void, Never>?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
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
            switch issue {
            case .microphonePermissionRequired: controller.openMicrophoneSettings()
            case .unsent:
                controller.sidebarSelection = .home
                controller.isSearchingHistory = false
                openWindow?(false)
            default: openWindow?(true)
            }
        }
        controller.recorderMeterDidChange = { [weak self] in self?.recorderPanelController?.updateMeter() }
        controller.recorderDidDismiss = { [weak self] in self?.recorderPanelController?.retract() }
        hotkeyMonitor = GlobalHotkeyMonitor(controller: controller)

        controller.phaseDidChange = { [weak self] phase in
            self?.hotkeyMonitor?.updateEscapeMonitor(for: phase)
            self?.menuBar.update(for: phase)
            self?.recorderPanelController?.update(for: phase)
        }

        controller.onOnboardingComplete = { [weak self] in
            self?.hotkeyMonitor?.start()
        }

        controller.launch()

        if controller.hasCompletedOnboarding {
            hotkeyMonitor?.start()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        controller.refreshPermissions()
        hotkeyMonitor?.refreshModifierTapMonitoring()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        hotkeyMonitor?.stop()
        controller.cancelRecording()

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
    }
}
