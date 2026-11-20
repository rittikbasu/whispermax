import AppKit
import CoreAudio
import Engine
import Foundation
import Observation

private enum WaveformHistory {
    static let sampleCount = 40
    static let activeFloor: CGFloat = 0.0012
    static let idleFloor: CGFloat = 0.0008
}

enum InsertionMethod: String, Codable, Equatable {
    case accessibility = "Direct Insert"
    case clipboard = "Clipboard Fallback"
    case copied = "Copied to Clipboard"
}

enum RecordingPhase: Equatable {
    case loadingModel
    case ready
    case starting
    case cancellingStart
    case recording
    case transcribing
    case inserted(InsertionMethod)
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
    case speechDetectionUnavailable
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
        case .speechDetectionUnavailable:
            return (
                "Speech detection is unavailable. Restart WhisperMax and try again.",
                "Couldn’t analyze speech",
                "Restart WhisperMax and try again",
                3.5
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

struct TranscriptEntry: Identifiable, Codable, Hashable {
    let id: UUID
    let text: String
    let createdAt: Date
    let duration: TimeInterval
    let insertionMethod: InsertionMethod
    let insertionTargetName: String?
    let insertionTargetBundleIdentifier: String?
    let modelName: String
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
    private let historyStore = HistoryStore()
    private let wordDictionaryStore = WordDictionaryStore()
    private let inputDeviceService = AudioInputDeviceService()
    private let inputPreferenceStore = AudioInputPreferenceStore()
    private let updateController: AppUpdateController
    let permissionsManager = PermissionsManager()
    private let insertionService = TextInsertionService()
    private let speechActivityService = SpeechActivityService()
    private let debugRecordingStore = DebugRecordingStore()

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
    private var pendingInsertionTarget: InsertionTargetContext?
    private(set) var transcribingAnimationStartTime: TimeInterval?

#if DEBUG
    var debugCapturedInsertionTargetBundleIdentifier: String? {
        guard phase == .recording else { return nil }
        return pendingInsertionTarget?.bundleIdentifier
    }
#endif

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
            phaseDidChange?(phase)
        }
    }

    var phaseDidChange: ((RecordingPhase) -> Void)?
    var onOnboardingComplete: (() -> Void)?

    // MARK: - Onboarding

    private enum ModelSetupState: Equatable {
        case idle
        case ready
        case failed(String)
    }

    private enum SpeechGate {
        static let minimumPeakProbability: Float = 0.5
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

