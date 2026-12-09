import Accelerate
import Foundation
import Metal

/// Checks the sequence matrix multiply against the CPU for each tile, and times it with weights streamed from memory
/// (a pool of copies larger than the GPU's caches, as in a real encoder pass). Development only.
public enum GemmProbe {
    public static let tiles = [(64, 32, 4), (32, 32, 4), (32, 64, 4), (64, 64, 4), (128, 64, 4), (16, 32, 4), (32, 16, 4), (16, 64, 4),
                               (32, 32, 2), (64, 32, 2), (16, 32, 2), (32, 128, 4), (64, 128, 4), (128, 32, 4), (64, 64, 8),
                               (128, 64, 8), (128, 128, 8)]

    public static func run(gpu: GPU, M: Int, N: Int, K: Int, epi: Int32 = 5, iterations: Int = 48) throws {
        let paired = epi == 1 || epi == 2
        let rows = paired ? 2 * N : N
        var x = [Float](repeating: 0, count: M * K), w = [Float](repeating: 0, count: rows * K)
        var rng = SystemRandomNumberGenerator()
        for i in x.indices { x[i] = Float.random(in: -1...1, using: &rng) }
        for i in w.indices { w[i] = Float.random(in: -0.05...0.05, using: &rng) }
        let xh = x.map { Float16($0) }, wh = w.map { Float16($0) }
        let bx = gpu.device.makeBuffer(bytes: xh, length: xh.count * 2, options: .storageModeShared)!
        let copies = max(2, 160_000_000 / (wh.count * 2))
        let pool = (0..<copies).map { _ in gpu.device.makeBuffer(bytes: wh, length: wh.count * 2, options: .storageModeShared)! }
        let bb = gpu.buffer(bytes: rows * 4)
        let by = gpu.buffer(bytes: M * N * 4)
        var params = (Int32(M), Int32(N), Int32(K), Float(1))
        let xr = xh.map { Float($0) }, wr = wh.map { Float($0) }
        var ref = [Float](repeating: 0, count: M * N)
        if epi == 5 {
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(M), Int32(N), Int32(K), 1, xr, Int32(K), wr, Int32(K), 0,
                        &ref, Int32(N))
        }
        var line = String(format: "M=%4d N=%4d K=%4d %@:", M, N, K, paired ? "paired" : "")
        var results: [(String, Double)] = []
        for (tm, tn, g) in tiles {
            let pipe = try gpu.pipeline("gemm_\(tm)x\(tn)_\(g)", ints: [0: epi], bools: [1: false])
            func encode(_ enc: MTLComputeCommandEncoder, _ wb: MTLBuffer) {
                enc.setComputePipelineState(pipe)
                enc.setBuffer(bx, offset: 0, index: 0)
                enc.setBuffer(wb, offset: 0, index: 1)
                enc.setBuffer(bb, offset: 0, index: 2)
                enc.setBuffer(by, offset: 0, index: 3)
                enc.setBytes(&params, length: 16, index: 4)
                enc.dispatchThreadgroups(MTLSize(width: (N + tn - 1) / tn, height: (M + tm - 1) / tm, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 32 * g, height: 1, depth: 1))
            }
            if epi == 5 {
                let cb = gpu.queue.makeCommandBuffer()!
                let e = cb.makeComputeCommandEncoder()!
                encode(e, pool[0])
                e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
                let got = UnsafeBufferPointer(start: by.contents().assumingMemoryBound(to: Float.self), count: M * N)
                var maxErr: Float = 0
                for i in 0..<(M * N) { maxErr = max(maxErr, abs(got[i] - ref[i])) }
                if maxErr > 0.05 { line += " [\(tm)x\(tn)/\(g) WRONG \(maxErr)]" }
            }
            var best = Double.infinity
            for _ in 0..<3 {
                let cb = gpu.queue.makeCommandBuffer()!
                let e = cb.makeComputeCommandEncoder()!
                for i in 0..<iterations { encode(e, pool[i % copies]) }
                e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
                best = min(best, (cb.gpuEndTime - cb.gpuStartTime) / Double(iterations))
            }
            results.append(("\(tm)x\(tn)/\(g)", best * 1e6))
        }
        results.sort { $0.1 < $1.1 }
        for (name, us) in results.prefix(4) { line += String(format: " %@ %.1f", name, us) }
        line += String(format: "  (64x32/4: %.1f µs)", results.first { $0.0 == "64x32/4" }!.1)
        print(line)
    }
}

/// Times the int8 matrix-vector kernel on one shape for each rows-per-simdgroup and threadgroup size. Development only.
public enum GemvProbe {
    public static func run(gpu: GPU, N: Int, K: Int, paired: Bool, iterations: Int = 200) throws {
        let rows = paired ? 2 * N : N
        let bw = gpu.buffer(bytes: rows * K)
        let p8 = bw.contents().assumingMemoryBound(to: Int8.self)
        for i in 0..<rows * K { p8[i] = Int8.random(in: -100...100) }
        let bs = gpu.buffer(bytes: rows * 4), bx = gpu.buffer(bytes: K * 2), by = gpu.buffer(bytes: N * 4), st = gpu.buffer(bytes: 32)
        var line = "  \(N)x\(K)\(paired ? " paired" : "")  (\(rows * K / 1024) KiB):"
        for r in [1, 2, 4, 8] {
            for threads in [64, 128, 256] {
                let pipe = try gpu.pipeline("gemv_q8_r\(r)", ints: [0: paired ? 1 : 0], bools: [2: false, 4: false])
                var params = (Int32(N), Int32(K), Float(1), Float(0))
                let perGroup = threads / 32 * r
                func encode(_ e: MTLComputeCommandEncoder) {
                    e.setComputePipelineState(pipe)
                    e.setBuffer(bw, offset: 0, index: 0); e.setBuffer(bx, offset: 0, index: 1); e.setBuffer(bs, offset: 0, index: 2)
                    e.setBuffer(by, offset: 0, index: 3); e.setBytes(&params, length: 16, index: 4); e.setBuffer(st, offset: 0, index: 5)
                    e.setBuffer(bs, offset: 0, index: 6)
                    e.dispatchThreadgroups(MTLSize(width: (N + perGroup - 1) / perGroup, height: 1, depth: 1),
                                           threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
                }
                var best = Double.infinity
                for _ in 0..<3 {
                    let cb = gpu.queue.makeCommandBuffer()!
                    let e = cb.makeComputeCommandEncoder()!
                    for _ in 0..<iterations { encode(e) }
                    e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
                    best = min(best, (cb.gpuEndTime - cb.gpuStartTime) / Double(iterations))
                }
                line += String(format: " r%d/%d %.1fµs", r, threads, best * 1e6)
            }
        }
        print(line)
    }
}
