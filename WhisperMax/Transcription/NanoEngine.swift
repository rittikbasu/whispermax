import CohereMetal
import Dispatch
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

    init(modelURL: URL) { self.modelURL = modelURL }

    func prepare() throws {
        guard engine == nil else { return }
        try Task.checkCancellation()
        let loaded = try CohereMetal.Engine(folder: modelURL)
        try Task.checkCancellation()
        _ = try loaded.transcribe(Self.silence)
        try Task.checkCancellation()
        engine = loaded
    }

    nonisolated func warmUp() async { await wakeup.submit() }

    func transcribe(samples: [Float]) throws -> String {
        try Task.checkCancellation()
        guard let engine else { throw Failure.notPrepared }
        guard !samples.isEmpty else { return "" }
        let audio = samples.count < Self.silence.count
            ? samples + Self.silence.prefix(Self.silence.count - samples.count)
            : samples
        let text = try engine.transcribe(audio).text
        // In-flight Metal work can't be interrupted. A cancelled dictation must discard the result.
        try Task.checkCancellation()
        return text
    }

    func shutdown() { engine = nil }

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
