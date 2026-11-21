#if DEBUG
import AppKit
import AVFoundation
import ApplicationServices
import Darwin
import SwiftUI

extension WhisperMaxApp {
    static func main() {
        let arguments = CommandLine.arguments
        let learning = arguments.contains("--whispermax-e2e-learning")
        let option = arguments.firstIndex(of: "--whispermax-e2e")
        guard learning || option != nil else {
            launchSwiftUI(Self.self)
            return
        }

        let wav = option.flatMap { arguments.dropFirst($0 + 1).first }.map { URL(fileURLWithPath: $0) }
        guard learning || wav != nil else {
            FileHandle.standardError.write(Data("Usage: --whispermax-e2e <path-to-wav> [expected-prefix]\n".utf8))
            exit(EXIT_FAILURE)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                try await runInsertionCheck(wav: learning ? nil : wav,
                                            expectedPrefix: option.flatMap { arguments.dropFirst($0 + 2).first })
                exit(EXIT_SUCCESS)
            } catch {
                let message = (error as? RecorderIssue)?.statusMessage ?? error.localizedDescription
                FileHandle.standardError.write(Data("WhisperMax e2e: \(message)\n".utf8))
                exit(EXIT_FAILURE)
            }
        }
        app.run()
    }

    private static func launchSwiftUI<Application: App>(_ application: Application.Type) {
        application.main()
    }

    private static func runInsertionCheck(wav: URL?, expectedPrefix: String?) async throws {
        guard AXIsProcessTrusted() else {
            throw RecorderIssue.generic("Accessibility access is required for the installed app.")
        }

        let samples = try wav.map(readSamples) ?? []
        let engine = FluidSpeechProEngine(modelURL: ModelLocator.fluidSpeechProModelURL)
        if wav != nil { try await engine.prepare() }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Library(directory: directory)
        let controller = AppController(libraryDirectory: directory)
        var prefilledField: AXUIElement?
        if let expectedPrefix {
            var focused: CFTypeRef?
            var range = CFRange(location: expectedPrefix.utf16.count, length: 0)
            if AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focused) == .success,
               let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(), let selection = AXValueCreate(.cfRange, &range) {
                let field = unsafeDowncast(focused, to: AXUIElement.self)
                if AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, selection) == .success {
                    prefilledField = field
                }
            }
            guard prefilledField != nil else { throw RecorderIssue.generic("Could not place the cursor after the test prefix.") }
        }
        let fixedText = wav == nil ? "Please call Kworra today." : nil
        var result = try await controller.runInsertionCheck(samples: samples, using: engine, fixedText: fixedText)
        guard let entry = library.load(limit: 1).first,
              entry.text == result["transcript"] as? String else {
            throw RecorderIssue.generic("Could not save dictation to the temporary history.")
        }
        if let prefilledField, let expectedPrefix {
            var value: CFTypeRef?
            result["fieldMatchesExpectedText"] = AXUIElementCopyAttributeValue(prefilledField, kAXValueAttribute as CFString, &value) == .success
                && (value as? String) == expectedPrefix + " " + entry.text
        }
        if fixedText != nil {
            result["learnedVariant"] = WordDictionaryStore(directory: directory).load().contains {
                $0.text == "Quorra" && $0.heardAs == ["Kworra"] && $0.learnedAt != nil
            }
        }

        var json = try JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
        json.append(0x0A)
        FileHandle.standardOutput.write(json)
    }

    private static func readSamples(_ wav: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: wav, commonFormat: .pcmFormatFloat32, interleaved: false)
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
