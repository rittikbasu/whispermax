import CoreAudio
import Foundation
import Observation

struct AudioInputDevice: Identifiable, Hashable {
    let audioObjectID: AudioObjectID
    let uid: String
    let name: String
    let transportType: UInt32

    var id: AudioObjectID { audioObjectID }
}

struct AudioInputDeviceSnapshot {
    let devices: [AudioInputDevice]
    let defaultDeviceID: AudioObjectID
}

enum AudioInputDeviceServiceError: LocalizedError {
    case unavailable
    case unableToReadDevices
    case unableToReadDefaultInput
    case unableToReadDeviceName
    case unableToReadDeviceUID

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "No input devices are available."
        case .unableToReadDevices:
            return "Could not read the available input devices."
        case .unableToReadDefaultInput:
            return "Could not read the default input device."
        case .unableToReadDeviceName:
            return "Could not read the selected input device name."
        case .unableToReadDeviceUID:
            return "Could not read the selected input device identifier."
        }
    }
}

@MainActor
@Observable
final class AudioInputDeviceService {
    private var snapshot = AudioInputDeviceSnapshot(devices: [], defaultDeviceID: kAudioObjectUnknown)
    private var preference: AudioInputPreference = .systemDefault
    private let preferenceStore = AudioInputPreferenceStore()
    private let isOffscreen: Bool
    private var preferencesLoaded = false
    @ObservationIgnored var routeDidChange: ((String) -> Void)?
    @ObservationIgnored private lazy var deviceListeners = AudioInputDeviceListeners { @Sendable [weak self] in
        Task { @MainActor [weak self] in self?.refresh() }
    }

    init(isOffscreen: Bool) { self.isOffscreen = isOffscreen }

    var devices: [AudioInputDevice] { snapshot.devices }
    var prefersSystemDefaultInput: Bool { preference == .systemDefault }
    var preferredPinnedInput: PinnedAudioInputPreference? {
        if case .pinned(let pinned) = preference { return pinned }
        return nil
    }
    var effectiveInput: AudioInputDevice? { recordingInputOverride ?? defaultInput }
    var selectedBy: String {
        if resolvedPinnedInput != nil { return "pinned" }
        if builtInFallback != nil { return "builtInFallback" }
        return defaultInput == nil ? "unavailable" : "systemDefault"
    }
    var selectedTransport: String? {
        guard let type = effectiveInput?.transportType else { return nil }
        switch type {
        case kAudioDeviceTransportTypeBuiltIn: return "builtIn"
        case kAudioDeviceTransportTypeBluetooth: return "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "bluetoothLE"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        default: return "other"
        }
    }
    var usesBuiltInInputFallback: Bool { resolvedPinnedInput == nil && builtInFallback != nil }

    private var defaultInput: AudioInputDevice? { devices.first { $0.audioObjectID == snapshot.defaultDeviceID } }
    private var resolvedPinnedInput: AudioInputDevice? { preferredPinnedInput?.resolvedDevice(in: devices) }
    private var recordingInputOverride: AudioInputDevice? { resolvedPinnedInput ?? builtInFallback }
    private var builtInFallback: AudioInputDevice? {
        let transport = defaultInput?.transportType
        guard transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE else {
            return nil
        }
        return devices.first { $0.transportType == kAudioDeviceTransportTypeBuiltIn }
    }

    func loadPreference() {
        guard !isOffscreen else { return }
        preference = preferenceStore.load()
        preferencesLoaded = true
    }

    func refresh() {
        guard !isOffscreen else { return }
        let previous = effectiveInput
        let selection = selectedBy
        snapshot = (try? readSnapshot()) ?? AudioInputDeviceSnapshot(devices: [], defaultDeviceID: kAudioObjectUnknown)
        if previous?.id != effectiveInput?.id || previous?.transportType != effectiveInput?.transportType || selection != selectedBy {
            routeDidChange?("devicesChanged")
        }
    }

    func prepareForRecording() -> AudioObjectID? {
        refresh()
        return recordingInputOverride?.audioObjectID
    }

    func useSystemDefaultInput() { setPreference(.systemDefault) }
    func pinInputDevice(_ device: AudioInputDevice) { setPreference(.pinned(PinnedAudioInputPreference(device: device))) }
    func isPreferredInput(_ device: AudioInputDevice) -> Bool { preferredPinnedInput?.matches(device) == true }

