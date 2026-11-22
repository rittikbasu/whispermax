import AppKit
import AVFoundation
@_exported import Engine
import Foundation
import Observation

enum RecordingPhase: Equatable {
    case loadingModel
    case ready
    case starting
    case cancellingStart
    case recording
    case transcribing
    case inserted(InsertionOutcome)
    case error(RecorderIssue)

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
    case noSpeechDetected
    case recordingStartFailed, microphoneDisconnected
    case trialDeliveryFailed
    case recognitionFailed(saved: Bool)
    case modelLoading, modelUnavailable, unsent(String)
    case generic(String)

    var statusMessage: String {
        switch self {
        case .microphonePermissionRequired: "Allow microphone access."
        case .accessibilityPermissionRequired: "Allow Accessibility access."
        case .noSpeechDetected: "No speech detected."
        case .microphoneDisconnected: "Microphone disconnected."
        case .recordingStartFailed: "Couldn’t start the microphone."
        case .trialDeliveryFailed: "Text didn’t reach the trial editor."
        case .recognitionFailed(let saved): saved ? "No transcript. Audio saved." : "Couldn’t transcribe the recording."
        case .modelLoading: "The speech model is still loading."
        case .modelUnavailable: "Couldn’t prepare the model."
        case .generic(let message), .unsent(let message): message
        }
    }
}

extension RecorderIssue: Error {}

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
    private enum HistoryMutation {
        case action((AppController) -> Void)
        case dictation(TranscriptEntry, Date?)
        case totals(words: Int, seconds: Double, date: Date, now: Date?)
        case recording([Float], UUID)

        var withoutPrivateData: Self? {
            switch self {
            case let .dictation(entry, now):
                .totals(words: entry.text.split(whereSeparator: \.isWhitespace).count, seconds: entry.duration,
                        date: entry.createdAt, now: now)
            case .recording: nil
            case .totals, .action: self
            }
        }
    }

    @ObservationIgnored private lazy var library = Library(directory: libraryDirectory, clock: historyClock,
                                                           defersPrivacyMarkerRemoval: true)
    @ObservationIgnored private var historyMutations: [HistoryMutation] = []
    @ObservationIgnored private var pendingNever = 0
    @ObservationIgnored private var neverPreferenceToSync: UserDefaults?
    @ObservationIgnored private var historyExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var historyExpiry: Date?
    @ObservationIgnored private var pendingClear: Bool?
    private(set) var historyPreparing = false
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
    @ObservationIgnored private var deliveredTrialRecoveries: [UUID: (text: String, duration: Double)] = [:]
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
            return !historyPreparing && library.entry(id: id) != nil
        }
    )
    private let insertionService: TextInsertionService

    private var transcriptionEngine: FluidSpeechProEngine?
    private var modelPreparationTask: Task<Void, Never>?
    private var dictationTask: Task<Void, Never>?
    @ObservationIgnored private var dictationPasteDispatched = false
    private var stopSignal: StopSignal?
    private weak var disconnectedStop: StopSignal?
    private var pendingDeleteResetTask: Task<Void, Never>?
    @ObservationIgnored private var deletionNoticeHeld = false
    private var pendingPhaseResetTask: Task<Void, Never>?

    var phase: RecordingPhase = .loadingModel {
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
    private(set) var modelDownload: FluidSpeechProModelPackage.Progress?
    private(set) var modelFailure: String?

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
    // The status item reads the current meter as the last element.
    private(set) var waveformLevels: [CGFloat] = [0]
    var recordingDuration: TimeInterval = 0
    var lastTranscript: String = ""
    private var loadedHistoryCount = 0
    private(set) var historyRevision = 0

    private var canReadHistory: Bool { storageReady && !historyPreparing && pendingNever == 0 && historyRetention != .never }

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
    func mostUsedApp(since start: Date?) async -> String? { canReadHistory ? await library.mostUsedApp(since: start) : nil }

    var dailyTotals: [String: DailyTotal] = [:]
    var wordDictionary: [WordDictionaryEntry] = []
    private(set) var learnedNotice: CorrectionLearning.Learned? {
        didSet { phaseDidChange?(phase) }
    }
    var canUndoLearnedCorrection: Bool { learnedNotice != nil && (phase == .ready || phase == .loadingModel) }
    var statusText: String = "Loading local model..."
    private let modelDisplayName = "Fluid Speech Pro"
    private(set) var historyRetention: HistoryRetention = .forever
    private(set) var legacyHistoryLimit: Int?
    private(set) var historyStorageMessage: String?
    private(set) var historyRetryMessage: String?
    private(set) var historyClearNeedsConfirmation = false
    private(set) var historyTotalsIncomplete = false
    private(set) var dictionaryCleanupNeeded = false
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
        self.prepareLaunchStorage = prepareLaunchStorage ?? { try Self.prepareStorage(in: libraryDirectory, defaults: defaults) }
        self.storageReady = isRender && prepareLaunchStorage == nil
        self.wordDictionaryStore = WordDictionaryStore(directory: libraryDirectory)
        self.isRender = isRender
        self.insertionService = insertionService ?? TextInsertionService(isOffscreen: isRender)
        self.audioInput = AudioInputDeviceService(isOffscreen: isRender)
        self.permissions = PermissionsManager(isOffscreen: isRender)
        permissions.didRefresh = { [weak self] in self?.permissionsDidRefresh(hadMicrophone: $0, hadAccessibility: $1) }
        audioInput.startObserving()
        permissions.startObserving()
    }

    var canPasteLastTranscript: Bool {
        onboarding.isComplete && permissions.accessibilityGranted && !phase.canCancelDictation
            && phase != .cancellingStart && historyEntry(at: 0) != nil
    }

    func launch() {
        if isRender && storageReady {
            onboarding.load()
        } else if !storageReady, !loadLaunchState() {
            return
        }
        startModelPreparation()
    }

    private static func prepareStorage(in libraryDirectory: URL, defaults: UserDefaults) throws {
#if !DEBUG
        let fresh = try ReleaseStorageMigration.prepare(release: libraryDirectory,
            trial: ModelLocator.trialSupportDirectory, defaults: defaults) {
                !NSRunningApplication.runningApplications(withBundleIdentifier: ReleaseStorageMigration.trialID).isEmpty
            }
#endif
        try FileManager.default.createDirectory(at: libraryDirectory, withIntermediateDirectories: true)
#if !DEBUG
        if fresh { LoginItem.main.applyFirstLaunchDefault(defaults: defaults, directory: libraryDirectory) }
        if let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            ModelLocator.cleanOldCaptureFiles(in: cache.appendingPathComponent("WhisperMax", isDirectory: true))
        }
