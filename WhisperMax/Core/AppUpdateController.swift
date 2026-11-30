import Foundation
import Observation
#if !DEBUG
import Sparkle
#endif

struct AvailableAppUpdate: Equatable {
    let version: String
    let releaseNotesURL: URL?
}

#if DEBUG
@MainActor
final class AppUpdateController {
    var isStarted: Bool { false }
    var canCheckForUpdates: Bool { false }
    var availableUpdate: AvailableAppUpdate? { nil }
    func start() {}
    func checkForUpdates() {}
}
#else
@MainActor
@Observable
final class AppUpdateController: NSObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    private static let releaseID = "com.whispermax.app"
    @ObservationIgnored private var standardUpdaterController: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    private(set) var isStarted = false
    private(set) var canCheckForUpdates = false
    private(set) var availableUpdate: AvailableAppUpdate?

    func start() {
        guard standardUpdaterController == nil, Bundle.main.bundleIdentifier == Self.releaseID else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        standardUpdaterController = controller
        isStarted = true
        observations = [
            controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    canCheckForUpdates = standardUpdaterController?.updater.canCheckForUpdates ?? false
                }
            },
        ]
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        standardUpdaterController?.checkForUpdates(nil)
    }

    private func makeAvailableUpdate(from item: SUAppcastItem) -> AvailableAppUpdate {
        let version = item.displayVersionString.isEmpty ? item.versionString : item.displayVersionString
        return AvailableAppUpdate(version: version, releaseNotesURL: item.fullReleaseNotesURL ?? item.releaseNotesURL ?? item.infoURL)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        availableUpdate = makeAvailableUpdate(from: item)
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        availableUpdate = nil
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem,
                 state: SPUUserUpdateState) {
        if choice == .skip, availableUpdate?.version == makeAvailableUpdate(from: updateItem).version {
            availableUpdate = nil
        }
    }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                     state: SPUUserUpdateState) {
        availableUpdate = makeAvailableUpdate(from: update)
    }
}
#endif
