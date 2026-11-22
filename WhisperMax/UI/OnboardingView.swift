import AppKit
import SwiftUI

struct OnboardingView: View {
    @Environment(AppController.self) private var controller
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric private var headlineSize = 28.0
    @ScaledMetric private var bodySize = 14.0
    @ScaledMetric(relativeTo: .caption) private var smallSize = 12.0
    @ScaledMetric private var editorSize = 22.0

    private var symbol: String { controller.shortcutModifier.symbol }

    var body: some View {
        ScrollView {
            Group {
                if controller.onboarding.isReady { trial } else { setup }
            }
            .frame(maxWidth: WindowStyle.width, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .onAppear(perform: controller.beginOnboardingSetup)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Think out loud.")
                .font(.system(size: headlineSize, weight: .semibold))
                .tracking(-0.8)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 8)
            Text("Tap \(symbol) twice and talk. Your words appear wherever your cursor is. It all happens on this Mac, so nothing you say leaves it.")
                .font(.system(size: bodySize))
                .foregroundStyle(WindowStyle.secondary)
                .lineSpacing(3)
                .frame(maxWidth: 431, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 24)
            step("Microphone", complete: controller.permissions.microphoneGranted,
                 detail: controller.permissions.microphoneGranted ? nil : "Hears you only while you dictate.") {
                if !controller.permissions.microphoneGranted {
                    firstRunButton(controller.permissions.microphonePermissionState == .notDetermined ? "Allow" : "Open System Settings",
                                   action: controller.permissions.beginMicrophonePermissionFlow)
                        .accessibilityLabel(controller.permissions.microphonePermissionState == .notDetermined
                                            ? "Allow Microphone Access" : "Open Microphone Settings")
                }
            }
            step("Accessibility", complete: controller.permissions.accessibilityGranted,
                 detail: controller.permissions.microphoneGranted && !controller.permissions.accessibilityGranted
                 ? "Lets it type into your apps and notice the \(symbol) key." : nil) {
                if controller.permissions.microphoneGranted, !controller.permissions.accessibilityGranted {
                    firstRunButton("Open System Settings", action: controller.permissions.beginAccessibilityPermissionFlow)
                        .accessibilityLabel("Open Accessibility Settings")
                }
            }
            modelStep
        }
        .padding(.top, 32)
    }

    @ViewBuilder private var modelStep: some View {
        switch controller.modelSetup {
        case .missing, .failed:
            step("Speech model", detail: controller.modelFailure ?? "Couldn’t prepare the speech model.") {
                firstRunButton("Retry", action: controller.retryModelPreparation)
            }
        case .idle, .preparing:
            if let download = controller.modelDownload {
                step("Speech model", detail: controller.modelDownloadDetail) {
                    ProgressView(value: Double(download.received), total: Double(download.total))
                        .frame(width: 72)
                        .accessibilityLabel("Speech model download progress")
                }
            } else {
                step("Speech model", preparing: true) {
                    Text("Preparing")
                        .font(.system(size: smallSize, design: .monospaced))
                        .foregroundStyle(WindowStyle.tertiary)
                }
            }
        case .ready:
            step("Speech model", complete: true) { EmptyView() }
        }
    }

