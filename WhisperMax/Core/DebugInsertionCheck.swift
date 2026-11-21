#if DEBUG
import AppKit
import AVFoundation
import ApplicationServices
import Darwin
import SwiftUI

extension WhisperMaxApp {
    static func main() {
        let arguments = CommandLine.arguments
        guard let option = arguments.firstIndex(of: "--whispermax-e2e") else {
            launchSwiftUI(Self.self)
            return
        }
        guard let path = arguments.dropFirst(option + 1).first else {
            FileHandle.standardError.write(Data("Usage: --whispermax-e2e <path-to-wav>\n".utf8))
            exit(EXIT_FAILURE)
        }
        let wav = URL(fileURLWithPath: path)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                try await runInsertionCheck(wav: wav)
                exit(EXIT_SUCCESS)
            } catch let issue as RecorderIssue {
                FileHandle.standardError.write(Data((issue.statusMessage + "\n").utf8))
                exit(EXIT_FAILURE)
            } catch {
                FileHandle.standardError.write(Data("Insertion check failed.\n".utf8))
                exit(EXIT_FAILURE)
            }
        }
        app.run()
    }

    private static func launchSwiftUI<Application: App>(_ application: Application.Type) {
        application.main()
    }

    private static func runInsertionCheck(wav: URL) async throws {
        let env = ProcessInfo.processInfo.environment
        guard AXIsProcessTrusted() else { throw RecorderIssue.generic("Accessibility is unavailable for the insertion check.") }
        guard let pid = env["E2E_TARGET_PID"].flatMap(pid_t.init), pid > 0,
              let bundle = env["E2E_TARGET_BUNDLE"], !bundle.isEmpty,
              let identity = env["E2E_TARGET_IDENTITY"], !identity.isEmpty,
              let roles = env["E2E_TARGET_ROLES"], !roles.isEmpty,
              let owner = env["E2E_CLIPBOARD_OWNER"], let fixture = env["E2E_FIXTURE"] else {
            throw RecorderIssue.generic("No test target was configured.")
        }
        let fixedText: String?
        switch fixture {
        case "learning": fixedText = "Please call Brinlow today."
        case "literal": fixedText = identity
        case "prefilled": fixedText = "The answer."
        case "audio": fixedText = nil
        default: throw RecorderIssue.generic("Unknown insertion fixture.")
        }
        let samples: [Float]
        do {
            let header = try FileHandle(forReadingFrom: wav).read(upToCount: 12)
            let file = try AVAudioFile(forReading: wav, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard header?.prefix(4) == Data("RIFF".utf8), header?.suffix(4) == Data("WAVE".utf8),
                  file.length > 0 else { throw RecorderIssue.generic("The insertion check needs a readable WAV.") }
            samples = fixedText == nil ? try readSamples(file) : []
        } catch { throw RecorderIssue.generic("Could not read the fixture WAV.") }
        let clipboardOwner = URL(fileURLWithPath: owner)
        let directory = clipboardOwner.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = AppController(libraryDirectory: directory)
        var modelURL = ModelLocator.fluidSpeechProModelURL
        if fixedText == nil && !FluidSpeechProModelPackage.isValidLegacyInstallation(at: modelURL) {
            let pack = try FluidSpeechProModelPackage.publicPack(in: ModelLocator.fluidSpeechProDeliveryDirectory)
            guard let installed = try await pack.verifiedInstallation() else { throw RecorderIssue.modelUnavailable }
            modelURL = installed
        }
        let result = try await controller.runInsertionCheck(
            samples: samples, using: FluidSpeechProEngine(modelURL: modelURL), fixedText: fixedText,
            pid: pid, bundleID: bundle, identity: identity, roles: Set(roles.split(separator: ",").map(String.init)),
            clipboardOwner: clipboardOwner, prefilled: fixture == "prefilled", learning: fixture == "learning",
            activateFrom: fixture == "literal" ? env["E2E_ACTIVATE_FROM"].flatMap(pid_t.init) : nil
        )
        guard let entry = Library(directory: directory).load().first, entry.text == controller.lastTranscript else {
            throw RecorderIssue.generic("Could not save dictation to the temporary history.")
        }

        if result["result"] as? String == "copied" {
            guard entry.outcome == .copied, entry.insertionTargetName == nil, entry.insertionTargetBundleIdentifier == nil else {
                throw RecorderIssue.generic("A copy without a text target must be anonymous in history.")
            }
        }
        var json = try JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
        json.append(0x0A)
        FileHandle.standardOutput.write(json)
    }

    private static func readSamples(_ file: AVAudioFile) throws -> [Float] {
        guard let frames = AVAudioFrameCount(exactly: file.length), frames > 0,
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            throw RecorderIssue.generic("Could not read audio frames from the WAV.")
        }
        try file.read(into: input)

        let sampleRate = AudioRecorderService.targetSampleRate
        if input.format.channelCount == 1, input.format.sampleRate == sampleRate {
            return Array(UnsafeBufferPointer(start: input.floatChannelData![0], count: Int(input.frameLength)))
        }

        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        guard let converter = AVAudioConverter(from: input.format, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096) else {
            throw RecorderIssue.generic("Could not convert the WAV to 16 kHz mono.")
        }

        nonisolated(unsafe) var pendingInput: AVAudioPCMBuffer? = input
        var samples: [Float] = []
        var status: AVAudioConverterOutputStatus
        repeat {
            var error: NSError?
            status = converter.convert(to: output, error: &error) { _, inputStatus in
                guard let buffer = pendingInput else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                pendingInput = nil
                inputStatus.pointee = .haveData
                return buffer
            }
            if status == .error {
                if let error { throw error }
                throw RecorderIssue.generic("WAV conversion failed.")
            }
            samples.append(contentsOf: UnsafeBufferPointer(
                start: output.floatChannelData![0], count: Int(output.frameLength)
            ))
        } while status == .haveData
        return samples
    }
}
#endif
