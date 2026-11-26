import AppKit
import SwiftUI

extension EnvironmentValues { @Entry var onboardingDemo: (time: Double, reduceMotion: Bool)? }

struct OnboardingView: View {
    @Environment(AppController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.onboardingDemo) private var demo
    @State private var loopStart = Date()

    private struct Moment {
        enum Object: Hashable { case microphone, accessibility, model, trial, shortcuts }
        var object: Object
        var headline: String? = nil
        var sentence: String? = nil
        var footer: String? = nil
        var button: (title: String, action: () -> Void)? = nil
    }

    private var scale: CGFloat {
        let sizes: [DynamicTypeSize] = [.xLarge, .xxLarge, .xxxLarge, .accessibility1, .accessibility2,
                                        .accessibility3, .accessibility4, .accessibility5]
        return 1 + 0.15 * CGFloat(sizes.prefix { $0 <= typeSize }.count)
    }
    private var headlineSize: CGFloat { 28 * scale }
    private var bodySize: CGFloat { 14 * scale }
    private var smallSize: CGFloat { 13 * scale }
    private var symbol: String { controller.shortcutModifier.symbol }
    private var reduceMotion: Bool { demo?.reduceMotion ?? systemReduceMotion }
    private var download: FluidSpeechProModelPackage.Progress? { controller.modelDownload }
    private var fraction: Double { min(1, Double(download?.received ?? 0) / Double(max(1, download?.total ?? 0))) }
    private var progressText: String? { download.map { _ in "Downloading the speech model, \(Int(fraction * 100))%" } }

    private var moment: Moment {
        let permissions = controller.permissions
        if !permissions.microphoneGranted {
            return Moment(object: .microphone, headline: "Think out loud.",
                          sentence: "Tap \(symbol) twice and talk. Your words appear wherever your cursor is. Nothing you say leaves this Mac.",
                          footer: progressText,
                          button: (permissions.microphonePermissionState == .notDetermined ? "Allow Microphone" : "Open System Settings",
                                   permissions.beginMicrophonePermissionFlow))
        }
        if !permissions.accessibilityGranted {
            return Moment(object: .accessibility, headline: "Let it type for you.",
                          sentence: "Turn on whispermax in System Settings, so it can put your words into your apps and notice the \(symbol) key.",
                          footer: progressText, button: ("Open System Settings", permissions.beginAccessibilityPermissionFlow))
        }
        if controller.modelSetup != .ready {
            if controller.modelSetup == .failed || controller.modelSetup == .missing {
                return Moment(object: .model, headline: "Almost ready.",
                              sentence: controller.modelFailure ?? "Couldn’t prepare the speech model.",
                              button: ("Try again", controller.retryModelPreparation))
            }
            return Moment(object: .model, headline: "Almost ready.",
                          sentence: "The speech model downloads once, then works without the internet.",
                          footer: download.map { "\(($0.received / 1_000_000).formatted()) of \(($0.total / 1_000_000).formatted()) MB" } ?? "Preparing")
        }
        return controller.onboarding.trialSucceeded
            ? Moment(object: .shortcuts, sentence: "That's the whole app.", button: ("Done", finish))
            : Moment(object: .trial)
    }

