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
        var insertMs = 0
        var copiedOriginalAt: Int?, postedAt: ContinuousClock.Instant?
        var outcome: InsertionOutcome {
            switch landing {
            case .copied: .copied
            case .notLanded: .notLanded
            case .landed, .unknown: .pasted
            }
        }
    }

    private static let nonTextRoles: Set<String> = [
        "AXList", "AXOutline", "AXTable", "AXBrowser", "AXButton", "AXImage", "AXRow", "AXCell",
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
        _ text: String, dictionary: [WordDictionaryEntry], log: Bool = false,
        timing: (audioSeconds: Double, transcriptionMs: Int, stoppedAt: ContinuousClock.Instant?, micStartMs: Int?)? = nil,
        hints: FluidSpeechProEngine.HintMetrics? = nil,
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
        if let localEditor {
            guard let editor = localEditor() else { throw RecorderIssue.trialDeliveryFailed }
            return pasteInTrial(text, dictionary: dictionary, editor: editor)
        }
#if DEBUG
        if let insertFixture { return insertFixture(text) }
#endif
        guard !isOffscreen, pasteboard == nil else { throw RecorderIssue.generic("No paste target.") }
        let app = NSWorkspace.shared.frontmostApplication
        let read = AccessibilityRead()
        let field = app.flatMap { read.focused(pid: $0.processIdentifier) }
        let role = field.flatMap { read.attribute(kAXRoleAttribute, on: $0) as? String }
        let textLike = field.map { read.textLike($0, role: role) } ?? false
        let result: Result
        if let field, let app, let role, Self.nonTextRoles.contains(role), !textLike, read.confirmsNonText(field, in: app, role: role) {
            guard mayPaste?() != false, let count = clipboard.copy(text) else { throw RecorderIssue.generic("Could not copy the transcript.") }
            result = Result(landing: .copied, insertMs: Int(started.duration(to: .now) / .milliseconds(1)), copiedOriginalAt: count)
        } else {
            let before = if let field, let app, read.permitsTextRead(field, in: app) { read.fingerprint(field, in: app) } else { nil as AccessibilityRead.Fingerprint? }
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
            guard let (down, up) = Self.pasteEvents(), clipboard.offer(payload, restoring: snapshot) else {
                throw RecorderIssue.generic("Could not prepare the paste.")
            }
            do {
                try await Task.sleep(for: .milliseconds(10))
                try Task.checkCancellation()
                guard !shuttingDown else { throw CancellationError() }
                guard mayPaste?() != false else { throw RecorderIssue.generic("Could not send the paste shortcut.") }
            } catch {
                clipboard.withdraw()
                throw error
            }
            down.post(tap: .cgSessionEventTap)
            let postedAt = ContinuousClock.now
            onPasteDispatched?()
            try? await Task.sleep(for: .milliseconds(5))
            up.post(tap: .cgSessionEventTap)
            // The paste can't be taken back, so Escape doesn't stop the watch.
            let landing = await Task { await self.watchPaste(since: postedAt, before: before, field: field, app: app) }.value
            let copiedOriginalAt = landing == .notLanded ? clipboard.keep(text) : nil
            if landing != .notLanded {
                let restoreAt = clipboard.wasRead.map { $0 + .milliseconds(500) } ?? postedAt + .seconds(1)
                clipboard.finish(restoreAfter: ContinuousClock.now.duration(to: restoreAt))
                let learningLog = LearningLog(directory: log ? ModelLocator.appSupportDirectory : nil,
                                              bundleID: app?.bundleIdentifier, role: role)
                if shuttingDown || !corrections.enabled || onCorrection == nil {
                    learningLog.append(.disabled)
                } else if field != nil, let app, let onCorrection {
                    corrections.start(pasted: payload, selection: before?.selection, log: learningLog, hinted: hints?.introduced ?? [],
                        observation: { ($0, app.processIdentifier) }, focus: { $0.focused(in: app) },
                        permits: { $0.permitsTextRead($1, in: app) }, selected: { $0.selection(in: $1) },
                        value: { $0.value(in: $1, app: app, verify: $2) }, complete: onCorrection)
                } else {
                    learningLog.append(.noField, details: ["step": "walk", "axError": read.error.rawValue])
                }
            }
            result = Result(landing: landing, bundleID: app?.bundleIdentifier,
                            appName: app?.localizedName ?? app?.bundleURL?.deletingPathExtension().lastPathComponent,
                            appIcon: app?.icon, role: role, insertMs: Int(started.duration(to: .now) / .milliseconds(1)),
                            copiedOriginalAt: copiedOriginalAt, postedAt: postedAt)
        }
        if log, let line = Self.logLine(result, looksLikeText: textLike, text: text, timing: timing, hints: hints) { appendLog(line) }
        return result
    }

    private func watchPaste(since postedAt: ContinuousClock.Instant, before: AccessibilityRead.Fingerprint?,
                            field: AXUIElement?, app: NSRunningApplication?) async -> Landing {
        let deadline = postedAt + .seconds(1)
        while true {
            try? await Task.sleep(until: min(deadline, .now + .milliseconds(20)), clock: .continuous)
            // Before the read, the app may be waiting for our main thread to supply the text; don't make it answer us first.
            let after = if clipboard.wasRead != nil, before != nil, let field, let app {
                AccessibilityRead(until: min(deadline, .now + .milliseconds(300))).fingerprint(field, in: app)
            } else { nil as AccessibilityRead.Fingerprint? }
            func changed<T: Equatable>(_ a: T?, _ b: T?) -> Bool { a != nil && b != nil && a != b }
            let now = ContinuousClock.now
            switch PasteWatch.decision(changed: changed(before?.count, after?.count) || changed(before?.selection, after?.selection), readable: before != nil,
                                       sinceRead: clipboard.wasRead.map { $0.duration(to: now) }, elapsed: postedAt.duration(to: now)) {
            case .landed: return .landed
            case .unknown: return .unknown
            case .notLanded: return .notLanded
            case nil: break
            }
        }
    }

    private func pasteInTrial(_ text: String, dictionary: [WordDictionaryEntry], editor: NSTextView) -> Result {
        let existing = editor.string as NSString, selected = editor.selectedRange()
        let (left, right) = Self.contextRanges(around: selected, count: existing.length)
        let payload = adjustForInsertion(text, before: existing.substring(with: left), after: existing.substring(with: right), dictionary: dictionary)
        let expected = existing.replacingCharacters(in: selected, with: payload)
        editor.insertText(payload, replacementRange: selected)
        let app = NSRunningApplication.current
        return Result(landing: editor.string == expected ? .landed : .notLanded,
                      bundleID: app.bundleIdentifier, appName: app.localizedName, appIcon: app.icon)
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
    static func logLine(_ result: Result, looksLikeText: Bool, text: String,
                        timing: (audioSeconds: Double, transcriptionMs: Int, stoppedAt: ContinuousClock.Instant?, micStartMs: Int?)?,
                        hints: FluidSpeechProEngine.HintMetrics? = nil) -> Data? {
        var entry: [String: Any] = [
            "time": Date.now.ISO8601Format(), "bundleID": result.bundleID as Any? ?? NSNull(),
            "role": result.role as Any? ?? NSNull(), "looksLikeText": looksLikeText,
            "result": result.landing.rawValue, "insertMs": result.insertMs,
        ]
        if let timing {
            entry["audioSeconds"] = timing.audioSeconds
            entry["transcriptionMs"] = timing.transcriptionMs
            entry["wordCount"] = text.split(whereSeparator: \.isWhitespace).count
            if let micStartMs = timing.micStartMs { entry["micStartMs"] = micStartMs }
            if let stoppedAt = timing.stoppedAt, let postedAt = result.postedAt {
                entry["stopToPasteMs"] = (stoppedAt.duration(to: postedAt) / .milliseconds(1)).rounded()
            }
        }
        if let hints {
            entry["hintTerms"] = hints.terms
            entry["hintAccepted"] = hints.accepted
            entry["hintRejected"] = hints.rejected
            entry["hintCtcMs"] = hints.ctcMs
            entry["hintTimedOut"] = hints.timedOut ? 1 : 0
            entry["hintFailed"] = hints.failed ? 1 : 0
            entry["hintSoundAlike"] = hints.soundAlike
        }
        guard var line = try? JSONSerialization.data(withJSONObject: entry, options: .sortedKeys) else { return nil }
        line.append(0x0A)
        return line
    }
    private func appendLog(_ line: Data) {
        let url = ModelLocator.appSupportDirectory.appendingPathComponent("insertion-log.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? line.write(to: url, options: .atomic)
        } else if let file = try? FileHandle(forWritingTo: url) {
            defer { try? file.close() }
            if (try? file.seekToEnd()) != nil { try? file.write(contentsOf: line) }
        }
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
