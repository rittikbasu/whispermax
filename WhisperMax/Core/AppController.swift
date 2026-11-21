import AppKit
import AVFoundation
import CoreAudio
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
    let entries: [Library.DeletedTranscript]

    var count: Int {
        entries.count
    }

    var title: String {
        count == 1 ? "Transcript deleted" : "\(count) transcripts deleted"
    }
}

@MainActor
@Observable
final class AppController {
    @ObservationIgnored private lazy var library = Library(directory: libraryDirectory)
    @ObservationIgnored private var historyMutations: [(AppController) -> Void] = []
    @ObservationIgnored private var pendingNever = 0
    private(set) var historyPreparing = false
    private let libraryDirectory: URL
    private let isRender: Bool
    private var recordingPlayer: AVAudioPlayer?
    private let wordDictionaryStore: WordDictionaryStore
    @ObservationIgnored private var correctionLearning = CorrectionLearning()
    @ObservationIgnored private var dictionaryLoaded = false
    @ObservationIgnored private var learnedNoticeTask: Task<Void, Never>?
    private let inputDeviceService = AudioInputDeviceService()
    private let inputPreferenceStore = AudioInputPreferenceStore()
    let permissionsManager = PermissionsManager()
    private let insertionService: TextInsertionService

    private var transcriptionEngine: FluidSpeechProEngine?
    private var modelPreparationTask: Task<Void, Never>?
    private var dictationTask: Task<Void, Never>?
    private var stopSignal: StopSignal?
    private weak var disconnectedStop: StopSignal?
    private var accessibilityNotificationObserver: NSObjectProtocol?
    private var pendingDeleteResetTask: Task<Void, Never>?
    private var pendingPhaseResetTask: Task<Void, Never>?

    var phase: RecordingPhase = .loadingModel {
        didSet {
            if phase == .starting { recorderRecoveryText = nil }
            if !phase.canCancelDictation, onboardingTaps == 2 { onboardingTaps = 0 }
            pendingPhaseResetTask?.cancel()
            pendingPhaseResetTask = nil
            if let duration = phase.noticeDuration { transitionToReady(after: duration) }
            showLearnedNoticeIfReady()
            phaseDidChange?(phase)
        }
    }

    var phaseDidChange: ((RecordingPhase) -> Void)?
    var recorderMeterDidChange: (() -> Void)?
    var recorderDidDismiss: (() -> Void)?
    var hotkeyConfigurationDidChange: (() -> Void)?
    var shortcutScopeDidChange: (() -> Void)?

    var hasCompletedOnboarding = false
    var modelSetup: ModelSetup = .idle
    var onboardingText = ""
    var onboardingTaps = 0
    private var onboardingTrial: (id: UUID, retained: Bool)?
    private(set) var onboardingReceiptFailed = false
    @ObservationIgnored weak var onboardingEditor: NSTextView?
    private var trialDictationActive = false

    private var onboardingReceipt: URL {
        libraryDirectory.appendingPathComponent(ModelLocator.onboardingCompleteFileURL.lastPathComponent)
    }

    var onboardingTrialSucceeded: Bool {
        guard let trial = onboardingTrial else { return false }
        _ = historyRevision
        return !trial.retained || (!historyPreparing && library.entry(id: trial.id) != nil)
    }

    var onboardingTrialNeedsSave: Bool { onboardingTrial != nil && !onboardingTrialSucceeded }

    var onboardingReady: Bool {
        microphoneGranted && accessibilityGranted && modelSetup == .ready
    }

    var focusedOnboardingEditor: NSTextView? {
        guard !hasCompletedOnboarding, onboardingReady, let editor = onboardingEditor,
              let window = editor.window, window.isKeyWindow, window.firstResponder === editor,
              isRender || NSApp.isActive else { return nil }
        return editor
    }

    var canUseRecordingShortcut: Bool {
        hasCompletedOnboarding || trialDictationActive || focusedOnboardingEditor != nil
    }

    func beginOnboardingSetup() {
        if modelSetup == .idle { startModelPreparation() }
    }

    func loadOnboardingState() {
        hasCompletedOnboarding = FileManager.default.fileExists(atPath: onboardingReceipt.path)
    }

