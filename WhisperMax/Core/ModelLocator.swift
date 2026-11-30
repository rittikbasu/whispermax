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
    private static let deliveryName = ".fluid-speech-pro-delivery"

    struct ModelPreparationFailure: LocalizedError {
        let terminal: Error
        let localFailure: String

        var errorDescription: String? { "\(terminal.localizedDescription) | Verified model: \(localFailure)" }
    }

    @MainActor
    static func prepareModel<Model>(
        in models: URL,
        verify: (URL) async throws -> URL?, warm: (URL) async throws -> Model,
        downloadAndWarm: (URL) async throws -> Model
    ) async throws -> Model {
        let delivery = models.appendingPathComponent(deliveryName, isDirectory: true)
        var localFailure: String?
        try Task.checkCancellation()
        do {
            if let model = try await verify(delivery) {
                try Task.checkCancellation()
                let result = try await warm(model)
                try Task.checkCancellation()
                return result
            }
        } catch let error as CancellationError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch {
            localFailure = error.localizedDescription
        }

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
            guard let localFailure else { throw error }
            throw ModelPreparationFailure(terminal: error, localFailure: localFailure)
        }
    }

    static func prepareDirectories() throws {
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
    }
}