    private func step<Control: View>(_ title: String, complete: Bool = false, preparing: Bool = false,
                                     detail: String? = nil, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 13) {
            Group {
                if complete { checkmark(18) }
                else if preparing { ProgressView().controlSize(.small) }
                else { Circle().strokeBorder(WindowStyle.levels[1], lineWidth: 1.5).frame(width: 18, height: 18) }
            }
            .frame(width: 20, height: 18)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: bodySize, weight: detail == nil ? .regular : .medium))
                    .foregroundStyle(detail == nil ? WindowStyle.tertiary : WindowStyle.primary)
                    .accessibilityValue(complete ? "Ready" : "")
                if let detail {
                    Text(detail)
                        .font(.system(size: smallSize))
                        .foregroundStyle(WindowStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            control()
        }
        .padding(.vertical, 9)
        .frame(minHeight: 40)
    }

    private var trial: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                checkmark(14).accessibilityHidden(true)
                Text("Ready").font(.system(size: smallSize)).foregroundStyle(WindowStyle.tertiary)
            }
            .padding(.bottom, 16)
            ZStack(alignment: .topLeading) {
                TrialEditor(controller: controller, size: editorSize)
                    .frame(minHeight: controller.onboarding.trialSucceeded ? 0 : 88, alignment: .topLeading)
                if controller.onboarding.text.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) { tapKeys; Text("and say anything.") }.fixedSize()
                        VStack(alignment: .leading, spacing: 3) { tapKeys; Text("and say anything.") }
                    }
                    .font(.system(size: editorSize, weight: .medium))
                    .tracking(-0.4)
                    .foregroundStyle(contrast == .increased ? WindowStyle.tertiary : WindowStyle.placeholder)
                    .padding(.leading, 4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            if controller.onboarding.trialSucceeded {
                HStack {
                    Text("That's the whole app.")
                    Spacer()
                    firstRunButton("Done", action: controller.completeOnboarding)
                        .disabled(controller.phase.canCancelDictation || controller.phase == .cancellingStart)
                }
                .font(.system(size: smallSize + 1))
                .foregroundStyle(WindowStyle.secondary)
                .padding(.top, 14)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) { stopHint; cancelHint; pasteHint }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) { stopHint; cancelHint; pasteHint }
                }
                .font(.system(size: smallSize))
                .foregroundStyle(WindowStyle.tertiary)
                .padding(.top, 10)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(controller.shortcutModifier.title) once stops. Escape cancels."
                                    + (controller.historyRetention == .never ? "" : " After setup, Control Command V pastes from History."))
                if controller.onboarding.receiptFailed {
                    Text("Your trial is complete, but setup couldn’t be marked finished. Try Done again.")
                        .font(.system(size: smallSize))
                        .foregroundStyle(WindowStyle.secondary)
                        .padding(.top, 8)
                }
            } else if controller.onboarding.trialNeedsSave {
                HStack {
                    Text(controller.historyPreparing ? "Waiting for History…" : "Couldn’t save your trial to History.")
                    if !controller.historyPreparing { firstRunButton("Retry", action: controller.retryHistoryCleanup) }
                }
                .font(.system(size: smallSize))
                .foregroundStyle(WindowStyle.secondary)
                .padding(.top, 14)
            }
            if controller.recorderRecoveryText != nil {
                firstRunButton("Copy dictation", action: controller.copyRecorderRecovery).padding(.top, 14)
            }
            RecognitionRecoveries().padding(.top, controller.recognitionRecordings.isEmpty ? 0 : 16)
        }
        .padding(.top, 22)
    }

    private var tapKeys: some View {
        HStack(spacing: 5) {
            Text("Tap")
            Keycap(symbol, size: editorSize * 0.77, lit: controller.onboarding.taps >= 1, muted: true)
            Keycap(symbol, size: editorSize * 0.77, lit: controller.onboarding.taps >= 2, muted: true)
        }
    }

    private var stopHint: some View { HStack(spacing: 4) { Keycap(symbol, size: smallSize - 1); Text("once stops.") } }
    private var cancelHint: some View { HStack(spacing: 4) { Keycap("esc", size: smallSize - 1); Text("cancels.") } }
    @ViewBuilder private var pasteHint: some View {
        if controller.historyRetention != .never {
            HStack(spacing: 4) { Keycap("⌃⌘V", size: smallSize - 1); Text("pastes from History after setup.") }
        }
    }

    private func checkmark(_ size: CGFloat) -> some View {
        Image(systemName: "checkmark")
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(WindowStyle.primary)
            .frame(width: size, height: size)
            .background(WindowStyle.levels[1], in: Circle())
    }

    private func firstRunButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: smallSize + 0.5, weight: .medium))
                .foregroundStyle(WindowStyle.background)
                .padding(.horizontal, 13)
                .padding(.vertical, 5)
                .background(WindowStyle.filled, in: Capsule())
        }
        .buttonStyle(.plain)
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
        editor.insertionPointColor = NSColor(WindowStyle.filled)
        editor.textColor = NSColor(WindowStyle.primary)
        editor.setAccessibilityLabel("Try dictation")
        editor.string = controller.onboarding.text
        return editor
    }

    func updateNSView(_ editor: Editor, context: Context) {
        let font = NSFont.systemFont(ofSize: size, weight: .medium)
        if editor.font != font { editor.font = font }
        editor.setAccessibilityHelp("Tap \(controller.shortcutModifier.title) twice and say anything.")
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Editor, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let text = controller.onboarding.text
        let font = NSFont.systemFont(ofSize: size, weight: .medium)
        let bounds = ((text + " ") as NSString)
            .boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return CGSize(width: width, height: ceil(bounds.height) + 4)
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
