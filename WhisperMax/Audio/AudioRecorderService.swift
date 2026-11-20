import AVFoundation
import CoreAudio
import Foundation

final class AudioRecorderService: @unchecked Sendable {
    enum RecorderError: LocalizedError {
        case inputUnavailable(sampleRate: Double, channelCount: AVAudioChannelCount)
        case engineStartFailed(String)
        case couldNotStartRecording

        var errorDescription: String? {
            switch self {
            case .inputUnavailable:
                return "Audio input is still switching. Try again in a moment."
            case .engineStartFailed:
                return "Audio input could not start. Try again in a moment."
            case .couldNotStartRecording:
                return "Could not start recording."
            }
        }

        var logDescription: String {
            switch self {
            case .inputUnavailable(let sampleRate, let channelCount):
                return "input unavailable (sampleRate=\(sampleRate), channelCount=\(channelCount))"
            case .engineStartFailed(let message):
                return "engine start failed (\(message))"
            case .couldNotStartRecording:
                return "could not start recording"
            }
        }
    }

    static let targetSampleRate: Double = 16_000
    private let deviceID: AudioObjectID?
    private let onMeter: @MainActor @Sendable (Float, TimeInterval) -> Void
    private let stateLock = NSLock()

    @MainActor private var engine: AVAudioEngine?
    private var monoFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var samples: [Float] = []
    private var hasReceivedInput = false
    private var recordedDuration: TimeInterval = 0
    private var lastMeterEmissionTime: TimeInterval = 0
    private var ambientFloorDB: Float = -52
    private var displayedLevel: Float = 0
    private var recentRMSDB: [Float] = []

    init(deviceID: AudioObjectID?, onMeter: @escaping @MainActor @Sendable (Float, TimeInterval) -> Void) {
        self.deviceID = deviceID
        self.onMeter = onMeter
    }

