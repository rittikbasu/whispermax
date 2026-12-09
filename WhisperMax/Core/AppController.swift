import AppKit
import AVFoundation
@_exported import Engine
import Foundation
import Observation

enum RecordingPhase: Equatable {
    case ready
    case starting
    case cancellingStart
    case recording
    case transcribing
    case inserted(InsertionOutcome)
    case error(RecorderIssue)

    var diagnosticName: String {
        switch self {
        case .ready: "ready"
        case .starting: "starting"
        case .cancellingStart: "cancellingStart"
        case .recording: "recording"
        case .transcribing: "transcribing"
        case .inserted: "inserted"
        case .error: "error"
        }
    }

    var canCancelDictation: Bool { self == .starting || self == .recording || self == .transcribing }

    var isInsertedPhase: Bool {
        if case .inserted = self { return true }
        return false
    }

    var noticeDuration: TimeInterval? {
        switch self {
        case .inserted(.copied), .inserted(.pasted): 1
        case .error(.noSpeechDetected): 1.65
        case .inserted(.notLanded), .error: 8
        default: nil
        }
    }

    var dismissesRecorderNotice: Bool {
        switch self {
        case .inserted(.notLanded), .error: true
        default: false
        }
    }
}

enum RecorderIssue: Equatable {
    case microphonePermissionRequired, accessibilityPermissionRequired
    case noSpeechDetected, noSound(String)
    case recordingStartFailed, microphoneDisconnected
    case trialDeliveryFailed
    case recognitionFailed(saved: Bool)
    case modelDownloading(Int), modelUnavailable, unsent(String)
    case generic(String)

    var statusMessage: String {
        switch self {
        case .microphonePermissionRequired: "Allow microphone access."
        case .accessibilityPermissionRequired: "Allow Accessibility access."
        case .noSpeechDetected: "No speech detected."
        case .noSound(let microphone): "No sound from \(microphone)."
        case .microphoneDisconnected: "Microphone disconnected."
        case .recordingStartFailed: "Couldn’t start the microphone."
        case .trialDeliveryFailed: "Text didn’t reach the trial editor."
        case .recognitionFailed(let saved): saved ? "No transcript. Audio saved." : "Couldn’t transcribe the recording."
        case .modelDownloading(let percent): "Downloading the speech model, \(percent)%."
        case .modelUnavailable: "Couldn’t prepare the model."
        case .generic(let message), .unsent(let message): message
        }
    }
}

extension RecorderIssue: Error {
    var diagnosticCase: String {
        switch self {
        case .microphonePermissionRequired: "microphonePermissionRequired"
        case .accessibilityPermissionRequired: "accessibilityPermissionRequired"
        case .noSpeechDetected: "noSpeechDetected"
        case .noSound: "noSound"
        case .recordingStartFailed: "recordingStartFailed"
        case .microphoneDisconnected: "microphoneDisconnected"
        case .trialDeliveryFailed: "trialDeliveryFailed"
        case .recognitionFailed: "recognitionFailed"
        case .modelDownloading: "modelDownloading"
        case .modelUnavailable: "modelUnavailable"
        case .unsent: "unsent"
        case .generic: "generic"
        }
    }

    var safeDiagnosticDescription: String? {
        switch self {
        case .microphonePermissionRequired, .accessibilityPermissionRequired, .noSpeechDetected,
             .recordingStartFailed, .microphoneDisconnected, .trialDeliveryFailed, .recognitionFailed,
             .modelDownloading, .modelUnavailable: statusMessage
        case .noSound, .generic, .unsent: nil
        }
    }
}

enum ModelSetup {
    case idle, preparing, ready, missing, failed
}

enum SidebarSelection: String, CaseIterable {
    case home
    case dictionary
    case settings
}

struct PendingTranscriptDeletion: Equatable {
    let token = UUID()
    var entries: [Library.DeletedTranscript]
    var restoreFailed = false

    var count: Int {
        entries.count
    }

    var title: String {
        if restoreFailed { return count == 1 ? "Couldn’t restore transcript" : "Couldn’t restore \(count) transcripts" }
        return count == 1 ? "Transcript deleted" : "\(count) transcripts deleted"
    }
}

@MainActor
@Observable
final class AppController {
    @ObservationIgnored private lazy var library = Library(directory: libraryDirectory, clock: historyClock)
    @ObservationIgnored private var historyExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var historyExpiry: Date?
    @ObservationIgnored private var pendingClear = false
    private let libraryDirectory: URL
    private let historyClock: @Sendable () -> Date
    private let defaults: UserDefaults
    private let prepareLaunchStorage: () throws -> Void
    private(set) var storageReady: Bool
    private let isRender: Bool
    private var recordingPlayer: AVAudioPlayer?
    private var recordingPlaybackURL: URL?
    private(set) var retryingRecording: UUID?
    private(set) var recognitionRecoveryMessage: String?
    @ObservationIgnored private var recognitionRetryTask: Task<Void, Never>?
    @ObservationIgnored private var recordingPrivacyEpoch = UUID()
    @ObservationIgnored private var shuttingDown = false
    private let wordDictionaryStore: WordDictionaryStore
    @ObservationIgnored private var correctionLearning = CorrectionLearning()
    @ObservationIgnored private var dictionaryLoaded = false
    @ObservationIgnored private var learnedNoticeTask: Task<Void, Never>?
    let audioInput: AudioInputDeviceService
    let permissions: PermissionsManager
    @ObservationIgnored private(set) lazy var onboarding = OnboardingState(
        directory: libraryDirectory, isOffscreen: isRender, permissions: permissions,
        modelReady: { [weak self] in self?.modelSetup == .ready },
        isTrialSaved: { [weak self] id in
            guard let self, storageReady else { return false }
            _ = historyRevision
            return library.entry(id: id) != nil
        }
    )
    let diagnostics: Diagnostics
    private let insertionService: TextInsertionService

    private var transcriptionEngine: NanoEngine? {
        didSet { prepareNameBoost() }
    }
    @ObservationIgnored private var nameBoostPreparation: Task<Void, Never>?
    private var modelPreparationTask: Task<Void, Never>?
    private var dictationTask: Task<Void, Never>?
    @ObservationIgnored private var dictationPasteDispatched = false
    private struct Trigger {
        let id: UUID
        let source: String
        let front: (pid: pid_t?, bundleID: String?)
    }
    @ObservationIgnored private var queuedStart: Trigger?
    @ObservationIgnored private var keepWarmTask: Task<Void, Never>?
    @ObservationIgnored private(set) var panelDictationID: UUID?
    @ObservationIgnored private var loggedPermissions: (MicrophonePermissionState, Bool)?
    @ObservationIgnored private var startedAt: ContinuousClock.Instant?
    private var stopSignal: StopSignal?
    private weak var disconnectedStop: StopSignal?
    private var recordingMicrophoneName: String?
    private var pendingDeleteResetTask: Task<Void, Never>?
    @ObservationIgnored private var deletionNoticeHeld = false
    private var pendingPhaseResetTask: Task<Void, Never>?

    var phase: RecordingPhase = .ready {
        didSet {
            if phase == .starting { recorderRecoveryText = nil }
            if !phase.canCancelDictation, onboarding.taps == 2 { onboarding.taps = 0 }
            pendingPhaseResetTask?.cancel()
            pendingPhaseResetTask = nil
            if let duration = phase.noticeDuration { transitionToReady(after: duration) }
            showLearnedNoticeIfReady()
            phaseDidChange?(phase)
        }
    }

    @ObservationIgnored var launchStorageDidLoad: (() -> Void)?
    var phaseDidChange: ((RecordingPhase) -> Void)?
    var recorderMeterDidChange: (() -> Void)?
    var recorderDidDismiss: (() -> Void)?
    var hotkeyConfigurationDidChange: (() -> Void)?
    var shortcutScopeDidChange: (() -> Void)?

    var modelSetup: ModelSetup = .idle
    private(set) var modelDownload: SpeechModelPackage.Progress?
    private(set) var modelFailure: String?
    private(set) var waitingForModel = false {
        didSet { if oldValue != waitingForModel { phaseDidChange?(phase) } }
    }

    var modelDownloadDetail: String? {
        guard let modelDownload else { return nil }
        let received = (modelDownload.received / 1_000_000).formatted()
        let total = (modelDownload.total / 1_000_000).formatted()
        return "Downloading speech model: \(received) of \(total) MB"
    }

