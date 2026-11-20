import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - Option tap detection

/// Recognises clean taps of either Option key from a stream of modifier changes.
/// A tap is Option pressed and released on its own, quickly, with no other key, modifier or
/// mouse button in between. Pure value type so it can be checked without real key events.
struct OptionTapDetector {
    enum Timing {
        /// Longest Option may be held and still count as a tap (longer is a hold, e.g. for typing).
        static let maximumTapHold: TimeInterval = 0.30
        /// Longest gap between the releases of two taps for them to count as a double-tap.
        static let doubleTapWindow: TimeInterval = 0.35
    }

    enum Gesture: Equatable {
        case singleTap
        case doubleTap
    }

    /// Modifiers that matter for a clean tap. Caps Lock is ignored so it never blocks the gesture.
    static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]

    private var previousModifiers: NSEvent.ModifierFlags = []
    private var optionPressedAt: TimeInterval?
    private var lastTapAt: TimeInterval?

    /// Feed every `flagsChanged` event. Returns a gesture when a tap completes.
    mutating func modifiersChanged(to flags: NSEvent.ModifierFlags, at timestamp: TimeInterval) -> Gesture? {
        let modifiers = flags.intersection(Self.relevantModifiers)
        defer { previousModifiers = modifiers }

        if previousModifiers.isEmpty, modifiers == .option {
            optionPressedAt = timestamp
            return nil
        }

        guard previousModifiers == .option, modifiers.isEmpty, let pressedAt = optionPressedAt else {
            // Any other combination (a second modifier, both Option keys, ...) spoils the gesture.
            invalidate()
            return nil
        }

        optionPressedAt = nil
        guard timestamp - pressedAt <= Timing.maximumTapHold else {
            lastTapAt = nil
            return nil
        }

        if let lastTapAt, timestamp - lastTapAt <= Timing.doubleTapWindow {
            self.lastTapAt = nil
            return .doubleTap
        }

        lastTapAt = timestamp
        return .singleTap
    }

    /// Feed any key-down or mouse-down: whatever was in progress is no longer a clean tap.
    mutating func otherInputOccurred() {
        invalidate()
    }

    private mutating func invalidate() {
        optionPressedAt = nil
        lastTapAt = nil
    }
}

// MARK: - Monitor

@MainActor
final class GlobalHotkeyMonitor {
    enum OptionTapBehavior {
        /// While recording, one clean Option tap stops dictation (a double-tap always starts it).
        static let stopsOnSingleTap = true
    }

    private weak var controller: AppController?
    private var hotKeyRef: EventHotKeyRef?
    private var cancelHotKeyRef: EventHotKeyRef?
    private var pasteLastHotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var localMonitor: Any?
    private var optionTapMonitors: [Any] = []
    private var optionTapDetector = OptionTapDetector()
    private var accessibilityObserver: NSObjectProtocol?

    private let hotKeySignature: OSType = 0x574D4158 // WMAX
    private let toggleHotKeyIdentifier: UInt32 = 1
    private let cancelHotKeyIdentifier: UInt32 = 2
    private let pasteLastHotKeyIdentifier: UInt32 = 3

    init(controller: AppController) {
        self.controller = controller
    }

    func start() {
        stop()
        installLocalMonitor()
        observeAccessibilityChanges()
        refreshOptionTapMonitoring()

        let handlerStatus = installHotKeyHandler()
        guard handlerStatus == noErr else {
            controller?.setGlobalHotkeyRegistrationFailure(status: Int32(handlerStatus))
            return
        }

        // Paste-last is a convenience; failing to register it is not worth a user-facing error.
        _ = registerHotKey(
            keyCode: UInt32(kVK_ANSI_V),
            modifiers: UInt32(controlKey | cmdKey),
            identifier: pasteLastHotKeyIdentifier,
            ref: &pasteLastHotKeyRef
        )
        if let phase = controller?.phase {
            updateCancelHotKey(for: phase)
        }

        let registrationStatus = registerHotKey(
            keyCode: UInt32(kVK_Space),
            modifiers: UInt32(optionKey | controlKey | shiftKey),
            identifier: toggleHotKeyIdentifier,
            ref: &hotKeyRef
        )
        controller?.setGlobalHotkeyRegistrationFailure(
            status: registrationStatus == noErr ? nil : Int32(registrationStatus)
        )
    }

    func stop() {
        for ref in [hotKeyRef, cancelHotKeyRef, pasteLastHotKeyRef] {
            if let ref { UnregisterEventHotKey(ref) }
        }
        hotKeyRef = nil
        cancelHotKeyRef = nil
        pasteLastHotKeyRef = nil

        if let hotKeyHandler {
            RemoveEventHandler(hotKeyHandler)
            self.hotKeyHandler = nil
        }

        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }

        removeOptionTapMonitors()

