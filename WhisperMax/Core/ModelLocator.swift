import Foundation

enum ModelLocator {
    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
#if DEBUG
    static let appSupportDirectory = support.appendingPathComponent("WhisperMax Fluid Speech Pro Trial", isDirectory: true)
#else
    static let appSupportDirectory = support.appendingPathComponent("WhisperMax", isDirectory: true)
#endif

    static let wordDictionaryFileURL = appSupportDirectory.appendingPathComponent("word-dictionary.json")
    static let audioInputPreferenceFileURL = appSupportDirectory.appendingPathComponent("audio-input-preference.json")
    static let onboardingCompleteFileURL = appSupportDirectory.appendingPathComponent("onboarding-complete")
    static let modelsDirectory = appSupportDirectory.appendingPathComponent("Models", isDirectory: true)
    // Model delivery never writes to a hand-installed pack.
    private static let legacyName = "fluid-parakeet-pro-coreml"
    private static let deliveryName = ".fluid-speech-pro-delivery"
    static let fluidSpeechProModelURL = modelsDirectory.appendingPathComponent(legacyName, isDirectory: true)
    static let fluidSpeechProDeliveryDirectory = modelsDirectory.appendingPathComponent(deliveryName, isDirectory: true)

    struct ModelPreparationFailure: LocalizedError {
        let terminal: Error
        let localFailures: [String]

        var errorDescription: String? { ([terminal.localizedDescription] + localFailures).joined(separator: " | ") }
    }

    @MainActor
    static func prepareModel<Model>(
        in models: URL, isLegacy: (URL) -> Bool,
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

        let legacy = models.appendingPathComponent(legacyName, isDirectory: true)
        if let model = try await attempt("Legacy model", find: { isLegacy(legacy) ? legacy : nil }) { return model }
        let delivery = models.appendingPathComponent(deliveryName, isDirectory: true)
        if let model = try await attempt("Verified model", find: { try await verify(delivery) }) { return model }

        try Task.checkCancellation()
        do {
            let result = try await downloadAndWarm(delivery)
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

    static func prepareDirectories() throws {
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
    }
}
