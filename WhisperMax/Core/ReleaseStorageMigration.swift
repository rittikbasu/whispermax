import CoreFoundation
import Darwin
import Engine
import Foundation

protocol ReleaseStoragePreferences {
    func persistentDomain(forName domainName: String) -> [String: Any]?
    func setPersistentDomain(_ domain: [String: Any], forName domainName: String)
    func synchronize() -> Bool
}

extension UserDefaults: ReleaseStoragePreferences {}

enum ReleaseStorageMigration {
    static let releaseID = "com.whispermax.app"
    static let trialID = "com.whispermax.fluid-speech-pro-trial"
    private static let freshReceipt = ["applyFirstLaunchDefault": true]
    private static let receiptName = ".release-storage.plist"
    private static let importName = ".whispermax-release-import"
    private static let stageAttribute = "com.whispermax.release-import"
    static let loginDefaultHandled = "OpenAtLoginDefaultHandled"

    private static let booleanKeys = ["LearnFromCorrections", "RestoreClipboard", loginDefaultHandled]
    private static let preferenceKeys = booleanKeys + ["ShortcutModifier", "HistoryRetention", "HistoryRetentionLimit"]
    private static let copyFiles = ["word-dictionary.json", "learning.json", "insertion-policy.json",
                                    "audio-input-preference.json", "onboarding-complete"]
    private static let historyFiles = ["history.sqlite3", "history.json", "history.jsonl", "history-migrated.json",
                                      "daily-totals.json", "daily-totals-retry.json", Library.incompleteTotalsFileName,
                                      Library.privacyErasureFileName]
    private static let sidecars = ["history.sqlite3-wal", "history.sqlite3-shm", "history.sqlite3-journal"]

    enum Failure: LocalizedError {
        case trialInUse, ambiguousTrial, releaseChanged

        var errorDescription: String? {
            switch self {
            case .trialInUse: "Quit the Fluid Speech Pro Trial before importing its data, then try again."
            case .ambiguousTrial: "Couldn’t safely import trial data. The trial files were kept for recovery."
            case .releaseChanged: "Release storage changed during import. Existing data was kept."
            }
        }
    }

