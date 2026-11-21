#if DEBUG
import AppKit
import CoreAudio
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

    private static let fixText = "Add a test that feeds a ninety second clip through the pipeline. Run it with cloud code before every model change."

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
        let selection = (fixText as NSString).range(of: "cloud code")
        var scenes: [Scene] = [
            .init(name: "history-50000", entryCount: 50_000),
            .init(name: "history-empty", days: 0, entryCount: 0),
            .init(name: "history-first-day", days: 1, entryCount: 1),
            .init(name: "history-first-week", days: 4, entryCount: 3),
            .init(name: "history-under-a-year", days: 255),
            .init(name: "history-over-a-year"),
            .init(name: "history-more", history: HistoryScene(more: true)),
            .init(name: "history-hovered", history: HistoryScene(hovered: first)),
            .init(name: "history-fix-word", history: HistoryScene(hovered: id(2), correction: selection, replacement: "Claude Code")),
            .init(name: "dictionary-empty", page: .dictionary, days: 0, entryCount: 0),
            .init(name: "dictionary-full", page: .dictionary, dictionary: true),
            .init(name: "dictionary-open", page: .dictionary, dictionary: true, openDictionary: true),
            .init(name: "settings", page: .settings),
            .init(name: "settings-bluetooth", page: .settings, bluetooth: true),
            .init(name: "search-results", search: "pipeline"),
            .init(name: "search-deletion", search: "pipeline"),
            .init(name: "search-empty", search: "not in any transcript")
        ]
        if CommandLine.arguments.contains("--whispermax-warm-history") { scenes.append(scenes.removeFirst()) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for scene in scenes {
                try autoreleasepool {
                    try render(scene, now: now, in: directory, defaults: defaults)
                }
            }
            checkMenu(in: directory)
            try checkColdRetention(in: directory, defaults: defaults)
            try checkMigrationOrdering(in: directory, defaults: defaults)
            try checkRetention(in: directory, now: now, defaults: defaults)
            try checkManualCorrection(in: directory, now: now, defaults: defaults)
            try checkNumericLog()
        } catch {
            FileHandle.standardError.write(Data("Render failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func render(_ scene: Scene, now: Date, in directory: URL, defaults: UserDefaults) throws {
        let scratch = directory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let controller = AppController(libraryDirectory: scratch, isRender: true)
        controller.hasCompletedOnboarding = true
        controller.microphoneGranted = true
        controller.accessibilityGranted = true
        controller.sidebarSelection = scene.page
        controller.isSearchingHistory = scene.search != nil
        controller.phase = .ready
        if scene.page == .settings {
            controller.inputDevices = [
                AudioInputDevice(audioObjectID: 1, uid: "built-in", name: "MacBook Pro Microphone",
                                 transportType: kAudioDeviceTransportTypeBuiltIn)
            ]
            controller.defaultInputDeviceID = 1
            if scene.bluetooth {
                controller.inputDevices.append(
                    AudioInputDevice(audioObjectID: 2, uid: "bluetooth", name: "AirPods Pro",
                                     transportType: kAudioDeviceTransportTypeBluetooth)
                )
                controller.defaultInputDeviceID = 2
            }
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
        let storageReady = ContinuousClock.now
        if scene.dictionary { controller.wordDictionary = dictionary(now: now) }
        let deleted = scene.name == "search-deletion" ? controller.historyEntry(at: 0) : nil
        if let deleted { controller.deleteEntry(deleted) }
        let disk = Library(directory: scratch)
        let matches = scene.search.map { disk.matches($0) }
        let size = MainWindowChrome.initialSize
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let chrome = MainWindowChrome(controller: controller)
        chrome.attach(to: window, onboarded: true)
        window.setFrame(NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size), display: false)
        func content(_ history: HistoryScene) -> some View {
            MainWindow(fixedDate: now, scene: history, openDictionaryEntry: scene.openDictionary ? id(102) : nil,
                       chrome: chrome, renderLogin: true, initialMatches: matches ?? [],
                       query: scene.search ?? "", resultCount: matches?.count
            ).environment(controller).environment(\.locale, Locale(identifier: "en_US")).defaultAppStorage(defaults)
        }
        let hosting = NSHostingView(rootView: content(scene.history))
        hosting.sizingOptions = []
        window.contentView = hosting
        let frame = window.contentView!.superview!
        let layoutStart = ContinuousClock.now
        frame.layoutSubtreeIfNeeded()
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
        }
        let png = bitmap.representation(using: .png, properties: [:])!
        try png.write(to: directory.appendingPathComponent("\(scene.name).png"))
        if scene.entryCount == 50_000, CommandLine.arguments.contains("--whispermax-search-timing") {
            measureSearch(controller, chrome: chrome, frame: frame, bitmap: bitmap)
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
            hosting.rootView = content(HistoryScene(jumpTo: date))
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
        if let deleted {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                         characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6)!
            precondition(controller.historyEntry(at: 0) != deleted && controller.pendingTranscriptDeletion != nil)
            precondition(chrome.handleSearchUndo(event))
            precondition(controller.historyEntry(at: 0) == deleted && controller.isSearchingHistory
                         && controller.pendingTranscriptDeletion == nil)
            precondition(Library(directory: scratch).load().contains(deleted))
            print("Search deletion: Command-Z restored the result without dismissing search")
        }
        window.close()
    }

    private static func measureSearch(
        _ controller: AppController, chrome: MainWindowChrome, frame: NSView, bitmap: NSBitmapImageRep
    ) {
        let historyScroll = scrollView(in: frame)!
        historyScroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
        historyScroll.reflectScrolledClipView(historyScroll.contentView)
        frame.layoutSubtreeIfNeeded()
        let scrollBeforeSearch = historyScroll.contentView.bounds.origin
        precondition(scrollBeforeSearch.y > 0)
        controller.isSearchingHistory = true
        runLoop(until: { chrome.searchField.window != nil })
        frame.layoutSubtreeIfNeeded()
        for query in ["p", "pi", "pip", "pipe", "pipel", "pipeli", "pipelin", "pipeline", "pipelinex"] {
            let start = ContinuousClock.now
            chrome.searchField.stringValue = query
            chrome.submitSearchTerm()
            runLoop(until: { !chrome.searchCount.stringValue.isEmpty })
            frame.layoutSubtreeIfNeeded()
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            let elapsed = (ContinuousClock.now - start).components
            let milliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
            print(String(format: "Search '%@': %.1f ms from input to draw (%@)", query, milliseconds,
                         chrome.searchCount.stringValue))
        }
        let escaped = chrome.control(chrome.searchField, textView: NSTextView(),
                                     doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        precondition(escaped)
        runLoop(until: { chrome.searchField.window == nil })
        frame.layoutSubtreeIfNeeded()
        precondition(historyScroll.contentView.bounds.origin == scrollBeforeSearch)
        print("Search: Escape restored the tabs and the previous History scroll position")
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

    private static func runLoop(until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !done(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        precondition(done(), "Expected render did not arrive")
    }

    private static func checkMenu(in directory: URL) {
        let controller = AppController(libraryDirectory: directory, isRender: true)
        controller.hasCompletedOnboarding = true
        controller.accessibilityGranted = true
        controller.microphoneGranted = true
        controller.phase = .ready
        let bar = MenuBar(controller: controller)
        let menu = bar.menu
        func titles() -> [String] { menu.items.filter { !$0.isSeparatorItem }.map(\.title) }
        let normal = ["Start Dictating", "Paste Last Transcript", "Microphone", "Open whispermax", "Settings…", "Quit"]
        bar.menuNeedsUpdate(menu)
        precondition(titles() == normal)
        precondition(menu.items[0].badge?.stringValue == "⌥ ⌥")
        precondition(menu.items[1].keyEquivalent == "v" && menu.items[1].keyEquivalentModifierMask == [.control, .command])
        precondition(menu.item(withTitle: "Settings…")?.keyEquivalent == ",")
        precondition(menu.item(withTitle: "Quit")?.keyEquivalent == "q")
        precondition(menu.item(withTitle: "Microphone")?.submenu?.items.first?.state == .on)
        controller.phase = .recording
        controller.shortcutModifier = .command
        bar.menuNeedsUpdate(menu)
        precondition(menu.items[0].title == "Stop Dictating" && menu.items[0].badge?.stringValue == "⌘")
        controller.accessibilityGranted = false
        bar.menuNeedsUpdate(menu)
        precondition(titles().dropLast().last == "Accessibility Is Off…")
        precondition(menu.items[0].badge?.stringValue == "⌃⌥⇧ Space")
        controller.setGlobalHotkeyRegistrationFailure(status: 1)
        bar.menuNeedsUpdate(menu)
        precondition(menu.items[0].badge == nil && controller.hotkeyDisplay == "Menu Bar")
        controller.accessibilityGranted = true
        controller.microphoneGranted = false
        bar.menuNeedsUpdate(menu)
        precondition(titles().dropLast().last == "Microphone Is Off…")
        print("Native menu: item order, shortcut labels and equivalents, checked Automatic, and both permission items passed")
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

    private static func checkNumericLog() throws {
        let result = TextInsertionService.Result(landing: .landed, bundleID: nil, appName: nil, appIcon: nil,
                                                 role: "AXTextArea", insertMs: 296, copiedOriginal: false)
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
        let apps = [("Notes", "com.apple.Notes"), ("Cursor", "com.todesktop.230313mzl4w4u92"),
                    ("Cursor", "com.todesktop.230313mzl4w4u92"), ("Messages", "com.apple.MobileSMS")]
        if scene.search != nil {
            let earlier = calendar.date(byAdding: .day, value: -3, to: today)!
            let dates = [calendar.date(bySettingHour: 9, minute: 12, second: 0, of: today)!,
                         calendar.date(bySettingHour: 16, minute: 3, second: 0, of: earlier)!]
            return AnyRandomAccessCollection(dates.enumerated().map { index, date in
                TranscriptEntry(id: id(index + 1), text: texts[index + 1], createdAt: date,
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
                outcome: index == 3 ? .notLanded : .pasted,
                insertionTargetName: app.0, insertionTargetBundleIdentifier: app.1, modelName: "Fluid Speech Pro"
            )
        })
    }

    private static func dictionary(now: Date) -> [WordDictionaryEntry] {
        let words: [(String, [String], Date?)] = [
            ("Claude Code", ["cloud code", "clawed code"], now),
            ("Quorra", ["Kworra", "Cora"], nil),
            ("Kubernetes", ["cube and eighties"], now.addingTimeInterval(-17 * 86_400)),
            ("whispermax", [], nil), ("Supabase", ["super base"], now.addingTimeInterval(-19 * 86_400)),
            ("Parakeet", [], nil), ("San Francisco", [], nil), ("SwiftUI", [], nil), ("Core ML", [], nil),
            ("Basel", [], nil), ("Vercel", [], nil), ("PostgreSQL", [], nil), ("Saoirse", [], nil), ("GitHub", [], nil)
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
