import AppKit
import ApplicationServices
import Engine

@MainActor
final class CorrectionWatch {
    typealias Completion = ([CorrectionCandidate]) -> CorrectionLearning.Counts?
    private enum End: String { case deadline, lost, stopped, disabled }
    private enum Loss: String { case unreadable, spanLost }
    private enum Trigger { case poll, notification, activation, stop }

    private struct Watch {
        let started: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        let span: PastedSpan
        var latest: String
        var reads = 0, failedReads = 0, notifications = 0, activations = 0
        let read: (AccessibilityRead) -> String?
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

    func start(pasted: String, selection: NSRange?, log: LearningLog, target: (field: AXUIElement, pid: pid_t)? = nil,
               fingerprint: @escaping (AccessibilityRead) -> AccessibilityRead.Fingerprint?,
               value: @escaping (AccessibilityRead, Int) -> String?, complete: @escaping Completion) {
        let read = AccessibilityRead()
        guard let after = fingerprint(read) else { log.append(.unreadable); return }
        guard let start = selection?.location, pasted.utf16.count <= after.count - start else { log.append(.selection); return }
        let end = start + pasted.utf16.count
        guard after.selection == NSRange(location: end, length: 0) || after.selection == NSRange(location: start, length: end - start)
        else { log.append(.selection); return }
        guard let text = value(read, after.count) else { log.append(.unreadable); return }
        guard let span = PastedSpan(text: pasted, in: text, at: start) else { log.append(.spanMissing); return }

        stop()
        let started = ContinuousClock.now
        let deadline = started + .seconds(60)
        var observer: AXObserver?
        if let target, AXObserverCreate(target.pid, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated { Unmanaged<CorrectionWatch>.fromOpaque(context).takeUnretainedValue().readWatchedField(.notification) }
        }, &observer) == .success, let observer {
            let context = Unmanaged.passUnretained(self).toOpaque()
            AXObserverAddNotification(observer, target.field, kAXValueChangedNotification as CFString, context)
            AXObserverAddNotification(observer, AXUIElementCreateApplication(target.pid),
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
                do { try await Task.sleep(until: min(deadline, .now + .seconds(1)), clock: .continuous) }
                catch { return }
                guard let self else { return }
                readWatchedField(.poll)
                if watch == nil { return }
            }
        }
        watch = Watch(started: started, deadline: deadline, span: span, latest: span.text, read: { read in
            guard let count = fingerprint(read)?.count else { return nil }
            return value(read, count)
        }, observer: observer, activation: activation, poll: poll, log: log, complete: complete)
    }

    func stop() { readWatchedField(.stop) }
    private func readWatchedField(_ trigger: Trigger) {
        guard let watch else { return }
        if trigger == .notification { self.watch?.notifications += 1 }
        if trigger == .activation { self.watch?.activations += 1 }
        guard enabled else { finish(.disabled); return }
        guard ContinuousClock.now < watch.deadline else { finish(.deadline); return }
        let read = AccessibilityRead(until: min(watch.deadline, .now + .milliseconds(300)))
        guard let value = watch.read(read) else {
            self.watch?.failedReads += 1
            if ContinuousClock.now >= watch.deadline { finish(.deadline) } else { finish(.lost, loss: .unreadable) }
            return
        }
        self.watch?.reads += 1
        guard let edited = watch.span.edit(in: value) else { finish(.lost, loss: .spanLost); return }
        self.watch?.latest = edited
        if trigger == .stop { finish(.stopped) }
    }

    private func finish(_ end: End, loss: Loss? = nil) {
        guard let watch else { return }
        self.watch = nil
        watch.poll.cancel()
        if let activation = watch.activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        if let observer = watch.observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        let edited = watch.latest != watch.span.text
        var details: [String: Any] = [
            "seconds": (watch.started.duration(to: .now) / .milliseconds(1)).rounded() / 1_000,
            "reads": watch.reads, "failedReads": watch.failedReads, "notifications": watch.notifications,
            "activations": watch.activations, "edited": edited, "end": end.rawValue,
        ]
        details["loss"] = loss?.rawValue
        if end != .disabled {
            let diff = edited ? correctionDiff(from: watch.span.text, to: watch.latest) : (candidates: [], changes: 0, tooMuch: false)
            details["changes"] = diff.changes
            details["candidates"] = diff.candidates.count
            if diff.tooMuch { details["tooMuch"] = true }
            if !diff.candidates.isEmpty, let counts = watch.complete(diff.candidates) {
                details["learned"] = counts.learned
                details["pending"] = counts.pending
                details["rejected"] = counts.rejected
                for (reason, count) in counts.rejections { details[reason.rawValue] = count }
            }
        }
        watch.log.append(.started, details: details)
    }
}