        if let accessibilityObserver {
            DistributedNotificationCenter.default().removeObserver(accessibilityObserver)
            self.accessibilityObserver = nil
        }
    }

    /// Escape is grabbed system-wide only while there is something to cancel, so it is never
    /// swallowed otherwise. Call on every phase change.
    func updateCancelHotKey(for phase: RecordingPhase) {
        let wantsCancel: Bool
        switch phase {
        case .starting, .recording, .transcribing:
            wantsCancel = true
        default:
            wantsCancel = false
        }

        if wantsCancel, cancelHotKeyRef == nil, hotKeyHandler != nil {
            _ = registerHotKey(
                keyCode: UInt32(kVK_Escape),
                modifiers: 0,
                identifier: cancelHotKeyIdentifier,
                ref: &cancelHotKeyRef
            )
        } else if !wantsCancel, let cancelHotKeyRef {
            UnregisterEventHotKey(cancelHotKeyRef)
            self.cancelHotKeyRef = nil
        }
    }

    /// Double-tap Option needs global key monitoring, which requires Accessibility trust.
    /// Installs the monitors once trusted and removes them if trust is revoked.
    func refreshOptionTapMonitoring() {
        let trusted = AXIsProcessTrusted()
        if trusted, optionTapMonitors.isEmpty {
            installOptionTapMonitors()
        } else if !trusted, !optionTapMonitors.isEmpty {
            removeOptionTapMonitors()
        }
    }

    // MARK: Carbon hot keys

    private func installHotKeyHandler() -> OSStatus {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        return InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData else {
                    return OSStatus(eventNotHandledErr)
                }

                let monitor = Unmanaged<GlobalHotkeyMonitor>
                    .fromOpaque(userData)
                    .takeUnretainedValue()

                return monitor.handleHotKeyEvent(event)
            },
            1,
            &eventType,
            UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            &hotKeyHandler
        )
    }

    private func registerHotKey(
        keyCode: UInt32,
        modifiers: UInt32,
        identifier: UInt32,
        ref: inout EventHotKeyRef?
    ) -> OSStatus {
        RegisterEventHotKey(
            keyCode,
            modifiers,
            EventHotKeyID(signature: hotKeySignature, id: identifier),
            GetApplicationEventTarget(),
            0,
            &ref
        )
    }

    private func handleHotKeyEvent(_ event: EventRef?) -> OSStatus {
        guard let event else {
            return OSStatus(eventNotHandledErr)
        }

        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )

        guard status == noErr else {
            return status
        }

        guard hotKeyID.signature == hotKeySignature else {
            return OSStatus(eventNotHandledErr)
        }

        switch hotKeyID.id {
        case toggleHotKeyIdentifier:
            triggerToggle()
        case cancelHotKeyIdentifier:
            controller?.cancelRecording()
        case pasteLastHotKeyIdentifier:
            controller?.pasteLastTranscript()
        default:
            return OSStatus(eventNotHandledErr)
        }
        return noErr
    }

    // MARK: Option taps

    private func installOptionTapMonitors() {
        let invalidatingEvents: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]

        if let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            self?.handleFlagsChanged(event)
        }) {
            optionTapMonitors.append(global)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: invalidatingEvents, handler: { [weak self] _ in
            self?.optionTapDetector.otherInputOccurred()
        }) {
            optionTapMonitors.append(global)
        }
        // Global monitors never see events sent to this app, so mirror them locally.
        if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }) {
            optionTapMonitors.append(local)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: invalidatingEvents, handler: { [weak self] event in
            self?.optionTapDetector.otherInputOccurred()
            return event
        }) {
            optionTapMonitors.append(local)
        }
    }

    private func removeOptionTapMonitors() {
        optionTapMonitors.forEach(NSEvent.removeMonitor)
        optionTapMonitors.removeAll()
        optionTapDetector = OptionTapDetector()
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard let gesture = optionTapDetector.modifiersChanged(
            to: event.modifierFlags,
            at: event.timestamp
        ), let controller else {
            return
        }

        let isRecording = controller.phase == .recording
        switch gesture {
        case .singleTap where isRecording && OptionTapBehavior.stopsOnSingleTap:
            // The stop tap must not become the first half of a double-tap that starts a new recording.
            optionTapDetector.otherInputOccurred()
            triggerToggle()
        case .doubleTap where !(isRecording && OptionTapBehavior.stopsOnSingleTap):
            triggerToggle()
        default:
            break
        }
    }

    private func observeAccessibilityChanges() {
        accessibilityObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // The trust value lags the notification slightly.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                self?.refreshOptionTapMonitoring()
            }
        }
    }

    // MARK: Local fallback

    private func installLocalMonitor() {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }

            if matchesLocalFallbackToggle(event) {
                triggerToggle()
                return nil
            }

            if matchesCancel(event) {
                controller?.cancelRecording()
                return nil
            }

            return event
        }
    }

    private func triggerToggle() {
        Task { @MainActor [weak controller] in
            await controller?.toggleRecording()
        }
    }

    private func matchesLocalFallbackToggle(_ event: NSEvent) -> Bool {
        guard !event.isARepeat else {
            return false
        }

        let relevantFlags = event.modifierFlags.intersection([.command, .option, .control, .shift, .function])
        return event.keyCode == 49 && relevantFlags == [.control, .option, .shift]
    }

    private func matchesCancel(_ event: NSEvent) -> Bool {
        // When the Escape hot key is registered it already handles cancel.
        guard cancelHotKeyRef == nil, let controller else { return false }
        guard event.keyCode == 53 else { return false }

        switch controller.phase {
        case .starting, .recording, .transcribing:
            return true
        default:
            return false
        }
    }
}
