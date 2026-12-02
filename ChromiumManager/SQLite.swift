// MARK: - SQLite.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum SQLValue: Equatable {
    case integer(Int64)
    case real(Double)
    case text(String)
    /// A TEXT cell whose bytes are not valid UTF-8 (Chromium stores some encrypted cookie values
    /// this way). Kept byte-for-byte and written back as TEXT.
    case rawText(Data)
    case blob(Data)
    case null

    /// Package encoding: integers and text map to plain JSON; the rest are tagged objects.
    var json: JSON {
        switch self {
        case .integer(let i): return .number(String(i))
        case .real(let d): return .object([("real", .string(String(d)))])
        case .text(let s): return .string(s)
        case .rawText(let b): return .object([("rawText", .string(b.base64EncodedString()))])
        case .blob(let b): return .object([("blob", .string(b.base64EncodedString()))])
        case .null: return .null
        }
    }

    /// The bytes of a BLOB or TEXT cell. Chromium reads its encrypted columns as blobs, which
    /// SQLite returns for either storage class.
    var bytes: Data? {
        switch self {
        case .blob(let b), .rawText(let b): return b
        case .text(let s): return Data(s.utf8)
        default: return nil
        }
    }

    /// The same storage class (BLOB or TEXT) holding different bytes.
    func replacingBytes(_ data: Data) -> SQLValue {
        if case .blob = self { return .blob(data) }
        return SQLValue.text(exactly: data)
    }

    /// `.text` only if the bytes survive a round trip through String unchanged (rejects invalid
    /// UTF-8 and anything a decoder might normalize, such as a byte-order mark); else `.rawText`.
    static func text(exactly data: Data) -> SQLValue {
        let s = String(decoding: data, as: UTF8.self)
        return Data(s.utf8) == data ? .text(s) : .rawText(data)
    }

    init(json: JSON) throws {
        switch json {
        case .null: self = .null
        case .string(let s): self = .text(s)
        case .number(let n):
            guard let i = Int64(n) else { throw ManagerError("Invalid integer cell \(n)") }
            self = .integer(i)
        case .object:
            if let r = json["real"]?.stringValue, let d = Double(r) { self = .real(d) }
            else if let b = json["blob"]?.stringValue, let d = Data(base64Encoded: b) { self = .blob(d) }
            else if let b = json["rawText"]?.stringValue, let d = Data(base64Encoded: b) { self = .rawText(d) }
            else { throw ManagerError("Invalid tagged cell") }
        default: throw ManagerError("Invalid cell")
        }
    }
}

final class Database {
    private var handle: OpaquePointer?
    let path: String

    init(_ url: URL, readOnly: Bool) throws {
        path = url.path
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        let rc = sqlite3_open_v2(path, &handle, flags | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            sqlite3_close(handle)
            throw ManagerError("Cannot open \(url.lastPathComponent): \(msg)")
        }
        sqlite3_extended_result_codes(handle, 1)
    }

    deinit { sqlite3_close(handle) }