    func completeOnboarding() {
        guard !hasCompletedOnboarding, onboardingReady, onboardingTrialSucceeded,
              !phase.canCancelDictation, phase != .cancellingStart else { return }
        do {
            try Data().write(to: onboardingReceipt, options: .atomic)
        } catch {
            onboardingReceiptFailed = true
            return
        }
        onboardingEditor?.string = ""
        onboardingText = ""
        onboardingTrial = nil
        recorderRecoveryText = nil
        sidebarSelection = .home
        hasCompletedOnboarding = true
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
    private(set) var historyCount = 0
    private(set) var historyRevision = 0

    func historyEntry(at index: Int) -> TranscriptEntry? {
        _ = historyRevision
        return library.page(at: index).dropFirst(index % Library.pageSize).first
    }

    func historyEntry(number: Int) -> TranscriptEntry? { library.entry(number: number) }
    func historyIndex(before date: Date) -> Int { library.index(before: date) }
    func searchHistory(_ query: String) async -> [Library.SearchHit] { await library.search(query) }
    func mostUsedApp(since start: Date?) async -> String? { await library.mostUsedApp(since: start) }

    var dailyTotals: [String: DailyTotal] = [:]
    var wordDictionary: [WordDictionaryEntry] = []
    private(set) var learnedNotice: CorrectionLearning.Learned? {
        didSet { phaseDidChange?(phase) }
    }
    var canUndoLearnedCorrection: Bool { learnedNotice != nil && (phase == .ready || phase == .loadingModel) }
    var inputDevices: [AudioInputDevice] = []
    var statusText: String = "Loading local model..."
    private let modelDisplayName = "Fluid Speech Pro"
    private(set) var historyRetention: HistoryRetention = .forever
    private(set) var legacyHistoryLimit: Int?
    private(set) var historyStorageMessage: String?
    private(set) var historyRetryMessage: String?
    private(set) var dictionaryCleanupNeeded = false
    private(set) var dictionaryStorageMessage: String?
    var shortcutModifier: ShortcutModifier = .option {
        didSet { if !isRender { UserDefaults.standard.set(shortcutModifier.rawValue, forKey: "ShortcutModifier") } }
    }
    var isRecordingShortcut = false {
        didSet { if isRecordingShortcut { shortcutScopeDidChange?() } }
    }
    private var hotkeyRegistrationFailure = false
    var usesOptionTapShortcut: Bool { accessibilityGranted }
    var hotkeyDisplay: String {
        accessibilityGranted ? shortcutModifier.symbol : hotkeyRegistrationFailure ? "Menu Bar" : "⌃⌥⇧ Space"
    }
    var accessibilityGranted = false
    var microphoneGranted = false
    var microphonePermissionState: MicrophonePermissionState = .notDetermined
    var defaultInputDeviceID: AudioObjectID = kAudioObjectUnknown
    var inputPreference: AudioInputPreference = .systemDefault
    var pendingTranscriptDeletion: PendingTranscriptDeletion?
    private(set) var insertionTargetIcon: NSImage?
    private(set) var missedCopyChangeCount: Int?
    private(set) var recorderRecoveryText: String?

    func setGlobalHotkeyRegistrationFailure(status: Int32?) {
        hotkeyRegistrationFailure = status != nil
    }

    init(
        libraryDirectory: URL = ModelLocator.appSupportDirectory,
        isRender: Bool = false,
        insertionService: TextInsertionService? = nil
    ) {
        self.libraryDirectory = libraryDirectory
        self.wordDictionaryStore = WordDictionaryStore(directory: libraryDirectory)
        self.isRender = isRender
        self.insertionService = insertionService ?? TextInsertionService(isOffscreen: isRender)
        guard !isRender else { return }
        configureInputDeviceObservation()
        configurePermissionObservation()
    }

    var canPasteLastTranscript: Bool {
        hasCompletedOnboarding && accessibilityGranted && !phase.canCancelDictation
            && phase != .cancellingStart && historyCount > 0
    }

    var prefersSystemDefaultInput: Bool {
        if case .systemDefault = inputPreference {
            return true
        }
        return false
    }

    var preferredPinnedInput: PinnedAudioInputPreference? {
        if case .pinned(let pinnedPreference) = inputPreference {
            return pinnedPreference
        }
        return nil
    }

    var defaultInputIsBluetooth: Bool {
        let transport = inputDevices.first { $0.audioObjectID == defaultInputDeviceID }?.transportType
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    func launch() {
        do {
            try ModelLocator.prepareDirectories()
        } catch {
            setError("Couldn’t open local storage.")
            return
        }

        loadOnboardingState()
        inputPreference = inputPreferenceStore.load()
        let defaults = UserDefaults.standard
        shortcutModifier = defaults.string(forKey: "ShortcutModifier").flatMap(ShortcutModifier.init(rawValue:)) ?? .option
        loadHistory(defaults: defaults)
        _ = loadDictionary()
        refreshInputDevices()
        refreshPermissions()
        statusText = idleStatusText

        guard hasCompletedOnboarding else { return }

        startModelPreparation()
    }

    func loadHistory(defaults: UserDefaults, migrateInBackground: Bool? = nil) {
        guard !historyPreparing else { return }
        let retention = defaults.string(forKey: "HistoryRetention").flatMap(HistoryRetention.init(rawValue:))
        let limit = defaults.integer(forKey: "HistoryRetentionLimit")
        legacyHistoryLimit = retention == nil && [100, 500, 1000].contains(limit) ? limit : nil
        historyRetention = retention ?? .forever
        if (migrateInBackground ?? !isRender) && library.needsPreparation {
            historyPreparing = true
            let directory = libraryDirectory, retention = historyRetention, limit = legacyHistoryLimit
            Task.detached(priority: .userInitiated) { @Sendable [weak self] in
                let migrated = Library(directory: directory)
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
        for mutation in mutations { mutation(self) }
    }

    private func queueHistoryMutation(_ mutation: @escaping (AppController) -> Void) -> Bool {
        guard historyPreparing else { return false }
        historyMutations.append(mutation)
        return true
    }

    func refreshPermissions() {
        guard !isRender else { return }
        syncPermissionState()
    }

    func promptForAccessibility() {
        permissionsManager.promptForAccessibility()
        refreshPermissions()
    }

    func beginAccessibilityPermissionFlow() {
        promptForAccessibility()
        openAccessibilitySettings()
    }

    func refreshInputDevices() {
        guard !isRender else { return }
        do {
            let snapshot = try inputDeviceService.snapshot()
            inputDevices = snapshot.devices
            defaultInputDeviceID = snapshot.defaultDeviceID
            migratePinnedInputPreferenceIfNeeded()
        } catch {
            inputDevices = []
            defaultInputDeviceID = kAudioObjectUnknown
        }
    }

    func useSystemDefaultInput() {
        guard !prefersSystemDefaultInput else {
            return
        }

        inputPreference = .systemDefault
        inputPreferenceStore.save(inputPreference)
    }

    func pinInputDevice(_ device: AudioInputDevice) {
        let pinnedPreference = PinnedAudioInputPreference(device: device)

        guard inputPreference != .pinned(pinnedPreference) else {
            return
        }

        inputPreference = .pinned(pinnedPreference)
        inputPreferenceStore.save(inputPreference)
    }

    func isPreferredInput(_ device: AudioInputDevice) -> Bool {
        guard let preferredPinnedInput else {
            return false
        }

        return preferredPinnedInput.matches(device)
    }

    func openAccessibilitySettings() {
        permissionsManager.openAccessibilitySettings()
        refreshPermissions()
    }

    func openMicrophoneSettings() {
        permissionsManager.openMicrophoneSettings()
    }

    func beginMicrophonePermissionFlow() {
        Task {
            switch permissionsManager.microphonePermissionState {
            case .authorized:
                break
            case .notDetermined:
                _ = await permissionsManager.requestMicrophoneAccess()
            case .needsSettings, .unavailable:
                openMicrophoneSettings()
            }

            refreshPermissions()
        }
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
        let editor = focusedOnboardingEditor
        guard dictationTask == nil, hasCompletedOnboarding || editor != nil else { return }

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

        guard microphoneGranted else { setRecorderIssue(.microphonePermissionRequired); return }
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

        trialDictationActive = editor != nil
        if canUndoLearnedCorrection { clearLearnedNotice() }
        phase = .starting
        insertionService.stopWatchingForCorrection()
        statusText = "Starting…"
        let stop = StopSignal()
        stopSignal = stop
        let trialTarget: (() -> NSTextView?)? = editor.map { editor in
            { [weak self, weak editor] in
                guard let editor, self?.focusedOnboardingEditor === editor else { return nil }
                return editor
            }
        }
        dictationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                trialDictationActive = false
                dictationTask = nil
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
        } catch let issue as RecorderIssue {
            if Task.isCancelled { returnToIdle() } else { setRecorderIssue(issue) }
        } catch {
            setError("Couldn’t finish the dictation.")
        }
    }

    private func makeDictation(using engine: FluidSpeechProEngine, stop: StopSignal? = nil,
                               trialTarget: (() -> NSTextView?)? = nil) -> Dictation<TextInsertionService.Result> {
        let id = UUID()
        let canSend: (() -> Bool)? = trialTarget == nil ? { self.canSendDictation() } : nil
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
                        localEditor: trialTarget, onCorrection: { [weak self] pair in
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
                    let retained = self.historyRetention != .never && self.pendingNever == 0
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
                    self.saveDictation(entry)
                    if trialTarget != nil, insertion?.landing == .landed, !Task.isCancelled {
                        self.onboardingTrial = (id, retained)
                        self.onboardingReceiptFailed = false
                    }
                } else {
                    self.lastTranscript = ""
                    if !self.historyPreparing { self.retryHistoryCleanup() }
                }
                self.saveRecording(samples, id: id)
            }
        )
    }

    private func loadDictionary() -> Bool {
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
        let engine = FluidSpeechProEngine(modelURL: libraryDirectory)
        var pipeline = makeDictation(using: engine, trialTarget: trialTarget)
        pipeline.record = { _ in Array(repeating: 0.25, count: 16_000) }
        pipeline.transcribe = { _ in text }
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
        // Suppress a retract animation for explicit dismissal.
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

    func clearHistory() {
        switch phase {
        case .error(.unsent), .inserted(.notLanded): dismissRecorderNotice()
        default: break
        }
        recorderRecoveryText = nil
        if !queueHistoryMutation({ $0.eraseHistory() }) { eraseHistory() }
    }

    private func eraseHistory() {
        discardPendingDeletion()
        defer { updateHistoryStorageStatus() }
        guard library.clearHistory(includingRecordings: historyRetention == .never) else {
            historyStorageMessage = "Could not clear history. Try again."
            return
        }
        lastTranscript = ""
        historyStorageMessage = nil
    }

    func setHistoryRetention(_ retention: HistoryRetention, defaults: UserDefaults = .standard) {
        if queueHistoryMutation({ $0.setHistoryRetention(retention, defaults: defaults) }) {
            if retention == .never {
                pendingNever += 1
                defaults.set(retention.rawValue, forKey: "HistoryRetention")
                discardPendingDeletion()
                stopKeepingPrivateHistory()
            }
            return
        }
        let now = Date()
        if retention != .never,
           legacyHistoryLimit != nil || (retention.cutoff(from: now) ?? .distantPast) < (historyRetention.cutoff(from: now) ?? .distantPast) {
            retryHistoryCleanup()
            guard !library.cleanupFailed, legacyHistoryLimit == nil || !library.appendFailed else { return }
        }
        discardPendingDeletion()
        historyRetention = retention
        legacyHistoryLimit = nil
        if retention == .never {
            pendingNever = max(0, pendingNever - 1)
            stopKeepingPrivateHistory()
        }
        if pendingNever == 0 {
            defaults.set(retention.rawValue, forKey: "HistoryRetention")
            defaults.removeObject(forKey: "HistoryRetentionLimit")
        }
        retryHistoryCleanup()
    }

    private func stopKeepingPrivateHistory() {
        if case .error(.unsent) = phase, recorderRecoveryText == nil { dismissRecorderNotice() }
        lastTranscript = ""
        recordingPlayer?.stop()
        recordingPlayer = nil
    }

    func retryHistoryCleanup() {
        guard !historyPreparing else { return }
        _ = library.load(retention: historyRetention, limit: legacyHistoryLimit)
        updateHistoryStorageStatus()
    }

    func saveDictation(_ entry: TranscriptEntry, now: Date = Date()) {
        if pendingNever > 0 || (historyPreparing && historyRetention == .never) {
            let words = entry.text.split(whereSeparator: \.isWhitespace).count
            let seconds = entry.duration, date = entry.createdAt
            let count: (AppController) -> Void = {
                $0.library.countDictation(words: words, seconds: seconds, at: date, retention: $0.historyRetention,
                                          limit: $0.legacyHistoryLimit, now: now)
                $0.updateHistoryStorageStatus()
            }
            if !queueHistoryMutation(count) { count(self) }
            return
        }
        if queueHistoryMutation({ $0.saveDictation(entry, now: now) }) { return }
        if historyRetention != .never { lastTranscript = entry.text }
        library.append(entry, retention: historyRetention, limit: legacyHistoryLimit, now: now)
        updateHistoryStorageStatus()
    }

    func saveRecording(_ samples: [Float], id: UUID) {
        guard pendingNever == 0, historyRetention != .never else { return }
        if queueHistoryMutation({ $0.saveRecording(samples, id: id) }) { return }
        library.keepRecording(samples, id: id, retention: historyRetention)
    }

    private func updateHistoryStorageStatus() {
        historyCount = library.count
        historyRevision += 1
        dailyTotals = library.totals()
        historyRetryMessage = [
            library.cleanupFailed ? "Could not finish history cleanup." : nil,
            library.appendFailed ? "Could not save the transcript." : nil,
            library.totalsFailed ? "Could not save daily totals." : nil
        ].compactMap { $0 }.joined(separator: " ")
        if historyRetryMessage?.isEmpty == true { historyRetryMessage = nil }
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
        guard !word.isEmpty, let range = Range(range, in: entry.text), !range.isEmpty, library.contains(entry) else {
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
        guard !isRender else { return nil }
        let url = library.recordingsDirectory.appendingPathComponent("\(entry.id.uuidString).wav")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func playRecording(_ url: URL) {
        recordingPlayer?.stop()
        recordingPlayer = try? AVAudioPlayer(contentsOf: url)
        recordingPlayer?.play()
    }

    func deleteWordDictionaryEntry(_ entry: WordDictionaryEntry) {
        guard loadDictionary() else { return }
        _ = saveDictionary(wordDictionary.filter { $0.id != entry.id })
    }

    func deleteEntry(_ entry: TranscriptEntry) {
        guard !historyPreparing, let deletion = library.delete(entry) else {
            historyStorageMessage = "Could not delete the transcript. Try again."
            return
        }
        if lastTranscript == entry.text { lastTranscript = "" }
        updateHistoryStorageStatus()
        historyStorageMessage = nil
        pendingTranscriptDeletion = PendingTranscriptDeletion(entries: (pendingTranscriptDeletion?.entries ?? []) + [deletion])
        schedulePendingDeletionDismissal()
    }

    func undoPendingDeletion() {
        if queueHistoryMutation({ $0.undoPendingDeletion() }) { return }
        guard let pendingTranscriptDeletion else { return }
        guard library.restore(pendingTranscriptDeletion.entries, retention: historyRetention, limit: legacyHistoryLimit) else {
            pendingDeleteResetTask?.cancel()
            historyStorageMessage = "Could not restore the transcript. Try again."
            return
        }
        updateHistoryStorageStatus()
        historyStorageMessage = nil
        discardPendingDeletion()
    }

    func copy(_ entry: TranscriptEntry) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.text, forType: .string)
    }

    /// Pastes the last transcript into the focused app again (Control + Command + V).
    func pasteLastTranscript() {
        refreshPermissions()
        guard canPasteLastTranscript, let transcript = historyEntry(at: 0)?.text else { return }
        Task { @MainActor in
            guard canSendDictation() else { return }
            _ = try? await insertionService.insert(transcript, dictionary: wordDictionary, mayWriteClipboard: canSendDictation)
        }
    }

    private func canSendDictation() -> Bool {
        isRender ? accessibilityGranted : permissionsManager.isAccessibilityGranted
    }

    private func configureInputDeviceObservation() {
        inputDeviceService.startObserving { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshInputDevices()
            }
        }
    }

    private func configurePermissionObservation() {
        accessibilityNotificationObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncPermissionState()
            }
        }
    }

    private func discardPendingDeletion() {
        pendingDeleteResetTask?.cancel()
        pendingDeleteResetTask = nil
        pendingTranscriptDeletion = nil
    }

    private func schedulePendingDeletionDismissal() {
        pendingDeleteResetTask?.cancel()
        pendingDeleteResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4.25))
            guard !Task.isCancelled else {
                return
            }

            self?.pendingTranscriptDeletion = nil
            self?.pendingDeleteResetTask = nil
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

    var effectiveInput: AudioInputDevice? {
        recordingInputOverride ?? inputDevices.first { $0.audioObjectID == defaultInputDeviceID }
    }

    var usesBuiltInInputFallback: Bool {
        defaultInputIsBluetooth && preferredPinnedInput?.resolvedDevice(in: inputDevices) == nil
            && recordingInputOverride != nil
    }

    private var recordingInputOverride: AudioInputDevice? {
        if let pinnedDevice = preferredPinnedInput?.resolvedDevice(in: inputDevices) {
            return pinnedDevice
        }

        if defaultInputIsBluetooth {
            return inputDevices.first { $0.transportType == kAudioDeviceTransportTypeBuiltIn }
        }
        return nil
    }

    private func prepareInputDeviceForRecording() -> AudioObjectID? {
        refreshInputDevices()
        return recordingInputOverride?.audioObjectID
    }

    private func record(until stop: StopSignal, expandAccessibility: Bool) async throws -> [Float] {
        microphoneGranted = await permissionsManager.requestMicrophoneAccess()
        try Task.checkCancellation()
        guard microphoneGranted else { throw RecorderIssue.microphonePermissionRequired }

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
                deviceID: prepareInputDeviceForRecording(),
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

                refreshInputDevices()
                try await Task.sleep(for: .milliseconds(retryDelayMilliseconds))
                retryDelayMilliseconds *= 2
                attempt += 1
            }
        }
    }

    private func preloadModel() async throws -> Bool {
        guard ModelLocator.hasInstalledFluidSpeechProModel else { return false }

        let engine = FluidSpeechProEngine(modelURL: ModelLocator.fluidSpeechProModelURL)
        let startedAt = ContinuousClock.now
        do {
            try await engine.prepare()
            try Task.checkCancellation()
        } catch {
            await engine.shutdown()
            throw error
        }
        transcriptionEngine = engine
        NSLog("WhisperMax ASR model ready: %@ %.0f ms", modelDisplayName, (ContinuousClock.now - startedAt) / .milliseconds(1))
        return true
    }

    func retryModelPreparation() {
        guard modelSetup == .missing || modelSetup == .failed else { return }
        startModelPreparation()
    }

