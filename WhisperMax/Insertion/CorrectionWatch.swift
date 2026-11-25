import AppKit
import ApplicationServices
import Engine

@MainActor
final class CorrectionWatch {
    private struct Watch {
        let field: AXUIElement
        let app: NSRunningApplication
        let deadline: ContinuousClock.Instant
        let span: PastedSpan
        var latest: String
        let observer: AXObserver?
        let activation: NSObjectProtocol
        let poll: Task<Void, Never>
        let complete: ([CorrectionCandidate]) -> Void
    }

    private var watch: Watch?
    static var enabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "LearnFromCorrections") == nil || defaults.bool(forKey: "LearnFromCorrections")
    }

    func watchCorrection(in field: AXUIElement, app: NSRunningApplication, span: PastedSpan, complete: @escaping ([CorrectionCandidate]) -> Void) {
        let deadline = ContinuousClock.now + .seconds(60)
        var observer: AXObserver?
        if AXObserverCreate(app.processIdentifier, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated { Unmanaged<CorrectionWatch>.fromOpaque(context).takeUnretainedValue().readWatchedField() }
        }, &observer) == .success, let observer {
            let context = Unmanaged.passUnretained(self).toOpaque()
            AXObserverAddNotification(observer, field, kAXValueChangedNotification as CFString, context)
            AXObserverAddNotification(observer, AXUIElementCreateApplication(app.processIdentifier),
                                      kAXFocusedUIElementChangedNotification as CFString, context)
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        let activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.readWatchedField() }
        }
        let poll = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(until: min(deadline, .now + .seconds(1)), clock: .continuous) }
                catch { return }
                guard let self else { return }
                readWatchedField()
                if watch == nil { return }
            }
        }
        watch = Watch(field: field, app: app, deadline: deadline, span: span, latest: span.text,
                      observer: observer, activation: activation, poll: poll, complete: complete)
    }

    func stop() { readWatchedField(); finishFieldWatch() }
    private func readWatchedField() {
        guard let watch else { return }
        let read = AccessibilityRead(until: min(watch.deadline, .now + .milliseconds(300)))
        guard Self.enabled, let count = read.fingerprint(watch.field, in: watch.app)?.count, count > 0,
              let value = read.text(in: watch.field, app: watch.app, range: NSRange(location: 0, length: count)),
              let edited = watch.span.edit(in: value) else { finishFieldWatch(); return }
        self.watch?.latest = edited
    }

    private func finishFieldWatch() {
        guard let watch else { return }
        self.watch = nil
        watch.poll.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(watch.activation)
        if let observer = watch.observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        guard Self.enabled else { return }
        let candidates = corrections(from: watch.span.text, to: watch.latest)
        if !candidates.isEmpty { watch.complete(candidates) }
    }
}
