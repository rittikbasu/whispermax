import AppKit
import AVFoundation
import CoreAudio
@_exported import Engine
import Foundation
import Observation

private enum WaveformHistory {
    static let sampleCount = 40
    static let activeFloor: CGFloat = 0.0012
    static let idleFloor: CGFloat = 0.0008
}

enum RecordingPhase: Equatable {
    case loadingModel
    case ready
    case starting
    case cancellingStart
    case recording
    case transcribing
    case inserted(InsertionOutcome)
    case error(RecorderIssue)

    var isInsertedPhase: Bool {
        if case .inserted = self { return true }
        return false
    }

    var isErrorPhase: Bool {
        if case .error = self { return true }
        return false
    }
}

enum RecorderIssue: Equatable {
    case microphonePermissionRequired
    case noSpeechDetected
    case recordingStartFailed(String)
    case generic(String)

    private var presentation: (statusMessage: String, title: String, subtitle: String?, autoDismissDelay: TimeInterval) {
        switch self {
        case .microphonePermissionRequired:
            return (
                "Microphone access is required for local dictation.",
                "Microphone access needed",
                nil,
                4.2
            )
        case .noSpeechDetected:
            return (
                "No speech detected.",
                "No speech detected",
                "Try speaking a little louder or closer to the mic",
                2.2
            )
        case .recordingStartFailed(let message):
            return (
                message,
                "Couldn’t start recording",
                "Check your microphone and try again",
                2.4
            )
        case .generic(let message):
            return (message, "Try again", "Recorder reset", 1.8)
        }
    }

    var statusMessage: String { presentation.statusMessage }

    var title: String { presentation.title }

    var subtitle: String? { presentation.subtitle }

    var autoDismissDelay: TimeInterval { presentation.autoDismissDelay }
}

extension RecorderIssue: Error {}

enum OnboardingStep: Int, CaseIterable {
    case download
    case permissions
    case ready
}

enum OnboardingMode: Equatable {
    case full
    case modelRepair
}

enum SidebarSelection: String, CaseIterable {
    case home
    case dictionary
    case settings
}

struct PendingTranscriptDeletion: Equatable {
    let token = UUID()
    let entries: [TranscriptEntry]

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
    private let libraryDirectory: URL
    private let isRender: Bool
    private var recordingPlayer: AVAudioPlayer?
    private let wordDictionaryStore: WordDictionaryStore
    @ObservationIgnored private lazy var correctionLearning = wordDictionaryStore.loadLearning()
    @ObservationIgnored private var learnedNoticeTask: Task<Void, Never>?
    private let inputDeviceService = AudioInputDeviceService()
    private let inputPreferenceStore = AudioInputPreferenceStore()
    private let updateController: AppUpdateController
    let permissionsManager = PermissionsManager()
    private let insertionService = TextInsertionService()

    private var transcriptionEngine: FluidSpeechProEngine?
    private var modelPreparationTask: Task<Void, Never>?
    private var dictationTask: Task<Void, Never>?
    private var stopSignal: StopSignal?
    private var transcriptionShutdown: (id: UUID, task: Task<Void, Never>)?
    private var permissionMonitorTask: Task<Void, Never>?
    private var permissionMonitorBoostUntil: Date?
    private var accessibilityNotificationObserver: NSObjectProtocol?
    private var menuFeedbackResetTask: Task<Void, Never>?
    private var pendingDeleteResetTask: Task<Void, Never>?
    private var pendingPhaseResetTask: Task<Void, Never>?
    private(set) var transcribingAnimationStartTime: TimeInterval?

    var phase: RecordingPhase = .loadingModel {
        didSet {
            if phase != oldValue {
                pendingPhaseResetTask?.cancel()
                pendingPhaseResetTask = nil
            }
            if phase == .transcribing, oldValue != .transcribing {
                transcribingAnimationStartTime = Date.timeIntervalSinceReferenceDate
            } else if phase != .transcribing {
                transcribingAnimationStartTime = nil
            }
            phaseDidChange?(panelPhase)
        }
    }

    private var panelPhase: RecordingPhase {
        if learnedNotice != nil, phase == .ready || phase == .loadingModel { return .inserted(.pasted) }
        return phase
    }

    var phaseDidChange: ((RecordingPhase) -> Void)?
    var onOnboardingComplete: (() -> Void)?

    // MARK: - Onboarding

    private enum ModelSetupState: Equatable {
        case idle
        case ready
        case failed(String)
    }

    var hasCompletedOnboarding: Bool = false
    var onboardingMode: OnboardingMode = .full
    var onboardingStep: OnboardingStep = .download
    private var modelSetupState: ModelSetupState = .idle

    var onboardingSteps: [OnboardingStep] {
        guard onboardingMode == .modelRepair, !shouldResumePermissionsStep else {
            return OnboardingStep.allCases
        }

        return [.download, .ready]
    }