    func beginOnboardingSetup() {
        if modelSetup == .idle { startModelPreparation() }
    }

    func completeOnboarding() {
        guard storageReady, !phase.canCancelDictation, phase != .cancellingStart else { return }
        let completed = onboarding.complete {
            recorderRecoveryText = nil
            sidebarSelection = .home
        }
        guard completed else { return }
        shortcutScopeDidChange?()
        hotkeyConfigurationDidChange?()
    }

    // MARK: - Main State

    var sidebarSelection: SidebarSelection = .home {
        didSet {
            isSearchingHistory = false
            if sidebarSelection != .settings { previousPage = sidebarSelection }
        }
    }
    var isSearchingHistory = false
    @ObservationIgnored var focusSearchField: (() -> Void)?
    private(set) var previousPage: SidebarSelection = .home
    private(set) var waveformLevels: [CGFloat] = [0]
    var recordingDuration: TimeInterval = 0
    private var loadedHistoryCount = 0
    private(set) var historyRevision = 0

    private var canReadHistory: Bool { storageReady && historyRetention != .never }

    var historyCount: Int {
        guard canReadHistory else { return 0 }
        guard let historyExpiry, historyExpiry <= historyClock() else { return loadedHistoryCount }
        return library.count
    }

    func historyEntry(at index: Int) -> TranscriptEntry? {
        _ = historyRevision
        guard canReadHistory else { return nil }
        return library.page(at: index).dropFirst(index % Library.pageSize).first
    }

    func containsHistoryEntry(_ entry: TranscriptEntry) -> Bool { canReadHistory && library.contains(entry) }
    func historyEntry(number: Int) -> TranscriptEntry? { canReadHistory ? library.entry(number: number) : nil }
    func historyIndex(before date: Date) -> Int { canReadHistory ? library.index(before: date) : 0 }
    func searchHistory(_ query: String) async -> [Library.SearchHit] {
        refreshHistoryExpiry()
        guard canReadHistory else { return [] }
        let hits = await library.search(query)
        refreshHistoryExpiry()
        return canReadHistory ? hits : []
    }

    var dailyTotals: [String: DailyTotal] = [:]
    var wordDictionary: [WordDictionaryEntry] = [] {
        didSet { prepareNameBoost() }
    }
    private(set) var learnedNotice: CorrectionLearning.Learned? {
        didSet { phaseDidChange?(phase) }
    }
    var canUndoLearnedCorrection: Bool { learnedNotice != nil && phase == .ready }
    var statusText: String = "Ready when you are"
    let modelDisplayName = "Nano"
    private(set) var historyRetention: HistoryRetention = .forever
    private(set) var historyStorageMessage: String?
    private(set) var historyRetryMessage: String?
    private(set) var dictionaryStorageMessage: String?
    var shortcutModifier: ShortcutModifier = .option {
        didSet {
            if storageReady, !isRender, !loadingShortcut {
                defaults.set(shortcutModifier.rawValue, forKey: "ShortcutModifier")
            }
        }
    }
    private var loadingShortcut = false
    var isRecordingShortcut = false {
        didSet { if isRecordingShortcut { shortcutScopeDidChange?() } }
    }
    private var hotkeyRegistrationFailure = false
    var usesOptionTapShortcut: Bool { permissions.accessibilityGranted }
    var hotkeyDisplay: String {
        permissions.accessibilityGranted ? shortcutModifier.symbol : hotkeyRegistrationFailure ? "Menu Bar" : "⌃⌥⇧ Space"
    }
    var pendingTranscriptDeletion: PendingTranscriptDeletion?
    private(set) var insertionTargetIcon: NSImage?
    private(set) var missedCopyChangeCount: Int?
    private(set) var recorderRecoveryText: String?

    func chooseAudioInput(_ device: AudioInputDevice?) {
        guard storageReady else { return }
        if let device { audioInput.pinInputDevice(device) }
        else { audioInput.useSystemDefaultInput() }
    }

    func setGlobalHotkeyRegistrationFailure(status: Int32?) {
        hotkeyRegistrationFailure = status != nil
    }

    init(
        libraryDirectory: URL = ModelLocator.appSupportDirectory,
        isRender: Bool = false,
        insertionService: TextInsertionService? = nil,
        defaults: UserDefaults = .standard,
        historyClock: @escaping @Sendable () -> Date = { .now },
        prepareLaunchStorage: (() throws -> Void)? = nil
    ) {
        self.libraryDirectory = libraryDirectory
        self.defaults = defaults
        self.historyClock = historyClock
        self.prepareLaunchStorage = prepareLaunchStorage ?? {
            try FileManager.default.createDirectory(at: libraryDirectory, withIntermediateDirectories: true)
        }
        self.storageReady = isRender && prepareLaunchStorage == nil
        self.wordDictionaryStore = WordDictionaryStore(directory: libraryDirectory)
        self.isRender = isRender
        self.diagnostics = Diagnostics(directory: libraryDirectory)
        self.insertionService = insertionService ?? TextInsertionService(isOffscreen: isRender, defaults: defaults)
        self.audioInput = AudioInputDeviceService(isOffscreen: isRender)
        self.permissions = PermissionsManager(isOffscreen: isRender)
        permissions.didRefresh = { [weak self] in self?.permissionsDidRefresh(hadMicrophone: $0, hadAccessibility: $1) }
        audioInput.routeDidChange = { [weak self] reason in
            guard let self else { return }
            self.logRoute(reason, id: self.phase == .starting || self.phase == .recording ? self.panelDictationID : nil)
        }
        audioInput.startObserving()
        permissions.startObserving()
    }

    var canPasteLastTranscript: Bool {
        (onboarding.isComplete || (onboarding.isReady && onboarding.trialSucceeded))
            && permissions.accessibilityGranted && !phase.canCancelDictation
            && phase != .cancellingStart && historyEntry(at: 0) != nil
    }

    func launch() {
        diagnostics.record("launch")
        loggedPermissions = nil
        if isRender && storageReady {
            onboarding.load()
            logPermissions()
        } else if !storageReady, !loadLaunchState() {
            return
        }
        startModelPreparation()
    }

    private func loadLaunchState() -> Bool {
        do {
            try prepareLaunchStorage()
        } catch {
            logPermissions()
            diagnostics.failure("launch", "prepareStorage", "storageUnavailable", error: error)
            modelSetup = .failed
            modelFailure = "Couldn’t prepare local storage. Existing data was kept. Try again."
            NSLog("WhisperMax could not prepare local storage: %@", error.localizedDescription)
            setError("Couldn’t open local storage.")
            return false
        }

        storageReady = true
        onboarding.load()
        audioInput.loadPreference()
        loadingShortcut = true
        shortcutModifier = defaults.string(forKey: "ShortcutModifier").flatMap(ShortcutModifier.init(rawValue:)) ?? .option
        loadingShortcut = false
        loadHistory(defaults: defaults)
        _ = loadDictionary()
        audioInput.refresh()
        permissions.refresh()
        statusText = idleStatusText
        launchStorageDidLoad?()
        return true
    }

    func loadHistory(defaults: UserDefaults) {
        guard storageReady else { return }
        historyRetention = defaults.string(forKey: "HistoryRetention").flatMap(HistoryRetention.init(rawValue:)) ?? .forever
        retryHistoryCleanup()
    }

    private var frontApp: (pid: pid_t?, bundleID: String?) {
#if DEBUG
        if let frontAppFixture { return frontAppFixture() }
#endif
        let app = NSWorkspace.shared.frontmostApplication
        return (app?.processIdentifier, app?.bundleIdentifier)
    }

    private func logTrigger(_ trigger: Trigger, _ action: String, _ disposition: String, _ reason: String? = nil) {
        logTrigger(action, disposition, id: trigger.id, source: trigger.source, front: trigger.front, reason: reason)
    }

    private func logTrigger(_ action: String, _ disposition: String, id: UUID?, source: String,
                            front: (pid: pid_t?, bundleID: String?), reason: String? = nil) {
        diagnostics.record("trigger", id: id, [
            "source": source, "action": action, "phase": phase.diagnosticName, "disposition": disposition,
            "reason": reason, "frontPID": front.pid, "frontBundleID": front.bundleID,
        ])
    }

