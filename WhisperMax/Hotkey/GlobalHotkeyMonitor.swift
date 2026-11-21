import AppKit
import ApplicationServices
import Carbon.HIToolbox

@MainActor
final class GlobalHotkeyMonitor {
    private weak var controller: AppController?
    private var hotKeyRef: EventHotKeyRef?
    private var pasteLastHotKeyRef: EventHotKeyRef?
    private var cancelHotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var localMonitor: Any?
    private var escapeMonitor: Any?
    private var modifierTapMonitors: [Any] = []
    private var modifierTapDetector = ModifierTapDetector(modifier: .option)
    private var accessibilityObserver: NSObjectProtocol?

    private let hotKeySignature: OSType = 0x574D4158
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

        let handlerStatus = installHotKeyHandler()
        guard handlerStatus == noErr else {
            controller?.setGlobalHotkeyRegistrationFailure(status: Int32(handlerStatus))
            refreshModifierTapMonitoring()
            return
        }

        _ = registerHotKey(
            keyCode: UInt32(kVK_ANSI_V),
            modifiers: UInt32(controlKey | cmdKey),
            identifier: pasteLastHotKeyIdentifier,
            ref: &pasteLastHotKeyRef
        )
        if let phase = controller?.phase {
            updateEscapeMonitor(for: phase)
        }

        refreshModifierTapMonitoring()
    }

    private func registerFallbackHotKey() {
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
        for ref in [hotKeyRef, pasteLastHotKeyRef, cancelHotKeyRef] {
            if let ref { UnregisterEventHotKey(ref) }
        }
        hotKeyRef = nil
        pasteLastHotKeyRef = nil
        cancelHotKeyRef = nil

        if let hotKeyHandler {
            RemoveEventHandler(hotKeyHandler)
            self.hotKeyHandler = nil
        }

        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }

        updateEscapeMonitor(for: .ready)
        removeModifierTapMonitors()

        if let accessibilityObserver {
            DistributedNotificationCenter.default().removeObserver(accessibilityObserver)
            self.accessibilityObserver = nil
        }
    }

    func updateEscapeMonitor(for phase: RecordingPhase) {
        let enabled = localMonitor != nil && controller?.hasCompletedOnboarding == true
        if enabled, phase.canCancelDictation, cancelHotKeyRef == nil, hotKeyHandler != nil {
            _ = registerHotKey(keyCode: UInt32(kVK_Escape), modifiers: 0,
                               identifier: cancelHotKeyIdentifier, ref: &cancelHotKeyRef)
        } else if (!enabled || !phase.canCancelDictation), let cancelHotKeyRef {
            UnregisterEventHotKey(cancelHotKeyRef)
            self.cancelHotKeyRef = nil
        }
        let observesNotice = enabled && phase.dismissesRecorderNotice
        if observesNotice, escapeMonitor == nil {
            escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                MainActor.assumeIsolated { _ = self?.handleEscape(event, passive: true) }
            }
        } else if !observesNotice, let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
    }

    func handleEscape(_ event: NSEvent, passive: Bool = false) -> Bool {
        guard let controller, controller.hasCompletedOnboarding, event.keyCode == UInt16(kVK_Escape), !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty else { return false }
        if controller.phase.dismissesRecorderNotice { controller.dismissRecorderNotice() }
        else if !passive, controller.phase.canCancelDictation { controller.cancelRecording(); return true }
        return false
    }

    func refreshModifierTapMonitoring() {
        guard localMonitor != nil, controller?.hasCompletedOnboarding == true else { return }
        let trusted = AXIsProcessTrusted()
        if trusted, modifierTapMonitors.isEmpty {
            installModifierTapMonitors()
        } else if !trusted, !modifierTapMonitors.isEmpty {
            removeModifierTapMonitors()
        }
        if trusted, let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        } else if !trusted, hotKeyRef == nil, hotKeyHandler != nil {
            registerFallbackHotKey()
        }
    }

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
        case pasteLastHotKeyIdentifier:
            if controller?.hasCompletedOnboarding == true { controller?.pasteLastTranscript() }
        case cancelHotKeyIdentifier:
            guard controller?.hasCompletedOnboarding == true, controller?.phase.canCancelDictation == true else {
                return OSStatus(eventNotHandledErr)
            }
            controller?.cancelRecording()
        default:
            return OSStatus(eventNotHandledErr)
        }
        return noErr
    }

    private func installModifierTapMonitors() {
        let invalidatingEvents: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]

        if let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            self?.handleFlagsChanged(event)
        }) {
            modifierTapMonitors.append(global)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: invalidatingEvents, handler: { [weak self] _ in
            self?.modifierTapDetector.otherInputOccurred()
        }) {
            modifierTapMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }) {
            modifierTapMonitors.append(local)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: invalidatingEvents, handler: { [weak self] event in
            self?.modifierTapDetector.otherInputOccurred()
            return event
        }) {
            modifierTapMonitors.append(local)
        }
    }

    private func removeModifierTapMonitors() {
        modifierTapMonitors.forEach(NSEvent.removeMonitor)
        modifierTapMonitors.removeAll()
        modifierTapDetector = ModifierTapDetector(modifier: .option)
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard let controller, !controller.isRecordingShortcut else { return }
        guard let key = ShortcutModifier(keyCode: event.keyCode) else {
            modifierTapDetector.otherInputOccurred()
            return
        }
        modifierTapDetector.modifier = controller.shortcutModifier
        let pressed = Set(ShortcutModifier.allCases.filter { event.modifierFlags.contains($0.eventFlag) })
        if modifierTapDetector.modifiersChanged(
            to: pressed, key: key, at: event.timestamp,
            recording: controller.phase == .recording || controller.phase == .starting
        ) != nil {
            triggerToggle()
        }
    }

    private func observeAccessibilityChanges() {
        accessibilityObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshModifierTapMonitoring() }
        }
    }

    private func installLocalMonitor() {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, controller?.hasCompletedOnboarding == true else { return event }

            if controller?.accessibilityGranted == false, matchesLocalFallbackToggle(event) {
                triggerToggle()
                return nil
            }

            return handleEscape(event) ? nil : event
        }
    }

    private func triggerToggle() {
        Task { @MainActor [weak controller] in
            if let controller, controller.hasCompletedOnboarding { await controller.toggleRecording() }
        }
    }

    private func matchesLocalFallbackToggle(_ event: NSEvent) -> Bool {
        guard !event.isARepeat else {
            return false
        }

        let relevantFlags = event.modifierFlags.intersection([.command, .option, .control, .shift, .function])
        return event.keyCode == 49 && relevantFlags == [.control, .option, .shift]
    }
}

extension ShortcutModifier {
    var eventFlag: NSEvent.ModifierFlags {
        switch self {
        case .option: .option
        case .command: .command
        case .control: .control
        case .shift: .shift
        case .fn: .function
        }
    }

    init?(keyCode: UInt16) {
        switch Int(keyCode) {
        case kVK_Option, kVK_RightOption: self = .option
        case kVK_Command, kVK_RightCommand: self = .command
        case kVK_Control, kVK_RightControl: self = .control
        case kVK_Shift, kVK_RightShift: self = .shift
        case kVK_Function: self = .fn
        default: return nil
        }
    }
}
