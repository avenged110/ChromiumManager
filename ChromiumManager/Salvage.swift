// MARK: - Salvage.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Damaged data (unreadable, malformed, or failing its checksum) found by a backup, a restore or
/// a package check that isn't salvaging. The app asks whether to go on on a best-effort basis.
struct DamagedDataError: LocalizedError {
    let problem: String
    var errorDescription: String? { problem }
}

/// How damaged data is treated. Strict (the default), the first damage stops the work with
/// `DamagedDataError` before anything is changed. Salvaging, each damaged part is logged and
/// left out, and the work goes on with everything that can still be read. Damaged data is never
/// carried into a backup or a profile: only the parts around it are used.
final class Salvage: @unchecked Sendable {
    let enabled: Bool
    private let log: Log
    private let record: Record

    private final class Record: @unchecked Sendable {
        let lock = NSLock()
        var problems: [String] = []
    }

    init(enabled: Bool, log: @escaping Log = { _ in }) {
        self.enabled = enabled
        self.log = log
        record = Record()
    }

    private init(enabled: Bool, log: @escaping Log, record: Record) {
        (self.enabled, self.log, self.record) = (enabled, log, record)
    }

    static var strict: Salvage { Salvage(enabled: false) }

    /// The same record and log, salvaging: for damage the user has already agreed to work around
    /// (a backup opened on a best-effort basis, checked again by its restore).
    func enabling() -> Salvage { enabled ? self : Salvage(enabled: true, log: log, record: record) }

    /// The same setting, logging nothing and recording apart: for reading something a second time.
    func quiet() -> Salvage { Salvage(enabled: enabled) }

    /// Reports damage. Strict, throws `DamagedDataError`; salvaging, logs and records it and
    /// returns, and the caller leaves the damaged part out.
    func damaged(_ problem: String) throws {
        guard enabled else { throw DamagedDataError(problem: problem) }
        record.lock.withLock { record.problems.append(problem) }
        log("  Damaged: \(problem)")
    }

    /// A line about what salvaging did (what was left out or kept).
    func note(_ line: String) { log("  \(line)") }

    /// Every damage reported while salvaging.
    var problems: [String] { record.lock.withLock { record.problems } }

    /// Reads a JSON file, reporting it as damaged when it can't be read or parsed. Nil: damaged,
    /// and salvaging, so whatever comes from this file is left out.
    func readJSON(_ url: URL, _ name: String) throws -> JSON? {
        do { return try JSON.read(url) } catch {
            try damaged("\(name) can't be read (\(error.localizedDescription))")
            return nil
        }
    }

    /// Whether a failed copy is the destination's fault (a full disk, a read-only or failing
    /// drive) rather than its source's, so it stops the work instead of counting as damage.
    static func isWriteFailure(_ error: any Error) -> Bool {
        func check(_ e: NSError) -> Bool {
            if e.domain == NSCocoaErrorDomain { return (CocoaError.Code.fileWriteUnknown.rawValue...CocoaError.Code.fileWriteVolumeReadOnly.rawValue).contains(e.code) }
            return e.domain == NSPOSIXErrorDomain && [ENOSPC, EDQUOT, EROFS].map(Int.init).contains(e.code)
        }
        let e = error as NSError
        return check(e) || (e.userInfo[NSUnderlyingErrorKey] as? NSError).map(check) == true
    }
}