    func toggleRecording(source: String = "app", shortcutAllowed: Bool = true) async {
        switch phase {
        case .starting:
            cancelRecording(source: source, shortcutAllowed: shortcutAllowed)
        case .recording:
            if shortcutAllowed { stopRecording(source: source) }
            else if let id = panelDictationID {
                logTrigger(Trigger(id: id, source: source, front: frontApp), "stop", "ignored", "shortcutUnavailable")
            }
        default:
            let trigger = Trigger(id: UUID(), source: source, front: frontApp)
            guard shortcutAllowed else { logTrigger(trigger, "start", "ignored", "shortcutUnavailable"); return }
            switch phase {
            case .transcribing where !dictationPasteDispatched:
                logTrigger(trigger, "start", "ignored", "transcribing")
            case .cancellingStart:
                logTrigger(trigger, "start", "ignored", "cancellingStart")
            default:
                if dictationTask == nil {
                    startRecording(trigger)
                } else if queuedStart == nil {
                    queuedStart = trigger
                    logTrigger(trigger, "start", "queued", "finishingPreviousDictation")
                } else {
                    logTrigger(trigger, "start", "ignored", "startAlreadyQueued")
                }
            }
        }
    }

    func startRecording() async {
        startRecording(Trigger(id: UUID(), source: "app", front: frontApp))
    }

