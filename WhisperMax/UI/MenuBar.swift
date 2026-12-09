import AppKit

@MainActor
final class MenuBar: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    var openWindow: ((Bool) -> Void)?
    private let controller: AppController
    private let updates: AppUpdateController?
    private var statusItem: NSStatusItem?
    private static let idleImage = mark(recording: false)
    static let recordingImage = mark(recording: true)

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
        item.button?.image = Self.idleImage
        item.button?.setAccessibilityLabel("whispermax")
        statusItem = item
    }

    func update(for phase: RecordingPhase) {
        statusItem?.button?.image = phase == .recording ? Self.recordingImage : Self.idleImage
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        controller.permissions.refresh()
        controller.audioInput.refresh()
        menu.removeAllItems()

        let active = controller.phase == .recording || controller.phase == .starting
        let record = add(active ? "Stop Dictating" : "Start Dictating", #selector(toggle))
        record.isEnabled = controller.onboarding.isComplete && controller.permissions.microphoneGranted
            && controller.phase != .cancellingStart && controller.phase != .transcribing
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

    private static func mark(recording: Bool) -> NSImage {
        let size = recording ? NSSize(width: 19, height: 16) : NSSize(width: 16, height: 14)
        let image = NSImage(size: size, flipped: false) { bounds in
            let path = NSBezierPath()
            path.windingRule = .evenOdd
            if recording { path.appendRoundedRect(bounds, xRadius: 5, yRadius: 5) }
            for (index, height) in ([4, 8, 11, 8, 4] as [CGFloat]).enumerated() {
                let bar = NSRect(x: (size.width - 16) / 2 + CGFloat(index) * 3.5,
                                 y: (size.height - height) / 2, width: 2, height: height)
                path.appendRoundedRect(bar, xRadius: 1, yRadius: 1)
            }
            NSColor.black.setFill()
            path.fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc private func toggle() { Task { await controller.toggleRecording(source: "menuBar") } }
    @objc private func pasteLast() { controller.pasteLastTranscript(source: "menuBar") }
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
