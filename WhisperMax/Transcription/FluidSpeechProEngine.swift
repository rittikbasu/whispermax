import CoreML
import Engine
import FluidAudio
import Foundation

actor FluidSpeechProEngine {
    private enum EngineError: LocalizedError {
        case notPrepared

        var errorDescription: String? {
            "Fluid Speech Pro is not ready to transcribe."
        }
    }

    struct HintMetrics: Sendable {
        var terms = 0
        var accepted = 0
        var rejected = 0
        var ctcMs = 0 // No completed CTC prediction when zero.
        var timedOut = false
        var failed = false
        var soundAlike = 0
        // Names the hints put in, kept in memory only to notice when the user corrects one.
        var introduced: [String] = []
    }

    struct Transcript: Sendable {
        let recognition: ASRResult
        var hintedText: String?
        var hints: HintMetrics
        var text: String { hintedText ?? recognition.text }
    }

    private struct PreparedHints {
        let spotter: CtcKeywordSpotter
        let rescorer: VocabularyRescorer
    }

    private struct VocabularyModel: Sendable {
        let spotter: CtcKeywordSpotter
        let tokenizer: CtcTokenizer
        let url: URL
    }

    private struct HintOutput {
        var text: String?
        var metrics: HintMetrics
        let finishedAt = ContinuousClock.now
    }

    private let modelURL: URL
    private let hintBudget: Duration
    private var manager: AsrManager?
    private var lastInferenceFinished = ContinuousClock.now
    private var warmUp: Task<Void, Never>?
    // Reuse the warmed Core ML models so a dictation never waits for a fresh load.
    private var vocabularyModel: VocabularyModel?
    private var hintVocabulary: [String] = []
    private var hintPreparation: Task<PreparedHints, Error>?

    init(modelURL: URL, hintBudget: Duration = .milliseconds(150)) {
        self.modelURL = modelURL
        self.hintBudget = hintBudget
    }

    func prepare() async throws {
        guard manager == nil else { return }
        let asrManager = try await loadManager()
        _ = try await asrManager.transcribe(Self.warmUpSamples, source: .microphone)
        try Task.checkCancellation()
        lastInferenceFinished = .now
        manager = asrManager
    }

    private func loadManager() async throws -> AsrManager {
        try Task.checkCancellation()
        let version = AsrModelVersion.fluidParakeetPro
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let models = try await AsrModels.loadLocalOnly(
            from: modelURL, version: version, configuration: configuration
        )
        try Task.checkCancellation()
        let asrManager = AsrManager(
            config: ASRConfig(
                tdtConfig: TdtConfig(blankId: version.blankId, maxTokensPerChunk: 300),
                encoderHiddenSize: version.encoderHiddenSize
            )
        )
        try await asrManager.initialize(models: models)
        try Task.checkCancellation()
        return asrManager
    }

    func warmUpIfIdle() {
        guard let manager, ContinuousClock.now - lastInferenceFinished > .seconds(30) else { return }
        lastInferenceFinished = .now
        warmUp = Task { _ = try? await manager.transcribe(Self.warmUpSamples, source: .microphone) }
    }

    nonisolated func warmVocabularyModel(at url: URL) async throws {
        let models = try await CtcModels.loadDirect(from: url, variant: .ctc110m)
        try Task.checkCancellation()
        let spotter = CtcKeywordSpotter(models: models)
        let tokenizer = try await CtcTokenizer.load(from: url)
        _ = try await spotter.computeLogProbabilities(audioSamples: Self.warmUpSamples)
        try await rememberVocabularyModel(VocabularyModel(spotter: spotter, tokenizer: tokenizer, url: url))
    }

    private func rememberVocabularyModel(_ model: VocabularyModel) throws {
        try Task.checkCancellation()
        vocabularyModel = model
    }

    func prepareHints(vocabulary: [String]) {
        cancelHints()
        hintVocabulary = vocabulary
        guard !Task.isCancelled, !vocabulary.isEmpty, let vocabularyModel else { return }
        hintPreparation = Task.detached(priority: .userInitiated) {
            let terms = vocabulary.compactMap { term -> CustomVocabularyTerm? in
                let ids = vocabularyModel.tokenizer.encode(term.lowercased())
                return ids.isEmpty ? nil : CustomVocabularyTerm(text: term, ctcTokenIds: ids)
            }
            let rescorer = try await VocabularyRescorer.create(
                spotter: vocabularyModel.spotter, vocabulary: CustomVocabularyContext(terms: terms), config: .default,
                ctcModelDirectory: vocabularyModel.url
            )
            try Task.checkCancellation()
            return PreparedHints(spotter: vocabularyModel.spotter, rescorer: rescorer)
        }
    }

    func cancelHints() {
        hintPreparation?.cancel()
        hintPreparation = nil
        hintVocabulary = []
    }

    func transcribe(samples: [Float]) async throws -> Transcript {
        let preparation = hintPreparation
        let vocabulary = hintVocabulary
        let metrics = HintMetrics(terms: vocabulary.count)
        hintPreparation = nil
        hintVocabulary = []

        let paddedSamples = samples.count < 16_000
            ? samples + Array(repeating: 0, count: 16_000 - samples.count)
            : samples
        let (recognition, recognitionInput) = AsyncStream<ASRResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (hintOutput, hintInput) = AsyncStream<HintOutput>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let hintWork = preparation.map { preparation in
            Task.detached(priority: .userInitiated) {
                defer { hintInput.finish() }
                let output = await Self.rescore(preparation, samples: paddedSamples, recognition: recognition, metrics: metrics)
                guard !Task.isCancelled else { return }
                hintInput.yield(output)
            }
        }
        defer {
            recognitionInput.finish()
            hintWork?.cancel()
            preparation?.cancel()
            lastInferenceFinished = .now
        }

        await warmUp?.value // Both use the same decoder state.
        try Task.checkCancellation()
        let recognitionStart = ContinuousClock.now
        let result = try await recognize(paddedSamples)
        // Long dictations already wait seconds for text, so hints may take a tenth of that.
        let deadline = ContinuousClock.now + max(hintBudget, recognitionStart.duration(to: .now) / 10)
        try Task.checkCancellation()
        // Sound-alike names run last, on what the rescorer left, and need no second model.
        func finish(_ hinted: String?, _ metrics: HintMetrics) -> Transcript {
            guard !vocabulary.isEmpty, let timings = result.tokenTimings else {
                return Transcript(recognition: result, hintedText: hinted, hints: metrics)
            }
            let sound = soundAlikeHints(hinted ?? result.text, original: result.text,
                                        tokens: timings.map { ($0.token, $0.confidence) }, terms: vocabulary)
            var metrics = metrics
            metrics.soundAlike = sound.replaced
            let final = sound.replaced > 0 ? sound.text : hinted
            if let final {
                func count(_ term: String, _ text: String) -> Int { text.components(separatedBy: term).count - 1 }
                metrics.introduced = vocabulary.filter { count($0, final) > count($0, result.text) }
            }
            return Transcript(recognition: result, hintedText: final, hints: metrics)
        }
        guard hintWork != nil else { return finish(nil, metrics) }

        recognitionInput.yield(result)
        recognitionInput.finish()
        // Race the stream reader, not the Core ML work. Core ML can finish a
        // prediction after cancellation, and waiting for it would defeat the deadline.
        let output = await withTaskGroup(of: HintOutput?.self) { group in
            group.addTask {
                var iterator = hintOutput.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try? await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        try Task.checkCancellation()
        if let output, output.finishedAt <= deadline {
            return finish(output.text, output.metrics)
        }
        var timeout = metrics
        timeout.timedOut = true
        return finish(nil, timeout)
    }

    private func recognize(_ samples: [Float]) async throws -> ASRResult {
        guard let manager else { throw EngineError.notPrepared }
        do {
            return try await manager.transcribe(samples, source: .microphone)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            await manager.cleanup()
            let replacement = try await loadManager()
            self.manager = replacement
            return try await replacement.transcribe(samples, source: .microphone)
        }
    }

    private static func rescore(
        _ preparation: Task<PreparedHints, Error>, samples: [Float],
        recognition: AsyncStream<ASRResult>, metrics: HintMetrics
    ) async -> HintOutput {
        var metrics = metrics
        do {
            let prepared = try await preparation.value
            try Task.checkCancellation()
            let ctcStart = ContinuousClock.now
            let probabilities = try await prepared.spotter.computeLogProbabilities(audioSamples: samples)
            metrics.ctcMs = Int((ContinuousClock.now - ctcStart) / .milliseconds(1))
            try Task.checkCancellation()
            var iterator = recognition.makeAsyncIterator()
            guard let result = await iterator.next(), let timings = result.tokenTimings, !timings.isEmpty else {
                return HintOutput(metrics: metrics)
            }
            try Task.checkCancellation()
            let output = prepared.rescorer.ctcTokenRescore(
                transcript: result.text, tokenTimings: timings, logProbs: probabilities.logProbs,
                frameDuration: probabilities.frameDuration, cbw: 0, marginSeconds: 0.5, minSimilarity: 0.7
            )
            let edits = output.replacements.compactMap { edit -> DictionaryHintEdit? in
                guard edit.shouldReplace, let replacement = edit.replacementWord else { return nil }
                return DictionaryHintEdit(original: edit.originalWord, replacement: replacement)
            }
            let gated = gateDictionaryHints(original: result.text, rescored: output.text, edits: edits,
                                            tokens: timings.map { ($0.token, $0.confidence) })
            metrics.accepted = gated.accepted
            metrics.rejected = gated.rejected
            return HintOutput(text: gated.accepted > 0 ? gated.text : nil, metrics: metrics)
        } catch {
            metrics.failed = true
            return HintOutput(metrics: metrics)
        }
    }

    func shutdown() async {
        cancelHints()
        warmUp?.cancel()
        await warmUp?.value
        manager = nil
        vocabularyModel = nil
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
