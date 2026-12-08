import AppKit
import ApplicationServices
import Engine

@MainActor
final class CorrectionWatch {
    typealias Completion = ([CorrectionCandidate], CorrectionLearning.Learned?) -> (CorrectionLearning.Learned?, CorrectionLearning.Counts)?
    private enum End: String { case deadline, lost, rewritten, stopped, disabled, undone }
    enum Trigger { case poll, notification, activation, stop }

    private struct Watch {
        let started: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        let span: PastedSpan
        let hinted: [String]
        var latest: String, applied: String
        var settleAt: ContinuousClock.Instant?, learned: CorrectionLearning.Learned?
        var details: [String: Any] = ["changes": 0, "candidates": 0]
        var reads = 0, failedReads = 0, notifications = 0, activations = 0, settles = 0
        var lastFailedStep: String?
        let read: (AccessibilityRead, String) -> (edit: String?, failure: String?)
        let observer: AXObserver?
        let activation: NSObjectProtocol?
        let poll: Task<Void, Never>
        let log: LearningLog
        let complete: Completion
    }

    private let defaults: UserDefaults
    private var watch: Watch?
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    var enabled: Bool {
        return defaults.object(forKey: "LearnFromCorrections") == nil || defaults.bool(forKey: "LearnFromCorrections")
    }

