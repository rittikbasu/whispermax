#if DEBUG
import AppKit
import Carbon.HIToolbox
import CoreAudio
import os
import ServiceManagement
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
        var width: CGFloat = 680
        var active = false
        var scroll: CGFloat = 0
        var update = false
        var largeText = false
        var copied = false
        var recognitionRecoveries = false
        var onboarding = false
    }

    static func run(in directory: URL) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.appearance = NSAppearance(named: .darkAqua)
        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 12))!
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = id(1)
        let selection = (fixText as NSString).range(of: "cloud cape")
        var scenes: [Scene] = [
            .init(name: "history-50000", entryCount: 50_000),
            .init(name: "history-empty", days: 0, entryCount: 0),
            .init(name: "history-first-day", days: 1, entryCount: 1),
            .init(name: "history-first-week", days: 4, entryCount: 3),
            .init(name: "history-under-a-year", days: 255),
            .init(name: "history-over-a-year"),
            .init(name: "history-copied", days: 1, entryCount: 1, copied: true),
            .init(name: "history-more", history: HistoryScene(more: true)),
            .init(name: "history-hovered", history: HistoryScene(hovered: first)),
            .init(name: "history-fix-word", history: HistoryScene(hovered: id(2), correction: selection, replacement: "Cloud Cape")),
            .init(name: "dictionary-empty", page: .dictionary, days: 0, entryCount: 0),
            .init(name: "dictionary-full", page: .dictionary, dictionary: true),
            .init(name: "dictionary-open", page: .dictionary, dictionary: true, openDictionary: true),
            .init(name: "settings", page: .settings),
            .init(name: "settings-bluetooth", page: .settings, bluetooth: true),
            .init(name: "settings-update", page: .settings, update: true),
            .init(name: "settings-large-text", page: .settings, width: 560, largeText: true),
            .init(name: "window-active", active: true),
            .init(name: "window-scrolled", scroll: 287),
            .init(name: "window-wide", width: 960),
            .init(name: "search-idle", search: "", width: 560, scroll: 240),
            .init(name: "search-results", search: "pipeline", width: 560),
            .init(name: "search-deletion", search: "pipeline"),
            .init(name: "search-empty", search: "not in any transcript"),
            .init(name: "dictionary-search", page: .dictionary, dictionary: true, search: "quo"),
            .init(name: "dictionary-search-return", page: .dictionary, dictionary: true, width: 560, active: true)
        ]
        if CommandLine.arguments.contains("--whispermax-warm-history") { scenes.append(scenes.removeFirst()) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if CommandLine.arguments.contains("--whispermax-recognition-recovery-only") {
                try render(.init(name: "recognition-recovery", days: 1, entryCount: 1, width: 560, recognitionRecoveries: true),
                           now: now, in: directory, defaults: defaults)
                try render(.init(name: "recognition-recovery-large", days: 0, entryCount: 0, width: 560,
                                 largeText: true, recognitionRecoveries: true), now: now, in: directory, defaults: defaults)
                try render(.init(name: "recognition-recovery-setup", days: 0, entryCount: 0, width: 560,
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
                try checkLoginItem(in: directory)
                return
            }
            if CommandLine.arguments.contains("--whispermax-retention-only") {
                try checkColdRetention(in: directory, defaults: defaults)
                try checkMigrationOrdering(in: directory, defaults: defaults)
                try checkRetention(in: directory, now: now, defaults: defaults)
                try checkLiveRetention(in: directory, now: now, defaults: defaults)
                for name in ["clear-totals-recovery", "never-purge-retry", "never-totals-incomplete"] {
                    try render(.init(name: name, page: .settings), now: now, in: directory, defaults: defaults)
                }
                return
            }
            for scene in scenes {
                try autoreleasepool {
                    try render(scene, now: now, in: directory, defaults: defaults)
                }
            }
            try checkOnboarding(in: directory, defaults: defaults)
            try checkLoginItem(in: directory)
            checkMenu(in: directory)
            try checkColdRetention(in: directory, defaults: defaults)
            try checkMigrationOrdering(in: directory, defaults: defaults)
            try checkRetention(in: directory, now: now, defaults: defaults)
            try checkManualCorrection(in: directory, now: now, defaults: defaults)
            try checkCorrectionControls(in: directory, now: now, defaults: defaults)
            try checkNumericLog()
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
        controller.isSearchingHistory = scene.search != nil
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
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(totals(scene.days, now: now)).write(to: scratch.appendingPathComponent("daily-totals.json"))
        let source = scratch.appendingPathComponent("history.jsonl")
        FileManager.default.createFile(atPath: source.path, contents: nil)
        let lines = try FileHandle(forWritingTo: source)
        for entry in fixture.reversed() {
            var line = try encoder.encode(entry)
            line.append(0x0A)
            try lines.write(contentsOf: line)
        }
        try lines.close()
        if scene.recognitionRecoveries {
            let library = Library(directory: scratch)
            for index in 0..<2 {
                precondition(library.keepRecognitionRecording([0.25], id: id(500 + index), at: now - Double(index * 3600)))
            }
        }
        if scene.entryCount == 50_000 {
            let start = ContinuousClock.now
            let migration = Library(directory: scratch)
            precondition(migration.load().first == fixture.first && migration.count == 50_000 && !migration.cleanupFailed)
            print(String(format: "50,000 entries: %.1f ms for first migration through first page",
                         (ContinuousClock.now - start) / .milliseconds(1)))
        }
        let start = ContinuousClock.now
        controller.loadHistory(defaults: defaults)
        precondition(controller.historyEntry(at: 0) == fixture.first)
        if ["clear-totals-recovery", "never-purge-retry", "never-totals-incomplete"].contains(scene.name) {
            let files = FileManager.default
            let backup = scratch.appendingPathComponent("history-corrupt-20261122-120000.json")
            try Data("Synthetic old transcript".utf8).write(to: backup)
            let original = controller.dailyTotals
            try Data("Malformed totals receipt".utf8).write(to: scratch.appendingPathComponent("daily-totals-retry.json"))
            switch scene.name {
            case "clear-totals-recovery":
                controller.clearHistory()
                precondition(controller.historyClearNeedsConfirmation && controller.historyCount == fixture.count)
            case "never-purge-retry":
                try files.setAttributes([.immutable: true], ofItemAtPath: backup.path)
                controller.setHistoryRetention(.never, defaults: defaults)
                precondition(controller.historyCount == 0 && controller.historyRetryMessage?.contains("History is hidden") == true)
            default:
                controller.setHistoryRetention(.never, defaults: defaults)
                precondition(controller.historyCount == 0 && controller.historyTotalsIncomplete && controller.historyRetryMessage == nil)
            }
            precondition(controller.dailyTotals == original)
            if scene.name == "never-purge-retry" {
                try files.setAttributes([.immutable: false], ofItemAtPath: backup.path)
            }
            defaults.removeObject(forKey: "HistoryRetention")
        }
        let storageReady = ContinuousClock.now
        if scene.dictionary { controller.wordDictionary = dictionary(now: now) }
        let deleted = scene.name == "search-deletion" ? controller.historyEntry(at: 0) : nil
        if let deleted { controller.deleteEntry(deleted) }
        let size = NSSize(width: scene.width, height: scene.width == 560 ? 480 : 720)
        let window = OffscreenWindow(
            contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: true
        )
        let windowCreated = ContinuousClock.now
        window.isReleasedWhenClosed = false
        let chrome = MainWindowChrome(controller: controller)
        let controlsCreated = ContinuousClock.now
        var completed: SearchResults?
        var chooseDay: ((Date) -> Void)?
        var history = scene.history
        history.searchCompleted = { completed = $0 }
        history.connectDayPicker = { chooseDay = $0 }
        func content(_ history: HistoryScene) -> some View {
            MainWindow(fixedDate: now, scene: history, openDictionaryEntry: scene.openDictionary ? id(102) : nil,
                       chrome: chrome, renderLogin: true, renderUpdate: scene.update ? ("0.3.0", {}) : nil,
                       query: scene.search ?? ""
            ).environment(controller).environment(\.locale, Locale(identifier: "en_US")).defaultAppStorage(defaults)
                .environment(\.dynamicTypeSize, scene.largeText ? .accessibility2 : .large)
        }
        let hosting = NSHostingView(rootView: content(history))
        hosting.sizingOptions = []
        let hostCreated = ContinuousClock.now
        window.contentView = hosting
        let hosted = ContinuousClock.now
        let frame = window.contentView!.superview!
        let layoutStart = ContinuousClock.now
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
        if scene.active {
            window.drawAsKey = true
            window.becomeKey()
            frame.needsDisplay = true
        }
        if scene.scroll > 0 {
            let scroll = scrollView(in: frame)!
            scroll.contentView.scroll(to: NSPoint(x: 0, y: scene.scroll))
            scroll.reflectScrolledClipView(scroll.contentView)
            runLoop {
                frame.layoutSubtreeIfNeeded()
                return scroll.contentView.bounds.minY > 0
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
            frame.layoutSubtreeIfNeeded()
        }
        if let query = scene.search, !query.isEmpty, scene.page == .home {
            runLoop { completed?.request.query == query }
            frame.layoutSubtreeIfNeeded()
        }
        if scene.search != nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.22))
            frame.layoutSubtreeIfNeeded()
        }
        if scene.history.more {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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
            print(String(format: "Window split: NSWindow %.1f, controls %.1f, host init %.1f, content attach %.1f ms",
                         (windowCreated - storageReady) / .milliseconds(1), (controlsCreated - windowCreated) / .milliseconds(1),
                         (hostCreated - controlsCreated) / .milliseconds(1), (hosted - hostCreated) / .milliseconds(1)))
        }
        let png = bitmap.representation(using: .png, properties: [:])!
        try png.write(to: directory.appendingPathComponent("\(scene.name).png"))
        if scene.name == "clear-totals-recovery" {
            controller.clearHistory(allowingIncompleteTotals: true)
            precondition(controller.historyCount == 0 && controller.historyTotalsIncomplete && controller.historyRetryMessage == nil)
        }
        if scene.name == "never-purge-retry" {
            controller.retryHistoryCleanup()
            precondition(controller.historyCount == 0 && controller.historyRetryMessage == nil)
            controller.setHistoryRetention(.forever, defaults: defaults)
            precondition(controller.historyRetention == .forever && controller.historyCount == 0)
            defaults.removeObject(forKey: "HistoryRetention")
        }
        if !scene.onboarding {
            chrome.checkGeometry(window: window, settings: scene.page == .settings, searching: scene.search != nil)
        }
        if scene.name == "history-hovered", CommandLine.arguments.contains("--whispermax-deletion-timing") {
            func captureNotice(_ name: String) throws {
                let normal = window.frame
                for width in [normal.width, MainWindowChrome.minimumSize.width] {
                    var resized = normal
                    resized.size.width = width
                    window.setFrame(resized, display: false)
                    RunLoop.main.run(until: Date().addingTimeInterval(0.25))
                    frame.layoutSubtreeIfNeeded()
                    let suffix = width == normal.width ? "" : "-narrow"
                    try recorderBitmap(frame).representation(using: .png, properties: [:])!.write(
                        to: directory.appendingPathComponent(name + suffix + ".png"))
                }
                window.setFrame(normal, display: false)
            }
            let original = Library(directory: scratch).load()
            controller.deleteEntry(original[0])
            controller.holdDeletionNotice(true)
            try captureNotice("history-undo-single")
            controller.deleteEntry(original[1])
            RunLoop.main.run(until: Date().addingTimeInterval(8.25))
            precondition(controller.pendingTranscriptDeletion?.count == 2)
            try captureNotice("history-undo")
            let database = scratch.appendingPathComponent("history.sqlite3")
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: database.path)
            controller.undoPendingDeletion()
            precondition(controller.pendingTranscriptDeletion?.restoreFailed == true && controller.historyCount == original.count - 2)
            try captureNotice("history-undo-retry")
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: database.path)
            controller.undoPendingDeletion()
            precondition(controller.pendingTranscriptDeletion == nil && Library(directory: scratch).load() == original)
            controller.deleteEntry(original[0])
            controller.holdDeletionNotice(true)
            controller.holdDeletionNotice(false)
            runLoop(timeout: 10) { controller.pendingTranscriptDeletion == nil }
            precondition(Library(directory: scratch).load() == Array(original.dropFirst()))
            print("History: grouped deletion stayed available while held, Undo restored both in order, released notice expired")
        }
        if scene.name == "window-wide" {
            for width: CGFloat in [560, 680, 960] {
                var next = window.frame
                next.size.width = width
                window.setFrame(next, display: false)
                frame.layoutSubtreeIfNeeded()
                chrome.checkGeometry(window: window, settings: false, searching: false)
            }
            print("Window: native toolbar stayed aligned through 960 → 560 → 680 → 960 pt")
        }
        if scene.name == "dictionary-search-return" {
            checkDictionarySearch(controller, chrome: chrome, window: window, frame: frame)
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
            chrome.checkGeometry(window: window, settings: false, searching: false)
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
        if scene.entryCount == 50_000, CommandLine.arguments.contains("--whispermax-search-timing") {
            window.drawAsKey = true
            window.becomeKey()
            measureSearch(controller, chrome: chrome, window: window, frame: frame, bitmap: bitmap,
                          result: { completed }, chooseDay: { chooseDay?($0) }, now: now, directory: directory)
            window.resignKey()
            window.drawAsKey = false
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
        if let deleted {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                         characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6)!
            precondition(controller.historyEntry(at: 0) != deleted && controller.pendingTranscriptDeletion != nil)
            precondition(chrome.handleSearchUndo(event))
            precondition(controller.historyEntry(at: 0) == deleted && controller.isSearchingHistory
                         && controller.pendingTranscriptDeletion == nil)
            runLoop { completed?.hits.count == 2 && completed?.request.revision == controller.historyRevision }
            precondition(Library(directory: scratch).load().contains(deleted))
            print("Search deletion: Command-Z restored the result without dismissing search")
        }
        if scene.active { window.resignKey() }
        window.close()
    }

    private static func measureSearch(
        _ controller: AppController, chrome: MainWindowChrome, window: NSWindow, frame: NSView, bitmap: NSBitmapImageRep,
        result: () -> SearchResults?, chooseDay: (Date) -> Void, now: Date, directory: URL
    ) {
        let historyScroll = scrollView(in: frame)!
        if historyScroll.contentView.bounds.minY <= 0 {
            historyScroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
            historyScroll.reflectScrolledClipView(historyScroll.contentView)
        }
        let scrollBeforeSearch = historyScroll.contentView.bounds.origin
        precondition(scrollBeforeSearch.y > 0)
        func visibleRows() -> [(String, NSRect)] {
            let document = historyScroll.documentView!
            return transcripts(in: document).compactMap { text -> (String, NSRect)? in
                let rect = text.convert(text.bounds, to: historyScroll.contentView)
                return rect.intersects(historyScroll.contentView.bounds)
                    ? (text.string, rect.offsetBy(dx: 0, dy: -historyScroll.contentView.bounds.minY)) : nil
            }.sorted { $0.1.minY < $1.1.minY }
        }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        let visible = visibleRows()
        let landmark = visible.first { $0.0 == "Synthetic archive marker." } ?? visible[0]
        try! bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent("history-search-before.png"))
        chrome.clickSearch()
        precondition(chrome.searchField.currentEditor() != nil,
                     "Missing field editor: searching \(controller.isSearchingHistory), attached \(chrome.searchField.window === window), responder \(String(describing: window.firstResponder))")
        let editor = chrome.searchField.currentEditor() as! NSTextView
        precondition(window.firstResponder === editor)
        precondition(historyScroll.contentView.bounds.origin == scrollBeforeSearch)
        let start = ContinuousClock.now
        var lastTick = start, worstGap = 0.0, worstInputDelay = 0.0
        var inputs: [String: ContinuousClock.Instant] = [:]
        var drawn: SearchResults.Request?
        func tick() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            let now = ContinuousClock.now
            worstGap = max(worstGap, (now - lastTick) / .milliseconds(1))
            lastTick = now
            if let completed = result(), drawn != completed.request {
                drawn = completed.request
                let input = inputs[completed.request.query]!
                precondition(completed.request.query == editor.string && completed.request.revision == controller.historyRevision)
                frame.layoutSubtreeIfNeeded()
                frame.cacheDisplay(in: frame.bounds, to: bitmap)
                print(String(format: "Search '%@': %.1f ms from input to draw (%d hits, result ready %.1f ms)",
                             completed.request.query, (ContinuousClock.now - input) / .milliseconds(1),
                             completed.hits.count, (now - input) / .milliseconds(1)))
            }
        }
        func pump(until offset: Int) {
            while ContinuousClock.now < start.advanced(by: .milliseconds(offset)) { tick() }
        }
        let strokes = [(0, "p"), (35, "pi"), (70, "pip"), (105, "pipe"), (310, "pipel"),
                       (345, "pipeli"), (365, "pipelin"), (380, "pipeline"), (575, "pipelinex"), (750, "pipe")]
        for (offset, query) in strokes {
            if offset == 575 {
                pump(until: 387)
                let entry = controller.historyEntry(at: 49_996)!
                controller.deleteEntry(entry)
                precondition(controller.historyEntry(at: 49_996) != entry && controller.pendingTranscriptDeletion != nil)
            }
            pump(until: offset)
            let input = ContinuousClock.now
            inputs[query] = input
            worstInputDelay = max(worstInputDelay, (input - start) / .milliseconds(1) - Double(offset))
            if offset == 750 {
                editor.setSelectedRange(NSRange(location: query.utf16.count, length: editor.string.utf16.count - query.utf16.count))
                typeKey(51, "\u{7f}", in: editor, window: window)
            } else {
                editor.insertText(String(query.last!), replacementRange: editor.selectedRange())
                if offset == 0 { typeKey(36, "\r", in: editor, window: window) }
            }
            precondition(editor.string == query && window.firstResponder === editor)
        }
        runLoop {
            tick()
            return drawn?.query == "pipe" && drawn?.revision == controller.historyRevision
        }
        precondition(result()?.hits.count == 19_997)
        print(String(format: "Search cadence: worst input delay %.1f ms; longest run-loop pump gap %.1f ms",
                     worstInputDelay, worstGap))
        editor.insertText("p", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        editor.insertText("archive marker", replacementRange: NSRange(location: 0, length: 1))
        runLoop { result()?.request.query == "archive marker" }
        let calendar = Calendar.current
        let day = calendar.date(byAdding: .day, value: -350, to: calendar.startOfDay(for: now))!
        precondition(result()?.hits.count == 1 && result()?.dayStarts == [day: 0])
        frame.layoutSubtreeIfNeeded()
        chooseDay(day)
        runLoop {
            frame.layoutSubtreeIfNeeded()
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            return scrollViews(in: frame).contains { scroll in
                scroll !== historyScroll && transcripts(in: scroll).contains { $0.string == "Synthetic archive marker." }
            }
        }
        precondition(result()?.request.query == "archive marker")
        typeKey(53, "\u{1b}", in: editor, window: window)
        precondition(!controller.isSearchingHistory && chrome.searchField.isHidden, "Escape did not close search")
        runLoop {
            frame.layoutSubtreeIfNeeded()
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            return scrollViews(in: frame).count == 1 && visibleRows().contains {
                $0.0 == landmark.0 && abs($0.1.minY - landmark.1.minY) < 1
            }
        }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent("history-search-return.png"))
        print("Search: immediate typing and Return, superseded query, matching day, and Escape restored the exact History position")
    }

    private static func checkDictionarySearch(_ controller: AppController, chrome: MainWindowChrome,
                                              window: NSWindow, frame: NSView) {
        let scroll = scrollView(in: frame)!
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 140))
        scroll.reflectScrolledClipView(scroll.contentView)
        frame.layoutSubtreeIfNeeded()
        let offset = scroll.contentView.bounds.origin
        precondition(offset.y > 0)
        controller.isSearchingHistory = true
        controller.focusSearchField?()
        let editor = chrome.searchField.currentEditor() as! NSTextView
        precondition(window.firstResponder === editor && scroll.contentView.bounds.origin == offset)
        editor.insertText("quo", replacementRange: editor.selectedRange())
        runLoop {
            frame.layoutSubtreeIfNeeded()
            return scroll.documentView!.frame.height < 250
        }
        chrome.clickCloseSearch()
        runLoop {
            frame.layoutSubtreeIfNeeded()
            return !controller.isSearchingHistory && scroll.contentView.bounds.origin == offset
        }
        precondition(controller.sidebarSelection == .dictionary && scrollView(in: frame) === scroll)
        print("Dictionary search: command focused immediately; close restored the same page and scroll offset")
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

    @MainActor
    private final class ModelPreparationFixture {
        var attempts = 0
        var mayFinish = false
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
            if model.attempts == 1 { progress(.init(received: 212_000_000, total: 652_475_761)) }
            while !model.mayFinish { try await Task.sleep(for: .milliseconds(5)) }
            if model.attempts == 1 { throw FluidSpeechProModelPackage.Failure.interrupted }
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

        func makeWindow(for controller: AppController) -> (OffscreenWindow, MainWindowChrome) {
            let window = OffscreenWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 640, height: 355),
                                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let chrome = MainWindowChrome(controller: controller)
            let content = NSHostingView(rootView: MainWindow(chrome: chrome, renderLogin: true)
                .environment(controller).defaultAppStorage(defaults))
            content.sizingOptions = .minSize
            window.contentView = content
            window.drawAsKey = true
            window.becomeKey()
            content.layoutSubtreeIfNeeded()
            return (window, chrome)
        }
        controller.launch()
        runLoop { model.attempts == 1 }
        precondition(!controller.onboarding.isComplete && controller.modelDownload?.received == 212_000_000)
        var (window, chrome) = makeWindow(for: controller)
        func draw(_ name: String) throws {
            let frame = window.contentView!.superview!
            frame.layoutSubtreeIfNeeded()
            let bitmap = recorderBitmap(frame)
            try bitmap.representation(using: .png, properties: [:])!
                .write(to: output.appendingPathComponent("onboarding-\(name).png"))
        }
        precondition(controller.modelSetup == .preparing && !controller.permissions.microphoneGranted && !controller.onboarding.isReady)
        runLoop { window.frame.height >= MainWindowChrome.minimumSize.height }
        try draw("setup-downloading")
        model.mayFinish = true
        runLoop { controller.modelSetup == .failed }
        controller.permissions.setFixture(microphone: .authorized, accessibility: false)
        precondition(controller.modelDownload == nil
                     && controller.modelFailure == FluidSpeechProModelPackage.Failure.interrupted.errorDescription)
        try draw("setup-download-retry")

        model.mayFinish = false
        controller.retryModelPreparation()
        controller.retryModelPreparation()
        runLoop { model.attempts == 2 }
        try draw("setup-preparing")
        controller.permissions.setFixture(microphone: .authorized, accessibility: true)
        precondition(!controller.onboarding.isReady && controller.onboarding.editor == nil)
        model.mayFinish = true
        runLoop { controller.modelSetup == .failed }
        try draw("setup-retry")
        controller.retryModelPreparation()
        runLoop {
            window.contentView?.layoutSubtreeIfNeeded()
            return controller.onboarding.focusedEditor != nil && window.minSize == MainWindowChrome.minimumSize
        }
        precondition(model.attempts == 3 && window.toolbar == nil)
        try draw("trial-ready")
        controller.completeOnboarding()
        precondition(!controller.onboarding.isComplete && controller.historyCount == 1)

        let draft = controller.onboarding.focusedEditor!
        draft.insertText("A synthetic draft.", replacementRange: draft.selectedRange())
        window.drawAsKey = false
        window.resignKey()
        window.close()
        window.contentView = nil
        precondition(controller.onboarding.focusedEditor == nil)
        (window, chrome) = makeWindow(for: controller)
        runLoop { controller.onboarding.focusedEditor != nil }
        precondition(model.attempts == 3 && !controller.onboarding.trialSucceeded)
        var editor = controller.onboarding.focusedEditor!
        precondition(editor.string == "A synthetic draft." && editor !== draft)
        editor.selectAll(nil)
        var trialOpens = 0
        openTrial = { settings in
            precondition(!settings)
            trialOpens += 1
            if window.contentView == nil { (window, chrome) = makeWindow(for: controller) }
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
        var privateNames = Set<NSPasteboard.Name>()
        func writeTrial(_ scoped: NSPasteboard, _ text: String) -> Bool {
            precondition(scoped.name != board.name && scoped.name != .general
                         && privateNames.insert(scoped.name).inserted && (scoped.pasteboardItems ?? []).isEmpty)
            return scoped.setString(text, forType: .string)
        }
        service.trialPasteWriteFixture = writeTrial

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
        let speech = "This is the first thing I have said to my Mac."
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

        service.trialPasteWriteFixture = { scoped, _ in
            precondition(scoped.name != board.name && privateNames.insert(scoped.name).inserted)
            return false
        }
        Task { await controller.runRecorderInsertionFixture(text: speech, trialTarget: { controller.onboarding.focusedEditor }) }
        runLoop { controller.phase == .error(.trialDeliveryFailed) }
        precondition(controller.historyCount == 4 && editor.string.isEmpty && controller.historyEntry(at: 0)?.outcome == .notSent)
        clickTrialRetry()

        service.trialPasteWriteFixture = { scoped, text in
            let wrote = writeTrial(scoped, text)
            window.makeFirstResponder(nil)
            return wrote
        }
        Task { await controller.runRecorderInsertionFixture(text: speech, trialTarget: { controller.onboarding.focusedEditor }) }
        runLoop { controller.phase == .error(.trialDeliveryFailed) }
        precondition(controller.historyCount == 5 && editor.string.isEmpty && controller.historyEntry(at: 0)?.outcome == .notSent)
        clickTrialRetry()
        precondition(trialOpens == 4 && transcriptions == 2)
        service.trialPasteWriteFixture = writeTrial

        let files = FileManager.default
        let database = scratch.appendingPathComponent("history.sqlite3")
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: database.path)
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
        precondition(!controller.onboarding.trialSucceeded && controller.historyCount == 5
                     && controller.historyEntry(at: 0)?.text == speech && controller.historyEntry(at: 0)?.outcome == .notSent)
        let countsBeforeRetry = controller.dailyTotals
        controller.completeOnboarding()
        precondition(!controller.onboarding.isComplete && !controller.onboarding.receiptFailed)
        try draw("trial-save-retry")
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: database.path)
        controller.retryHistoryCleanup()
        controller.retryHistoryCleanup()
        let beforeDone = Library(directory: scratch).load()
        precondition(controller.onboarding.trialSucceeded && beforeDone.count == 6 && beforeDone.first?.text == speech
                     && beforeDone.first?.outcome == .pasted && controller.dailyTotals == countsBeforeRetry)
        precondition(board.changeCount == foreignCount && foreign.reads == 0 && privateNames.count == 4
                     && !editor.allowsUndo && window.undoManager?.canUndo != true)
        try draw("trial-complete")

        let receipt = scratch.appendingPathComponent("onboarding-complete")
        try files.createDirectory(at: receipt, withIntermediateDirectories: true)
        try Data().write(to: receipt.appendingPathComponent("fixture"))
        controller.completeOnboarding()
        precondition(!controller.onboarding.isComplete && controller.onboarding.receiptFailed && controller.onboarding.trialSucceeded)
        try draw("trial-receipt-retry")
        try files.removeItem(at: receipt)
        var frameBeforeDone = window.frame
        frameBeforeDone.size = MainWindowChrome.minimumSize
        window.setFrame(frameBeforeDone, display: false)
        precondition(window.frame == frameBeforeDone && window.minSize == MainWindowChrome.minimumSize
                     && window.maxSize.width > 10_000 && window.maxSize.height > 10_000)
        try draw("trial-560")
        precondition(registrations.count == 7 && registrations.allSatisfy { $0.0 == kVK_Escape && $0.1 == 0 })
        controller.completeOnboarding()
        runLoop {
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            return window.toolbar?.items.first?.view?.window === window && window.minSize == MainWindowChrome.minimumSize
                && transcript(in: window.contentView!)?.string == speech
        }
        precondition(window.frame == frameBeforeDone,
                     "Done resized the window: \(frameBeforeDone) to \(window.frame)")
        chrome.checkGeometry(window: window, settings: false, searching: false)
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
        precondition(returning.onboarding.isComplete && returning.historyCount == 6 && returning.onboarding.editor == nil)
        returning.prepareModelFixture = { _ in true }
        returning.retryModelPreparation()
        runLoop { returning.modelSetup == .ready }
        try checkUntrustedRecording(returning, directory: scratch, defaults: defaults, board: board, service: service)
        try checkTrialMigration(in: scratch, defaults: defaults, service: service, makeWindow: { makeWindow(for: $0).0 })

        let neverDir = scratch.appendingPathComponent("never")
        try FileManager.default.createDirectory(at: neverDir, withIntermediateDirectories: true)
        defaults.set(HistoryRetention.never.rawValue, forKey: "HistoryRetention")
        defer { defaults.removeObject(forKey: "HistoryRetention") }
        let never = AppController(libraryDirectory: neverDir, isRender: true, insertionService: service)
        never.loadHistory(defaults: defaults)
        never.modelSetup = .ready
        never.permissions.setFixture(microphone: .authorized, accessibility: true)
        let (neverWindow, _) = makeWindow(for: never)
        runLoop { never.onboarding.focusedEditor != nil }
        let neverEditor = never.onboarding.focusedEditor!
        neverEditor.delegate = rejected
        let beforeNeverCopy = board.changeCount
        Task { await never.runRecorderInsertionFixture(text: speech, trialTarget: { never.onboarding.focusedEditor }) }
        runLoop { never.phase == .error(.trialDeliveryFailed) }
        never.prepareTrialRetry()
        precondition(never.recorderRecoveryText == speech && board.changeCount == beforeNeverCopy)
        never.copyRecorderRecovery()
        precondition(never.recorderRecoveryText == nil && board.changeCount != beforeNeverCopy
                     && board.string(forType: .string) == speech)
        neverEditor.delegate = nil
        Task { await never.runRecorderInsertionFixture(text: speech, trialTarget: { never.onboarding.focusedEditor }) }
        runLoop { never.onboarding.trialSucceeded }
        let reopened = Library(directory: neverDir)
        precondition(never.onboarding.text == speech && never.historyCount == 0 && reopened.load().isEmpty
                     && reopened.totals().values.first?.dictations == 2
                     && !FileManager.default.fileExists(atPath: reopened.recordingsDirectory.path))
        precondition(neverWindow.undoManager?.canUndo != true && neverWindow.undoManager?.canRedo != true)
        never.completeOnboarding()
        runLoop { neverWindow.toolbar != nil }
        neverWindow.undoManager?.undo()
        neverWindow.undoManager?.redo()
        precondition(neverEditor.string.isEmpty && never.onboarding.text.isEmpty && never.recorderRecoveryText == nil)
        neverWindow.close()
        neverWindow.contentView = nil
        let (reopenedNeverWindow, _) = makeWindow(for: never)
        runLoop { reopenedNeverWindow.toolbar != nil }
        precondition(never.onboarding.focusedEditor == nil && never.historyCount == 0
                     && reopenedNeverWindow.undoManager?.canUndo != true && reopenedNeverWindow.undoManager?.canRedo != true
                     && neverEditor.string.isEmpty)
        print(String(format: "Synthetic trial: second tap to listening %.2f ms; stop to local delivery with write blocked %.2f ms",
                     (listening - secondTap) / .milliseconds(1), (arrival - listening) / .milliseconds(1)))
        print("Onboarding: closed-window and focus retry buttons, rejected press, isolated board, write/selection rejection, focus race, exact History retry, receipt failure, 560×480 transition and Never undo/redo passed")
    }

    private static func checkTrialMigration(in scratch: URL, defaults: UserDefaults, service: TextInsertionService,
                                            makeWindow: (AppController) -> NSWindow) throws {
        let directory = scratch.appendingPathComponent("migration-trial")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = storageFixture("An unrelated saved row.", date: .now - 60)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([old]).write(to: directory.appendingPathComponent("history.json"))
        let controller = AppController(libraryDirectory: directory, isRender: true, insertionService: service)
        let release = StopSignal()
        controller.beforeHistoryMigrationCommit = { await release.wait() }
        controller.loadHistory(defaults: defaults, migrateInBackground: true)
        controller.modelSetup = .ready
        controller.permissions.setFixture(microphone: .authorized, accessibility: true)
        let window = makeWindow(controller)
        runLoop { controller.onboarding.focusedEditor != nil }
        let editor = controller.onboarding.focusedEditor!
        editor.insertText("Hello world", replacementRange: editor.selectedRange())
        Task { await controller.runRecorderInsertionFixture(text: "The answer.", trialTarget: { controller.onboarding.focusedEditor }) }
        runLoop { controller.onboarding.trialNeedsSave }
        precondition(controller.historyPreparing && editor.string == "Hello world the answer.")
        controller.completeOnboarding()
        precondition(!controller.onboarding.isComplete && !controller.onboarding.receiptFailed)
        release.fire()
        runLoop { controller.onboarding.trialSucceeded }
        let library = Library(directory: directory)
        let rows = library.load()
        precondition(rows.map(\.text) == ["The answer.", old.text] && rows[0].outcome == .pasted
                     && library.totals().values.reduce(0) { $0 + $1.dictations } == 2)
        controller.completeOnboarding()
        precondition(controller.onboarding.isComplete && library.entry(id: rows[0].id) == rows[0])
        withExtendedLifetime(window) {}
        print("Trial migration: local delivery waited for queued History, then the exact entry and totals appeared once")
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
        let signal = StopSignal()
        var safeToRecord = false, finished = false
        var posts = 0, captures = 0
        let text = "Recording with Accessibility off."
        controller.trialSpeechFixture = { captures += 1; return text }
        Task {
            await service.withOffscreenPaste(.emptyMiss, onPost: { posts += 1 }) {
                safeToRecord = true
                await signal.wait()
            }
            finished = true
        }
        runLoop { safeToRecord }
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
                         && board.string(forType: .string) == "A newer copy" && posts == 0)
            let library = Library(directory: directory)
            let rows = library.load(retention: retention)
            view.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
            if retention == .forever {
                precondition(rows.first?.text == text && rows.first?.outcome == .notSent && rows.count == 7
                             && controller.recorderRecoveryText == nil && view.state.action == "History")
                view.button.performClick(nil)
                precondition(openedHistory && board.changeCount == change)
            } else {
                precondition(rows.isEmpty && controller.recorderRecoveryText == text && view.state.action == "Copy")
                view.button.performClick(nil)
                precondition(board.string(forType: .string) == text && controller.recorderRecoveryText == nil)
            }
        }
        signal.fire()
        runLoop { finished }
        precondition(captures == 2 && posts == 0)
        print("Returner with Accessibility off: fallback chord and menu start/stop, unsent History and explicit Never Copy passed")
    }

    private static func checkLoginItem(in directory: URL) throws {
        let scratch = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        for scenario in ["fresh", "existing-data", "existing-preference", "enabled", "approval", "unavailable", "failure"] {
            let suite = UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let receipt = scratch.appendingPathComponent("onboarding-complete")
            if scenario == "existing-data" { try Data().write(to: receipt) }
            if scenario == "existing-preference" { defaults.set(false, forKey: "RestoreClipboard") }
            var status: SMAppService.Status = switch scenario {
            case "enabled": .enabled
            case "approval": .requiresApproval
            case "unavailable": .notFound
            default: .notRegistered
            }
            var registers = 0, unregisters = 0, openedSettings = 0
            let item = LoginItem(status: { status }, register: {
                registers += 1
                if scenario == "failure" { throw RecorderIssue.generic("Fixture registration failure") }
                status = .requiresApproval
            }, unregister: {
                unregisters += 1
                status = .notRegistered
            }, openSettings: { openedSettings += 1 })
            item.applyFirstLaunchDefault(defaults: defaults, directory: scratch)
            item.applyFirstLaunchDefault(defaults: defaults, directory: scratch)
            let expected = scenario == "fresh" || scenario == "failure" ? 1 : 0
            precondition(registers == expected)
            if scenario == "fresh" {
                precondition(status == .requiresApproval)
                try item.setEnabled(true, defaults: defaults)
                precondition(registers == 1)
                try item.setEnabled(false, defaults: defaults)
                precondition(status == .notRegistered && unregisters == 1)
                item.applyFirstLaunchDefault(defaults: defaults, directory: scratch)
                try item.setEnabled(true, defaults: defaults)
                status = .enabled
                precondition(item.approvalAction(for: status) == nil)
                status = .requiresApproval // An opt-out outside the app.
                item.applyFirstLaunchDefault(defaults: defaults, directory: scratch)
                item.approvalAction(for: item.status())?()
                precondition(status == .requiresApproval && registers == 2 && unregisters == 1 && openedSettings == 1)
            }
            if scenario == "existing-data" { try FileManager.default.removeItem(at: receipt) }
        }
        print("Open at login: default once, existing installs, approval/unavailable status, failed registration, and manual/system opt-outs passed with fake service")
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

    private static func checkRetention(in output: URL, now: Date, defaults: UserDefaults) throws {
        let files = FileManager.default
        let scratch = output.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: scratch) }
        let controller = AppController(libraryDirectory: scratch, isRender: true)
        let history = Array(entries(for: .init(name: "retention", entryCount: 104), now: now))
        controller.loadHistory(defaults: defaults)
        for entry in history.dropFirst(3).reversed() { controller.saveDictation(entry, now: now) }
        precondition(controller.historyRetention == .forever && allHistory(in: scratch).count == 101)

        defaults.set(100, forKey: "HistoryRetentionLimit")
        let reopened = AppController(libraryDirectory: scratch, isRender: true)
        reopened.loadHistory(defaults: defaults)
        precondition(reopened.legacyHistoryLimit == 100 && allHistory(in: scratch) == Array(history[3..<103]))
        reopened.deleteEntry(history[3])
        reopened.saveDictation(history[2], now: now)
        reopened.undoPendingDeletion()
        precondition(allHistory(in: scratch) == Array(history[2..<102]))
        reopened.setHistoryRetention(.forever, defaults: defaults)
        precondition(reopened.legacyHistoryLimit == nil && allHistory(in: scratch) == Array(history[2..<102]))

        let database = scratch.appendingPathComponent("history.sqlite3")
        let totalsURL = scratch.appendingPathComponent("daily-totals.json")
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: database.path)
        reopened.saveDictation(history[1], now: now)
        precondition(reopened.historyRetryMessage?.contains("save the transcript") == true && reopened.historyCount == 100)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: database.path)
        let goodTotals = reopened.dailyTotals
        let saved = try Data(contentsOf: totalsURL)
        try Data("broken".utf8).write(to: totalsURL)
        reopened.saveDictation(history[0], now: now)
        precondition(reopened.historyRetryMessage?.contains("save daily totals") == true && reopened.dailyTotals == goodTotals)
        try saved.write(to: totalsURL)
        let repaired = Library(directory: scratch)
        precondition(allHistory(in: scratch) == Array(history.prefix(102)))
        reopened.retryHistoryCleanup()
        precondition(reopened.historyRetryMessage == nil)
        precondition(repaired.totals().values.reduce(0) { $0 + $1.dictations } == 104)

        reopened.deleteEntry(history[1])
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: scratch.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scratch.path) }
        reopened.clearHistory()
        precondition(reopened.historyStorageMessage != nil && reopened.historyCount == 101 && reopened.pendingTranscriptDeletion == nil)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scratch.path)
        reopened.clearHistory()
        reopened.undoPendingDeletion()
        let last = Library(directory: scratch)
        precondition(reopened.historyStorageMessage == nil && last.load().isEmpty && last.totals() == repaired.totals())
        print("Storage: 101 uncapped, capped load/append/Undo leave 100, Forever preserves the cap's deletions; append, totals and Clear failures recover")
    }

    private static func checkColdRetention(in output: URL, defaults: UserDefaults) throws {
        let files = FileManager.default
        let scratch = output.appendingPathComponent(UUID().uuidString)
        defer {
            try? files.removeItem(at: scratch)
            defaults.removeObject(forKey: "HistoryRetention")
        }
        let now = Date(), sentinel = "Expired transcript retention sentinel"
        let recent = storageFixture("Recent transcript", date: now)
        let expired = storageFixture(sentinel, date: now.addingTimeInterval(-60 * 86_400))
        let initial = Library(directory: scratch)
        initial.append(expired)
        initial.append(recent)
        let totals = scratch.appendingPathComponent("daily-totals.json")
        let original = try Data(contentsOf: totals), broken = Data("Malformed totals".utf8)
        try broken.write(to: totals)
        defaults.set(HistoryRetention.oneMonth.rawValue, forKey: "HistoryRetention")
        let cold = AppController(libraryDirectory: scratch, isRender: true)
        cold.loadHistory(defaults: defaults)
        precondition(cold.historyCount == 1 && cold.historyEntry(at: 0) == recent)
        precondition(cold.historyRetryMessage?.contains("finish history cleanup") == true)
        cold.setHistoryRetention(.forever, defaults: defaults)
        precondition(cold.historyRetention == .oneMonth && defaults.string(forKey: "HistoryRetention") == "oneMonth")
        let database = scratch.appendingPathComponent("history.sqlite3")
        let beforeRepair = try Data(contentsOf: database)
        let totalsBeforeRepair = try Data(contentsOf: totals)
        precondition(beforeRepair.range(of: Data(sentinel.utf8)) != nil && totalsBeforeRepair == broken)
        try original.write(to: totals)
        cold.setHistoryRetention(.forever, defaults: defaults)
        precondition(cold.historyRetention == .forever && cold.historyRetryMessage == nil)
        let reopened = Library(directory: scratch)
        precondition(reopened.load() == [recent] && reopened.totals() == initial.totals())
        let afterRepair = try Data(contentsOf: database)
        let names = try files.contentsOfDirectory(atPath: scratch.path).sorted()
        precondition(afterRepair.range(of: Data(sentinel.utf8)) == nil && names == ["daily-totals.json", "history.sqlite3"])
        print("Cold retention: corrupt totals stayed intact, Forever was refused until the expired text was erased on disk")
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
            initial.keepRecording([0.5], id: live.id)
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
            let window = OffscreenWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 680, height: 530),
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
            precondition(files.fileExists(atPath: initial.recordingsDirectory.path))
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

    private static func checkMigrationOrdering(in output: URL, defaults: UserDefaults) throws {
        let files = FileManager.default
        defer { defaults.removeObject(forKey: "HistoryRetention") }
        for mode in 0..<4 {
            let scratch = output.appendingPathComponent(UUID().uuidString)
            let source = scratch.appendingPathComponent("history.json")
            defer {
                try? files.setAttributes([.immutable: false], ofItemAtPath: source.path)
                try? files.removeItem(at: scratch)
            }
            let library = Library(directory: scratch)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let original = storageFixture("Original transcript", date: now.addingTimeInterval(-2))
            let saved = storageFixture("Queued transcript", date: now.addingTimeInterval(-1))
            let hidden = storageFixture("Private queued transcript sentinel", date: now)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode([original]).write(to: source)
            if mode == 3 { try files.setAttributes([.immutable: true], ofItemAtPath: source.path) }
            let controller = AppController(libraryDirectory: scratch, isRender: true)
            controller.loadHistory(defaults: defaults, migrateInBackground: true)
            precondition(controller.historyPreparing)
            if mode == 1 { controller.clearHistory() }
            controller.saveDictation(saved, now: now)
            controller.saveRecording([0.5], id: saved.id)
            if mode == 0 { controller.clearHistory() }
            if mode >= 2 {
                controller.setHistoryRetention(.oneMonth, defaults: defaults)
                controller.setHistoryRetention(.never, defaults: defaults)
                precondition(defaults.string(forKey: "HistoryRetention") == "never" && controller.lastTranscript.isEmpty)
                controller.saveDictation(hidden, now: now)
                controller.saveRecording([0.75], id: hidden.id)
                controller.clearHistory()
                controller.undoPendingDeletion()
                controller.setHistoryRetention(.forever, defaults: defaults)
            }
            precondition(!files.fileExists(atPath: library.recordingsDirectory.path) && controller.historyPreparing)
            runLoop { !controller.historyPreparing }
            if mode == 3 {
                precondition(controller.historyRetention == .never && controller.historyRetryMessage != nil)
                let database = try Data(contentsOf: scratch.appendingPathComponent("history.sqlite3"))
                precondition(database.range(of: Data(saved.text.utf8)) == nil && database.range(of: Data(hidden.text.utf8)) == nil)
                precondition(!files.fileExists(atPath: library.recordingsDirectory.path))
                try files.setAttributes([.immutable: false], ofItemAtPath: source.path)
                controller.setHistoryRetention(.forever, defaults: defaults)
                precondition(controller.historyRetention == .forever && controller.historyRetryMessage == nil)
            }
            let reopened = Library(directory: scratch)
            precondition(reopened.load() == (mode == 1 ? [saved] : []) && !reopened.cleanupFailed)
            precondition(reopened.totals().values.reduce(0) { $0 + $1.dictations } == (mode >= 2 ? 3 : 2))
            precondition(!files.fileExists(atPath: source.path) && controller.pendingTranscriptDeletion == nil)
            let wav = library.recordingsDirectory.appendingPathComponent("\(saved.id.uuidString).wav")
            precondition(files.fileExists(atPath: wav.path) == (mode < 2))
            if mode >= 2 {
                precondition(controller.historyRetention == .forever && controller.lastTranscript.isEmpty)
                let names = try files.contentsOfDirectory(atPath: scratch.path).sorted()
                let database = try Data(contentsOf: scratch.appendingPathComponent("history.sqlite3"))
                precondition(names == ["daily-totals.json", "history.sqlite3"])
                for row in [original, saved, hidden] { precondition(database.range(of: Data(row.text.utf8)) == nil) }
            }
        }
        print("Migration: Save then Clear, Clear then Save, queued policies, immediate Never, recordings and Undo passed on reopened storage")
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

        let db = scratch.appendingPathComponent("history.sqlite3")
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: db.path)
        precondition(controller.fixWord(in: entry, range: range, replacement: "résumé")?.hasPrefix("Saved to Dictionary") == true)
        let partial = try WordDictionaryStore(directory: scratch).load().entries
        precondition(controller.historyEntry(at: 0) == entry && polish("resume", dictionary: partial) == "résumé")

        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: db.path)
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
        let window = OffscreenWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 560, height: 480),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let chrome = MainWindowChrome(controller: controller)
        let hosting = NSHostingView(rootView: MainWindow(fixedDate: now, chrome: chrome, query: "the")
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
            return buttons(title, in: hosting).sorted {
                $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
            }
        }
        func press(_ title: String, at index: Int = 0) {
            runLoop { liveButtons(title).count > index }
            let button = liveButtons(title)[index]
            precondition(button.isAccessibilityElement() && button.accessibilityRole() == .button && button.isEnabled,
                         "\(title) AX=\(button.isAccessibilityElement()) role=\(String(describing: button.accessibilityRole())) enabled=\(button.isEnabled)")
            precondition(button.accessibilityPerformPress(), "Could not press \(title)")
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
                return (window.firstResponder as? NSTextView)?.isFieldEditor == true && chrome.searchField.currentEditor() == nil
            }
            return window.firstResponder as! NSTextView
        }
        runLoop { row(entry.text) != nil && row(other.text) != nil }
        runLoop { ["Correct", "Copy", "Delete"].allSatisfy { liveButtons($0).count == 2 } }
        for index in 0..<2 {
            let buttons = ["Correct", "Copy", "Delete"].map { liveButtons($0)[index] }
            let rects = buttons.map { $0.convert($0.bounds, to: nil) }
            precondition(rects.allSatisfy { $0.width > 20 && $0.height >= 20 }
                         && rects[0].maxX <= rects[1].minX && rects[1].maxX <= rects[2].minX
                         && rects[2].maxX < window.frame.width)
            let delete = rects[2]
            precondition(hosting.hitTest(CGPoint(x: delete.midX, y: delete.midY)) === buttons[2])
        }
        try screenshot("idle-narrow")
        let text = row(entry.text)!, second = row(other.text)!
        press("Correct")
        runLoop { text.choosingWords && window.firstResponder === text }
        try screenshot("choose-narrow")
        press("Cancel")
        runLoop { !text.correcting }
        press("Correct")
        runLoop { text.choosingWords }
        press("Correct")
        runLoop { !text.correcting && second.choosingWords && window.firstResponder === second }
        typeKey(53, "\u{1b}", in: second, window: window)
        runLoop { !second.correcting && controller.isSearchingHistory }

        press("Correct")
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

        press("Correct")
        runLoop { text.choosingWords && window.firstResponder === text }
        choose("juniper hill", in: text)
        editor = replacementEditor()
        editor.insertText("Juniper Hill", replacementRange: editor.selectedRange())
        window.makeFirstResponder(chrome.searchField)
        precondition(controller.historyEntry(at: 0) == entry && controller.wordDictionary.isEmpty)
        let database = scratch.appendingPathComponent("history.sqlite3").path
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: database)
        press("Save")
        runLoop { polish("juniper hill", dictionary: controller.wordDictionary) == "Juniper Hill" }
        precondition(text.correcting && controller.historyEntry(at: 0) == entry)
        try screenshot("partial-save-narrow")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: database)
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
        press("Correct", at: 1)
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
        window.makeFirstResponder(chrome.searchField)
        typeKey(53, "\u{1b}", in: chrome.searchField.currentEditor() as! NSTextView, window: window)
        runLoop { !controller.isSearchingHistory }
        print("History corrections: Correct, Cancel and Save at 560 pt; double-click, multiword selection, Return, Escape, blur, partial save and stale write passed")
        runLoop { liveButtons("Delete").count == 2 }
        try screenshot("before-delete-narrow")
        press("Delete")
        runLoop { controller.historyCount == 1 && liveButtons("Delete").count == 1 }
        precondition(controller.pendingTranscriptDeletion != nil
                     && allHistory(in: scratch).first?.text == "Review the updated resume tomorrow.")
        // Capture the settled footer, not the transparent first frame of its transition.
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        try screenshot("delete-narrow")
        controller.undoPendingDeletion()
        runLoop { controller.historyCount == 2 && liveButtons("Delete").count == 2 }
        let delete = liveButtons("Delete")[0]
        precondition(window.makeFirstResponder(delete) && window.firstResponder === delete)
        typeKey(49, " ", in: delete, window: window)
        runLoop { controller.historyCount == 1 }
        controller.undoPendingDeletion()
        runLoop { liveButtons("Delete").count == 2 }
        press("Correct", at: 1)
        runLoop { transcripts(in: frame).contains { ($0 as? SelectableTranscript)?.choosingWords == true } }
        let choosing = transcripts(in: frame).compactMap { $0 as? SelectableTranscript }.first { $0.choosingWords }!
        choose("Review", in: choosing)
        let retainedDraft = replacementEditor()
        retainedDraft.insertText("Check", replacementRange: retainedDraft.selectedRange())
        press("Delete")
        runLoop { controller.historyCount == 1 && liveButtons("Save").first?.isEnabled == true }
        press("Save")
        runLoop { controller.historyEntry(at: 0)?.text == "Check the updated resume tomorrow." }
        controller.undoPendingDeletion()
        precondition(controller.historyCount == 2)
        print("History Delete: narrow hit target, AX and keyboard activation, grouped Undo and unsaved correction across adjacent deletion passed")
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
                     && geometries.allSatisfy { $0.1.width == 300 && $0.1.frame.maxY == display.maxY })
        try checkRecorderTransitions(in: recorderDirectory, geometries: geometries)
        let icon = NSImage(systemSymbolName: "text.alignleft", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(paletteColors: [.init(white: 0.94, alpha: 1)]))!
        let states: [(String, RecorderPanelState)] = [
            ("listening", .listening), ("transcribing", .transcribing), ("pasted", .pasted(icon)),
            ("copied", .copied), ("missed", .missed(18)), ("clipboard-replaced", .missed(nil)),
            ("learned", .learned("Quorra")), ("silence", .silence),
            ("problem", .problem("Couldn’t start the microphone.", action: "Settings")),
            ("permission", .problem("Allow microphone access.", action: "Settings")),
            ("disconnected", .problem(RecorderIssue.microphoneDisconnected.statusMessage, action: "Settings")),
            ("unsent-history", .problem("Text wasn’t sent.", action: "History")),
            ("unsent-copy", .problem("Text wasn’t sent.", action: "Copy")),
            ("model-retry", .problem("Couldn’t prepare the model.", action: "Retry")),
            ("model-loading", .problem("The speech model is still loading.", action: nil)),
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
                view.increaseContrast = reduce
                for (stateName, state) in states {
                    view.hideImmediately()
                    view.stillOwnsCopy = state == .missed(18)
                    view.level = 0.80
                    view.elapsed = 11
                    if state == .transcribing || state == .copied || state == .pasted(icon) {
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
        let motion = presenter.prepareOffscreen(geometries[1].1) { clipboardCount }
        motion.hideImmediately()
        motion.reduceMotion = false
        motion.increaseContrast = false
        motion.level = 0.85
        motion.present(.listening, at: 0)
        for (state, start, frames) in [(RecorderPanelState.transcribing, 0.5, [0.0, 0.075, 0.15, 0.45, 0.75]),
                                       (.copied, 1.5, [0.035, 0.10, 0.20]), (.silence, 2.5, [0.08, 0.18, 0.35])] {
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
        precondition(view.state == .learned("Brynlow") && view.button.accessibilityLabel() == "Undo")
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
            controller.phase = .error(.noSpeechDetected)
            precondition(!presenter.offscreenAnimationIsActive(at: ProcessInfo.processInfo.systemUptime + 0.4))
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

        var completion: Result<Void, Error>?
        Task { @MainActor in
            do {
                let copied = try await TextInsertionService.checkOffscreenRouting()
                let fixtureDirectory = scratch
                let suite = UUID().uuidString
                let defaults = UserDefaults(suiteName: suite)!
                defer { defaults.removePersistentDomain(forName: suite) }
                for retention in HistoryRetention.allCases {
                    defaults.set(retention.rawValue, forKey: "HistoryRetention")
                    let container = fixtureDirectory.appendingPathComponent(retention.rawValue)
                    let history = AppController(libraryDirectory: container, isRender: true)
                    history.loadHistory(defaults: defaults)
                    let entry = TranscriptEntry(id: UUID(), text: "As spoken.", createdAt: .now, duration: 1,
                                                outcome: copied.outcome, insertionTargetName: copied.appName,
                                                insertionTargetBundleIdentifier: copied.bundleID, modelName: "Fixture")
                    history.saveDictation(entry)
                    let stored = Library(directory: container)
                    precondition(stored.load() == (retention == .never ? [] : [entry]))
                    precondition(stored.totals().values.first?.dictations == 1)
                    history.onboarding.setCompleteForFixture(true)
                    history.permissions.setFixture(microphone: .notDetermined, accessibility: true)
                    precondition(history.canPasteLastTranscript == (retention != .never))
                }
                print("Insertion routing: persistent anonymous copy without the paste callback, unknown focus reached the paste path, retention and Paste Last eligibility passed")

                async let paste: Void = checkRecorderPaste(in: fixtureDirectory)
                controller.phase = .loadingModel
                await controller.startRecording()
                precondition(view.state == .problem("The speech model is still loading.", action: nil))
                controller.modelSetup = .failed
                await controller.startRecording()
                view.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
                precondition(view.state == .problem("Couldn’t prepare the model.", action: "Retry"))
                view.button.performClick(nil)
                precondition(controller.phase == .loadingModel && controller.modelSetup == .preparing && view.state == .hidden)
                print("Recorder model recovery: loading has no dead-end action, Retry enters local preparation")

                let problems: [RecordingPhase] = [.inserted(.copied), .inserted(.pasted), .inserted(.notLanded),
                                                  .error(.recordingStartFailed), .error(.microphoneDisconnected), .error(.noSpeechDetected)]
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
                precondition(deadlines.prefix(2).allSatisfy { $0.phase == .loadingModel })
                precondition(deadlines.last?.phase == .error(.noSpeechDetected))
                cancelled.cancelRecording()
                precondition(cancelled.phase == .cancellingStart && !cancelled.canUndoLearnedCorrection)
                cancelled.finishRecorderCancellationFixture()
                try await Task.sleep(for: .milliseconds(650))
                precondition(deadlines.last?.phase == .loadingModel && deadlines[2].phase == .inserted(.notLanded))
                try await Task.sleep(for: .seconds(4.9))
                precondition(learning.phase == .loadingModel && learning.learnedNotice != nil)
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
                precondition(learning.learnedNotice == nil && zip(deadlines[2...4], problems[2...4]).allSatisfy { $0.phase == $1 })
                try await Task.sleep(for: .seconds(1))
                precondition(deadlines.allSatisfy { $0.phase == .loadingModel })
                let reset = await controller.runDelayedPhaseResetIntegrationCheck()
                precondition(reset)
                try await paste
                print("Recorder deadlines: 1 s success, 1.65 s silence, 6 s learning after overlap, 8 s problem/miss, and superseded timeout passed")
                completion = .success(())
            } catch {
                completion = .failure(error)
            }
        }
        runLoop(timeout: 12) { completion != nil }
        try completion!.get()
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
                        // Six bright pixels from a newly synthesized pip used to reappear here.
                        precondition((18..<54).allSatisfy { light(middle, x: CGFloat($0), y: y) < 0.35 })
                        if !reduced {
                            // No ripple or timer jump in the first frames after a warmed stop.
                            precondition((21..<52).allSatisfy {
                                light(beforeStop, x: CGFloat($0), y: y) == light(stopped, x: CGFloat($0), y: y)
                            })
                        }
                    } else if geometry.cutoutWidth > 0 {
                        let x = (view.bounds.width - geometry.cutoutWidth) / 2 - 4
                        let levels = [beforeStop, stopped, early, middle, notice].map { light($0, x: x, y: y) }
                        precondition(levels[0] > 0.7 && zip(levels, levels.dropFirst()).allSatisfy { $0 >= $1 }
                                     && levels.last == 0)
                    }
                }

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
                let edge = pixel(middle, x: 12, y: y).alphaComponent
                precondition(reduced ? (0.35...0.65).contains(edge) : edge == 0)
                controller.finishRecorderCancellationFixture()
                controller.phase = .starting
                precondition(recorderBitmap(view).tiffRepresentation == middle.tiffRepresentation)
                controller.phase = .recording
                let reopening = try frame("cancel-reopen-000", at: 10.575)
                precondition(view.isAccessibilityElement() && view.spokenLabel == "Listening" && panelIgnoresMouse(view))
                precondition(light(reopening, x: 12, y: y) == 0)
                let reopened = try frame("cancel-reopen-rest", at: 10.9)
                precondition(view.state == .listening && light(reopened, x: 22.75, y: y) > 0.7)
                precondition(monitor.handleEscape(escape) && controller.phase == .cancellingStart)
                controller.finishRecorderCancellationFixture()
                controller.phase = .ready
                let end = try frame("cancel-finished", at: clock + 0.3)
                precondition(pixel(end, x: view.bounds.midX, y: y).alphaComponent == 0)
            }
        }
        print("Recorder frames: immediate Escape, uninterrupted exit, reopening, stable meter and no new cue on silence passed")
    }

    private static func checkRecorderPaste(in directory: URL) async throws {
        let original = "As spoken."
        let earlier = "Earlier copy."
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var pendingRecoveryDeadline: (AppController, ContinuousClock.Instant)?
        for scenario in TextInsertionService.OffscreenPasteCase.allCases {
            let runsWithNever = [.clipboardRace, .focusChanged, .writeFails, .emptyMiss, .missWriteFails, .postClipboardRace].contains(scenario)
            for retention: HistoryRetention in runsWithNever ? [.forever, .never] : [.forever] {
                let container = directory.appendingPathComponent("\(scenario.rawValue)-\(retention.rawValue)")
                let board = NSPasteboard(name: .init("whispermax.recorder.\(UUID())"))
                defer { board.releaseGlobally() }
                let seeded = board.clearContents()
                precondition(board.setString(earlier, forType: .string))
                let service = TextInsertionService(pasteboard: board)
                let controller = AppController(libraryDirectory: container, isRender: true, insertionService: service)
                controller.permissions.setFixture(microphone: .notDetermined, accessibility: true)
                defaults.set(retention.rawValue, forKey: "HistoryRetention")
                controller.loadHistory(defaults: defaults)
                var opened: RecorderIssue?
                let presenter = RecorderPanelController(controller: controller) { opened = $0 }
                let view = presenter.prepareOffscreen(.init(screen: CGRect(x: 0, y: 0, width: 1440, height: 900))) { board.changeCount }
                controller.phaseDidChange = { [weak presenter] in presenter?.update(for: $0) }
                controller.recorderDidDismiss = { [weak presenter] in presenter?.retract() }
                defer { presenter.retract() }
                var posts = 0
                await Task { @MainActor in
                    await service.withOffscreenPaste(scenario, onPost: { posts += 1 }) {
                        await controller.runRecorderInsertionFixture(text: original)
                    }
                }.value
                let expected: InsertionOutcome?
                switch scenario {
                case .cancelBeforePost: expected = nil
                case .clipboardRace, .focusChanged, .writeFails, .boundTargetChanged: expected = .notSent
                case .emptyMiss, .missWriteFails, .postClipboardRace: expected = .notLanded
                default: expected = .pasted
                }
                precondition(posts == (expected == nil || expected == .notSent ? 0 : 1), scenario.rawValue)
                let library = Library(directory: container)
                let entries = library.load()
                let recordsAudio = retention != .never && expected != nil
                precondition(entries.count == (recordsAudio ? 1 : 0), scenario.rawValue)
                precondition(library.totals().values.first == expected.map { _ in .init(words: 2, seconds: 1, dictations: 1) })
                if let entry = entries.first {
                    precondition(entry.text == original && entry.outcome == expected && entry.insertionTargetName == nil, scenario.rawValue)
                    let recordings = try FileManager.default.contentsOfDirectory(atPath: library.recordingsDirectory.path)
                    precondition(recordings == ["\(entry.id.uuidString).wav"])
                } else {
                    precondition(!FileManager.default.fileExists(atPath: library.recordingsDirectory.path))
                }
                if expected == .pasted, scenario != .cancelAfterPost {
                    precondition(view.state == .pasted(nil))
                }

                switch scenario {
                case .clipboardRace, .postClipboardRace:
                    precondition(board.string(forType: .string) == "New copy." && board.changeCount != seeded)
                case .emptyMiss:
                    precondition(view.stillOwnsCopy && board.string(forType: .string) == original)
                    precondition(board.types?.contains(.init("org.nspasteboard.TransientType")) == false)
                case .restoreFails:
                    do {
                        try await service.waitForClipboardRestore()
                        preconditionFailure("Restore fixture unexpectedly succeeded")
                    } catch is RecorderIssue {
                        precondition(board.string(forType: .string) == original)
                    }
                default:
                    try await service.waitForClipboardRestore()
                    precondition(board.string(forType: .string) == earlier, scenario.rawValue)
                }
                if expected == .notSent {
                    precondition(view.spokenLabel == "Text wasn’t sent."
                        && view.state.action == (retention == .never ? "Copy" : "History"))
                    view.advance(to: ProcessInfo.processInfo.systemUptime + 0.4)
                    if retention == .forever {
                        view.button.performClick(nil)
                        precondition(opened == .unsent("Text wasn’t sent."))
                    } else if scenario == .clipboardRace {
                        view.button.performClick(nil)
                        precondition(board.string(forType: .string) == original)
                    } else if scenario == .focusChanged {
                        controller.phase = .starting
                    } else if scenario == .writeFails {
                        precondition(controller.recorderRecoveryText == original)
                        pendingRecoveryDeadline = (controller, .now + .milliseconds(8_200))
                        continue
                    } else {
                        controller.dismissRecorderNotice()
                    }
                    precondition(view.state == .hidden && controller.recorderRecoveryText == nil)
                } else if scenario == .missWriteFails || scenario == .postClipboardRace {
                    precondition(view.spokenLabel == "Didn't land." && !view.stillOwnsCopy)
                    precondition(view.state.action == (retention == .never ? "Copy" : nil))
                    controller.dismissRecorderNotice()
                    precondition(controller.recorderRecoveryText == nil)
                } else if scenario == .cancelBeforePost || scenario == .cancelAfterPost {
                    precondition(view.state == .hidden && controller.recorderRecoveryText == nil)
                }
                precondition(posts == (expected == nil || expected == .notSent ? 0 : 1), scenario.rawValue)
            }
        }
        let board = NSPasteboard(name: .init("whispermax.recorder.\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        precondition(board.setString(earlier, forType: .string))
        let service = TextInsertionService(pasteboard: board)
        try await service.withOffscreenPaste(.boundTargetChanged, onPost: { preconditionFailure("Posted to changed test target") }) {
            do {
                _ = try await service.insert(original, dictionary: [])
                preconditionFailure("Changed test target returned a successful result")
            } catch let issue as RecorderIssue {
                precondition(issue == .generic("The test target changed."))
            }
        }
        if let (controller, deadline) = pendingRecoveryDeadline {
            try await Task.sleep(until: deadline, clock: .continuous)
            precondition(controller.recorderRecoveryText == nil && controller.phase == .loadingModel)
        }
        print("Dictation and reopened library: clipboard/focus/target races, write and restore failures, cancellation, empty/changed/ambiguous/protected fields, Never, and explicit Copy passed")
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

    private static func checkNumericLog() throws {
        let result = TextInsertionService.Result(landing: .landed, bundleID: nil, appName: nil, appIcon: nil,
                                                 role: "AXTextArea", insertMs: 296, copiedOriginalAt: nil, postedAt: nil)
        let stop = ContinuousClock.now
        let text = "Synthetic fixture words"
        for posted in [stop + .milliseconds(27), nil] as [ContinuousClock.Instant?] {
            let line = TextInsertionService.logLine(result, looksLikeText: true, text: text,
                                                    timing: (2.5, 11, stop), postedAt: posted)!
            let record = try JSONSerialization.jsonObject(with: line) as! [String: Any]
            precondition(record["audioSeconds"] as? Double == 2.5 && record["wordCount"] as? Int == 3)
            precondition(record["transcriptionMs"] as? Int == 11 && record["insertMs"] as? Int == 296)
            precondition(record["stopToPasteMs"] as? Int == (posted == nil ? nil : 27))
            precondition(!String(decoding: line, as: UTF8.self).contains(text))
        }
        print("Insertion log: numeric additions and paste-post boundary passed without using the clipboard")
    }

    private static func allHistory(in directory: URL) -> [TranscriptEntry] {
        let library = Library(directory: directory)
        _ = library.load()
        return stride(from: 0, to: library.count, by: Library.pageSize).flatMap { library.page(at: $0) }
    }

    private static func totals(_ days: Int, now: Date) -> [String: DailyTotal] {
        let calendar = Calendar.current
        let format = Date.VerbatimFormatStyle(
            format: "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits)",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: calendar.timeZone, calendar: calendar
        )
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
                                insertionTargetBundleIdentifier: nil, modelName: "Fluid Speech Pro")
            })
        }
        return AnyRandomAccessCollection((0..<scene.entryCount).lazy.map { index in
            let early = scene.days <= 4
            let app = early ? apps[3] : apps[index % apps.count]
            let text = scene.entryCount == 50_000 && index == 49_000 ? "Synthetic archive marker."
                : scene.entryCount == 50_000 && [31, 63, 95, 127, 159].contains(index) ? "Synthetic marker \(index)."
                : early && index == 0 ? "Sounds good, I'll have the notch build ready by this afternoon."
                : scene.history.correction != nil && index == 1
                ? fixText
                : texts[index % texts.count]
            let day = calendar.date(byAdding: .day, value: -(index / (scene.entryCount == 50_000 ? 140 : 3)), to: today)!
            let time = [9 * 3600 + 41 * 60, 9 * 3600 + 12 * 60, 8 * 3600 + 54 * 60]
            let seconds = scene.entryCount == 50_000 ? (9 * 3600 + 41 * 60) - index % 140 * 30 : time[index % 3]
            return TranscriptEntry(
                id: id(index + 1), text: text, createdAt: day.addingTimeInterval(Double(seconds)), duration: 12.7,
                outcome: scene.copied ? .copied : index == 3 ? .notLanded : .pasted,
                insertionTargetName: scene.copied ? nil : app,
                insertionTargetBundleIdentifier: scene.copied ? nil : Bundle.main.bundleIdentifier, modelName: "Fluid Speech Pro"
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
