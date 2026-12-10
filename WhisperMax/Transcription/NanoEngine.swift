import CohereMetal
import Dispatch
import Engine
import Foundation

actor NanoEngine {
    enum Failure: Error { case notPrepared }

    // Metal waits synchronously for inference. Keep that work off the main actor and the cooperative pool.
    private let queue = DispatchSerialQueue(label: "com.whispermax.nano.inference", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let modelURL: URL
    private var engine: CohereMetal.Engine?
    private var tokenizer: NameBoostTokenizer?
    private var lastInferenceEnd: ContinuousClock.Instant?
    private var boost: (terms: [String], spellings: [[Int]])?

    init(modelURL: URL) { self.modelURL = modelURL }

    func prepare(terms: [String]) throws {
        guard engine == nil else { return }
        try Task.checkCancellation()
        let loaded = try CohereMetal.Engine(folder: modelURL)
        let tokenizer = try NameBoostTokenizer(vocabFolder: modelURL, tokenizerFile: modelURL.appendingPathComponent("tokenizer.json"))
        try Task.checkCancellation()
        _ = try loaded.transcribe(Self.silence)
        try Task.checkCancellation()
        self.tokenizer = tokenizer
        prepareNameBoost(terms: terms)
        engine = loaded
    }

    func prepareNameBoost(terms: [String]) {
        guard !Task.isCancelled, let tokenizer else { return }
        // Names are short. A pasted paragraph would take seconds to encode on the inference queue, so it isn't boosted.
        let terms = terms.filter { $0.count <= 48 }
        if let boost, terms.elementsEqual(boost.terms, by: { $0.utf8.elementsEqual($1.utf8) }) { return }
        boost = (terms, tokenizer.spellings(for: terms))
    }

    /// The GPU clocks down within seconds of idle and macOS drops the weights from memory after minutes, which made
    /// transcription several times slower. One silent run while someone speaks brings both back. Not a transcription.
    /// Nil when skipped.
    func warmUp() -> Int? {
        // A run queued behind the recording's end would only delay the real transcription.
        guard !Task.isCancelled, let engine else { return nil }
        let start = ContinuousClock.now
        _ = try? engine.transcribe(Self.silence)
        return Int(start.duration(to: .now) / .milliseconds(1))
    }

    func transcribe(samples: [Float], terms: [String], diagnostics: Diagnostics,
                    id: UUID, source: String, modelWaitMs: Int) throws -> String {
        try Task.checkCancellation()
        guard let engine else { throw Failure.notPrepared }
        guard !samples.isEmpty else { return "" }
        // The edit task usually fills this cache first. Use the request's own terms if it raced an edit.
        prepareNameBoost(terms: terms)
        try Task.checkCancellation()
        let spellings = boost?.spellings ?? []
        let start = ContinuousClock.now
        diagnostics.record("transcriptionStarted", id: id, [
            "source": source, "modelWaitMs": modelWaitMs,
            "msSinceLastTranscription": lastInferenceEnd.map { Int($0.duration(to: start) / .milliseconds(1)) },
        ])
        func infer(_ spellings: [[Int]]) throws -> String {
            defer { lastInferenceEnd = .now }
            return try engine.transcribeDictation(samples, nameBoost: spellings)
        }
        var text = try infer(spellings)
        // In-flight inference can't be interrupted. A cancelled dictation must discard the result.
        try Task.checkCancellation()
        var usedRetry = false
        if !spellings.isEmpty,
           let reason = BoostRetryReason.detect(in: text, audioSeconds: Double(samples.count) / 16_000) {
            diagnostics.record("boostRetry", id: id, ["reason": reason.rawValue])
            let retry = try infer([])
            try Task.checkCancellation()
            // A pause can look like a cut-off; keep the boosted names unless the retry is clearly better.
            usedRetry = BoostRetryReason.prefersRetry(reason, boosted: text, retry: retry,
                                                     audioSeconds: Double(samples.count) / 16_000)
            if usedRetry { text = retry }
        }
        diagnostics.record("transcribed", id: id, [
            "transcriptionMs": Int(start.duration(to: .now) / .milliseconds(1)), "usedRetry": usedRetry,
            "footprintMB": Diagnostics.footprintMB, "systemSwapMB": Diagnostics.systemSwapMB,
        ])
        return text
    }

    func shutdown() {
        engine = nil
        tokenizer = nil
        boost = nil
    }

    private static let silence = [Float](repeating: 0, count: 16_000)
}
