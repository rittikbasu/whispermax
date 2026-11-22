import AppKit
import Darwin
import Engine
import Foundation
@testable import whispermax_fluid_speech_pro_trial

// Keep both domains fully in memory while exercising the real launch and write paths.
final class CheckDefaults: UserDefaults, @unchecked Sendable {
    var domains: [String: [String: Any]] = [:]
    var synchronizedDomains: [String: [String: Any]] = [:]
    var acceptsSynchronization = true
    var beforeSynchronizing: (() -> Void)?
    override func persistentDomain(forName name: String) -> [String: Any]? { domains[name] }
    override func setPersistentDomain(_ domain: [String: Any], forName name: String) { domains[name] = domain }
    override func synchronize() -> Bool {
        beforeSynchronizing?()
        guard acceptsSynchronization else { return false }
        synchronizedDomains = domains
        return true
    }
    override func string(forKey key: String) -> String? { domains["release"]?[key] as? String }
    override func integer(forKey key: String) -> Int { domains["release"]?[key] as? Int ?? 0 }
    override func set(_ value: Any?, forKey key: String) { domains["release", default: [:]][key] = value }
    override func removeObject(forKey key: String) { domains["release"]?[key] = nil }
}

private final class TrialFixtureWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

@main
struct LaunchStorageCheck {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let parent = root.appendingPathComponent("blocked")
        let release = parent.appendingPathComponent("release", isDirectory: true)
        let trial = root.appendingPathComponent("trial", isDirectory: true)
        let manager = FileManager.default
        let blockingContents = Data("synthetic obstruction".utf8)
        try blockingContents.write(to: parent)
        let defaults = CheckDefaults()
        defaults.domains["trial"] = ["HistoryRetention": "never", "LearnFromCorrections": false]
        let now = Date()
        let entry = TranscriptEntry(id: UUID(), text: "synthetic private row", createdAt: now, duration: 1,
            outcome: .pasted, insertionTargetName: nil, insertionTargetBundleIdentifier: nil, modelName: "Fixture")
        let original = Library(directory: trial)
        original.append(entry)
        original.keepRecording([0.25], id: entry.id)
        var preparations = 0
        var loaded = 0
        var modelStarts = 0
        let controller = AppController(libraryDirectory: release, isRender: true, defaults: defaults, prepareLaunchStorage: {
            preparations += 1
            _ = try ReleaseStorageMigration.prepare(release: release, trial: trial, defaults: defaults,
                                                     releaseID: "release", trialID: "trial") { false }
        })
        controller.launchStorageDidLoad = { loaded += 1 }
        controller.prepareModelFixture = { _ in
            modelStarts += 1
            precondition(defaults.string(forKey: "HistoryRetention") == "never")
            precondition(defaults.domains["release"]?["LearnFromCorrections"] as? Bool == false)
            return true
        }

        controller.beginOnboardingSetup()
        precondition(controller.modelSetup == .idle)
        controller.launch()
        controller.retryModelPreparation()
        precondition(preparations == 2 && loaded == 0 && modelStarts == 0 && controller.modelSetup == .failed)
        precondition(!controller.storageReady)
        let remainingObstruction = try Data(contentsOf: parent)
        precondition(remainingObstruction == blockingContents)

        // The filesystem is writable again, but no write should be enabled until Retry resolves storage.
        try manager.removeItem(at: parent)
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        controller.chooseAudioInput(AudioInputDevice(audioObjectID: 17, uid: "fixture", name: "Fixture", transportType: 0))
        controller.clearHistory()
        controller.addWordDictionaryEntry("blocked word")
        controller.setHistoryRetention(.forever)
        controller.saveDictation(entry)
        controller.saveRecording([0.25], id: entry.id)
        controller.retryHistoryCleanup()
        controller.retryDictionaryCleanup()
        controller.loadHistory(defaults: defaults)
        precondition(controller.historyEntry(at: 0) == nil && controller.wordDictionary.isEmpty)
        precondition(controller.audioInput.prefersSystemDefaultInput && defaults.domains["release"] == nil)
        precondition(!manager.fileExists(atPath: release.path))

