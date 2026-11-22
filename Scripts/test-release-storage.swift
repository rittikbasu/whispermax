import Darwin
import Engine
import Foundation
import SQLite3

@main
enum ReleaseStorageChecks {
    static var manager: FileManager { .default }
    static let now = Date(timeIntervalSinceReferenceDate: 816_998_400)
    final class Preferences: ReleaseStoragePreferences {
        private var values: [String: [String: Any]] = [:]
        func persistentDomain(forName domainName: String) -> [String: Any]? { values[domainName] }
        func setPersistentDomain(_ domain: [String: Any], forName domainName: String) { values[domainName] = domain }
        func synchronize() -> Bool { true }
    }

    struct Fixture {
        let root: URL
        let releaseID = "release-check-" + UUID().uuidString
        let trialID = "trial-check-" + UUID().uuidString
        let defaults = Preferences()
        var release: URL { root.appendingPathComponent("WhisperMax") }
        var trial: URL { root.appendingPathComponent("WhisperMax Fluid Speech Pro Trial") }

        init(_ root: URL, _ name: String) throws {
            self.root = root.appendingPathComponent(name)
            try manager.createDirectory(at: self.root, withIntermediateDirectories: true)
        }

        var releasePrefs: [String: Any] { defaults.persistentDomain(forName: releaseID) ?? [:] }
        var trialPrefs: [String: Any] { defaults.persistentDomain(forName: trialID) ?? [:] }

        func prepare(inUse: () -> Bool = { false }) throws -> Bool {
            try ReleaseStorageMigration.prepare(release: release, trial: trial, defaults: defaults,
                                                releaseID: releaseID, trialID: trialID, now: now, trialInUse: inUse)
        }

        func preferences(trial: Bool, _ values: [String: Any]) {
            defaults.setPersistentDomain(values, forName: trial ? trialID : releaseID)
        }


    }

    struct CheckFailure: Error, CustomStringConvertible { let description: String }

    static func require(_ condition: @autoclosure () throws -> Bool, _ description: String,
                        line: UInt = #line) throws {
        if try !condition() { throw CheckFailure(description: "\(line): \(description)") }
    }

    static func expectError(_ description: String, _ action: () throws -> Void) throws {
        do { try action() }
        catch { return }
        throw CheckFailure(description: "Expected failure: \(description)")
    }

    static func put(_ string: String, _ relative: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(relative)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(string.utf8).write(to: url)
    }