    var downloadProgress: Double {
        switch modelSetupState {
        case .ready:
            return 1.0
        case .idle, .failed:
            return 0
        }
    }

    var isDownloading: Bool {
        false
    }

    var downloadError: String? {
        if case .failed(let message) = modelSetupState {
            return message
        }
        return nil
    }

    var isDownloadComplete: Bool {
        if case .ready = modelSetupState {
            return true
        }
        return false
    }

    var isModelPrepared: Bool {
        phase == .ready && transcriptionEngine != nil
    }

    func startModelSetup() {
        guard ModelLocator.hasInstalledFluidSpeechProModel else {
            modelSetupState = .failed(ModelLocator.fluidSpeechProModelInstructions)
            return
        }

        markModelSetupReady()
    }

    func checkForModelAgain() {
        modelSetupState = .idle
        startModelSetup()
    }

    func advanceOnboarding() {
        if onboardingMode == .modelRepair, onboardingStep == .download, isDownloadComplete {
            onboardingStep = shouldResumePermissionsStep ? .permissions : .ready
            return
        }

        guard let nextIndex = OnboardingStep(rawValue: onboardingStep.rawValue + 1) else {
            completeOnboarding()
            return
        }
        onboardingStep = nextIndex
    }

    func completeOnboarding() {
        guard hasUsableModelAvailable else {
            enterModelRepairMode()
            startModelSetup()
            return
        }

        guard isModelPrepared else {
            startModelPreparation()
            return
        }

        hasCompletedOnboarding = true
        onboardingMode = .full
        FileManager.default.createFile(
            atPath: ModelLocator.onboardingCompleteFileURL.path,
            contents: nil
        )

        onOnboardingComplete?()

        startModelPreparation()
    }

    func loadOnboardingState() {
        let hasSentinel = FileManager.default.fileExists(
            atPath: ModelLocator.onboardingCompleteFileURL.path
        )
        let hasModel = ModelLocator.hasInstalledFluidSpeechProModel
        hasCompletedOnboarding = hasSentinel && hasModel

        if hasSentinel && !hasModel {
            onboardingMode = .modelRepair
            onboardingStep = .download
            modelSetupState = .failed(ModelLocator.fluidSpeechProModelInstructions)
            return
        }

        onboardingMode = .full

        if hasModel {
            modelSetupState = .ready
            onboardingStep = shouldResumePermissionsStep ? .permissions : .ready
        } else {
            modelSetupState = .failed(ModelLocator.fluidSpeechProModelInstructions)
            onboardingStep = .download
        }
    }

    private var shouldResumePermissionsStep: Bool {
        !permissionsManager.isMicrophoneGranted || !permissionsManager.isAccessibilityGranted
    }

    // MARK: - Main State

    var sidebarSelection: SidebarSelection = .home {
        didSet {
            if sidebarSelection != .settings { previousPage = sidebarSelection }
        }
    }
    private(set) var previousPage: SidebarSelection = .home
    var waveformLevels: [CGFloat] = Array(
        repeating: WaveformHistory.idleFloor,
        count: WaveformHistory.sampleCount
    )
    var recordingDuration: TimeInterval = 0
    var lastTranscript: String = ""
    var history: [TranscriptEntry] = []
    var dailyTotals: [String: DailyTotal] = [:]
    var wordDictionary: [WordDictionaryEntry] = []
    private(set) var learnedNotice: CorrectionLearning.Learned? {
        didSet { phaseDidChange?(panelPhase) }
    }
    var inputDevices: [AudioInputDevice] = []
    var statusText: String = "Loading local model..."
    var modelPreparationError: String?
    var modelDisplayName: String = "Fluid Speech Pro"
    var modelPath: String = ""
    var historyRetentionLimit: HistoryRetentionLimit = .defaultLimit
    var hotkeyRegistrationFailure: String?
    /// Double-tap Option needs Accessibility (global key monitoring); otherwise the Carbon hotkey is the shortcut.
    var usesOptionTapShortcut: Bool { accessibilityGranted }
    /// The key that stops dictation, shown next to "Stop" in the recorder panel.
    var hotkeyDisplay: String {
        if usesOptionTapShortcut {
            return GlobalHotkeyMonitor.OptionTapBehavior.stopsOnSingleTap ? "⌥" : "⌥⌥"
        }
        return hotkeyRegistrationFailure == nil ? "⌃⌥⇧ Space" : "Menu Bar"
    }
    var accessibilityGranted = false
    var microphoneGranted = false
    var microphonePermissionState: MicrophonePermissionState = .notDetermined
    var defaultInputDeviceID: AudioObjectID = kAudioObjectUnknown
    var inputPreference: AudioInputPreference = .systemDefault
    var menuFeedbackMessage: String?
    var pendingTranscriptDeletion: PendingTranscriptDeletion?
    var canCheckForUpdates = false
    var availableUpdate: AvailableAppUpdate?
    var insertionTargetName: String?
    var insertionTargetIcon: NSImage?