#endif
    }

    private func loadLaunchState() -> Bool {
        do {
            try prepareLaunchStorage()
        } catch {
            modelSetup = .failed
            modelFailure = (error as? ReleaseStorageMigration.Failure)?.errorDescription
                ?? "Couldn’t prepare local storage. Existing data was kept. Try again."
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

    func loadHistory(defaults: UserDefaults, migrateInBackground: Bool? = nil) {
        guard storageReady, !historyPreparing else { return }
        let requestedErasure = library.hasPrivacyErasureRequest
        let retention = requestedErasure ? .never
            : defaults.string(forKey: "HistoryRetention").flatMap(HistoryRetention.init(rawValue:))
        if requestedErasure { persistNever(using: defaults) }
        let limit = defaults.integer(forKey: "HistoryRetentionLimit")
        legacyHistoryLimit = retention != .never && [100, 500, 1000].contains(limit) ? limit : nil
        historyRetention = retention ?? .forever
        if (migrateInBackground ?? !isRender) && library.needsPreparation {
            historyPreparing = true
            let directory = libraryDirectory, retention = historyRetention, limit = legacyHistoryLimit, clock = historyClock
            Task.detached(priority: .userInitiated) { @Sendable [weak self] in
                let migrated = Library(directory: directory, clock: clock, defersPrivacyMarkerRemoval: true)
                _ = migrated.load(retention: retention, limit: limit)
                await self?.finishHistoryMigration(migrated)
            }
        } else {
            retryHistoryCleanup()
        }
    }

    private func finishHistoryMigration(_ migrated: sending Library) async {
#if DEBUG
        if let beforeHistoryMigrationCommit { await beforeHistoryMigrationCommit() }
#endif
        library = migrated
        historyPreparing = false
        updateHistoryStorageStatus()
        let mutations = historyMutations
        historyMutations.removeAll()
        for mutation in mutations {
            switch mutation {
            case let .action(apply): apply(self)
            case let .dictation(entry, now): saveDictation(entry, now: now)
            case .totals: saveHistoryTotals(mutation)
            case let .recording(samples, id): saveRecording(samples, id: id)
            }
        }
    }

    private func queueHistoryMutation(_ mutation: HistoryMutation) -> Bool {
        guard historyPreparing else { return false }
        historyMutations.append(mutation)
        return true
    }

    func toggleRecording() async {
        switch phase {
        case .starting:
            cancelRecording()
        case .cancellingStart, .transcribing:
            return
        case .recording:
            stopRecording()
        default:
            await startRecording()
        }
    }

    func startRecording() async {
        guard storageReady, !shuttingDown else { return }
        let editor = onboarding.focusedEditor
        guard dictationTask == nil, retryingRecording == nil, onboarding.isComplete || editor != nil else { return }

        if modelSetup == .missing || modelSetup == .failed {
            setRecorderIssue(.modelUnavailable)
            return
        }
        guard phase != .loadingModel, modelPreparationTask == nil else {
            setRecorderIssue(.modelLoading)
            return
        }

        guard phase != .starting,
              phase != .cancellingStart,
              phase != .recording,
              phase != .transcribing else { return }

        guard permissions.microphoneGranted else { setRecorderIssue(.microphonePermissionRequired); return }
        let engine: FluidSpeechProEngine?
#if DEBUG
        engine = transcriptionEngine ?? (trialSpeechFixture == nil ? nil : FluidSpeechProEngine(modelURL: libraryDirectory))
#else
        engine = transcriptionEngine
#endif
        guard let engine else {
            startModelPreparation()
            return
        }

        let trialTarget = onboarding.beginTrial(at: editor)
        if canUndoLearnedCorrection { clearLearnedNotice() }
        phase = .starting
        insertionService.stopWatchingForCorrection()
        statusText = "Starting…"
        let stop = StopSignal()
        stopSignal = stop
        dictationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                onboarding.endTrial()
                dictationTask = nil
                dictationPasteDispatched = false
                stopSignal = nil
                disconnectedStop = nil
            }
            var pipeline = makeDictation(using: engine, stop: stop, trialTarget: trialTarget)
#if DEBUG
            if let trialSpeechFixture {
                pipeline.record = { stop in
                    self.receiveRecorderMeter(level: 0.25, duration: 1, for: stop)
                    await stop.wait()
                    return Array(repeating: 0.25, count: 16_000)
                }
                pipeline.transcribe = { _ in try await trialSpeechFixture() }
            }
#endif
            await finishDictation(pipeline, until: stop, isTrial: trialTarget != nil)
        }
    }

    private func finishDictation(_ dictation: Dictation<TextInsertionService.Result>, until stop: StopSignal,
                                 isTrial: Bool = false) async {
        var dictation = dictation
        var recognitionIssue: RecorderIssue?
        let id = UUID(), privacyEpoch = recordingPrivacyEpoch
        let keptAtStart = historyRetention != .never && pendingNever == 0
        let record = dictation.record
        dictation.record = { stop in
            let samples = try await record(stop)
            return Self.hasAudibleSamples(samples) ? samples : []
        }
        let transcribe = dictation.transcribe
        dictation.transcribe = { samples in
            guard !samples.isEmpty else { return "" }
            return try await transcribe(samples)
        }
        dictation.recognitionFailed = { samples in
            let canKeep = keptAtStart && privacyEpoch == self.recordingPrivacyEpoch
            let saved = canKeep && self.saveRecognitionRecording(samples, id: id, at: self.historyClock())
            if !saved, canKeep {
                recognitionIssue = .generic("Couldn’t transcribe or save the recording.")
            } else {
                recognitionIssue = .recognitionFailed(saved: saved)
            }
        }
        do {
            guard let insertion = try await dictation.run(until: stop) else {
                try Task.checkCancellation()
                setRecorderIssue(disconnectedStop === stop ? .microphoneDisconnected : .noSpeechDetected)
                return
            }
            if Task.isCancelled { returnToIdle(); return }
            if isTrial, insertion.landing != .landed {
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
            if Task.isCancelled { returnToIdle() }
            else if let recognitionIssue { setRecorderIssue(recognitionIssue) }
            else if let issue = error as? RecorderIssue { setRecorderIssue(issue) }
            else { setError("Couldn’t finish the dictation.") }
        }
    }

    private func makeDictation(using engine: FluidSpeechProEngine, stop: StopSignal? = nil,
                               trialTarget: (() -> NSTextView?)? = nil) -> Dictation<TextInsertionService.Result> {
        let id = UUID()
        let privacyEpoch = recordingPrivacyEpoch
        let keptAtStart = historyRetention != .never && pendingNever == 0
        let canSend: (() -> Bool)? = trialTarget == nil ? { self.permissions.isAccessibilityTrusted } : nil
        var audioSeconds = 0.0
        var transcriptionMs = 0
        return Dictation(
            record: { try await self.record(until: $0, expandAccessibility: trialTarget == nil) },
            transcribe: { samples in
                audioSeconds = Double(samples.count) / AudioRecorderService.targetSampleRate
                let start = ContinuousClock.now
                let output = try await engine.transcribe(samples: samples)
                transcriptionMs = Int(start.duration(to: .now) / .milliseconds(1))
                return output.text
            },
            polish: { polish($0, dictionary: self.wordDictionary) },
            insert: {
                let accessibilityOff = RecorderIssue.unsent("Accessibility is off. Text wasn’t sent.")
                guard canSend?() != false else { throw accessibilityOff }
                do {
                    return try await self.insertionService.insert($0, dictionary: self.wordDictionary,
                        log: self.libraryDirectory == ModelLocator.appSupportDirectory,
                        timing: (audioSeconds, transcriptionMs, stop?.firedAt),
                        mayWriteClipboard: canSend,
                        localEditor: trialTarget, onPasteDispatched: {
                        if let stop, self.stopSignal === stop { self.dictationPasteDispatched = true }
                    }, onCorrection: { [weak self] pair in
                        self?.observeCorrection(pair, dictation: id)
                    })
                } catch is RecorderIssue {
                    if trialTarget != nil { throw RecorderIssue.trialDeliveryFailed }
                    if canSend?() == false { throw accessibilityOff }
                    throw RecorderIssue.unsent("Text wasn’t sent.")
                }
            },
            save: { samples, _, text, insertion in
                if !text.isEmpty {
                    let retained = keptAtStart && privacyEpoch == self.recordingPrivacyEpoch
                        && self.historyRetention != .never && self.pendingNever == 0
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
                    if retained { self.saveRecording(samples, id: id) }
                    if trialTarget != nil, insertion?.landing == .landed, !Task.isCancelled {
                        self.onboarding.recordVerifiedDelivery(id: id, retained: retained)
                    }
                } else {
                    self.lastTranscript = ""
                    if !self.historyPreparing { self.retryHistoryCleanup() }
                }
            }
        )
    }

    private static func hasAudibleSamples(_ samples: [Float]) -> Bool {
        // Skip samples that could not produce a nonzero value in the retained PCM recording.
        samples.contains { $0.isFinite && abs($0) >= 1.0 / 32_768 }
    }

    private func loadDictionary() -> Bool {
        guard storageReady else { return false }
        if dictionaryLoaded {
            if dictionaryCleanupNeeded { retryDictionaryCleanup() }
            return true
        }
        do {
            var state = try wordDictionaryStore.load()
            wordDictionary = state.entries
            correctionLearning = state.learning
            dictionaryLoaded = true
            dictionaryCleanupNeeded = wordDictionaryStore.cleanupFailed
            dictionaryStorageMessage = nil
            state.learning.discardExpired(at: .now)
            if state.learning != correctionLearning { _ = saveDictionary(state.entries, learning: state.learning) }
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
            dictionaryCleanupNeeded = wordDictionaryStore.cleanupFailed
            wordDictionary = entries
            correctionLearning = learning
            dictionaryStorageMessage = nil
            return true
        } catch {
            dictionaryStorageMessage = "Could not save dictionary changes. Try again."
            return false
        }
    }

    func retryDictionaryCleanup() {
        guard storageReady else { return }
        wordDictionaryStore.retryCleanup()
        dictionaryCleanupNeeded = wordDictionaryStore.cleanupFailed
    }

    private func observeCorrection(_ pair: Correction, dictation: UUID) {
        guard loadDictionary() else { return }
        var learning = correctionLearning
        var entries = wordDictionary
        let learned = learning.observe(pair, dictation: dictation, at: .now, isRealWord: { word in
            NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: "en_US", wrap: false,
                                                inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }, dictionary: &entries)
        guard learning != correctionLearning || learned != nil, saveDictionary(entries, learning: learning),
              let learned else { return }
        learnedNoticeTask?.cancel()
        learnedNoticeTask = nil
        learnedNotice = learned
        showLearnedNoticeIfReady()
    }

    private func showLearnedNoticeIfReady() {
        guard canUndoLearnedCorrection, learnedNoticeTask == nil else { return }
        learnedNoticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.clearLearnedNotice()
        }
    }

    private func clearLearnedNotice() {
        learnedNoticeTask?.cancel()
        learnedNoticeTask = nil
        if learnedNotice != nil { learnedNotice = nil }
    }

    func undoLearnedCorrection() {
        guard canUndoLearnedCorrection, let learnedNotice else { return }
        var learning = correctionLearning
        var entries = wordDictionary
        learning.undo(learnedNotice, dictionary: &entries)
        guard saveDictionary(entries, learning: learning) else { return }
        clearLearnedNotice()
    }