    // True only on a fresh install; the caller may apply its fresh-install defaults.
    static func prepare(release: URL, trial: URL, defaults: ReleaseStoragePreferences, releaseID: String = Self.releaseID,
                        trialID: String = Self.trialID, now: Date = Date(), trialInUse: () -> Bool) throws -> Bool {
        let manager = FileManager.default
        let parent = release.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let lock = try lockImport(at: parent.appendingPathComponent(importName + ".lock"))
        defer { close(lock) }

        let decision = parent.appendingPathComponent(importName + ".pending")
        let priorStage = try pendingStageID(at: decision)
        if let priorStage { try reclaimStage(parent.appendingPathComponent(stageName(priorStage)), id: priorStage) }

        let receipt = release.appendingPathComponent(receiptName)
        let releaseFiles = try children(release)
        if releaseFiles.contains(receiptName) {
            let fresh = try finishPreferences(receipt, defaults: defaults, domain: releaseID)
            if priorStage != nil { try manager.removeItem(at: decision) }
            return fresh
        }

        let existingPreferences = defaults.persistentDomain(forName: releaseID) ?? [:]
        if !releaseFiles.isEmpty || !accountPreferences(existingPreferences).isEmpty {
            // An existing Release wins only before an import has been selected. A write during a
            // failed import must never turn a pending trial privacy choice into fresh defaults.
            guard priorStage == nil else { throw Failure.releaseChanged }
            try preserveLegacyLimit(files: releaseFiles, in: release, preferences: existingPreferences,
                                    defaults: defaults, domain: releaseID)
            return false
        }

        // Reserve the exact private stage before reading the trial. A killed process leaves enough
        // information to find its stage; unrelated names in Application Support are never scanned.
        let stageID = UUID().uuidString
        let staging = parent.appendingPathComponent(stageName(stageID))
        guard try attributes(staging) == nil else { throw Failure.releaseChanged }
        try Data(stageID.utf8).write(to: decision, options: .atomic)
        guard !trialInUse() else { throw Failure.trialInUse }
        let before = try snapshot(trial)
        let preferences = try trialPreferences(defaults, domain: trialID)
        let fresh = before.isEmpty && preferences.isEmpty

        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let token = Data(stageID.utf8)
        guard token.withUnsafeBytes({
            setxattr(staging.path, stageAttribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }) == 0 else {
            let error = posixError()
            _ = rmdir(staging.path)
            throw error
        }
        defer { try? reclaimStage(staging, id: stageID) }

        var pending = preferences
        if !fresh {
            if before[Library.privacyErasureFileName] != nil {
                pending["HistoryRetention"] = HistoryRetention.never.rawValue
                pending.removeValue(forKey: "HistoryRetentionLimit")
            }
            if pending["HistoryRetention"] == nil, pending["HistoryRetentionLimit"] == nil,
               before["history-migrated.json"] != nil {
                pending["HistoryRetentionLimit"] = 1000
            }
            let retention = (pending["HistoryRetention"] as? String).flatMap(HistoryRetention.init(rawValue:)) ?? .forever
            let ids = try Library.importTrialHistory(from: trial, into: staging, retention: retention,
                                                     limit: pending["HistoryRetentionLimit"] as? Int, now: now)
            if before[Library.incompleteTotalsFileName] != nil {
                try Data().write(to: staging.appendingPathComponent(Library.incompleteTotalsFileName))
            }
            for name in copyFiles where before[name] != nil {
                try manager.copyItem(at: trial.appendingPathComponent(name), to: staging.appendingPathComponent(name))
            }
            if before["word-dictionary.json"] != nil || before["learning.json"] != nil {
                let dictionary = WordDictionaryStore(directory: staging)
                _ = try dictionary.load(writeOptions: [])
                guard !dictionary.cleanupFailed else { throw Failure.ambiguousTrial }
            }
            try copyRecordings(ids: ids, files: before, from: trial, into: staging)
            // Never register at login on a migrated account, including a trial that opted out.
            if pending[loginDefaultHandled] == nil { pending[loginDefaultHandled] = true }
        }

        // Stage writes use known filenames. Rename, rather than each write, publishes the import.
        try writeReceipt(fresh ? freshReceipt : pending, to: staging.appendingPathComponent(receiptName), writeOptions: [])
        guard !trialInUse(), try before == snapshot(trial),
              preferencesEqual(preferences, try trialPreferences(defaults, domain: trialID))
        else { throw Failure.trialInUse }
        let current = defaults.persistentDomain(forName: releaseID) ?? [:]
        guard preferencesEqual(accountPreferences(existingPreferences), accountPreferences(current)) else { throw Failure.releaseChanged }

        // POSIX rename can replace an empty directory, but refuses to replace a populated one.
        guard rename(staging.path, release.path) == 0 else {
            if errno == ENOTEMPTY || errno == EEXIST { throw Failure.releaseChanged }
            throw posixError()
        }
        let applyFirstLaunch = try finishPreferences(receipt, defaults: defaults, domain: releaseID)
        try manager.removeItem(at: decision)
        return applyFirstLaunch
    }

    private static func lockImport(at url: URL) throws -> Int32 {
        let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw posixError() }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw posixError() }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & 0o077 == 0 else { throw Failure.releaseChanged }
            while flock(fd, LOCK_EX) != 0 {
                if errno != EINTR { throw posixError() }
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func stageName(_ id: String) -> String { importName + "-" + id }

    private static func pendingStageID(at decision: URL) throws -> String? {
        guard let info = try attributes(decision) else { return nil }
        guard info[.type] as? FileAttributeType == .typeRegular,
              info[.ownerAccountID] as? UInt32 == geteuid(), info[.referenceCount] as? Int == 1,
              info[.size] as? Int == 36,
              let id = String(data: try Data(contentsOf: decision), encoding: .utf8),
              UUID(uuidString: id)?.uuidString == id else { throw Failure.releaseChanged }
        return id
    }

    private static func reclaimStage(_ stage: URL, id: String) throws {
        guard let info = try attributes(stage),
              info[.type] as? FileAttributeType == .typeDirectory,
              info[.ownerAccountID] as? UInt32 == geteuid(),
              info[.posixPermissions] as? Int == 0o700 else { return }
        let token = Data(id.utf8)
        var mark = Data(count: token.count)
        let size = mark.withUnsafeMutableBytes {
            getxattr(stage.path, stageAttribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        if size < 0, errno != ENOATTR, errno != ERANGE { throw posixError() }
        // A killed process may leave an unmarked empty directory before the ownership mark;
        // no data is written until it is marked. Never remove an unmarked directory.
        guard size == token.count, mark == token else { return }

        func removeKnownFiles(in directory: URL, isKnown: (String) -> Bool) throws {
            for name in try children(directory) where isKnown(name) {
                let file = directory.appendingPathComponent(name)
                guard try attributes(file)?[.type] as? FileAttributeType == .typeRegular else { continue }
                if unlink(file.path) != 0 && errno != ENOENT { throw posixError() }
            }
            // Use rmdir, so an unrelated file or symlink always keeps its directory.
            if rmdir(directory.path) != 0 && errno != ENOTEMPTY && errno != EEXIST { throw posixError() }
        }
        let recordings = stage.appendingPathComponent("Recordings")
        if try attributes(recordings)?[.type] as? FileAttributeType == .typeDirectory {
            try removeKnownFiles(in: recordings) { name in
                let id = String(name.dropLast(4))
                return name.hasSuffix(".wav") && UUID(uuidString: id)?.uuidString == id
            }
        }
        let stagedFiles = Set(copyFiles + historyFiles + sidecars + [receiptName])
        try removeKnownFiles(in: stage, isKnown: stagedFiles.contains)
    }

    private static func preserveLegacyLimit(files: Set<String>, in release: URL, preferences: [String: Any],
                                            defaults: ReleaseStoragePreferences, domain: String) throws {
        guard preferences["HistoryRetention"] == nil, preferences["HistoryRetentionLimit"] == nil,
              files.isDisjoint(with: historyFiles.filter { $0 != "history.json" }) else { return }
        if files.isDisjoint(with: ["history.json", "DebugRecordings", "model-download.resumedata"]) {
            let models = release.appendingPathComponent("Models")
            guard try attributes(models)?[.type] as? FileAttributeType == .typeDirectory else { return }
            let names = try children(models)
            guard names.isEmpty || names.contains("ggml-large-v3-turbo.bin") else { return }
        }
        defaults.setPersistentDomain(preferences.merging(["HistoryRetentionLimit": 1000]) { current, _ in current },
                                     forName: domain)
        guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
    }

    private struct Stamp: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
    }

    private static func attributes(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }

    private static func children(_ directory: URL) throws -> Set<String> {
        guard let info = try attributes(directory) else { return [] }
        guard info[.type] as? FileAttributeType == .typeDirectory else { throw Failure.ambiguousTrial }
        return Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    private static func snapshot(_ trial: URL) throws -> [String: Stamp] {
        let names = try children(trial)
        guard names.isDisjoint(with: sidecars) else { throw Failure.trialInUse }

        func stamp(_ name: String, folder: Bool = false) throws -> Stamp {
            guard let info = try attributes(trial.appendingPathComponent(name)),
                  info[.type] as? FileAttributeType == (folder ? .typeDirectory : .typeRegular),
                  let inode = info[.systemFileNumber] as? UInt64, let size = info[.size] as? UInt64,
                  let modified = info[.modificationDate] as? Date else { throw Failure.ambiguousTrial }
            return Stamp(inode: inode, size: size, modified: modified)
        }

        var result: [String: Stamp] = [:]
        for name in copyFiles + historyFiles where names.contains(name) { result[name] = try stamp(name) }
        if names.contains("history.sqlite3") {
            let handle = try FileHandle(forReadingFrom: trial.appendingPathComponent("history.sqlite3"))
            defer { try? handle.close() }
            // Opening even a read-only WAL database can create shared memory in the trial directory.
            guard let header = try handle.read(upToCount: 20), header.count == 20,
                  header[18] == 1, header[19] == 1 else { throw Failure.ambiguousTrial }
        }
        if names.contains("Recordings") {
            result["Recordings"] = try stamp("Recordings", folder: true)
            for name in try children(trial.appendingPathComponent("Recordings")) {
                let path = "Recordings/" + name
                guard name.hasSuffix(".wav"), let id = UUID(uuidString: String(name.dropLast(4))),
                      name == id.uuidString + ".wav" else { continue }
                result[path] = try stamp(path)
            }
        }
        // Unknown old history files are evidence of real trial data, but not a source we can import.
        guard !names.contains(where: { $0.hasPrefix("history-corrupt-") }) else { throw Failure.ambiguousTrial }
        return result
    }

    private static func copyRecordings(ids: [UUID], files: [String: Stamp], from trial: URL, into staging: URL) throws {
        let manager = FileManager.default
        let playable = ids.map { "Recordings/\($0.uuidString).wav" }.filter { files[$0] != nil }
        guard !playable.isEmpty else { return }
        try manager.createDirectory(at: staging.appendingPathComponent("Recordings"), withIntermediateDirectories: false)
        for path in playable.prefix(20) {
            try manager.copyItem(at: trial.appendingPathComponent(path), to: staging.appendingPathComponent(path))
        }
    }

    private static func trialPreferences(_ defaults: ReleaseStoragePreferences, domain: String) throws -> [String: Any] {
        let values = (defaults.persistentDomain(forName: domain) ?? [:]).filter { preferenceKeys.contains($0.key) }
        for (key, value) in values {
            let valid: Bool
            switch key {
            case "ShortcutModifier": valid = (value as? String).flatMap(ShortcutModifier.init(rawValue:)) != nil
            case "HistoryRetention": valid = (value as? String).flatMap(HistoryRetention.init(rawValue:)) != nil
            case "HistoryRetentionLimit": valid = (value as? Int).map { [100, 500, 1000].contains($0) } == true
            default: valid = CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
            }
            guard valid else { throw Failure.ambiguousTrial }
        }
        return values
    }

    // AppKit can autosave a window even when local storage failed to open.
    private static func accountPreferences(_ domain: [String: Any]) -> [String: Any] {
        domain.filter { key, _ in
            !["NSWindow Frame ", "NSWindow TabbedFrame ", "NSToolbar Configuration ", "NSSplitView Subview Frames "]
                .contains(where: key.hasPrefix)
        }
    }

    private static func preferencesEqual(_ first: [String: Any], _ second: [String: Any]) -> Bool {
        NSDictionary(dictionary: first).isEqual(to: second)
    }

    private static func writeReceipt(_ preferences: [String: Any], to receipt: URL,
                                     writeOptions: Data.WritingOptions = .atomic) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: preferences, format: .binary, options: 0)
        try data.write(to: receipt, options: writeOptions)
    }

    private static func finishPreferences(_ receipt: URL, defaults: ReleaseStoragePreferences, domain: String) throws -> Bool {
        guard try attributes(receipt)?[.type] as? FileAttributeType == .typeRegular,
              let pending = try PropertyListSerialization.propertyList(from: Data(contentsOf: receipt),
                                                                      options: [], format: nil) as? [String: Any] else { throw Failure.releaseChanged }
        let existing = defaults.persistentDomain(forName: domain) ?? [:]
        if preferencesEqual(pending, freshReceipt) {
            if existing[loginDefaultHandled] == nil { return true }
            try writeReceipt([:], to: receipt)
            return false
        }
        guard Set(pending.keys).isSubset(of: preferenceKeys) else { throw Failure.releaseChanged }
        guard !pending.isEmpty else { return false }
        for (key, value) in existing where preferenceKeys.contains(key) {
            // On restart, matching values may already have been committed. Never replace another choice.
            guard let migrated = pending[key], preferencesEqual([key: value], [key: migrated]) else {
                throw Failure.releaseChanged
            }
        }
        defaults.setPersistentDomain(existing.merging(pending) { current, _ in current }, forName: domain)
        guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
        try writeReceipt([:], to: receipt)
        return false
    }
}