    var sidebarSelection: SidebarSelection = .home
    var waveformLevels: [CGFloat] = Array(
        repeating: WaveformHistory.idleFloor,
        count: WaveformHistory.sampleCount
    )
    var recordingDuration: TimeInterval = 0
    var lastTranscript: String = ""
    var searchText: String = ""
    var history: [TranscriptEntry] = []
    var wordDictionary: [WordDictionaryEntry] = []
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
    var hotkeyInstructionText: String {
        if usesOptionTapShortcut {
            return "Option twice"
        }
        return hotkeyRegistrationFailure == nil ? "Control + Option + Shift + Space" : "the menu bar"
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

    init(updateController: AppUpdateController = AppUpdateController()) {
        self.updateController = updateController
        configureInputDeviceObservation()
        configurePermissionObservation()
        configureUpdateObservation()
    }

    var filteredHistory: [TranscriptEntry] {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            return history
        }

        return history.filter { entry in
            entry.text.localizedCaseInsensitiveContains(trimmedQuery)
                || entry.modelName.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    var sortedWordDictionary: [WordDictionaryEntry] {
        wordDictionary.sorted {
            $0.text.localizedCaseInsensitiveCompare($1.text) == .orderedAscending
        }
    }

    var formattedDuration: String {
        let total = Int(recordingDuration.rounded(.down))
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    var needsSetup: Bool {
        !microphoneGranted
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

    var shouldShowHomeUpdatePill: Bool {
        sidebarSelection == .home && availableUpdate != nil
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

    private var readySubtitle: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<12: return "Morning. What's on your mind?"
        case 12..<17: return "Afternoon. Keep talking."
        case 17..<21: return "Evening. Last thoughts?"
        default: return "Late night. We're listening."
        }
    }

    var homeSubtitle: String {
        if phase == .starting {
            return "Starting microphone…"
        }

        if phase == .cancellingStart {
            return "Cancelling recording start…"
        }

        if !microphoneGranted {
            return "Grant microphone access to start dictation"
        }

        if let modelPreparationError {
            return modelPreparationError
        }

        switch phase {
        case .loadingModel:
            return "Loading local model…"
        case .ready:
            return readySubtitle
        case .starting:
            return "Starting microphone…"
        case .cancellingStart:
            return "Cancelling recording start…"
        case .recording:
            return "Listening…"
        case .transcribing:
            return "Transcribing locally…"
        case .inserted(let method):
            switch method {
            case .accessibility, .clipboard:
                return insertionStatusText(verb: "Pasted", target: pendingInsertionTarget)
            case .copied:
                return "Copied to clipboard"
            }
        case .error(let issue):
            return issue.statusMessage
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

        phase = .starting
        statusText = "Starting…"
        let stop = StopSignal()
        stopSignal = stop
        dictationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                pendingInsertionTarget = nil
                dictationTask = nil
                stopSignal = nil
            }

            let dictation = Dictation<InsertionMethod>(
                record: { try await self.record(until: $0) },
                transcribe: { try await self.transcribe(samples: $0, using: transcriptionEngine) },
                polish: { TranscriptFormatter.normalize($0, preferredTerms: self.preferredTranscriptionTerms) },
                insert: { try await self.insertionService.insert($0, target: self.pendingInsertionTarget) },
                save: { samples, _, text, insertionMethod in
                    self.lastTranscript = text
                    let audioDuration = Double(samples.count) / AudioSampleDecoder.targetSampleRate
                    if let insertionMethod {
                        let storesInsertionTarget = insertionMethod != .copied
                        let entry = TranscriptEntry(
                            id: UUID(),
                            text: text,
                            createdAt: Date(),
                            duration: audioDuration,
                            insertionMethod: insertionMethod,
                            insertionTargetName: storesInsertionTarget ? self.pendingInsertionTarget?.displayName : nil,
                            insertionTargetBundleIdentifier: storesInsertionTarget ? self.pendingInsertionTarget?.bundleIdentifier : nil,
                            modelName: self.modelDisplayName
                        )
                        self.history.insert(entry, at: 0)
                        self.saveHistory()
                    }
                    self.debugRecordingStore.capture(
                        samples: samples,
                        recordingDuration: audioDuration,
                        result: insertionMethod.map(self.debugCaptureResult(for:)) ?? .noSpeech,
                        transcript: text.isEmpty ? nil : text,
                        insertionMethod: insertionMethod
                    )
                }
            )

            do {
                guard let insertionMethod = try await dictation.run(until: stop) else {
                    setNoSpeechDetected()
                    return
                }

                if let startedAt = transcribingAnimationStartTime {
                    let elapsedMilliseconds = (Date.timeIntervalSinceReferenceDate - startedAt) * 1_000
                    NSLog("WhisperMax ASR stop-to-insert: %@ %.0f ms", modelDisplayName, elapsedMilliseconds)
                }

                switch insertionMethod {
                case .accessibility, .clipboard:
                    statusText = insertionStatusText(verb: "Pasted", target: pendingInsertionTarget)
                case .copied:
                    statusText = "Copied to clipboard."
                }
                insertionTargetName = insertionMethod == .copied ? nil : pendingInsertionTarget?.displayName
                insertionTargetIcon = insertionMethod == .copied ? nil : pendingInsertionTarget?.icon
                phase = .inserted(insertionMethod)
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

#if DEBUG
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
        saveHistory()
    }

    func setHistoryRetentionLimit(_ limit: HistoryRetentionLimit) {
        guard historyRetentionLimit != limit else {
            return
        }

        historyRetentionLimit = limit
        historyStore.saveRetentionLimit(limit)
        saveHistory()
    }

    private func loadHistory() {
        historyRetentionLimit = historyStore.loadRetentionLimit()
        let loadedHistory = historyStore.load()
        history = historyStore.pruned(loadedHistory, limit: historyRetentionLimit)

        if loadedHistory.count != history.count {
            historyStore.save(history)
        }
    }

    private func saveHistory() {
        history = historyStore.pruned(history, limit: historyRetentionLimit)
        historyStore.save(history)
    }

    func filteredWordDictionary(matching query: String) -> [WordDictionaryEntry] {
        let trimmedQuery = normalizedDictionaryTerm(query)
        guard !trimmedQuery.isEmpty else {
            return sortedWordDictionary
        }

        return sortedWordDictionary.filter {
            $0.text.localizedCaseInsensitiveContains(trimmedQuery)
        }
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

    func deleteWordDictionaryEntry(_ entry: WordDictionaryEntry) {
        wordDictionary.removeAll { $0.id == entry.id }
        wordDictionaryStore.save(wordDictionary)
    }

    func deleteEntry(_ entry: TranscriptEntry) {
        history.removeAll { $0.id == entry.id }
        saveHistory()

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
        saveHistory()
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
            _ = try? await insertionService.insert(transcriptToCopy)
        }
    }

    func reinsert(_ entry: TranscriptEntry) {
        Task { @MainActor in
            _ = try? await insertionService.insert(entry.text)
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

    private var preferredTranscriptionTerms: [String] {
        wordDictionary.map(\.text)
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

        let deviceID = prepareInputDeviceForRecording()
        recordingDuration = 0
        lastTranscript = ""
        pendingInsertionTarget = insertionService.captureTargetContext()
        resetWaveform(active: true)
        let recorder = try await startRecorderWithRecovery(deviceID: deviceID)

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

    private func startRecorderWithRecovery(deviceID: AudioObjectID?) async throws -> AudioRecorderService {
        var attempt = 0
        var retryDelayMilliseconds = 120

        while true {
            try Task.checkCancellation()
            let recorder = AudioRecorderService(deviceID: deviceID) { [weak self] level, duration in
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
            guard await speechActivityService.prepare() else {
                await engine.shutdown()
                transcriptionEngine = nil
                showModelPreparationError(RecorderIssue.speechDetectionUnavailable.statusMessage)
                return
            }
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
        let diagnostics = await speechActivityService.analyzeSpeech(in: samples)
        try Task.checkCancellation()
        guard diagnostics.mode != .bypass else { throw RecorderIssue.speechDetectionUnavailable }

        let hasDetectedSpeech = diagnostics.speechRegions.contains(where: {
            $0.maxProbability >= SpeechGate.minimumPeakProbability
        })
        guard hasDetectedSpeech else { return "" }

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

    private func insertionStatusText(verb: String, target: InsertionTargetContext?) -> String {
        guard let displayName = target?.displayName, !displayName.isEmpty else {
            return "\(verb) into your app."
        }

        return "\(verb) into \(displayName)."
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

        guard phase != .recording, phase != .transcribing else {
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

    private func debugCaptureResult(for insertionMethod: InsertionMethod) -> DebugRecordingCaptureResult {
        switch insertionMethod {
        case .accessibility:
            return .inserted
        case .clipboard:
            return .clipboard
        case .copied:
            return .copied
        }
    }
}