        controller.retryModelPreparation()
        controller.retryModelPreparation()
        for _ in 0..<200 where controller.modelSetup != .ready { try await Task.sleep(for: .milliseconds(10)) }
        precondition(controller.storageReady && controller.modelSetup == .ready)
        precondition(preparations == 3 && loaded == 1 && modelStarts == 1 && controller.historyRetention == .never)
        controller.saveDictation(entry)
        controller.saveRecording([0.25], id: entry.id)
        let reopened = Library(directory: release)
        precondition(reopened.load().isEmpty && reopened.totals().values.first?.dictations == 2)
        precondition(!manager.fileExists(atPath: reopened.recordingsDirectory.path))
        precondition(original.entry(id: entry.id) != nil && manager.fileExists(atPath: original.recordingsDirectory.path))
        print("PASS actual launch gate before preparation, failure, blocked writes and successful retry with privacy choices")
        try await checkNeverPersistence(in: root, entry: entry)
        try await checkPasteLastRevocation()
        try await checkRecognitionRecovery(in: root)
        try await checkClipboardShutdown(in: root)
        try checkRecoveryRetention(in: root)
        try await checkDictationQuit(in: root)
        try await checkBufferedDictationAudio(in: root)
        try await checkTrialRecoveryFocus(in: root)
        try await checkClipboardDelivery()
    }

    @MainActor private static func checkRecoveryRetention(in root: URL) throws {
        let files = FileManager.default
        let now = Date()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for permissions in [0o000, 0o600] {
            let directory = root.appendingPathComponent("recording-scan-\(permissions)")
            let library = Library(directory: directory)
            let defaults = CheckDefaults()
            let service = TextInsertionService(pasteboard: board)
            func open() -> AppController {
                let controller = AppController(libraryDirectory: directory, isRender: true,
                    insertionService: service, defaults: defaults, historyClock: { now })
                controller.loadHistory(defaults: defaults)
                return controller
            }
            let initial = open()
            precondition(library.keepRecognitionRecording([0.25], id: UUID(), at: now - 50 * 86_400))
            let source = library.recognitionRecordingURL(library.recognitionRecordings().first!)!
            let unrelated = library.recordingsDirectory.appendingPathComponent("unrelated.wav")
            try Data([42]).write(to: unrelated)
            let path = library.recordingsDirectory.path
            defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }
            try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
            if permissions == 0o600 {
                let directory = opendir(path)
                precondition(directory != nil)
                closedir(directory!)
                var info = stat()
                precondition(lstat(source.path, &info) == -1 && errno == EACCES)
            } else {
                precondition((try? files.contentsOfDirectory(atPath: path)) == nil)
            }
            initial.setHistoryRetention(.oneMonth)
            precondition(initial.historyRetryMessage != nil && initial.recognitionRecordings.isEmpty)
            initial.setHistoryRetention(.forever)
            precondition(initial.historyRetention == .oneMonth)
            let reopened = open()
            reopened.setHistoryRetention(.forever)
            precondition(reopened.historyRetention == .oneMonth && reopened.historyRetryMessage != nil)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
            reopened.setHistoryRetention(.forever)
            precondition(reopened.historyRetention == .forever && reopened.historyRetryMessage == nil)
            precondition(!files.fileExists(atPath: source.path) && reopened.recognitionRecordings.isEmpty)
            let contents = try Data(contentsOf: unrelated)
            precondition(contents == Data([42]))
        }
        print("PASS enumeration and metadata errors hold strict recovery retention across reopen; unrelated WAV preserved")
    }

    @MainActor private static func checkDictationQuit(in root: URL) async throws {
        for point in ["recording", "inference", "prepost", "posted"] {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.clearContents()
            precondition(board.setString("Earlier copy", forType: .string))
            let service = TextInsertionService(pasteboard: board)
            let directory = root.appendingPathComponent("real-quit-" + point)
            let defaults = CheckDefaults()
            let controller = AppController(libraryDirectory: directory, isRender: true, insertionService: service, defaults: defaults)
            controller.loadHistory(defaults: defaults)
            controller.onboarding.setCompleteForFixture(true)
            controller.permissions.setFixture(microphone: .authorized, accessibility: true)
            controller.modelSetup = .ready
            controller.phase = .ready
            var inferenceStarted = false
            controller.trialSpeechFixture = {
                inferenceStarted = true
                if point == "inference" { try await Task.sleep(for: .seconds(10)) }
                return "Synthetic missed dictation."
            }
            var posts = 0
            var quit: Task<Void, Never>?
            func beginQuit() {
                guard quit == nil else { return }
                controller.beginShutdown()
                quit = Task { await controller.shutdownTranscriptionEngineAndWait() }
            }
            try await service.withOffscreenPaste(.emptyMiss, mayWriteClipboard: {
                if point == "prepost" { beginQuit() }
                return true
            }, onPost: {
                posts += 1
                beginQuit()
            }) {
                await controller.startRecording()
                for _ in 0..<200 where controller.phase != .recording { try await Task.sleep(for: .milliseconds(5)) }
                precondition(controller.phase == .recording)
                if point == "recording" { beginQuit() }
                else {
                    controller.stopRecording()
                    if point == "inference" {
                        for _ in 0..<200 where !inferenceStarted { try await Task.sleep(for: .milliseconds(5)) }
                        precondition(inferenceStarted)
                        beginQuit()
                    }
                }
                for _ in 0..<200 where quit == nil { try await Task.sleep(for: .milliseconds(5)) }
                precondition(quit != nil)
                await quit?.value
            }
            let history = Library(directory: directory).load()
            precondition(posts == (point == "posted" ? 1 : 0))
            precondition(history.map(\.outcome) == (point == "posted" ? [.notLanded] : []))
            precondition(board.string(forType: .string) == "Earlier copy")
        }
        print("PASS genuine dictation verifies a posted miss on quit; recording, inference and pre-post cancel")
    }

    @MainActor private static func checkBufferedDictationAudio(in root: URL) async throws {
        let defaults = CheckDefaults()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let service = TextInsertionService(pasteboard: board)
        let directory = root.appendingPathComponent("buffered-audio")
        let controller = AppController(libraryDirectory: directory, isRender: true, insertionService: service, defaults: defaults)
        controller.loadHistory(defaults: defaults)
        controller.onboarding.setCompleteForFixture(true)
        controller.permissions.setFixture(microphone: .authorized, accessibility: true)
        let db = directory.appendingPathComponent("history.sqlite3")
        let moved = directory.appendingPathComponent("db-for-retry")
        let files = FileManager.default
        try files.moveItem(at: db, to: moved)
        try files.createDirectory(at: db, withIntermediateDirectories: false)
        await service.withOffscreenPaste(.changedCount, onPost: {}) {
            await controller.runRecorderInsertionFixture(text: "Synthetic buffered dictation.")
        }
        precondition(controller.historyCount == 0 && controller.historyRetryMessage != nil)
        try files.removeItem(at: db)
        try files.moveItem(at: moved, to: db)
        controller.retryHistoryCleanup()
        let library = Library(directory: directory)
        let row = library.load().first!
        let wav = try Data(contentsOf: library.recordingsDirectory.appendingPathComponent("\(row.id.uuidString).wav"))
        precondition(row.text == "Synthetic buffered dictation." && wav.starts(with: "RIFF".utf8) && wav.count > 44)
        precondition(library.count == 1 && library.totals().values.first?.dictations == 1)
        await controller.shutdownTranscriptionEngineAndWait()
        print("PASS ordinary buffered transcript and playable WAV survive a temporary database obstruction")
    }

    @MainActor private static func checkTrialRecoveryFocus(in root: URL) async throws {
        enum RecognitionFailure: Error { case synthetic }
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        precondition(board.setString("Earlier copy", forType: .string))
        let initialCount = board.changeCount
        let directory = root.appendingPathComponent("trial-recovery-focus")
        let defaults = CheckDefaults()
        let service = TextInsertionService(pasteboard: board)
        let controller = AppController(libraryDirectory: directory, isRender: true, insertionService: service, defaults: defaults)
        controller.loadHistory(defaults: defaults)
        controller.permissions.setFixture(microphone: .authorized, accessibility: true)
        controller.modelSetup = .ready
        let window = TrialFixtureWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 480),
                                        styleMask: [.titled], backing: .buffered, defer: true)
        let editor = NSTextView()
        window.contentView = editor
        controller.onboarding.editor = editor
        precondition(window.makeFirstResponder(editor))
        await controller.runRecorderRecognitionFixture(samples: Array(repeating: 0.25, count: 16_000)) { _ in
            throw RecognitionFailure.synthetic
        }
        controller.dismissRecorderNotice()
        let recovery = controller.recognitionRecordings.first!
        controller.retryRecognitionFixture = { _ in
            precondition(window.makeFirstResponder(nil))
            return "Recovered trial words."
        }
        controller.retryRecognition(recovery)
        await controller.waitForRecognitionRetryFixture()
        precondition(controller.recognitionRecordings == [recovery] && controller.canRetryRecognition)
        precondition(controller.recognitionRecoveryMessage?.contains("Try again") == true && !controller.onboarding.trialSucceeded)
        precondition(controller.historyCount == 0 && controller.dailyTotals.isEmpty && editor.string.isEmpty)

        let files = FileManager.default
        let canonical = Library(directory: directory).recordingsDirectory.appendingPathComponent("\(recovery.id.uuidString).wav")
        try files.createDirectory(at: canonical, withIntermediateDirectories: false)
        controller.retryRecognitionFixture = { _ in "Recovered trial words." }
        controller.retryRecognition(recovery)
        await controller.waitForRecognitionRetryFixture()
        precondition(controller.recognitionRecordings == [recovery] && editor.string == "Recovered trial words.")
        precondition(controller.historyCount == 0 && controller.dailyTotals.isEmpty && !controller.onboarding.trialSucceeded)
        try files.removeItem(at: canonical)
        controller.retryRecognitionFixture = { _ in preconditionFailure("Already delivered") }
        controller.retryRecognition(recovery)
        await controller.waitForRecognitionRetryFixture()
        precondition(controller.recognitionRecordings.isEmpty && editor.string == "Recovered trial words.")
        precondition(controller.historyCount == 1 && controller.dailyTotals.values.first?.dictations == 1)
        precondition(controller.onboarding.trialSucceeded && board.changeCount == initialCount)
        print("PASS setup retains a visible Retry after focus loss and can retry a failed save without pasting or counting twice")
    }

    @MainActor private static func checkClipboardDelivery() async throws {
        for scenario in ["overlap", "new copy", "revoked", "focus", "cancelled", "write fails", "copy fails"] {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.clearContents()
            precondition(board.setString("Earlier copy", forType: .string))
            var restores = true
            var eligible = true
            var posts = 0
            let service = TextInsertionService(pasteboard: board, restoreClipboardEnabled: { restores })
            var delayedRead: Task<String?, Never>?
            let first: TextInsertionService.OffscreenPasteCase = scenario.hasSuffix("fails") ? .changedCount : .ambiguous
            try await service.withOffscreenPaste(first, onPost: {
                posts += 1
                if scenario == "overlap" {
                    delayedRead = Task {
                        try? await Task.sleep(for: .milliseconds(550))
                        return board.string(forType: .string)
                    }
                }
            }) {
                _ = try await service.insert("First payload.", dictionary: [])
            }
            let second: TextInsertionService.OffscreenPasteCase = scenario.hasSuffix("fails") ? .writeFails
                : scenario == "focus" ? .focusChanged : .changedCount
            try await service.withOffscreenPaste(second, mayWriteClipboard: { eligible }, onPost: { posts += 1 }) {
                if scenario == "copy fails" {
                    precondition(!service.copyRecovery("Failed explicit copy."))
                } else {
                    if scenario == "write fails" { restores = false }
                    let next = Task { try await service.insert("Second payload.", dictionary: []) }
                    if ["new copy", "revoked", "cancelled"].contains(scenario) {
                        try await Task.sleep(for: .milliseconds(30))
                        precondition(board.string(forType: .string) == "First payload.")
                        switch scenario {
                        case "new copy":
                            board.clearContents()
                            precondition(board.setString("Independent copy", forType: .string))
                        case "revoked": eligible = false
                        default: next.cancel()
                        }
                    }
                    do {
                        _ = try await next.value
                        precondition(scenario == "overlap")
                    } catch {
                        precondition(scenario != "overlap")
                    }
                }
                service.beginShutdown()
                await service.settleClipboardForShutdown()
            }
            if let delayedRead {
                let firstRead = await delayedRead.value
                precondition(firstRead == "First payload.")
            }
            precondition(posts == (scenario == "overlap" ? 2 : 1), scenario)
            precondition(board.string(forType: .string) == (scenario == "new copy" ? "Independent copy" : "Earlier copy"), scenario)
        }
        print("PASS a 550 ms consumer reads the first payload; a second paste revalidates ownership, focus, authorization and cancellation")
        print("PASS failed restore-off paste and failed explicit copy retain the original clipboard snapshot")
    }

    @MainActor private static func checkNeverPersistence(in root: URL, entry: TranscriptEntry) async throws {
        let files = FileManager.default
        for mode in ["recovered marker", "preferences only", "neither write"] {
            let directory = root.appendingPathComponent(mode)
            let marker = directory.appendingPathComponent(Library.privacyErasureFileName)
            let original = Library(directory: directory)
            original.append(entry)
            original.keepRecording([0.25], id: entry.id)
            let defaults = CheckDefaults()
            defaults.domains = ["release": ["HistoryRetention": "forever"]]
            precondition(defaults.synchronize())
            defaults.acceptsSynchronization = mode == "preferences only"
            let controller = AppController(libraryDirectory: directory, isRender: true, defaults: defaults)
            if mode == "recovered marker" {
                original.requestPrivacyErasure()
                try Data("malformed synthetic JSONL".utf8).write(to: directory.appendingPathComponent("history.jsonl"))
                defaults.beforeSynchronizing = { precondition(files.fileExists(atPath: marker.path)) }
                controller.loadHistory(defaults: defaults, migrateInBackground: true)
                for _ in 0..<200 where controller.historyPreparing { try await Task.sleep(for: .milliseconds(10)) }
                precondition(!controller.historyPreparing && files.fileExists(atPath: marker.path))
                precondition(controller.historyRetryMessage?.contains("will stay hidden") == true)
            } else {
                controller.loadHistory(defaults: defaults)
                try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
                defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
                controller.setHistoryRetention(.never)
                precondition(!files.fileExists(atPath: marker.path))
                if mode == "neither write" {
                    precondition(controller.historyRetryMessage?.contains("Retry before quitting") == true)
                }
            }
            precondition(controller.historyRetention == .never && controller.historyEntry(at: 0) == nil)

            // Simulate a crash by discarding staged defaults; only the synchronized preference and marker survive.
            let restartedDefaults = CheckDefaults()
            restartedDefaults.domains = defaults.synchronizedDomains
            if mode == "recovered marker" {
                restartedDefaults.beforeSynchronizing = { precondition(files.fileExists(atPath: marker.path)) }
            }
            let restarted = AppController(libraryDirectory: directory, isRender: true, defaults: restartedDefaults)
            restarted.loadHistory(defaults: restartedDefaults)
            if mode == "neither write" {
                precondition(restarted.historyRetention == .forever && restarted.historyEntry(at: 0) == entry)
                defaults.acceptsSynchronization = true
                controller.retryHistoryCleanup()
                precondition(controller.historyRetryMessage == nil && controller.historyEntry(at: 0) == nil)
            } else {
                precondition(restarted.historyRetention == .never && restarted.historyEntry(at: 0) == nil)
                restarted.saveDictation(entry)
                precondition(restarted.historyEntry(at: 0) == nil && restarted.historyRetryMessage == nil)
            }
            let durable = mode == "neither write" ? defaults.synchronizedDomains : restartedDefaults.domains
            precondition(durable["release"]?["HistoryRetention"] as? String == "never")
            precondition(!files.fileExists(atPath: marker.path) && !files.fileExists(atPath: original.recordingsDirectory.path))
        }
        print("PASS Never across preference and marker failure windows, background launch, restart and Retry")
    }

    @MainActor private static func checkPasteLastRevocation() async throws {
        for scenario: TextInsertionService.OffscreenPasteCase in [.emptyMiss, .postClipboardRace] {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.clearContents()
            precondition(board.setString("Original scratch copy", forType: .string))
            let service = TextInsertionService(pasteboard: board)
            var eligible = true
            try await service.withOffscreenPaste(scenario, mayWriteClipboard: { eligible }, onPost: { eligible = false }) {
                let result = try await service.insert("Synthetic expired transcript", dictionary: [])
                precondition(result.landing == .notLanded && result.copiedOriginalAt == nil)
            }
            try await service.waitForClipboardRestore()
            precondition(board.string(forType: .string) == (scenario == .emptyMiss ? "Original scratch copy" : "New copy."))
        }
        print("PASS revoked Paste Last restores its old clipboard or leaves a newer copy untouched")
    }

    @MainActor private static func checkRecognitionRecovery(in root: URL) async throws {
        enum Failed: Error { case recognition }
        let files = FileManager.default
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let service = TextInsertionService(pasteboard: board)
        let samples = (0..<16_000).map { Float(0.25 * sin(Double($0) * 0.17)) }
        let retained = root.appendingPathComponent("recording-recovery")
        let defaults = CheckDefaults()
        let controller = AppController(libraryDirectory: retained, isRender: true, insertionService: service, defaults: defaults)
        controller.loadHistory(defaults: defaults)
        await controller.runRecorderRecognitionFixture(samples: samples) { _ in throw Failed.recognition }
        precondition(controller.phase == .error(.recognitionFailed(saved: true)))
        precondition(controller.historyCount == 0 && controller.dailyTotals.isEmpty)

        let restarted = AppController(libraryDirectory: retained, isRender: true, insertionService: service, defaults: defaults)
        restarted.onboarding.setCompleteForFixture(true)
        restarted.loadHistory(defaults: defaults)
        let recovery = restarted.recognitionRecordings.first!
        precondition(restarted.recognitionRecordings.count == 1 && restarted.historyCount == 0)
        let previousCopy = board.clearContents()
        precondition(board.setString("Synthetic copy", forType: .string))
        restarted.retryRecognitionFixture = { _ in "*silence*" }
        restarted.retryRecognition(recovery)
        await restarted.waitForRecognitionRetryFixture()
        precondition(restarted.recognitionRecordings == [recovery] && restarted.dailyTotals.isEmpty)
        precondition(restarted.recognitionRecoveryMessage == "No speech detected. The recording is still saved.")
        restarted.retryRecognitionFixture = { _ in
            restarted.cancelRecognitionRetry()
            return "Cancelled result."
        }
        restarted.retryRecognition(recovery)
        await restarted.waitForRecognitionRetryFixture()
        precondition(restarted.recognitionRecordings == [recovery] && restarted.historyCount == 0)
        restarted.retryRecognitionFixture = { recovered in
            precondition(recovered.count == samples.count)
            precondition(zip(recovered, samples).allSatisfy { abs($0 - $1) <= 1.0 / 32_768 })
            return "Recovered words."
        }
        let db = retained.appendingPathComponent("history.sqlite3")
        let moved = retained.appendingPathComponent("db-for-retry")
        try files.moveItem(at: db, to: moved)
        try files.createDirectory(at: db, withIntermediateDirectories: false)
        restarted.retryRecognition(recovery)
        await restarted.waitForRecognitionRetryFixture()
        precondition(restarted.recognitionRecordings == [recovery] && restarted.recognitionRecoveryMessage != nil)
        precondition(restarted.historyCount == 0 && restarted.dailyTotals.isEmpty)
        try files.removeItem(at: db)
        try files.moveItem(at: moved, to: db)
        let destination = Library(directory: retained).recordingsDirectory.appendingPathComponent("\(recovery.id.uuidString).wav")
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
        restarted.retryRecognition(recovery)
        await restarted.waitForRecognitionRetryFixture()
        precondition(restarted.recognitionRecordings == [recovery] && restarted.historyCount == 0 && restarted.dailyTotals.isEmpty)
        try files.removeItem(at: destination)
        restarted.retryRecognition(recovery)
        restarted.retryRecognition(recovery)
        await restarted.waitForRecognitionRetryFixture()
        let reopened = Library(directory: retained)
        precondition(reopened.load().first?.text == "Recovered words." && reopened.count == 1)
        precondition(reopened.entry(id: recovery.id)?.outcome == .notSent)
        precondition(reopened.recognitionRecordings().isEmpty && files.fileExists(atPath: destination.path))
        precondition(reopened.totals().values.first == .init(words: 2, seconds: 1, dictations: 1))
        precondition(board.changeCount == previousCopy && board.string(forType: .string) == "Synthetic copy")

        for name in ["never", "flipped", "started-never", "cancelled", "empty", "silence", "no speech", "write failure"] {
            let directory = root.appendingPathComponent("recognition-" + name)
            let preferences = CheckDefaults()
            let controller = AppController(libraryDirectory: directory, isRender: true, insertionService: service, defaults: preferences)
            if ["never", "started-never"].contains(name) { preferences.set("never", forKey: "HistoryRetention") }
            controller.loadHistory(defaults: preferences)
            let recordings = Library(directory: directory).recordingsDirectory
            if name == "write failure" { try Data([12]).write(to: recordings) }
            let audio = name == "empty" ? [] : name == "silence" ? samples.map { _ in Float.zero } : samples
            await Task { @MainActor in
                await controller.runRecorderRecognitionFixture(samples: audio) { _ in
                    precondition(name != "empty" && name != "silence")
                    if name == "no speech" { return "*silence*" }
                    if name == "cancelled" { withUnsafeCurrentTask { $0?.cancel() } }
                    if name == "flipped" { controller.setHistoryRetention(.never) }
                    if ["flipped", "started-never"].contains(name) { controller.setHistoryRetention(.forever) }
                    throw Failed.recognition
                }
            }.value
            precondition(controller.recognitionRecordings.isEmpty && controller.historyCount == 0 && controller.dailyTotals.isEmpty, name)
            switch name {
            case "no speech", "empty", "silence":
                precondition(controller.phase == .error(.noSpeechDetected), name)
            case "cancelled":
                precondition(!controller.phase.dismissesRecorderNotice)
            case "write failure":
                precondition(controller.phase == .error(.generic("Couldn’t transcribe or save the recording.")))
            default:
                precondition(controller.phase == .error(.recognitionFailed(saved: false)), name)
            }
            if name == "write failure" { precondition((try? Data(contentsOf: recordings)) == Data([12])) }
            else { precondition(!files.fileExists(atPath: recordings.path), name) }
        }

        await restarted.runRecorderRecognitionFixture(samples: samples) { _ in throw Failed.recognition }
        let toDelete = restarted.recognitionRecordings.first!
        restarted.deleteRecognitionRecording(toDelete)
        precondition(restarted.recognitionRecordings.isEmpty && reopened.recognitionRecordingURL(toDelete) == nil)
        await restarted.runRecorderRecognitionFixture(samples: samples) { _ in throw Failed.recognition }
        let beforePrivacyChange = restarted.recognitionRecordings.first!
        restarted.retryRecognitionFixture = { _ in
            restarted.setHistoryRetention(.never)
            restarted.setHistoryRetention(.forever)
            return "Discard this result."
        }
        restarted.retryRecognition(beforePrivacyChange)
        await restarted.waitForRecognitionRetryFixture()
        precondition(restarted.recognitionRecordings.isEmpty && restarted.historyCount == 0)
        precondition(!files.fileExists(atPath: reopened.recordingsDirectory.path))
        precondition(restarted.dailyTotals.values.first?.dictations == 1)

        let migrating = root.appendingPathComponent("recognition-during-migration")
        try files.createDirectory(at: migrating, withIntermediateDirectories: true)
        try Data().write(to: migrating.appendingPathComponent("history.jsonl"))
        let pending = AppController(libraryDirectory: migrating, isRender: true, insertionService: service, defaults: defaults)
        let (mayFinish, finish) = AsyncStream<Void>.makeStream()
        pending.beforeHistoryMigrationCommit = { var events = mayFinish.makeAsyncIterator(); _ = await events.next() }
        pending.loadHistory(defaults: defaults, migrateInBackground: true)
        precondition(pending.historyPreparing)
        await pending.runRecorderRecognitionFixture(samples: samples) { _ in throw Failed.recognition }
        precondition(pending.phase == .error(.recognitionFailed(saved: true)))
        precondition(Library(directory: migrating).recognitionRecordings().count == 1)
        finish.finish()
        for _ in 0..<200 where pending.historyPreparing { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!pending.historyPreparing && pending.recognitionRecordings.count == 1 && pending.historyCount == 0)
        print("PASS recognition recovery after reopen, PCM retry, failed storage retry, counts, no paste, cancellation, silence and Never")
    }

    @MainActor private static func checkClipboardShutdown(in root: URL) async throws {
        let binary = NSPasteboard.PasteboardType("com.whispermax.synthetic-bytes")
        for name in ["immediate", "external", "external during wait", "explicit", "off", "preference changed",
                     "overlap", "overlap external", "prepost",
                     "verifying", "verifying miss", "restore write failed"] {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let first = NSPasteboardItem(), second = NSPasteboardItem()
            precondition(first.setString("Earlier copy", forType: .string))
            precondition(second.setData(Data([4, 5, 6]), forType: binary))
            board.clearContents()
            precondition(board.writeObjects([first, second]))
            var preference = name != "off"
            let service = TextInsertionService(pasteboard: board, restoreClipboardEnabled: { preference })
            let controller = AppController(libraryDirectory: root, isRender: true, insertionService: service, defaults: CheckDefaults())
            var posts: [ContinuousClock.Instant] = []
            var quit: Task<Void, Never>?
            let scenario: TextInsertionService.OffscreenPasteCase = name == "verifying miss" ? .emptyMiss : .changedCount
            try await service.withOffscreenPaste(scenario, failFirstRestore: name == "restore write failed", onPost: {
                posts.append(.now)
                if name.hasPrefix("verifying") {
                    controller.beginShutdown()
                    quit = Task { await controller.shutdownTranscriptionEngineAndWait() }
                }
            }) {
                _ = try await service.insert("First dictated text.", dictionary: [])
                func externalCopy() {
                    board.clearContents()
                    precondition(board.setString("New independent copy", forType: .string))
                }
                if name == "overlap external" { externalCopy() }
                if name.hasPrefix("overlap") { _ = try await service.insert("Second dictated text.", dictionary: []) }
                if name == "prepost" {
                    // Quit while a second insert waits to dispatch. Keep the first payload until its restore.
                    let queued = Task { try await service.insert("Must not post.", dictionary: []) }
                    await Task.yield()
                    controller.beginShutdown()
                    precondition(board.string(forType: .string) == "First dictated text.")
                    await controller.shutdownTranscriptionEngineAndWait()
                    do { _ = try await queued.value; preconditionFailure("Insertion accepted during quit") }
                    catch is CancellationError {}
                    return
                }
                var newerCopy: Task<Void, Never>?
                switch name {
                case "external": externalCopy()
                case "external during wait":
                    newerCopy = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(30))
                        externalCopy()
                    }
                case "explicit":
                    precondition(service.copyRecovery("Explicit copy"))
                case "preference changed":
                    preference = false
                default: break
                }
                if let quit { await quit.value }
                else { await controller.shutdownTranscriptionEngineAndWait() }
                await newerCopy?.value
            }
            precondition(posts.count == (name.hasPrefix("overlap") ? 2 : 1), name)
            let expected = name.contains("external") ? "New independent copy" :
                ["explicit": "Explicit copy", "off": "First dictated text."][name]
            if let expected { precondition(board.string(forType: .string) == expected, name) }
            else {
                precondition(posts.last!.duration(to: .now) >= .seconds(1), name)
                precondition(board.pasteboardItems?.count == 2 && board.string(forType: .string) == "Earlier copy"
                    && board.pasteboardItems?[1].data(forType: binary) == Data([4, 5, 6]), name)
            }
            do {
                _ = try await service.insert("Late request", dictionary: [])
                preconditionFailure("Insert accepted after quit")
            } catch is CancellationError {}
        }
        print("PASS normal quit with private multipart pasteboards: delivery grace, ownership, explicit copies, preference, overlap, verification and retry")
    }
}
