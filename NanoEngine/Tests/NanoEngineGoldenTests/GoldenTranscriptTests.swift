@preconcurrency import AVFoundation
import CohereMetal
import CryptoKit
import Engine
import Foundation
import os
import Tokenizers
import XCTest

final class GoldenTranscriptTests: XCTestCase {
    func testUnassistedTranscriptsMatchFrozenReceipts() throws {
        let inputs = try Inputs()
        let suites = try [Suite.smoke, .dev, .stress].map { try inputs.load($0) }
        try inputs.checkWeights(against: suites[0].summary)

        for suite in suites {
            try check(suite.clips, in: suite, arm: "no-dictionary", weights: inputs.weights)
        }
    }

    func testBoostedTranscriptsMatchFrozenReceipts() async throws {
        let inputs = try Inputs()
        let suite = try inputs.load(.dev)
        let dictionary = inputs.benchmark.appending(path: "data/dictionary.json")
        let tokenizerFolder = inputs.benchmark.appending(path: "models/assets/tokenizer")
        try requireFiles([dictionary, suite.receipt("dictionary")])
        try checkHashes(suite.summary.runtime.assets.tokenizer.hashes, in: tokenizerFolder)
        try inputs.checkWeights(against: suite.summary)
        try require(try sha256(dictionary) == suite.summary.dictionary, "Frozen dictionary hash differs")

        let terms = try decode([String].self, from: dictionary)
        let tokenizer = try await AutoTokenizer.from(modelFolder: tokenizerFolder)
        let native = try NameBoostTokenizer(vocabFolder: inputs.weights, tokenizerFile: tokenizerFolder.appending(path: "tokenizer.json"))
        let extraTerms = ["Velorin", "miravex grove", "Orvex-3D", "Mélarin", "Me\u{0301}larin", "Ｎｏｖａｌｉｓ", "Velorin 🪻", "Velorin<unk> Grove"]
        let expected = try (terms + extraTerms).flatMap { term in
            let lower = term.lowercased()
            let other = lower == term ? term.prefix(1).uppercased() + String(term.dropFirst()) : lower
            let ids = [term, other].map { tokenizer.encode(text: $0, addSpecialTokens: false) }
            let variants = Set(ids.filter { !$0.isEmpty }).sorted { $0.lexicographicallyPrecedes($1) }
            try require(!variants.isEmpty, "Frozen dictionary has an empty token spelling")
            return variants
        }
        try require(native.spellings(for: terms + extraTerms) == expected,
                    "Production tokenizer differs from the reference token IDs")

        try check(suite.clips, in: suite, arm: "dictionary", weights: inputs.weights, spellings: native.spellings(for: terms))
    }

    private func check(
        _ clips: [Clip], in suite: LoadedSuite, arm: String, weights: URL, spellings: [[Int]]? = nil
    ) throws {
        let predictions = try suite.predictions(arm)
        let options = suite.summary.runtime.options
        let mode = try XCTUnwrap(CohereMetal.Engine.Mode(rawValue: options.mode))
        let engine = try CohereMetal.Engine(folder: weights)
        if let spellings {
            try engine.setNameBoost(spellings, bonus: options.bonus, startGap: options.startGap, contGap: options.contGap)
        }
        _ = try engine.transcribe(Array(repeating: 0, count: 32_000), mode: mode)
        _ = try engine.transcribe((0..<48_000).map { Float(sin(Double($0) * 0.05)) * 0.01 }, mode: mode)

        for clip in clips {
            let label = "\(suite.summary.suite)/\(arm)/\(clip.id)"
            let expected = try XCTUnwrap(predictions[clip.id])
            try require(try sha256(clip.audio) == clip.sha256, "\(label): frozen audio hash differs")
            var samples = try readFixtureAudio(clip.audio)
            try require(!samples.isEmpty && samples.count == expected.inputFrames,
                        "\(label): decoded \(samples.count) frames, expected \(expected.inputFrames)")
            let actual: String
            if let spellings {
                actual = try engine.transcribeDictation(samples, nameBoost: spellings)
                try require(BoostRetryReason.detect(in: actual, audioSeconds: Double(samples.count) / 16_000) == nil,
                            "\(label): the app would discard the boosted transcript")
            } else {
                if samples.count < 16_000 {
                    samples += Array(repeating: 0, count: 16_000 - samples.count)
                }
                actual = try engine.transcribe(samples, mode: mode).text
            }
            let firstDifference = zip(actual.utf8, expected.raw.utf8).prefix { $0 == $1 }.count
            try require(firstDifference == actual.utf8.count && firstDifference == expected.raw.utf8.count,
                        "\(label): raw transcript differs at byte \(firstDifference) "
                            + "(actual \(actual.utf8.count) bytes, expected \(expected.raw.utf8.count))")
        }
        print("\(suite.summary.suite)/\(arm): \(clips.count)/\(clips.count) raw transcripts byte-identical")
    }
}

