import AppKit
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
    private var modifierTapMonitor: Any?
    private var started = false
    private var tapExpiry: Task<Void, Never>?
    private var modifierTapDetector = ModifierTapDetector(modifier: .option)
#if DEBUG
    var registerFixture: ((UInt32, UInt32, UInt32) -> OSStatus)?
#endif

    private var usesFixture: Bool {
#if DEBUG
        registerFixture != nil
#else
        false
#endif
    }

    private var hasHotKeyHandler: Bool { hotKeyHandler != nil || usesFixture }

    private let hotKeySignature: OSType = 0x574D4158
    private let toggleHotKeyIdentifier: UInt32 = 1
    private let cancelHotKeyIdentifier: UInt32 = 2
    private let pasteLastHotKeyIdentifier: UInt32 = 3

    init(controller: AppController) {
        self.controller = controller
    }

    func start() {
        guard !started else { return }
        started = true
        if !usesFixture { installLocalMonitor() }

        let handlerStatus = usesFixture ? noErr : installHotKeyHandler()
        guard handlerStatus == noErr else {
            controller?.diagnostics.record("hotkeyRegistration", ["shortcut": "globalHandler", "status": handlerStatus])
            controller?.setGlobalHotkeyRegistrationFailure(status: Int32(handlerStatus))
            refreshModifierTapMonitoring()
            return
        }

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
        started = false
        for ref in [hotKeyRef, pasteLastHotKeyRef, cancelHotKeyRef].compactMap({ $0 }) {
            unregister(ref)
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
        if let modifierTapMonitor { NSEvent.removeMonitor(modifierTapMonitor) }
        modifierTapMonitor = nil
        resetTapSequence()
    }

    func updateEscapeMonitor(for phase: RecordingPhase) {
        let enabled = started && controller?.onboarding.canUseRecordingShortcut == true
        if enabled, phase.canCancelDictation, cancelHotKeyRef == nil, hasHotKeyHandler {
            _ = registerHotKey(keyCode: UInt32(kVK_Escape), modifiers: 0,
                               identifier: cancelHotKeyIdentifier, ref: &cancelHotKeyRef)
        } else if (!enabled || !phase.canCancelDictation), let cancelHotKeyRef {
            unregister(cancelHotKeyRef)
            self.cancelHotKeyRef = nil
        }
        let observesNotice = enabled && phase.dismissesRecorderNotice && !usesFixture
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
        guard let controller, controller.onboarding.canUseRecordingShortcut, event.keyCode == UInt16(kVK_Escape), !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty else { return false }
        if controller.phase.dismissesRecorderNotice { controller.dismissRecorderNotice() }
        else if !passive, controller.phase.canCancelDictation { controller.cancelRecording(source: "localShortcut"); return true }
        return false
    }

    func refreshModifierTapMonitoring() {
        guard started, let controller else { return }
        let trusted = controller.permissions.accessibilityGranted
        if trusted, controller.onboarding.isComplete, pasteLastHotKeyRef == nil, hasHotKeyHandler {
            _ = registerHotKey(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(controlKey | cmdKey),
                               identifier: pasteLastHotKeyIdentifier, ref: &pasteLastHotKeyRef)
        } else if !trusted, let pasteLastHotKeyRef {
            unregister(pasteLastHotKeyRef)
            self.pasteLastHotKeyRef = nil
        }
        if trusted, modifierTapMonitor == nil, !usesFixture {
            modifierTapMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.inputEvents) { [weak self] event in
                self?.observeInput(event)
            }
            controller.diagnostics.record("hotkeyRegistration", [
                "shortcut": controller.shortcutModifier.rawValue,
                "status": modifierTapMonitor == nil ? "unavailable" : "registered",
            ])
        } else if !trusted {
            if let modifierTapMonitor { NSEvent.removeMonitor(modifierTapMonitor) }
            modifierTapMonitor = nil
            resetTapSequence()
        }
        if trusted, let hotKeyRef {
            unregister(hotKeyRef)
            self.hotKeyRef = nil
        } else if !trusted, controller.onboarding.isComplete, hotKeyRef == nil, hasHotKeyHandler {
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
        let status: OSStatus
#if DEBUG
        if let registerFixture {
            status = registerFixture(keyCode, modifiers, identifier)
            if status == noErr { ref = OpaquePointer(bitPattern: Int(identifier)) }
        } else {
            status = RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: hotKeySignature, id: identifier),
                                         GetApplicationEventTarget(), 0, &ref)
        }