    private func setPreference(_ newValue: AudioInputPreference) {
        guard (preferencesLoaded || isOffscreen), preference != newValue else { return }
        preference = newValue
        if !isOffscreen { preferenceStore.save(newValue) }
        routeDidChange?("preferenceChanged")
    }

#if DEBUG
    func setFixtureDevices(_ devices: [AudioInputDevice], defaultDeviceID: AudioObjectID) {
        precondition(isOffscreen)
        snapshot = AudioInputDeviceSnapshot(devices: devices, defaultDeviceID: defaultDeviceID)
    }
#endif

    private func readSnapshot() throws -> AudioInputDeviceSnapshot {
        let defaultDeviceID = try defaultInputDeviceID()
        var devices = try allDeviceIDs().compactMap { deviceID -> AudioInputDevice? in
            guard hasInputChannels(deviceID: deviceID) else {
                return nil
            }

            guard let uid = try? deviceUID(for: deviceID) else {
                return nil
            }

            guard let name = try? deviceName(for: deviceID) else {
                return nil
            }

            var propertyAddress = makePropertyAddress(selector: kAudioDevicePropertyTransportType)
            var transportType = kAudioDeviceTransportTypeUnknown
            var dataSize = UInt32(MemoryLayout<UInt32>.size)
            let status = AudioObjectGetPropertyData(deviceID, &propertyAddress, 0, nil, &dataSize, &transportType)
            return AudioInputDevice(
                audioObjectID: deviceID,
                uid: uid,
                name: name,
                transportType: status == noErr ? transportType : kAudioDeviceTransportTypeUnknown
            )
        }

        guard !devices.isEmpty else {
            throw AudioInputDeviceServiceError.unavailable
        }

        devices.sort { lhs, rhs in
            if lhs.audioObjectID == defaultDeviceID {
                return true
            }

            if rhs.audioObjectID == defaultDeviceID {
                return false
            }

            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        return AudioInputDeviceSnapshot(devices: devices, defaultDeviceID: defaultDeviceID)
    }

    func startObserving() {
        guard !isOffscreen else { return }
        deviceListeners.start()
    }

    private func makePropertyAddress(selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func allDeviceIDs() throws -> [AudioObjectID] {
        var propertyAddress = makePropertyAddress(selector: kAudioHardwarePropertyDevices)

        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        )

        guard sizeStatus == noErr else {
            throw AudioInputDeviceServiceError.unableToReadDevices
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var deviceIDs = Array(repeating: AudioObjectID(), count: count)

        let readStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )

        guard readStatus == noErr else {
            throw AudioInputDeviceServiceError.unableToReadDevices
        }

        return deviceIDs
    }

    private func defaultInputDeviceID() throws -> AudioObjectID {
        var propertyAddress = makePropertyAddress(selector: kAudioHardwarePropertyDefaultInputDevice)

        var deviceID = AudioObjectID()
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceID
        )

        guard status == noErr, deviceID != kAudioObjectUnknown else {
            throw AudioInputDeviceServiceError.unableToReadDefaultInput
        }

        return deviceID
    }

    private func deviceName(for deviceID: AudioObjectID) throws -> String {
        var propertyAddress = makePropertyAddress(selector: kAudioObjectPropertyName)

        var name: CFString?
        var dataSize = UInt32(MemoryLayout<CFString?>.size)

        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(
                deviceID,
                &propertyAddress,
                0,
                nil,
                &dataSize,
                pointer
            )
        }

        guard status == noErr, let name else {
            throw AudioInputDeviceServiceError.unableToReadDeviceName
        }

        return name as String
    }

    private func deviceUID(for deviceID: AudioObjectID) throws -> String {
        var propertyAddress = makePropertyAddress(selector: kAudioDevicePropertyDeviceUID)

        var uid: CFString?
        var dataSize = UInt32(MemoryLayout<CFString?>.size)

        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(
                deviceID,
                &propertyAddress,
                0,
                nil,
                &dataSize,
                pointer
            )
        }

        guard status == noErr, let uid else {
            throw AudioInputDeviceServiceError.unableToReadDeviceUID
        }

        return uid as String
    }

    private func hasInputChannels(deviceID: AudioObjectID) -> Bool {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            deviceID,
            &propertyAddress,
            0,
            nil,
            &dataSize
        )

        guard sizeStatus == noErr, dataSize > 0 else {
            return false
        }

        let bufferListPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )

        defer {
            bufferListPointer.deallocate()
        }

        let readStatus = AudioObjectGetPropertyData(
            deviceID,
            &propertyAddress,
            0,
            nil,
            &dataSize,
            bufferListPointer
        )

        guard readStatus == noErr else {
            return false
        }

        let audioBufferList = bufferListPointer.bindMemory(to: AudioBufferList.self, capacity: 1)
        let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
        return buffers.contains { $0.mNumberChannels > 0 }
    }
}