    private func fail(_ context: String) -> ManagerError {
        ManagerError("\((path as NSString).lastPathComponent): \(context): \(String(cString: sqlite3_errmsg(handle)))")
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ bytes: Data) -> Int32 {
        // Explicit length, so text containing NUL bytes is stored whole.
        // An empty value must still bind as '' (a nil pointer would bind NULL).
        guard !bytes.isEmpty else { return sqlite3_bind_text(stmt, index, "", 0, SQLITE_TRANSIENT) }
        return bytes.withUnsafeBytes {
            sqlite3_bind_text(stmt, index, $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(bytes.count), SQLITE_TRANSIENT)
        }
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw fail(sql) }
    }

    func query(_ sql: String, _ binds: [SQLValue] = []) throws -> [[SQLValue]] {
        var rows: [[SQLValue]] = []
        try each(sql, binds) { rows.append($0) }
        return rows
    }

    func each(_ sql: String, _ binds: [SQLValue] = [], _ body: ([SQLValue]) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw fail(sql) }
        defer { sqlite3_finalize(stmt) }
        for (i, v) in binds.enumerated() {
            let idx = Int32(i + 1)
            let rc: Int32
            switch v {
            case .integer(let n): rc = sqlite3_bind_int64(stmt, idx, n)
            case .real(let d): rc = sqlite3_bind_double(stmt, idx, d)
            case .text(let s): rc = bindText(stmt, idx, Data(s.utf8))
            case .rawText(let b): rc = bindText(stmt, idx, b)
            case .blob(let b):
                rc = b.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32(b.count), SQLITE_TRANSIENT) }
            case .null: rc = sqlite3_bind_null(stmt, idx)
            }
            guard rc == SQLITE_OK else { throw fail("bind") }
        }
        let count = sqlite3_column_count(stmt)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return }
            guard rc == SQLITE_ROW else { throw fail(sql) }
            var row: [SQLValue] = []
            row.reserveCapacity(Int(count))
            for c in 0..<count {
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_INTEGER: row.append(.integer(sqlite3_column_int64(stmt, c)))
                case SQLITE_FLOAT: row.append(.real(sqlite3_column_double(stmt, c)))
                case SQLITE_TEXT:
                    let n = Int(sqlite3_column_bytes(stmt, c))
                    let data = n == 0 ? Data() : Data(bytes: sqlite3_column_text(stmt, c), count: n)
                    // Never let String repair invalid UTF-8: keep those bytes exactly.
                    row.append(SQLValue.text(exactly: data))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(stmt, c))
                    row.append(.blob(n == 0 ? Data() : Data(bytes: sqlite3_column_blob(stmt, c), count: n)))
                default: row.append(.null)
                }
            }
            try body(row)
        }
    }

    func tableExists(_ name: String) throws -> Bool {
        try !query("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [.text(name)]).isEmpty
    }

    struct Column { let name: String; let notNull: Bool; let hasDefault: Bool; let primaryKey: Bool }

    func columns(_ table: String) throws -> [Column] {
        try query("PRAGMA table_info(\"\(table)\")").map {
            guard case .text(let name) = $0[1] else { throw ManagerError("Bad table_info row") }
            return Column(name: name, notNull: $0[3] == .integer(1), hasDefault: $0[4] != .null, primaryKey: $0[5] != .integer(0))
        }
    }

    /// Every row of a damaged table that can still be read, in rowid order: the rows before the
    /// damage, then the rest probed in rowid ranges (each failing range one rowid at a time), so
    /// one bad page costs only the rows on it. `unreadable` counts rowids that failed to read;
    /// `reachedEnd` is false when the damage hid where the table ends, so more may be lost.
    func salvageRows(_ table: String, columns: [String]) throws -> (rows: [[SQLValue]], unreadable: Int, reachedEnd: Bool) {
        let list = columns.map { "\"\($0)\"" }.joined(separator: ",")
        var rows: [[SQLValue]] = []
        var last: Int64 = .min
        do {
            try each("SELECT rowid, \(list) FROM \"\(table)\" ORDER BY rowid") { row in
                if case .integer(let id) = row[0] { last = id }
                rows.append(Array(row.dropFirst()))
            }
            return (rows, 0, true)
        } catch {}
        // The table's last rowid; when even that can't be read, keep what came before the damage.
        guard case .integer(let top)? = try? query("SELECT max(rowid) FROM \"\(table)\"").first?.first else {
            return (rows, 0, false)
        }
        var unreadable = 0
        var start = last == .min ? (try? query("SELECT min(rowid) FROM \"\(table)\"").first?.first).flatMap {
            if case .integer(let n) = $0 { return n }; return nil } ?? 1 : last + 1
        let chunk: Int64 = 256
        while start <= top {
            try Task.checkCancellation()
            let end = start > top - chunk ? top : start + chunk - 1
            let sql = "SELECT \(list) FROM \"\(table)\" WHERE rowid BETWEEN ? AND ? ORDER BY rowid"
            if let found = try? query(sql, [.integer(start), .integer(end)]) {
                rows += found
            } else {
                for id in start...end {
                    if let found = try? query("SELECT \(list) FROM \"\(table)\" WHERE rowid=?", [.integer(id)]) {
                        rows += found
                    } else {
                        unreadable += 1
                    }
                }
            }
            if end == top { break }
            start = end + 1
        }
        return (rows, unreadable, true)
    }

    func integrityCheck() throws {
        let result = try query("PRAGMA integrity_check")
        guard result.count == 1, result[0].first == .text("ok") else {
            throw ManagerError("\((path as NSString).lastPathComponent) failed SQLite integrity check")
        }
    }
}
