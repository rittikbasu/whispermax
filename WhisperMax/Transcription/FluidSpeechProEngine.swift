import CoreML
import FluidAudio
import Foundation

actor FluidSpeechProEngine {
    private enum EngineError: LocalizedError {
        case notPrepared

        var errorDescription: String? {
            "Fluid Speech Pro is not ready to transcribe."
        }
    }

    private let modelURL: URL
    private var manager: AsrManager?
    private var lastInferenceFinished = ContinuousClock.now
    private var warmUp: Task<Void, Never>?

    init(modelURL: URL) {
        self.modelURL = modelURL
    }

    func prepare() async throws {
        guard manager == nil else { return }
        try Task.checkCancellation()

        let version = AsrModelVersion.fluidParakeetPro
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine

        let models = try await AsrModels.loadLocalOnly(
            from: modelURL,
            version: version,
            configuration: configuration
        )
        try Task.checkCancellation()

        let asrManager = AsrManager(
            config: ASRConfig(
                tdtConfig: TdtConfig(blankId: version.blankId),
                encoderHiddenSize: version.encoderHiddenSize
            )
        )
        try await asrManager.initialize(models: models)
        try Task.checkCancellation()
        _ = try await asrManager.transcribe(Self.warmUpSamples, source: .microphone)
        lastInferenceFinished = .now
        try Task.checkCancellation()
        manager = asrManager
    }

    func warmUpIfIdle() {
        guard let manager, ContinuousClock.now - lastInferenceFinished > .seconds(30) else { return }
        lastInferenceFinished = .now
        warmUp = Task { _ = try? await manager.transcribe(Self.warmUpSamples, source: .microphone) }
    }

    func transcribe(samples: [Float]) async throws -> (text: String, inferenceDuration: TimeInterval) {
        await warmUp?.value // Both use the same decoder state.
        try Task.checkCancellation()
        guard let manager else { throw EngineError.notPrepared }

        let paddedSamples = samples.count < 16_000
            ? samples + Array(repeating: 0, count: 16_000 - samples.count)
            : samples
        let startedAt = DispatchTime.now().uptimeNanoseconds
        defer { lastInferenceFinished = .now }
        let result = try await manager.transcribe(paddedSamples, source: .microphone)
        try Task.checkCancellation()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000_000
        return (text: result.text, inferenceDuration: elapsed)
    }

    func shutdown() async {
        manager = nil
    }

    private static let warmUpSamples: [Float] = {
        let sampleRate = 16_000.0
        let sampleCount = Int(sampleRate)
        return (0..<sampleCount).map { index in
            let time = Double(index) / sampleRate
            let fundamental = sin(2 * .pi * 180 * time)
            let harmonic = sin(2 * .pi * 360 * time) * 0.35
            return Float((fundamental + harmonic) * 0.08)
        }
    }()
}
