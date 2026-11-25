import Foundation
import os
import SQLite3

final class HistoryStorage {
    private let db: OpaquePointer
    private let access: NSRecursiveLock
    private static let locks = OSAllocatedUnfairLock(uncheckedState: NSMapTable<NSString, NSRecursiveLock>.strongToWeakObjects())
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ url: URL, readOnly: Bool = false) throws {
        var handle: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw CocoaError(.fileReadUnknown)
        }
        db = handle
        access = Self.locks.withLock { locks in
            let path = url.standardizedFileURL.path as NSString
            if let lock = locks.object(forKey: path) { return lock }
            let lock = NSRecursiveLock()
            locks.setObject(lock, forKey: path)
            return lock
        }
        sqlite3_busy_timeout(db, 50)
        if !readOnly {
            guard sqlite3_db_readonly(db, "main") == 0 else { throw CocoaError(.fileWriteNoPermission) }
            try run("PRAGMA journal_mode=DELETE")
            try run("PRAGMA secure_delete=ON")
        }
    }

    deinit { sqlite3_close(db) }

    func run(_ sql: String, _ arguments: [Any] = [], row: (OpaquePointer) throws -> Bool = { _ in true }) throws {
        access.lock()
        defer { access.unlock() }
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else {
            throw CocoaError(prepared == SQLITE_BUSY ? .fileLocking : .fileReadUnknown)
        }
        defer { sqlite3_finalize(stmt) }
        try bind(arguments, to: stmt)
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            if try !row(stmt) { return }
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw CocoaError(step == SQLITE_BUSY ? .fileLocking : .fileWriteUnknown) }
    }

    private func bind(_ arguments: [Any], to stmt: OpaquePointer) throws {
        for (index, argument) in arguments.enumerated() {
            let column = Int32(index + 1)
            let result: Int32
            switch argument {
            case let value as Int: result = sqlite3_bind_int64(stmt, column, Int64(value))
            case let value as Double: result = sqlite3_bind_double(stmt, column, value)
            case let value as String:
                result = value.withCString { sqlite3_bind_text(stmt, column, $0, Int32(value.utf8.count), Self.transient) }
            default: result = sqlite3_bind_null(stmt, column)
            }
            guard result == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    func transaction(_ kind: String = "IMMEDIATE", _ work: () throws -> Void) throws {
        access.lock()
        defer { access.unlock() }
        try run("BEGIN \(kind)")
        do {
            try work()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func integer(_ sql: String, _ arguments: [Any] = []) throws -> Int {
        var value = 0
        try run(sql, arguments) { value = Int(sqlite3_column_int64($0, 0)); return false }
        return value
    }

    static func text(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        guard let bytes = sqlite3_column_text(stmt, column) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(stmt, column))), as: UTF8.self)
    }

    static let columns = "id,body,created,duration,outcome,app,bundle,model"
    static let order = "ORDER BY created DESC, seq DESC"

    func create() throws {
        try run("""
            CREATE TABLE IF NOT EXISTS history (
                seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL, body TEXT NOT NULL, created REAL NOT NULL,
                duration REAL NOT NULL, outcome TEXT NOT NULL, app TEXT, bundle TEXT, model TEXT NOT NULL
            )
            """)
        try run("CREATE INDEX IF NOT EXISTS chronological ON history(created DESC, seq DESC)")
        try run("CREATE INDEX IF NOT EXISTS identity ON history(id)")
        try run("CREATE TABLE IF NOT EXISTS totals (day TEXT PRIMARY KEY, words INTEGER, seconds REAL, dictations INTEGER)")
        try run("CREATE TABLE IF NOT EXISTS failed (id TEXT PRIMARY KEY, created REAL)")
    }

    func insert(_ entry: TranscriptEntry, number: Int? = nil) throws {
        try run("INSERT INTO history(seq,\(Self.columns)) VALUES (?,?,?,?,?,?,?,?,?)", [
            number as Any, entry.id.uuidString, entry.text, entry.createdAt.timeIntervalSinceReferenceDate, entry.duration,
            entry.outcome.rawValue, entry.insertionTargetName as Any, entry.insertionTargetBundleIdentifier as Any, entry.modelName,
        ])
    }

    static func entry(_ stmt: OpaquePointer) throws -> TranscriptEntry {
        guard let id = text(stmt, 0).flatMap(UUID.init(uuidString:)), let body = text(stmt, 1),
              let outcome = text(stmt, 4).flatMap(InsertionOutcome.init(rawValue:)), let model = text(stmt, 7)
        else { throw CocoaError(.fileReadCorruptFile) }
        return TranscriptEntry(id: id, text: body, createdAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 2)),
                               duration: sqlite3_column_double(stmt, 3), outcome: outcome,
                               insertionTargetName: text(stmt, 5), insertionTargetBundleIdentifier: text(stmt, 6), modelName: model)
    }

    func entries(_ clause: String, _ arguments: [Any] = []) throws -> [TranscriptEntry] {
        var rows: [TranscriptEntry] = []
        try run("SELECT \(Self.columns) FROM history \(clause)", arguments) { rows.append(try Self.entry($0)); return true }
        return rows
    }

    func add(_ total: DailyTotal, day: String) throws {
        try run("""
            INSERT INTO totals VALUES (?,?,?,?) ON CONFLICT(day) DO UPDATE SET
            words=words+excluded.words, seconds=seconds+excluded.seconds, dictations=dictations+excluded.dictations
            """, [day, total.words, total.seconds, total.dictations])
    }

    func scan<Row, Value>(
        _ columns: String, cutoff: Double, limit: Int, batchSize: Int = 128, into initial: Value,
        read: (OpaquePointer) -> Row, add: (inout Value, Int, Row) -> Void
    ) throws -> Value {
        while !Task.isCancelled {
            do {
                let version = try integer("PRAGMA data_version")
                var cursor = (Double.infinity, Int.max), remaining = limit, result = initial
                while remaining > 0 && !Task.isCancelled {
                    let size = min(batchSize, remaining)
                    var rows: [(Int, Row)] = []
                    try run("""
                        SELECT seq,created,\(columns) FROM history WHERE created=? AND seq<?
                        UNION ALL
                        SELECT seq,created,\(columns) FROM history WHERE created>=? AND created<?
                        \(Self.order) LIMIT ?
                        """, [cursor.0, cursor.1, cutoff, cursor.0, size]) {
                        cursor = (sqlite3_column_double($0, 1), Int(sqlite3_column_int64($0, 0)))
                        rows.append((cursor.1, read($0)))
                        return true
                    }
                    for (number, row) in rows { add(&result, number, row) }
                    if rows.count < size { break }
                    remaining -= rows.count
                }
                // A writer can commit between pages. Publish only a complete, stable scan.
                if !Task.isCancelled, try integer("PRAGMA data_version") == version { return result }
            } catch let error as CocoaError where error.code == .fileLocking { continue }
        }
        throw CancellationError()
    }

    func recordings(_ cutoff: Double) throws -> [RecognitionRecording] {
        var recordings: [RecognitionRecording] = []
        try run("SELECT id,created FROM failed WHERE created>=? ORDER BY created DESC", [cutoff]) {
            if let id = Self.text($0, 0).flatMap(UUID.init(uuidString:)) {
                recordings.append(.init(id: id, createdAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double($0, 1))))
            }
            return true
        }
        return recordings
    }
}