    private func startRecording(_ trigger: Trigger) {
        let id = trigger.id
        func reject(_ reason: String, issue: RecorderIssue? = nil) {
            logTrigger(trigger, "start", "ignored", reason)
            if let issue {
                panelDictationID = id
                logFailure("start", reason, issue, id: id)
                setRecorderIssue(issue)
            }
        }
        guard storageReady else { reject("storageUnavailable"); return }
        guard !shuttingDown else { reject("shuttingDown"); return }
        guard dictationTask == nil, retryingRecording == nil, !phase.canCancelDictation, phase != .cancellingStart else {
            reject("busy")
            return
        }
        let editor = onboarding.focusedEditor
        guard onboarding.isComplete || editor != nil else { reject("trialEditorNotFocused"); return }
        if modelSetup == .missing || modelSetup == .failed {
            reject("modelUnavailable", issue: .modelUnavailable)
            return
        }
        if let download = modelDownload {
            reject("modelDownloading", issue: .modelDownloading(Int(download.received * 100 / max(1, download.total))))
            return
        }

        guard permissions.microphoneGranted else { reject("microphonePermissionRequired", issue: .microphonePermissionRequired); return }
        logTrigger(trigger, "start", "accepted")
        panelDictationID = id
        if let engine = transcriptionEngine {
            keepWarmTask = Task { [diagnostics] in
                var runs = 0, firstMs = 0, totalMs = 0
                while !Task.isCancelled {
                    let ms = await engine.warmUp()
                    if runs == 0 { firstMs = ms }
                    runs += 1
                    totalMs += ms
                    // A slow run means something else holds the GPU; back off so warming takes at most a fifth of it.
                    try? await Task.sleep(for: .milliseconds(max(200, 4 * ms)))
                }
                diagnostics.record("warmUp", id: id, ["firstMs": firstMs, "runs": runs, "totalMs": totalMs])
            }
        }
        let trialTarget = onboarding.beginTrial(at: editor)
        if canUndoLearnedCorrection { setLearnedNotice() }
        startedAt = .now
        phase = .starting
        insertionService.corrections.stop()
        statusText = "Starting…"
        let stop = StopSignal()
        stopSignal = stop
        dictationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                keepWarmTask?.cancel()
                onboarding.endTrial()
                dictationTask = nil
                dictationPasteDispatched = false
                stopSignal = nil
                disconnectedStop = nil
                recordingMicrophoneName = nil
                if let queuedStart {
                    self.queuedStart = nil
                    Task { self.startRecording(queuedStart) }
                }
            }
            let pipeline = makeDictation(id: id, stop: stop, trialTarget: trialTarget)
            await finishDictation(pipeline, id: id, until: stop, isTrial: trialTarget != nil)
        }
    }

    private func finishDictation(_ dictation: Dictation<TextInsertionService.Result>, id: UUID, until stop: StopSignal,
                                 isTrial: Bool = false) async {
        var dictation = dictation
        var recognitionIssue: RecorderIssue?
        var noSound = false
        let privacyEpoch = recordingPrivacyEpoch
        var recordingSaved = false
        var failureStage = "recording"
        var failureOperation = "record"
        let keptAtStart = historyRetention != .never
        let record = dictation.record
        dictation.record = { stop in
            // Recording is over, so the GPU is about to transcribe; stop the silent runs that kept it ready.
            defer { self.keepWarmTask?.cancel() }
            let samples = try await record(stop)
            let audible = Self.hasAudibleSamples(samples)
            // Bluetooth microphones start with a moment of true silence.
            noSound = !audible && samples.count >= 24_000
            self.diagnostics.record("recorded", id: id, [
                "audioMs": Int(Double(samples.count) * 1000 / AudioRecorderService.targetSampleRate),
                "silenceVerdict": audible ? "audible" : noSound ? "noSound" : "tooShort",
            ])
            return audible ? samples : []
        }
        let transcribe = dictation.transcribe
        // Set once an early save was attempted, even if storage queued it, so success and cancel always clean up.
        var keptEarly = false
        dictation.transcribe = { samples in
            guard !samples.isEmpty else { return "" }
            failureStage = "transcription"
            failureOperation = "infer"
            // A crash or hang while transcribing would lose a long recording; keep it until the text is back.
            if samples.count >= Self.keepEarlySamples, keptAtStart, privacyEpoch == self.recordingPrivacyEpoch, self.canReadHistory {
                keptEarly = true
                _ = self.library.keepRecognitionRecording(samples, id: id, at: self.historyClock())
            }
            do {
                let text = try await transcribe(samples)
                failureStage = "insertion"
                failureOperation = "deliverText"
                self.discardEarlyRecording(keptEarly, id: id)
                return text
            } catch {
                if error is CancellationError || Task.isCancelled { self.discardEarlyRecording(keptEarly, id: id) }
                throw error
            }
        }
        dictation.recognitionFailed = { samples in
            let canKeep = keptAtStart && privacyEpoch == self.recordingPrivacyEpoch
            // History may have been turned off or cleared while this ran; only report what is really on disk.
            if keptEarly, !canKeep { self.discardEarlyRecording(true, id: id) }
            let keptStill = keptEarly && canKeep && self.library.recognitionRecordings().contains { $0.id == id }
            let saved = keptStill || (canKeep && self.saveRecognitionRecording(samples, id: id, at: self.historyClock()))
            recordingSaved = saved
            if keptStill { self.updateHistoryStorageStatus() }
            if !saved, canKeep {
                recognitionIssue = .generic("Couldn’t transcribe or save the recording.")
            } else {
                recognitionIssue = .recognitionFailed(saved: saved)
            }
        }
        do {
            guard let insertion = try await dictation.run(until: stop) else {
                try Task.checkCancellation()
                let issue: RecorderIssue
                if disconnectedStop === stop { issue = .microphoneDisconnected }
                else if noSound { issue = .noSound(recordingMicrophoneName ?? "the microphone") }
                else { issue = .noSpeechDetected }
                logFailure("recognition", "checkSpeech", issue, id: id)
                setRecorderIssue(issue)
                return
            }
            if Task.isCancelled { returnToIdle(); return }
            if isTrial, insertion.landing != .landed {
                logFailure("insertion", "verifyTrialDelivery", .trialDeliveryFailed, id: id)
                setRecorderIssue(.trialDeliveryFailed)
                return
            }
            insertionTargetIcon = insertion.appIcon
            missedCopyChangeCount = insertion.copiedOriginalAt
            switch insertion.landing {
            case .landed, .unknown: statusText = "Pasted"
            case .copied: statusText = "Copied"
            case .notLanded: statusText = "Didn't land."
            }
            phase = .inserted(insertion.outcome)
        } catch is CancellationError {
            returnToIdle()
        } catch {
            if Task.isCancelled { returnToIdle(); return }
            let issue = recognitionIssue ?? (error as? RecorderIssue) ?? .generic("Couldn’t finish the dictation.")
            switch error as? RecorderIssue {
            case .modelUnavailable: failureOperation = "waitForModel"
            case .microphonePermissionRequired: failureOperation = "authorizeMicrophone"
            case .microphoneDisconnected: failureOperation = "captureInput"
            default: break
            }
            if let insertion = error as? TextInsertionService.Failure {
                insertion.log(to: diagnostics, id: id)
                setRecorderIssue(insertion.issue)
            } else {
                if issue != .recordingStartFailed {
                    logFailure(failureStage, failureOperation, issue, id: id, error: error, recordingSaved: recordingSaved)
                }
                setRecorderIssue(issue)
            }
        }
    }

    private func makeDictation(id: UUID, stop: StopSignal? = nil,
                               trialTarget: (() -> NSTextView?)? = nil) -> Dictation<TextInsertionService.Result> {
        let privacyEpoch = recordingPrivacyEpoch
        let keptAtStart = historyRetention != .never
        let canSend: (() -> Bool)? = trialTarget == nil ? { self.permissions.isAccessibilityTrusted } : nil
        return Dictation(
            record: { signal in
#if DEBUG
                if self.trialSpeechFixture != nil {
                    self.receiveRecorderMeter(level: 0.25, duration: 1, for: signal)
                    await signal.wait()
                    return Array(repeating: 0.25, count: 16_000)
                }
#endif
                return try await self.record(until: signal, id: id, expandAccessibility: trialTarget == nil)
            },
            transcribe: { samples in
                let waitingSince = ContinuousClock.now
                do {
                    let showWaitAt = ContinuousClock.now + .seconds(2)
                    defer { self.waitingForModel = false }
                    while self.modelPreparationTask != nil {
                        if ContinuousClock.now > showWaitAt { self.waitingForModel = true }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                }
#if DEBUG
                if self.modelSetup == .ready, let speech = self.trialSpeechFixture { return try await speech() }
#endif
                guard let engine = self.transcriptionEngine else { throw RecorderIssue.modelUnavailable }
                try Task.checkCancellation()
                return try await engine.transcribe(samples: samples, terms: self.wordDictionary.map(\.text),
                    diagnostics: self.diagnostics, id: id, source: "dictation",
                    modelWaitMs: Int(waitingSince.duration(to: .now) / .milliseconds(1)))
            },
            polish: { self.polishAndLog($0, id: id) },
            insert: {
                let accessibilityOff = RecorderIssue.unsent("Accessibility is off. Text wasn’t sent.")
                guard canSend?() != false else {
                    throw TextInsertionService.Failure(operation: "checkAccessibility", issue: accessibilityOff)
                }
                do {
                    return try await self.insertionService.insert($0, dictionary: self.wordDictionary,
                        learningLog: self.libraryDirectory == ModelLocator.appSupportDirectory,
                        diagnostics: self.diagnostics, id: id, source: "dictation", stoppedAt: stop?.firedAt,
                        mayPaste: canSend,
                        localEditor: trialTarget, onPasteDispatched: {
                        if let stop, self.stopSignal === stop { self.dictationPasteDispatched = true }
                    }, onCorrection: { [weak self] candidates, previous in
                        self?.observeCorrection(candidates, replacing: previous)
                    })
                } catch var failure as TextInsertionService.Failure {
                    if trialTarget != nil { failure.issue = .trialDeliveryFailed }
                    else if canSend?() == false { failure.issue = accessibilityOff }
                    else { failure.issue = .unsent("Text wasn’t sent.") }
                    throw failure
                }
            },
            save: { samples, _, text, insertion in
                if !text.isEmpty {
                    let retained = keptAtStart && privacyEpoch == self.recordingPrivacyEpoch
                        && self.historyRetention != .never
                    if !retained, !Task.isCancelled,
                       insertion == nil || (insertion?.landing == .notLanded && insertion?.copiedOriginalAt == nil) {
                        self.recorderRecoveryText = text
                    }
                    let entry = TranscriptEntry(
                        id: id,
                        text: text,
                        createdAt: Date(),
                        duration: Double(samples.count) / AudioRecorderService.targetSampleRate,
                        outcome: insertion?.outcome ?? .notSent,
                        insertionTargetName: insertion?.appName,
                        insertionTargetBundleIdentifier: insertion?.bundleID,
                        modelName: self.modelDisplayName
                    )
                    self.saveDictation(entry, retainingText: retained)
                    if trialTarget != nil, insertion?.landing == .landed, !Task.isCancelled {
                        self.onboarding.recordVerifiedDelivery(id: id, retained: retained)
                    }
                } else {
                    self.retryHistoryCleanup()
                }
            }
        )
    }

    private static func hasAudibleSamples(_ samples: [Float]) -> Bool {
        // Skip samples that could not produce a nonzero value in the retained PCM recording.
        samples.contains { $0.isFinite && abs($0) >= 1.0 / 32_768 }
    }

    private func prepareNameBoost() {
        nameBoostPreparation?.cancel()
        nameBoostPreparation = transcriptionEngine.map { engine in
            let terms = wordDictionary.map(\.text)
            return Task { await engine.prepareNameBoost(terms: terms) }
        }
    }

    private func loadDictionary() -> Bool {
        guard storageReady else { return false }
        if dictionaryLoaded { return true }
        do {
            let state = try wordDictionaryStore.load()
            wordDictionary = state.entries
            correctionLearning = state.learning
            dictionaryLoaded = true
            dictionaryStorageMessage = nil
            return true
        } catch {
            dictionaryStorageMessage = "Could not load the dictionary. Changes were not saved."
            return false
        }
    }

    private func saveDictionary(_ entries: [WordDictionaryEntry], learning: CorrectionLearning? = nil) -> Bool {
        let learning = learning ?? correctionLearning
        do {
            try wordDictionaryStore.save(.init(entries: entries, learning: learning))
            wordDictionary = entries
            correctionLearning = learning
            dictionaryStorageMessage = nil
            return true
        } catch {
            dictionaryStorageMessage = "Could not save dictionary changes. Try again."
            return false
        }
    }

    @discardableResult
    func observeCorrection(_ candidates: [CorrectionCandidate], replacing previous: CorrectionLearning.Learned? = nil)
        -> (CorrectionLearning.Learned?, CorrectionLearning.Counts)? {
        guard (previous != nil || !candidates.isEmpty), loadDictionary() else { return nil }
        var learning = correctionLearning, entries = wordDictionary
        var counts: CorrectionLearning.Counts?
        if let previous { learning.undo(previous, dictionary: &entries, block: false) }
        let learned = learning.observe(candidates, at: .now, isKnown: { word in
            NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: "en_US", wrap: false,
                                                inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }, dictionary: &entries, report: { counts = $0 })
        if previous != nil || learned != nil || (counts?.healed ?? 0) > 0 {
            guard saveDictionary(entries, learning: learning) else { return nil }
            if previous != nil || learned != nil { setLearnedNotice(learned) }
        }
        return counts.map { (learned, $0) }
    }

    private func showLearnedNoticeIfReady() {
        guard canUndoLearnedCorrection, learnedNoticeTask == nil else { return }
        learnedNoticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.setLearnedNotice()
        }
    }

    private func setLearnedNotice(_ learned: CorrectionLearning.Learned? = nil) {
        learnedNoticeTask?.cancel()
        learnedNoticeTask = nil
        if learnedNotice !== learned { learnedNotice = learned }
        showLearnedNoticeIfReady()
    }

    func undoLearnedCorrection() {
        guard canUndoLearnedCorrection, let learnedNotice else { return }
        var learning = correctionLearning
        var entries = wordDictionary
        learning.undo(learnedNotice, dictionary: &entries)
        guard saveDictionary(entries, learning: learning) else { return }
        insertionService.corrections.didUndo(learnedNotice)
        setLearnedNotice()
    }

