import CoreAudio
import Foundation

enum AudioInputPreference: Codable, Equatable {
    case systemDefault
    case pinned(PinnedAudioInputPreference)
}

struct PinnedAudioInputPreference: Codable, Equatable {
    let uid: String
    let name: String

    init(device: AudioInputDevice) {
        uid = device.uid
        name = device.name
    }

    func matches(_ device: AudioInputDevice) -> Bool { device.uid == uid }

    func resolvedDevice(in devices: [AudioInputDevice]) -> AudioInputDevice? {
        devices.first(where: matches)
    }
}

final class AudioInputPreferenceStore {
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private let decoder = JSONDecoder()

    func load() -> AudioInputPreference {
        do {
            try ModelLocator.prepareDirectories()
            let data = try Data(contentsOf: ModelLocator.audioInputPreferenceFileURL)
            return try decoder.decode(AudioInputPreference.self, from: data)
        } catch {
            return .systemDefault
        }
    }

    func save(_ preference: AudioInputPreference) {
        do {
            try ModelLocator.prepareDirectories()
            let data = try encoder.encode(preference)
            try data.write(to: ModelLocator.audioInputPreferenceFileURL, options: .atomic)
        } catch {
            NSLog("Failed to save input preference: \(error.localizedDescription)")
        }
    }
}
