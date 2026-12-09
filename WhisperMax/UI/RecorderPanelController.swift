import AppKit
import QuartzCore

@MainActor
final class RecorderPanelController: NSObject {
    private final class Panel: NSPanel {
        override var canBecomeMain: Bool { false }
        override var canBecomeKey: Bool { false }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private let panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
    private let view = RecorderPanelView(frame: .zero)
    private weak var controller: AppController?
    private let settings: (RecorderIssue) -> Void
#if DEBUG
    private var isOffscreen = false
    private var offscreenClipboardCount: (() -> Int)?
    private var offscreenDestination: (() -> RecorderPanelGeometry)?
    private var offscreenClock: (() -> TimeInterval)?
#endif
    private var displayLink: CADisplayLink?
    private var clipboardTimer: Timer?
    private var pointerMonitors: [Any] = []
    private var accessibilityObserver: NSObjectProtocol?

    init(controller: AppController, settings: @escaping (RecorderIssue) -> Void) {
        self.controller = controller
        self.settings = settings
        super.init()
        panel.contentView = view
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isExcludedFromWindowsMenu = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = true
        view.onAction = { [weak self] in self?.performNoticeAction() }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.updateDisplayOptions() } }
        updateDisplayOptions()
    }

    func update(for phase: RecordingPhase) {
        guard let controller else { return }
        let next: RecorderPanelState
        switch phase {
        case .starting, .cancellingStart: next = .hidden
        case .ready:
            next = controller.learnedNotice.map { .learned($0.pairs.map(\.preferred)) } ?? .hidden
        case .recording: next = .listening
        case .transcribing: next = controller.waitingForModel ? .gettingReady : .transcribing
        case .inserted(.pasted): next = .pasted(controller.insertionTargetIcon)
        case .inserted(.copied): next = .copied
        case .inserted(.notLanded): next = .missed(controller.missedCopyChangeCount, recovery: controller.recorderRecoveryText != nil)
        case .inserted(.notSent): next = .hidden
        case .error(.noSpeechDetected): next = .silence
        case .error(.noSound(let microphone)): next = .noSound(microphone)
        case .error(let issue):
            let action: String?
            switch issue {
            case .microphonePermissionRequired, .accessibilityPermissionRequired, .recordingStartFailed, .microphoneDisconnected: action = "Settings"
            case .modelUnavailable: action = "Retry"
            case .trialDeliveryFailed: action = "Try again"
            case .recognitionFailed(saved: true): action = controller.onboarding.isComplete ? "History" : "Open"
            case .unsent: action = controller.recorderRecoveryText == nil ? "History" : "Copy"
            default: action = nil
            }
            next = .problem(issue.statusMessage, action: action)
        }
        present(next)
    }

    private func present(_ next: RecorderPanelState) {
        guard next != view.state, let controller else { return }
        let offscreen: Bool
        let time: TimeInterval
#if DEBUG
        offscreen = isOffscreen
        time = offscreenClock?() ?? ProcessInfo.processInfo.systemUptime
#else
        offscreen = false
        time = ProcessInfo.processInfo.systemUptime
#endif
        var placement: (screen: NSScreen?, branch: String, count: Int)?
        var action = "present"
        if next != .hidden {
            placement = offscreen ? nil : destinationScreen()
            var geometry = placement?.screen.map(Self.geometry)
#if DEBUG
            if offscreen { geometry = offscreenDestination?() ?? view.geometry }
#endif
            if geometry == nil, let placement {
                logPlacement("noDestination", placement, controller: controller)
            }
            guard let geometry = geometry ?? (panel.isVisible ? view.geometry : nil) else { return }
            view.geometry = geometry
            if geometry.frame != panel.frame {
                if panel.isVisible { action = "reposition" }
                panel.setFrame(geometry.frame, display: false)
            }
        }
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        view.present(next, at: time)
        if next.action == nil { panel.ignoresMouseEvents = true }
        view.stillOwnsCopy = false
        if case .missed(let count?, _) = next, ownsCopy(count) {
            view.stillOwnsCopy = true
            let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.ownsCopy(count) else { return }
                    self.view.stillOwnsCopy = false
                    self.view.needsDisplay = true
                    self.clipboardTimer?.invalidate()
                    self.clipboardTimer = nil
                }
            }
            clipboardTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        view.elapsed = controller.recordingDuration
        view.level = controller.waveformLevels.last ?? 0
        if offscreen {
            view.displayIfNeeded()
            return
        }
        if !panel.isVisible {
            // Draw the prepared view on the very first submitted window frame.
            view.displayIfNeeded()
            panel.orderFrontRegardless()
        }
        if let placement, placement.screen != nil {
            logPlacement(action, placement, controller: controller)
        }
        updatePointerMonitors(showAction: next.action != nil)
        if next != .hidden {
            NSAccessibility.post(element: view, notification: .announcementRequested,
                                 userInfo: [.announcement: view.spokenLabel, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
        startAnimating()
    }

    private func ownsCopy(_ count: Int) -> Bool {
#if DEBUG
        if isOffscreen { return offscreenClipboardCount?() == count }
#endif
        return NSPasteboard.general.changeCount == count
    }

    private func performNoticeAction() {
        guard let controller else { return }
        switch view.state {
        case .learned:
            controller.undoLearnedCorrection()
        case .missed:
            controller.copyRecorderRecovery()
        case .problem, .noSound:
            guard view.state.action != nil, case .error(let issue) = controller.phase else { return }
            if case .unsent = issue, controller.recorderRecoveryText != nil {
                controller.copyRecorderRecovery()
                return
            }
            if issue == .trialDeliveryFailed { controller.prepareTrialRetry() }
            else { controller.dismissRecorderNotice() }
            if issue == .modelUnavailable { controller.retryModelPreparation() }
            else { settings(issue) }
        default: break
        }
    }

    private func updateDisplayOptions() {
        view.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        view.increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if panel.isVisible { startAnimating() }
    }

    private func startAnimating() {
        guard displayLink == nil else { return }
        let link = view.displayLink(target: self, selector: #selector(animate(_:)))
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func animate(_ link: CADisplayLink) {
        animate(at: ProcessInfo.processInfo.systemUptime)
    }

    @discardableResult
    private func animate(at time: TimeInterval) -> Bool {
        if view.state == .listening, let controller {
            view.elapsed = controller.recordingDuration
            view.level = controller.waveformLevels.last ?? 0
        }
        let animate = view.advance(to: time)
        updatePointer()
        if !animate {
            displayLink?.invalidate()
            displayLink = nil
            if view.state == .hidden, panel.isVisible {
                view.displayIfNeeded()
                panel.orderOut(nil)
            }
        }
        return animate
    }

    func updateMeter() {
        guard view.state == .listening, view.reduceMotion, let controller else { return }
        let duration = controller.recordingDuration
        guard Int(duration) != Int(view.elapsed) else { return }
        view.elapsed = duration
        view.needsDisplay = true
    }

    func retract() {
        present(.hidden)
    }

    private func updatePointerMonitors(showAction: Bool) {
        if showAction && pointerMonitors.isEmpty {
            let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            if let token = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePointer() }
            }) { pointerMonitors.append(token) }
            if let token = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
                self?.updatePointer()
                return event
            }) { pointerMonitors.append(token) }
        } else if !showAction {
            pointerMonitors.forEach(NSEvent.removeMonitor)
            pointerMonitors.removeAll()
        }
        updatePointer()
    }

    private func updatePointer() {
        guard view.canHitButton else { panel.ignoresMouseEvents = true; return }
        updatePointer(at: NSEvent.mouseLocation)
    }

    private func updatePointer(at screenPoint: CGPoint) {
        let point = view.convert(panel.convertPoint(fromScreen: screenPoint), from: nil)
        panel.ignoresMouseEvents = !view.hitButton(at: point)
    }

