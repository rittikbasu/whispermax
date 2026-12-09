import AVFoundation
import CoreAudio
import Engine
import Foundation

final class AudioRecorderService: @unchecked Sendable {
    enum RecorderError: LocalizedError {
        case inputUnavailable(sampleRate: Double, channelCount: AVAudioChannelCount)
        case engineStartFailed(operation: String, status: OSStatus? = nil)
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

        var operation: String {
            switch self {
            case .inputUnavailable: "read input format"
            case .engineStartFailed(let operation, _): operation
            case .couldNotStartRecording: "wait for first frame"
            }
        }

        var underlying: NSError? {
            guard case .engineStartFailed(_, let status?) = self else { return nil }
            return NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static let targetSampleRate: Double = 16_000
    private let deviceID: AudioObjectID?
    private let onMeter: @MainActor @Sendable (Float, TimeInterval) -> Void
    private let onDeviceLost: @MainActor @Sendable () -> Void
    private let stateLock = NSLock()

    private var unit: AudioUnit?
    @MainActor private var listenedDeviceID: AudioObjectID?
    private static var deviceAliveAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }
    private var inputFormat: AVAudioFormat?
    private var monoFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var samples: [Float] = []
    private var hasReceivedInput = false
    private var recordedDuration: TimeInterval = 0
    private var lastMeterEmissionTime: TimeInterval = 0
    private var ambientFloorDB: Float = -52
    private var displayedLevel: Float = 0
    private var recentRMSDB: [Float] = []

    init(
        deviceID: AudioObjectID?,
        onDeviceLost: @escaping @MainActor @Sendable () -> Void,
        onMeter: @escaping @MainActor @Sendable (Float, TimeInterval) -> Void
    ) {
        self.deviceID = deviceID
        self.onDeviceLost = onDeviceLost
        self.onMeter = onMeter
    }

    @MainActor
    func start(until stop: StopSignal) async throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        var newUnit: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw RecorderError.engineStartFailed(operation: "find input audio unit")
        }
        try Self.check(AudioComponentInstanceNew(component, &newUnit), "create input audio unit")
        guard let unit = newUnit else { throw RecorderError.engineStartFailed(operation: "create input audio unit") }
        self.unit = unit
        var started = false
        defer {
            if !started { cancel() }
        }

        var enable: UInt32 = 1
        var disable: UInt32 = 0
        var deviceID = deviceID ?? Self.defaultInputDeviceID()
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enable, 4), "enable input")
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disable, 4), "disable output")
        try Self.check(AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioObjectID>.size)
        ), "select input device")

        var hardwareDescription = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardwareDescription, &size), "read input format")
        guard hardwareDescription.mChannelsPerFrame > 0, hardwareDescription.mSampleRate > 0 else {
            throw RecorderError.inputUnavailable(
                sampleRate: hardwareDescription.mSampleRate,
                channelCount: hardwareDescription.mChannelsPerFrame
            )
        }
        let hardwareFormat = AVAudioFormat(
            standardFormatWithSampleRate: hardwareDescription.mSampleRate,
            channelLayout: AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | hardwareDescription.mChannelsPerFrame)!
        )
        var clientDescription = hardwareFormat.streamDescription.pointee
        try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &clientDescription, size), "set client format")

        let monoFormat = AVAudioFormat(standardFormatWithSampleRate: hardwareFormat.sampleRate, channels: 1)!
        let converter: AVAudioConverter?
        if hardwareFormat.sampleRate == Self.targetSampleRate {
            converter = nil
        } else {
            let targetFormat = AVAudioFormat(standardFormatWithSampleRate: Self.targetSampleRate, channels: 1)!
            guard let resampler = AVAudioConverter(from: monoFormat, to: targetFormat) else {
                throw RecorderError.engineStartFailed(operation: "create sample rate converter")
            }
            resampler.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            converter = resampler
        }

        stateLock.withLock {
            // Room for a minute up front, so the audio thread rarely has to grow the buffer.
            self.samples.reserveCapacity(Int(Self.targetSampleRate) * 60)
            self.inputFormat = hardwareFormat
            self.monoFormat = monoFormat
            self.converter = converter
        }

        var callback = AURenderCallbackStruct(
            inputProc: Self.inputCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        try Self.check(AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &callback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        ), "set input callback")
        try Self.check(AudioUnitInitialize(unit), "initialize input")
        var aliveAddress = Self.deviceAliveAddress
        if AudioObjectAddPropertyListener(deviceID, &aliveAddress, Self.deviceAliveCallback, Unmanaged.passUnretained(self).toOpaque()) == noErr {
            listenedDeviceID = deviceID
        }
        try Self.check(AudioOutputUnitStart(unit), "start input")

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while self.unit != nil {
            try Task.checkCancellation()
            if stop.firedAt != nil || stateLock.withLock({ hasReceivedInput }) {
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
        if let listenedDeviceID {
            self.listenedDeviceID = nil
            var address = Self.deviceAliveAddress
            AudioObjectRemovePropertyListener(listenedDeviceID, &address, Self.deviceAliveCallback, Unmanaged.passUnretained(self).toOpaque())
        }
        // Stop returns only once no callback is running, so the samples are final after it.
        var stopped = unit
        if let unit = stopped, AudioOutputUnitStop(unit) != noErr {
            // A failed stop may leave the callback running; tear down now so no audio arrives after the handoff.
            AudioUnitUninitialize(unit)
            if AudioComponentInstanceDispose(unit) != noErr {
                // The callback may still fire and holds an unretained pointer; keep this recorder alive for good.
                _ = Unmanaged.passRetained(self)
            }
            stopped = nil
        }
        unit = nil
        defer {
            if let stopped {
                // Tearing the unit down can be slow on some devices; the transcript needn't wait for it.
                nonisolated(unsafe) let unit = stopped
                DispatchQueue.global(qos: .utility).async {
                    AudioUnitUninitialize(unit)
                    AudioComponentInstanceDispose(unit)
                }
            }
        }

        return stateLock.withLock {
            monoFormat = nil
            inputFormat = nil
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

    private static let deviceAliveCallback: AudioObjectPropertyListenerProc = { deviceID, _, _, clientData in
        let recorder = Unmanaged<AudioRecorderService>.fromOpaque(clientData!).takeUnretainedValue()
        Task { @MainActor in
            guard recorder.listenedDeviceID == deviceID else { return }
            var address = deviceAliveAddress
            var alive: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive)
            if (status == noErr && alive == 0) ||
                status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError {
                recorder.onDeviceLost()
            }
        }
        return noErr
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else {
            throw RecorderError.engineStartFailed(operation: step, status: status)
        }
    }

    private static func defaultInputDeviceID() -> AudioObjectID {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return deviceID
    }

    private static let inputCallback: AURenderCallback = { refCon, flags, timeStamp, bus, frameCount, _ in
        Unmanaged<AudioRecorderService>.fromOpaque(refCon).takeUnretainedValue()
            .renderInput(flags: flags, timeStamp: timeStamp, bus: bus, frameCount: frameCount)
    }

    private func renderInput(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        bus: UInt32,
        frameCount: UInt32
    ) -> OSStatus {
        guard let unit, let inputFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frameCount) else { return noErr }
        buffer.frameLength = frameCount
        let status = AudioUnitRender(unit, flags, timeStamp, bus, frameCount, buffer.mutableAudioBufferList)
        if status == noErr {
            handleInputBuffer(buffer)
        }
        return status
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
            guard let self, self.unit != nil else { return }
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
