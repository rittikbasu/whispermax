import CohereMetal
import Dispatch
import Engine
import Foundation
import Metal

actor NanoEngine {
    enum Failure: Error { case notPrepared }

    // Metal waits synchronously for inference. Keep that work off the main actor and the cooperative pool.
    private let queue = DispatchSerialQueue(label: "com.whispermax.nano.inference", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let modelURL: URL
    private let wakeup = GPUWakeup()
    private var engine: CohereMetal.Engine?
    private var tokenizer: NameBoostTokenizer?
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

    nonisolated func warmUp() async { await wakeup.submit() }

    func prepareNameBoost(terms: [String]) {
        guard !Task.isCancelled, let tokenizer else { return }
        // Names are short. A pasted paragraph would take seconds to encode on the inference queue, so it isn't boosted.
        let terms = terms.filter { $0.count <= 48 }
        if let boost, terms.elementsEqual(boost.terms, by: { $0.utf8.elementsEqual($1.utf8) }) { return }
        boost = (terms, tokenizer.spellings(for: terms))
    }

    func transcribe(samples: [Float], terms: [String]) throws -> String {
        try Task.checkCancellation()
        guard let engine else { throw Failure.notPrepared }
        guard !samples.isEmpty else { return "" }
        // The edit task usually fills this cache first. Use the request's own terms if it raced an edit.
        prepareNameBoost(terms: terms)
        try Task.checkCancellation()
        let spellings = boost?.spellings ?? []
        let text = try engine.transcribeDictation(samples, nameBoost: spellings)
        // In-flight Metal work can't be interrupted. A cancelled dictation must discard the result.
        try Task.checkCancellation()
        if !spellings.isEmpty,
           let reason = BoostRetryReason.detect(in: text, audioSeconds: Double(samples.count) / 16_000) {
            NSLog("WhisperMax Nano retrying without name boost: %@", reason.rawValue)
            let retry = try engine.transcribeDictation(samples, nameBoost: [])
            try Task.checkCancellation()
            // A pause can look like a cut-off; keep the boosted names unless the retry is clearly better.
            return BoostRetryReason.prefersRetry(reason, boosted: text, retry: retry,
                                                 audioSeconds: Double(samples.count) / 16_000) ? retry : text
        }
        return text
    }

    func shutdown() {
        engine = nil
        tokenizer = nil
        boost = nil
    }

    private static let silence = [Float](repeating: 0, count: 16_000)

    private actor GPUWakeup {
        private var resources: (queue: any MTLCommandQueue, scratch: any MTLBuffer)?

        func submit() {
            guard !Task.isCancelled else { return }
            if resources == nil, let device = MTLCreateSystemDefaultDevice(),
               let queue = device.makeCommandQueue(), let scratch = device.makeBuffer(length: 4096, options: .storageModePrivate) {
                resources = (queue, scratch)
            }
            // Wake the GPU with one small command on a separate queue, without using Nano's decoder buffers.
            guard !Task.isCancelled, let (queue, scratch) = resources, let command = queue.makeCommandBuffer(),
                  let blit = command.makeBlitCommandEncoder() else { return }
            blit.fill(buffer: scratch, range: 0..<scratch.length, value: 0)
            blit.endEncoding()
            if !Task.isCancelled { command.commit() }
        }
    }
}