#if DEBUG
    func prepareOffscreen(_ geometry: RecorderPanelGeometry, destination: (() -> RecorderPanelGeometry)? = nil,
                          clock: (() -> TimeInterval)? = nil,
                          clipboardCount: @escaping () -> Int) -> RecorderPanelView {
        isOffscreen = true
        offscreenDestination = destination
        offscreenClock = clock
        offscreenClipboardCount = clipboardCount
        view.geometry = geometry
        panel.setFrame(geometry.frame, display: false)
        precondition(panel.frame == geometry.frame && !panel.canBecomeKey && !panel.canBecomeMain
            && panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle])
            && panel.isExcludedFromWindowsMenu && !panel.isVisible)
        return view
    }

    func offscreenLetsPointerThrough(at point: CGPoint) -> Bool {
        precondition(isOffscreen)
        updatePointer(at: panel.convertPoint(toScreen: view.convert(point, to: nil)))
        return panel.ignoresMouseEvents
    }

    func offscreenAnimationIsActive(at time: TimeInterval) -> Bool {
        precondition(isOffscreen && view.state.action == nil)
        return animate(at: time)
    }
#endif

    private func logPlacement(_ action: String, _ placement: (screen: NSScreen?, branch: String, count: Int),
                              controller: AppController) {
        func id(_ screen: NSScreen?) -> UInt32? {
            (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        }
        controller.diagnostics.record("panel", id: controller.panelDictationID, [
            "action": action, "phase": controller.phase.diagnosticName, "screenCount": placement.count,
            "selectionBranch": placement.branch, "chosenScreenID": id(placement.screen),
            "actualScreenID": id(panel.screen), "isVisible": panel.isVisible, "isOnActiveSpace": panel.isOnActiveSpace,
        ])
    }

    private static func geometry(_ screen: NSScreen) -> RecorderPanelGeometry {
        RecorderPanelGeometry(screen: screen.frame, safeTop: screen.safeAreaInsets.top,
                              left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea)
    }

    private func destinationScreen() -> (screen: NSScreen?, branch: String, count: Int) {
        let screens = NSScreen.screens
        if screens.count < 2 { return (screens.first, screens.isEmpty ? "noScreens" : "singleScreen", screens.count) }
        if NSApp.isActive, let screen = NSApp.keyWindow?.screen { return (screen, "keyWindow", screens.count) }
        if let primary = screens.first, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]],
           let first = windows.first(where: {
               ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
                   && ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0
           }), let bounds = first[kCGWindowBounds as String] as? NSDictionary,
           let quartz = CGRect(dictionaryRepresentation: bounds) {
            let frame = Self.appKitFrame(for: quartz, primary: primary.frame)
            let sizes = screens.map { screen in
                let overlap = frame.intersection(screen.frame)
                return (screen, overlap.isNull ? 0 : overlap.width * overlap.height)
            }
            if let best = sizes.max(by: { $0.1 < $1.1 }), best.1 > 0 { return (best.0, "frontWindowOverlap", screens.count) }
        }
        if let mouse = screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) { return (mouse, "pointer", screens.count) }
        return (NSScreen.main, "mainScreen", screens.count)
    }

    static func appKitFrame(for quartz: CGRect, primary: CGRect) -> CGRect {
        CGRect(x: primary.minX + quartz.minX, y: primary.maxY - quartz.maxY,
               width: quartz.width, height: quartz.height)
    }
}
