import AVFoundation
import CohereMetal
import Foundation

let usage = """
cohere-metal: Cohere Transcribe 2.0 Nano on the Mac's GPU.

  cohere-metal transcribe [--verbatim] [--timing] <audio>...
      Prints the transcript of each file (any format macOS can read: wav, m4a, mp3, flac, ...).
      --verbatim keeps fillers and false starts; the default is clean text.
  cohere-metal eval --manifest m.jsonl --out r.jsonl [--verbatim]
      Transcribes every clip in a manifest ({"id", "wav"} per line) and writes {"id", "hyp", "proc_s"} per line,
      plus r.jsonl.meta.json. Used by bench/librispeech.sh.
  cohere-metal bench <audio> [n]       times n runs of one file (default 20)
  cohere-metal profile <audio>         GPU time per kernel (one compute pass each, so slower than a real run)

Developer probes: gemmbench, gemvbench, stepbench [cfg...], idlebench <audio> [gap s] [n] (see main.swift).
The model is read from ~/.cache/cohere-metal/nano, or $COHERE_METAL_DIR (make it with tools/export.py).
"""

/// Reads any audio file macOS can decode as 16 kHz mono float samples.
func readAudio(_ path: String) throws -> [Float] {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    guard let converter = AVAudioConverter(from: file.processingFormat, to: target) else {
        throw NSError(domain: "audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot convert \(path) to 16 kHz mono"])
    }
    let inCapacity: AVAudioFrameCount = 1 << 16
    let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: inCapacity)!
    var samples: [Float] = []
    samples.reserveCapacity(Int(Double(file.length) * 16000 / file.processingFormat.sampleRate) + 16)
    var finished = false
    while true {
        let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: inCapacity)!
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if finished { outStatus.pointee = .endOfStream; return nil }
            do {
                try file.read(into: input, frameCount: inCapacity)
            } catch {
                finished = true; outStatus.pointee = .endOfStream; return nil
            }
            if input.frameLength == 0 { finished = true; outStatus.pointee = .endOfStream; return nil }
            outStatus.pointee = .haveData
            return input
        }
        if let error { throw error }
        if out.frameLength > 0 { samples.append(contentsOf: UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))) }
        if status == .endOfStream || status == .error { break }
    }
    return samples
}