    func setGlobalHotkeyRegistrationFailure(status: Int32?) {
        hotkeyRegistrationFailure = status.map {
            "Global shortcut unavailable (system error \($0)). Start recording from the menu bar."
        }
    }

    init(
        updateController: AppUpdateController = AppUpdateController(),
        libraryDirectory: URL = ModelLocator.appSupportDirectory,
        isRender: Bool = false
    ) {
        self.updateController = updateController
        self.libraryDirectory = libraryDirectory
        self.wordDictionaryStore = WordDictionaryStore(directory: libraryDirectory)
        self.isRender = isRender
        guard !isRender else { return }
        configureInputDeviceObservation()
        configurePermissionObservation()
        configureUpdateObservation()
    }

    var formattedDuration: String {
        let total = Int(recordingDuration.rounded(.down))
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    var defaultInputDeviceName: String {
        inputDevices.first(where: { $0.audioObjectID == defaultInputDeviceID })?.name ?? "No Input Device"
    }

    var canCopyLastTranscript: Bool {
        transcriptToCopy != nil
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

    var unavailablePinnedInput: PinnedAudioInputPreference? {
        guard let preferredPinnedInput else {
            return nil
        }

        return preferredPinnedInput.resolvedDevice(in: inputDevices) == nil ? preferredPinnedInput : nil
    }

    var activeInputDisplayName: String {
        defaultInputDeviceName
    }

    var preferredInputDisplayName: String {
        switch inputPreference {
        case .systemDefault:
            return "System Default"
        case .pinned(let pinnedPreference):
            return "Pinned — \(pinnedPreference.name)"
        }
    }

    var inputMenuLabel: String {
        switch inputPreference {
        case .systemDefault:
            return "System Default"
        case .pinned(let pinnedPreference):
            return unavailablePinnedInput == nil
                ? pinnedPreference.name
                : "\(pinnedPreference.name) Unavailable"
        }
    }

    var appVersionDisplay: String {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(shortVersion) (\(buildVersion))"
    }

    var updatePrimaryDescription: String {
        if let availableUpdate {
            return "Update \(availableUpdate.version) available"
        }

        return "Current version \(appVersionDisplay)"
    }

    var updateSecondaryDescription: String {
        if availableUpdate != nil {
            return "Current version \(appVersionDisplay) · checks automatically"
        }

        return "Checks for updates automatically"
    }

    var updateActionTitle: String {
        guard let availableUpdate else {
            return "Check for Updates…"
        }

        return availableUpdate.isSimulated ? "View Update" : "Install Update…"
    }

    var menuPrimaryActionTitle: String {
        switch phase {
        case .loadingModel:
            return "Loading Model…"
        case .starting:
            return "Cancel Start"
        case .cancellingStart:
            return "Cancelling…"
        case .ready, .inserted, .error:
            return "Start Recording"
        case .recording:
            return "Stop Recording"
        case .transcribing:
            return "Transcribing…"
        }
    }

    var isMenuPrimaryActionEnabled: Bool {
        switch phase {
        case .loadingModel, .cancellingStart, .transcribing:
            return false
        default:
            return true
        }
    }

    func launch() {
        do {
            try ModelLocator.prepareDirectories()
        } catch {
            setError("Could not prepare Fluid Speech Pro Trial storage.")
            return
        }

        loadOnboardingState()
        inputPreference = inputPreferenceStore.load()
        loadHistory()
        wordDictionary = wordDictionaryStore.load()
        let previousLearning = correctionLearning
        correctionLearning.discardExpired(at: .now)
        if correctionLearning != previousLearning { wordDictionaryStore.saveLearning(correctionLearning) }
        refreshInputDevices()
        refreshPermissions()
        startPermissionMonitoring()
        syncUpdateState()
        statusText = idleStatusText

        guard hasCompletedOnboarding else { return }

        startModelPreparation()
        Task { await requestInitialPermissionsIfNeeded() }
    }

    func refreshPermissions() {
        guard !isRender else { return }
        boostPermissionMonitoring(for: 2.5)
        syncPermissionState()
    }

    func promptForAccessibility() {
        boostPermissionMonitoring(for: 10)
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
        setMenuFeedback("Using System Default")
    }

    func pinInputDevice(_ device: AudioInputDevice) {
        let pinnedPreference = PinnedAudioInputPreference(device: device)

        guard inputPreference != .pinned(pinnedPreference) else {
            return
        }

        inputPreference = .pinned(pinnedPreference)
        inputPreferenceStore.save(inputPreference)
        setMenuFeedback("Pinned \(device.name)")
    }

    func isPreferredInput(_ device: AudioInputDevice) -> Bool {
        guard let preferredPinnedInput else {
            return false
        }

        return preferredPinnedInput.matches(device)
    }

    func openAccessibilitySettings() {
        boostPermissionMonitoring(for: 10)
        permissionsManager.openAccessibilitySettings()
        refreshPermissions()
    }

    func openMicrophoneSettings() {
        permissionsManager.openMicrophoneSettings()
    }

    func beginMicrophonePermissionFlow() {
        boostPermissionMonitoring(for: 10)

        Task {
            switch permissionsManager.microphonePermissionState {
            case .authorized:
                microphoneGranted = true
            case .notDetermined:
                microphoneGranted = await permissionsManager.requestMicrophoneAccess()
            case .needsSettings, .unavailable:
                openMicrophoneSettings()
            }

            refreshPermissions()
        }
    }

    func checkForUpdates() {
        updateController.checkForUpdates()
    }

    func openAvailableUpdate() {
        guard let availableUpdate else {
            updateController.checkForUpdates()
            return
        }

        if availableUpdate.isSimulated, let releaseNotesURL = availableUpdate.releaseNotesURL {
            NSWorkspace.shared.open(releaseNotesURL)
        } else {
            updateController.checkForUpdates()
        }
    }

    func refreshUpdateState() {
        updateController.refreshState()
        syncUpdateState()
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
        guard dictationTask == nil else { return }

        guard phase != .loadingModel else {
            statusText = "Still loading the local model…"
            return
        }

        guard phase != .starting,
              phase != .cancellingStart,
              phase != .recording,
              phase != .transcribing else { return }

        guard let transcriptionEngine else {
            phase = .loadingModel
            statusText = "The model is still loading."
            startModelPreparation()
            return
        }

        insertionService.stopWatchingForCorrection()
        phase = .starting
        statusText = "Starting…"
        let stop = StopSignal()
        stopSignal = stop
        dictationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                dictationTask = nil
                stopSignal = nil
            }

            let dictation = makeDictation(using: transcriptionEngine)
            do {
                guard let insertion = try await dictation.run(until: stop) else {
                    setNoSpeechDetected()
                    return
                }

                if let startedAt = transcribingAnimationStartTime {
                    let elapsedMilliseconds = (Date.timeIntervalSinceReferenceDate - startedAt) * 1_000
                    NSLog("WhisperMax ASR stop-to-insert: %@ %.0f ms", modelDisplayName, elapsedMilliseconds)
                }

                insertionTargetName = insertion.appName
                insertionTargetIcon = insertion.appIcon
                switch insertion.outcome {
                case .pasted:
                    statusText = insertionStatusText(targetName: insertionTargetName)
                case .notLanded:
                    statusText = "Didn't land. It's on your clipboard, press ⌘V."
                }
                phase = .inserted(insertion.outcome)
                transitionToReady(after: 0.9)
            } catch is CancellationError {
                recordingDuration = 0
                resetWaveform(active: false)
                phase = self.transcriptionEngine == nil ? .loadingModel : .ready
                statusText = idleStatusText
            } catch let issue as RecorderIssue {
                setRecorderIssue(issue)
            } catch {
                setError(error.localizedDescription)
            }
        }
    }

