import Foundation

enum ModelLocator {
    static let appSupportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("WhisperMax Fluid Speech Pro Trial", isDirectory: true)
    }()

    static let historyFileURL = appSupportDirectory.appendingPathComponent("history.json")
    static let wordDictionaryFileURL = appSupportDirectory.appendingPathComponent("word-dictionary.json")
    static let audioInputPreferenceFileURL = appSupportDirectory.appendingPathComponent("audio-input-preference.json")
    static let insertionPolicyFileURL = appSupportDirectory.appendingPathComponent("insertion-policy.json")
    static let onboardingCompleteFileURL = appSupportDirectory.appendingPathComponent("onboarding-complete")
    static let debugRecordingsDirectory = appSupportDirectory.appendingPathComponent("DebugRecordings", isDirectory: true)
    static let modelsDirectory = appSupportDirectory.appendingPathComponent("Models", isDirectory: true)
    static let fluidSpeechProModelURL = modelsDirectory.appendingPathComponent("fluid-parakeet-pro-coreml", isDirectory: true)

    static func prepareDirectories() throws {
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
    }

    static var hasInstalledFluidSpeechProModel: Bool {
        FluidSpeechProModelPackage.isValidInstallation(at: fluidSpeechProModelURL)
    }

    static var fluidSpeechProModelInstructions: String {
        "Copy the verified Fluid Speech Pro model folder to:\n\(fluidSpeechProModelURL.path)\n\nThe folder should contain the four .mlmodelc bundles, parakeet_vocab.json, and manifest.json. Then choose Check Again."
    }

    static func bundledVADModelURL(in bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: "ggml-silero-v6.2.0", withExtension: "bin")
    }
}
