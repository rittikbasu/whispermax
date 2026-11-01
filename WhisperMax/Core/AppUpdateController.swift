import Foundation

struct AvailableAppUpdate: Equatable {
    let version: String
    let releaseNotesURL: URL?
    let isSimulated: Bool
}

@MainActor
final class AppUpdateController {
    var onStateChange: (() -> Void)?

    var canCheckForUpdates: Bool { false }
    var availableUpdate: AvailableAppUpdate? { nil }

    func checkForUpdates() {}
    func refreshState() {}
}