    @MainActor
    func start() async throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        if var deviceID {
            guard let audioUnit = inputNode.audioUnit else {
                throw RecorderError.engineStartFailed("input audio unit unavailable")
            }
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &deviceID,
                UInt32(MemoryLayout<AudioObjectID>.size)
            )
            guard status == noErr else {
                throw RecorderError.engineStartFailed("could not select input device (\(status))")
            }
        }

        let hardwareFormat = inputNode.outputFormat(forBus: 0)
        guard hardwareFormat.channelCount > 0, hardwareFormat.sampleRate > 0 else {
            throw RecorderError.inputUnavailable(
                sampleRate: hardwareFormat.sampleRate,
                channelCount: hardwareFormat.channelCount
            )
        }

        let monoFormat = AVAudioFormat(standardFormatWithSampleRate: hardwareFormat.sampleRate, channels: 1)!
        let converter: AVAudioConverter?
        if hardwareFormat.sampleRate == Self.targetSampleRate {
            converter = nil
        } else {
            let targetFormat = AVAudioFormat(standardFormatWithSampleRate: Self.targetSampleRate, channels: 1)!
            guard let resampler = AVAudioConverter(from: monoFormat, to: targetFormat) else {
                throw RecorderError.engineStartFailed("could not create sample rate converter")
            }
            resampler.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            converter = resampler
        }

        stateLock.withLock {
            self.monoFormat = monoFormat
            self.converter = converter
        }
        inputNode.installTap(
            onBus: 0,
            bufferSize: 1_024,
            format: hardwareFormat
        ) { @Sendable [weak self] buffer, _ in
            self?.handleInputBuffer(buffer)
        }

        self.engine = engine
        var started = false
        defer {
            if !started { cancel() }
        }

        let outputFormat = engine.outputNode.inputFormat(forBus: 0)
        do {
            engine.prepare()
            try engine.start()
        } catch {
            let detail = "\(Self.diagnosticDescription(for: error)); input \(Self.formatDescription(hardwareFormat)), output \(Self.formatDescription(outputFormat))"
            throw RecorderError.engineStartFailed(detail)
        }

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while self.engine != nil {
            try Task.checkCancellation()
            if stateLock.withLock({ hasReceivedInput }) {
                started = true
                return
            }
            guard clock.now < deadline else {
                throw RecorderError.couldNotStartRecording
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CancellationError()
    }

    @MainActor
    func stop() -> [Float] {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil

        return stateLock.withLock {
            monoFormat = nil
            if let converter, hasReceivedInput {
                let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 4_096)!
                var status: AVAudioConverterOutputStatus
                repeat {
                    status = converter.convert(to: output, error: nil) { _, outStatus in
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    if status == .error { break }
                    samples.append(contentsOf: UnsafeBufferPointer(
                        start: output.floatChannelData![0], count: Int(output.frameLength)
                    ))
                } while status == .haveData
            }
            converter = nil
            let capturedSamples = samples
            samples = []
            return capturedSamples
        }
    }

    @MainActor
    func cancel() {
        _ = stop()
    }

    private static func diagnosticDescription(for error: Error) -> String {
        let error = error as NSError
        return "\(error.domain) (\(error.code)): \(error.localizedDescription)"
    }

    private static func formatDescription(_ format: AVAudioFormat) -> String {
        "\(format.sampleRate) Hz / \(format.channelCount) ch"
    }

    private func handleInputBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let metrics = Self.signalMetrics(from: buffer)
        let duration: TimeInterval
        let shouldEmitMeter: Bool
        let emittedLevel: Float

        stateLock.lock()
        guard let monoFormat else {
            stateLock.unlock()
            return
        }
        let monoBuffer: AVAudioPCMBuffer
        if buffer.format.channelCount == 1, buffer.format == monoFormat {
            monoBuffer = buffer
        } else {
            monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength)!
            monoBuffer.frameLength = buffer.frameLength
            let monoData = monoBuffer.floatChannelData![0]
            let channelCount = Int(buffer.format.channelCount)
            let stride = buffer.stride
            for frame in 0..<Int(buffer.frameLength) {
                var sample: Float = 0
                for channel in 0..<channelCount {
                    sample += channelData[channel][frame * stride]
                }
                monoData[frame] = sample / Float(channelCount)
            }
        }

        if let converter {
            let ratio = converter.outputFormat.sampleRate / monoFormat.sampleRate
            let capacity = AVAudioFrameCount(ceil(Double(monoBuffer.frameLength) * ratio)) + 1
            let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity)!
            nonisolated(unsafe) var input: AVAudioPCMBuffer? = monoBuffer
            var status: AVAudioConverterOutputStatus
            repeat {
                status = converter.convert(to: output, error: nil) { _, outStatus in
                    guard let buffer = input else {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    input = nil
                    outStatus.pointee = .haveData
                    return buffer
                }
                if status == .error {
                    stateLock.unlock()
                    return
                }
                samples.append(contentsOf: UnsafeBufferPointer(
                    start: output.floatChannelData![0], count: Int(output.frameLength)
                ))
            } while status == .haveData
        } else {
            samples.append(contentsOf: UnsafeBufferPointer(
                start: monoBuffer.floatChannelData![0], count: Int(monoBuffer.frameLength)
            ))
        }
        hasReceivedInput = true

        recordedDuration += Double(buffer.frameLength) / buffer.format.sampleRate
        duration = recordedDuration
        emittedLevel = updateDisplayLevel(with: metrics)

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastMeterEmissionTime >= (1.0 / 36.0) {
            lastMeterEmissionTime = now
            shouldEmitMeter = true
        } else {
            shouldEmitMeter = false
        }
        stateLock.unlock()

        guard shouldEmitMeter else {
            return
        }

        Task { @MainActor [weak self] in
            guard let self, self.engine != nil else { return }
            self.onMeter(emittedLevel, duration)
        }
    }

    private struct SignalMetrics {
        let rmsDB: Float
        let peakDB: Float
    }

    private func updateDisplayLevel(with metrics: SignalMetrics) -> Float {
        recentRMSDB.append(metrics.rmsDB)
        if recentRMSDB.count > 54 {
            recentRMSDB.removeFirst(recentRMSDB.count - 54)
        }

        let sortedFloorSamples = recentRMSDB.sorted()
        let percentileIndex = max(0, min(sortedFloorSamples.count - 1, Int(Double(sortedFloorSamples.count - 1) * 0.32)))
        let floorCandidate = min(max(sortedFloorSamples[percentileIndex], -66), -24)
        let floorResponsiveness: Float = floorCandidate > ambientFloorDB ? 0.30 : 0.10
        ambientFloorDB += (floorCandidate - ambientFloorDB) * floorResponsiveness

        let speechMargin: Float = 7.5
        let rmsRange: Float = 17.0
        let peakRange: Float = 22.0

        let relativeRMS = max(0, metrics.rmsDB - (ambientFloorDB + speechMargin))
        let relativePeak = max(0, metrics.peakDB - (ambientFloorDB + speechMargin + 1.5))

        let rmsComponent = pow(min(relativeRMS / rmsRange, 1), 1.22)
        let peakComponent = pow(min(relativePeak / peakRange, 1), 1.55) * 0.28
        let targetLevel = max(rmsComponent, peakComponent)

        let responsiveness: Float = targetLevel > displayedLevel ? 0.26 : 0.18
        displayedLevel += (targetLevel - displayedLevel) * responsiveness

        if displayedLevel < 0.012 {
            displayedLevel = 0
        }

        return min(displayedLevel, 1)
    }

    private static func signalMetrics(from buffer: AVAudioPCMBuffer) -> SignalMetrics {
        guard
            let channelData = buffer.floatChannelData,
            buffer.frameLength > 0
        else {
            return SignalMetrics(rmsDB: -80, peakDB: -80)
        }

        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        let stride = buffer.stride
        var sumSquares: Float = 0
        var peak: Float = 0

        for frame in 0..<frameCount {
            var monoSample: Float = 0

            for channel in 0..<channelCount {
                monoSample += channelData[channel][frame * stride]
            }

            monoSample /= Float(channelCount)

            let magnitude = abs(monoSample)
            sumSquares += monoSample * monoSample
            peak = max(peak, magnitude)
        }

        let rms = sqrt(sumSquares / Float(frameCount))
        let rmsDB = 20 * log10(max(rms, 0.000_000_1))
        let peakDB = 20 * log10(max(peak, 0.000_000_1))
        return SignalMetrics(rmsDB: rmsDB, peakDB: peakDB)
    }
}
