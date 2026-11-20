import Foundation

struct RecordingCallbackCoordinator {
    private(set) var activeRecordingID: UUID?

    mutating func beginRecording(_ recordingID: UUID) {
        activeRecordingID = recordingID
    }

    func acceptsMeter(for recordingID: UUID) -> Bool {
        activeRecordingID == recordingID
    }

    mutating func abandonRecording(_ recordingID: UUID) {
        guard activeRecordingID == recordingID else { return }
        activeRecordingID = nil
    }
}