#if DEBUG
    var trialSpeechFixture: (() async throws -> String)?
    var prepareModelFixture: (() async throws -> Bool)?
    var beforeHistoryMigrationCommit: (() async -> Void)?
#endif

    private func startModelPreparation() {
        guard modelPreparationTask == nil, modelSetup != .ready else { return }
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
            defer { modelPreparationTask = nil }

            do {
                let prepared: Bool
#if DEBUG
                if let prepareModelFixture { prepared = try await prepareModelFixture() }
                else { prepared = try await preloadModel() }
#else
                prepared = try await preloadModel()
#endif
                guard !Task.isCancelled else { return }
                modelSetup = prepared ? .ready : .missing
            } catch {
                guard !Task.isCancelled else { return }
                modelSetup = .failed
                NSLog("WhisperMax could not prepare the speech model: %@", error.localizedDescription)
            }
            phase = .ready
            statusText = idleStatusText
        }
    }

    func shutdownTranscriptionEngineAndWait() async {
        modelPreparationTask?.cancel()
        await modelPreparationTask?.value
        dictationTask?.cancel()
        await dictationTask?.value
        let engine = transcriptionEngine
        transcriptionEngine = nil
        await engine?.shutdown()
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
        if !microphoneGranted {
            return "Grant microphone access to start dictation."
        }

        return modelSetup != .ready ? "Loading local model..." : "Ready when you are"
    }

    private func syncPermissionState() {
        updatePermissions(microphone: permissionsManager.microphonePermissionState,
                          accessibility: permissionsManager.isAccessibilityGranted)
    }

    func updatePermissions(microphone: MicrophonePermissionState, accessibility: Bool) {
        let wasReady = onboardingReady
        let accessibilityChanged = accessibilityGranted != accessibility
        microphonePermissionState = microphone
        microphoneGranted = microphone == .authorized
        accessibilityGranted = accessibility
        if wasReady, !onboardingReady { shortcutScopeDidChange?() }
        if accessibilityChanged { hotkeyConfigurationDidChange?() }

        if (microphoneGranted && phase == .error(.microphonePermissionRequired))
            || (accessibilityGranted && phase == .error(.accessibilityPermissionRequired)) { dismissRecorderNotice() }
        guard phase != .recording, phase != .transcribing, !phase.isInsertedPhase, !phase.dismissesRecorderNotice else {
            return
        }

        statusText = idleStatusText
    }

    private func migratePinnedInputPreferenceIfNeeded() {
        guard case .pinned(let pinnedPreference) = inputPreference,
              pinnedPreference.needsUIDMigration,
              let resolvedDevice = pinnedPreference.resolvedDevice(in: inputDevices)
        else {
            return
        }

        let migratedPreference = PinnedAudioInputPreference(device: resolvedDevice)
        inputPreference = .pinned(migratedPreference)
        inputPreferenceStore.save(inputPreference)
    }
}