    static func files(in directory: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for case let name as String in manager.enumerator(atPath: directory.path)! {
            let file = directory.appendingPathComponent(name)
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                result[name] = try Data(contentsOf: file)
            }
        }
        return result
    }

    static func uid(_ number: Int) -> String { String(format: "A0000000-0000-4000-8000-%012X", number) }

    // This fixture is written against v0.1.6's field names and enum raw values, independently of Engine encoders.
    static let v016History = """
    [
      {"id":"A0000000-0000-4000-8000-000000000001","text":"legacy direct insert","createdAt":"2026-11-20T12:00:03Z","duration":2.25,"insertionMethod":"Direct Insert","insertionTargetName":"Example Editor","insertionTargetBundleIdentifier":"test.example.editor","modelName":"Whisper Large v3 Turbo"},
      {"id":"A0000000-0000-4000-8000-000000000002","text":"legacy clipboard fallback","createdAt":"2026-11-20T12:00:02Z","duration":3.5,"insertionMethod":"Clipboard Fallback","modelName":"Whisper Large v3 Turbo"},
      {"id":"A0000000-0000-4000-8000-000000000003","text":"legacy copy only","createdAt":"2026-11-20T12:00:01Z","duration":4.75,"insertionMethod":"Copied to Clipboard","modelName":"Whisper Large v3 Turbo"}
    ]
    """
    static let v016Dictionary = """
    [{"id":"A0000000-0000-4000-8000-000000000040","text":"ExampleTerm","createdAt":"2026-11-20T12:00:02Z"}]
    """
    static let v016Input = """
    {"pinned":{"_0":{"audioObjectID":27,"name":"Older fixture microphone"}}}
    """

    static func sql(_ connection: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
            throw CheckFailure(description: String(cString: sqlite3_errmsg(connection)))
        }
    }

    static func openDatabase(at directory: URL) throws -> OpaquePointer {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var connection: OpaquePointer?
        let result = sqlite3_open(directory.appendingPathComponent("history.sqlite3").path, &connection)
        guard result == SQLITE_OK, let connection else { throw CheckFailure(description: "sqlite open: \(result)") }
        return connection
    }

    static func trialDatabase(in directory: URL, rows: Int, mode: String = "DELETE") throws {
        let database = try openDatabase(at: directory)
        defer { sqlite3_close(database) }
        try sql(database, """
        PRAGMA journal_mode=\(mode);
        CREATE TABLE history (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL, body TEXT NOT NULL,
          created REAL NOT NULL, duration REAL NOT NULL, outcome TEXT NOT NULL, app TEXT, bundle TEXT, model TEXT NOT NULL);
        CREATE INDEX chronological ON history(created DESC,seq DESC);
        CREATE INDEX identity ON history(id);
        PRAGMA user_version=1;
        BEGIN;
        """)
        for index in 0..<rows {
            let date = now.timeIntervalSinceReferenceDate - (index == 0 ? 4_000_000 : Double(index) * 10)
            try sql(database, """
              INSERT INTO history(id,body,created,duration,outcome,app,bundle,model) VALUES
              ('\(uid(index + 1))','source text \(index)',\(date),1.5,'pasted','Example','example.app','Fluid Speech Pro');
              """)
        }
        try sql(database, "COMMIT")
    }

    static func legacy(in directory: URL) throws {
        try put(v016History, "history.json", in: directory)
        try put(v016Dictionary, "word-dictionary.json", in: directory)
        try put(v016Input, "audio-input-preference.json", in: directory)
        try put(#"{"mode":"opaque legacy configuration"}"#, "insertion-policy.json", in: directory)
        try put("", "onboarding-complete", in: directory)
        try put("old Whisper binary", "Models/ggml-large-v3-turbo.bin", in: directory)
        try put("ignored Whisper resume", "model-download.resumedata", in: directory)
        try put("old support CAF", "Recordings/\(uid(90)).caf", in: directory)
    }

    static func main() async {
        do {
            let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath()
            if CommandLine.arguments.count == 4 {
                try child(Fixture(root, CommandLine.arguments[2]), action: CommandLine.arguments[3])
            } else {
                try run(root)
                try await modelFallback(root)
            }
        }
        catch {
            FileHandle.standardError.write(Data("FAIL release storage: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run(_ root: URL) throws {
        try crashAndConcurrency(root)
        try legacyDefaultCap(root)

        do {
            let f = try Fixture(root, "fresh")
            try put("untouched model", "Models/fluid-parakeet-pro-coreml/manifest.json", in: f.trial)
            let models = try files(in: f.trial)
            try require(f.prepare(), "model alone should not mark a fresh account as existing")
            try require(f.releasePrefs.isEmpty, "migration did not set first-run defaults")
            try require(f.prepare(), "relaunch between publication and the login default resumes first launch")
            f.preferences(trial: false, [ReleaseStorageMigration.loginDefaultHandled: true])
            try require(files(in: f.trial) == models, "fresh path left models alone")
            try trialDatabase(in: f.trial, rows: 3)
            try require(!f.prepare(), "fresh release receipt blocks a later import")
            try require(!manager.fileExists(atPath: f.release.appendingPathComponent("history.sqlite3").path), "receipt was not bypassed")
            print("PASS fresh install receipt and model-only trial")
        }

        do {
            let f = try Fixture(root, "existing-release")
            try legacy(in: f.release)
            let oldPrefs: [String: Any] = ["HistoryRetentionLimit": 100, "UnrelatedReleasePreference": "keep",
                                         "ShortcutModifier": "shift", "RestoreClipboard": false]
            f.preferences(trial: false, oldPrefs)
            let before = try files(in: f.release)
            try require(!f.prepare(), "old release was not treated as a fresh install")
            try require(files(in: f.release) == before, "old release storage was preserved in place")
            try trialDatabase(in: f.trial, rows: 3)
            try put(#"{"2026-11-20":{"words":1000,"seconds":1000,"dictations":1000}}"#, "daily-totals.json", in: f.trial)
            f.preferences(trial: true, ["HistoryRetention": "never", "ShortcutModifier": "control"])
            let beforeTrial = try files(in: f.trial)
            try require(!f.prepare(), "both stores should prefer the existing release")
            try require(NSDictionary(dictionary: f.releasePrefs).isEqual(to: oldPrefs), "release preferences preserved")
            try require(files(in: f.trial) == beforeTrial && files(in: f.release) == before, "did not merge stores")
            let library = Library(directory: f.release)
            let rows = library.load(limit: 100, now: now)
            try require(rows.map(\.outcome) == [.pasted, .pasted, .notLanded], "v0.1.6 insertion outcomes retained")
            try require(rows[0].insertionTargetBundleIdentifier == "test.example.editor" &&
                        rows[0].modelName == "Whisper Large v3 Turbo", "v0.1.6 transcript fields retained")
            try require(library.totals().values.reduce(0) { $0 + $1.dictations } == 3, "trial totals not added")
            let entries = try WordDictionaryStore(directory: f.release).load().entries
            try require(entries.map(\.text) == ["ExampleTerm"], "v0.1.6 dictionary array understood")
            let after = try files(in: f.release)
            for name in ["insertion-policy.json", "audio-input-preference.json", "onboarding-complete", "model-download.resumedata",
                         "Models/ggml-large-v3-turbo.bin", "Recordings/\(uid(90)).caf"] {
                try require(after[name] == before[name], "preserved old release \(name)")
            }
            try require(library.clearHistory(), "clear existing release")
            try require(!f.prepare(), "cleared release is still existing")
            try require(Library(directory: f.release).load().isEmpty, "Clear did not revive trial or legacy text")
            print("PASS existing v0.1.6 and both stores, including Clear")
        }

        do {
            let f = try Fixture(root, "trial-sqlite")
            try manager.createDirectory(at: f.release, withIntermediateDirectories: true)
            try trialDatabase(in: f.trial, rows: 106)
            try put(#"{"2026-11-20":{"words":100,"seconds":200,"dictations":321}}"#, "daily-totals.json", in: f.trial)
            try put(#"{"pending":{},"commit":{"2026-11-20":{"words":101,"seconds":201,"dictations":322}}}"#, "daily-totals-retry.json", in: f.trial)
            try put(v016Dictionary, "word-dictionary.json", in: f.trial)
            try put(v016Input, "audio-input-preference.json", in: f.trial)
            try put("opaque policy", "insertion-policy.json", in: f.trial)
            try put("", "onboarding-complete", in: f.trial)
            try put("verified-model fixture sentinel", "Models/fluid-parakeet-pro-coreml/manifest.json", in: f.trial)
            try put("old Whisper model", "Models/ggml-large-v3-turbo.bin", in: f.trial)
            try put("old resume", "model-download.resumedata", in: f.trial)
            for i in [1, 2, 100, 900] + Array(3..<35) {
                try put("RIFF fixture", "Recordings/\(uid(i)).wav", in: f.trial)
            }
            try put("legacy debug audio", "DebugRecordings/\(uid(900)).caf", in: f.trial)
            let prefs: [String: Any] = ["ShortcutModifier": "command", "HistoryRetention": "oneMonth", "HistoryRetentionLimit": 100,
                                       "RestoreClipboard": false, "LearnFromCorrections": false, "OpenAtLoginDefaultHandled": true]
            f.preferences(trial: true, prefs.merging(["SimulatedAvailableUpdateVersion": "999", "RetainDebugRecordings": false]) { a, _ in a })
            let source = try files(in: f.trial)
            try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.trial.appendingPathComponent("history.sqlite3").path)
            try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.trial.path)
            defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.trial.path) }
            try require(!f.prepare(), "trial import is not new-user onboarding")
            try require(NSDictionary(dictionary: f.releasePrefs).isEqual(to: prefs), "migration copied only allowlisted preferences")
            let migrated = try files(in: f.release)
            try require(migrated["onboarding-complete"] == source["onboarding-complete"] &&
                        migrated["audio-input-preference.json"] == source["audio-input-preference.json"] &&
                        migrated["insertion-policy.json"] == source["insertion-policy.json"], "preserved file preferences and receipt")
            try require(!migrated.keys.contains { $0.hasPrefix("Models/") || $0.hasPrefix("DebugRecordings/") || $0.hasSuffix(".resumedata") },
                        "model, resume files, and disabled debug audio were never copied")
            let recordings = migrated.keys.filter { $0.hasPrefix("Recordings/") }
            try require(recordings.count == 20 && !recordings.contains("Recordings/\(uid(1)).wav") &&
                        !recordings.contains("Recordings/\(uid(900)).wav"), "audio copied only for capped and retained rows")
            let library = Library(directory: f.release)
            _ = library.load(now: now)
            try require(library.count == 100, "physical SQLite rows already age filtered and capped")
            try require(library.entry(id: UUID(uuidString: uid(1))!) == nil &&
                        library.entry(id: UUID(uuidString: uid(106))!) == nil, "expired or capped rows were not imported")
            try require(library.totals().values.first?.dictations == 322, "completed interrupted totals exactly once")
            try require(library.clearHistory(), "clear imported text")
            try require(!f.prepare(), "restart after Clear is not a second import")
            let reopened = Library(directory: f.release)
            try require(reopened.load(now: now).isEmpty && reopened.totals().values.first?.dictations == 322,
                        "Clear did not revive rows or duplicate totals")
            try require(files(in: f.trial) == source, "every original trial file, audio and model unchanged")
            print("PASS trial SQLite, age and count cap, disabled debug audio, read-only source, Clear and restart")
        }

        do {
            let f = try Fixture(root, "never")
            try legacy(in: f.trial)
            try put("RIFF fixture", "Recordings/\(uid(1)).wav", in: f.trial)
            f.preferences(trial: true, ["HistoryRetention": "never", "HistoryRetentionLimit": 100, "OpenAtLoginDefaultHandled": false])
            let source = try files(in: f.trial)
            try require(!f.prepare(), "Never migration is still a migration")
            let migrated = try files(in: f.release)
            try require(!migrated.keys.contains { $0.hasPrefix("Recordings/") || $0.hasPrefix("history.json") } &&
                        !migrated.values.contains { $0.range(of: Data("legacy direct insert".utf8)) != nil }, "no text or audio persisted with Never")
            try require(f.releasePrefs["OpenAtLoginDefaultHandled"] as? Bool == false, "did not rewrite explicit handled value")
            let reopened = Library(directory: f.release)
            try require(reopened.load().isEmpty && reopened.totals().values.reduce(0) { $0 + $1.dictations } == 3,
                        "Never kept numeric totals only")
            try require(!f.prepare() && files(in: f.trial) == source, "Never and restart leave the trial intact")
            print("PASS Never, legacy JSON trial and preserved opt-out")
        }

        for malformedLines in [false, true] {
            let f = try Fixture(root, malformedLines ? "pending-never-partial-lines" : "pending-never")
            if malformedLines {
                let lines = v016History.split(separator: "\n").dropFirst().dropLast().map {
                    $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",")))
                }.joined(separator: "\n")
                try put(lines + "\nmalformed synthetic line", "history.jsonl", in: f.trial)
            } else {
                try legacy(in: f.trial)
                try put("invalid synthetic receipt", "daily-totals-retry.json", in: f.trial)
            }
            try put("RIFF fixture", "Recordings/\(uid(1)).wav", in: f.trial)
            try put("", Library.privacyErasureFileName, in: f.trial)
            f.preferences(trial: true, ["HistoryRetention": "forever"])
            let source = try files(in: f.trial)
            try require(!f.prepare(), "a pending Never request is migrated")
            let migrated = try files(in: f.release)
            let reopened = Library(directory: f.release)
            try require(f.releasePrefs["HistoryRetention"] as? String == "never", "pending Never superseded older defaults")
            try require(reopened.load().isEmpty && reopened.totalsIncomplete && reopened.totals().values.reduce(0) { $0 + $1.dictations } == 3,
                        "Never migrated recoverable numbers and the incomplete totals diagnostic")
            try require(!migrated.keys.contains { $0.hasPrefix("Recordings/") || $0.hasPrefix("history.json") } &&
                        !migrated.values.contains { $0.range(of: Data("legacy direct insert".utf8)) != nil }, "pending Never copied no private content")
            try require(files(in: f.trial) == source, "the original trial stayed intact")
            print("PASS pending Never wins over stale trial preferences and keeps recoverable numbers only (malformed JSONL: \(malformedLines))")
        }

        do {
            let f = try Fixture(root, "json-lines-trial")
            let lines = v016History.split(separator: "\n").dropFirst().dropLast().reversed().map {
                $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",")))
            }.joined(separator: "\n")
            try put(lines, "history.jsonl", in: f.trial)
            let source = try files(in: f.trial)
            try require(!f.prepare(), "standalone JSON Lines can be migrated")
            let library = Library(directory: f.release)
            try require(library.load().map(\.text) == ["legacy direct insert", "legacy clipboard fallback", "legacy copy only"],
                        "trial JSON Lines preserved transcript order")
            try require(files(in: f.trial) == source && library.totals().values.reduce(0) { $0 + $1.dictations } == 3,
                        "trial JSON Lines stayed in place and totals seeded once")
            try require(f.releasePrefs["HistoryRetentionLimit"] == nil, "trial without an explicit choice does not get the v0.1.6 cap")
            print("PASS standalone legacy JSON Lines trial")
        }

        for layout in ["with-lines", "converted", "empty-lines", "archive-only"] {
            let f = try Fixture(root, layout)
            try put(v016History, "history-migrated.json", in: f.trial)
            try put(#"{"2026-11-20":{"words":50,"seconds":20,"dictations":9}}"#, "daily-totals.json", in: f.trial)
            let retained = v016History.split(separator: "\n")[1].trimmingCharacters(in: .whitespaces).dropLast()
            let hasLiveHistory = ["with-lines", "converted"].contains(layout)
            if layout != "archive-only" { try put(hasLiveHistory ? String(retained) + "\n" : "", "history.jsonl", in: f.trial) }
            if layout == "converted" {
                let active = Library(directory: f.trial)
                try require(active.load().count == 1, "normal trial launch converted JSONL to a database")
                active.keepRecording([0.25], id: UUID(uuidString: uid(1))!)
            }
            let discarded = UUID(uuidString: uid(3))!
            Library(directory: f.trial).keepRecording([0.25], id: discarded)
            let source = try files(in: f.trial)
            try require(!f.prepare() && !f.prepare(), "migrated the 703f77e layout once")
            let library = Library(directory: f.release)
            try require(library.load().map(\.text) == (hasLiveHistory ? ["legacy direct insert"] : []),
                        "only active JSON Lines supplied text")
            try require(library.totals().values.first?.dictations == 9, "historical totals preserved exactly")
            let wavs = (try? manager.contentsOfDirectory(atPath: library.recordingsDirectory.path)) ?? []
            try require(wavs == (layout == "converted" ? [uid(1) + ".wav"] : []), "only live recordings were imported")
            try require(files(in: f.trial) == source, "original archive, live rows and WAV are unchanged")
        }
        print("PASS 703f77e live/empty JSON Lines plus archive and archive-only layouts")

        do {
            let f = try Fixture(root, "defaults-only")
            f.preferences(trial: false, ["UnrelatedExistingPreference": "keep"])
            f.preferences(trial: true, ["ShortcutModifier": "shift", "RestoreClipboard": false, "SimulatedAvailableUpdateVersion": "999"])
            try require(!f.prepare() && f.releasePrefs.count == 1, "an existing release defaults domain takes precedence")
            f.preferences(trial: false, [:])
            try require(!f.prepare(), "trial preferences alone are existing trial data")
            try require(f.releasePrefs["ShortcutModifier"] as? String == "shift" &&
                        f.releasePrefs["RestoreClipboard"] as? Bool == false &&
                        f.releasePrefs["SimulatedAvailableUpdateVersion"] == nil, "copied only allowed trial defaults")
            print("PASS defaults-only precedence and allowlist")
        }

        do {
            let f = try Fixture(root, "failure")
            try trialDatabase(in: f.trial, rows: 2)
            f.preferences(trial: true, ["ShortcutModifier": "control"])
            let source = try files(in: f.trial)
            try expectError("live trial") { _ = try f.prepare(inUse: { true }) }
            let writer = try openDatabase(at: f.trial)
            defer { sqlite3_close(writer) }
            try sql(writer, "BEGIN IMMEDIATE; DELETE FROM history;")
            try require(manager.fileExists(atPath: f.trial.appendingPathComponent("history.sqlite3-journal").path), "real rollback journal exists")
            try expectError("real rollback writer") { _ = try f.prepare() }
            try sql(writer, "ROLLBACK")
            try require(files(in: f.trial) == source, "rollback attempt did not touch source")
            try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.root.path)
            try expectError("read-only storage parent") { _ = try f.prepare() }
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.root.path)
            try require(f.releasePrefs.isEmpty && !manager.fileExists(atPath: f.release.path), "no apparent successful migration")
            try put(v016History, "history.json", in: f.trial)
            try expectError("competing active databases and arrays are ambiguous") { _ = try f.prepare() }
            try manager.removeItem(at: f.trial.appendingPathComponent("history.json"))
            var checks = 0
            try expectError("trial changed during staging") {
                _ = try f.prepare {
                    checks += 1
                    if checks == 2 { try! put("new metadata", "insertion-policy.json", in: f.trial) }
                    return false
                }
            }
            try require(!manager.fileExists(atPath: f.release.path), "changed source was never published")
            try manager.removeItem(at: f.trial.appendingPathComponent("insertion-policy.json"))
            checks = 0
            try expectError("competing destination") {
                _ = try f.prepare {
                    checks += 1
                    if checks == 2 { try! put("existing destination", "history.json", in: f.release) }
                    return false
                }
            }
            try require(files(in: f.release) == ["history.json": Data("existing destination".utf8)] && f.releasePrefs.isEmpty,
                        "completed directory activation cannot replace new release history")
            try require(files(in: f.trial) == source, "failure kept trial untouched")
            print("PASS live trial, rollback journal, read-only destination, ambiguous archive and destination conflict")
        }

        do {
            let f = try Fixture(root, "window-state-retry")
            f.preferences(trial: true, ["HistoryRetention": "never", "LearnFromCorrections": false])
            try trialDatabase(in: f.trial, rows: 2)
            let lock = f.root.appendingPathComponent(".whispermax-release-import.lock")
            try manager.createDirectory(at: lock, withIntermediateDirectories: false)
            try expectError("lock obstruction before reserving") { _ = try f.prepare() }
            f.preferences(trial: false, ["NSWindow Frame main": "first"])
            try manager.removeItem(at: lock)
            try expectError("window preference did not bypass the pending import") { _ = try f.prepare(inUse: { true }) }
            f.preferences(trial: false, ["NSWindow Frame main": "second"])
            var checks = 0
            _ = try f.prepare {
                checks += 1
                if checks == 2 { f.preferences(trial: false, ["NSWindow Frame main": "moved"]) }
                return false
            }
            try require(!f.prepare() && f.releasePrefs["NSWindow Frame main"] as? String == "moved" &&
                        f.releasePrefs["HistoryRetention"] as? String == "never" &&
                        f.releasePrefs["LearnFromCorrections"] as? Bool == false &&
                        Library(directory: f.release).load().isEmpty, "retained the window change and trial privacy choices")
            print("PASS window autosave before reservation, during deferred import and at publication")
        }

        do {
            let f = try Fixture(root, "privacy-retry")
            try trialDatabase(in: f.trial, rows: 2)
            f.preferences(trial: true, ["HistoryRetention": "never", "LearnFromCorrections": false])
            let source = try files(in: f.trial)
            try expectError("live trial fails before staging") { _ = try f.prepare(inUse: { true }) }

            f.preferences(trial: false, ["LearnFromCorrections": true])
            try put("accidental partial launch write", "audio-input-preference.json", in: f.release)
            try expectError("late files/preferences do not override the durable decision") { _ = try f.prepare() }
            try manager.removeItem(at: f.release)
            try expectError("late preferences alone do not override the decision") { _ = try f.prepare() }
            f.preferences(trial: false, [:])
            try require(!f.prepare() && !f.prepare(), "retry and reopen still import the trial's choices")
            try require(f.releasePrefs["HistoryRetention"] as? String == "never" &&
                        f.releasePrefs["LearnFromCorrections"] as? Bool == false, "both privacy choices survive")
            try require(Library(directory: f.release).load().isEmpty && files(in: f.trial) == source,
                        "no trial text was retained or rewritten")
            print("PASS failed preparation, intervening writes, privacy retry and reopen")
        }

        do {
            let f = try Fixture(root, "wal")
            try trialDatabase(in: f.trial, rows: 2, mode: "WAL")
            let writer = try openDatabase(at: f.trial)
            try sql(writer, "DELETE FROM history;")
            let inUse = try files(in: f.trial)
            try require(inUse["history.sqlite3-wal"] != nil, "real WAL fixture is present")
            try expectError("journaled trial") { _ = try f.prepare() }
            try require(files(in: f.trial) == inUse, "WAL migration did not checkpoint or write")
            sqlite3_close(writer)
            let quiescent = try files(in: f.trial)
            try expectError("checkpointed WAL mode is deliberately unsupported") { _ = try f.prepare() }
            try require(files(in: f.trial) == quiescent && f.releasePrefs.isEmpty, "checkpointed WAL did not create journal files")
            print("PASS active and checkpointed WAL defer without touching the source")
        }

        do {
            let f = try Fixture(root, "resume")
            try trialDatabase(in: f.trial, rows: 2)
            f.preferences(trial: true, ["ShortcutModifier": "shift", "RestoreClipboard": false])
            try require(!f.prepare(), "initial import")
            let receipt = f.release.appendingPathComponent(".release-storage.plist")
            let pending: [String: Any] = ["ShortcutModifier": "shift", "RestoreClipboard": false, "OpenAtLoginDefaultHandled": true]
            let payload = try PropertyListSerialization.data(fromPropertyList: pending, format: .binary, options: 0)
            try payload.write(to: receipt)
            f.preferences(trial: false, ["ShortcutModifier": "command"])
            try expectError("the release key now conflicts with interrupted import") { _ = try f.prepare() }
            try require(f.releasePrefs["ShortcutModifier"] as? String == "command" && f.releasePrefs["RestoreClipboard"] == nil,
                        "kept conflicting release preferences")
            f.preferences(trial: false, ["ShortcutModifier": "shift", "Unrelated": "preserve"])
            try require(!f.prepare() && !f.prepare(), "process restart resumes pending defaults once")
            try require(f.releasePrefs["RestoreClipboard"] as? Bool == false && f.releasePrefs["Unrelated"] as? String == "preserve",
                        "finished interrupted preferences and preserved unrelated release key")
            let library = Library(directory: f.release)
            _ = library.load()
            try require(library.count == 2 && library.totals().values.reduce(0) { $0 + $1.dictations } == 2, "no duplicate text or totals")
            print("PASS interrupted preferences replay and conflict")
        }

        do {
            let cache = root.appendingPathComponent("cache/WhisperMax")
            let recordings = cache.appendingPathComponent("Recordings")
            try manager.createDirectory(at: recordings, withIntermediateDirectories: true)
            let header = Data([0x63, 0x61, 0x66, 0x66, 0, 1, 0, 0])
            for name in ["\(uid(1)).caf", "\(uid(2)).caf", "named-user.caf"] {
                let file = recordings.appendingPathComponent(name)
                try header.write(to: file)
                if name != "\(uid(2)).caf" {
                    try manager.setAttributes([.modificationDate: now.addingTimeInterval(-100_000)], ofItemAtPath: file.path)
                }
            }
            try put("not CAF", "Recordings/\(uid(3)).caf", in: cache)
            try manager.setAttributes([.modificationDate: now.addingTimeInterval(-100_000)],
                                      ofItemAtPath: recordings.appendingPathComponent("\(uid(3)).caf").path)
            let outside = root.appendingPathComponent("user.caf")
            try header.write(to: outside)
            try manager.createSymbolicLink(at: recordings.appendingPathComponent("\(uid(4)).caf"), withDestinationURL: outside)
            try manager.setAttributes([.modificationDate: now], ofItemAtPath: recordings.appendingPathComponent("\(uid(2)).caf").path)
            ModelLocator.cleanOldCaptureFiles(in: cache, now: now)
            try require(Set(try manager.contentsOfDirectory(atPath: recordings.path)) ==
                        ["\(uid(2)).caf", "\(uid(3)).caf", "\(uid(4)).caf", "named-user.caf"], "only known old capture CAF removed")
            try require(try Data(contentsOf: outside) == header, "unrelated linked file was preserved")
            print("PASS scoped old capture cache sweep")
        }
    }

    static func legacyDefaultCap(_ root: URL) throws {
        for modelsOnly in [false, true] {
            let f = try Fixture(root, modelsOnly ? "old-empty-models" : "implicit-v016-cap")
            if modelsOnly {
                try manager.createDirectory(at: f.release.appendingPathComponent("Models"), withIntermediateDirectories: true)
            } else {
                try legacy(in: f.release)
            }
            let source = try files(in: f.release)
            try require(!f.prepare() && f.releasePrefs["HistoryRetentionLimit"] as? Int == 1000, "marked the old implicit cap")
            try require(files(in: f.release) == source, "cap detection did not rewrite v0.1.6 storage")
            let library = Library(directory: f.release)
            let limit = f.releasePrefs["HistoryRetentionLimit"] as? Int
            _ = library.load(limit: limit, now: now)
            for number in 1...1001 {
                let row = TranscriptEntry(id: UUID(uuidString: uid(number + 10))!, text: "new row \(number)",
                    createdAt: now.addingTimeInterval(Double(number)), duration: 1, outcome: .pasted,
                    insertionTargetName: nil, insertionTargetBundleIdentifier: nil, modelName: "Fixture")
                library.append(row, limit: limit, now: row.createdAt)
            }
            try require(!f.prepare() && f.releasePrefs["HistoryRetentionLimit"] as? Int == 1000, "cap persisted after conversion")
            let reopened = Library(directory: f.release)
            _ = reopened.load(now: now.addingTimeInterval(2000))
            try require(reopened.count == 1000 && reopened.entry(id: UUID(uuidString: uid(11))!) == nil &&
                        reopened.entry(id: UUID(uuidString: uid(12))!) != nil, "reopen without a read limit confirms physical pruning")
            try require(reopened.totals().values.reduce(0) { $0 + $1.dictations } == 1001 + (modelsOnly ? 0 : 3), "cap did not trim numeric totals")
        }
        for choice in ["never", "forever", "oneMonth"] {
            let explicit = try Fixture(root, "explicit-" + choice)
            try legacy(in: explicit.release)
            explicit.preferences(trial: false, ["HistoryRetention": choice])
            try require(!explicit.prepare() && explicit.releasePrefs["HistoryRetention"] as? String == choice &&
                        explicit.releasePrefs["HistoryRetentionLimit"] == nil, "explicit retention wins over inference")
        }
        let trial = try Fixture(root, "capped-jsonl")
        try put(v016History, "history-migrated.json", in: trial.trial)
        let base = String(v016History.split(separator: "\n")[1].trimmingCharacters(in: .whitespaces).dropLast())
        let rows = (1...1001).map { base.replacingOccurrences(of: uid(1), with: uid($0)) }
        try put(rows.joined(separator: "\n"), "history.jsonl", in: trial.trial)
        try require(!trial.prepare() && trial.releasePrefs["HistoryRetentionLimit"] as? Int == 1000,
                    "JSONL migration persists the implicit cap")
        let capped = Library(directory: trial.release)
        _ = capped.load()
        try require(capped.count == 1000 && capped.entry(id: UUID(uuidString: uid(1))!) == nil &&
                    capped.totals().values.reduce(0) { $0 + $1.dictations } == 1001, "cap applied before publication, retained lifetime totals")
        print("PASS v0.1.6 implicit cap with 1001 appends and disk reopen; explicit choices preserved")
    }

    private static func child(_ f: Fixture, action: String) throws {
        if action == "compete" {
            try put("", "competing", in: f.root)
            try require(!f.prepare(inUse: { true }), "second importer should find the completed receipt")
        } else {
            var checks = 0
            try require(!f.prepare {
                checks += 1
                if checks == 2 {
                    try! put("", "staged", in: f.root)
                    _ = try! FileHandle.standardInput.read(upToCount: 1)
                }
                return false
            }, "child finished the trial import")
        }
    }

    private static func startChild(_ f: Fixture, action: String) throws -> (Process, Pipe) {
        let process = Process()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = [f.root.deletingLastPathComponent().path, f.root.lastPathComponent, action]
        process.standardInput = input
        try process.run()
        return (process, input)
    }

    private static func waitFor(_ name: String, from process: Process, fixture f: Fixture) throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !manager.fileExists(atPath: f.root.appendingPathComponent(name).path) {
            try require(process.isRunning && .now < deadline, "child didn't reach \(name)")
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private static func crashAndConcurrency(_ root: URL) throws {
        let first = UUID(uuidString: uid(1))!
        for mode in ["crash", "completed", "concurrent"] {
            let f = try Fixture(root, mode)
            try trialDatabase(in: f.trial, rows: 2)
            Library(directory: f.trial).keepRecording([0, 0.25, -0.25], id: first)
            let source = try files(in: f.trial)
            let (worker, input) = try startChild(f, action: "stage")
            defer {
                if worker.isRunning { kill(worker.processIdentifier, SIGKILL); worker.waitUntilExit() }
            }
            try waitFor("staged", from: worker, fixture: f)
            let name = try manager.contentsOfDirectory(atPath: f.root.path).first { $0.hasPrefix(".whispermax-release-import-") }!
            let stage = f.root.appendingPathComponent(name)
            let held = try files(in: stage)
            let wav = "Recordings/\(first.uuidString).wav"
            try require(held["history.sqlite3"]?.range(of: Data("source text 0".utf8)) != nil &&
                        held[wav] == source[wav] && held[wav]?.starts(with: Data("RIFF".utf8)) == true,
                        "actual staged SQLite and PCM WAV reached disk")

            if mode == "concurrent" {
                let (other, _) = try startChild(f, action: "compete")
                defer {
                    if other.isRunning { kill(other.processIdentifier, SIGKILL); other.waitUntilExit() }
                }
                try waitFor("competing", from: other, fixture: f)
                Thread.sleep(forTimeInterval: 0.2)
                try require(other.isRunning && (try files(in: stage)) == held, "second importer waited without touching live stage")
                try input.fileHandleForWriting.write(contentsOf: Data([0]))
                worker.waitUntilExit()
                other.waitUntilExit()
                try require(worker.terminationStatus == 0 && other.terminationStatus == 0, "both serialized importers finished")
            } else {
                kill(worker.processIdentifier, SIGKILL)
                worker.waitUntilExit()
                try require(worker.terminationReason == .uncaughtSignal && worker.terminationStatus == SIGKILL, "child really died")
                if mode == "completed" {
                    // Simulate reopening a completed release while an earlier authorized stage is still present.
                    try trialDatabase(in: f.release, rows: 1)
                    let receipt = f.release.appendingPathComponent(".release-storage.plist")
                    try PropertyListSerialization.data(fromPropertyList: [:], format: .binary, options: 0).write(to: receipt)
                } else {
                    try put("foreign", "notes.txt", in: stage)
                    try manager.createSymbolicLink(at: stage.appendingPathComponent("learning.json"), withDestinationURL: f.trial)
                    try put("unowned", ".whispermax-release-import-foreign/history.sqlite3", in: f.root)
                    try manager.createSymbolicLink(
                        at: f.root.appendingPathComponent(".whispermax-release-import-link"), withDestinationURL: f.trial)
                }
                try require(!f.prepare(inUse: { mode == "completed" }), "reopen reclaims abandoned stage before normal launch")
                if mode == "completed" {
                    try require(!manager.fileExists(atPath: stage.path), "completed receipt also reclaims the whole abandoned stage")
                } else {
                    let leftover = try manager.contentsOfDirectory(atPath: stage.path)
                    try require(Set(leftover) == ["learning.json", "notes.txt"], "both text and WAV purged; unrelated contents untouched")
                    try require(try manager.destinationOfSymbolicLink(atPath: stage.appendingPathComponent("learning.json").path)
                                == f.trial.path && manager.destinationOfSymbolicLink(atPath: f.root.appendingPathComponent(".whispermax-release-import-link").path)
                                == f.trial.path, "symlinks were never deleted or followed")
                    let foreign = f.root.appendingPathComponent(".whispermax-release-import-foreign/history.sqlite3")
                    try require(try String(contentsOf: foreign, encoding: .utf8) == "unowned", "unmarked sibling was left alone")
                }
            }

            let library = Library(directory: f.release)
            try require(!library.load().isEmpty, "completed import is readable")
            if mode != "completed" {
                try require(files(in: f.release)[wav] == source[wav], "reclaimed or concurrent data reached Release once")
            }
            try require(library.clearHistory(includingRecordings: true) && !f.prepare(), "clear and reopen")
            try require(Library(directory: f.release).load().isEmpty && !manager.fileExists(atPath: library.recordingsDirectory.path),
                        "reopen did not resurrect text or WAV")
            try require(files(in: f.trial) == source, "trial text and WAV remain untouched")
        }
        let f = try Fixture(root, "reserved-stage-link")
        try trialDatabase(in: f.trial, rows: 1)
        let source = try files(in: f.trial)
        try expectError("staging is reserved before any files are copied") { _ = try f.prepare(inUse: { true }) }
        let reservation = f.root.appendingPathComponent(".whispermax-release-import.pending")
        let token = try String(contentsOf: reservation, encoding: .utf8)
        let reserved = f.root.appendingPathComponent(".whispermax-release-import-" + token)
        try manager.createSymbolicLink(at: reserved, withDestinationURL: f.trial)
        try require(!f.prepare() && files(in: f.trial) == source, "the recorded stage path is never followed if replaced by a link")
        try require(try manager.destinationOfSymbolicLink(atPath: reserved.path) == f.trial.path, "the reserved symlink was preserved")
        print("PASS real SIGKILL, receipt recovery, text and WAV cleanup, foreign paths, Clear and concurrent importers")
    }

    @MainActor
    static func modelFallback(_ root: URL) async throws {
        enum ModelError: String, LocalizedError {
            case verification, warmup, download
            var errorDescription: String? { rawValue }
        }
        let release = root.appendingPathComponent("release-models"), trial = root.appendingPathComponent("trial-models")
        try put("synthetic trial pack", ".fluid-speech-pro-delivery/pack", in: trial)
        let before = try files(in: trial)
        for failure in [ModelError.verification, .warmup] {
            var events: [String] = []
            let model: String = try await ModelLocator.prepareModel(release: release, trial: trial, isLegacy: { _ in false },
                verify: { directory in
                    let source = directory.deletingLastPathComponent()
                    events.append("verify " + source.lastPathComponent)
                    if source.path == release.path && failure == .verification { throw failure }
                    return directory.appendingPathComponent("pack")
                }, warm: { url in
                    let source = url.deletingLastPathComponent().deletingLastPathComponent()
                    events.append("warm " + source.lastPathComponent)
                    if source.path == release.path { throw failure }
                    return try String(contentsOf: url, encoding: .utf8)
                }, downloadAndWarm: { _ in throw ModelError.download })
            let warmRelease = failure == .warmup ? ["warm release-models"] : []
            try require(model == "synthetic trial pack" &&
                        events == ["verify release-models"] + warmRelease + ["verify trial-models", "warm trial-models"],
                        "failed Release verification/warmup reaches offline trial candidate first")
        }

        try put("legacy trial", "fluid-parakeet-pro-coreml", in: trial)
        let offlineLegacy: String = try await ModelLocator.prepareModel(release: release, trial: trial,
            isLegacy: { manager.fileExists(atPath: $0.path) }, verify: { directory in
                try require(directory.deletingLastPathComponent().path == release.path, "trial legacy precedes trial delivery")
                return directory
            }, warm: { url in
                if url.deletingLastPathComponent().path == release.path { throw ModelError.warmup }
                return try String(contentsOf: url, encoding: .utf8)
            }, downloadAndWarm: { _ in throw ModelError.download })
        try require(offlineLegacy == "legacy trial", "original read-only trial pack also works offline")
        try manager.removeItem(at: trial.appendingPathComponent("fluid-parakeet-pro-coreml"))

        var unexpected = false
        do {
            let _: String = try await ModelLocator.prepareModel(release: release, trial: trial, isLegacy: { _ in false },
                verify: { _ in throw CancellationError() }, warm: { _ in unexpected = true; return "" },
                downloadAndWarm: { _ in unexpected = true; return "" })
            throw CheckFailure(description: "cancellation was swallowed")
        } catch is CancellationError {}
        try require(!unexpected, "cancellation did not warm or download any candidate")
        do {
            let _: String = try await ModelLocator.prepareModel(release: release, trial: trial, isLegacy: { _ in false },
                verify: { directory in
                    if directory.deletingLastPathComponent().path == release.path { throw ModelError.verification }
                    return directory
                }, warm: { _ in throw ModelError.warmup }, downloadAndWarm: { _ in throw ModelError.download })
            throw CheckFailure(description: "all model candidates should fail")
        } catch let failure as ModelLocator.ModelPreparationFailure {
            try require(failure.terminal as? ModelError == .download && failure.localFailures ==
                        ["Release verified model: verification", "trial verified model: warmup"], "all failure details were retained")
        }
        try require(files(in: trial) == before && !manager.fileExists(atPath: release.path), "model fallbacks were read only")
        print("PASS injected release verification and warmup failures, offline fallback, cancellation and diagnostics")
    }

}