private enum Suite: String {
    case smoke, dev, stress

    // Frozen runs cited in Yaplab's decisions/nano-vs-parakeet.md.
    var runID: String {
        switch self {
        case .smoke: "20261209-001706-nano-metal-smoke-03be8e"
        case .dev: "20261209-001755-nano-metal-dev-b727ac"
        case .stress: "20261209-002015-nano-metal-stress-79b183"
        }
    }

    var manifestPaths: [String] {
        switch self {
        case .smoke: ["models/smoke/sets/librispeech-test-clean-32.json"]
        case .dev: ["data/sets/dictionary-v1.json"]
        case .stress: ["data/sets/nonspeech-v1.json", "data/sets/long-v1.json"]
        }
    }
}

private struct Inputs {
    let benchmark: URL
    let weights: URL

    init() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        weights = home.appending(path: ".cache/cohere-metal/nano", directoryHint: .isDirectory)
        if let root = ProcessInfo.processInfo.environment["YAPLAB_ROOT"], !root.isEmpty {
            benchmark = URL(fileURLWithPath: NSString(string: root).expandingTildeInPath, isDirectory: true)
        } else {
            benchmark = home.appending(path: "dev/AI/yaplab", directoryHint: .isDirectory)
        }
        try requireFiles(["weights.bin", "vocab.json", "index.json"].map { weights.appending(path: $0) } + [benchmark])
    }

    func load(_ suite: Suite) throws -> LoadedSuite {
        let folder = benchmark.appending(path: "runs/\(suite.runID)", directoryHint: .isDirectory)
        let summaryFile = folder.appending(path: "summary.json")
        let manifests = suite.manifestPaths.map { benchmark.appending(path: $0) }
        try requireFiles([summaryFile, folder.appending(path: "no-dictionary.json")] + manifests)
        let summary = try decode(Summary.self, from: summaryFile)
        try require(summary.suite == suite.rawValue && summary.runId == suite.runID
                        && summary.recipe == "nano-metal" && !summary.quick
                        && summary.runtime.build.workerSha256 == "ea1da1aee02b664ceeee08043b8520211e6abedbe2ce5a0223496bc1f7716a3d",
                    "\(suite.rawValue): expected frozen Nano worker receipt")

        // Yaplab hashes the JSON array of manifest hashes, with comma spaces and a trailing newline.
        let hashes = try manifests.map { "\"\(try sha256($0))\"" }.joined(separator: ", ")
        try require(hex(SHA256.hash(data: Data("[\(hashes)]\n".utf8))) == summary.dataset,
                    "\(suite.rawValue): manifests differ from the frozen receipt")
        let clips = try manifests.flatMap { file in
            let root = file.deletingLastPathComponent().deletingLastPathComponent()
            return try decode(Manifest.self, from: file).samples.map { sample in
                let audio = "audio/\(sample.sha256).wav"
                try require(sample.audio == audio, "\(suite.rawValue)/\(sample.id): unexpected audio path")
                return Clip(id: sample.id, audio: root.appending(path: audio), sha256: sample.sha256)
            }
        }
        try requireFiles(clips.map(\.audio))
        return LoadedSuite(folder: folder, summary: summary, clips: clips)
    }

    func checkWeights(against summary: Summary) throws {
        try checkHashes(summary.runtime.assets.weights.hashes, in: weights)
    }
}