#if DEBUG
    func runRecorderInsertionFixture(text: String, trialTarget: (() -> NSTextView?)? = nil) async {
        await runRecorderRecognitionFixture(samples: Array(repeating: 0.25, count: 16_000), trialTarget: trialTarget) { _ in text }
    }

    func runRecorderRecognitionFixture(samples: [Float], trialTarget: (() -> NSTextView?)? = nil,
                                       recognize: @escaping ([Float]) async throws -> String) async {
        let id = UUID()
        panelDictationID = id
        var pipeline = makeDictation(id: id, trialTarget: trialTarget)
        pipeline.record = { _ in samples }
        pipeline.transcribe = recognize
        recordingMicrophoneName = audioInput.effectiveInput?.name
        defer { recordingMicrophoneName = nil }
        phase = .transcribing
        await finishDictation(pipeline, id: id, until: StopSignal(), isTrial: trialTarget != nil)
    }

    func finishRecorderCancellationFixture() { returnToIdle() }

    func checkRecorderMeterFixture(firstFrame: (ContinuousClock.Instant) -> Void) {
        let stop = StopSignal()
        stopSignal = stop
        phase = .starting
        receiveRecorderMeter(level: 1, duration: 10, for: StopSignal())
        precondition(phase == .starting)
        let started = ContinuousClock.now
        receiveRecorderMeter(level: 0.73, duration: 11.98, for: stop)
        precondition(phase == .recording)
        firstFrame(started)
        stopRecording()
        receiveRecorderMeter(level: 0.95, duration: 12.01, for: stop)
        precondition(phase == .transcribing && recordingDuration == 11.98)
        cancelRecording()
        precondition(phase == .cancellingStart)
        stopSignal = nil
        returnToIdle()
    }

    func showRecorderLearningFixture() {
        let candidates = corrections(from: "Please call Brynloe today.", to: "Please call Brynlow today.")
        observeCorrection(candidates)
        precondition(learnedNotice?.pairs == candidates.map(\.pair) && wordDictionary.contains { $0.text == "Brynlow" })
    }

    func showRecorderMissFixture(clipboardCount: Int) {
        missedCopyChangeCount = clipboardCount
        phase = .inserted(.notLanded)
    }

    func runDelayedPhaseResetIntegrationCheck() async -> Bool {
        let oldError = RecorderIssue.generic("Earlier test state")
        let currentError = RecorderIssue.generic("Current test state")
        phase = .error(oldError)
        transitionToReady(after: 0.02)
        phase = .error(currentError)
        transitionToReady(after: 0.2)

        try? await Task.sleep(for: .milliseconds(60))
        let currentErrorWasPreserved = phase == .error(currentError)
        try? await Task.sleep(for: .milliseconds(180))
        return currentErrorWasPreserved && phase == .ready
    }