    func start<Field: Equatable>(pasted: String, selection: NSRange?, log: LearningLog, hinted: [String] = [], observation: ((Field) -> (AXUIElement, pid_t))? = nil,
               focus: @escaping (AccessibilityRead) -> Field?, permits: @escaping (AccessibilityRead, Field) -> Bool,
               selected: (AccessibilityRead, Field) -> NSRange?,
               value: @escaping (AccessibilityRead, Field, ((String) -> Bool)?) -> String?, complete: @escaping Completion) {
        let read = AccessibilityRead()
        func fail(_ watch: LearningLog.Watch, _ step: String) { log.append(watch, details: ["step": step, "axError": read.error.rawValue]) }
        guard let focused = focus(read), permits(read, focused) else { fail(.unreadable, "walk"); return }
        guard let start = selection?.location, let caret = selected(read, focused),
              caret == NSRange(location: start + pasted.utf16.count, length: 0)
                || caret == NSRange(location: start, length: pasted.utf16.count) else { fail(.selection, "selection"); return }
        func pastedSpan(_ text: String) -> PastedSpan? {
            if let span = PastedSpan(text: pasted, in: text, at: start) { return span }
            // Rich-text composers can count caret offsets differently from their text; a single copy is unambiguous.
            guard text.components(separatedBy: pasted).count == 2, let range = text.range(of: pasted) else { return nil }
            return PastedSpan(text: pasted, in: text, at: NSRange(range, in: text).location)
        }
        guard let text = value(read, focused, { pastedSpan($0) != nil }) else { fail(.unreadable, read.step); return }
        guard let span = pastedSpan(text) else {
            // Numbers only: where the pasted text actually is, to tell a moved paste from a changed one.
            let found = text.range(of: pasted).map { NSRange($0, in: text).location } ?? -1
            log.append(.spanMissing, details: ["step": "span", "length": text.utf16.count, "start": start,
                "pasted": pasted.utf16.count, "foundAt": found, "copies": text.components(separatedBy: pasted).count - 1])
            return
        }

        stop()
        let target = observation?(focused)
        let started = ContinuousClock.now
        let deadline = started + .seconds(60)
        var observer: AXObserver?
        if let (field, pid) = target, AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated { Unmanaged<CorrectionWatch>.fromOpaque(context).takeUnretainedValue().readWatchedField(.notification) }
        }, &observer) == .success, let observer {
            let context = Unmanaged.passUnretained(self).toOpaque()
            AXObserverAddNotification(observer, field, kAXValueChangedNotification as CFString, context)
            AXObserverAddNotification(observer, AXUIElementCreateApplication(pid),
                                      kAXFocusedUIElementChangedNotification as CFString, context)
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        let activation = target == nil ? nil : NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.readWatchedField(.activation) }
        }
        let poll = Task { [weak self] in
            while !Task.isCancelled {
                let now = ContinuousClock.now, settle = self?.watch?.settleAt ?? deadline
                do { try await Task.sleep(until: min(deadline, now + .seconds(1), settle > now ? settle : deadline), clock: .continuous) }
                catch { return }
                guard let self else { return }
                readWatchedField(.poll)
                if watch == nil { return }
            }
        }
        var tracked = focused, checked = focused
        watch = Watch(started: started, deadline: deadline, span: span, hinted: hinted, latest: span.text, applied: span.text, read: { read, latest in
            guard let field = focus(read) else { return (nil, "walk") }
            if field != tracked, field != checked, permits(read, field) { checked = field }
            guard field == tracked || field == checked else { return (nil, "walk") }
            guard let text = value(read, field, nil) else { return (nil, read.step) }
            let edit = span.edit(in: text)
            guard field == tracked || edit == span.text || edit == latest else { return (nil, "span") }
            tracked = field
            return (edit, nil)
        }, observer: observer, activation: activation, poll: poll, log: log, complete: complete)
    }

    func stop() { readWatchedField(.stop) }
    func didUndo(_ learned: CorrectionLearning.Learned) { if watch?.learned === learned { finish(.undone) } }

    func readWatchedField(_ trigger: Trigger = .poll, at now: ContinuousClock.Instant = .now) {
        guard let watch else { return }
        if trigger == .notification { self.watch?.notifications += 1 }
        if trigger == .activation { self.watch?.activations += 1 }
        guard enabled else { finish(.disabled); return }
        guard now < watch.deadline else { finish(.deadline); return }
        let read = AccessibilityRead(until: min(watch.deadline, .now + .milliseconds(300)))
        let (edit, failure) = watch.read(read, watch.latest)
        if let failure {
            // A fix seen before the field stopped reading (a sent message) still settles on time.
            self.watch?.failedReads += 1
            self.watch?.lastFailedStep = failure
        } else {
            self.watch?.reads += 1
            guard let edited = edit else { finish(.lost); return }
            if edited != watch.latest {
                // A change this large isn't a fix (a sent message, a placeholder, a rewrite), so keep what was learned.
                if correctionDiff(from: watch.span.text, to: edited).tooMuch { finish(.rewritten); return }
                self.watch?.latest = edited
                self.watch?.settleAt = edited == watch.applied ? nil : now + .seconds(2)
            }
        }
        if trigger == .stop { finish(.stopped) }
        else if let deadline = self.watch?.settleAt, now >= deadline { self.watch?.settles += 1; apply() }
    }

    private func apply() {
        guard let watch, watch.latest != watch.applied else { return }
        let diff = correctionDiff(from: watch.span.text, to: watch.latest)
        let result = watch.complete(diff.candidates, watch.learned)
        self.watch?.applied = watch.latest
        self.watch?.settleAt = nil
        if let result { self.watch?.learned = result.0 }
        self.watch?.details = ["changes": diff.changes, "candidates": diff.candidates.count]
        // A fix to a name the hints put in is a wrong hint: the number that matters in real use.
        let hintFixed = diff.candidates.filter { candidate in
            watch.hinted.contains { candidate.pair.heard.localizedCaseInsensitiveContains($0) }
        }.count
        if !watch.hinted.isEmpty { self.watch?.details["hinted"] = watch.hinted.count; self.watch?.details["hintFixed"] = hintFixed }
        if diff.tooMuch { self.watch?.details["tooMuch"] = true }
        self.watch?.details["rejected"] = result?.1.rejected
        self.watch?.details["healed"] = result?.1.healed
        result?.1.rejections.forEach { self.watch?.details[$0.key.rawValue] = $0.value }
    }

    private func finish(_ end: End) {
        if end != .disabled && end != .undone { apply() }
        guard let watch else { return }
        self.watch = nil
        watch.poll.cancel()
        if let activation = watch.activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        if let observer = watch.observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        var details = watch.details
        details.merge([
            "seconds": (watch.started.duration(to: .now) / .milliseconds(1)).rounded() / 1_000,
            "reads": watch.reads, "failedReads": watch.failedReads, "notifications": watch.notifications,
            "activations": watch.activations, "edited": watch.latest != watch.span.text, "end": end.rawValue,
            "settles": watch.settles, "learned": end == .undone ? 0 : watch.learned?.pairs.count ?? 0,
        ]) { _, new in new }
        if end == .lost { details["loss"] = "spanLost" }
        details["lastFailedStep"] = watch.lastFailedStep
        watch.log.append(.started, details: details)
    }
}