    private func makeDictation(using engine: FluidSpeechProEngine) -> Dictation<TextInsertionService.Result> {
        let id = UUID()
        return Dictation(
            record: { try await self.record(until: $0) },
            transcribe: { try await self.transcribe(samples: $0, using: engine) },
            polish: { polish($0, dictionary: self.wordDictionary) },
            insert: {
                try await self.insertionService.insert($0, dictionary: self.wordDictionary,
                                                       log: self.libraryDirectory == ModelLocator.appSupportDirectory) { [weak self] pair in
                    self?.observeCorrection(pair, dictation: id)
                }
            },
            save: { samples, _, text, insertion in
                self.lastTranscript = text
                if let insertion {
                    let entry = TranscriptEntry(
                        id: id,
                        text: text,
                        createdAt: Date(),
                        duration: Double(samples.count) / AudioRecorderService.targetSampleRate,
                        outcome: insertion.outcome,
                        insertionTargetName: insertion.appName,
                        insertionTargetBundleIdentifier: insertion.bundleID,
                        modelName: self.modelDisplayName
                    )
                    self.library.append(entry)
                    self.dailyTotals = self.library.totals()
                    self.history.insert(entry, at: 0)
                    if self.history.count > self.historyRetentionLimit.rawValue {
                        self.history.removeLast()
                    }
                }
                self.library.keepRecording(samples, id: id)
            }
        )
    }

