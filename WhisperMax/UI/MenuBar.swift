import AppKit

@MainActor
final class MenuBar: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    var openWindow: ((Bool) -> Void)?
    private let controller: AppController
    private let updates: AppUpdateController?
    private var statusItem: NSStatusItem?
    private var animation: Timer?
    private let idleImage = MenuBar.mark([4, 8, 11, 8, 4])

    init(controller: AppController, updates: AppUpdateController? = nil) {
        self.controller = controller
        self.updates = updates
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.menu = menu
        item.button?.image = idleImage
        item.button?.setAccessibilityLabel("whispermax")
        statusItem = item
    }

    func update(for phase: RecordingPhase) {
        if phase == .recording, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            guard animation == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.animate() }
            }
            animation = timer
            RunLoop.main.add(timer, forMode: .common)
        } else {
            animation?.invalidate()
            animation = nil
            statusItem?.button?.image = idleImage
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        controller.permissions.refresh()
        controller.audioInput.refresh()
        menu.removeAllItems()

        let active = controller.phase == .recording || controller.phase == .starting
        let record = add(active ? "Stop Dictating" : "Start Dictating", #selector(toggle))
        record.isEnabled = controller.onboarding.isComplete && controller.permissions.microphoneGranted
            && controller.phase != .loadingModel && controller.phase != .cancellingStart && controller.phase != .transcribing
        let key = controller.hotkeyDisplay
        record.badge = !record.isEnabled || key == "Menu Bar" ? nil
            : NSMenuItemBadge(string: !controller.usesOptionTapShortcut || active ? key : "\(key) \(key)")

        let paste = add("Paste Last Transcript", #selector(pasteLast),
                        key: controller.permissions.accessibilityGranted && controller.onboarding.isComplete ? "v" : "",
                        modifiers: [.control, .command])
        paste.isEnabled = controller.canPasteLastTranscript
        if controller.canUndoLearnedCorrection { add("Undo Learned Correction", #selector(undoLearned)) }
        if controller.recorderRecoveryText != nil { add("Copy Dictation", #selector(copyRecovery)) }
        menu.addItem(.separator())

        let microphone = NSMenuItem(title: "Microphone: \(controller.audioInput.effectiveInput?.name ?? "No input available")",
                                    action: nil, keyEquivalent: "")
        let inputs = NSMenu()
        inputs.autoenablesItems = false
        let automatic = NSMenuItem(title: "Automatic", action: #selector(chooseInput(_:)), keyEquivalent: "")
        automatic.isEnabled = controller.storageReady
        automatic.target = self
        automatic.state = controller.audioInput.prefersSystemDefaultInput ? .on : .off
        inputs.addItem(automatic)
        for device in controller.audioInput.devices {
            let item = NSMenuItem(title: device.name, action: #selector(chooseInput(_:)), keyEquivalent: "")
            item.target = self
            item.isEnabled = controller.storageReady
            item.representedObject = device
            item.state = controller.audioInput.isPreferredInput(device) ? .on : .off
            inputs.addItem(item)
        }
        microphone.submenu = inputs
        menu.addItem(microphone)
        menu.addItem(.separator())

        add("Open whispermax", #selector(openMainWindow))
        add("Settings…", #selector(openSettings), key: ",")
        if !controller.permissions.accessibilityGranted {
            add("Accessibility Is Off…", #selector(fixAccessibility))
        } else if !controller.permissions.microphoneGranted {
            add("Microphone Is Off…", #selector(fixMicrophone))
        }
        if let version = updates?.availableUpdate?.version {
            add("Update to \(version)…", #selector(checkForUpdates)).isEnabled = updates?.canCheckForUpdates == true
        }
        menu.addItem(.separator())
        add("Quit", #selector(NSApplication.terminate(_:)), key: "q").target = NSApp
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector, key: String = "",
                     modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.keyEquivalentModifierMask = modifiers
        menu.addItem(item)
        return item
    }

    private func animate() {
        let time = ProcessInfo.processInfo.systemUptime * 12
        let level = min(1, (controller.waveformLevels.last ?? 0) * 10)
        let heights = [4, 8, 11, 8, 4].enumerated().map { index, base in
            max(2, CGFloat(base) + CGFloat(sin(time - Double(index))) * (1 + level * 2))
        }
        statusItem?.button?.image = Self.mark(heights)
    }

    private static func mark(_ heights: [CGFloat]) -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 14), flipped: false) { _ in
            NSColor.black.setFill()
            for (index, height) in heights.enumerated() {
                let bar = NSRect(x: CGFloat(index) * 3.5, y: (14 - height) / 2, width: 2, height: height)
                NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc private func toggle() { Task { await controller.toggleRecording() } }
    @objc private func pasteLast() { controller.pasteLastTranscript() }
    @objc private func undoLearned() { controller.undoLearnedCorrection() }
    @objc private func copyRecovery() { controller.copyRecorderRecovery() }
    @objc private func openMainWindow() { openWindow?(false) }
    @objc private func openSettings() { openWindow?(true) }
    @objc private func checkForUpdates() { updates?.checkForUpdates() }
    @objc private func fixAccessibility() { controller.permissions.beginAccessibilityPermissionFlow() }
    @objc private func fixMicrophone() { controller.permissions.beginMicrophonePermissionFlow() }

    @objc private func chooseInput(_ item: NSMenuItem) {
        controller.chooseAudioInput(item.representedObject as? AudioInputDevice)
    }
}
