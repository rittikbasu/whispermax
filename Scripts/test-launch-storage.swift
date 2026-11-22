import AppKit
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
}