    var body: some View {
        let moment = moment
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let headline = moment.headline {
                            Text(headline).font(.system(size: headlineSize, weight: .semibold))
                                .tracking(-0.6).accessibilityAddTraits(.isHeader).id(headline).transition(.opacity)
                        } else { trialEditor }
                        if let sentence = moment.sentence {
                            Text(sentence).font(.system(size: bodySize)).foregroundStyle(WindowStyle.secondary)
                                .frame(maxWidth: 440, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true).id(sentence).transition(.opacity)
                        }
                    }
                    .padding(.bottom, 12)
                    .frame(minHeight: 128, alignment: .topLeading)
                    object(moment).id(moment.object).transition(.opacity).frame(minHeight: 104, alignment: .leading)
                    Spacer(minLength: 12)
                    if controller.onboarding.isReady { recovery }
                    footer(moment).id(moment.object).transition(.opacity).frame(minHeight: 30)
                }
                .frame(maxWidth: .infinity, minHeight: max(0, geometry.size.height - 104), alignment: .topLeading)
                .padding(EdgeInsets(top: 76, leading: 36, bottom: 28, trailing: 36))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: moment.object)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .ignoresSafeArea(.container, edges: .top)
        .onAppear(perform: controller.beginOnboardingSetup)
        .onChange(of: moment.object) { loopStart = Date() }
    }

    private var trialEditor: some View {
        let state = controller.onboarding
        let long = (state.trialSucceeded || state.trialNeedsSave) &&
            TrialEditor.textHeight(state.text, size: headlineSize, width: WindowStyle.width) >
            TrialEditor.textHeight("A\nA", size: headlineSize, width: WindowStyle.width)
        return ZStack(alignment: .topLeading) {
            TrialEditor(controller: controller, size: long ? headlineSize * 20 / 28 : headlineSize)
            if state.text.isEmpty {
                let keys = HStack(spacing: 5) {
                    Text("Tap")
                    ForEach(1...2, id: \.self) { tap in
                        Keycap(symbol, size: headlineSize * 0.77, lit: state.taps >= tap, muted: true)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) { keys; Text("and say anything.") }.fixedSize()
                    VStack(alignment: .leading, spacing: 3) { keys; Text("and say anything.") }
                }
                .font(.system(size: headlineSize, weight: .semibold)).tracking(-0.6)
                .foregroundStyle(WindowStyle.tertiary).padding(.leading, 4).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .frame(minHeight: 34, alignment: .topLeading)
    }

    @ViewBuilder private func object(_ moment: Moment) -> some View {
        switch moment.object {
        case .microphone, .accessibility, .model:
            let preparing = download == nil && (controller.modelSetup == .idle || controller.modelSetup == .preparing)
            let animate = !reduceMotion && demo == nil && (moment.object != .model || preparing)
            TimelineView(.animation(paused: !animate)) { timeline in
                let time = demo?.time ?? max(0, timeline.date.timeIntervalSince(loopStart)).truncatingRemainder(dividingBy: 6)
                switch moment.object {
                case .microphone: microphoneDemo(reduceMotion ? 4.5 : time)
                case .accessibility: accessibilityDemo(reduceMotion ? 1 : ease((time - 1.2) / 0.25) * (1 - ease((time - 5.6) / 0.25)))
                default: modelBars(preparing: preparing, time: time)
                }
            }
            .accessibilityHidden(true)
        case .trial: EmptyView()
        case .shortcuts:
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                shortcut([symbol], "stops", spoken: controller.shortcutModifier.title)
                shortcut(["esc"], "cancels", spoken: "Escape")
                if controller.historyRetention != .never {
                    shortcut(["⌃", "⌘", "V"], "pastes the last one again", spoken: "Control Command V")
                }
            }
            .font(.system(size: smallSize)).foregroundStyle(WindowStyle.secondary)
        }
    }

    private func ease(_ value: Double) -> Double { 1 - pow(1 - min(1, max(0, value)), 3) }

    private func microphoneDemo(_ time: Double) -> some View {
        let amp = time < 3.4 ? ease((time - 1) / 0.2) : 1 - ease((time - 3.4) / 0.2)
        return HStack(spacing: 7) {
            Keycap(symbol, size: 19, lit: time > 0.5 && time < 0.95, style: .demo)
            Keycap(symbol, size: 19, lit: time > 0.8 && time < 0.95, style: .demo)
            HStack(spacing: 3) {
                ForEach(Array([0.5, 0.8, 1, 0.8, 0.5].enumerated()), id: \.offset) { index, weight in
                    let i = Double(index)
                    let signal = 0.55 + 0.45 * sin(time * 7 + i * 1.9) * sin(time * 3.1 + i)
                    Capsule().fill(amp > 0.1 ? WindowStyle.filled : WindowStyle.levels[1])
                        .frame(width: 3.5, height: 3.5 + amp * weight * 20.5 * signal)
                }
            }
            .padding(.leading, 13).padding(.trailing, 18)
            HStack(spacing: 1) {
                if time > 3.7 { Text("Running ten minutes late, start without me.").font(.system(size: bodySize * 16 / 14)) }
                Rectangle().fill(WindowStyle.primary).frame(width: 2, height: 20)
                    .opacity(reduceMotion || time.truncatingRemainder(dividingBy: 1) < 0.6 ? 1 : 0)
            }
        }
    }

    private func accessibilityDemo(_ progress: Double) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 30, height: 30)
            Text("whispermax").font(.system(size: smallSize))
            Spacer()
            switchTrack(width: 38, height: 22, progress: progress)
        }
        .padding(.horizontal, 16).frame(height: 56)
        .background(WindowStyle.raised, in: RoundedRectangle(cornerRadius: 12))
    }

    private func switchTrack(width: CGFloat, height: CGFloat, progress: Double) -> some View {
        Capsule().fill(progress > 0.5 ? WindowStyle.filled : WindowStyle.levels[1])
            .frame(width: width, height: height)
            .overlay(alignment: .leading) {
                Circle().fill(progress > 0.5 ? WindowStyle.background : WindowStyle.filled)
                    .frame(width: height - 4, height: height - 4).offset(x: 2 + (width - height) * progress)
            }
    }

    private func modelBars(preparing: Bool, time: Double) -> some View {
        HStack(spacing: 9) {
            ForEach(Array([26.0, 46, 62, 46, 26].enumerated()), id: \.offset) { index, height in
                let fill = preparing ? 1 : min(1, max(0, fraction * 5 - Double(index)))
                let wave = reduceMotion || !preparing ? 0 : max(0, sin(time * 2 * .pi - Double(index) * 0.9))
                Rectangle().fill(WindowStyle.filled.opacity(preparing ? 0.5 + 0.22 * wave : 1))
                    .frame(height: height * fill).frame(width: 11, height: height, alignment: .bottom)
                    .background(WindowStyle.actionHover).clipShape(Capsule())
            }
        }
    }

    private func shortcut(_ keys: [String], _ action: String, spoken: String) -> some View {
        GridRow {
            HStack(spacing: 3) { ForEach(keys, id: \.self) { Keycap($0, size: smallSize - 1, style: .shortcut) } }
                .accessibilityElement(children: .ignore).accessibilityLabel(spoken)
            Text(action)
        }
    }

    private func footer(_ moment: Moment) -> some View {
        HStack(spacing: 10) {
            if moment.object == .shortcuts {
                @Bindable var state = controller.onboarding
                Button { state.openAtLogin.toggle() } label: {
                    HStack(spacing: 10) {
                        switchTrack(width: 32, height: 19, progress: state.openAtLogin ? 1 : 0)
                        Text("Open at login").font(.system(size: smallSize))
                    }
                }
                .buttonStyle(.plain)
                .accessibilityRepresentation { Toggle("Open at login", isOn: $state.openAtLogin).toggleStyle(.switch) }
            } else if let text = moment.footer {
                if moment.object != .model {
                    Circle().trim(from: 0, to: fraction).stroke(WindowStyle.secondary, lineWidth: 2).rotationEffect(.degrees(-90))
                        .background { Circle().stroke(WindowStyle.actionHover, lineWidth: 2) }
                        .frame(width: 14, height: 14).padding(1).accessibilityHidden(true)
                }
                Text(text).font(.system(size: smallSize - 1)).monospacedDigit().foregroundStyle(WindowStyle.tertiary)
            }
            Spacer(minLength: 10)
            if let button = moment.button {
                Button(action: button.action) {
                    Text(button.title).font(.system(size: smallSize, weight: .medium))
                        .foregroundStyle(WindowStyle.background)
                        .padding(.horizontal, 15).padding(.vertical, 5).background(WindowStyle.filled, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(moment.object == .shortcuts && (controller.phase.canCancelDictation || controller.phase == .cancellingStart))
            }
        }
    }

    @ViewBuilder private var recovery: some View {
        let state = controller.onboarding
        let hasRecordings = !controller.recognitionRecordings.isEmpty
        if state.receiptFailed || state.trialNeedsSave || controller.recorderRecoveryText != nil || hasRecordings {
            HStack(spacing: 10) {
                if state.receiptFailed { Text("Your trial is complete, but setup couldn’t be marked finished. Try Done again.") }
                if state.trialNeedsSave {
                    Text("Couldn’t save your trial to History.")
                    Button("Retry", action: controller.retryHistoryCleanup)
                }
                if controller.recorderRecoveryText != nil { Button("Copy dictation", action: controller.copyRecorderRecovery) }
                if hasRecordings {
                    Menu("Recordings to retry") {
                        ForEach(controller.recognitionRecordings) { recording in
                            Menu(recording.createdAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())) {
                                if controller.retryingRecording == recording.id { Button("Cancel", action: controller.cancelRecognitionRetry) }
                                else { Button("Retry") { controller.retryRecognition(recording) }.disabled(!controller.canRetryRecognition) }
                                Button("Play") { controller.playRecognitionRecording(recording) }
                                Button("Delete") { controller.deleteRecognitionRecording(recording) }
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    if let message = controller.recognitionRecoveryMessage { Text(message) }
                }
            }
            .font(.system(size: smallSize - 1)).foregroundStyle(WindowStyle.secondary)
            .buttonStyle(.borderless).padding(.bottom, 8)
        }
    }

    private func finish() {
        guard !controller.onboarding.isComplete else { return }
        controller.completeOnboarding()
        if controller.onboarding.isComplete {
            LoginItem.main.applyOnboardingChoice(controller.onboarding.openAtLogin)
        }
    }
}

private struct TrialEditor: NSViewRepresentable {
    let controller: AppController
    let size: CGFloat

    func makeNSView(context: Context) -> Editor {
        let editor = Editor(frame: .zero)
        editor.controller = controller
        editor.isRichText = false
        editor.drawsBackground = false
        editor.allowsUndo = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.isVerticallyResizable = false
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainerInset = .zero
        editor.insertionPointColor = NSColor(WindowStyle.filled)
        editor.textColor = NSColor(WindowStyle.primary)
        editor.setAccessibilityLabel("Try dictation")
        editor.string = controller.onboarding.text
        return editor
    }

    func updateNSView(_ editor: Editor, context: Context) {
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        if editor.font != font { editor.font = font }
        editor.setAccessibilityHelp("Tap \(controller.shortcutModifier.title) twice and say anything.")
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Editor, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: Self.textHeight(controller.onboarding.text, size: size, width: width))
    }

    static func textHeight(_ text: String, size: CGFloat, width: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        let bounds = ((text + " ") as NSString)
            .boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return ceil(bounds.height) + 2
    }

    final class Editor: NSTextView {
        weak var controller: AppController?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
                NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
                if controller?.onboarding.editor === self {
                    controller?.onboarding.editor = nil
                    controller?.shortcutScopeDidChange?()
                }
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            controller?.onboarding.editor = self
            NotificationCenter.default.addObserver(self, selector: #selector(focus),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(loseFocus),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            Task { @MainActor [weak self] in self?.focus() }
        }

        @objc private func focus() {
            guard let window, window.isKeyWindow else { return }
            window.makeFirstResponder(self)
        }

        @objc private func loseFocus() {
            controller?.shortcutScopeDidChange?()
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { loseFocus() }
            return resigned
        }

        override func insertTab(_ sender: Any?) { window?.selectNextKeyView(self) }
        override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(self) }

        override func didChangeText() {
            super.didChangeText()
            controller?.onboarding.text = string
        }
    }
}