#endif

    func stopRecording(source: String = "app") {
        guard let stopSignal, phase == .recording || (phase == .starting && disconnectedStop === stopSignal) else { return }
        stopSignal.fire()
        logStopOrCancel("stop", source: source)
        statusText = "Transcribing locally…"
        phase = .transcribing
    }

    func dismissRecorderNotice() {
        guard phase.dismissesRecorderNotice else { return }
        if let queuedStart { logTrigger(queuedStart, "start", "ignored", "queueCancelled") }
        queuedStart = nil
        recorderDidDismiss?()
        returnToIdle()
    }

    func prepareTrialRetry() {
        recorderDidDismiss?()
        returnToIdle(keepingRecovery: true)
    }

    func cancelRecording(source: String = "app", shortcutAllowed: Bool = true) {
        guard shortcutAllowed else {
            if let id = panelDictationID {
                logTrigger(Trigger(id: id, source: source, front: frontApp), "cancel", "ignored", "shortcutUnavailable")
            }
            return
        }
        if let queuedStart { logTrigger(queuedStart, "start", "ignored", "queueCancelled") }
        queuedStart = nil
        guard phase.canCancelDictation else { return }
        logStopOrCancel("cancel", source: source)
        phase = .cancellingStart
        dictationTask?.cancel()
    }

    func copyRecorderRecovery() {
        guard let recorderRecoveryText else { return }
        if insertionService.copyRecovery(recorderRecoveryText) {
            self.recorderRecoveryText = nil
            dismissRecorderNotice()
        } else if case .error(.unsent) = phase {
            setRecorderIssue(.unsent("Couldn’t copy the transcript."))
        }
    }

    func clearHistory() {
        guard storageReady else { return }
        // A dictation still transcribing must not write its audio back after the clear.
        recordingPrivacyEpoch = UUID()
        clearHistorySession()
        pendingClear = !library.clearHistory()
        historyStorageMessage = nil
        updateHistoryStorageStatus()
    }

    func setHistoryRetention(_ retention: HistoryRetention, defaults: UserDefaults? = nil) {
        guard storageReady else { return }
        historyRetention = retention
        (defaults ?? self.defaults).set(retention.rawValue, forKey: "HistoryRetention")
        discardPendingDeletion()
        if retention == .never {
            pendingClear = false
            recordingPrivacyEpoch = UUID()
            clearHistorySession()
        }
        retryHistoryCleanup()
    }

    private func clearHistorySession() {
        discardPendingDeletion()
        recognitionRetryTask?.cancel()
        recognitionRecoveryMessage = nil
        recorderRecoveryText = nil
        switch phase {
        case .error(.unsent), .inserted(.notLanded), .error(.recognitionFailed(saved: true)): dismissRecorderNotice()
        default: break
        }
        recordingPlayer?.stop()
        recordingPlayer = nil
        recordingPlaybackURL = nil
    }

    func retryHistoryCleanup() {
        guard storageReady else { return }
        if pendingClear { clearHistory() }
        else {
            library.prune(retention: historyRetention)
            updateHistoryStorageStatus()
        }
    }

    func saveDictation(_ entry: TranscriptEntry, now: Date? = nil, retainingText: Bool = true) {
        guard storageReady else { return }
        library.append(entry, retention: historyRetention, now: now, retainingText: retainingText)
        updateHistoryStorageStatus()
    }

    private static let keepEarlySamples = Int(AudioRecorderService.targetSampleRate) * 30

    private func discardEarlyRecording(_ kept: Bool, id: UUID) {
        guard kept else { return }
        library.discardRecognitionRecording(id: id)
        updateHistoryStorageStatus() // the prune may have saved queued text or hit a cleanup failure
    }

    private func saveRecognitionRecording(_ samples: [Float], id: UUID, at date: Date) -> Bool {
        guard canReadHistory else { return false }
        let saved = library.keepRecognitionRecording(samples, id: id, at: date)
        updateHistoryStorageStatus()
        return saved
    }

    private var loadedRecognitionRecordings: [RecognitionRecording] = []

    var recognitionRecordings: [RecognitionRecording] {
        guard canReadHistory else { return [] }
        guard let historyExpiry, historyExpiry <= historyClock() else { return loadedRecognitionRecordings }
        return loadedRecognitionRecordings.filter { library.keepsText(createdAt: $0.createdAt) }
    }

    private func updateRecognitionRecordings() {
        let recordings = canReadHistory ? library.recognitionRecordings() : []
        if let url = recordingPlaybackURL,
           !FileManager.default.fileExists(atPath: url.path) || !canReadHistory {
            recordingPlayer?.stop()
            recordingPlayer = nil
            recordingPlaybackURL = nil
        }
        if loadedRecognitionRecordings != recordings { loadedRecognitionRecordings = recordings }
    }

    private func updateHistoryStorageStatus() {
        loadedHistoryCount = canReadHistory ? library.count : 0
        historyRevision += 1
        updateRecognitionRecordings()
        dailyTotals = library.totals()
        scheduleHistoryExpiry()
        let cleanupMessage: String? = if pendingClear { "Could not clear history. History may still be on this Mac." }
            else if library.cleanupFailed && historyRetention == .never { "History is hidden. Could not finish erasing history and recordings." }
            else if library.cleanupFailed { "Could not finish history cleanup." }
            else { nil }
        let messages = [cleanupMessage, library.appendFailed ? "Could not save the transcript." : nil].compactMap { $0 }
        historyRetryMessage = messages.isEmpty ? nil : messages.joined(separator: " ")
    }

    private func scheduleHistoryExpiry() {
        let deadline = canReadHistory ? library.nextExpiry(alsoKeeping: pendingTranscriptDeletion?.entries ?? []) : nil
        guard deadline != historyExpiry else { return }
        historyExpiryTask?.cancel()
        historyExpiry = deadline
        historyExpiryTask = deadline.map { deadline in
            Task { @MainActor [weak self] in
                guard let delay = self.map({ deadline.timeIntervalSince($0.historyClock()) }) else { return }
                try? await Task.sleep(for: .seconds(max(0, delay)))
                guard !Task.isCancelled else { return }
                self?.refreshHistoryExpiry(clockChanged: true)
            }
        }
    }

    func refreshHistoryExpiry(clockChanged: Bool = false) {
        guard storageReady, clockChanged || historyExpiry.map({ $0 <= historyClock() }) == true else { return }
        let deadline = historyExpiry
        historyExpiryTask?.cancel()
        historyExpiryTask = nil
        historyExpiry = nil
        library.expireHistory(scheduledFor: deadline)
        _ = discardExpiredUndoEntries()
        updateHistoryStorageStatus()
    }

    private func discardExpiredUndoEntries() -> Bool {
        guard let deletion = pendingTranscriptDeletion else { return false }
        let kept = deletion.entries.filter { library.keepsText(createdAt: $0.createdAt) }
        let expired = deletion.count - kept.count
        guard expired > 0 else { return false }
        if kept.isEmpty { discardPendingDeletion() }
        else { pendingTranscriptDeletion?.entries = kept }
        historyStorageMessage = expired == 1 ? "A deleted transcript expired and can’t be restored."
            : "\(expired) deleted transcripts expired and can’t be restored."
        return true
    }

    func canAddWordDictionaryEntry(_ rawText: String) -> Bool {
        let normalized = normalizedDictionaryTerm(rawText)
        guard !normalized.isEmpty else {
            return false
        }

        return !containsWordDictionaryEntry(normalized)
    }

    func containsWordDictionaryEntry(_ rawText: String) -> Bool {
        let normalized = normalizedDictionaryTerm(rawText)
        guard !normalized.isEmpty else {
            return false
        }

        return wordDictionary.contains {
            $0.text.compare(normalized, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
    }

    func addWordDictionaryEntry(_ rawText: String) {
        let normalized = normalizedDictionaryTerm(rawText)
        guard loadDictionary(), canAddWordDictionaryEntry(normalized) else {
            return
        }

        _ = saveDictionary(wordDictionary + [WordDictionaryEntry(id: UUID(), text: normalized, createdAt: Date())])
    }

    @discardableResult
    func updateDictionaryEntry(_ id: UUID, word: String? = nil, forms: [String]? = nil) -> Bool {
        guard loadDictionary(), let index = wordDictionary.firstIndex(where: { $0.id == id }) else { return false }
        let entry = wordDictionary[index]
        let word = word.map(normalizedDictionaryTerm) ?? entry.text
        guard !word.isEmpty, !wordDictionary.contains(where: {
            $0.id != id && $0.text.compare(word, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) else { return false }
        var entries = wordDictionary
        entries[index] = WordDictionaryEntry(
            id: id, text: word, createdAt: entry.createdAt,
            heardAs: forms ?? entry.heardAs, learnedAt: entry.learnedAt, automaticallyAdded: false
        )
        var learning = correctionLearning
        if let forms {
            for form in entry.heardAs ?? [] where !forms.contains(form) {
                learning.setBlocked(true, heard: form, preferred: entry.text)
            }
            for form in forms where entry.heardAs?.contains(form) != true {
                learning.setBlocked(false, heard: form, preferred: word)
            }
        }
        return saveDictionary(entries, learning: learning)
    }

    func fixWord(in entry: TranscriptEntry, range: NSRange, replacement: String) -> String? {
        let word = normalizedDictionaryTerm(replacement)
        guard storageReady, !word.isEmpty, let range = Range(range, in: entry.text), !range.isEmpty, library.contains(entry) else {
            return "This transcript changed. Cancel and select the words again."
        }
        guard loadDictionary() else { return "Could not load the dictionary. The transcript was not changed." }
        var corrected = entry.text
        corrected.replaceSubrange(range, with: word)
        var entries = wordDictionary
        let heard = String(entry.text[range])
        recordCorrection(word, for: heard, in: &entries, at: Date())
        var learning = correctionLearning
        learning.setBlocked(false, heard: heard, preferred: word)
        guard saveDictionary(entries, learning: learning) else { return "Could not save to Dictionary. The transcript was not changed." }
        guard library.change(entry, text: corrected) else {
            return "Saved to Dictionary. Could not update this transcript. Try again."
        }
        historyStorageMessage = nil
        updateHistoryStorageStatus()
        return nil
    }

    func playRecognitionRecording(_ recording: RecognitionRecording) {
        guard canReadHistory, let url = library.recognitionRecordingURL(recording) else {
            recognitionRecoveryMessage = "This recording is no longer available."
            updateRecognitionRecordings()
            return
        }
        recordingPlayer?.stop()
        recordingPlayer = try? AVAudioPlayer(contentsOf: url)
        recordingPlaybackURL = recordingPlayer?.play() == true ? url : nil
        recognitionRecoveryMessage = recordingPlaybackURL == url ? nil : "Couldn’t play the recording."
    }

    func deleteRecognitionRecording(_ recording: RecognitionRecording) {
        guard canReadHistory else { return }
        if retryingRecording == recording.id { recognitionRetryTask?.cancel() }
        recognitionRecoveryMessage = library.deleteRecognitionRecording(recording) ? nil : "Couldn’t delete the recording."
        updateHistoryStorageStatus()
    }

    var canRetryRecognition: Bool {
        !shuttingDown && retryingRecording == nil && dictationTask == nil && !phase.canCancelDictation && phase != .cancellingStart
    }

    func cancelRecognitionRetry() { recognitionRetryTask?.cancel() }

    func retryRecognition(_ recording: RecognitionRecording) {
        guard canReadHistory, canRetryRecognition, library.recognitionRecordingURL(recording) != nil else { return }
        recognitionRecoveryMessage = nil
        if library.hasPendingRecognitionRetry(recording) {
            retryHistoryCleanup()
            return
        }
        let recognize: (([Float]) async throws -> String)? = transcriptionEngine.map { engine in
            { samples in try await engine.transcribe(samples: samples, terms: self.wordDictionary.map(\.text),
                                                    diagnostics: self.diagnostics, id: recording.id, source: "retry", modelWaitMs: 0) }
        }
#if DEBUG
        let speech = retryRecognitionFixture ?? recognize
#else
        let speech = recognize
#endif
        guard let speech else {
            logFailure("transcription", "getModel", .modelUnavailable, id: recording.id, recordingSaved: true)
            recognitionRecoveryMessage = "The speech model isn’t ready. Try again when it’s ready."
            return
        }
        retryingRecording = recording.id
        let isTrial = !onboarding.isComplete
        var trialTarget: (() -> NSTextView?)?
        if isTrial {
            if let editor = onboarding.editor {
                editor.window?.makeFirstResponder(editor)
                if onboarding.focusedEditor === editor { trialTarget = onboarding.beginTrial(at: editor) }
            }
            guard trialTarget != nil else {
                retryingRecording = nil
                recognitionRecoveryMessage = "The trial field isn’t focused. Try again."
                return
            }
        }
        recognitionRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if trialTarget != nil { self.onboarding.endTrial() }
                self.retryingRecording = nil
                self.recognitionRetryTask = nil
            }
            guard self.canReadHistory, let url = self.library.recognitionRecordingURL(recording) else { return }
            var operation = "readRecording"
            do {
                try Task.checkCancellation()
                let samples = try Self.readRecognitionSamples(at: url)
                operation = "infer"
                let text = self.polishAndLog(try await speech(samples), id: recording.id)
                try Task.checkCancellation()
                guard self.library.recognitionRecordingURL(recording) != nil else { return }
                guard !text.isEmpty else {
                    self.logFailure("transcription", "checkSpeech", .noSpeechDetected, id: recording.id, recordingSaved: true)
                    self.recognitionRecoveryMessage = "No speech detected. The recording is still saved."
                    return
                }
                if let trialTarget {
                    let delivery: TextInsertionService.Result?
                    do {
                        delivery = try await self.insertionService.insert(text, dictionary: self.wordDictionary,
                            diagnostics: self.diagnostics, id: recording.id, source: "retry",
                            localEditor: { self.library.recognitionRecordingURL(recording) != nil ? trialTarget() : nil })
                    } catch let failure as TextInsertionService.Failure {
                        failure.log(to: self.diagnostics, id: recording.id, recordingSaved: true)
                        delivery = nil
                    }
                    try Task.checkCancellation()
                    guard self.library.recognitionRecordingURL(recording) != nil else { return }
                    guard delivery?.landing == .landed else {
                        if delivery != nil {
                            self.logFailure("insertion", "verifyTrialDelivery", .trialDeliveryFailed, id: recording.id, recordingSaved: true)
                        }
                        self.recognitionRecoveryMessage = "Couldn’t put the transcript in the trial field. Try again."
                        return
                    }
                    self.onboarding.recordVerifiedDelivery(id: recording.id, retained: true)
                }
                _ = self.library.finishRecognitionRecording(recording, text: text,
                    duration: Double(samples.count) / AudioRecorderService.targetSampleRate, modelName: self.modelDisplayName)
                self.updateHistoryStorageStatus()
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                self.logFailure("transcription", operation, .recognitionFailed(saved: true), id: recording.id,
                                error: error, recordingSaved: self.library.recognitionRecordingURL(recording) != nil)
                self.recognitionRecoveryMessage = "Couldn’t transcribe. The recording is still saved."
            }
        }
    }

    private static func readRecognitionSamples(at url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0, let capacity = AVAudioFrameCount(exactly: file.length),
              file.processingFormat.sampleRate == AudioRecorderService.targetSampleRate,
              file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?.pointee, buffer.frameLength > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    func deleteWordDictionaryEntry(_ entry: WordDictionaryEntry) {
        guard loadDictionary(), let current = wordDictionary.first(where: { $0.id == entry.id }) else { return }
        var learning = correctionLearning
        for form in current.heardAs ?? [] { learning.setBlocked(true, heard: form, preferred: current.text) }
        _ = saveDictionary(wordDictionary.filter { $0.id != entry.id }, learning: learning)
    }

    func deleteEntry(_ entry: TranscriptEntry) {
        guard storageReady else { return }
        guard let deletion = library.delete(entry) else {
            historyStorageMessage = "Could not delete the transcript. Try again."
            return
        }
        historyStorageMessage = nil
        pendingTranscriptDeletion = PendingTranscriptDeletion(entries: (pendingTranscriptDeletion?.entries ?? []) + [deletion])
        updateHistoryStorageStatus()
        schedulePendingDeletionDismissal()
    }

    func undoPendingDeletion() {
        guard storageReady else { return }
        let expired = discardExpiredUndoEntries()
        guard let pendingTranscriptDeletion else { scheduleHistoryExpiry(); return }
        guard library.restore(pendingTranscriptDeletion.entries) else {
            pendingDeleteResetTask?.cancel()
            pendingDeleteResetTask = nil
            self.pendingTranscriptDeletion?.restoreFailed = true
            return
        }
        if !expired { historyStorageMessage = nil }
        discardPendingDeletion()
        updateHistoryStorageStatus()
    }

    func copy(_ entry: TranscriptEntry) -> Bool {
        guard !isRender, canReadHistory, library.keepsText(createdAt: entry.createdAt) else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(entry.text, forType: .string)
    }

    /// Pastes the last transcript into the focused app again (Control + Command + V).
    func pasteLastTranscript(source: String = "app") {
        refreshHistoryExpiry()
        permissions.refresh()
        let front = frontApp
        guard canPasteLastTranscript else {
            logTrigger("pasteLast", "ignored", id: nil, source: source, front: front, reason: "pasteLastUnavailable")
            return
        }
        Task { @MainActor in
            refreshHistoryExpiry()
            guard canPasteLastTranscript, permissions.isAccessibilityTrusted, let entry = historyEntry(at: 0) else {
                logTrigger("pasteLast", "ignored", id: nil, source: source, front: front, reason: "pasteLastUnavailable")
                return
            }
            logTrigger("pasteLast", "accepted", id: entry.id, source: source, front: front)
            let trialEditor: (() -> NSTextView?)? = if !onboarding.isComplete {
                { self.containsHistoryEntry(entry) ? self.onboarding.focusedEditor : nil }
            } else { nil }
            do {
                _ = try await insertionService.insert(entry.text, dictionary: wordDictionary,
                    diagnostics: diagnostics, id: entry.id, source: "paste-last", mayPaste: {
                        self.permissions.isAccessibilityTrusted && self.containsHistoryEntry(entry)
                    }, localEditor: trialEditor)
            } catch let failure as TextInsertionService.Failure {
                failure.log(to: diagnostics, id: entry.id)
            } catch {}
        }
    }

    private func discardPendingDeletion() {
        pendingDeleteResetTask?.cancel()
        pendingDeleteResetTask = nil
        pendingTranscriptDeletion = nil
        deletionNoticeHeld = false
    }

    func holdDeletionNotice(_ held: Bool) {
        guard pendingTranscriptDeletion != nil, held != deletionNoticeHeld else { return }
        deletionNoticeHeld = held
        guard pendingDeleteResetTask != nil else { return } // A failed restore stays available for Retry.
        if held { pendingDeleteResetTask?.cancel() }
        else { schedulePendingDeletionDismissal() }
    }

    private func schedulePendingDeletionDismissal() {
        pendingDeleteResetTask?.cancel()
        pendingDeleteResetTask = Task { @MainActor [weak self] in
            guard self?.deletionNoticeHeld == false else { return }
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else {
                return
            }

            self?.discardPendingDeletion()
            self?.scheduleHistoryExpiry()
        }
    }

    private func normalizedDictionaryTerm(_ rawText: String) -> String {
        rawText.replacingOccurrences(
            of: "\\s+",
            with: " ",
            options: .regularExpression
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func record(until stop: StopSignal, id: UUID, expandAccessibility: Bool) async throws -> [Float] {
        let authorized = await permissions.authorizeRecording()
        try Task.checkCancellation()
        guard authorized else { throw RecorderIssue.microphonePermissionRequired }

        recordingDuration = 0
        if expandAccessibility { insertionService.wakeFrontmostApp() }
        waveformLevels = [0]
        let recorder = try await startRecorderWithRecovery(until: stop, id: id)

        await stop.wait()
        if Task.isCancelled {
            recorder.cancel()
            throw CancellationError()
        }

        let samples = recorder.stop()
        if samples.isEmpty, disconnectedStop === stop { throw RecorderIssue.microphoneDisconnected }
        return samples
    }

    private func startRecorderWithRecovery(until stop: StopSignal, id: UUID) async throws -> AudioRecorderService {
        var attempt = 0
        var retryDelayMilliseconds = 120

        while true {
            try Task.checkCancellation()
            let deviceID = audioInput.prepareForRecording()
            logRoute(attempt == 0 ? "recordingStart" : "recordingRetry", id: id)
            let microphoneName = audioInput.effectiveInput?.name
            let recorder = AudioRecorderService(
                deviceID: deviceID,
                onDeviceLost: { [weak self] in self?.recorderDeviceLost(for: stop) }
            ) { [weak self] level, duration in
                self?.receiveRecorderMeter(level: CGFloat(level), duration: duration, for: stop)
            }
            do {
                try await recorder.start(until: stop)
                recordingMicrophoneName = microphoneName
                return recorder
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                let recorderError = error as? AudioRecorderService.RecorderError
                let issue: RecorderIssue = disconnectedStop === stop ? .microphoneDisconnected : .recordingStartFailed
                diagnostics.failure("recording", recorderError?.operation ?? "startInput", issue.diagnosticCase,
                    id: id, error: recorderError?.underlying ?? error, safeDescription: recorderError?.errorDescription)
                if issue == .microphoneDisconnected { throw issue }

                guard attempt < 2 else { throw RecorderIssue.recordingStartFailed }

                audioInput.refresh()
                try await Task.sleep(for: .milliseconds(retryDelayMilliseconds))
                retryDelayMilliseconds *= 2
                attempt += 1
            }
        }
    }

    private func warmModel(at url: URL) async throws -> NanoEngine {
        let engine = NanoEngine(modelURL: url)
        let startedAt = ContinuousClock.now
        do {
            try await engine.prepare(terms: wordDictionary.map(\.text))
            try Task.checkCancellation()
        } catch {
            logModelFailure("warmModel", error)
            await engine.shutdown()
            throw error
        }
        NSLog("WhisperMax ASR model ready: %@ %.0f ms", modelDisplayName, (ContinuousClock.now - startedAt) / .milliseconds(1))
        return engine
    }

    private func prepareInitialModel() async throws {
        transcriptionEngine = try await ModelLocator.prepareModel(
            in: ModelLocator.modelsDirectory,
            verify: {
                do { return try await SpeechModelPackage.nanoPack(in: $0).verifiedInstallation(quick: true) }
                catch {
                    self.logModelFailure("verifyModel", error)
                    throw error
                }
            },
            warm: { try await self.warmModel(at: $0) },
            downloadAndWarm: {
                let package: SpeechModelPackage
                do { package = try SpeechModelPackage.nanoPack(in: $0) }
                catch {
                    self.logModelFailure("readModelInventory", error)
                    throw error
                }
                return try await self.warmModel(at: self.downloadModel(package))
            }
        )
    }

    private func downloadModel(_ package: SpeechModelPackage) async throws -> URL {
        let (updates, progress) = AsyncStream<SpeechModelPackage.Progress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let display = Task { @MainActor [weak self] in
            for await update in updates {
                guard !Task.isCancelled else { return }
                self?.modelDownload = update
            }
        }
        defer {
            progress.finish()
            display.cancel()
            modelDownload = nil
        }
        let diagnostics = self.diagnostics
        return try await package.install(onFailure: { error, failure in
            diagnostics.failure("model", "installModel", String(describing: failure), error: error,
                                safeDescription: failure.errorDescription)
        }) { progress.yield($0) }
    }

    private func logModelFailure(_ operation: String, _ error: Error) {
        guard !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
        let failure = error as? SpeechModelPackage.Failure
        diagnostics.failure("model", operation, failure.map { String(describing: $0) } ?? "modelUnavailable",
                            error: error, safeDescription: failure?.errorDescription)
    }

    private func setModelFailure(_ error: Error) {
        let terminal = (error as? ModelLocator.ModelPreparationFailure)?.terminal ?? error
        let failure = terminal as? SpeechModelPackage.Failure
        modelFailure = failure?.errorDescription ?? "Couldn’t prepare the speech model. Try again."
        NSLog("WhisperMax could not prepare the speech model: %@", error.localizedDescription)
    }

    func retryModelPreparation() {
        if modelSetup == .missing || modelSetup == .failed {
            if !storageReady, !loadLaunchState() { return }
            startModelPreparation()
        }
    }

#if DEBUG
    var frontAppFixture: (() -> (pid_t?, String?))?
    var trialSpeechFixture: (() async throws -> String)?
    var retryRecognitionFixture: (([Float]) async throws -> String)?
    func waitForRecognitionRetryFixture() async { await recognitionRetryTask?.value }
    var prepareModelFixture: (@MainActor ((SpeechModelPackage.Progress) -> Void) async throws -> Bool)?
#endif

    private func startModelPreparation() {
        guard storageReady, modelPreparationTask == nil, modelSetup != .ready else { return }
        modelFailure = nil
        modelSetup = .preparing
        if isRender {
#if DEBUG
            guard prepareModelFixture != nil else { return }
#else
            return
#endif
        }

        modelPreparationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                modelDownload = nil
                modelPreparationTask = nil
            }

            do {
                var prepared = true
#if DEBUG
                if let prepareModelFixture { prepared = try await prepareModelFixture { modelDownload = $0 } }
                else { try await prepareInitialModel() }
#else
                try await prepareInitialModel()
#endif
                guard !Task.isCancelled else { return }
                modelSetup = prepared ? .ready : .missing
            } catch {
                guard !Task.isCancelled else { return }
                modelSetup = .failed
                setModelFailure(error)
            }
        }
    }

    func beginShutdown() {
        shuttingDown = true
        insertionService.beginShutdown()
        if !dictationPasteDispatched { cancelRecording(source: "shutdown") }
    }

    func shutdownTranscriptionEngineAndWait() async {
        beginShutdown()
        modelPreparationTask?.cancel()
        await modelPreparationTask?.value
        if !dictationPasteDispatched { dictationTask?.cancel() }
        await dictationTask?.value
        recognitionRetryTask?.cancel()
        await recognitionRetryTask?.value
        let engine = transcriptionEngine
        transcriptionEngine = nil
        await engine?.shutdown()
        await insertionService.settleClipboardForShutdown()
        await diagnostics.drain()
    }

    private func receiveRecorderMeter(level: CGFloat, duration: TimeInterval, for stop: StopSignal) {
        guard stopSignal === stop, stop.firedAt == nil, phase == .starting || phase == .recording else { return }
        recordingDuration = duration
        waveformLevels = [log1p(9 * max(0, min(level, 1))) / log(10)]
        if phase == .starting {
            if let startedAt, let id = panelDictationID {
                diagnostics.record("firstFrame", id: id, ["micStartMs": Int(startedAt.duration(to: .now) / .milliseconds(1))])
            }
            statusText = "Listening…"
            phase = .recording
        }
        recorderMeterDidChange?()
    }

    private func setError(_ message: String) {
        setRecorderIssue(.generic(message))
    }

    private func recorderDeviceLost(for stop: StopSignal) {
        guard stopSignal === stop, stop.firedAt == nil, phase == .starting || phase == .recording else { return }
        disconnectedStop = stop
        logRoute("deviceLost", id: panelDictationID)
        stopRecording(source: "deviceLost")
    }

    private func setRecorderIssue(_ issue: RecorderIssue) {
        statusText = issue.statusMessage
        phase = .error(issue)
    }

    private func transitionToReady(after delay: TimeInterval) {
        pendingPhaseResetTask?.cancel()
        pendingPhaseResetTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.returnToIdle()
        }
    }

    private func returnToIdle(keepingRecovery: Bool = false) {
        if !keepingRecovery { recorderRecoveryText = nil }
        statusText = idleStatusText
        insertionTargetIcon = nil
        missedCopyChangeCount = nil
        recordingDuration = 0
        waveformLevels = [0]
        phase = .ready
        panelDictationID = nil
    }

    private func logStopOrCancel(_ action: String, source: String) {
        guard let id = panelDictationID else { return }
        let front = frontApp
        if source != "shutdown", source != "deviceLost" {
            logTrigger(Trigger(id: id, source: source, front: front), action, "accepted")
        }
        diagnostics.record("stopOrCancel", id: id, [
            "action": action, "source": source, "phase": phase.diagnosticName,
            "frontPID": front.pid, "frontBundleID": front.bundleID,
        ])
    }

    private func logPermissions() {
        let state = permissions.microphonePermissionState, accessibility = permissions.accessibilityGranted
        guard loggedPermissions?.0 != state || loggedPermissions?.1 != accessibility else { return }
        loggedPermissions = (state, accessibility)
        diagnostics.record("permissions", ["microphoneState": state.rawValue, "accessibilityGranted": accessibility])
    }

    private func logRoute(_ reason: String, id: UUID?) {
        diagnostics.record("route", id: id, [
            "reason": reason, "preference": audioInput.prefersSystemDefaultInput ? "automatic" : "pinned",
            "selectedBy": audioInput.selectedBy, "transport": audioInput.selectedTransport,
        ])
    }

    private func logFailure(_ stage: String, _ operation: String, _ issue: RecorderIssue,
                            id: UUID, error: Error? = nil, recordingSaved: Bool = false) {
        diagnostics.failure(stage, operation, issue.diagnosticCase, id: id, error: error,
                            safeDescription: issue.safeDiagnosticDescription, recordingSaved: recordingSaved)
    }

    private func polishAndLog(_ raw: String, id: UUID) -> String {
        let text = polish(raw, dictionary: wordDictionary)
        diagnostics.record("polished", id: id, [
            "wordsIn": raw.split(whereSeparator: \.isWhitespace).count,
            "wordsOut": text.split(whereSeparator: \.isWhitespace).count,
        ])
        return text
    }

    private var idleStatusText: String {
        permissions.microphoneGranted ? "Ready when you are" : "Grant microphone access to start dictation."
    }

    private func permissionsDidRefresh(hadMicrophone: Bool, hadAccessibility: Bool) {
        logPermissions()
        if hadMicrophone, hadAccessibility, modelSetup == .ready, !onboarding.isReady { shortcutScopeDidChange?() }
        if hadAccessibility != permissions.accessibilityGranted { hotkeyConfigurationDidChange?() }

        if (permissions.microphoneGranted && phase == .error(.microphonePermissionRequired))
            || (permissions.accessibilityGranted && phase == .error(.accessibilityPermissionRequired)) { dismissRecorderNotice() }
        guard phase != .recording, phase != .transcribing, !phase.isInsertedPhase, !phase.dismissesRecorderNotice else {
            return
        }

        statusText = idleStatusText
    }
}
