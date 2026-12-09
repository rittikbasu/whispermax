import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Engine

@MainActor
final class TextInsertionService {
    enum Landing: String { case landed, notLanded, unknown, copied }

    struct Result {
        let landing: Landing
        var bundleID: String?, appName: String?, appIcon: NSImage?, role: String?
        var copiedOriginalAt: Int?
        var outcome: InsertionOutcome {
            switch landing {
            case .copied: .copied
            case .notLanded: .notLanded
            case .landed, .unknown: .pasted
            }
        }
    }

    struct Failure: Error {
        let operation: String
        var issue: RecorderIssue

        func log(to diagnostics: Diagnostics, id: UUID, recordingSaved: Bool = false) {
            diagnostics.failure("insertion", operation, issue.diagnosticCase, id: id,
                                safeDescription: issue.safeDiagnosticDescription, recordingSaved: recordingSaved)
        }
    }

    private static let nonTextRoles: Set<String> = [
        "AXList", "AXOutline", "AXTable", "AXBrowser", "AXButton", "AXLink", "AXImage", "AXRow", "AXCell",
        "AXMenu", "AXMenuBar", "AXCheckBox", "AXRadioButton", "AXSlider", "AXIncrementor", "AXScrollBar", "AXToolbar",
    ]
    private let pasteboard: NSPasteboard?
    private let isOffscreen: Bool
    private lazy var clipboard = Clipboard(pasteboard ?? .general)
    let corrections: CorrectionWatch
    private var woken = Set<pid_t>()
    private var inserting = false
    private var shuttingDown = false
    private var insertionFinished: CheckedContinuation<Void, Never>?
#if DEBUG
    var insertFixture: ((String) -> Result)?
    var postPasteFixture: (() -> pid_t?)?
#endif

