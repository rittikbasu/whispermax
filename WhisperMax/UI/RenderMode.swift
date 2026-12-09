#if DEBUG
import AppKit
import Carbon.HIToolbox
import CoreAudio
import os
import ServiceManagement
import SQLite3
import SwiftUI

@MainActor
enum RenderMode {
    static var outputDirectory: URL? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--whispermax-render") else { return nil }
        guard index + 1 < arguments.count else {
            FileHandle.standardError.write(Data("Usage: --whispermax-render <output-dir>\n".utf8))
            exit(EXIT_FAILURE)
        }
        return URL(filePath: arguments[index + 1], directoryHint: .isDirectory)
    }

    private final class OffscreenWindow: NSWindow {
        var drawAsKey = false
        override var isKeyWindow: Bool { drawAsKey }
        override var isMainWindow: Bool { drawAsKey }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private static let fixText = "Add a test that feeds a ninety second clip through the pipeline. Run it with cloud cape before every model change."

    private struct Scene {
        let name: String
        var page: SidebarSelection = .home
        var days = 400
        var entryCount = 14
        var dictionary = false
        var openDictionary = false
        var history = HistoryScene()
        var bluetooth = false
        var search: String?
        var compact = false
        var scroll: CGFloat = 0
        var update = false
        var largeText = false
        var mockHistory = false
        var locale = Locale(identifier: "en_US")
        var recognitionRecoveries = false
        var onboarding = false
        var diagnosticsCopied = false
    }

    static func run(in directory: URL) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.appearance = NSAppearance(named: .darkAqua)
        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 12))!
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = id(1)
        let sunday = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -3, to: now)!)
        let british = Locale(identifier: "en_GB")
        let selection = (fixText as NSString).range(of: "cloud cape")
        var scenes: [Scene] = [
            .init(name: "history-50000", entryCount: 50_000),
            .init(name: "history-empty", days: 0, entryCount: 0),
            .init(name: "history-first-day", days: 1, entryCount: 1),
            .init(name: "history-first-week", days: 4, entryCount: 3),
            .init(name: "history-under-a-year", days: 255),
            .init(name: "history-over-a-year", mockHistory: true),
            .init(name: "history-dense-strip"),
            .init(name: "history-copied", history: HistoryScene(hovered: first, copied: true), mockHistory: true),
            .init(name: "history-hovered", history: HistoryScene(hovered: first), mockHistory: true),
            .init(name: "history-hovered-day", days: 35, history: HistoryScene(pointedDay: sunday),
                  mockHistory: true, locale: british),
            .init(name: "history-hovered-search-day", days: 35, history: HistoryScene(pointedDay: sunday),
                  search: "pipeline", compact: true, mockHistory: true, locale: british),
            .init(name: "history-time-12-hour", mockHistory: true),
            .init(name: "history-time-24-hour", mockHistory: true, locale: Locale(identifier: "en_US-u-hc-h23")),
            .init(name: "history-fix-word", history: HistoryScene(hovered: id(2), correction: selection, replacement: "Cloud Cape")),
            .init(name: "dictionary-empty", page: .dictionary, days: 0, entryCount: 0),
            .init(name: "dictionary-full", page: .dictionary, dictionary: true),
            .init(name: "dictionary-open", page: .dictionary, dictionary: true, openDictionary: true),
            .init(name: "settings", page: .settings),
            .init(name: "settings-diagnostics-copied", page: .settings, diagnosticsCopied: true),
            .init(name: "settings-bluetooth", page: .settings, bluetooth: true),
            .init(name: "settings-update", page: .settings, update: true),
            .init(name: "settings-large-text", page: .settings, compact: true, largeText: true),
            .init(name: "window-scrolled", scroll: 287),
            .init(name: "search-idle", search: "", compact: true, scroll: 240),
            .init(name: "search-results", search: "pipeline", compact: true),
            .init(name: "search-deletion", search: "pipeline"),
            .init(name: "search-empty", search: "not in any transcript"),
            .init(name: "dictionary-search", page: .dictionary, dictionary: true, search: "quo", compact: true)
        ]
        if CommandLine.arguments.contains("--whispermax-warm-history") { scenes.append(scenes.removeFirst()) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if CommandLine.arguments.contains("--whispermax-recognition-recovery-only") {
                try render(.init(name: "recognition-recovery", days: 1, entryCount: 1, compact: true, recognitionRecoveries: true),
                           now: now, in: directory, defaults: defaults)
                try render(.init(name: "recognition-recovery-large", days: 0, entryCount: 0, compact: true,
                                 largeText: true, recognitionRecoveries: true), now: now, in: directory, defaults: defaults)
                try render(.init(name: "recognition-recovery-setup", days: 0, entryCount: 0, compact: true,
                                 recognitionRecoveries: true, onboarding: true), now: now, in: directory, defaults: defaults)
                return
            }
            if CommandLine.arguments.contains("--whispermax-recorder-only") {
                try checkRecorder(in: directory)
                return
            }
            if CommandLine.arguments.contains("--whispermax-history-correction-only") {
                try checkManualCorrection(in: directory, now: now, defaults: defaults)
                try checkCorrectionControls(in: directory, now: now, defaults: defaults)
                return
            }
            if CommandLine.arguments.contains("--whispermax-onboarding-only") {
                try checkOnboarding(in: directory, defaults: defaults)
                try checkLoginItem()
                return
            }
            if CommandLine.arguments.contains("--whispermax-retention-only") {
                try checkRetention(in: directory, now: now, defaults: defaults)
                try checkLiveRetention(in: directory, now: now, defaults: defaults)
                try render(.init(name: "never-purge-retry", page: .settings), now: now, in: directory, defaults: defaults)
                return
            }
            for scene in scenes {
                try autoreleasepool {
                    try render(scene, now: now, in: directory, defaults: defaults)
                }
            }
            try checkLaunchStorage(in: directory, defaults: defaults)
            try checkOnboarding(in: directory, defaults: defaults)
            try checkLoginItem()
            checkMenu(in: directory)
            try checkRetention(in: directory, now: now, defaults: defaults)
            try checkManualCorrection(in: directory, now: now, defaults: defaults)
            try checkCorrectionControls(in: directory, now: now, defaults: defaults)
            try checkDiagnostics(in: directory, defaults: defaults)
            try checkLearningLog(in: directory, defaults: defaults)
            try checkRecorder(in: directory)
        } catch {
            FileHandle.standardError.write(Data("Render failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func render(_ scene: Scene, now: Date, in directory: URL, defaults: UserDefaults) throws {
        let scratch = directory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let board = scene.onboarding && scene.recognitionRecoveries ? NSPasteboard.withUniqueName() : nil
        defer { board?.releaseGlobally() }
        let controller = AppController(libraryDirectory: scratch, isRender: true,
                                       insertionService: board.map { TextInsertionService(pasteboard: $0) })
        controller.onboarding.setCompleteForFixture(!scene.onboarding)
        controller.permissions.setFixture(microphone: .authorized, accessibility: true)
        controller.sidebarSelection = scene.page
        let checkSearchScroll = scene.name == "search-results" || scene.name == "dictionary-search"
        controller.isSearchingHistory = scene.search != nil && !checkSearchScroll
        controller.phase = .ready
        controller.modelSetup = .ready
        if scene.page == .settings {
            var devices = [
                AudioInputDevice(audioObjectID: 1, uid: "built-in", name: "MacBook Pro Microphone",
                                 transportType: kAudioDeviceTransportTypeBuiltIn)
            ]
            if scene.bluetooth {
                devices.append(
                    AudioInputDevice(audioObjectID: 2, uid: "bluetooth", name: "AirPods Pro",
                                     transportType: kAudioDeviceTransportTypeBluetooth)
                )
            }
            controller.audioInput.setFixtureDevices(devices, defaultDeviceID: scene.bluetooth ? 2 : 1)
        }
        let fixture = entries(for: scene, now: now)
        try seedHistory(fixture, totals: totals(scene.days, now: now, mockHistory: scene.mockHistory), in: scratch)
        if scene.recognitionRecoveries {
            let library = Library(directory: scratch)
            for index in 0..<2 {
                precondition(library.keepRecognitionRecording([0.25], id: id(500 + index), at: now - Double(index * 3600)))
            }
        }
        let start = ContinuousClock.now
        controller.loadHistory(defaults: defaults)
        precondition(controller.historyEntry(at: 0) == fixture.first)
        if scene.name == "never-purge-retry" {
            let files = FileManager.default
            let recordings = Library(directory: scratch).recordingsDirectory
            try files.createDirectory(at: recordings, withIntermediateDirectories: true)
            let backup = recordings.appendingPathComponent("immutable.wav")
            try Data().write(to: backup)
            let original = controller.dailyTotals
            try files.setAttributes([.immutable: true], ofItemAtPath: backup.path)
            controller.setHistoryRetention(.never, defaults: defaults)
            precondition(controller.historyCount == 0 && controller.historyRetryMessage?.contains("History is hidden") == true)
            precondition(controller.dailyTotals == original && defaults.string(forKey: "HistoryRetention") == "never")
            try files.setAttributes([.immutable: false], ofItemAtPath: backup.path)
        }
        let storageReady = ContinuousClock.now
        if scene.dictionary { controller.wordDictionary = dictionary(now: now) }
        let deleted = scene.name == "search-deletion" ? controller.historyEntry(at: 0) : nil
        if let deleted { controller.deleteEntry(deleted) }
        let size = NSSize(width: 580, height: scene.compact ? 480 : 720)
        let window = OffscreenWindow(
            contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: true
        )
        let windowCreated = ContinuousClock.now
        window.isReleasedWhenClosed = false
        var completed: SearchResults?
        var chooseDay: ((Date) -> Void)?
        var focusSearch: (() -> Void)?, closeSearch: (() -> Void)?
        var history = scene.history
        history.connectSearchButtons = { focusSearch = $0; closeSearch = $1 }
        history.searchCompleted = { completed = $0 }
        history.connectDayPicker = { chooseDay = $0 }
        func content(_ history: HistoryScene) -> some View {
            MainWindow(fixedDate: now, scene: history, openDictionaryEntry: scene.openDictionary ? id(102) : nil,
                       renderLogin: true, renderDiagnosticsCopied: scene.diagnosticsCopied, renderUpdate: scene.update ? ("0.3.0", {}) : nil,
                       query: scene.search ?? ""
            ).environment(controller).environment(\.locale, scene.locale).defaultAppStorage(defaults)
                .environment(\.dynamicTypeSize, scene.largeText ? .accessibility2 : .large)
        }
        let hosting = NSHostingView(rootView: content(history))
        hosting.sizingOptions = []
        let hostCreated = ContinuousClock.now
        window.contentView = hosting
        let hosted = ContinuousClock.now
        let frame = hosting.superview!
        let layoutStart = ContinuousClock.now
        frame.layoutSubtreeIfNeeded()
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
        frame.layoutSubtreeIfNeeded()
        if scene.onboarding && scene.recognitionRecoveries {
            let clipboardCount = board!.changeCount
            window.drawAsKey = true
            runLoop { controller.onboarding.editor != nil }
            window.makeFirstResponder(controller.onboarding.editor)
            precondition(controller.onboarding.focusedEditor != nil)
            controller.retryRecognitionFixture = { _ in
                window.drawAsKey = false
                window.makeFirstResponder(nil)
                return "Synthetic trial recovery."
            }
            controller.retryRecognition(controller.recognitionRecordings[0])
            runLoop { controller.recognitionRecoveryMessage != nil }
            precondition(controller.historyCount == 0 && controller.recognitionRecordings.count == 2
                         && board!.changeCount == clipboardCount)
            frame.layoutSubtreeIfNeeded()
        }
        var searchScroll: NSScrollView?
        var previousOffset: NSPoint?
        let offset = checkSearchScroll ? (scene.page == .dictionary ? 160 : 240) : scene.scroll
        if offset > 0 {
            let scroll = scrollView(in: frame)!
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            runLoop {
                frame.layoutSubtreeIfNeeded()
                return scroll.contentView.bounds.minY > 0
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
            frame.layoutSubtreeIfNeeded()
            if checkSearchScroll {
                searchScroll = scroll
                previousOffset = scroll.contentView.bounds.origin
                window.drawAsKey = true
                window.becomeKey()
                controller.isSearchingHistory = true
            }
        }
        if let query = scene.search, !query.isEmpty, scene.page == .home {
            runLoop { completed?.request.query == query }
            frame.layoutSubtreeIfNeeded()
        }
        if checkSearchScroll {
            if scene.page == .dictionary {
                runLoop {
                    frame.layoutSubtreeIfNeeded()
                    return searchScroll!.contentView.bounds.minY < 20
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.22))
            frame.layoutSubtreeIfNeeded()
        }
        let drawStart = ContinuousClock.now
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(frame.bounds.width * 2), pixelsHigh: Int(frame.bounds.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        )!
        bitmap.size = frame.bounds.size
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        let firstDraw = ContinuousClock.now - start
        if scene.entryCount == 50_000 {
            let parts = firstDraw.components
            let milliseconds = Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
            precondition(controller.historyCount == 50_000)
            precondition(transcript(in: frame)?.string == fixture.first?.text)
            print(String(format: "50,000 entries: %.1f ms from reopening storage to first useful draw (storage %.1f, window %.1f, layout %.1f, draw %.1f)",
                         milliseconds, (storageReady - start) / .milliseconds(1), (layoutStart - storageReady) / .milliseconds(1),
                         (drawStart - layoutStart) / .milliseconds(1),
                         (ContinuousClock.now - drawStart) / .milliseconds(1)))
            print(String(format: "Window split: NSWindow %.1f, host init %.1f, content attach %.1f ms",
                         (windowCreated - storageReady) / .milliseconds(1), (hostCreated - windowCreated) / .milliseconds(1),
                         (hosted - hostCreated) / .milliseconds(1)))
        }
        let png = bitmap.representation(using: .png, properties: [:])!
        try png.write(to: directory.appendingPathComponent("\(scene.name).png"))
        if scene.name == "never-purge-retry" {
            controller.retryHistoryCleanup()
            precondition(controller.historyCount == 0 && controller.historyRetryMessage == nil)
            controller.setHistoryRetention(.forever, defaults: defaults)
            precondition(controller.historyRetention == .forever && controller.historyCount == 0)
            defaults.removeObject(forKey: "HistoryRetention")
        }
        if scene.name == "history-hovered", CommandLine.arguments.contains("--whispermax-deletion-timing") {
            func captureNotice(_ name: String) throws {
                RunLoop.main.run(until: Date().addingTimeInterval(0.25))
                frame.layoutSubtreeIfNeeded()
                try recorderBitmap(frame).representation(using: .png, properties: [:])!.write(
                    to: directory.appendingPathComponent(name + ".png"))
            }
            let original = Library(directory: scratch).load()
            controller.deleteEntry(original[0])
            controller.holdDeletionNotice(true)
            try captureNotice("history-undo-single")
            controller.deleteEntry(original[1])
            RunLoop.main.run(until: Date().addingTimeInterval(8.25))
            precondition(controller.pendingTranscriptDeletion?.count == 2)
            try captureNotice("history-undo")
            let unlockUndo = lockHistory(in: scratch)
            controller.undoPendingDeletion()
            precondition(controller.pendingTranscriptDeletion?.restoreFailed == true && controller.historyCount == original.count - 2)
            try captureNotice("history-undo-retry")
            unlockUndo()
            controller.undoPendingDeletion()
            precondition(controller.pendingTranscriptDeletion == nil && Library(directory: scratch).load() == original)
            controller.deleteEntry(original[0])
            controller.holdDeletionNotice(true)
            controller.holdDeletionNotice(false)
            runLoop(timeout: 10) { controller.pendingTranscriptDeletion == nil }
            precondition(Library(directory: scratch).load() == Array(original.dropFirst()))
            print("History: grouped deletion stayed available while held, Undo restored both in order, released notice expired")
        }
        if let completed {
            let wanted = scene.name == "search-empty" ? 0 : scene.name == "search-deletion" ? 1 : 2
            precondition(completed.hits.count == wanted && completed.dayStarts.count == wanted)
            let highlights = transcripts(in: frame).flatMap { text -> [NSRange] in
                var ranges: [NSRange] = []
                text.textStorage!.enumerateAttribute(.underlineStyle, in: NSRange(location: 0, length: text.textStorage!.length)) { value, range, _ in
                    if value != nil { ranges.append(range) }
                }
                return ranges
            }
            precondition(highlights.count == (wanted == 2 ? 3 : wanted))
        }
        if scene.entryCount == 50_000, CommandLine.arguments.contains("--whispermax-history-navigation") {
            let scroll = scrollView(in: frame)!
            let started = ContinuousClock.now
            for index in [31, 63, 95, 127, 159] {
                let y = scroll.documentView!.frame.height - scroll.contentView.bounds.height
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                var remaining = 0.0
                runLoop {
                    frame.layoutSubtreeIfNeeded()
                    frame.cacheDisplay(in: frame.bounds, to: bitmap)
                    remaining = scroll.documentView!.frame.height - scroll.contentView.bounds.maxY
                    return remaining > 400
                }
                precondition(controller.historyEntry(at: index)?.text == "Synthetic marker \(index).")
            }
            print(String(format: "Scrolled five pages past the initial range: %.1f ms", (ContinuousClock.now - started) / .milliseconds(1)))
            let date = Calendar.current.date(byAdding: .day, value: -350, to: Calendar.current.startOfDay(for: now))!
            let jump = ContinuousClock.now
            chooseDay!(date)
            precondition(controller.historyIndex(before: Calendar.current.date(byAdding: .day, value: 1, to: date)!) == 49_000)
            runLoop {
                frame.layoutSubtreeIfNeeded()
                frame.cacheDisplay(in: frame.bounds, to: bitmap)
                return transcripts(in: frame).contains { view in
                    view.string == "Synthetic archive marker." && view.visibleRect.height > 0
                }
            }
            print(String(format: "Year strip to day 350 (row 49,000): %.1f ms", (ContinuousClock.now - jump) / .milliseconds(1)))
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent("history-archived-day.png"))
        }
        if scene.name == "history-over-a-year", CommandLine.arguments.contains("--whispermax-history-navigation") {
            let text = transcript(in: frame)!
            text.setSelectedRange(NSRange(location: 0, length: 0))
            text.moveWordRightAndModifySelection(nil)
            text.moveWordRightAndModifySelection(nil)
            let range = text.selectedRange()
            precondition((text.string as NSString).substring(with: range).split(separator: " ").count == 2)
            precondition(text.textStorage!.attribute(.backgroundColor, at: 0, effectiveRange: nil) == nil)
            let confirm = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: "\r",
                                           charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
            text.keyDown(with: confirm)
            runLoop {
                frame.layoutSubtreeIfNeeded()
                return text.textStorage!.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil
            }
            precondition(controller.historyEntry(at: 0) == fixture.first)
            print("Keyboard correction: two word-selection commands accumulated before Return opened the draft")
        }
        if let searchScroll, let previousOffset, let query = scene.search {
            func searchField(in view: NSView) -> NSTextField? {
                (view as? NSTextField) ?? view.subviews.lazy.compactMap { searchField(in: $0) }.first
            }
            func checkPosition() {
                runLoop {
                    frame.layoutSubtreeIfNeeded()
                    return scrollViews(in: frame) == [searchScroll] && !searchScroll.isHidden
                        && abs(searchScroll.contentView.bounds.minY - previousOffset.y) < 1
                }
            }
            let field = searchField(in: window.toolbar!.items.last!.view!)!
            runLoop { field.currentEditor() != nil && field.currentEditor() === window.firstResponder }
            let editor = field.currentEditor() as! NSTextView
            editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            checkPosition()
            completed = nil
            editor.insertText(query, replacementRange: NSRange(location: 0, length: 0))
            if scene.page == .dictionary {
                runLoop {
                    frame.layoutSubtreeIfNeeded()
                    return searchScroll.contentView.bounds.minY < 20
                }
                window.makeFirstResponder(nil)
                precondition(field.currentEditor() == nil)
                focusSearch!()
                runLoop { field.currentEditor() != nil && field.currentEditor() === window.firstResponder }
                closeSearch!()
            } else {
                runLoop {
                    frame.layoutSubtreeIfNeeded()
                    return completed?.request.query == query && searchScroll.isHidden
                }
                controller.isSearchingHistory = false
            }
            checkPosition()
            window.resignKey()
            print("\(scene.page == .dictionary ? "Dictionary" : "History") search: focus, clear, close and scroll restoration passed")
        }
        window.close()
    }

    private static func typeKey(_ code: UInt16, _ characters: String, in responder: NSResponder, window: NSWindow) {
        responder.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: characters,
                                             charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
    }

    private static func transcript(in view: NSView) -> NSTextView? {
        if let text = view as? NSTextView, text.accessibilityLabel() == "Transcript" { return text }
        return view.subviews.lazy.compactMap { transcript(in: $0) }.first
    }

    private static func transcripts(in view: NSView) -> [NSTextView] {
        if let text = view as? NSTextView, text.accessibilityLabel() == "Transcript" { return [text] }
        return view.subviews.flatMap { transcripts(in: $0) }
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView { return [scroll] }
        return view.subviews.flatMap { scrollViews(in: $0) }
    }

    private static func runLoop(timeout: TimeInterval = 2, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        precondition(done(), "Expected render did not arrive", file: file, line: line)
    }

    private final class RejectTrialPaste: NSObject, NSTextViewDelegate {
        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            false
        }
    }

    private final class ForeignTrialItem: NSObject, NSPasteboardItemDataProvider {
        var reads = 0

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            reads += 1
        }
    }

    @MainActor @Observable
    fileprivate final class ModelPreparationFixture {
        var attempts = 0
        var mayFinish = false
        var received: Int64 = 248_000_000
        var demoTime = 0.0
        var reduceMotion = false
        var largeText = false
    }

    private struct OnboardingFixtureView: View {
        let model: ModelPreparationFixture

        var body: some View {
            MainWindow(renderLogin: true)
                .environment(\.onboardingDemo, (model.demoTime, model.reduceMotion))
                .environment(\.dynamicTypeSize, model.largeText ? .accessibility2 : .large)
        }
    }

    private static func checkOnboarding(in output: URL, defaults: UserDefaults) throws {
        let scratch = output.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let board = NSPasteboard(name: .init("whispermax.onboarding.\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        precondition(board.setString("Synthetic manual paste", forType: .string))
        let service = TextInsertionService(pasteboard: board)
        let controller = AppController(libraryDirectory: scratch, isRender: true, insertionService: service)
        controller.onboarding.load()
        controller.loadHistory(defaults: defaults)
        let existing = TranscriptEntry(id: UUID(), text: "Earlier fixture text.", createdAt: .now - 60, duration: 1,
                                       outcome: .pasted, insertionTargetName: nil, insertionTargetBundleIdentifier: nil,
                                       modelName: "Fixture")
        controller.saveDictation(existing)
        let model = ModelPreparationFixture()
        controller.prepareModelFixture = { progress in
            model.attempts += 1
            while !model.mayFinish {
                if model.attempts == 1 {
                    progress(.init(received: model.received, total: 887_853_565))
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            if model.attempts == 1 { throw SpeechModelPackage.Failure.interrupted }
            if model.attempts == 2 { throw RecorderIssue.modelUnavailable }
            return true
        }
        let monitor = GlobalHotkeyMonitor(controller: controller)
        var registrations: [(UInt32, UInt32)] = []
        monitor.registerFixture = { key, modifiers, _ in
            registrations.append((key, modifiers))
            return noErr
        }
        controller.hotkeyConfigurationDidChange = { [weak monitor] in monitor?.refreshModifierTapMonitoring() }
        controller.shortcutScopeDidChange = { [weak monitor] in monitor?.resetTapSequence() }
        var openTrial: ((Bool) -> Void)?
        let presenter = RecorderPanelController(controller: controller) {
            AppDelegate.routeRecorderAction($0, controller: controller, openWindow: openTrial)
        }
        controller.recorderDidDismiss = { [weak presenter] in presenter?.retract() }
        let recorder = presenter.prepareOffscreen(.init(screen: CGRect(x: 0, y: 0, width: 1440, height: 900))) { board.changeCount }
        defer { presenter.retract(); monitor.stop() }
        var remainedReadyWhileTranscribing = false
        controller.phaseDidChange = { [weak monitor, weak presenter, weak controller] phase in
            monitor?.updateEscapeMonitor(for: phase)
            presenter?.update(for: phase)
            if phase == .transcribing, controller?.onboarding.focusedEditor != nil {
                remainedReadyWhileTranscribing = controller?.onboarding.isReady == true
            }
        }
        monitor.start()
        monitor.start()
        precondition(registrations.isEmpty)

        func makeWindow(for controller: AppController) -> OffscreenWindow {
            let window = OffscreenWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 580, height: 480),
                                         styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                                         backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let content = NSHostingView(rootView: OnboardingFixtureView(model: model)
                .environment(controller).defaultAppStorage(defaults))
            content.sizingOptions = []
            window.contentView = content
            window.drawAsKey = true
            window.becomeKey()
            content.layoutSubtreeIfNeeded()
            return window
        }
        controller.launch()
        runLoop { model.attempts == 1 }
        precondition(!controller.onboarding.isComplete && controller.modelDownload?.received == 248_000_000)
        var window = makeWindow(for: controller)
        func draw(_ name: String, in target: OffscreenWindow? = nil, time: Double = 0, reduced: Bool = false,
                  height: CGFloat = 480, settle: Bool = false) throws {
            let target = target ?? window
            model.demoTime = time
            model.reduceMotion = reduced
            let frame = target.contentView!.superview!
            target.setFrame(NSRect(origin: target.frame.origin, size: NSSize(width: 580, height: height)), display: false)
            if settle {
                frame.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.23))
            }
            frame.layoutSubtreeIfNeeded()
            let bitmap = recorderBitmap(frame)
            try bitmap.representation(using: .png, properties: [:])!
                .write(to: output.appendingPathComponent("onboarding-\(name).png"))
        }
        precondition(controller.modelSetup == .preparing && !controller.permissions.microphoneGranted && !controller.onboarding.isReady)
        try draw("microphone", time: 0.7)
        try draw("microphone-second-tap", time: 0.86)
        try draw("microphone-waveform", time: 2.1)
        try draw("microphone-reduced-motion", reduced: true)
        controller.permissions.setFixture(microphone: .needsSettings, accessibility: false)
        try draw("microphone-denied", time: 4.5)
        controller.permissions.setFixture(microphone: .authorized, accessibility: false)
        try draw("accessibility", time: 0.8, settle: true)
        try draw("accessibility-switch-on", time: 2)
        try draw("accessibility-reduced-motion", reduced: true)
        controller.permissions.setFixture(microphone: .authorized, accessibility: true)
        model.received = 509_000_000
        runLoop { controller.modelDownload?.received == 509_000_000 }
        try draw("model-downloading", settle: true)
        model.mayFinish = true
        runLoop { controller.modelSetup == .failed }
        precondition(controller.modelDownload == nil
                     && controller.modelFailure == SpeechModelPackage.Failure.interrupted.errorDescription)
        try draw("setup-download-retry")

        model.mayFinish = false
        controller.retryModelPreparation()
        controller.retryModelPreparation()
        runLoop { model.attempts == 2 }
        try draw("setup-preparing", time: 0.4)
        try draw("setup-preparing-reduced-motion", reduced: true)
        precondition(!controller.onboarding.isReady && controller.onboarding.editor == nil)
        model.mayFinish = true
        runLoop { controller.modelSetup == .failed }
        try draw("setup-retry")
        controller.retryModelPreparation()
        runLoop {
            window.contentView?.layoutSubtreeIfNeeded()
            return controller.onboarding.focusedEditor != nil
        }
        precondition(model.attempts == 3)
        try draw("trial-ready", settle: true)
        controller.completeOnboarding()
        precondition(!controller.onboarding.isComplete && controller.historyCount == 1)

        let draft = controller.onboarding.focusedEditor!
        draft.insertText("A synthetic draft.", replacementRange: draft.selectedRange())
        window.drawAsKey = false
        window.resignKey()
        window.close()
        window.contentView = nil
        precondition(controller.onboarding.focusedEditor == nil)
        window = makeWindow(for: controller)
        runLoop { controller.onboarding.focusedEditor != nil }
        precondition(model.attempts == 3 && !controller.onboarding.trialSucceeded)
        var editor = controller.onboarding.focusedEditor!
        precondition(editor.string == "A synthetic draft." && editor !== draft)
        editor.selectAll(nil)
        var trialOpens = 0
        openTrial = { settings in
            precondition(!settings)
            trialOpens += 1
            if window.contentView == nil { window = makeWindow(for: controller) }
        }
        func clickTrialRetry() {
            precondition(recorder.state == .problem("Text didn’t reach the trial editor.", action: "Try again"))
            recorder.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
            precondition(recorder.button.accessibilityLabel() == "Try again")
            recorder.button.performClick(nil)
            runLoop { controller.phase == .ready && controller.onboarding.focusedEditor != nil }
            precondition(recorder.state == .hidden)
            editor = controller.onboarding.focusedEditor!
        }
        editor.insertText("Typed text.", replacementRange: editor.selectedRange())
        precondition(editor.readSelection(from: board, type: .string))
        precondition(!controller.onboarding.trialSucceeded && controller.historyCount == 1)
        editor.selectAll(nil)
        editor.insertText("", replacementRange: editor.selectedRange())
        let foreign = ForeignTrialItem()
        let opaque = NSPasteboardItem()
        precondition(opaque.setDataProvider(foreign, forTypes: [.init("test.whispermax.unavailable")]))
        let plain = NSPasteboardItem()
        precondition(plain.setString("New foreign copy", forType: .string))
        let foreignCount = board.clearContents()
        precondition(board.writeObjects([plain, opaque]))
        func key(_ type: NSEvent.EventType, code: UInt16, flags: NSEvent.ModifierFlags = [], at offset: Double = 0) -> NSEvent {
            let text = code == UInt16(kVK_Escape) ? "\u{1b}" : "x"
            return NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                    timestamp: ProcessInfo.processInfo.systemUptime + offset,
                                    windowNumber: window.windowNumber, context: nil, characters: text,
                                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        }
        func tap(_ modifier: ShortcutModifier, code: Int) {
            let press = key(.flagsChanged, code: UInt16(code), flags: modifier.eventFlag)
            let release = key(.flagsChanged, code: UInt16(code), at: 0.001)
            precondition(monitor.handleLocalEvent(press) === press)
            precondition(monitor.handleLocalEvent(release) === release)
        }
        var transcriptions = 0
        let speech = "This is the first thing I said to my Mac."
        controller.trialSpeechFixture = { transcriptions += 1; return speech }
        tap(.option, code: kVK_Option)
        precondition(controller.onboarding.taps == 1)
        try draw("trial-first-tap")
        runLoop { controller.onboarding.taps == 0 }
        tap(.option, code: kVK_Option)
        let typing = key(.keyDown, code: UInt16(kVK_ANSI_X))
        precondition(monitor.handleLocalEvent(typing) === typing && controller.onboarding.taps == 0)
        tap(.option, code: kVK_Option)
        window.makeFirstResponder(nil)
        tap(.option, code: kVK_Option)
        tap(.option, code: kVK_Option)
        precondition(controller.phase == .ready && controller.onboarding.taps == 0)
        window.makeFirstResponder(editor)

        window.makeFirstResponder(nil)
        _ = monitor.handleLocalEvent(key(.flagsChanged, code: UInt16(kVK_Option), flags: .option))
        window.makeFirstResponder(editor)
        _ = monitor.handleLocalEvent(key(.flagsChanged, code: UInt16(kVK_Option)))
        precondition(controller.onboarding.taps == 0)
        tap(.option, code: kVK_Option)
        precondition(controller.onboarding.taps == 1 && controller.phase == .ready)
        runLoop { controller.onboarding.taps == 0 }
        _ = monitor.handleLocalEvent(key(.flagsChanged, code: UInt16(kVK_Option), flags: .option))
        window.makeFirstResponder(nil)
        _ = monitor.handleLocalEvent(key(.flagsChanged, code: UInt16(kVK_Option)))
        window.makeFirstResponder(editor)
        tap(.option, code: kVK_Option)
        tap(.option, code: kVK_Option)
        runLoop { controller.phase == .recording }
        precondition(monitor.handleLocalEvent(key(.keyDown, code: UInt16(kVK_Escape))) == nil)
        runLoop { controller.phase == .ready }

        controller.shortcutModifier = .command
        tap(.option, code: kVK_Option)
        precondition(controller.onboarding.taps == 0)
        tap(.command, code: kVK_Command)
        try draw("trial-custom-shortcut")
        tap(.command, code: kVK_Command)
        runLoop { controller.phase == .recording }
        precondition(recorder.state == .listening && controller.onboarding.taps == 2 && controller.onboarding.isReady)
        try draw("trial-both-taps")
        precondition(monitor.handleLocalEvent(key(.keyDown, code: UInt16(kVK_Escape))) == nil)
        runLoop { controller.phase == .ready }
        precondition(!controller.onboarding.trialSucceeded && controller.onboarding.taps == 0 && transcriptions == 0)

        tap(.command, code: kVK_Command)
        tap(.command, code: kVK_Command)
        runLoop { controller.phase == .recording }
        window.makeFirstResponder(nil)
        tap(.command, code: kVK_Command)
        runLoop { controller.phase == .error(.trialDeliveryFailed) }
        precondition(!controller.onboarding.trialSucceeded && editor.string.isEmpty && controller.historyCount == 2)
        precondition(controller.historyEntry(at: 0)?.outcome == .notSent)
        window.drawAsKey = false
        window.resignKey()
        window.close()
        window.contentView = nil
        clickTrialRetry()
        precondition(trialOpens == 1 && transcriptions == 1)
        let rejected = RejectTrialPaste()
        editor.delegate = rejected
        tap(.command, code: kVK_Command)
        tap(.command, code: kVK_Command)
        runLoop { controller.phase == .recording }
        tap(.command, code: kVK_Command)
        runLoop { controller.phase == .error(.trialDeliveryFailed) }
        precondition(!controller.onboarding.trialSucceeded && editor.string.isEmpty && controller.historyCount == 3
                     && controller.historyEntry(at: 0)?.outcome == .notLanded && controller.missedCopyChangeCount == nil)
        editor.delegate = nil
        clickTrialRetry()

        precondition(trialOpens == 2 && transcriptions == 2)

        let previousEntry = controller.historyEntry(at: 0)
        let files = FileManager.default
        let unlock = lockHistory(in: scratch)
        tap(.command, code: kVK_Command)
        let secondTap = ContinuousClock.now
        tap(.command, code: kVK_Command)
        runLoop { controller.phase == .recording }
        let listening = ContinuousClock.now
        tap(.command, code: kVK_Command)
        runLoop { controller.onboarding.trialNeedsSave || controller.phase.dismissesRecorderNotice }
        precondition(controller.onboarding.trialNeedsSave, "Trial: \(controller.phase), field: \(editor.string)")
        let arrival = ContinuousClock.now
        precondition(remainedReadyWhileTranscribing && transcriptions == 3
                     && controller.onboarding.text == speech && editor.string == speech)
        precondition(!controller.onboarding.trialSucceeded && controller.historyCount == 3
                     && controller.historyEntry(at: 0) == previousEntry)
        let countsBeforeRetry = controller.dailyTotals
        controller.completeOnboarding()
        precondition(!controller.onboarding.isComplete && !controller.onboarding.receiptFailed)
        try draw("trial-save-retry")
        unlock()
        controller.retryHistoryCleanup()
        controller.retryHistoryCleanup()
        let beforeDone = Library(directory: scratch).load()
        precondition(controller.onboarding.trialSucceeded && beforeDone.count == 4 && beforeDone.first?.text == speech
                     && beforeDone.first?.outcome == .pasted && controller.dailyTotals.values.reduce(0) { $0 + $1.dictations }
                        == countsBeforeRetry.values.reduce(0) { $0 + $1.dictations } + 1)
        precondition(board.changeCount == foreignCount && foreign.reads == 0
                     && !editor.allowsUndo && window.undoManager?.canUndo != true)
        precondition(controller.onboarding.openAtLogin && controller.onboarding.focusedEditor === editor)
        editor.selectAll(nil)
        editor.insertText("", replacementRange: editor.selectedRange())
        let paste = key(.keyDown, code: UInt16(kVK_ANSI_V), flags: [.control, .command])
        precondition(monitor.handleLocalEvent(paste) == nil)
        runLoop { editor.string == speech }
        precondition(!controller.onboarding.isComplete && board.changeCount == foreignCount)
        try draw("trial-complete-custom-shortcut", settle: true)
        controller.shortcutModifier = .option
        try draw("trial-complete")
        controller.onboarding.openAtLogin = false
        try draw("trial-complete-login-off")
        try draw("trial-complete-default-window", height: 720)

        let receipt = scratch.appendingPathComponent("onboarding-complete")
        try files.createDirectory(at: receipt, withIntermediateDirectories: true)
        try Data().write(to: receipt.appendingPathComponent("fixture"))
        controller.completeOnboarding()
        precondition(!controller.onboarding.isComplete && controller.onboarding.receiptFailed && controller.onboarding.trialSucceeded)
        try draw("trial-receipt-retry")
        try files.removeItem(at: receipt)
        precondition(registrations.count == 5 && registrations.allSatisfy { $0.0 == kVK_Escape && $0.1 == 0 })
        controller.completeOnboarding()
        runLoop {
            window.contentView?.layoutSubtreeIfNeeded()
            return transcript(in: window.contentView!)?.string == speech
        }
        precondition(controller.sidebarSelection == .home && Library(directory: scratch).load() == beforeDone)
        precondition(registrations.last?.0 == UInt32(kVK_ANSI_V) && registrations.last?.1 == UInt32(controlKey | cmdKey))
        try draw("history-after-done")
        controller.permissions.setFixture(microphone: .authorized, accessibility: false)
        precondition(registrations.last?.0 == UInt32(kVK_Space)
                     && registrations.last?.1 == UInt32(optionKey | controlKey | shiftKey))
        let afterRevocation = registrations.count
        monitor.refreshModifierTapMonitoring()
        precondition(registrations.count == afterRevocation)
        controller.permissions.setFixture(microphone: .authorized, accessibility: true)

        let returning = AppController(libraryDirectory: scratch, isRender: true, insertionService: service)
        returning.onboarding.load()
        returning.loadHistory(defaults: defaults)
        returning.prepareModelFixture = { _ in false }
        returning.permissions.setFixture(microphone: .needsSettings, accessibility: false)
        returning.launch()
        runLoop { returning.modelSetup == .missing }
        precondition(returning.onboarding.isComplete && returning.historyCount == 4 && returning.onboarding.editor == nil)
        returning.prepareModelFixture = { _ in true }
        returning.retryModelPreparation()
        runLoop { returning.modelSetup == .ready }
        try checkUntrustedRecording(returning, directory: scratch, defaults: defaults, board: board, service: service)

        let neverDir = scratch.appendingPathComponent("never")
        try FileManager.default.createDirectory(at: neverDir, withIntermediateDirectories: true)
        defaults.set(HistoryRetention.never.rawValue, forKey: "HistoryRetention")
        defer { defaults.removeObject(forKey: "HistoryRetention") }
        let never = AppController(libraryDirectory: neverDir, isRender: true, insertionService: service)
        never.loadHistory(defaults: defaults)
        never.modelSetup = .ready
        never.permissions.setFixture(microphone: .authorized, accessibility: true)
        let neverWindow = makeWindow(for: never)
        runLoop { never.onboarding.focusedEditor != nil }
        let neverEditor = never.onboarding.focusedEditor!
        neverEditor.delegate = rejected
        let beforeNeverCopy = board.changeCount
        Task { await never.runRecorderInsertionFixture(text: speech, trialTarget: { never.onboarding.focusedEditor }) }
        runLoop { never.phase == .error(.trialDeliveryFailed) }
        never.prepareTrialRetry()
        precondition(never.recorderRecoveryText == speech && board.changeCount == beforeNeverCopy)
        try draw("trial-copy-recovery", in: neverWindow)
        never.copyRecorderRecovery()
        precondition(never.recorderRecoveryText == nil && board.changeCount != beforeNeverCopy
                     && board.string(forType: .string) == speech)
        neverEditor.delegate = nil
        let long = Array(repeating: speech, count: 5).joined(separator: " ")
        Task { await never.runRecorderInsertionFixture(text: long, trialTarget: { never.onboarding.focusedEditor }) }
        runLoop { never.onboarding.trialSucceeded }
        let reopened = Library(directory: neverDir)
        precondition(never.onboarding.text == long && never.historyCount == 0 && reopened.load().isEmpty
                     && reopened.totals().values.first?.dictations == 2
                     && !FileManager.default.fileExists(atPath: reopened.recordingsDirectory.path))
        try draw("trial-complete-long-never", in: neverWindow, settle: true)
        precondition(neverEditor.font?.pointSize == 20 && neverEditor.string == long)
        model.largeText = true
        try draw("trial-complete-large-text", in: neverWindow, reduced: true, settle: true)
        precondition((neverEditor.font?.pointSize ?? 0) > 20)
        model.largeText = false
        precondition(neverWindow.undoManager?.canUndo != true && neverWindow.undoManager?.canRedo != true)
        never.completeOnboarding()
        runLoop { neverWindow.toolbar != nil }
        neverWindow.undoManager?.undo()
        neverWindow.undoManager?.redo()
        precondition(neverEditor.string.isEmpty && never.onboarding.text.isEmpty && never.recorderRecoveryText == nil)
        neverWindow.close()
        neverWindow.contentView = nil
        let reopenedNeverWindow = makeWindow(for: never)
        runLoop { reopenedNeverWindow.toolbar != nil }
        precondition(never.onboarding.focusedEditor == nil && never.historyCount == 0
                     && reopenedNeverWindow.undoManager?.canUndo != true && reopenedNeverWindow.undoManager?.canRedo != true
                     && neverEditor.string.isEmpty)
        print(String(format: "Synthetic trial: second tap to listening %.2f ms; stop to local delivery with write blocked %.2f ms",
                     (listening - secondTap) / .milliseconds(1), (arrival - listening) / .milliseconds(1)))
        print("Onboarding: closed-window and focus retry buttons, rejected press, unchanged clipboard, rejected edit, exact History retry, receipt failure, transition to History and Never undo/redo passed")
    }

    private static func checkUntrustedRecording(_ controller: AppController, directory: URL, defaults: UserDefaults,
                                                board: NSPasteboard, service: TextInsertionService) throws {
        let monitor = GlobalHotkeyMonitor(controller: controller)
        var registered = false
        monitor.registerFixture = { key, modifiers, _ in
            if key == kVK_Space { registered = modifiers == UInt32(optionKey | controlKey | shiftKey) }
            return noErr
        }
        let menuBar = MenuBar(controller: controller)
        let menu = menuBar.menu
        var openedHistory = false
        let presenter = RecorderPanelController(controller: controller) {
            AppDelegate.routeRecorderAction($0, controller: controller) { openedHistory = !$0 }
        }
        let view = presenter.prepareOffscreen(.init(screen: CGRect(x: 0, y: 0, width: 1440, height: 900))) { board.changeCount }
        controller.phaseDidChange = { [weak monitor, weak presenter] in
            monitor?.updateEscapeMonitor(for: $0)
            presenter?.update(for: $0)
        }
        controller.recorderDidDismiss = { [weak presenter] in presenter?.retract() }
        controller.permissions.setFixture(microphone: .authorized, accessibility: false)
        monitor.start()
        defer { monitor.stop(); presenter.retract(); defaults.removeObject(forKey: "HistoryRetention") }
        precondition(registered && controller.hotkeyDisplay == "⌃⌥⇧ Space")
        var inserts = 0, captures = 0
        let text = "Recording with Accessibility off."
        controller.trialSpeechFixture = { captures += 1; return text }
        service.insertFixture = { _ in inserts += 1; return .init(landing: .landed) }
        defer { service.insertFixture = nil }
        let chord = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .option, .shift],
                                     timestamp: 0, windowNumber: 0, context: nil, characters: " ",
                                     charactersIgnoringModifiers: " ", isARepeat: false, keyCode: UInt16(kVK_Space))!
        func select(_ title: String) {
            menuBar.menuNeedsUpdate(menu)
            let item = menu.item(withTitle: title)!
            precondition(item.isEnabled && item.badge?.stringValue == "⌃⌥⇧ Space")
            menu.performActionForItem(at: menu.index(of: item))
        }
        let issue = RecorderIssue.unsent("Accessibility is off. Text wasn’t sent.")
        for retention in [HistoryRetention.forever, .never] {
            if retention == .never { controller.setHistoryRetention(.never, defaults: defaults) }
            let change = board.clearContents()
            precondition(board.setString("A newer copy", forType: .string))
            menuBar.menuNeedsUpdate(menu)
            let paste = menu.item(withTitle: "Paste Last Transcript")!
            precondition(!paste.isEnabled && paste.keyEquivalent.isEmpty && menu.item(withTitle: "Accessibility Is Off…") != nil)
            if retention == .forever { precondition(monitor.handleLocalEvent(chord) == nil) }
            else { select("Start Dictating") }
            runLoop { controller.phase == .recording }
            if retention == .forever { select("Stop Dictating") }
            else { precondition(monitor.handleLocalEvent(chord) == nil) }
            runLoop { controller.phase == .error(issue) }
            precondition(controller.statusText == issue.statusMessage && board.changeCount == change
                         && board.string(forType: .string) == "A newer copy" && inserts == 0)
            let library = Library(directory: directory)
            let rows = library.load(retention: retention)
            view.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
            if retention == .forever {
                precondition(rows.first?.text == text && rows.first?.outcome == .notSent && rows.count == 5
                             && controller.recorderRecoveryText == nil && view.state.action == "History")
                view.button.performClick(nil)
                precondition(openedHistory && board.changeCount == change)
            } else {
                precondition(rows.isEmpty && controller.recorderRecoveryText == text && view.state.action == "Copy")
                view.button.performClick(nil)
                precondition(board.string(forType: .string) == text && controller.recorderRecoveryText == nil)
            }
        }
        precondition(captures == 2 && inserts == 0)
        print("Returner with Accessibility off: fallback chord and menu start/stop, unsent History and explicit Never Copy passed")
    }

    private static func checkLoginItem() throws {
        var status = SMAppService.Status.notRegistered
        var registers = 0, unregisters = 0, openedSettings = 0
        let item = LoginItem(status: { status }, register: {
            registers += 1
            status = .requiresApproval
        }, unregister: {
            unregisters += 1
            status = .notRegistered
        }, openSettings: { openedSettings += 1 })
        item.applyOnboardingChoice(true)
        try item.setEnabled(true)
        precondition(registers == 1 && openedSettings == 1 && status == .requiresApproval)
        item.applyOnboardingChoice(false)
        precondition(openedSettings == 1)
        precondition(unregisters == 1 && status == .notRegistered && item.approvalAction(for: status) == nil)
        print("Open at login: explicit setting and approval passed with fake service")
    }

    private static func checkMenu(in directory: URL) {
        let controller = AppController(libraryDirectory: directory, isRender: true)
        controller.onboarding.setCompleteForFixture(true)
        controller.permissions.setFixture(microphone: .authorized, accessibility: true)
        controller.phase = .ready
        let bar = MenuBar(controller: controller)
        let menu = bar.menu
        func titles() -> [String] { menu.items.filter { !$0.isSeparatorItem }.map(\.title) }
        let internalMic = AudioInputDevice(audioObjectID: 1, uid: "internal", name: "Built-in Microphone",
                                            transportType: kAudioDeviceTransportTypeBuiltIn)
        let wirelessMic = AudioInputDevice(audioObjectID: 2, uid: "wireless", name: "Wireless Microphone",
                                            transportType: kAudioDeviceTransportTypeBluetooth)
        let wiredMic = AudioInputDevice(audioObjectID: 3, uid: "wired", name: "USB Microphone",
                                         transportType: kAudioDeviceTransportTypeUSB)
        controller.audioInput.setFixtureDevices([wirelessMic, internalMic, wiredMic], defaultDeviceID: wirelessMic.audioObjectID)
        let mic = "Microphone: Built-in Microphone"
        let normal = ["Start Dictating", "Paste Last Transcript", mic, "Open whispermax", "Settings…", "Quit"]
        bar.menuNeedsUpdate(menu)
        precondition(titles() == normal)
        controller.modelSetup = .preparing
        bar.menuNeedsUpdate(menu)
        precondition(menu.items[0].isEnabled)
        precondition(menu.items[0].badge?.stringValue == "⌥ ⌥")
        precondition(menu.items[1].keyEquivalent == "v" && menu.items[1].keyEquivalentModifierMask == [.control, .command])
        precondition(menu.item(withTitle: "Settings…")?.keyEquivalent == ",")
        precondition(menu.item(withTitle: "Quit")?.keyEquivalent == "q")
        precondition(menu.item(withTitle: mic)?.submenu?.items.first?.state == .on)
        controller.audioInput.pinInputDevice(wiredMic)
        bar.menuNeedsUpdate(menu)
        precondition(menu.item(withTitle: "Microphone: USB Microphone") != nil)
        controller.audioInput.setFixtureDevices([wirelessMic, internalMic], defaultDeviceID: wirelessMic.audioObjectID)
        bar.menuNeedsUpdate(menu)
        precondition(menu.item(withTitle: mic) != nil && controller.audioInput.usesBuiltInInputFallback)
        controller.audioInput.setFixtureDevices([wirelessMic], defaultDeviceID: wirelessMic.audioObjectID)
        bar.menuNeedsUpdate(menu)
        precondition(menu.item(withTitle: "Microphone: Wireless Microphone") != nil && !controller.audioInput.usesBuiltInInputFallback)
        controller.phase = .recording
        controller.shortcutModifier = .command
        bar.menuNeedsUpdate(menu)
        precondition(menu.items[0].title == "Stop Dictating" && menu.items[0].badge?.stringValue == "⌘")
        controller.permissions.setFixture(microphone: .authorized, accessibility: false)
        bar.menuNeedsUpdate(menu)
        precondition(titles().dropLast().last == "Accessibility Is Off…")
        precondition(menu.items[0].badge?.stringValue == "⌃⌥⇧ Space")
        controller.setGlobalHotkeyRegistrationFailure(status: 1)
        bar.menuNeedsUpdate(menu)
        precondition(menu.items[0].badge == nil && controller.hotkeyDisplay == "Menu Bar")
        controller.permissions.setFixture(microphone: .notDetermined, accessibility: true)
        bar.menuNeedsUpdate(menu)
        precondition(titles().dropLast().last == "Microphone Is Off…")
        print("Native menu: order, shortcuts, permission items, pinned microphone, missing pin and Bluetooth fallback passed")
    }

    private static func checkLaunchStorage(in directory: URL, defaults: UserDefaults) throws {
        let files = FileManager.default
        let parent = directory.appendingPathComponent(UUID().uuidString)
        let scratch = parent.appendingPathComponent("data")
        defer {
            defaults.removeObject(forKey: "HistoryRetention")
            try? files.removeItem(at: parent)
        }
        try Data("Synthetic obstruction".utf8).write(to: parent)
        defaults.set("never", forKey: "HistoryRetention")
        let controller = AppController(libraryDirectory: scratch, isRender: true, defaults: defaults,
            prepareLaunchStorage: { try files.createDirectory(at: scratch, withIntermediateDirectories: true) })
        var loaded = 0
        controller.launchStorageDidLoad = { loaded += 1 }
        controller.prepareModelFixture = { _ in true }
        controller.launch()
        precondition(!controller.storageReady && loaded == 0 && controller.modelSetup == .failed)
        let entry = storageFixture("Synthetic launch transcript", date: .now)
        controller.saveDictation(entry)
        precondition(!files.fileExists(atPath: scratch.path))

        try files.removeItem(at: parent)
        controller.retryModelPreparation()
        runLoop { controller.modelSetup == .ready }
        precondition(controller.storageReady && loaded == 1 && controller.historyRetention == .never)
        controller.saveDictation(entry)
        let reopened = Library(directory: scratch)
        precondition(reopened.load().isEmpty && reopened.totals().values.first?.dictations == 1)
        precondition(!files.fileExists(atPath: reopened.recordingsDirectory.path))
        reopened.append(entry)
        let failed = UUID()
        precondition(reopened.keepRecognitionRecording([0.25], id: failed, at: .now))
        let orphan = reopened.recordingsDirectory.appendingPathComponent("\(entry.id.uuidString).wav")
        try Data().write(to: orphan)
        defaults.removeObject(forKey: "HistoryRetention")
        let relaunched = AppController(libraryDirectory: scratch, isRender: true, defaults: defaults, prepareLaunchStorage: {})
        relaunched.prepareModelFixture = { _ in true }
        relaunched.launch()
        runLoop { relaunched.modelSetup == .ready }
        precondition(relaunched.historyEntry(at: 0) == entry && relaunched.recognitionRecordings.map(\.id) == [failed])
        precondition(!files.fileExists(atPath: orphan.path))
        print("Launch storage: blocked writes, Retry, saved Never preference and orphan WAV pruning passed")
    }

    private static func checkRetention(in output: URL, now: Date, defaults: UserDefaults) throws {
        let files = FileManager.default
        let scratch = output.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: scratch) }
        let controller = AppController(libraryDirectory: scratch, isRender: true)
        let history = Array(entries(for: .init(name: "retention", entryCount: 104), now: now))
        controller.loadHistory(defaults: defaults)
        for entry in history.dropFirst().reversed() { controller.saveDictation(entry, now: now) }
        precondition(controller.historyRetention == .forever && controller.historyCount == 103)
        let unlock = lockHistory(in: scratch)
        controller.saveDictation(history[0], now: now)
        precondition(controller.historyRetryMessage?.contains("save the transcript") == true && controller.historyCount == 103)
        unlock()
        controller.retryHistoryCleanup()
        precondition(controller.historyRetryMessage == nil && allHistory(in: scratch) == history)
        let totals = controller.dailyTotals
        precondition(totals.values.reduce(0) { $0 + $1.dictations } == 104)

        controller.deleteEntry(history[1])
        let unlockClear = lockHistory(in: scratch)
        controller.clearHistory()
        precondition(controller.historyRetryMessage?.contains("Could not clear history") == true
                     && controller.historyCount == 103 && controller.pendingTranscriptDeletion == nil)
        unlockClear()
        controller.retryHistoryCleanup()
        precondition(controller.historyRetryMessage == nil && controller.historyCount == 0 && controller.dailyTotals == totals)
        precondition(!files.fileExists(atPath: scratch.appendingPathComponent("Recordings").path))
        print("Storage: uncapped history, buffered save, and Clear with Retry passed")
    }

    private static func lockHistory(in directory: URL) -> () -> Void {
        var handle: OpaquePointer?
        precondition(sqlite3_open_v2(directory.appendingPathComponent("history.sqlite3").path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        precondition(sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        return {
            precondition(sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
            sqlite3_close(handle)
        }
    }

    private static func checkLiveRetention(in output: URL, now: Date, defaults: UserDefaults) throws {
        let files = FileManager.default
        for wake in [false, true] {
            let scratch = output.appendingPathComponent(UUID().uuidString)
            defer {
                defaults.removeObject(forKey: "HistoryRetention")
                try? files.removeItem(at: scratch)
            }
            let clock = OSAllocatedUnfairLock(initialState: now)
            let cutoff = HistoryRetention.oneMonth.cutoff(from: now)!
            let live = storageFixture("Synthetic expiry match", date: cutoff + 0.35)
            let deleted = storageFixture("Synthetic expiry undo", date: cutoff + 0.35)
            let initial = Library(directory: scratch)
            initial.append(live)
            initial.append(deleted)
            precondition(initial.keepRecognitionRecording([0.5], id: UUID(), at: live.createdAt))
            let totals = initial.totals()
            defaults.set("oneMonth", forKey: "HistoryRetention")
            let controller = AppController(libraryDirectory: scratch, isRender: true, historyClock: { clock.withLock { $0 } })
            controller.onboarding.setCompleteForFixture(true)
            controller.permissions.setFixture(microphone: .authorized, accessibility: true)
            controller.phase = .ready
            controller.loadHistory(defaults: defaults)
            controller.deleteEntry(deleted)
            controller.holdDeletionNotice(true)
            let revision = controller.historyRevision
            precondition(controller.historyEntry(at: 0) == live && controller.canPasteLastTranscript)
            precondition(controller.pendingTranscriptDeletion?.count == 1)

            controller.isSearchingHistory = true
            var completed: SearchResults?
            var scene = HistoryScene()
            scene.searchCompleted = { completed = $0 }
            let window = OffscreenWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 580, height: 530),
                                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let root = NSHostingView(rootView: MainWindow(fixedDate: now, scene: scene, query: "expiry match")
                .environment(controller).defaultAppStorage(defaults))
            root.sizingOptions = []
            window.contentView = root
            let frame = root.superview!
            frame.layoutSubtreeIfNeeded()
            runLoop { completed?.hits.count == 1 }

            let started = ContinuousClock.now
            clock.withLock { $0 = now + (wake ? 86_400 : 1) }
            precondition(controller.historyCount == 0 && controller.historyEntry(at: 0) == nil && !controller.canPasteLastTranscript)
            if wake { controller.refreshHistoryExpiry() }
            runLoop {
                frame.layoutSubtreeIfNeeded()
                return completed?.request.revision == controller.historyRevision && completed?.hits.isEmpty == true
                    && controller.historyRevision > revision
            }
            precondition(controller.historyCount == 0 && controller.pendingTranscriptDeletion == nil)
            precondition(controller.historyStorageMessage?.contains("expired") == true)
            controller.undoPendingDeletion()
            controller.pasteLastTranscript()
            let reopened = Library(directory: scratch)
            precondition(reopened.load().isEmpty && reopened.totals() == totals)
            let database = try Data(contentsOf: scratch.appendingPathComponent("history.sqlite3"))
            precondition(database.range(of: Data(live.text.utf8)) == nil && database.range(of: Data(deleted.text.utf8)) == nil)
            let recordings = try files.contentsOfDirectory(atPath: initial.recordingsDirectory.path)
            precondition(recordings.isEmpty)
            if !wake {
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                frame.layoutSubtreeIfNeeded()
                let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
                frame.cacheDisplay(in: frame.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("search-after-expiry.png"))
            }
            window.close()
            print(String(format: "Live %@: %.1f ms through search refresh, with cached list, Paste Last, held Undo and disk checked",
                         wake ? "wake" : "deadline", (ContinuousClock.now - started) / .milliseconds(1)))
        }
    }

    private static func storageFixture(_ text: String, date: Date) -> TranscriptEntry {
        TranscriptEntry(id: UUID(), text: text, createdAt: date, duration: 1, outcome: .pasted,
                        insertionTargetName: nil, insertionTargetBundleIdentifier: nil, modelName: "Fixture")
    }

    private static func checkManualCorrection(in directory: URL, now: Date, defaults: UserDefaults) throws {
        let files = FileManager.default
        let scratch = directory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: scratch) }
        let controller = AppController(libraryDirectory: scratch, isRender: true)
        controller.loadHistory(defaults: defaults)
        let entry = TranscriptEntry(id: id(1), text: "Send the resume.", createdAt: now, duration: 2,
                                    outcome: .pasted, insertionTargetName: nil,
                                    insertionTargetBundleIdentifier: nil, modelName: "Model")
        controller.saveDictation(entry)
        controller.addWordDictionaryEntry("Seed")
        let dictionary = scratch.appendingPathComponent(ModelLocator.wordDictionaryFileURL.lastPathComponent)
        let savedDictionary = try Data(contentsOf: dictionary)
        let range = (entry.text as NSString).range(of: "resume")

        try files.removeItem(at: dictionary)
        try files.createDirectory(at: dictionary, withIntermediateDirectories: false)
        precondition(controller.fixWord(in: entry, range: range, replacement: "résumé")?.contains("not changed") == true)
        precondition(controller.historyEntry(at: 0) == entry && polish("resume", dictionary: controller.wordDictionary) == "resume")
        try files.removeItem(at: dictionary)
        try savedDictionary.write(to: dictionary)

        let unlock = lockHistory(in: scratch)
        precondition(controller.fixWord(in: entry, range: range, replacement: "résumé")?.hasPrefix("Saved to Dictionary") == true)
        let partial = try WordDictionaryStore(directory: scratch).load().entries
        precondition(controller.historyEntry(at: 0) == entry && polish("resume", dictionary: partial) == "résumé")

        unlock()
        precondition(controller.fixWord(in: entry, range: range, replacement: "résumé") == nil)
        let reopened = try WordDictionaryStore(directory: scratch).load().entries
        precondition(reopened == partial && Library(directory: scratch).load().first?.text == "Send the résumé.")
        print("Manual correction: dictionary failure, history-only failure, idempotent retry and reopened accent spelling passed")
    }

    private static func checkCorrectionControls(in directory: URL, now: Date, defaults: UserDefaults) throws {
        let scratch = directory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let controller = AppController(libraryDirectory: scratch, isRender: true)
        controller.loadHistory(defaults: defaults)
        controller.onboarding.setCompleteForFixture(true)
        let entry = TranscriptEntry(id: id(1), text: "juniper hill needs the resume.", createdAt: now, duration: 2,
                                    outcome: .notLanded, insertionTargetName: "A very long application name for the history row",
                                    insertionTargetBundleIdentifier: nil, modelName: "Fixture")
        let other = storageFixture("Review the resume tomorrow.", date: now - 60)
        controller.saveDictation(other)
        controller.saveDictation(entry)
        let window = OffscreenWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 580, height: 480),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: MainWindow(fixedDate: now, query: "the")
            .environment(controller).defaultAppStorage(defaults))
        hosting.sizingOptions = []
        controller.isSearchingHistory = true
        window.contentView = hosting
        window.drawAsKey = true
        window.becomeKey()
        let frame = hosting.superview!

        func row(_ string: String) -> SelectableTranscript? {
            frame.layoutSubtreeIfNeeded()
            return transcripts(in: frame).compactMap { $0 as? SelectableTranscript }
                .first { $0.query == "the" && $0.string == string }
        }
        func screenshot(_ name: String) throws {
            frame.layoutSubtreeIfNeeded()
            try recorderBitmap(frame).representation(using: .png, properties: [:])!.write(
                to: directory.appendingPathComponent("history-correction-\(name).png"))
        }
        func buttons(_ title: String, in view: NSView) -> [NSButton] {
            guard !view.isHidden else { return [] }
            if let button = view as? NSButton, button.accessibilityLabel() == title { return [button] }
            return view.subviews.flatMap { buttons(title, in: $0) }
        }
        func liveButtons(_ title: String) -> [NSButton] {
            frame.layoutSubtreeIfNeeded()
            return buttons(title, in: hosting)
        }
        func press(_ title: String) {
            runLoop { !liveButtons(title).isEmpty }
            precondition(liveButtons(title)[0].accessibilityPerformPress(), "Could not press \(title)")
        }
        func pressRow(_ title: String, _ transcript: SelectableTranscript) {
            let event = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                           eventNumber: 0, clickCount: 1, pressure: 1)!
            let menu = transcript.menu(for: event)!
            precondition(menu.items.map(\.title) == ["Copy", "Correct", "Delete"])
            menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
        }
        func choose(_ text: String, in transcript: SelectableTranscript) {
            transcript.setSelectedRange((transcript.string as NSString).range(of: text))
            typeKey(36, "\r", in: transcript, window: window)
        }
        func doubleClick(_ text: String, in transcript: SelectableTranscript) {
            let range = (transcript.string as NSString).range(of: text)
            let rect = transcript.firstRect(forCharacterRange: NSRange(location: range.location, length: 1), actualRange: nil)
            let point = window.convertPoint(fromScreen: CGPoint(x: rect.midX, y: rect.midY))
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1)!
            }
            window.makeFirstResponder(transcript)
            window.postEvent(event(.leftMouseUp), atStart: true)
            transcript.mouseDown(with: event(.leftMouseDown))
        }
        func replacementEditor() -> NSTextView {
            runLoop {
                frame.layoutSubtreeIfNeeded()
                return (window.firstResponder as? NSTextView)?.isFieldEditor == true
            }
            return window.firstResponder as! NSTextView
        }
        runLoop { row(entry.text) != nil && row(other.text) != nil }
        try screenshot("idle-narrow")
        let text = row(entry.text)!, second = row(other.text)!
        precondition(window.makeFirstResponder(text))
        RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        try screenshot("focus-narrow")
        pressRow("Correct", text)
        runLoop { text.choosingWords && window.firstResponder === text }
        try screenshot("choose-narrow")
        press("Cancel")
        runLoop { !text.correcting }
        pressRow("Correct", text)
        runLoop { text.choosingWords }
        pressRow("Correct", second)
        runLoop { !text.correcting && second.choosingWords && window.firstResponder === second }
        typeKey(53, "\u{1b}", in: second, window: window)
        runLoop { !second.correcting && controller.isSearchingHistory }

        pressRow("Correct", text)
        runLoop { text.choosingWords && window.firstResponder === text }
        text.moveWordRightAndModifySelection(nil)
        text.moveWordRightAndModifySelection(nil)
        typeKey(36, "\r", in: text, window: window)
        var editor = replacementEditor()
        precondition(liveButtons("Save").first?.isEnabled == false)
        precondition(text.highlight.map { (entry.text as NSString).substring(with: $0) } == "juniper hill")
        editor.insertText("Juniper Hill", replacementRange: editor.selectedRange())
        runLoop { liveButtons("Save").first?.isEnabled == true }
        try screenshot("edit-narrow")
        typeKey(53, "\u{1b}", in: editor, window: window)
        runLoop { !text.correcting && controller.isSearchingHistory }
        precondition(controller.historyEntry(at: 0) == entry && controller.wordDictionary.isEmpty)

        pressRow("Correct", text)
        runLoop { text.choosingWords && window.firstResponder === text }
        choose("juniper hill", in: text)
        editor = replacementEditor()
        editor.insertText("Juniper Hill", replacementRange: editor.selectedRange())
        window.makeFirstResponder(nil)
        precondition(controller.historyEntry(at: 0) == entry && controller.wordDictionary.isEmpty)
        let unlockCorrection = lockHistory(in: scratch)
        press("Save")
        runLoop { polish("juniper hill", dictionary: controller.wordDictionary) == "Juniper Hill" }
        precondition(text.correcting && controller.historyEntry(at: 0) == entry)
        try screenshot("partial-save-narrow")
        unlockCorrection()
        press("Save")
        let corrected = "Juniper Hill needs the resume."
        runLoop { controller.historyEntry(at: 0)?.text == corrected && row(corrected) != nil }
        precondition(polish("juniper hill", dictionary: controller.wordDictionary) == "Juniper Hill")

        let revised = row(corrected)!
        doubleClick("resume", in: revised)
        editor = replacementEditor()
        editor.insertText("résumé", replacementRange: editor.selectedRange())
        typeKey(36, "\r", in: editor, window: window)
        runLoop { controller.historyEntry(at: 0)?.text == "Juniper Hill needs the résumé." && row(other.text) != nil }

        let stale = row(other.text)!
        pressRow("Correct", stale)
        runLoop { stale.choosingWords && window.firstResponder === stale }
        choose("resume", in: stale)
        editor = replacementEditor()
        editor.insertText("transcript", replacementRange: editor.selectedRange())
        let external = Library(directory: scratch)
        _ = external.load()
        precondition(external.change(other, text: "Review the updated resume tomorrow."))
        press("Save")
        runLoop { stale.correcting && !stale.choosingWords }
        precondition(external.page(at: 0).contains { $0.text == "Review the updated resume tomorrow." }
                     && !controller.wordDictionary.contains { $0.text == "transcript" })
        try screenshot("stale-narrow")
        press("Cancel")
        runLoop { !stale.correcting }
        controller.isSearchingHistory = false
        runLoop {
            frame.layoutSubtreeIfNeeded()
            return scrollViews(in: frame).count == 1
        }
        print("History corrections: Correct, Cancel and Save at 580 pt; double-click, multiword selection, Return, Escape, blur, partial save and stale write passed")
        try screenshot("before-delete-narrow")
        pressRow("Delete", transcript(in: frame) as! SelectableTranscript)
        runLoop { controller.historyCount == 1 }
        precondition(controller.pendingTranscriptDeletion != nil
                     && allHistory(in: scratch).first?.text == "Review the updated resume tomorrow.")
        // Capture the settled footer, not the transparent first frame of its transition.
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        try screenshot("delete-narrow")
        controller.undoPendingDeletion()
        runLoop { controller.historyCount == 2 && transcripts(in: frame).count >= 2 }
        let choosing = transcripts(in: frame).compactMap { $0 as? SelectableTranscript }
            .first { $0.string == "Review the updated resume tomorrow." }!
        pressRow("Correct", choosing)
        runLoop { choosing.choosingWords }
        choose("Review", in: choosing)
        let retainedDraft = replacementEditor()
        retainedDraft.insertText("Check", replacementRange: retainedDraft.selectedRange())
        pressRow("Delete", transcript(in: frame) as! SelectableTranscript)
        runLoop { controller.historyCount == 1 && liveButtons("Save").first?.isEnabled == true }
        press("Save")
        runLoop { controller.historyEntry(at: 0)?.text == "Check the updated resume tomorrow." }
        controller.undoPendingDeletion()
        precondition(controller.historyCount == 2)
        print("History Delete: context menu, grouped Undo and unsaved correction across adjacent deletion passed")
    }

    private static func checkRecorder(in directory: URL) throws {
        let recorderDirectory = directory.appendingPathComponent("recorder", isDirectory: true)
        try FileManager.default.createDirectory(at: recorderDirectory, withIntermediateDirectories: true)
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let display = CGRect(x: -1220, y: 900, width: 1360, height: 768)
        let quartz = CGRect(x: -1100, y: -650, width: 460, height: 350)
        let focus = RecorderPanelController.appKitFrame(for: quartz, primary: primary)
        precondition(focus == CGRect(x: -1100, y: 1200, width: 460, height: 350) && display.contains(focus))
        let left = CGRect(x: display.minX, y: display.maxY - 32, width: 578, height: 32)
        let right = CGRect(x: -434, y: display.maxY - 32, width: 574, height: 32)
        let geometries: [(String, RecorderPanelGeometry)] = [
            ("notched", .init(screen: display, safeTop: 32, left: left, right: right)),
            ("plain", .init(screen: display, safeTop: 32, left: .zero, right: .zero))
        ]
        precondition(geometries[0].1.centerX == -538 && geometries[1].1.centerX == -540
                     && geometries[0].1.earHeight == 32 && geometries[1].1.earHeight == 28
                     && geometries[0].1.width == 300 && geometries[1].1.width == 300
                     && geometries.allSatisfy { $0.1.frame.maxY == display.maxY })
        try checkRecorderTransitions(in: recorderDirectory, geometries: geometries)
        let microphone = "Studio Display Microphone with a Very Long Name, East Wing Conference Room"
        let longName = "AlexandriaCassandraWeatherington"
        let icon = NSImage(systemSymbolName: "text.alignleft", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(paletteColors: [.init(white: 0.94, alpha: 1)]))!
        let states: [(String, RecorderPanelState)] = [
            ("listening", .listening), ("transcribing", .transcribing), ("getting-ready", .gettingReady), ("pasted", .pasted(icon)),
            ("copied", .copied), ("missed", .missed(18)), ("clipboard-replaced", .missed(nil)),
            ("learned", .learned(["Quorra"])), ("learned-two", .learned(["Quorra", "Cloudflare"])),
            ("learned-long", .learned([longName])), ("learned-two-long", .learned([longName, longName + "Junior"])),
            ("learned-three", .learned(["Quorra", "Cloudflare", "GitHub"])), ("no-sound", .noSound(microphone)),
            ("problem", .problem("Couldn’t start the microphone.", action: "Settings")),
            ("permission", .problem("Allow microphone access.", action: "Settings")),
            ("disconnected", .problem(RecorderIssue.microphoneDisconnected.statusMessage, action: "Settings")),
            ("unsent-history", .problem("Text wasn’t sent.", action: "History")),
            ("unsent-copy", .problem("Text wasn’t sent.", action: "Copy")),
            ("model-retry", .problem("Couldn’t prepare the model.", action: "Retry")),
            ("model-downloading", .problem(RecorderIssue.modelDownloading(38).statusMessage, action: nil)),
            ("recognition-recovery", .problem(RecorderIssue.recognitionFailed(saved: true).statusMessage, action: "History")),
            ("recognition-failure", .problem(RecorderIssue.recognitionFailed(saved: false).statusMessage, action: nil))
        ]
        let scratch = recorderDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let controller = AppController(libraryDirectory: scratch.appendingPathComponent("actions"), isRender: true)
        controller.onboarding.setCompleteForFixture(true)
        var clipboardCount = 18
        var opened: [RecorderIssue] = []
        let presenter = RecorderPanelController(controller: controller) { opened.append($0) }
        controller.phaseDidChange = { [weak presenter] in presenter?.update(for: $0) }
        controller.recorderDidDismiss = { [weak presenter] in presenter?.retract() }
        do {
            let second = RecorderPanelGeometry(screen: primary)
            var destination = geometries[0].1
            let view = presenter.prepareOffscreen(destination, destination: { destination }) { clipboardCount }
            let panel = view.window!
            view.reduceMotion = false
            var firstDrawMs = 0.0
            var firstBitmap: NSBitmapImageRep?
            controller.checkRecorderMeterFixture { start in
                precondition(view.state == .listening && view.elapsed == 11.98)
                precondition(panel.frame == geometries[0].1.frame)
                let bitmap = recorderBitmap(view)
                firstDrawMs = (ContinuousClock.now - start) / .milliseconds(1)
                let leftEar = Int((view.bounds.width - view.geometry.cutoutWidth) / 2 * 2)
                let midEar = Int(view.geometry.earHeight)
                precondition((0..<leftEar).contains { x in
                    (midEar-5..<midEar+5).contains { y in (bitmap.colorAt(x: x, y: y)?.redComponent ?? 0) > 0.7 }
                })
                firstBitmap = bitmap
                destination = second
            }
            try firstBitmap!.representation(using: .png, properties: [:])!.write(
                to: recorderDirectory.appendingPathComponent("first-audio-frame.png"))
            precondition(view.state == .hidden && panel.frame == second.frame && view.window === panel)
            destination = geometries[0].1
            controller.phase = .inserted(.copied)
            precondition(view.state == .copied && panel.frame == destination.frame && view.window === panel)
            controller.phase = .starting
            print("Recorder placement: same panel followed focus A → B at stop and B → A at outcome")
            print(String(format: "Recorder first meter to actual offscreen bitmap: %.2f ms (no display presentation)", firstDrawMs))
        }
        for (name, geometry) in geometries {
            let view = presenter.prepareOffscreen(geometry) { clipboardCount }
            for reduce in [false, true] {
                view.reduceMotion = reduce
                view.increaseContrast = false
                for (stateName, state) in states {
                    view.hideImmediately()
                    view.stillOwnsCopy = state == .missed(18)
                    view.level = 0.80
                    view.elapsed = 11
                    if state.isTranscribing || state == .copied || state == .pasted(icon) {
                        view.present(.listening, at: 0)
                        view.advance(to: 0.5)
                        view.elapsed = 14
                        view.present(.transcribing, at: 1)
                        view.advance(to: 1.4)
                    }
                    view.present(state, at: 1.5)
                    if state == .listening, geometry.cutoutWidth > 0 {
                        let frame = recorderBitmap(view)
                        let scale = CGFloat(frame.pixelsWide) / view.bounds.width
                        let edge = Int((view.bounds.midX - geometry.cutoutWidth / 2) * scale)
                        let mid = Int(geometry.earHeight / 2 * scale)
                        precondition(frame.colorAt(x: edge - 1, y: mid)!.alphaComponent > 0.8)
                        precondition(frame.colorAt(x: edge - Int(4 * scale), y: mid)!.redComponent > 0.7)
                    }
                    view.advance(to: 1.9)
                    if stateName == "learned-long" { precondition(view.spokenLabel == "Learned \(longName)") }
                    if stateName == "learned-two-long" { precondition(view.spokenLabel == "Learned 2 words") }
                    if stateName == "learned-three" { precondition(view.spokenLabel == "Learned 3 words") }
                    let bitmap = recorderBitmap(view)
                    if geometry.cutoutWidth > 0 {
                        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
                        let x = Int((view.bounds.midX - geometry.cutoutWidth / 2 + 2) * scale)
                        let y = Int((geometry.earHeight - 2) * scale)
                        let corner = bitmap.colorAt(x: x, y: y)
                        precondition(corner?.alphaComponent == 1 && corner?.redComponent == 0)
                    }
                    let suffix = reduce ? "-reduced" : ""
                    try bitmap.representation(using: .png, properties: [:])!.write(
                        to: recorderDirectory.appendingPathComponent("\(name)-\(stateName)\(suffix).png"))
                }
            }
        }
        let recordingIcon = MenuBar.recordingImage
        let pixels = CGRect(x: 0, y: 0, width: recordingIcon.size.width * 2, height: recordingIcon.size.height * 2)
        let iconBitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: iconBitmap)
        recordingIcon.draw(in: pixels)
        NSGraphicsContext.restoreGraphicsState()
        precondition(recordingIcon.isTemplate && iconBitmap.colorAt(x: 19, y: 16)?.alphaComponent == 0
                     && iconBitmap.colorAt(x: 19, y: 3)?.alphaComponent == 1)
        try iconBitmap.representation(using: .png, properties: [:])!.write(
            to: recorderDirectory.appendingPathComponent("menu-bar-recording.png"))
        let motion = presenter.prepareOffscreen(geometries[1].1) { clipboardCount }
        motion.hideImmediately()
        motion.reduceMotion = false
        motion.increaseContrast = false
        motion.level = 0.85
        motion.present(.listening, at: 0)
        for (state, start, frames) in [(RecorderPanelState.transcribing, 0.5, [0.0, 0.075, 0.15, 0.45, 0.75]),
                                       (.copied, 1.5, [0.035, 0.10, 0.20])] {
            motion.present(state, at: start)
            for (index, elapsed) in frames.enumerated() {
                motion.advance(to: start + elapsed)
                try recorderBitmap(motion).representation(using: .png, properties: [:])!.write(
                    to: recorderDirectory.appendingPathComponent("motion-\(Int(start))-\(index).png"))
            }
        }

        presenter.retract()
        let view = presenter.prepareOffscreen(geometries[0].1) { clipboardCount }
        view.reduceMotion = false

        controller.phase = .ready
        controller.showRecorderLearningFixture()
        view.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
        let center = CGPoint(x: view.button.frame.midX, y: view.button.frame.midY)
        precondition(view.state == .learned(["Brynlow"]) && view.button.accessibilityLabel() == "Undo")
        precondition(!presenter.offscreenLetsPointerThrough(at: center))
        for sample in [CGPoint(x: 28, y: 14), CGPoint(x: 115, y: center.y), CGPoint(x: center.x, y: center.y + 15),
                       CGPoint(x: view.button.frame.minX + 1, y: view.button.frame.minY + 1)] {
            precondition(presenter.offscreenLetsPointerThrough(at: sample))
        }
        view.button.performClick(nil)
        precondition(controller.learnedNotice == nil && controller.wordDictionary.isEmpty
                     && presenter.offscreenLetsPointerThrough(at: center))
        for issue in [RecorderIssue.recordingStartFailed, .microphonePermissionRequired, .accessibilityPermissionRequired, .microphoneDisconnected] {
            controller.phase = .error(issue)
            view.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
            precondition(view.button.accessibilityLabel() == "Settings")
            precondition(!presenter.offscreenLetsPointerThrough(at: CGPoint(x: view.button.frame.midX, y: view.button.frame.midY)))
            view.button.performClick(nil)
            precondition(opened.last == issue && view.state == .hidden)
        }
        controller.phase = .error(.recognitionFailed(saved: true))
        view.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
        precondition(view.button.accessibilityLabel() == "History")
        view.button.performClick(nil)
        precondition(opened.last == .recognitionFailed(saved: true) && view.state == .hidden)
        for issue in [RecorderIssue.noSpeechDetected, .generic("Couldn’t finish the dictation."), .recognitionFailed(saved: false)] {
            controller.phase = .error(issue)
            view.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
            precondition(view.button.isHidden && !view.button.isAccessibilityElement()
                         && view.spokenLabel == issue.statusMessage && presenter.offscreenLetsPointerThrough(at: center))
        }
        for reduce in [false, true] {
            view.reduceMotion = reduce
            controller.phase = .transcribing
            controller.phase = .error(.noSpeechDetected)
            let start = ProcessInfo.processInfo.systemUptime
            precondition(presenter.offscreenAnimationIsActive(at: start + 0.4) == !reduce)
            precondition(!presenter.offscreenAnimationIsActive(at: start + 0.75))
            controller.phase = .ready
            let exit = ProcessInfo.processInfo.systemUptime
            precondition(presenter.offscreenAnimationIsActive(at: exit + 0.02))
            precondition(!presenter.offscreenAnimationIsActive(at: exit + 0.25) && view.window?.isVisible == false)
        }
        view.reduceMotion = false
        controller.showRecorderMissFixture(clipboardCount: clipboardCount)
        precondition(view.stillOwnsCopy && presenter.offscreenLetsPointerThrough(at: center))
        clipboardCount += 1
        runLoop { !view.stillOwnsCopy }
        let monitor = GlobalHotkeyMonitor(controller: controller)
        func escape(modifiers: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                             windowNumber: 0, context: nil, characters: "\u{1b}",
                             charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        }
        precondition(!monitor.handleEscape(escape(modifiers: .shift)))
        precondition(view.state == .missed(18) && view.accessibilityLabel() == "Didn't land.")
        let plainEscape = escape(modifiers: [])
        precondition(!monitor.handleEscape(plainEscape, passive: true))
        precondition(view.state == .hidden && !view.isAccessibilityElement() && panelIgnoresMouse(view))
        controller.phase = .inserted(.notLanded)
        controller.phase = .starting
        precondition(view.state == .hidden)
        controller.onboarding.setCompleteForFixture(false)
        precondition(!monitor.handleEscape(plainEscape) && controller.phase == .starting)
        controller.onboarding.setCompleteForFixture(true)
        for active in [RecordingPhase.starting, .recording, .transcribing] {
            controller.phase = active
            precondition(!monitor.handleEscape(plainEscape, passive: true) && controller.phase == active)
            precondition(monitor.handleEscape(plainEscape) && controller.phase == .cancellingStart && view.state == .hidden)
            precondition(!monitor.handleEscape(plainEscape))
        }
        controller.phase = .ready
        precondition(!monitor.handleEscape(plainEscape))
        print("Recorder hit-through and Escape: actions, clipboard revocation, passive dismissal, active consumption, idle and onboarding scope passed")
        checkRecordingWhilePreparing(in: scratch, geometry: geometries[0].1, escape: plainEscape)
        checkLongRecordingKeptEarly(in: scratch)

        var completion: Result<Void, Error>?
        Task { @MainActor in
            do {
                let fixtureDirectory = scratch
                try await checkRecorderStorage(in: fixtureDirectory)
                let input = AudioInputDevice(audioObjectID: 1, uid: "silent", name: microphone,
                                             transportType: kAudioDeviceTransportTypeBuiltIn)
                controller.audioInput.setFixtureDevices([input], defaultDeviceID: input.audioObjectID)
                await controller.runRecorderRecognitionFixture(samples: Array(repeating: 0, count: 24_000)) { _ in preconditionFailure("Silent samples reached recognition") }
                precondition(controller.phase == .error(.noSound(microphone)) && view.spokenLabel == "No sound from \(microphone).")
                view.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
                precondition(view.button.accessibilityLabel() == "Change" && view.canHitButton)
                view.button.performClick(nil)
                precondition(opened.last == .noSound(microphone) && view.state == .hidden)
                var openedSettings = false
                AppDelegate.routeRecorderAction(.noSound(microphone), controller: controller) { openedSettings = $0 }
                precondition(openedSettings)
                for samples: [Float] in [[], [0.25]] {
                    await controller.runRecorderRecognitionFixture(samples: samples) { _ in
                        precondition(!samples.isEmpty)
                        return ""
                    }
                    precondition(controller.phase == .error(.noSpeechDetected))
                }
                controller.modelSetup = .failed
                await controller.startRecording()
                view.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
                precondition(view.state == .problem("Couldn’t prepare the model.", action: "Retry"))
                view.button.performClick(nil)
                precondition(controller.phase == .ready && controller.modelSetup == .preparing && view.state == .hidden)
                print("Recorder model recovery: Retry starts local preparation with the recorder idle")

                let problems: [RecordingPhase] = [.inserted(.copied), .inserted(.pasted), .inserted(.notLanded),
                                                  .error(.recordingStartFailed), .error(.microphoneDisconnected),
                                                  .error(.noSound(microphone)), .error(.noSpeechDetected)]
                let deadlines = problems.enumerated().map { index, phase in
                    let fixture = AppController(libraryDirectory: fixtureDirectory.appendingPathComponent(String(index)), isRender: true)
                    fixture.phase = phase
                    return fixture
                }
                let learning = AppController(libraryDirectory: fixtureDirectory.appendingPathComponent("learning"), isRender: true)
                learning.phase = .inserted(.pasted)
                learning.showRecorderLearningFixture()
                precondition(learning.phase == .inserted(.pasted) && learning.learnedNotice != nil)
                let cancelled = AppController(libraryDirectory: fixtureDirectory.appendingPathComponent("cancelled-learning"), isRender: true)
                cancelled.phase = .starting
                cancelled.showRecorderLearningFixture()
                precondition(!cancelled.canUndoLearnedCorrection)
                try await Task.sleep(for: .milliseconds(800))
                precondition(zip(deadlines, problems).allSatisfy { $0.phase == $1 })
                try await Task.sleep(for: .milliseconds(350))
                precondition(deadlines.prefix(2).allSatisfy { $0.phase == .ready })
                precondition(deadlines.last?.phase == .error(.noSpeechDetected))
                cancelled.cancelRecording()
                precondition(cancelled.phase == .cancellingStart && !cancelled.canUndoLearnedCorrection)
                cancelled.finishRecorderCancellationFixture()
                try await Task.sleep(for: .milliseconds(650))
                precondition(deadlines.last?.phase == .ready && deadlines[2].phase == .inserted(.notLanded))
                try await Task.sleep(for: .seconds(4.9))
                precondition(learning.phase == .ready && learning.learnedNotice != nil)
                let menu = MenuBar(controller: cancelled)
                menu.menuNeedsUpdate(menu.menu)
                let undo = menu.menu.item(withTitle: "Undo Learned Correction")!
                precondition(undo.keyEquivalent.isEmpty && cancelled.canUndoLearnedCorrection)
                menu.menu.performActionForItem(at: menu.menu.index(of: undo))
                precondition(cancelled.wordDictionary.isEmpty && !cancelled.canUndoLearnedCorrection)
                cancelled.phase = .starting
                cancelled.cancelRecording()
                cancelled.finishRecorderCancellationFixture()
                menu.menuNeedsUpdate(menu.menu)
                precondition(menu.menu.item(withTitle: "Undo Learned Correction") == nil)
                try await Task.sleep(for: .milliseconds(550))
                precondition(learning.learnedNotice == nil
                             && zip(deadlines.dropFirst(2).dropLast(), problems.dropFirst(2).dropLast()).allSatisfy { $0.phase == $1 })
                try await Task.sleep(for: .seconds(1))
                precondition(deadlines.allSatisfy { $0.phase == .ready })
                let reset = await controller.runDelayedPhaseResetIntegrationCheck()
                precondition(reset)
                print("Recorder deadlines: 1 s success, 1.65 s silence, 6 s learning after overlap, 8 s problem/miss, and superseded timeout passed")
                completion = .success(())
            } catch {
                completion = .failure(error)
            }
        }
        runLoop(timeout: 12) { completion != nil }
        try completion!.get()
    }

    private static func checkLongRecordingKeptEarly(in directory: URL) {
        enum Outcome: String, CaseIterable { case success, failure, cancelled, historyOff }
        for outcome in Outcome.allCases {
            let service = TextInsertionService(isOffscreen: true)
            service.insertFixture = { _ in .init(landing: .landed) }
            let container = directory.appendingPathComponent("long-\(outcome.rawValue)")
            let controller = AppController(libraryDirectory: container, isRender: true, insertionService: service)
            controller.permissions.setFixture(microphone: .authorized, accessibility: true)
            let recordings = Library(directory: container).recordingsDirectory
            func wavs() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: recordings.path)) ?? []).filter { $0.hasSuffix(".wav") }.count }
            var keptWhileTranscribing = false
            var finished = false
            Task {
                await controller.runRecorderRecognitionFixture(samples: Array(repeating: 0.25, count: 16_000 * 31)) { _ in
                    keptWhileTranscribing = wavs() == 1
                    switch outcome {
                    case .success: return "A long dictation."
                    case .failure: throw RecorderIssue.modelUnavailable
                    case .cancelled: throw CancellationError()
                    case .historyOff:
                        controller.setHistoryRetention(.never, defaults: UserDefaults(suiteName: "render-long-recording")!)
                        throw RecorderIssue.modelUnavailable
                    }
                }
                finished = true
            }
            runLoop { finished }
            precondition(finished && keptWhileTranscribing)
            precondition(controller.recognitionRecordings.count == (outcome == .failure ? 1 : 0)
                         && wavs() == (outcome == .failure ? 1 : 0))
            precondition(controller.historyCount == (outcome == .success ? 1 : 0))
            if outcome == .failure { precondition(controller.phase == .error(.recognitionFailed(saved: true))) }
            if outcome == .historyOff { precondition(controller.phase != .error(.recognitionFailed(saved: true))) }
        }
        print("Long recording: kept while transcribing, removed on success, cancel and history off, kept once on failure passed")
    }

    private static func checkRecordingWhilePreparing(in directory: URL, geometry: RecorderPanelGeometry, escape: NSEvent) {
        enum Outcome: String, CaseIterable { case success, failure, cancelled }
        for outcome in Outcome.allCases {
            let service = TextInsertionService(isOffscreen: true)
            service.insertFixture = { _ in .init(landing: .landed) }
            let container = directory.appendingPathComponent(outcome.rawValue)
            let controller = AppController(libraryDirectory: container, isRender: true, insertionService: service)
            controller.onboarding.setCompleteForFixture(true)
            controller.permissions.setFixture(microphone: .authorized, accessibility: true)
            let presenter = RecorderPanelController(controller: controller) { _ in preconditionFailure("Unexpected action") }
            let view = presenter.prepareOffscreen(geometry) { 0 }
            controller.phaseDidChange = { [weak presenter] in presenter?.update(for: $0) }
            let preparation = StopSignal()
            controller.prepareModelFixture = { _ in
                await preparation.wait()
                if outcome == .failure { throw RecorderIssue.modelUnavailable }
                return true
            }
            var transcriptions = 0
            controller.trialSpeechFixture = {
                precondition(view.state == .transcribing)
                transcriptions += 1
                return "Recorded before the model was ready."
            }
            controller.beginOnboardingSetup()
            precondition(controller.phase == .ready && controller.modelSetup == .preparing)
            Task { await controller.startRecording() }
            runLoop { controller.phase == .recording }
            controller.stopRecording()
            precondition(view.state == .transcribing)
            runLoop(timeout: 4) { view.state == .gettingReady }
            precondition(controller.statusText == "Transcribing locally…" && transcriptions == 0)
            if outcome == .cancelled {
                precondition(GlobalHotkeyMonitor(controller: controller).handleEscape(escape))
                runLoop(timeout: 0.25) { controller.phase == .ready }
                precondition(controller.modelSetup == .preparing && !controller.waitingForModel && view.state == .hidden)
            }
            preparation.fire()
            switch outcome {
            case .success:
                runLoop { controller.phase == .inserted(.pasted) }
                precondition(transcriptions == 1 && controller.historyCount == 1)
            case .failure:
                runLoop { controller.phase == .error(.recognitionFailed(saved: true)) }
                precondition(transcriptions == 0 && controller.recognitionRecordings.count == 1 && view.state.action == "History")
                let failed = controller.recognitionRecordings[0]
                let wav = Library(directory: container).recordingsDirectory.appendingPathComponent("\(failed.id.uuidString).wav")
                precondition(FileManager.default.fileExists(atPath: wav.path))
                let recovered = "Recovered the failed dictation."
                controller.retryRecognitionFixture = { _ in recovered }
                runLoop { controller.canRetryRecognition }
                controller.retryRecognition(failed)
                runLoop { controller.retryingRecording == nil }
                precondition(controller.historyEntry(at: 0)?.text == recovered && controller.recognitionRecordings.isEmpty)
                precondition(!FileManager.default.fileExists(atPath: wav.path))
            case .cancelled:
                runLoop { controller.modelSetup == .ready }
                precondition(controller.phase == .ready && transcriptions == 0
                             && controller.historyCount == 0 && controller.recognitionRecordings.isEmpty)
            }
        }
        print("Recording during model preparation: delayed hint, transcription, audio kept on failure and removed on successful retry, and prompt Escape passed")
    }

    private static func panelIgnoresMouse(_ view: RecorderPanelView) -> Bool {
        view.window?.ignoresMouseEvents == true && view.button.isHidden
    }

    private static func checkRecorderTransitions(in directory: URL, geometries: [(String, RecorderPanelGeometry)]) throws {
        let controller = AppController(libraryDirectory: directory, isRender: true)
        controller.onboarding.setCompleteForFixture(true)
        let presenter = RecorderPanelController(controller: controller) { _ in preconditionFailure("Unexpected action") }
        controller.phaseDidChange = { [weak presenter] in presenter?.update(for: $0) }
        let monitor = GlobalHotkeyMonitor(controller: controller)
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                     context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                     isARepeat: false, keyCode: 53)!
        var clock = 0.0
        for (display, geometry) in geometries {
            let view = presenter.prepareOffscreen(geometry, clock: { clock }) { 0 }
            for reduced in [false, true] {
                view.reduceMotion = reduced
                let prefix = "frames-\(display)-\(reduced ? "reduced" : "motion")"
                func frame(_ label: String, at time: Double) throws -> NSBitmapImageRep {
                    clock = time
                    _ = view.advance(to: time)
                    let image = recorderBitmap(view)
                    try image.representation(using: .png, properties: [:])!.write(
                        to: directory.appendingPathComponent("\(prefix)-\(label).png"))
                    return image
                }
                func pixel(_ image: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> NSColor {
                    image.colorAt(x: Int(x * 2), y: Int(y * 2))!
                }
                func light(_ image: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> CGFloat {
                    let color = pixel(image, x: x, y: y)
                    return color.redComponent * color.alphaComponent
                }
                let y = geometry.earHeight / 2
                let baseLeft = (view.bounds.width - geometry.width) / 2
                let cutoutEdge = (view.bounds.width - geometry.cutoutWidth) / 2
                for (name, stop) in [("quick", 0.024), ("settled", 0.5)] {
                    view.hideImmediately()
                    view.present(.listening, at: 0)
                    let beforeStop = try frame("\(name)-listening", at: stop)
                    view.present(.transcribing, at: stop)
                    let stopped = try frame("\(name)-stop", at: stop + 0.025)
                    view.present(.silence, at: stop + 0.025)
                    let early = try frame("\(name)-silence-035", at: stop + 0.060)
                    let middle = try frame("\(name)-silence-105", at: stop + 0.130)
                    let notice = try frame("\(name)-silence-rest", at: stop + 0.325)
                    precondition(view.button.isHidden && view.spokenLabel == RecorderIssue.noSpeechDetected.statusMessage)
                    if name == "settled" {
                        if geometry.cutoutWidth > 0 { precondition(light(middle, x: cutoutEdge - 2, y: y) == 0) }
                        if !reduced {
                            // No ripple or timer jump in the first frames after a warmed stop.
                            precondition((13..<44).allSatisfy {
                                let x = baseLeft + CGFloat($0)
                                return light(beforeStop, x: x, y: y) == light(stopped, x: x, y: y)
                            })
                        }
                    } else if geometry.cutoutWidth > 0 {
                        let x = cutoutEdge - 4
                        let levels = [beforeStop, stopped, early, middle, notice].map { light($0, x: x, y: y) }
                        precondition(levels[0] > 0.7 && zip(levels, levels.dropFirst()).allSatisfy { $0 >= $1 }
                                     && levels.last == 0)
                    }
                }

                func showNoSpeech() {
                    view.hideImmediately()
                    view.level = 0.8
                    view.elapsed = 14
                    view.present(.listening, at: 2)
                    view.advance(to: 2.5)
                    view.present(.transcribing, at: 2.5)
                    view.advance(to: 3)
                    view.present(.silence, at: 3)
                }
                showNoSpeech()
                let start = try frame("no-speech-000", at: 3)
                let midTransition = try frame("no-speech-100", at: 3.1)
                let settled = try frame("no-speech-250", at: 3.25)
                let shake = try frame("no-speech-500", at: 3.5)
                let rest = try frame("no-speech-rest", at: 3.75)
                precondition((settled.tiffRepresentation == shake.tiffRepresentation) == reduced)
                precondition(pixel(start, x: baseLeft - 20, y: y).alphaComponent == 0
                             && pixel(rest, x: baseLeft - 20, y: y).alphaComponent == 1
                             && pixel(rest, x: view.bounds.midX, y: geometry.earHeight + 1).alphaComponent == 0)
                showNoSpeech()
                view.advance(to: 3.1)
                view.present(.hidden, at: 3.1)
                precondition(recorderBitmap(view).tiffRepresentation == midTransition.tiffRepresentation)

                controller.phase = .starting
                clock = 10
                controller.phase = .recording
                view.level = 0.65
                view.elapsed = 12
                let listening = try frame("cancel-before", at: 10.5)
                precondition(monitor.handleEscape(escape) && controller.phase == .cancellingStart)
                precondition(view.state == .hidden && !view.isAccessibilityElement() && panelIgnoresMouse(view))
                let first = try frame("cancel-000", at: 10.5)
                precondition(listening.representation(using: .png, properties: [:]) == first.representation(using: .png, properties: [:]))
                let middle = try frame("cancel-075", at: 10.575)
                let edge = pixel(middle, x: baseLeft + 4, y: y).alphaComponent
                precondition(reduced ? (0.35...0.65).contains(edge) : edge == 0)
                controller.finishRecorderCancellationFixture()
                controller.phase = .starting
                precondition(recorderBitmap(view).tiffRepresentation == middle.tiffRepresentation)
                controller.phase = .recording
                let reopening = try frame("cancel-reopen-000", at: 10.575)
                precondition(view.isAccessibilityElement() && view.spokenLabel == "Listening" && panelIgnoresMouse(view))
                precondition(light(reopening, x: baseLeft + 4, y: y) == 0)
                let reopened = try frame("cancel-reopen-rest", at: 10.9)
                precondition(view.state == .listening && light(reopened, x: baseLeft + 14.75, y: y) > 0.7)
                precondition(monitor.handleEscape(escape) && controller.phase == .cancellingStart)
                controller.finishRecorderCancellationFixture()
                controller.phase = .ready
                let end = try frame("cancel-finished", at: clock + 0.3)
                precondition(pixel(end, x: view.bounds.midX, y: y).alphaComponent == 0)
            }
        }
        print("Recorder frames: immediate Escape, uninterrupted exit, reopening, stable meter and no new cue on silence passed")
    }

    private static func checkRecorderStorage(in directory: URL) async throws {
        let text = "As spoken."
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let outcomes: [(TextInsertionService.Landing, InsertionOutcome)] =
            [(.landed, .pasted), (.unknown, .pasted), (.copied, .copied), (.notLanded, .notLanded)]
        for (landing, outcome) in outcomes {
            for retention in HistoryRetention.allCases {
                let container = directory.appendingPathComponent("\(landing.rawValue)-\(retention.rawValue)")
                let service = TextInsertionService(isOffscreen: true)
                let result = TextInsertionService.Result(landing: landing)
                service.insertFixture = { _ in result }
                let controller = AppController(libraryDirectory: container, isRender: true, insertionService: service)
                controller.onboarding.setCompleteForFixture(true)
                controller.permissions.setFixture(microphone: .notDetermined, accessibility: true)
                defaults.set(retention.rawValue, forKey: "HistoryRetention")
                controller.loadHistory(defaults: defaults)
                await controller.runRecorderInsertionFixture(text: text)
                let library = Library(directory: container)
                precondition(!FileManager.default.fileExists(atPath: library.recordingsDirectory.path))
                let entries = library.load()
                precondition(entries.count == (retention == .never ? 0 : 1))
                precondition(library.totals().values.first == .init(words: 2, seconds: 1, dictations: 1))
                precondition(controller.canPasteLastTranscript == (retention != .never))
                if let entry = entries.first {
                    precondition(entry.text == text && entry.outcome == outcome && entry.insertionTargetName == nil)
                }
            }
        }
        print("Dictation and reopened library: saved outcomes, totals, no WAVs, and Paste Last eligibility passed")
    }

    private static func recorderBitmap(_ view: NSView) -> NSBitmapImageRep {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2),
                                      pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private static func checkDiagnostics(in output: URL, defaults: UserDefaults) throws {
        let scratch = output.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let file = scratch.appendingPathComponent("diagnostics.jsonl")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let service = TextInsertionService(pasteboard: board, isOffscreen: true, defaults: defaults)
        let controller = AppController(libraryDirectory: scratch, isRender: true, insertionService: service, defaults: defaults)
        let secret = "Invented spoken phrase"
        controller.launch()
        controller.onboarding.setCompleteForFixture(true)
        controller.frontAppFixture = { (101, "example.front") }
        var posted = false
        service.postPasteFixture = {
            precondition(board.string(forType: .string) == secret)
            posted = true
            return 202
        }
        func rows(_ data: Data) throws -> [[String: Any]] {
            try data.split(separator: 0x0A).map { try JSONSerialization.jsonObject(with: Data($0)) as! [String: Any] }
        }
        func drain(_ diagnostics: Diagnostics) {
            var done = false
            Task { await diagnostics.drain(); done = true }
            runLoop { done }
        }

        Task { await controller.startRecording() }
        runLoop { controller.phase == .error(.microphonePermissionRequired) }
        controller.pasteLastTranscript(source: "fixture")
        controller.permissions.setFixture(microphone: .authorized, accessibility: true)
        controller.modelSetup = .ready
        var attempts = 0
        controller.trialSpeechFixture = {
            attempts += 1
            if attempts == 2 { throw NSError(domain: "example.inference", code: 197, userInfo: [NSLocalizedDescriptionKey: secret]) }
            return secret
        }
        Task { await controller.toggleRecording(source: "fixture") }
        runLoop { controller.phase == .recording }
        controller.stopRecording(source: "fixture")
        runLoop { posted }
        Task { await controller.toggleRecording(source: "fixture") }
        runLoop { controller.phase == .recording && controller.historyCount == 1 }
        controller.stopRecording(source: "fixture")
        runLoop { controller.recognitionRecordings.count == 1 }
        drain(controller.diagnostics)

        let data = try Data(contentsOf: file)
        let allRows = try rows(data)
        func event(_ row: [String: Any]) -> String? { row["event"] as? String }
        func dictationID(_ row: [String: Any]) -> String? { row["dictationID"] as? String }
        let historyID = controller.historyEntry(at: 0)!.id.uuidString
        let recoveryID = controller.recognitionRecordings[0].id.uuidString
        let first = allRows.filter { dictationID($0) == historyID }
        precondition(first.compactMap(event) == ["trigger", "firstFrame", "trigger", "stopOrCancel", "recorded",
                                                 "polished", "pasteTarget", "pastePosted", "pasteResult"])
        precondition(first[0]["frontPID"] as? Int == 101 && first[7]["frontPID"] as? Int == 202)
        precondition(first[7]["stopToPasteMs"] as? Int ?? -1 >= 0)
        precondition(first[8]["landing"] as? String == "unknown" && first[8]["clipboardRead"] as? Bool == true
                     && first[8]["fieldChanged"] is NSNull)
        let queued = allRows.filter { dictationID($0) == recoveryID && event($0) == "trigger" }
        precondition(queued.compactMap { $0["disposition"] as? String } == ["queued", "accepted", "accepted"])
        let rejected = allRows.first { $0["disposition"] as? String == "ignored" }!
        precondition(rejected["reason"] as? String == "microphonePermissionRequired"
                     && UUID(uuidString: dictationID(rejected)!) != nil && dictationID(rejected) != historyID)
        let ignoredPaste = allRows.first { $0["action"] as? String == "pasteLast" }!
        precondition(ignoredPaste["disposition"] as? String == "ignored" && ignoredPaste["dictationID"] is NSNull)
        let failure = allRows.first { dictationID($0) == recoveryID && event($0) == "failure" }!
        precondition(failure["domain"] as? String == "example.inference" && failure["code"] as? Int == 197
                     && failure["recordingSaved"] as? Bool == true)
        precondition(!String(decoding: data, as: UTF8.self).contains(secret))
        let launch = allRows.first!
        precondition(event(launch) == "launch" && launch["dictationID"] is NSNull)
        precondition(["time", "version", "build", "os", "chip", "model", "modelRevision"].allSatisfy { launch[$0] is String })

        let silence = scratch.appendingPathComponent("silence")
        let silent = AppController(libraryDirectory: silence, isRender: true)
        silent.audioInput.setFixtureDevices([.init(audioObjectID: 1, uid: "fixture", name: secret, transportType: 0)], defaultDeviceID: 1)
        var silenceDone = false
        Task {
            await silent.runRecorderRecognitionFixture(samples: Array(repeating: 0, count: 32_000)) { _ in
                preconditionFailure("Silent audio must not reach inference")
            }
            await silent.diagnostics.drain()
            silenceDone = true
        }
        runLoop { silenceDone }
        let silenceData = try Data(contentsOf: silence.appendingPathComponent("diagnostics.jsonl"))
        let silenceRows = try rows(silenceData)
        precondition(silenceRows.last?["appCase"] as? String == "noSound" && silenceRows.last?["safeDescription"] is NSNull)
        precondition(!String(decoding: silenceData, as: UTF8.self).contains(secret))

        let cap = 5 * 1024 * 1024
        let fixtureSize = 1024
        let compaction = scratch.appendingPathComponent("compaction")
        let compactedFile = compaction.appendingPathComponent("diagnostics.jsonl")
        try FileManager.default.createDirectory(at: compaction, withIntermediateDirectories: true)
        let filler = "{\"time\":\"2000-01-01T00:00:00.000Z\",\"event\":\"oldFixture\",\"dictationID\":null,\"padding\":\""
        let line = filler + String(repeating: "a", count: fixtureSize - filler.utf8.count - 3) + "\"}\n"
        try Data(String(repeating: line, count: cap / fixtureSize).utf8).write(to: compactedFile)
        let log = Diagnostics(directory: compaction)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        log.record("beforeCutoff", at: now - 86_401)
        log.record("atCutoff", at: now - 86_400)
        log.record("current", at: now)
        log.record("future", at: now + 1)
        var exported: Diagnostics.Export?
        Task { exported = await log.export(now: now) }
        runLoop { exported != nil }
        guard case .rows(let report) = exported else { preconditionFailure("Expected diagnostics rows") }
        precondition(report.contains("Rows: 2") && report.contains("atCutoff") && report.contains("current"))
        precondition(!report.contains("oldFixture") && !report.contains("beforeCutoff") && !report.contains("future"))
        let compacted = try Data(contentsOf: compactedFile)
        precondition(abs(compacted.count - cap / 2) < fixtureSize * 2 && compacted.last == 0x0A)
        let kept = try rows(compacted)
        precondition(kept.first?["event"] as? String == "oldFixture" && kept.suffix(4).compactMap(event)
                     == ["beforeCutoff", "atCutoff", "current", "future"])
        let compactFiles = try FileManager.default.contentsOfDirectory(atPath: compaction.path)
        precondition(compactFiles == ["diagnostics.jsonl"])

        let unreadableDirectory = scratch.appendingPathComponent("unreadable")
        let unreadableLog = Diagnostics(directory: unreadableDirectory)
        exported = nil
        Task { exported = await unreadableLog.export() }
        runLoop { exported != nil }
        guard case .empty = exported else { preconditionFailure("Missing diagnostics should be empty") }
        try FileManager.default.createDirectory(at: unreadableDirectory.appendingPathComponent("diagnostics.jsonl"),
                                                withIntermediateDirectories: true)
        exported = nil
        Task { exported = await unreadableLog.export() }
        runLoop { exported != nil }
        guard case .unreadable = exported else { preconditionFailure("Unreadable diagnostics must differ from empty") }

        var finished = false
        Task { await controller.shutdownTranscriptionEngineAndWait(); finished = true }
        runLoop { finished }
        print("Diagnostics: dictation identity, triggers, paste evidence, redaction, compaction and export passed")
    }

    private static func checkLearningLog(in output: URL, defaults: UserDefaults) throws {
        let scratch = output.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let service = TextInsertionService(isOffscreen: true, defaults: defaults)
        let controller = AppController(libraryDirectory: scratch, isRender: true, insertionService: service, defaults: defaults)
        let watch = service.corrections
        let log = LearningLog(directory: scratch, bundleID: "test.whispermax.editor", role: "AXTextArea")
        let pasted = "Please call Qworra today.", partial = "Please call Quor today.", edited = "Please call Quorra today."
        let caret = NSRange(location: pasted.utf16.count, length: 0)
        var field = "", focused: Int? = 0, readable = true, walks = 0
        func startWatch(with text: String) {
            field = text
            watch.start(pasted: pasted, selection: NSRange(location: 0, length: 0), log: log,
                        focus: { _ in focused }, permits: { _, _ in walks += 1; return true }, selected: { _, _ in caret },
                        value: { _, target, verify in
                precondition(target == focused)
                return readable ? AccessibilityRead.fullText(field, count: field.utf16.count + (verify != nil && field == pasted ? 1 : 0),
                                                             verify: verify, range: { nil }) : nil
            }, complete: controller.observeCorrection)
        }
        var now = ContinuousClock.now
        func settle(_ text: String) {
            field = text
            watch.readWatchedField(at: now + .milliseconds(1))
            now += .seconds(2) + .milliseconds(1)
            watch.readWatchedField(at: now)
        }

        focused = 1 // The pre-paste selection belonged to the editor before it remounted.
        startWatch(with: pasted)
        focused = nil
        watch.readWatchedField()
        focused = 2
        watch.readWatchedField() // Adopt the remounted field while its pasted span is still present.
        readable = false
        watch.readWatchedField()
        readable = true
        settle(partial)
        precondition(controller.learnedNotice?.pairs.map(\.preferred) == ["Quor"] && controller.wordDictionary.map(\.text) == ["Quor"])
        settle(edited)
        precondition(controller.learnedNotice?.pairs.map(\.preferred) == ["Quorra"] && controller.wordDictionary.map(\.text) == ["Quorra"])
        settle(pasted)
        precondition(controller.learnedNotice == nil && controller.wordDictionary.isEmpty)
        settle(edited)
        field = ""
        watch.readWatchedField()
        precondition(controller.wordDictionary.map(\.text) == ["Quorra"] && walks == 2)
        startWatch(with: edited) // The app already changed the paste before the watch could verify it.
        startWatch(with: pasted)
        let firstNotice = controller.learnedNotice
        settle(edited)
        precondition(firstNotice != nil && controller.learnedNotice === firstNotice)
        field = "Ask for follow-up changes" // A sent message leaves only the composer's placeholder.
        watch.readWatchedField()
        precondition(controller.learnedNotice === firstNotice && controller.wordDictionary.map(\.text) == ["Quorra"])
        watch.stop()
        controller.undoLearnedCorrection()
        startWatch(with: pasted)
        settle(partial)
        controller.undoLearnedCorrection()
        settle("Please call Qwora today.")
        precondition(controller.learnedNotice == nil && controller.wordDictionary.isEmpty)
        startWatch(with: pasted)
        settle(partial)
        watch.stop()

        let url = scratch.appendingPathComponent("learning-log.jsonl")
        let data = try String(contentsOf: url, encoding: .utf8)
        let rows = try data.split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
        precondition(rows.count == 5 && data.hasSuffix("\n"))
        precondition(rows.allSatisfy { $0["time"] is String && $0["role"] as? String == "AXTextArea"
            && $0["bundleID"] as? String == "test.whispermax.editor" })
        precondition(rows[0]["end"] as? String == "lost" && rows[0]["loss"] as? String == "spanLost" && rows[0]["settles"] as? Int == 4)
        precondition(rows[0]["failedReads"] as? Int == 2 && rows[0]["lastFailedStep"] as? String == "value")
        precondition(rows[1]["watch"] as? String == "spanMissing" && rows[1]["step"] as? String == "span" && rows[1]["foundAt"] is Int)
        precondition(rows.compactMap { $0["learned"] as? Int } == [1, 0, 0, 0] && rows[2]["known"] as? Int == 1
            && rows[2]["end"] as? String == "rewritten")
        precondition(rows[3]["end"] as? String == "undone" && rows[4]["blocked"] as? Int == 1)
        precondition([pasted, edited, "Qworra", "Quorra", "Quor"].allSatisfy { !data.contains($0) })
        print("Learning: remount, read retries, empty composer, sent message, settle, revert, Undo and text-free log passed")
    }

    private static func seedHistory(_ entries: AnyRandomAccessCollection<TranscriptEntry>, totals: [String: DailyTotal],
                                    in directory: URL) throws {
        let library = Library(directory: directory)
        library.load()
        var db: OpaquePointer?
        guard sqlite3_open_v2(directory.appendingPathComponent("history.sqlite3").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileWriteUnknown)
        }
        defer { sqlite3_close(db) }
        func text(_ value: String?) -> String {
            value.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" } ?? "NULL"
        }
        var sql = "BEGIN;"
        for entry in entries.reversed() {
            sql += "INSERT INTO history(id,body,created,duration,outcome,app,bundle,model) VALUES ("
            sql += [text(entry.id.uuidString), text(entry.text), String(entry.createdAt.timeIntervalSinceReferenceDate),
                    String(entry.duration), text(entry.outcome.rawValue), text(entry.insertionTargetName),
                    text(entry.insertionTargetBundleIdentifier), text(entry.modelName)].joined(separator: ",") + ");"
        }
        for (day, total) in totals {
            sql += "INSERT INTO totals VALUES (\(text(day)),\(total.words),\(total.seconds),\(total.dictations));"
        }
        guard sqlite3_exec(db, sql + "COMMIT;", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func allHistory(in directory: URL) -> [TranscriptEntry] {
        let library = Library(directory: directory)
        _ = library.load()
        return stride(from: 0, to: library.count, by: Library.pageSize).flatMap { library.page(at: $0) }
    }

    private static func totals(_ days: Int, now: Date, mockHistory: Bool) -> [String: DailyTotal] {
        let calendar = Calendar.current
        let format = Date.VerbatimFormatStyle(
            format: "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits)",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: calendar.timeZone, calendar: calendar
        )
        if mockHistory {
            let samples = [(0, 2_190), (1, 4_870), (2, 212), (3, 647), (4, 2_104), (days - 1, 48)]
                + (days > 365 ? [(34, 48)] : [])
            return Dictionary(uniqueKeysWithValues: samples.map { offset, words in
                let date = calendar.date(byAdding: .day, value: -offset, to: now)!
                return (date.formatted(format), DailyTotal(words: words, seconds: Double(words) * 60 / 101, dictations: 1))
            })
        }
        let small = days == 1 ? [38] : [522, 413, 670, 307]
        var values: [(offset: Int, weight: Int)] = []
        for offset in 0..<days {
            let weight = (offset * 7727 % 697 + offset * offset * 13 % 509) % 1200
            if days <= 4 { values.append((offset, small[offset])) }
            else if offset == 37 { values.append((offset, 1900)) }
            else if offset < 2 || offset == days - 1 || (12...34).contains(offset)
                        || (offset != 11 && offset != 35 && offset % 15 != 0 && weight > 112) {
                values.append((offset, max(weight, 75)))
            }
        }
        let samples = days > 365 ? values.filter { $0.offset < 365 } : values
        let desired = days > 365 ? 412_330 : days > 4 ? 86_400 : samples.reduce(0) { $0 + $1.weight }
        let scale = Double(desired) / Double(max(1, samples.reduce(0) { $0 + $1.weight }))
        let pace = days > 365 ? 150.0 : 144.0
        let rounded = samples.reduce(0) { $0 + Int((Double($1.weight) * scale).rounded()) }
        return Dictionary(uniqueKeysWithValues: values.map { offset, weight in
            let date = calendar.date(byAdding: .day, value: -offset, to: now)!
            let words = Int((Double(weight) * scale).rounded()) + (offset == 0 ? desired - rounded : 0)
            return (date.formatted(format), DailyTotal(words: words, seconds: Double(words) * 60 / pace, dictations: 1))
        })
    }

    private static func entries(for scene: Scene, now: Date) -> AnyRandomAccessCollection<TranscriptEntry> {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let texts = [
            "Recording now goes straight into memory, so nothing is written to disk until you ask to keep it.",
            "Add a test that feeds a ninety second clip through the pipeline and fails if the transcript comes back short.",
            "The whole pipeline is now one function, so cancelling it is just cancelling the task.",
            "I sent the new version over. Let me know if you see anything that looks different from the original notes.",
            "I made a list of everything that should happen after the recording stops. First, we hand the audio to the speech model. Once we have a transcript, the dictionary should restore all the names and spellings we already know. Then the app can put that text into the same place I was typing before. If I change my mind and cancel, it should clear the waveform right away. We should also take another look at the older recordings. Some of them go on for several minutes and are useful for testing. Keep them until we have a shorter set of examples that still covers the same cases. After that, I want to try the same flow with the laptop closed and the external display connected."
        ]
        let apps = ["Notebook", "Editor", "Editor", "Inbox"]
        if let search = scene.search, !search.isEmpty {
            let earlier = calendar.date(byAdding: .day, value: -3, to: today)!
            let dates = [calendar.date(bySettingHour: 9, minute: 12, second: 0, of: today)!,
                         calendar.date(bySettingHour: 16, minute: 3, second: 0, of: earlier)!]
            return AnyRandomAccessCollection(dates.enumerated().map { index, date in
                TranscriptEntry(id: id(index + 1), text: index == 0 ? texts[1] + " Run the pipeline again." : texts[2], createdAt: date,
                                duration: 12.7, outcome: .pasted, insertionTargetName: nil,
                                insertionTargetBundleIdentifier: nil, modelName: "Nano")
            })
        }
        return AnyRandomAccessCollection((0..<scene.entryCount).lazy.map { index in
            let early = scene.days <= 4
            let app = scene.mockHistory && index < 2 ? ["Notes", "Messages"][index] : early ? apps[3] : apps[index % apps.count]
            let text = scene.mockHistory && index < 2
                ? ["Can you move the review to Thursday and tell everyone the new build is ready to try?",
                   "Let's keep the first version small."][index]
                : scene.entryCount == 50_000 && index == 49_000 ? "Synthetic archive marker."
                : scene.entryCount == 50_000 && [31, 63, 95, 127, 159].contains(index) ? "Synthetic marker \(index)."
                : early && index == 0 ? "Sounds good, I'll have the notch build ready by this afternoon."
                : scene.history.correction != nil && index == 1
                ? fixText
                : texts[index % texts.count]
            let day = calendar.date(byAdding: .day, value: -(index / (scene.entryCount == 50_000 ? 140 : 3)), to: today)!
            let time = scene.mockHistory ? [13 * 3600 + 57 * 60, 13 * 3600 + 52 * 60, 13 * 3600 + 12 * 60]
                : [9 * 3600 + 41 * 60, 9 * 3600 + 12 * 60, 8 * 3600 + 54 * 60]
            let seconds = scene.entryCount == 50_000 ? (9 * 3600 + 41 * 60) - index % 140 * 30 : time[index % 3]
            return TranscriptEntry(
                id: id(index + 1), text: text, createdAt: day.addingTimeInterval(Double(seconds)), duration: 12.7,
                outcome: index == 3 ? .notLanded : .pasted, insertionTargetName: app,
                insertionTargetBundleIdentifier: scene.mockHistory ? nil : Bundle.main.bundleIdentifier, modelName: "Nano"
            )
        })
    }

    private static func dictionary(now: Date) -> [WordDictionaryEntry] {
        let words: [(String, [String], Date?)] = [
            ("Cloud Cape", ["cloud cape", "clear cape"], now),
            ("Quorra", ["Kworra", "Cora"], nil),
            ("Juniper Hill", ["juniper hall"], now.addingTimeInterval(-17 * 86_400)),
            ("whispermax", [], nil), ("Evermist", ["ever missed"], now.addingTimeInterval(-19 * 86_400)),
            ("Parakeet", [], nil), ("San Francisco", [], nil), ("Night Garden", [], nil), ("Long Meadow", [], nil),
            ("Basel", [], nil), ("Northbridge", [], nil), ("Blue Finch", [], nil), ("Saoirse", [], nil), ("Skylark", [], nil)
        ]
        return words.enumerated().map { index, word in
            WordDictionaryEntry(id: id(101 + index), text: word.0, createdAt: now, heardAs: word.1, learnedAt: word.2)
        }
    }

    private static func id(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "10380000-2921-4213-8831-%012d", value))!
    }
}
#endif
