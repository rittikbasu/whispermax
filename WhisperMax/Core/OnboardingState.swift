import AppKit
import Observation

@MainActor
@Observable
final class OnboardingState {
    private(set) var isComplete = false
    private(set) var receiptFailed = false
    var text = ""
    var taps = 0
    var openAtLogin = true
    private var trialDictationActive = false
    @ObservationIgnored weak var editor: NSTextView?
    private var verifiedTrial: (id: UUID, retained: Bool)?
    private let receipt: URL
    private let isOffscreen: Bool
    private let permissions: PermissionsManager
    private let modelReady: () -> Bool
    private let isTrialSaved: (UUID) -> Bool

    init(directory: URL, isOffscreen: Bool, permissions: PermissionsManager, modelReady: @escaping () -> Bool,
         isTrialSaved: @escaping (UUID) -> Bool) {
        receipt = directory.appendingPathComponent(ModelLocator.onboardingCompleteFileURL.lastPathComponent)
        self.isOffscreen = isOffscreen
        self.permissions = permissions
        self.modelReady = modelReady
        self.isTrialSaved = isTrialSaved
    }

    func load() {
        isComplete = FileManager.default.fileExists(atPath: receipt.path)
    }

    var isReady: Bool { permissions.microphoneGranted && permissions.accessibilityGranted && modelReady() }
    var canUseRecordingShortcut: Bool { isComplete || trialDictationActive || focusedEditor != nil }

    var focusedEditor: NSTextView? {
        guard !isComplete, isReady, let editor, let window = editor.window,
              window.isKeyWindow, window.firstResponder === editor, isOffscreen || NSApp.isActive else { return nil }
        return editor
    }

    func beginTrial(at editor: NSTextView?) -> (() -> NSTextView?)? {
        trialDictationActive = editor != nil
        return editor.map { editor in
            { [weak self, weak editor] in
                guard let editor, self?.focusedEditor === editor else { return nil }
                return editor
            }
        }
    }

    func endTrial() { trialDictationActive = false }

    func recordVerifiedDelivery(id: UUID, retained: Bool) {
        verifiedTrial = (id, retained)
        receiptFailed = false
    }

    var trialSucceeded: Bool {
        guard let verifiedTrial else { return false }
        return !verifiedTrial.retained || isTrialSaved(verifiedTrial.id)
    }

    var trialNeedsSave: Bool { verifiedTrial != nil && !trialSucceeded }

    func complete(beforeLeaving: () -> Void) -> Bool {
        guard !isComplete, isReady, trialSucceeded else { return false }
        do {
            try Data().write(to: receipt, options: .atomic)
        } catch {
            receiptFailed = true
            return false
        }
        editor?.string = ""
        text = ""
        verifiedTrial = nil
        beforeLeaving()
        isComplete = true
        return true
    }

#if DEBUG
    func setCompleteForFixture(_ complete: Bool) { isComplete = complete }
#endif
}