    private func observeCorrection(_ pair: Correction, dictation: UUID) {
        let previousLearning = correctionLearning
        let learned = correctionLearning.observe(pair, dictation: dictation, at: .now, isRealWord: { word in
            NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: "en_US", wrap: false,
                                                inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }, dictionary: &wordDictionary)
        if correctionLearning != previousLearning { wordDictionaryStore.saveLearning(correctionLearning) }
        guard let learned else { return }
        wordDictionaryStore.save(wordDictionary)
        learnedNotice = learned
        learnedNoticeTask?.cancel()
        learnedNoticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.learnedNotice = nil
        }
    }

    func undoLearnedCorrection() {
        guard let learnedNotice else { return }
        correctionLearning.undo(learnedNotice, dictionary: &wordDictionary)
        wordDictionaryStore.saveLearning(correctionLearning)
        wordDictionaryStore.save(wordDictionary)
        learnedNoticeTask?.cancel()
        self.learnedNotice = nil
    }

#if DEBUG
    func runInsertionCheck(samples: [Float], using engine: FluidSpeechProEngine, fixedText: String? = nil) async throws -> [String: Any] {
        wordDictionary = wordDictionaryStore.load()
        var dictation = makeDictation(using: engine)
        dictation.record = { _ in
            self.insertionService.enableExpandedAccessibilityTree()
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "company.thebrowser.Browser" {
                let deadline = ContinuousClock.now + .seconds(3)
                while self.insertionService.focusedFieldContains("", role: "AXTextArea") != true {
                    guard ContinuousClock.now < deadline else {
                        throw RecorderIssue.generic("Arc's test textarea did not get focus.")
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            return samples
        }
        if let fixedText { dictation.transcribe = { _ in fixedText } }
        guard let insertion = try await dictation.run(until: StopSignal()) else {
            throw RecorderIssue.noSpeechDetected
        }
        let result: [String: Any] = [
            "transcript": lastTranscript,
            "result": insertion.landing.rawValue,
            "outcome": insertion.outcome.rawValue,
            "bundleID": insertion.bundleID as Any? ?? NSNull(),
            "role": insertion.role as Any? ?? NSNull(),
            "insertMs": insertion.insertMs,
            "fieldContainsTranscript": insertionService.focusedFieldContains(lastTranscript) as Any? ?? NSNull(),
        ]
        await insertionService.waitForClipboardRestore()
        if fixedText != nil { await insertionService.waitForFieldWatch() }
        return result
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

    func stopRecording() {
        guard phase == .recording else { return }
        stopSignal?.fire()
    }

    func cancelRecording() {
        switch phase {
        case .starting, .recording, .transcribing:
            dictationTask?.cancel()
        default:
            return
        }
    }

    func clearHistory() {
        history.removeAll()
        library.replace(with: history)
    }

    func setHistoryRetentionLimit(_ limit: HistoryRetentionLimit) {
        guard historyRetentionLimit != limit else {
            return
        }

        historyRetentionLimit = limit
        HistoryRetentionLimit.saveRetentionLimit(limit)
        history = Array(history.prefix(limit.rawValue))
        library.replace(with: history)
    }

    private func loadHistory() {
        historyRetentionLimit = HistoryRetentionLimit.loadRetentionLimit()
        history = library.load(limit: historyRetentionLimit.rawValue)
        dailyTotals = library.totals()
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
        guard canAddWordDictionaryEntry(normalized) else {
            return
        }

        wordDictionary.append(
            WordDictionaryEntry(
                id: UUID(),
                text: normalized,
                createdAt: Date()
            )
        )
        wordDictionaryStore.save(wordDictionary)
    }

    @discardableResult
    func updateDictionaryEntry(_ id: UUID, word: String? = nil, forms: [String]? = nil) -> Bool {
        guard let index = wordDictionary.firstIndex(where: { $0.id == id }) else { return false }
        let entry = wordDictionary[index]
        let word = word.map(normalizedDictionaryTerm) ?? entry.text
        guard !word.isEmpty, !wordDictionary.contains(where: {
            $0.id != id && $0.text.compare(word, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) else { return false }
        wordDictionary[index] = WordDictionaryEntry(
            id: id, text: word, createdAt: entry.createdAt,
            heardAs: forms ?? entry.heardAs, learnedAt: entry.learnedAt
        )
        wordDictionaryStore.save(wordDictionary)
        return true
    }

    func fixWord(in entry: TranscriptEntry, range: NSRange, replacement: String) {
        let word = normalizedDictionaryTerm(replacement)
        guard !word.isEmpty, let index = history.firstIndex(where: { $0.id == entry.id }),
              history[index].text == entry.text, let range = Range(range, in: entry.text) else { return }
        var corrected = entry.text
        corrected.replaceSubrange(range, with: word)
        recordCorrection(word, for: String(entry.text[range]), in: &wordDictionary, at: Date())
        wordDictionaryStore.save(wordDictionary)
        history[index] = TranscriptEntry(
            id: entry.id, text: corrected, createdAt: entry.createdAt, duration: entry.duration,
            outcome: entry.outcome, insertionTargetName: entry.insertionTargetName,
            insertionTargetBundleIdentifier: entry.insertionTargetBundleIdentifier, modelName: entry.modelName
        )
        if index == 0 && lastTranscript == entry.text { lastTranscript = corrected }
        library.replace(with: history)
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
        wordDictionary.removeAll { $0.id == entry.id }
        wordDictionaryStore.save(wordDictionary)
    }

    func deleteEntry(_ entry: TranscriptEntry) {
        history.removeAll { $0.id == entry.id }
        library.replace(with: history)

        if let pendingTranscriptDeletion {
            self.pendingTranscriptDeletion = PendingTranscriptDeletion(
                entries: pendingTranscriptDeletion.entries + [entry]
            )
        } else {
            pendingTranscriptDeletion = PendingTranscriptDeletion(entries: [entry])
        }

        schedulePendingDeletionDismissal()
    }

    func undoPendingDeletion() {
        guard let pendingTranscriptDeletion else {
            return
        }

        pendingDeleteResetTask?.cancel()
        pendingDeleteResetTask = nil
        self.pendingTranscriptDeletion = nil

        history.append(contentsOf: pendingTranscriptDeletion.entries)
        history.sort { $0.createdAt > $1.createdAt }
        history = Array(history.prefix(historyRetentionLimit.rawValue))
        library.replace(with: history)
    }

    func copy(_ entry: TranscriptEntry) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.text, forType: .string)
    }

    func copyLastTranscript() {
        guard let transcriptToCopy else {
            return
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcriptToCopy, forType: .string)
        setMenuFeedback("Copied last transcript")
    }

    /// Pastes the last transcript into the focused app again (Control + Command + V).
    func pasteLastTranscript() {
        switch phase {
        case .starting, .cancellingStart, .recording, .transcribing:
            return
        default:
            break
        }
        guard let transcriptToCopy else { return }
        Task { @MainActor in
            _ = try? await insertionService.insert(transcriptToCopy, dictionary: wordDictionary)
        }
    }

    func reinsert(_ entry: TranscriptEntry) {
        guard let bundleID = entry.insertionTargetBundleIdentifier,
              bundleID != Bundle.main.bundleIdentifier,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            copy(entry)
            return
        }
        Task { @MainActor in
            app.activate()
            try? await Task.sleep(for: .milliseconds(150))
            _ = try? await insertionService.insert(entry.text, dictionary: wordDictionary)
        }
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

    private func configureUpdateObservation() {
        updateController.onStateChange = { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncUpdateState()
            }
        }
    }

    private func startPermissionMonitoring() {
        guard permissionMonitorTask == nil else {
            return
        }

        permissionMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.syncPermissionState()

                let isBoostActive = (self.permissionMonitorBoostUntil ?? .distantPast) > Date()
                let intervalMilliseconds: UInt64 = (isBoostActive || !self.microphoneGranted) ? 350 : 1500
                try? await Task.sleep(for: .milliseconds(intervalMilliseconds))
            }
        }
    }

    private func boostPermissionMonitoring(for duration: TimeInterval) {
        let nextDeadline = Date().addingTimeInterval(duration)
        if let existingDeadline = permissionMonitorBoostUntil, existingDeadline > nextDeadline {
            return
        }

        permissionMonitorBoostUntil = nextDeadline
    }

    private func syncUpdateState() {
        canCheckForUpdates = updateController.canCheckForUpdates
        availableUpdate = updateController.availableUpdate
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

    private func prepareInputDeviceForRecording() -> AudioObjectID? {
        refreshInputDevices()

        if let preferredPinnedInput {
            if let pinnedDevice = preferredPinnedInput.resolvedDevice(in: inputDevices) {
                return pinnedDevice.audioObjectID
            }
            setMenuFeedback("\(preferredPinnedInput.name) unavailable. Using System Default")
        }

        let defaultTransport = inputDevices.first { $0.audioObjectID == defaultInputDeviceID }?.transportType
        if defaultTransport == kAudioDeviceTransportTypeBluetooth
            || defaultTransport == kAudioDeviceTransportTypeBluetoothLE {
            return inputDevices.first { $0.transportType == kAudioDeviceTransportTypeBuiltIn }?.audioObjectID
        }
        return nil
    }

    private func record(until stop: StopSignal) async throws -> [Float] {
        microphoneGranted = await permissionsManager.requestMicrophoneAccess()
        try Task.checkCancellation()
        guard microphoneGranted else { throw RecorderIssue.microphonePermissionRequired }

        recordingDuration = 0
        lastTranscript = ""
        insertionService.enableExpandedAccessibilityTree()
        resetWaveform(active: true)
        let recorder = try await startRecorderWithRecovery(until: stop)

        statusText = "Listening…"
        phase = .recording
        await stop.wait()
        if Task.isCancelled {
            recorder.cancel()
            throw CancellationError()
        }

        statusText = "Transcribing locally…"
        phase = .transcribing
        return recorder.stop()
    }

    private func startRecorderWithRecovery(until stop: StopSignal) async throws -> AudioRecorderService {
        var attempt = 0
        var retryDelayMilliseconds = 120

        while true {
            try Task.checkCancellation()
            let recorder = AudioRecorderService(
                deviceID: prepareInputDeviceForRecording(),
                onDeviceLost: { [weak self] in if self?.phase == .recording { stop.fire() } }
            ) { [weak self] level, duration in
                guard let self else { return }
                self.recordingDuration = duration
                self.pushWaveform(level: CGFloat(level))
            }
            do {
                try await recorder.start()
                return recorder
            } catch {
                if error is CancellationError { throw error }

                if let recorderError = error as? AudioRecorderService.RecorderError {
                    NSLog("Recorder start attempt %d failed: %@", attempt + 1, recorderError.logDescription)
                } else {
                    NSLog("Recorder start attempt %d failed with unexpected error: %@", attempt + 1, error.localizedDescription)
                }

                guard attempt < 2 else {
                    let message = (error as? AudioRecorderService.RecorderError)?.errorDescription
                        ?? "Failed to start recording."
                    throw RecorderIssue.recordingStartFailed(message)
                }

                refreshInputDevices()
                try await Task.sleep(for: .milliseconds(retryDelayMilliseconds))
                retryDelayMilliseconds *= 2
                attempt += 1
            }
        }
    }

    private func preloadModel() async {
        guard ModelLocator.hasInstalledFluidSpeechProModel else {
            enterModelRepairMode()
            startModelSetup()
            return
        }

        modelPath = ModelLocator.fluidSpeechProModelURL.path
        modelDisplayName = "Fluid Speech Pro"
        let engine = FluidSpeechProEngine(modelURL: ModelLocator.fluidSpeechProModelURL)
        transcriptionEngine = engine

        do {
            let startedAt = Date.timeIntervalSinceReferenceDate
            try await engine.prepare()
            let elapsedMilliseconds = (Date.timeIntervalSinceReferenceDate - startedAt) * 1_000
            NSLog("WhisperMax ASR model ready: %@ %.0f ms", modelDisplayName, elapsedMilliseconds)
            modelPreparationError = nil
            phase = .ready
            statusText = idleStatusText
        } catch {
            await engine.shutdown()
            transcriptionEngine = nil
            guard !Task.isCancelled else { return }
            showModelPreparationError("Failed to prepare the local Fluid Speech Pro model: \(error.localizedDescription)")
        }
    }

    func retryModelPreparation() {
        guard modelPreparationError != nil, modelPreparationTask == nil else { return }
        modelPreparationError = nil
        phase = .loadingModel
        statusText = "Checking local model…"
        let modelURL = ModelLocator.fluidSpeechProModelURL
        modelPreparationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.modelPreparationTask = nil }

            let isValid = await Task.detached(priority: .userInitiated) {
                FluidSpeechProModelPackage.isValidInstallation(at: modelURL)
            }.value
            guard !Task.isCancelled else { return }

            guard isValid else {
                enterModelRepairMode()
                startModelSetup()
                return
            }

            await preloadModel()
        }
    }

    private func showModelPreparationError(_ message: String) {
        modelPreparationError = message
        phase = .loadingModel
        statusText = message
    }

    private func startModelPreparation() {
        guard modelPreparationTask == nil, transcriptionEngine == nil else { return }

        modelPreparationTask = Task { @MainActor [weak self] in
            await self?.preloadModel()
            self?.modelPreparationTask = nil
        }
    }

    func shutdownTranscriptionEngine() {
        guard let engine = transcriptionEngine else { return }
        dictationTask?.cancel()
        transcriptionEngine = nil
        let activeDictation = dictationTask
        let shutdownID = UUID()
        let shutdownTask = Task { @MainActor in
            if let activeDictation {
                await activeDictation.value
            }
            await engine.shutdown()
        }
        transcriptionShutdown = (shutdownID, shutdownTask)
    }

    func shutdownTranscriptionEngineAndWait() async {
        let engineBeingPrepared = transcriptionEngine
        modelPreparationTask?.cancel()
        if let modelPreparationTask {
            await modelPreparationTask.value
            self.modelPreparationTask = nil
        }

        dictationTask?.cancel()
        await dictationTask?.value

        if let shutdown = transcriptionShutdown {
            await shutdown.task.value
            if transcriptionShutdown?.id == shutdown.id {
                transcriptionShutdown = nil
            }
        }

        guard let engine = transcriptionEngine ?? engineBeingPrepared else { return }
        transcriptionEngine = nil
        await engine.shutdown()
    }

    private func requestInitialPermissionsIfNeeded() async {
        if permissionsManager.microphoneAuthorizationStatus == .notDetermined {
            microphoneGranted = await permissionsManager.requestMicrophoneAccess()
        } else {
            microphoneGranted = permissionsManager.isMicrophoneGranted
        }

        refreshPermissions()
    }

    private func transcribe(samples: [Float], using transcriptionEngine: FluidSpeechProEngine) async throws -> String {
        let output = try await transcriptionEngine.transcribe(samples: samples)
        NSLog("WhisperMax ASR warm inference: %@ %.0f ms", modelDisplayName, output.inferenceDuration * 1_000)
        return output.text
    }

    private func pushWaveform(level: CGFloat) {
        let clampedLevel = max(0, min(level, 1.0))
        let previous = waveformLevels.last ?? WaveformHistory.activeFloor
        let gatedLevel = clampedLevel < 0.015 ? 0 : clampedLevel
        let responsiveness: CGFloat = gatedLevel > previous ? 0.34 : 0.20
        let smoothedLevel = previous + (gatedLevel - previous) * responsiveness
        waveformLevels.append(smoothedLevel)
        if waveformLevels.count > WaveformHistory.sampleCount {
            waveformLevels.removeFirst(waveformLevels.count - WaveformHistory.sampleCount)
        }
    }

    private func resetWaveform(active: Bool) {
        waveformLevels = Array(
            repeating: active ? WaveformHistory.activeFloor : WaveformHistory.idleFloor,
            count: WaveformHistory.sampleCount
        )
    }

    private func setError(_ message: String) {
        setRecorderIssue(.generic(message))
    }

    private func setNoSpeechDetected() {
        setRecorderIssue(.noSpeechDetected)
    }

    private func setRecorderIssue(_ issue: RecorderIssue) {
        statusText = issue.statusMessage
        phase = .error(issue)
        recordingDuration = 0
        resetWaveform(active: false)
        transitionToReady(after: issue.autoDismissDelay)
    }

    private func transitionToReady(after delay: TimeInterval) {
        pendingPhaseResetTask?.cancel()
        pendingPhaseResetTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }

            guard let self else { return }
            guard self.phase != .starting,
                  self.phase != .cancellingStart,
                  self.phase != .recording,
                  self.phase != .transcribing else {
                return
            }

            self.phase = self.transcriptionEngine == nil ? .loadingModel : .ready
            self.statusText = self.idleStatusText
            self.insertionTargetName = nil
            self.insertionTargetIcon = nil
            self.recordingDuration = 0
            self.resetWaveform(active: false)
            self.pendingPhaseResetTask = nil
        }
    }

    private func insertionStatusText(targetName: String?) -> String {
        guard let targetName, !targetName.isEmpty else {
            return "Pasted into your app."
        }

        return "Pasted into \(targetName)."
    }

    private var idleStatusText: String {
        if !microphoneGranted {
            return "Grant microphone access to start dictation."
        }

        return transcriptionEngine == nil ? "Loading local model..." : "Ready when you are"
    }

    private func syncPermissionState() {
        microphonePermissionState = permissionsManager.microphonePermissionState
        accessibilityGranted = permissionsManager.isAccessibilityGranted
        microphoneGranted = permissionsManager.isMicrophoneGranted

        guard phase != .recording, phase != .transcribing, !phase.isInsertedPhase else {
            return
        }

        statusText = idleStatusText
    }

    private func setMenuFeedback(_ message: String) {
        menuFeedbackResetTask?.cancel()
        menuFeedbackMessage = message
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)

        menuFeedbackResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else {
                return
            }

            await MainActor.run {
                guard let self else { return }
                self.menuFeedbackMessage = nil
            }
        }
    }

    private var hasUsableModelAvailable: Bool {
        ModelLocator.hasInstalledFluidSpeechProModel
    }

    private func markModelSetupReady() {
        modelSetupState = .ready
        startModelPreparation()
    }

    private func enterModelRepairMode() {
        hasCompletedOnboarding = false
        onboardingMode = .modelRepair
        onboardingStep = .download
        modelSetupState = .idle
        modelPreparationError = nil
        shutdownTranscriptionEngine()
        modelPath = ""
        phase = .loadingModel
        statusText = "Speech model needs to be set up again."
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

    private var transcriptToCopy: String? {
        let trimmedLastTranscript = lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLastTranscript.isEmpty {
            return trimmedLastTranscript
        }

        return history.first?.text
    }
}
