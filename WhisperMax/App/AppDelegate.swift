import AppKit
import Darwin

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let updateController = AppUpdateController()
    let controller: AppController

    private var hotkeyMonitor: GlobalHotkeyMonitor?
    private var recorderPanelController: RecorderPanelController?
    private var terminationTask: Task<Void, Never>?
#if DEBUG
    private var debugLiveCaptureSmoke: DebugLiveCaptureSmoke?
#endif

    override init() {
        controller = AppController(updateController: updateController)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let isPhaseResetCheck = arguments.contains("--whispermax-test-phase-reset")
        let isLiveCaptureControlCheck = arguments.contains("--whispermax-test-live-capture-control")
        if isLiveCaptureControlCheck {
            Task { @MainActor [weak self] in
                guard let self else { exit(EXIT_FAILURE) }
                let passed = await DebugLiveCaptureSmoke.runPrivateControlDirectoryIntegrationCheck(
                    controller: controller
                )
                let result = passed ? "passed" : "failed"
                FileHandle.standardOutput.write(
                    Data("WhisperMax live capture control smoke \(result) (private path and state handshake; no capture)\n".utf8)
                )
                exit(passed ? EXIT_SUCCESS : EXIT_FAILURE)
            }
            return
        }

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

        let liveCaptureSmokeDirectory = DebugLiveCaptureSmoke.consumeOptInDirectory()
#endif

        recorderPanelController = RecorderPanelController(controller: controller)
#if DEBUG
        if let liveCaptureSmokeDirectory {
            debugLiveCaptureSmoke = DebugLiveCaptureSmoke(directory: liveCaptureSmokeDirectory)
        }
#endif
#if DEBUG
        hotkeyMonitor = debugLiveCaptureSmoke == nil ? GlobalHotkeyMonitor(controller: controller) : nil
#else
        hotkeyMonitor = GlobalHotkeyMonitor(controller: controller)
#endif

        controller.phaseDidChange = { [weak self] phase in
            // Called synchronously from the main-actor phase setter, so Escape is released immediately.
            MainActor.assumeIsolated {
                self?.hotkeyMonitor?.updateCancelHotKey(for: phase)
            }
            Task { @MainActor [weak self] in
                self?.recorderPanelController?.update(for: phase)
            }
        }

        controller.onOnboardingComplete = { [weak self] in
            self?.hotkeyMonitor?.start()
        }

        controller.launch()

#if DEBUG
        debugLiveCaptureSmoke?.start(controller: controller)
#endif

        if controller.hasCompletedOnboarding {
            hotkeyMonitor?.start()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        controller.refreshPermissions()
        controller.refreshUpdateState()
        hotkeyMonitor?.refreshOptionTapMonitoring()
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
#if DEBUG
        debugLiveCaptureSmoke?.stop()
#endif
    }
}