#else
        status = RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: hotKeySignature, id: identifier),
                                     GetApplicationEventTarget(), 0, &ref)
#endif
        let shortcut = identifier == toggleHotKeyIdentifier ? "fallbackToggle" : identifier == cancelHotKeyIdentifier ? "cancel" : "pasteLast"
        controller?.diagnostics.record("hotkeyRegistration", ["shortcut": shortcut, "status": status])
        return status
    }

    private func unregister(_ ref: EventHotKeyRef) {
        if !usesFixture { UnregisterEventHotKey(ref) }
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
            triggerToggle(source: "globalShortcut")
        case pasteLastHotKeyIdentifier:
            if controller?.onboarding.isComplete == true { controller?.pasteLastTranscript(source: "globalShortcut") }
        case cancelHotKeyIdentifier:
            guard controller?.onboarding.canUseRecordingShortcut == true, controller?.phase.canCancelDictation == true else {
                return OSStatus(eventNotHandledErr)
            }
            controller?.cancelRecording(source: "globalShortcut")
        default:
            return OSStatus(eventNotHandledErr)
        }
        return noErr
    }

    private static let inputEvents: NSEvent.EventTypeMask = [
        .flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown
    ]

    func resetTapSequence() {
        modifierTapDetector = ModifierTapDetector(modifier: modifierTapDetector.modifier)
        tapExpiry?.cancel()
        tapExpiry = nil
        if let controller, controller.onboarding.taps != 0 { controller.onboarding.taps = 0 }
    }

    private func observeInput(_ event: NSEvent) {
        guard let controller, controller.permissions.accessibilityGranted, !controller.isRecordingShortcut else { return }
        guard event.type == .flagsChanged, let key = ShortcutModifier(keyCode: event.keyCode) else {
            modifierTapDetector.otherInputOccurred()
            if controller.onboarding.taps == 1 { resetTapSequence() }
            return
        }
        guard controller.onboarding.canUseRecordingShortcut,
              controller.onboarding.isComplete || (controller.phase != .transcribing && controller.phase != .cancellingStart) else {
            resetTapSequence()
            return
        }
        modifierTapDetector.modifier = controller.shortcutModifier
        let pressed = Set(ShortcutModifier.allCases.filter { event.modifierFlags.contains($0.eventFlag) })
        let action = modifierTapDetector.modifiersChanged(
            to: pressed, key: key, at: event.timestamp,
            recording: controller.phase == .recording || controller.phase == .starting
        )
        if !controller.onboarding.isComplete {
            if action == .start {
                tapExpiry?.cancel()
                tapExpiry = nil
                controller.onboarding.taps = 2
            } else if action == .stop {
                resetTapSequence()
            } else if controller.onboarding.taps < 2 {
                showPendingTap(until: modifierTapDetector.pendingTapDeadline)
            }
        }
        if action != nil { triggerToggle(source: "modifierTap") }
    }

    private func showPendingTap(until deadline: TimeInterval?) {
        tapExpiry?.cancel()
        tapExpiry = nil
        guard let controller else { return }
        let delay = (deadline ?? 0) - ProcessInfo.processInfo.systemUptime
        controller.onboarding.taps = delay > 0 ? 1 : 0
        guard delay > 0 else { return }
        tapExpiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            if self?.controller?.onboarding.taps == 1 { self?.controller?.onboarding.taps = 0 }
            self?.tapExpiry = nil
        }
    }

    private func installLocalMonitor() {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.inputEvents) { [weak self] event in
            guard let self else { return event }
            return handleLocalEvent(event)
        }
    }

    func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        observeInput(event)
        guard event.type == .keyDown else { return event }
        if let controller, !controller.onboarding.isComplete, controller.canPasteLastTranscript,
           event.keyCode == UInt16(kVK_ANSI_V), !event.isARepeat,
           event.modifierFlags.intersection([.command, .control, .option, .shift, .function]) == [.control, .command] {
            controller.pasteLastTranscript(source: "localShortcut")
            return nil
        }
        if controller?.onboarding.isComplete == true,
           controller?.permissions.accessibilityGranted == false, hotKeyRef != nil, matchesLocalFallbackToggle(event) {
            triggerToggle(source: "localShortcut")
            return nil
        }
        return handleEscape(event) ? nil : event
    }

    private func triggerToggle(source: String) {
        Task { @MainActor [weak controller] in
            if let controller {
                await controller.toggleRecording(source: source, shortcutAllowed: controller.onboarding.canUseRecordingShortcut)
            }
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