#if DEBUG
    func runRecorderInsertionFixture(text: String, trialTarget: (() -> NSTextView?)? = nil) async {
        await runRecorderRecognitionFixture(samples: Array(repeating: 0.25, count: 16_000), trialTarget: trialTarget) { _ in text }
    }

    func runRecorderRecognitionFixture(samples: [Float], trialTarget: (() -> NSTextView?)? = nil,
                                       recognize: @escaping ([Float]) async throws -> String) async {
        let engine = FluidSpeechProEngine(modelURL: libraryDirectory)
        var pipeline = makeDictation(using: engine, trialTarget: trialTarget)
        pipeline.record = { _ in samples }
        pipeline.transcribe = recognize
        phase = .transcribing
        await finishDictation(pipeline, until: StopSignal(), isTrial: trialTarget != nil)
    }

    func finishRecorderCancellationFixture() { returnToIdle() }

    func runInsertionCheck(samples: [Float], using engine: FluidSpeechProEngine, fixedText: String?,
                           pid: pid_t, bundleID: String, identity: String, roles: Set<String>,
                           clipboardOwner: URL, prefilled: Bool, learning: Bool, activateFrom: pid_t?) async throws -> [String: Any] {
        let issue = RecorderIssue.generic("The bound test focus changed.")
        let clipboardIssue = RecorderIssue.generic("Clipboard ownership changed or its receipt is unavailable.")
        let readReceipt = { try? String(contentsOf: clipboardOwner, encoding: .utf8) }
        let ownsClipboard = { readReceipt().flatMap(Int.init) == NSPasteboard.general.changeCount }
        guard loadDictionary() else { throw RecorderIssue.generic("Could not load the temporary dictionary.") }
        let deadline = ContinuousClock.now + .seconds(10)
        var origin = activateFrom
        var pinnedWindow: AXUIElement?, pinnedField: AXUIElement?
        var bound: (() -> (NSRunningApplication, AXUIElement)?)?
        while ContinuousClock.now < deadline {
            guard ownsClipboard() else { throw clipboardIssue }
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if front == pid { origin = nil }
            guard front == pid || (origin != nil && front == origin) else { throw issue }
            bound = insertionService.debugTarget(pid: pid, bundleID: bundleID, identity: identity, roles: roles,
                                                 activateFrom: origin, deadline: deadline,
                                                 pinnedWindow: &pinnedWindow, pinnedField: &pinnedField)
            if bound != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let validate = bound else { throw RecorderIssue.generic("Could not bind the marked window and matching field.") }
        var lostFocus = false
        let checkTarget = {
            let target = lostFocus ? nil : validate()
            lostFocus = target == nil
            return target
        }
        let activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { notification in
            let activated = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated { if activated != pid { lostFocus = true } }
        }
        let poll = Task { @MainActor in
            while !Task.isCancelled && !lostFocus {
                if validate() == nil { lostFocus = true; return }
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        defer {
            poll.cancel()
            NSWorkspace.shared.notificationCenter.removeObserver(activation)
        }
        if fixedText == nil {
            do { try await engine.prepare() }
            catch { throw RecorderIssue.generic("Could not prepare the transcription model.") }
        }
        guard checkTarget() != nil else { throw issue }
        guard ownsClipboard() else { throw clipboardIssue }
        if prefilled, !insertionService.debugFieldMatches("Hello world", validate: checkTarget, moveCursor: true) {
            throw RecorderIssue.generic("Could not verify the prefilled field and caret.")
        }
        var dictation = makeDictation(using: engine)
        dictation.record = { _ in samples }
        let transcribe = dictation.transcribe
        dictation.transcribe = {
            if let fixedText { return fixedText }
            do { return try await transcribe($0) }
            catch { throw RecorderIssue.generic("Could not transcribe the WAV.") }
        }
        let id = UUID()
        dictation.insert = { text in
            try await self.insertionService.insert(text, dictionary: self.wordDictionary, validateTarget: checkTarget,
                mayWriteClipboard: ownsClipboard,
                clipboardReceipt: { expected, count in
                    guard readReceipt() == (count == nil ? String(expected) : "in-flight") else { return false }
                    return (try? (count.map(String.init) ?? "in-flight")
                        .write(to: clipboardOwner, atomically: true, encoding: .utf8)) != nil
                },
                onCorrection: learning ? { self.observeCorrection($0, dictation: id) } : nil)
        }
        guard let insertion = try await dictation.run(until: StopSignal()) else {
            throw RecorderIssue.generic("The WAV yielded no dictation.")
        }
        guard checkTarget() != nil else { throw issue }
        guard ownsClipboard() else { throw clipboardIssue }
        let expectedText = prefilled ? "Hello world the answer." : lastTranscript
        let fieldMatches = insertionService.debugFieldMatches(expectedText, validate: checkTarget,
                                                               replacement: learning ? "Please call Brynlow today." : nil)
        let copied = insertion.copiedOriginalAt == NSPasteboard.general.changeCount && ownsClipboard()
            && NSPasteboard.general.string(forType: .string) == lastTranscript && ownsClipboard()
        try await insertionService.waitForClipboardRestore()
        if learning { await insertionService.waitForFieldWatch() }
        guard checkTarget() != nil else { throw issue }
        guard ownsClipboard() else { throw clipboardIssue }
        let learned = try !learning || wordDictionaryStore.load().entries.contains {
            $0.text == "Brynlow" && $0.heardAs == ["Brinlow"] && $0.learnedAt != nil
        }
        return ["result": insertion.landing.rawValue, "fieldMatches": fieldMatches, "copied": copied,
                "postedPaste": insertion.postedAt != nil, "learnedVariant": learned]
    }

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
        let pair = correction(from: "Please call Brynloe today.", to: "Please call Brynlow today.")!
        observeCorrection(pair, dictation: UUID())
        observeCorrection(pair, dictation: UUID())
        precondition(learnedNotice?.pair == pair && wordDictionary.contains { $0.text == pair.preferred })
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
        return currentErrorWasPreserved && phase == .loadingModel
    }
#endif

    func stopRecording() {
        guard let stopSignal, phase == .recording || (phase == .starting && disconnectedStop === stopSignal) else { return }
        stopSignal.fire()
        statusText = "Transcribing locally…"
        phase = .transcribing
    }

    func dismissRecorderNotice() {
        guard phase.dismissesRecorderNotice else { return }
        recorderDidDismiss?()
        returnToIdle()
    }

    func prepareTrialRetry() {
        recorderDidDismiss?()
        returnToIdle(keepingRecovery: true)
    }

    func cancelRecording() {
        guard phase.canCancelDictation else { return }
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

    func clearHistory(allowingIncompleteTotals: Bool = false) {
        guard storageReady else { return }
        recognitionRetryTask?.cancel()
        switch phase {
        case .error(.unsent), .inserted(.notLanded): dismissRecorderNotice()
        default: break
        }
        recorderRecoveryText = nil
        if !queueHistoryMutation(.action { $0.eraseHistory(allowingIncompleteTotals: allowingIncompleteTotals) }) {
            eraseHistory(allowingIncompleteTotals: allowingIncompleteTotals)
        }
    }

    private func eraseHistory(allowingIncompleteTotals: Bool) {
        discardPendingDeletion()
        defer { updateHistoryStorageStatus() }
        let privacy = historyRetention == .never
        guard library.clearHistory(includingRecordings: privacy, allowingIncompleteTotals: allowingIncompleteTotals) else {
            pendingClear = privacy ? nil : allowingIncompleteTotals
            historyClearNeedsConfirmation = !privacy && library.clearNeedsTotalsConfirmation
            historyStorageMessage = historyClearNeedsConfirmation || privacy ? nil : "Could not clear history."
            return
        }
        pendingClear = nil
        historyClearNeedsConfirmation = false
        lastTranscript = ""
        historyStorageMessage = nil
    }

    func setHistoryRetention(_ retention: HistoryRetention, defaults: UserDefaults? = nil) {
        guard storageReady else { return }
        let defaults = defaults ?? self.defaults
        if queueHistoryMutation(.action({ $0.setHistoryRetention(retention, defaults: defaults) })) {
            if retention == .never {
                pendingNever += 1
                library.requestPrivacyErasure()
                persistNever(using: defaults)
                historyRetention = .never
                legacyHistoryLimit = nil
                historyMutations = historyMutations.compactMap(\.withoutPrivateData)
                discardPendingDeletion()
                stopKeepingPrivateHistory()
            }
            return
        }
        if pendingNever > 0 && retention != .never { return }
        let now = historyClock()
        if retention != .never,
           legacyHistoryLimit != nil || (retention.cutoff(from: now) ?? .distantPast) < (historyRetention.cutoff(from: now) ?? .distantPast) {
            if let defaults = neverPreferenceToSync { persistNever(using: defaults) }
            reloadHistory()
            guard neverPreferenceToSync == nil, !library.cleanupFailed,
                  legacyHistoryLimit == nil || !library.appendFailed else { return }
        }
        discardPendingDeletion()
        historyRetention = retention
        legacyHistoryLimit = nil
        if retention == .never {
            pendingNever = max(0, pendingNever - 1)
            pendingClear = nil
            historyClearNeedsConfirmation = false
            historyStorageMessage = nil
            library.requestPrivacyErasure()
            stopKeepingPrivateHistory()
        }
        if pendingNever == 0 {
            if retention == .never { persistNever(using: defaults) }
            else {
                defaults.set(retention.rawValue, forKey: "HistoryRetention")
                defaults.removeObject(forKey: "HistoryRetentionLimit")
            }
        }
        reloadHistory()
    }

    private func persistNever(using defaults: UserDefaults) {
        defaults.set(HistoryRetention.never.rawValue, forKey: "HistoryRetention")
        defaults.removeObject(forKey: "HistoryRetentionLimit")
        neverPreferenceToSync = defaults.synchronize() ? nil : defaults
        if let message = neverPreferenceFailure { historyRetryMessage = message }
    }

    private var neverPreferenceFailure: String? {
        guard neverPreferenceToSync != nil else { return nil }
        return library.hasDurablePrivacyErasureRequest
            ? "Couldn’t save the Never setting. History will stay hidden if you reopen the app. Try again."
            : "Couldn’t save Never for the next launch. History is hidden for now. Retry before quitting."
    }

    private func stopKeepingPrivateHistory() {
        recordingPrivacyEpoch = UUID()
        recognitionRetryTask?.cancel()
        recognitionRecoveryMessage = nil
        deliveredTrialRecoveries.removeAll()
        loadedRecognitionRecordings = []
        recorderRecoveryText = nil
        switch phase {
        case .error(.unsent), .inserted(.notLanded), .error(.recognitionFailed(saved: true)): dismissRecorderNotice()
        default: break
        }
        lastTranscript = ""
        recordingPlayer?.stop()
        recordingPlayer = nil
        recordingPlaybackURL = nil
    }

    func retryHistoryCleanup() {
        guard storageReady, !historyPreparing else { return }
        if let defaults = neverPreferenceToSync { persistNever(using: defaults) }
        if let pendingClear { eraseHistory(allowingIncompleteTotals: pendingClear) }
        else { reloadHistory() }
    }

    private func reloadHistory() {
        _ = library.load(retention: historyRetention, limit: legacyHistoryLimit)
        updateHistoryStorageStatus()
    }

    func saveDictation(_ entry: TranscriptEntry, now: Date? = nil, retainingText: Bool = true) {
        guard storageReady else { return }
        let mutation = HistoryMutation.dictation(entry, now)
        if !retainingText || pendingNever > 0 || historyRetention == .never {
            if let counts = mutation.withoutPrivateData, !queueHistoryMutation(counts) { saveHistoryTotals(counts) }
            return
        }
        if queueHistoryMutation(mutation) { return }
        lastTranscript = entry.text
        library.append(entry, retention: historyRetention, limit: legacyHistoryLimit, now: now)
        updateHistoryStorageStatus()
    }

    private func saveHistoryTotals(_ mutation: HistoryMutation) {
        guard case let .totals(words, seconds, date, now) = mutation else { return }
        library.countDictation(words: words, seconds: seconds, at: date, retention: historyRetention,
                               limit: legacyHistoryLimit, now: now)
        updateHistoryStorageStatus()
    }

    func saveRecording(_ samples: [Float], id: UUID) {
        guard storageReady else { return }
        guard pendingNever == 0, historyRetention != .never else { return }
        if queueHistoryMutation(.recording(samples, id)) { return }
        library.keepTranscriptRecording(samples, id: id)
        updateHistoryStorageStatus()
    }

    private func saveRecognitionRecording(_ samples: [Float], id: UUID, at date: Date) -> Bool {
        guard storageReady, pendingNever == 0, historyRetention != .never else { return false }
        // Recovery is a standalone WAV. It does not need to wait for the transcript index.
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
        if canReadHistory, !library.cleanupFailed, !deliveredTrialRecoveries.isEmpty {
            let ids = Set(recordings.map(\.id))
            deliveredTrialRecoveries = deliveredTrialRecoveries.filter { ids.contains($0.key) }
        }
        if let url = recordingPlaybackURL, url.lastPathComponent.hasPrefix("recovery-"),
           !recordings.contains(where: { library.recognitionRecordingURL($0) == url }) {
            recordingPlayer?.stop()
            recordingPlayer = nil
            recordingPlaybackURL = nil
        }
        if loadedRecognitionRecordings != recordings { loadedRecognitionRecordings = recordings }
    }

    private func updateHistoryStorageStatus() {
        if historyRetention == .never && neverPreferenceToSync == nil { library.completePrivacyErasure() }
        loadedHistoryCount = canReadHistory ? library.count : 0
        historyRevision += 1
        updateRecognitionRecordings()
        dailyTotals = library.totals()
        historyTotalsIncomplete = library.totalsIncomplete
        scheduleHistoryExpiry()
        let preferenceFailure = neverPreferenceFailure
        let cleanupFailure: String? = if library.privacyErasurePending && library.cleanupFailed {
            preferenceFailure == nil ? "History is hidden. Could not finish erasing history and recordings."
                : "Could not finish erasing history and recordings."
        } else if library.cleanupFailed && pendingClear == nil { "Could not finish history cleanup." }
        else { nil }
        historyRetryMessage = [
            preferenceFailure,
            cleanupFailure,
            pendingClear != nil && !historyClearNeedsConfirmation ? "History may still be on this Mac." : nil,
            library.appendFailed ? "Could not save the transcript." : nil,
            library.totalsFailed && !historyClearNeedsConfirmation ? "Could not save daily totals." : nil
        ].compactMap { $0 }.joined(separator: " ")
        if historyRetryMessage?.isEmpty == true { historyRetryMessage = nil }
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
        guard canReadHistory, historyRetention == .oneMonth || historyRetention == .threeMonths,
              clockChanged || historyExpiry.map({ $0 <= historyClock() }) == true else { return }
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
            heardAs: forms ?? entry.heardAs, learnedAt: entry.learnedAt
        )
        return saveDictionary(entries)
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
        recordCorrection(word, for: String(entry.text[range]), in: &entries, at: Date())
        guard saveDictionary(entries) else { return "Could not save to Dictionary. The transcript was not changed." }
        guard library.change(entry, text: corrected) else {
            return "Saved to Dictionary. Could not update this transcript. Try again."
        }
        if lastTranscript == entry.text { lastTranscript = corrected }
        historyStorageMessage = nil
        updateHistoryStorageStatus()
        return nil
    }

    func recordingURL(for entry: TranscriptEntry) -> URL? {
        guard canReadHistory, !isRender, library.keepsText(createdAt: entry.createdAt) else { return nil }
        let url = library.recordingsDirectory.appendingPathComponent("\(entry.id.uuidString).wav")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func playRecording(_ url: URL) {
        guard canReadHistory else { return }
        recordingPlayer?.stop()
        recordingPlayer = try? AVAudioPlayer(contentsOf: url)
        recordingPlaybackURL = recordingPlayer?.play() == true ? url : nil
    }

    func playRecognitionRecording(_ recording: RecognitionRecording) {
        guard canReadHistory, let url = library.recognitionRecordingURL(recording) else {
            recognitionRecoveryMessage = "This recording is no longer available."
            updateRecognitionRecordings()
            return
        }
        playRecording(url)
        recognitionRecoveryMessage = recordingPlaybackURL == url ? nil : "Couldn’t play the recording."
    }

    func deleteRecognitionRecording(_ recording: RecognitionRecording) {
        guard canReadHistory else { return }
        if retryingRecording == recording.id { recognitionRetryTask?.cancel() }
        if library.deleteRecognitionRecording(recording) {
            deliveredTrialRecoveries.removeValue(forKey: recording.id)
            recognitionRecoveryMessage = nil
        } else {
            recognitionRecoveryMessage = "Couldn’t delete the recording."
        }
        updateHistoryStorageStatus()
    }

    var canRetryRecognition: Bool {
        !shuttingDown && retryingRecording == nil && dictationTask == nil && !phase.canCancelDictation && phase != .cancellingStart
    }

    func cancelRecognitionRetry() { recognitionRetryTask?.cancel() }

    func retryRecognition(_ recording: RecognitionRecording) {
        guard canReadHistory, canRetryRecognition, library.recognitionRecordingURL(recording) != nil else { return }
        let recognize: ([Float]) async throws -> String
#if DEBUG
        if let retryRecognitionFixture { recognize = retryRecognitionFixture }
        else if let engine = transcriptionEngine { recognize = { try await engine.transcribe(samples: $0).text } }
        else { recognitionRecoveryMessage = "The speech model isn’t ready. Try again when it’s ready."; return }
#else
        guard let engine = transcriptionEngine else {
            recognitionRecoveryMessage = "The speech model isn’t ready. Try again when it’s ready."
            return
        }
        recognize = { try await engine.transcribe(samples: $0).text }
#endif
        retryingRecording = recording.id
        recognitionRecoveryMessage = nil
        // Setup has no History view. Keep its recovery actionable until it reaches
        // the trial editor. A failed disk save after delivery can retry without pasting twice.
        let isTrial = !onboarding.isComplete
        var trialTarget: (() -> NSTextView?)?
        if isTrial, deliveredTrialRecoveries[recording.id] == nil {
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
            do {
                try Task.checkCancellation()
                let result: (text: String, duration: Double)
                if isTrial, let delivered = self.deliveredTrialRecoveries[recording.id] {
                    result = delivered
                } else {
                    let samples = try Self.readRecognitionSamples(at: url)
                    let raw = try await recognize(samples)
                    try Task.checkCancellation()
                    guard self.canReadHistory, self.library.recognitionRecordingURL(recording) != nil else { return }
                    let text = polish(raw, dictionary: self.wordDictionary)
                    guard !text.isEmpty else {
                        self.recognitionRecoveryMessage = "No speech detected. The recording is still saved."
                        return
                    }
                    result = (text, Double(samples.count) / AudioRecorderService.targetSampleRate)
                    if let trialTarget {
                        let delivery = try? await self.insertionService.insert(text, dictionary: self.wordDictionary,
                            localEditor: { self.canReadHistory && self.library.recognitionRecordingURL(recording) != nil
                                ? trialTarget() : nil })
                        try Task.checkCancellation()
                        guard self.canReadHistory, self.library.recognitionRecordingURL(recording) != nil else { return }
                        guard delivery?.landing == .landed else {
                            self.recognitionRecoveryMessage = "Couldn’t put the transcript in the trial field. Try again."
                            return
                        }
                        self.deliveredTrialRecoveries[recording.id] = result
                    }
                }
                guard self.library.finishRecognitionRecording(recording, text: result.text,
                    duration: result.duration, modelName: self.modelDisplayName) else {
                    self.recognitionRecoveryMessage = "Couldn’t save the transcript. The recording is still saved."
                    return
                }
                self.deliveredTrialRecoveries.removeValue(forKey: recording.id)
                self.updateHistoryStorageStatus()
                if isTrial { self.onboarding.recordVerifiedDelivery(id: recording.id, retained: true) }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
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
        guard loadDictionary() else { return }
        _ = saveDictionary(wordDictionary.filter { $0.id != entry.id })
    }

    func deleteEntry(_ entry: TranscriptEntry) {
        guard storageReady else { return }
        guard !historyPreparing, let deletion = library.delete(entry) else {
            historyStorageMessage = "Could not delete the transcript. Try again."
            return
        }
        if lastTranscript == entry.text { lastTranscript = "" }
        historyStorageMessage = nil
        pendingTranscriptDeletion = PendingTranscriptDeletion(entries: (pendingTranscriptDeletion?.entries ?? []) + [deletion])
        updateHistoryStorageStatus()
        schedulePendingDeletionDismissal()
    }

    func undoPendingDeletion() {
        guard storageReady else { return }
        if queueHistoryMutation(.action { $0.undoPendingDeletion() }) { return }
        let expired = discardExpiredUndoEntries()
        guard let pendingTranscriptDeletion else { scheduleHistoryExpiry(); return }
        guard library.restore(pendingTranscriptDeletion.entries, retention: historyRetention, limit: legacyHistoryLimit) else {
            pendingDeleteResetTask?.cancel()
            pendingDeleteResetTask = nil
            self.pendingTranscriptDeletion?.restoreFailed = true
            return
        }
        if !expired { historyStorageMessage = nil }
        discardPendingDeletion()
        updateHistoryStorageStatus()
    }

    func copy(_ entry: TranscriptEntry) {
        guard canReadHistory, library.keepsText(createdAt: entry.createdAt) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.text, forType: .string)
    }

    /// Pastes the last transcript into the focused app again (Control + Command + V).
    func pasteLastTranscript() {
        refreshHistoryExpiry()
        permissions.refresh()
        guard canPasteLastTranscript else { return }
        Task { @MainActor in
            refreshHistoryExpiry()
            guard permissions.isAccessibilityTrusted, let entry = historyEntry(at: 0) else { return }
            _ = try? await insertionService.insert(entry.text, dictionary: wordDictionary, mayWriteClipboard: {
                self.permissions.isAccessibilityTrusted && self.containsHistoryEntry(entry)
            })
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

    private func record(until stop: StopSignal, expandAccessibility: Bool) async throws -> [Float] {
        let authorized = await permissions.authorizeRecording()
        try Task.checkCancellation()
        guard authorized else { throw RecorderIssue.microphonePermissionRequired }

        recordingDuration = 0
        lastTranscript = ""
        if expandAccessibility { insertionService.enableExpandedAccessibilityTree() }
        waveformLevels = [0]
        let recorder = try await startRecorderWithRecovery(until: stop)

        await stop.wait()
        if Task.isCancelled {
            recorder.cancel()
            throw CancellationError()
        }

        let samples = recorder.stop()
        if samples.isEmpty, disconnectedStop === stop { throw RecorderIssue.microphoneDisconnected }
        return samples
    }

    private func startRecorderWithRecovery(until stop: StopSignal) async throws -> AudioRecorderService {
        var attempt = 0
        var retryDelayMilliseconds = 120

        while true {
            try Task.checkCancellation()
            let recorder = AudioRecorderService(
                deviceID: audioInput.prepareForRecording(),
                onDeviceLost: { [weak self] in self?.recorderDeviceLost(for: stop) }
            ) { [weak self] level, duration in
                self?.receiveRecorderMeter(level: CGFloat(level), duration: duration, for: stop)
            }
            do {
                try await recorder.start(until: stop)
                return recorder
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                if disconnectedStop === stop { throw RecorderIssue.microphoneDisconnected }

                if let recorderError = error as? AudioRecorderService.RecorderError {
                    NSLog("Recorder start attempt %d failed: %@", attempt + 1, recorderError.logDescription)
                } else {
                    NSLog("Recorder start attempt %d failed with unexpected error: %@", attempt + 1, error.localizedDescription)
                }

                guard attempt < 2 else { throw RecorderIssue.recordingStartFailed }

                audioInput.refresh()
                try await Task.sleep(for: .milliseconds(retryDelayMilliseconds))
                retryDelayMilliseconds *= 2
                attempt += 1
            }
        }
    }

    private func warmModel(at url: URL) async throws -> FluidSpeechProEngine {
        let engine = FluidSpeechProEngine(modelURL: url)
        let startedAt = ContinuousClock.now
        do {
            try await engine.prepare()
            try Task.checkCancellation()
        } catch {
            await engine.shutdown()
            throw error
        }
        NSLog("WhisperMax ASR model ready: %@ %.0f ms", modelDisplayName, (ContinuousClock.now - startedAt) / .milliseconds(1))
        return engine
    }

    private func prepareInitialModel() async throws {
#if DEBUG
        let trial: URL? = nil
#else
        let trial = ModelLocator.trialModelDirectory
#endif
        transcriptionEngine = try await ModelLocator.prepareModel(
            release: ModelLocator.modelsDirectory, trial: trial,
            isLegacy: FluidSpeechProModelPackage.isValidLegacyInstallation,
            verify: { try await FluidSpeechProModelPackage.publicPack(in: $0).verifiedInstallation() },
            warm: { try await self.warmModel(at: $0) },
            downloadAndWarm: {
                let package = try FluidSpeechProModelPackage.publicPack(in: $0)
                return try await self.warmModel(at: self.downloadModel(package))
            }
        )
    }

    private func downloadModel(_ package: FluidSpeechProModelPackage) async throws -> URL {
        let (updates, progress) = AsyncStream<FluidSpeechProModelPackage.Progress>.makeStream(bufferingPolicy: .bufferingNewest(1))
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
        return try await package.install { progress.yield($0) }
    }

    private func setModelFailure(_ error: Error) {
        let terminal = (error as? ModelLocator.ModelPreparationFailure)?.terminal ?? error
        let failure = terminal as? FluidSpeechProModelPackage.Failure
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
    var trialSpeechFixture: (() async throws -> String)?
    var retryRecognitionFixture: (([Float]) async throws -> String)?
    func waitForRecognitionRetryFixture() async { await recognitionRetryTask?.value }
    var prepareModelFixture: (@MainActor ((FluidSpeechProModelPackage.Progress) -> Void) async throws -> Bool)?
    var beforeHistoryMigrationCommit: (() async -> Void)?
#endif

    private func startModelPreparation() {
        guard storageReady, modelPreparationTask == nil, modelSetup != .ready else { return }
        modelFailure = nil
        modelSetup = .preparing
        phase = .loadingModel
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
            phase = .ready
            statusText = idleStatusText
        }
    }

    func beginShutdown() {
        shuttingDown = true
        insertionService.beginShutdown()
        if !dictationPasteDispatched { cancelRecording() }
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
    }

    private func receiveRecorderMeter(level: CGFloat, duration: TimeInterval, for stop: StopSignal) {
        guard stopSignal === stop, stop.firedAt == nil, phase == .starting || phase == .recording else { return }
        recordingDuration = duration
        waveformLevels = [log1p(9 * max(0, min(level, 1))) / log(10)]
        if phase == .starting {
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
        stopRecording()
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
        phase = modelSetup == .idle || modelSetup == .preparing ? .loadingModel : .ready
    }

    private var idleStatusText: String {
        if modelSetup == .missing || modelSetup == .failed { return RecorderIssue.modelUnavailable.statusMessage }
        if !permissions.microphoneGranted {
            return "Grant microphone access to start dictation."
        }

        return modelSetup != .ready ? "Loading local model..." : "Ready when you are"
    }

    private func permissionsDidRefresh(hadMicrophone: Bool, hadAccessibility: Bool) {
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