    init(pasteboard: NSPasteboard? = nil, isOffscreen: Bool = false, defaults: UserDefaults = .standard) {
        self.pasteboard = pasteboard
        self.isOffscreen = isOffscreen
        self.corrections = CorrectionWatch(defaults: defaults)
        if pasteboard == nil, !isOffscreen { AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25) }
    }
    func wakeFrontmostApp() {
        guard !isOffscreen, pasteboard == nil, AXIsProcessTrusted(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              woken.insert(pid).inserted else { return }
        Task.detached {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            // Chromium turns accessibility on when something asks for the application's role.
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role)
        }
    }
    func insert(
        _ text: String, dictionary: [WordDictionaryEntry], learningLog: Bool = false,
        diagnostics: Diagnostics, id: UUID, source: String, stoppedAt: ContinuousClock.Instant? = nil,
        mayPaste: (() -> Bool)? = nil, localEditor: (() -> NSTextView?)? = nil,
        onPasteDispatched: (() -> Void)? = nil, onCorrection: CorrectionWatch.Completion? = nil
    ) async throws -> Result {
        while inserting, !shuttingDown { try await Task.sleep(for: .milliseconds(10)) }
        guard !shuttingDown else { throw CancellationError() }
        try Task.checkCancellation()
        inserting = true
        defer {
            inserting = false
            insertionFinished?.resume()
            insertionFinished = nil
        }
        let started = ContinuousClock.now
        func logTarget(pid: pid_t?, bundleID: String?, role: String?, operation: String?, error: Int32?, textLike: Bool?) {
            diagnostics.record("pasteTarget", id: id, [
                "source": source, "frontPID": pid, "bundleID": bundleID, "axRole": role,
                "axOperation": operation, "axError": error, "looksLikeText": textLike,
            ])
        }
        func logResult(_ result: Result, copyReason: String? = nil, clipboardRead: Bool? = nil, fieldChanged: Bool? = nil) {
            diagnostics.record("pasteResult", id: id, [
                "landing": result.landing.rawValue, "copyReason": copyReason, "clipboardRead": clipboardRead,
                "fieldChanged": fieldChanged, "insertMs": Int(started.duration(to: .now) / .milliseconds(1)),
                "bundleID": result.bundleID, "role": result.role,
            ])
        }
        if let localEditor {
            let front = NSWorkspace.shared.frontmostApplication
            let editor = localEditor()
            logTarget(pid: front?.processIdentifier, bundleID: front?.bundleIdentifier, role: nil,
                      operation: nil, error: nil, textLike: editor != nil)
            guard let editor else { throw Failure(operation: "resolveTrialEditor", issue: .trialDeliveryFailed) }
            let (result, changed) = pasteInTrial(text, dictionary: dictionary, editor: editor)
            logResult(result, fieldChanged: changed)
            return result
        }
#if DEBUG
        if let insertFixture { return insertFixture(text) }
        let postPasteFixture = self.postPasteFixture
#else
        let postPasteFixture: (() -> pid_t?)? = nil
#endif
        guard postPasteFixture != nil || (!isOffscreen && pasteboard == nil) else {
            throw Failure(operation: "resolvePasteTarget", issue: .generic("No paste target."))
        }
        let app = postPasteFixture == nil ? NSWorkspace.shared.frontmostApplication : nil
        let read = AccessibilityRead()
        let field = app.flatMap { read.focused(pid: $0.processIdentifier) }
        let role = field.flatMap { read.attribute(kAXRoleAttribute, on: $0) as? String }
        let targetRead = (read.operation, read.error)
        let textLike = field.map { read.textLike($0, role: role) }
        let appName = app?.localizedName ?? app?.bundleURL?.deletingPathExtension().lastPathComponent
        let result: Result
        if let field, let app, let role, Self.nonTextRoles.contains(role), textLike == false, read.confirmsNonText(field, in: app, role: role) {
            logTarget(pid: app.processIdentifier, bundleID: app.bundleIdentifier, role: role,
                      operation: read.operation, error: read.error.rawValue, textLike: textLike)
            guard mayPaste?() != false else { throw Failure(operation: "authorizeCopy", issue: .generic("Could not copy the transcript.")) }
            guard let count = clipboard.copy(text) else {
                throw Failure(operation: "copyTranscript", issue: .generic("Could not copy the transcript."))
            }
            result = Result(landing: .copied, bundleID: app.bundleIdentifier, appName: appName, appIcon: app.icon,
                            role: role, copiedOriginalAt: count)
            logResult(result, copyReason: "confirmedNonText")
        } else {
            let before = if let field, let app, read.permitsTextRead(field, in: app) { read.fingerprint(field, in: app) } else { nil as AccessibilityRead.Fingerprint? }
            let (operation, error) = targetRead.1 == .success && role != nil ? (read.operation, read.error) : targetRead
            logTarget(pid: app?.processIdentifier, bundleID: app?.bundleIdentifier, role: role,
                      operation: app == nil ? nil : operation, error: app == nil ? nil : error.rawValue, textLike: textLike)
            var payload = text
            if let field, let app, let count = before?.count, let selection = before?.selection, NSMaxRange(selection) <= count {
                let (left, right) = Self.contextRanges(around: selection, count: count)
                if let prefix = read.text(in: field, app: app, range: left), let suffix = read.text(in: field, app: app, range: right) {
                    payload = adjustForInsertion(text, before: prefix, after: suffix, dictionary: dictionary)
                }
            }
            let defaults = UserDefaults.standard
            let restores = defaults.object(forKey: "RestoreClipboard") == nil || defaults.bool(forKey: "RestoreClipboard")
            let snapshot = restores ? clipboard.snapshot() : nil
            guard let (down, up) = Self.pasteEvents() else {
                throw Failure(operation: "createPasteEvents", issue: .generic("Could not prepare the paste."))
            }
            guard clipboard.offer(payload, restoring: snapshot) else {
                throw Failure(operation: "offerClipboard", issue: .generic("Could not prepare the paste."))
            }
            do {
                try await Task.sleep(for: .milliseconds(10))
                try Task.checkCancellation()
                guard !shuttingDown else { throw CancellationError() }
                guard mayPaste?() != false else {
                    throw Failure(operation: "authorizePaste", issue: .generic("Could not send the paste shortcut."))
                }
            } catch {
                clipboard.withdraw()
                throw error
            }
            let frontPID: pid_t?
            if let postPasteFixture {
                frontPID = postPasteFixture()
            } else {
                frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                down.post(tap: .cgSessionEventTap)
            }
            let postedAt = ContinuousClock.now
            onPasteDispatched?()
            diagnostics.record("pastePosted", id: id, [
                "frontPID": frontPID, "stopToPasteMs": stoppedAt.map { Int($0.duration(to: postedAt) / .milliseconds(1)) },
            ])
            try? await Task.sleep(for: .milliseconds(5))
            if postPasteFixture == nil { up.post(tap: .cgSessionEventTap) }
            // The paste can't be taken back, so Escape doesn't stop the watch.
            let (landing, clipboardRead, fieldChanged) = await Task {
                await self.watchPaste(since: postedAt, before: before, field: field, app: app)
            }.value
            let copiedOriginalAt = landing == .notLanded ? clipboard.keep(text) : nil
            if landing != .notLanded {
                let restoreAt = clipboard.wasRead.map { $0 + .milliseconds(500) } ?? postedAt + .seconds(1)
                clipboard.finish(restoreAfter: ContinuousClock.now.duration(to: restoreAt))
                let learningLog = LearningLog(directory: learningLog ? ModelLocator.appSupportDirectory : nil,
                                              bundleID: app?.bundleIdentifier, role: role)
                if shuttingDown || !corrections.enabled || onCorrection == nil {
                    learningLog.append(.disabled)
                } else if field != nil, let app, let onCorrection {
                    corrections.start(pasted: payload, selection: before?.selection, log: learningLog,
                        observation: { ($0, app.processIdentifier) }, focus: { $0.focused(in: app) },
                        permits: { $0.permitsTextRead($1, in: app) }, selected: { $0.selection(in: $1) },
                        value: { $0.value(in: $1, app: app, verify: $2) }, complete: onCorrection)
                } else {
                    learningLog.append(.noField, details: ["step": "walk", "axError": read.error.rawValue])
                }
            }
            result = Result(landing: landing, bundleID: app?.bundleIdentifier, appName: appName,
                            appIcon: app?.icon, role: role, copiedOriginalAt: copiedOriginalAt)
            logResult(result, copyReason: copiedOriginalAt == nil ? nil : "pasteNotLanded",
                      clipboardRead: clipboardRead, fieldChanged: fieldChanged)
        }
        return result
    }

    private func watchPaste(since postedAt: ContinuousClock.Instant, before: AccessibilityRead.Fingerprint?,
                            field: AXUIElement?, app: NSRunningApplication?) async -> (Landing, Bool, Bool?) {
        let deadline = postedAt + .seconds(1)
        var fieldChanged: Bool?
        while true {
            try? await Task.sleep(until: min(deadline, .now + .milliseconds(20)), clock: .continuous)
            // Before the read, the app may be waiting for our main thread to supply the text; don't make it answer us first.
            let after = if clipboard.wasRead != nil, before != nil, let field, let app {
                AccessibilityRead(until: min(deadline, .now + .milliseconds(300))).fingerprint(field, in: app)
            } else { nil as AccessibilityRead.Fingerprint? }
            func changed<T: Equatable>(_ a: T?, _ b: T?) -> Bool? {
                guard let a, let b else { return nil }
                return a != b
            }
            let countChanged = changed(before?.count, after?.count)
            let selectionChanged = changed(before?.selection, after?.selection)
            if countChanged != nil || selectionChanged != nil {
                fieldChanged = countChanged == true || selectionChanged == true
            }
            let now = ContinuousClock.now
            let read = clipboard.wasRead
            switch PasteWatch.decision(changed: fieldChanged == true, readable: before != nil,
                                       sinceRead: read.map { $0.duration(to: now) }, elapsed: postedAt.duration(to: now)) {
            case .landed: return (.landed, read != nil, fieldChanged)
            case .unknown: return (.unknown, read != nil, fieldChanged)
            case .notLanded: return (.notLanded, read != nil, fieldChanged)
            case nil: break
            }
        }
    }

    private func pasteInTrial(_ text: String, dictionary: [WordDictionaryEntry], editor: NSTextView) -> (Result, Bool) {
        let existing = editor.string as NSString, selected = editor.selectedRange()
        let (left, right) = Self.contextRanges(around: selected, count: existing.length)
        let payload = adjustForInsertion(text, before: existing.substring(with: left), after: existing.substring(with: right), dictionary: dictionary)
        let expected = existing.replacingCharacters(in: selected, with: payload)
        editor.insertText(payload, replacementRange: selected)
        let app = NSRunningApplication.current
        let current = editor.string
        return (Result(landing: current == expected ? .landed : .notLanded,
                       bundleID: app.bundleIdentifier, appName: app.localizedName, appIcon: app.icon),
                current != existing as String)
    }
    private static func contextRanges(around selection: NSRange, count: Int) -> (NSRange, NSRange) {
        let end = NSMaxRange(selection)
        return (NSRange(location: max(0, selection.location - 200), length: min(200, selection.location)),
                NSRange(location: end, length: min(200, count - end)))
    }
    func copyRecovery(_ text: String) -> Bool { clipboard.copy(text) != nil }
    func beginShutdown() {
        shuttingDown = true
        corrections.stop()
    }

    func settleClipboardForShutdown() async {
        if inserting { await withCheckedContinuation { insertionFinished = $0 } }
        if !isOffscreen || pasteboard != nil { clipboard.restoreNow() }
    }
    private static func pasteEvents() -> (CGEvent, CGEvent)? {
        var key = CGKeyCode(kVK_ANSI_V)
        if let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let data = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData),
           let bytes = CFDataGetBytePtr(Unmanaged<CFData>.fromOpaque(data).takeUnretainedValue()) {
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            for code in UInt16(0)...127 {
                var deadKey: UInt32 = 0
                var length = 0
                var character: UniChar = 0
                if UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKey, 1, &length, &character) == noErr,
                   length == 1, character == 0x76 {
                    key = CGKeyCode(code)
                    break
                }
            }
        }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return (down, up)
    }
}
