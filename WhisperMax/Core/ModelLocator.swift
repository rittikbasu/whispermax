import Foundation

enum ModelLocator {
    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    static let trialSupportDirectory = support.appendingPathComponent("WhisperMax Fluid Speech Pro Trial", isDirectory: true)
#if DEBUG
    static let appSupportDirectory = trialSupportDirectory
#else
    static let appSupportDirectory = support.appendingPathComponent("WhisperMax", isDirectory: true)
#endif

    static let wordDictionaryFileURL = appSupportDirectory.appendingPathComponent("word-dictionary.json")
    static let audioInputPreferenceFileURL = appSupportDirectory.appendingPathComponent("audio-input-preference.json")
    static let insertionPolicyFileURL = appSupportDirectory.appendingPathComponent("insertion-policy.json")
    static let onboardingCompleteFileURL = appSupportDirectory.appendingPathComponent("onboarding-complete")
    static let debugRecordingsDirectory = appSupportDirectory.appendingPathComponent("Recordings", isDirectory: true)
    static let modelsDirectory = appSupportDirectory.appendingPathComponent("Models", isDirectory: true)
    // Model delivery never writes to a hand-installed pack.
    private static let legacyName = "fluid-parakeet-pro-coreml"
    private static let deliveryName = ".fluid-speech-pro-delivery"
    static let fluidSpeechProModelURL = modelsDirectory.appendingPathComponent(legacyName, isDirectory: true)
    static let fluidSpeechProDeliveryDirectory = modelsDirectory.appendingPathComponent(deliveryName, isDirectory: true)

    static let trialModelDirectory = trialSupportDirectory.appendingPathComponent("Models", isDirectory: true)

    struct ModelPreparationFailure: LocalizedError {
        let terminal: Error
        let localFailures: [String]

        var errorDescription: String? { ([terminal.localizedDescription] + localFailures).joined(separator: " | ") }
    }

    @MainActor
    static func prepareModel<Model>(
        release: URL, trial: URL?, isLegacy: (URL) -> Bool,
        verify: (URL) async throws -> URL?, warm: (URL) async throws -> Model,
        downloadAndWarm: (URL) async throws -> Model
    ) async throws -> Model {
        var localFailures: [String] = []
        func attempt(_ source: String, find: () async throws -> URL?) async throws -> Model? {
            try Task.checkCancellation()
            do {
                guard let model = try await find() else { return nil }
                try Task.checkCancellation()
                let result = try await warm(model)
                try Task.checkCancellation()
                return result
            } catch let error as CancellationError {
                throw error
            } catch let error as URLError where error.code == .cancelled {
                throw error
            } catch {
                try Task.checkCancellation()
                localFailures.append("\(source): \(error.localizedDescription)")
                return nil
            }
        }

        for (source, location) in [("Release", release), ("trial", trial)] {
            guard let models = location else { continue }
            let legacy = models.appendingPathComponent(legacyName, isDirectory: true)
            if let model = try await attempt("\(source) legacy model", find: { isLegacy(legacy) ? legacy : nil }) { return model }
            let delivery = models.appendingPathComponent(deliveryName, isDirectory: true)
            if let model = try await attempt("\(source) verified model", find: { try await verify(delivery) }) { return model }
        }

        try Task.checkCancellation()
        do {
            let result = try await downloadAndWarm(release.appendingPathComponent(deliveryName, isDirectory: true))
            try Task.checkCancellation()
            return result
        } catch let error as CancellationError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch {
            try Task.checkCancellation()
            if localFailures.isEmpty { throw error }
            throw ModelPreparationFailure(terminal: error, localFailures: localFailures)
        }
    }

    static func cleanOldCaptureFiles(in cache: URL, now: Date = Date()) {
        let manager = FileManager.default
        let recordings = cache.appendingPathComponent("Recordings", isDirectory: true)
        guard (try? manager.attributesOfItem(atPath: cache.path)[.type] as? FileAttributeType) == .typeDirectory,
              (try? manager.attributesOfItem(atPath: recordings.path)[.type] as? FileAttributeType) == .typeDirectory,
              let files = try? manager.contentsOfDirectory(at: recordings, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "caf" {
            // v0.1.6's capture writer used the exact UUID.caf name. Leave unrelated cache files alone.
            let name = file.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: name)?.uuidString == name,
                  let info = try? manager.attributesOfItem(atPath: file.path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  let modified = info[.modificationDate] as? Date, now.timeIntervalSince(modified) > 86_400,
                  let handle = try? FileHandle(forReadingFrom: file) else { continue }
            let header = try? handle.read(upToCount: 8)
            try? handle.close()
            guard header == Data([0x63, 0x61, 0x66, 0x66, 0, 1, 0, 0]) else { continue }
            try? manager.removeItem(at: file)
        }
    }

    static func prepareDirectories() throws {
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
    }
}
