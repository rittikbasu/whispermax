import AppKit
import AVFoundation
import ApplicationServices
import Observation

enum MicrophonePermissionState: String {
    case notDetermined
    case authorized
    case needsSettings
    case unavailable
}

@MainActor
@Observable
final class PermissionsManager {
    private(set) var microphonePermissionState: MicrophonePermissionState = .notDetermined
    private(set) var accessibilityGranted = false
    var microphoneGranted: Bool { microphonePermissionState == .authorized }
    var isAccessibilityTrusted: Bool { isOffscreen ? accessibilityGranted : AXIsProcessTrusted() }

    @ObservationIgnored var didRefresh: ((_ hadMicrophone: Bool, _ hadAccessibility: Bool) -> Void)?
    @ObservationIgnored private var observer: NSObjectProtocol?
    private let isOffscreen: Bool

    init(isOffscreen: Bool) { self.isOffscreen = isOffscreen }

    isolated deinit {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
    }

    func startObserving() {
        guard !isOffscreen, observer == nil else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
    }

    func refresh() {
        guard !isOffscreen else { return }
        update(microphone: currentMicrophonePermission, accessibility: isAccessibilityTrusted)
    }

    func beginAccessibilityPermissionFlow() {
        guard !isOffscreen else { return }
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        refresh()
        openSettings("Accessibility")
        refresh()
    }

    func beginMicrophonePermissionFlow() {
        guard !isOffscreen else { return }
        Task {
            switch currentMicrophonePermission {
            case .authorized: break
            case .notDetermined: _ = await requestMicrophoneAccess()
            case .needsSettings, .unavailable: openSettings("Microphone")
            }
            refresh()
        }
    }

    func authorizeRecording() async -> Bool {
        guard !isOffscreen else { return microphoneGranted }
        let state = currentMicrophonePermission
        let microphone: MicrophonePermissionState
        if state == .notDetermined {
            microphone = await requestMicrophoneAccess() ? .authorized : .needsSettings
        } else {
            microphone = state
        }
        if microphonePermissionState != microphone {
            update(microphone: microphone, accessibility: accessibilityGranted)
        }
        return microphoneGranted
    }

    private func update(microphone: MicrophonePermissionState, accessibility: Bool) {
        let hadMicrophone = microphoneGranted, hadAccessibility = accessibilityGranted
        if microphonePermissionState != microphone { microphonePermissionState = microphone }
        if accessibilityGranted != accessibility { accessibilityGranted = accessibility }
        didRefresh?(hadMicrophone, hadAccessibility)
    }

    private var currentMicrophonePermission: MicrophonePermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined: .notDetermined
        case .authorized: .authorized
        case .denied, .restricted: .needsSettings
        @unknown default: .unavailable
        }
    }

    private func openSettings(_ privacyPane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(privacyPane)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func requestMicrophoneAccess() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

#if DEBUG
    func setFixture(microphone: MicrophonePermissionState, accessibility: Bool) {
        precondition(isOffscreen)
        update(microphone: microphone, accessibility: accessibility)
    }
#endif
}
