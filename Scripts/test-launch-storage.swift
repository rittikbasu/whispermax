import Engine
import Foundation
@testable import whispermax_fluid_speech_pro_trial

// Keep both domains fully in memory while exercising the real launch and write paths.
final class CheckDefaults: UserDefaults, @unchecked Sendable {
    var domains: [String: [String: Any]] = [:]
    override func persistentDomain(forName name: String) -> [String: Any]? { domains[name] }
    override func setPersistentDomain(_ domain: [String: Any], forName name: String) { domains[name] = domain }
    override func synchronize() -> Bool { true }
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
    }
}