private struct LoadedSuite {
    let folder: URL
    let summary: Summary
    let clips: [Clip]

    func receipt(_ arm: String) -> URL { folder.appending(path: "\(arm).json") }

    func predictions(_ arm: String) throws -> [String: Prediction] {
        let rows = try decode([String: Prediction].self, from: receipt(arm))
        try require(!clips.isEmpty && clips.count == rows.count && Set(clips.map(\.id)) == Set(rows.keys),
                    "\(summary.suite)/\(arm): receipt and manifest clip IDs differ")
        return rows
    }
}

private struct Summary: Decodable {
    struct Runtime: Decodable {
        struct Build: Decodable { let workerSha256: String }
        struct Options: Decodable {
            let mode: String
            let bonus: Float
            let startGap: Float
            let contGap: Float
        }
        struct Assets: Decodable {
            struct Asset: Decodable { let hashes: [String: String] }
            let weights: Asset
            let tokenizer: Asset
        }
        let build: Build
        let options: Options
        let assets: Assets
    }
    let runId: String
    let recipe: String
    let suite: String
    let quick: Bool
    let dataset: String
    let dictionary: String
    let runtime: Runtime
}

private struct Manifest: Decodable {
    struct Sample: Decodable {
        let id: String
        let audio: String
        let sha256: String
    }
    let samples: [Sample]
}

private struct Clip {
    let id: String
    let audio: URL
    let sha256: String
}

private struct Prediction: Decodable {
    let raw: String
    let inputFrames: Int
}

private func readFixtureAudio(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    let format = file.processingFormat
    try require(format.channelCount == 1, "Golden audio must be mono")
    let frames = try XCTUnwrap(AVAudioFrameCount(exactly: file.length))
    let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    try file.read(into: input)
    func samples(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        let channels = try XCTUnwrap(buffer.floatChannelData)
        return Array(UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength)))
    }
    if format.sampleRate == 16_000 { return try samples(input) }

    // Use the frozen worker's mastering algorithm and quality for the mono fixtures.
    let target = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let converter = try XCTUnwrap(AVAudioConverter(from: format, to: target))
    converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
    converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
    let supplied = OSAllocatedUnfairLock(initialState: false)
    let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * target.sampleRate / format.sampleRate))
    let first = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity))
    let tail = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096))
    var output = first
    var converted: [Float] = []
    repeat {
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            supplied.withLock {
                state.pointee = $0 ? .endOfStream : .haveData
                if $0 { return nil }
                $0 = true
                return input
            }
        }
        if let error { throw error }
        try require(status != .error, "Golden audio conversion failed")
        converted += try samples(output)
        if status == .endOfStream { return converted }
        output = tail
    } while true
}

private func decode<T: Decodable>(_ type: T.Type, from file: URL) throws -> T {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(type, from: Data(contentsOf: file))
}

private func requireFiles(_ urls: [URL]) throws {
    if let missing = urls.first(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
        throw XCTSkip("Golden test input is missing: \(missing.lastPathComponent)")
    }
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String) throws {
    guard try condition() else { throw GoldenMismatch(message: message()) }
}

private struct GoldenMismatch: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func checkHashes(_ hashes: [String: String], in folder: URL) throws {
    let files = hashes.keys.sorted().map { folder.appending(path: $0) }
    try requireFiles(files)
    for (name, hash) in hashes {
        try require(try sha256(folder.appending(path: name)) == hash, "\(name): frozen asset hash differs")
    }
}

private func sha256(_ file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
        hash.update(data: data)
    }
    return hex(hash.finalize())
}

private func hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}