func option(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func chipName() -> String {
    var size = 0
    sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
    return String(cString: buf)
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(2)
}

let args = Array(CommandLine.arguments.dropFirst())
let mode: Engine.Mode = args.contains("--verbatim") ? .verbatim : .clean
// COHERE_METAL_INT4: decoder roles kept at 4 bits ("all", the default; "none" for an all-int8 decoder; or a comma list
// of Engine.Role names). The encoder always runs in fp16.
let int4: Set<Engine.Role> = {
    let v = ProcessInfo.processInfo.environment["COHERE_METAL_INT4"] ?? "all"
    if v == "all" { return Set(Engine.Role.allCases) }
    return Set(v.split(separator: ",").compactMap { Engine.Role(rawValue: String($0)) })
}()

do {
    switch args.first {
    case "transcribe":
        let files = args.dropFirst().filter { !$0.hasPrefix("--") }
        if files.isEmpty { fail(usage) }
        let engine = try Engine(int4: int4)
        for path in files {
            let audio = try readAudio(path)
            let (text, t) = try engine.transcribe(audio, mode: mode)
            print(files.count > 1 ? "\(path): \(text)" : text)
            if args.contains("--timing") {
                fail0(String(format: "  %.1f s of audio in %.1f ms (encoder GPU %.1f, decoder %.1f; %d tokens)",
                             Double(audio.count) / 16000, t.total * 1000, t.encoder * 1000, t.decoder * 1000, t.tokens))
            }
        }

    case "bench":
        guard args.count > 1 else { fail(usage) }
        let engine = try Engine(int4: int4)
        let audio = try readAudio(args[1])
        let n = args.count > 2 ? Int(args[2]) ?? 20 : 20
        _ = try engine.transcribe(audio)
        var totals: [Double] = []
        var last = Engine.Timing()
        for _ in 0..<n {
            let (_, t) = try engine.transcribe(audio)
            totals.append(t.total)
            last = t
        }
        totals.sort()
        print(String(format: "%.1f s of audio: p50 %.2f ms, min %.2f ms (encoder GPU %.2f, decoder %.2f; %d tokens, %d steps)",
                     Double(audio.count) / 16000, totals[n / 2] * 1000, totals[0] * 1000, last.encoder * 1000,
                     last.decoder * 1000, last.tokens, last.steps))

    case "eval":
        guard let manifest = option("--manifest", in: args), let outPath = option("--out", in: args) else { fail(usage) }
        let t0 = Date()
        let engine = try Engine(int4: int4)
        let loadS = Date().timeIntervalSince(t0)
        print(String(format: "model loaded in %.2f s", loadS))
        let clips = try String(contentsOfFile: manifest, encoding: .utf8).split(separator: "\n").compactMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        if let first = clips.first, let wav = first["wav"] as? String { _ = try? engine.transcribe(try readAudio(wav), mode: mode) }  // warm-up
        FileManager.default.createFile(atPath: outPath, contents: nil)
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        var failed = 0
        var audioS = 0.0, procS = 0.0
        for (n, clip) in clips.enumerated() {
            let id = clip["id"] as? String ?? ""
            var row: [String: Any] = ["id": id]
            do {
                let audio = try readAudio(clip["wav"] as? String ?? "")
                let start = DispatchTime.now().uptimeNanoseconds
                let (text, _) = try engine.transcribe(audio, mode: mode)
                let s = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
                row["hyp"] = text
                row["proc_s"] = s
                row["dur"] = Double(audio.count) / 16000
                audioS += Double(audio.count) / 16000
                procS += s
            } catch {
                failed += 1
                row["error"] = String(describing: error)
            }
            out.write(try JSONSerialization.data(withJSONObject: row))
            out.write("\n".data(using: .utf8)!)
            if (n + 1) % 100 == 0 || n + 1 == clips.count { print("\(n + 1)/\(clips.count) done") }
        }
        try out.close()
        let meta: [String: Any] = [
            "engine": "cohere-metal", "model": engine.model.config.model, "mode": mode.rawValue,
            "int4": int4.count == Engine.Role.allCases.count ? "all" : int4.map(\.rawValue).sorted().joined(separator: ","),
            "load_s": loadS, "clips": clips.count, "failed": failed, "audio_s": audioS, "proc_s": procS,
            "chip": chipName(), "macos": ProcessInfo.processInfo.operatingSystemVersionString,
            "timing": "wall clock around Engine.transcribe on 16 kHz samples in memory (features + GPU + detokenize)",
        ]
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: outPath + ".meta.json"))
        print(String(format: "%.0f s of audio in %.1f s: %.0fx real time", audioS, procS, audioS / max(procS, 1e-9)))

    case "profile":
        guard args.count > 1 else { fail(usage) }
        let engine = try Engine(int4: int4)
        let audio = try readAudio(args[1])
        _ = try engine.transcribe(audio)
        _ = try engine.transcribe(audio)
        guard let profiler = Profiler(device: engine.device) else { fail("no GPU timestamps on this device") }
        engine.profiler = profiler
        let (_, t) = try engine.transcribe(audio)
        let rows = profiler.report()
        let total = rows.reduce(0) { $0 + $1.1 }
        print(String(format: "%.1f s audio, %d tokens: GPU busy %.2f ms (profiled run, wall %.2f ms)", Double(audio.count) / 16000, t.tokens,
                     total / 1000, t.total * 1000))
        for (name, us, n) in rows.prefix(30) {
            print(String(format: "  %-34@ %8.1f µs  %5.1f%%  x%d", name as NSString, us, us / total * 100, n))
        }

    case "gemmbench":
        // Checks and times the sequence matrix multiply (encoder) for each tile and shape.
        let gpu = try GPU()
        for M in [65, 138, 397] {
            for (N, K, epi) in [(2304, 768, Int32(1)), (768, 2304, 4), (2304, 768, 0), (768, 768, 2), (768, 768, 4), (768, 768, 5)] {
                try GemmProbe.run(gpu: gpu, M: M, N: N, K: K, epi: epi)
            }
        }

    case "gemvbench":
        // Times the int8 matrix-vector kernel (decoder) for each rows-per-simdgroup.
        let gpu = try GPU()
        for (N, K, paired) in [(1024, 1024, false), (2048, 1024, false), (3072, 1024, true), (1024, 3072, false), (16384, 1024, false), (32768, 1024, false), (98304, 1024, false)] {
            try GemvProbe.run(gpu: gpu, N: N, K: K, paired: paired)
        }

    case "stepbench":
        // stepbench [config...]: GPU time per decoder step. Each config is "<int4 roles, all or none>/<role=rows,...>";
        // rounds are interleaved and the best kept.
        let configs = args.count > 1 ? Array(args.dropFirst()) : ["none/", "all/"]
        let engines = try configs.map { c -> Engine in
            let parts = c.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let four: Set<Engine.Role> = parts[0] == "all" ? Set(Engine.Role.allCases)
                : Set(parts[0].split(separator: ",").compactMap { Engine.Role(rawValue: String($0)) })
            var rows: [Engine.Role: Int] = [:]
            for kv in (parts.count > 1 ? parts[1] : "").split(separator: ",") {
                let p = kv.split(separator: "=")
                if p.count == 2, let r = Engine.Role(rawValue: String(p[0])), let n = Int(p[1]) { rows[r] = n }
            }
            return try Engine(int4: four, rows: rows)
        }
        var best = [Double](repeating: .infinity, count: engines.count), idle = best
        for _ in 0..<8 {
            for (i, e) in engines.enumerated() {
                best[i] = min(best[i], try e.stepCost(steps: 60, S: 138, idle: false))
                idle[i] = min(idle[i], try e.stepCost(steps: 60, S: 138, idle: true))
            }
        }
        for (i, c) in configs.enumerated() {
            print(String(format: "%-40@ step %.1f µs (idle %.1f µs)", c as NSString, best[i] * 1000, idle[i] * 1000))
        }

    case "idlebench":
        // idlebench <audio> [gap s] [n]: one run after each idle gap. The GPU lowers its clocks after a few idle seconds,
        // so the first run after a pause is slower. COHERE_HEARTBEAT=<ms> transcribes 1 s of silence that often during
        // the gap, which keeps the clocks up (see README, "Latency after idle").
        guard args.count > 1 else { fail(usage) }
        let engine = try Engine(int4: int4)
        let audio = try readAudio(args[1])
        let gap = args.count > 2 ? Double(args[2]) ?? 5 : 5
        let n = args.count > 3 ? Int(args[3]) ?? 6 : 6
        _ = try engine.transcribe(audio)
        let beat = Double(ProcessInfo.processInfo.environment["COHERE_HEARTBEAT"] ?? "0")! / 1000
        let silence = [Float](repeating: 0, count: 16000)
        for _ in 0..<n {
            if beat > 0 {
                let until = Date().addingTimeInterval(gap)
                while Date() < until {
                    _ = try engine.transcribe(silence)
                    Thread.sleep(forTimeInterval: beat)
                }
            } else {
                Thread.sleep(forTimeInterval: gap)
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let (_, t) = try engine.transcribe(audio)
            let wall = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            print(String(format: "after %.1f s idle: wall %.1f ms (encoder %.1f, decoder %.1f)", gap, wall * 1000,
                         t.encoder * 1000, t.decoder * 1000))
        }

    default:
        print(usage)
    }
} catch {
    fail("error: \(error.localizedDescription)")
}

func fail0(_ message: String) {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
}
