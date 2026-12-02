// MARK: - Restore.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Restores components of a verified package into a profile.
///
/// Order of operations:
/// 1. Verify the package and every precondition (Chromium closed, versions, schema, key).
/// 2. Snapshot every file that could be touched.
/// 3. Apply: SQLite tables inside single transactions, prefs files by atomic rename, Sessions by copy.
/// 4. Re-read everything from disk and compare with the backup.
/// Any failure in 3 or 4 puts the snapshot back, leaving the profile exactly as it was.
///
/// Canceling the calling task stops it at the next safe point with `CancellationError`: in 1
/// nothing has changed, in 2 the partial snapshot is removed, and in 3 or 4 it is treated as a
/// failure, so the snapshot goes back. Putting the snapshot back is never interrupted. Once
/// verification has passed, the restore is complete and can no longer be canceled.
///
/// Damage, in the backup or in the target profile, is found in 1 and reported to `salvage`
/// before anything changes. Salvaging, damaged parts of the backup are left out; a damaged
/// target database is rebuilt from the backup where Chromium can recreate it (Cookies) and left
/// alone otherwise; a damaged Preferences or Secure Preferences is rebuilt holding the restored
/// values (Chromium fills in the rest); and a damaged Local State is left alone, along with
/// whatever would have been restored into it. The snapshot keeps every damaged original.
enum RestoreEngine {
    static var snapshotRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Chromium Manager/Pre-restore Snapshots")
    }

    static func restore(package: BackupPackage, components: [Component], install: ChromiumInstall,
                        profile: String, extensionsFolder: URL = ExtensionStore.folder,
                        salvage: Salvage = .strict, progress: TaskProgress = .none, log: Log) throws {
        let fm = FileManager.default
        // Slices of the bar: checking the package, snapshot, writing, verifying.
        let (checked, snapped, written) = (0.2, 0.35, 0.75)
        try Task.checkCancellation()
        // The package may have been opened long before; check it again right before using it.
        // A backup already opened on a best-effort basis is checked again the same way.
        let package = try BackupPackage.open(package.url, salvage: package.salvaged ? salvage.enabling() : salvage,
                                             step: { try progress.step(0, checked, $0, of: $1) })
        var components = Component.allCases.filter { components.contains($0) }
        guard !components.isEmpty else { throw ManagerError("Nothing selected to restore") }
        for c in components where !package.components.contains(c) {
            guard package.leftOut.contains(c) else { throw ManagerError("The backup does not contain \(c.title)") }
            try salvage.damaged("The backup's \(c.title) data is damaged")
        }
        components = components.filter(package.components.contains)

        // 1. Preconditions
        try install.requireNotRunning()
        let profileDir = install.profileDir(profile)
        let prefsURL = profileDir.appendingPathComponent("Preferences")
        let secureURL = profileDir.appendingPathComponent("Secure Preferences")
        for url in [install.localState, prefsURL, secureURL] where !fm.fileExists(atPath: url.path) {
            throw ManagerError("\(url.lastPathComponent) is missing in \"\(profile)\". Launch Chromium once, quit it, then restore.")
        }
        guard let targetVersion = install.lastVersion else {
            throw ManagerError("Cannot tell which Chromium version this profile belongs to. Launch Chromium once, quit it, then restore.")
        }
        if let backupVersion = package.chromiumVersion, isOlder(targetVersion, than: backupVersion) {
            throw ManagerError("The backup is from Chromium \(backupVersion) but this profile is \(targetVersion). Restoring into an older Chromium is not supported.")
        }

        // Every component's data, decoded now so damage is found before anything changes.
        var data: [Component: JSON] = [:]
        for c in components {
            if c.profileItem != nil { data[c] = .object([]); continue }
            do {
                var d = try package.read(c)
                for key in ["localState", "preferences", "securePreferences", "profileInfo"] {
                    if let set = d[key] { _ = try PrefSet(json: set) }
                }
                if let t = d["table"] {
                    let dump = try TableDump(json: t, salvage: salvage)
                    if dump.rows.count != t["rows"]?.arrayValue?.count {
                        try d.set("table", dump.json)
                        salvage.note("\(c.title): the \(dump.rows.count) rows that are whole will be restored")
                    }
                }
                data[c] = d
            } catch where !(error is CancellationError) && !(error is DamagedDataError) {
                try salvage.damaged("The backup's \(c.title) data can't be read (\(error.localizedDescription))")
                salvage.note("\(c.title): left out")
            }
        }

        // The target's prefs files, read now for the same reason. Each is read only if needed.
        let needs = (local: data.values.contains { $0["localState"] != nil || $0["profileInfo"] != nil },
                     prefs: data.values.contains { $0["preferences"] != nil },
                     secure: data.values.contains { $0["securePreferences"] != nil } || data[.tabs] != nil)
        var localState = JSON.object([]), prefs = JSON.object([]), secure = JSON.object([])
        if needs.local {
            if let doc = try salvage.readJSON(install.localState, "Chromium's Local State file") {
                localState = doc
            } else {
                // Rebuilding it would lose every profile's place in Chromium's list, so it's left alone.
                for c in components {
                    guard var d = data[c], d["localState"] != nil || d["profileInfo"] != nil else { continue }
                    try d.set("localState", nil)
                    try d.set("profileInfo", nil)
                    if case .object(let rest) = d, rest.isEmpty, c.table == nil, c.profileItem == nil {
                        data[c] = nil
                        salvage.note("\(c.title): left out (all of it goes into the damaged Local State)")
                    } else {
                        data[c] = d
                        salvage.note("\(c.title): restored without the parts that go into the damaged Local State")
                    }
                }
            }
        }
        if needs.prefs, let doc = try salvage.readJSON(prefsURL, "This profile's Preferences file") { prefs = doc }
        else if needs.prefs { salvage.note("Preferences will be rebuilt with the restored settings; Chromium fills in the rest") }
        if needs.secure, let doc = try salvage.readJSON(secureURL, "This profile's Secure Preferences file") { secure = doc }
        else if needs.secure { salvage.note("Secure Preferences will be rebuilt with the restored settings; Chromium fills in the rest") }

        // Target databases. A damaged one is rebuilt from the backup where Chromium can recreate it.
        var rebuild = Set<Component>()
        for c in components {
            guard let spec = c.table, let tableJSON = data[c]?["table"] else { continue }
            let dump = try TableDump(json: tableJSON)
            switch try checkTable(dump, spec: spec, profileDir: profileDir, salvage: salvage) {
            case .ready: break
            case .rebuild:
                rebuild.insert(c)
                salvage.note("\(c.title): \(spec.database) will be rebuilt from the backup")
            case .skip:
                data[c] = nil
                salvage.note("\(c.title): left out")
            }
        }
        components = components.filter { data[$0] != nil }
        guard !components.isEmpty else { throw ManagerError("Nothing that was selected can be restored") }

        // Before the Keychain, which can ask for access.
        try progress.step(0, checked, 1, of: 1)
        var targetCrypt: OSCrypt?
        if components.contains(where: \.needsSafeStorage) {
            log("Reading the Chromium Safe Storage key from the Keychain…")
            if let c = try install.safeStorage() {
                targetCrypt = c
            } else {
                // A profile that never stored a secret has no key yet; adopt the backup's so its data needs no re-encryption.
                let password = package.safeStorage?.password ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
                if install.keychainOverride == nil { try SafeStorage.create(password: password) }
                targetCrypt = OSCrypt(password: password)
                log("Created the \(SafeStorage.service) Keychain item")
            }
        }
        let sourceCrypt = package.safeStorage
        if components.contains(where: { $0.table != nil }) && sourceCrypt == nil {
            throw ManagerError("The backup is missing its keychain.json")
        }
        if let s = sourceCrypt, let t = targetCrypt, s != t {
            log("This Mac's Safe Storage key differs from the backup's; encrypted values will be re-encrypted")
        }
        let signer = try targetCrypt.map { PrefSigner(deviceID: try PrefSigner.machineDeviceID(), crypt: $0) }
        var placements: [ExtensionStore.Placement] = []
        if let d = data[.extensions] {
            if !fm.fileExists(atPath: extensionsFolder.path) {
                try fm.createDirectory(at: extensionsFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            placements = try ExtensionStore.plan(d, package: package.url, folder: extensionsFolder, profileDir: profileDir)
        }

        // 2. Snapshot
        let snapshot = try Snapshot.take(install: install, profile: profile, components: components,
                                         extra: ExtensionStore.touchedPaths(placements, profileDir: profileDir),
                                         step: { try progress.step(checked, snapped, $0, of: $1) })
        log("Snapshot of current files: \(snapshot.root.path)")

        do {
            // 3. Apply. Tables take the first part of the slice, row by row; the rest is files.
            let tables = components.filter { $0.table != nil }
            let tableShare = tables.isEmpty ? 0 : (written - snapped) / 2
            for (i, c) in tables.enumerated() {
                if let spec = c.table, let tableJSON = data[c]?["table"] {
                    let (dump, removed) = try rowsToRestore(TableDump(json: tableJSON), component: c, data: data[c]!)
                    if removed > 0 { log("\(c.title): left out \(removed) of Chromium's built-in engines you never edited") }
                    let lower = snapped + tableShare * Double(i) / Double(tables.count)
                    let upper = snapped + tableShare * Double(i + 1) / Double(tables.count)
                    if rebuild.contains(c) {
                        // The snapshot holds the damaged files; restoreTable creates the database anew.
                        for suffix in ["", "-journal", "-wal", "-shm"] {
                            let file = profileDir.appendingPathComponent(spec.database + suffix)
                            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
                        }
                    }
                    let n = try restoreTable(dump, spec: spec, profileDir: profileDir, from: sourceCrypt!, to: targetCrypt!,
                                             step: { try progress.step(lower, upper, $0, of: $1) })
                    log("\(c.title): \(n) rows restored")
                }
            }

            let filesStart = snapped + tableShare
            try progress.step(filesStart, written, 0, of: 4)
            var touched = (local: false, prefs: false, secure: false)
            for c in components {
                if let set = try data[c]?["localState"].map(PrefSet.init(json:)) { try set.apply(to: &localState); touched.local = true }
                if let set = try data[c]?["preferences"].map(PrefSet.init(json:)) {
                    try set.expanded(against: prefs).apply(to: &prefs); touched.prefs = true
                }
                if let set = try data[c]?["profileInfo"].map(PrefSet.init(json:)) {
                    let path = Component.profileInfoPath(profile)
                    guard var entry = localState.value(at: path) else {
                        throw ManagerError("Profile \"\(profile)\" is not in Chromium's profile list. Launch Chromium once, quit it, then restore.")
                    }
                    try set.apply(to: &entry)
                    try localState.set(path, entry); touched.local = true
                }
                if let set = try data[c]?["securePreferences"].map(PrefSet.init(json:)) {
                    try set.apply(to: &secure, signer: signer!); touched.secure = true
                }
            }
            try progress.step(filesStart, written, 1, of: 4)
            if components.contains(.tabs) {
                if secure.value(at: "session.restore_on_startup") != .number("1") {
                    try signer!.set("session.restore_on_startup", .number("1"), in: &secure)
                    touched.secure = true
                    log("Set \"On startup\" to \"Continue where you left off\" so the restored tabs open")
                }
            }
            for c in components {
                guard let item = c.profileItem, let itemPath = c.profileItemPath else { continue }
                let live = profileDir.appendingPathComponent(item)
                if package.holdsProfileItem(c) {
                    try fm.replaceCopy(from: package.url.appendingPathComponent(itemPath), to: live)
                    log("\(c.title): restored")
                } else {
                    // The backed-up profile had none.
                    if fm.fileExists(atPath: live.path) { try fm.removeItem(at: live) }
                    log("\(c.title): restored (the backup has none, so this profile now has none)")
                }
            }
            try progress.step(filesStart, written, 2, of: 4)
            if components.contains(.extensions) {
                let (lower, upper) = (filesStart + (written - filesStart) / 2, filesStart + (written - filesStart) * 3 / 4)
                try ExtensionStore.apply(placements, package: package.url, profileDir: profileDir, log: log,
                                         step: { try progress.step(lower, upper, $0, of: $1) })
                log("\(Component.extensions.title): \(placements.count) restored to \(extensionsFolder.path)")
            }
            try progress.step(filesStart, written, 3, of: 4)
            if touched.secure { try signer!.seal(&secure); try writePrefs(secure, to: secureURL) }
            if touched.prefs { try writePrefs(prefs, to: prefsURL) }
            if touched.local { try writePrefs(localState, to: install.localState) }
            for c in components where c.table == nil && c.profileItem == nil && c != .extensions { log("\(c.title): restored") }

            // 4. Verify
            try verify(package: package, components: components, data: data, install: install,
                       profileDir: profileDir, source: sourceCrypt, target: targetCrypt, signer: signer,
                       step: { try progress.step(written, 0.95, $0, of: $1) })
            try ExtensionStore.verify(placements, package: package.url, profileDir: profileDir,
                                      step: { try progress.step(0.95, 1, $0, of: $1) })
            try install.requireNotRunning()
            // The last point at which the restore can be canceled; after this it is complete.
            try Task.checkCancellation()
            log("Verified: every restored value matches the backup")
            Snapshot.prune(keeping: Snapshot.kept, except: snapshot.root, log: log)
            if !placements.isEmpty {
                log("To finish restoring extensions, open chrome://extensions, turn on Developer mode, and use Load unpacked on each folder in \(extensionsFolder.path)")
            }
        } catch {
            log(error is CancellationError ? "Canceled; undoing the changes made so far" : "Restore failed: \(error.localizedDescription)")
            if install.runningPID() != nil {
                // Rewriting files under a running Chromium could corrupt them, so leave them alone.
                throw ManagerError("Chromium was started during the restore, so nothing was undone automatically. Quit Chromium, then copy the files in \(snapshot.root.path) back into \(install.userDataDir.path).")
            }
            log("Putting the snapshot back…")
            try snapshot.rollBack()
            log("Profile returned to its state before the restore")
            throw error
        }
    }

    // MARK: Tables

    enum TableDisposition { case ready, rebuild, skip }

    /// Whether the backup's table can go into this profile's database. A damaged database is
    /// reported to `salvage`; salvaging, it is rebuilt where Chromium can recreate it, else left out.
    static func checkTable(_ dump: TableDump, spec: TableSpec, profileDir: URL, salvage: Salvage = .strict) throws -> TableDisposition {
        let url = profileDir.appendingPathComponent(spec.database)
        // Creating the database takes its schema, and for cookies its version, which a backup
        // salvaged from a damaged database may lack; Chromium would discard a database without them.
        let canCreate = spec.createDatabaseIfMissing && !dump.schema.isEmpty
            && (!spec.requireSameMetaVersion || dump.metaValue("version") != nil)
        guard FileManager.default.fileExists(atPath: url.path) else {
            if canCreate { return .ready }
            if spec.createDatabaseIfMissing {
                try salvage.damaged("The backup's \(spec.table) data lacks the schema needed to create \(spec.database)")
                return .skip
            }
            throw ManagerError("\(spec.database) is missing. Launch Chromium once, quit it, then restore.")
        }
        // Read-only: this runs before the snapshot, so it must not change the file.
        let db = try Database(url, readOnly: true)
        do {
            try db.integrityCheck()
        } catch {
            try salvage.damaged("This profile's \(spec.database) database is damaged (\(error.localizedDescription))")
            return canCreate ? .rebuild : .skip
        }
        guard try db.tableExists(spec.table) else { throw ManagerError("\(spec.database) has no \(spec.table) table") }
        let target = try db.columns(spec.table)
        let targetNames = Set(target.map(\.name))
        if let missing = dump.columns.first(where: { !targetNames.contains($0) }) {
            throw ManagerError("This Chromium's \(spec.table) table has no \"\(missing)\" column; restoring would lose data")
        }
        if let required = target.first(where: { $0.notNull && !$0.hasDefault && !$0.primaryKey && !dump.columns.contains($0.name) }) {
            throw ManagerError("The backup's \(spec.table) data lacks the required \"\(required.name)\" column")
        }
        if spec.requireSameMetaVersion, try db.tableExists("meta") {
            let current = try db.query("SELECT value FROM meta WHERE key='version'").first?.first
            if let current, current != dump.metaValue("version") {
                throw ManagerError("\(spec.database) schema version differs from the backup's; cannot restore \(spec.table) safely")
            }
        }
        return .ready
    }

    /// The rows a restore writes. For search engines, Chromium's built-in engines (prepopulated
    /// and starter pack) that were never edited are left out, except the default, so only the
    /// engines you configured remain. Chromium puts its fallback engine back on its next launch,
    /// and re-adds the rest only when an update changes its built-in list.
    static func rowsToRestore(_ dump: TableDump, component: Component, data: JSON) -> (dump: TableDump, removed: Int) {
        guard component == .searchEngines,
              let prepopulated = dump.columns.firstIndex(of: "prepopulate_id"),
              let starter = dump.columns.firstIndex(of: "starter_pack_id"),
              let autoreplace = dump.columns.firstIndex(of: "safe_for_autoreplace"),
              let guid = dump.columns.firstIndex(of: "sync_guid") else { return (dump, 0) }
        let defaults = Set([
            data["preferences"]?["values"]?["default_search_provider"]?["guid"]?.stringValue,
            data["securePreferences"]?["values"]?["default_search_provider_data.template_url_data"]?["sync_guid"]?.stringValue,
        ].compactMap { $0 })
        func positive(_ v: SQLValue) -> Bool { if case .integer(let n) = v { return n > 0 }; return false }
        var kept = dump
        kept.rows = dump.rows.filter { row in
            let builtIn = positive(row[prepopulated]) || positive(row[starter])
            let unedited = row[autoreplace] == .integer(1)
            let isDefault = row[guid].bytes.map { defaults.contains(String(decoding: $0, as: UTF8.self)) } ?? false
            return !(builtIn && unedited && !isDefault)
        }
        return (kept, dump.rows.count - kept.rows.count)
    }

    static func restoreTable(_ dump: TableDump, spec: TableSpec, profileDir: URL, from source: OSCrypt, to target: OSCrypt,
                             step: (Int, Int) throws -> Void = { _, _ in }) throws -> Int {
        let url = profileDir.appendingPathComponent(spec.database)
        let creating = !FileManager.default.fileExists(atPath: url.path)
        if creating {
            // Chromium keeps its databases owner-only; create the file that way before SQLite opens it.
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw ManagerError("Cannot create \(spec.database)")
            }
        }
        let db = try Database(url, readOnly: false)
        try db.execute("PRAGMA journal_mode=TRUNCATE")
        try db.execute("BEGIN IMMEDIATE")
        do {
            if creating {
                for sql in dump.schema { try db.execute(sql) }
                for (k, v) in dump.meta { _ = try db.query("INSERT INTO meta(key, value) VALUES (?, ?)", [.text(k), v]) }
            }
            try db.execute("DELETE FROM \"\(spec.table)\"")
            let enc = dump.columns.firstIndex(of: spec.encryptedColumn)
            let insert = "INSERT INTO \"\(spec.table)\" (\(dump.columns.map { "\"\($0)\"" }.joined(separator: ","))) VALUES (\(dump.columns.map { _ in "?" }.joined(separator: ",")))"
            for (i, var row) in dump.rows.enumerated() {
                if i % 500 == 0 { try step(i, dump.rows.count) }
                if let enc, let b = row[enc].bytes { row[enc] = row[enc].replacingBytes(OSCrypt.reencrypt(b, from: source, to: target)) }
                _ = try db.query(insert, row)
            }
            for key in spec.metaKeys {
                if let v = dump.metaValue(key) {
                    _ = try db.query("INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", [.text(key), v])
                }
            }
            let check = try db.query("PRAGMA quick_check")
            guard check.count == 1, check[0].first == .text("ok") else { throw ManagerError("\(spec.database) failed its integrity check") }
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
        return dump.rows.count
    }

    // MARK: Verification

    static func verify(package: BackupPackage, components: [Component], data: [Component: JSON], install: ChromiumInstall,
                       profileDir: URL, source: OSCrypt?, target: OSCrypt?, signer: PrefSigner?,
                       step: (Int, Int) throws -> Void = { _, _ in }) throws {
        // A file the restore didn't need may be damaged; it is compared with nothing.
        let localState = (try? JSON.read(install.localState)) ?? .null
        let prefs = (try? JSON.read(profileDir.appendingPathComponent("Preferences"))) ?? .null
        let secure = (try? JSON.read(profileDir.appendingPathComponent("Secure Preferences"))) ?? .null
        for (i, c) in components.enumerated() {
            try step(i, components.count)
            let d = data[c]!
            var wrong: [String] = []
            if let s = try d["localState"].map(PrefSet.init(json:)) { wrong += s.mismatches(in: localState) }
            if let s = try d["preferences"].map(PrefSet.init(json:)) { wrong += s.expanded(against: prefs).mismatches(in: prefs) }
            if let s = try d["profileInfo"].map(PrefSet.init(json:)) {
                wrong += s.mismatches(in: localState.value(at: Component.profileInfoPath(profileDir.lastPathComponent)) ?? .null)
                    .map { "profile \($0)" }
            }
            if let s = try d["securePreferences"].map(PrefSet.init(json:)) {
                // Restoring tabs deliberately overrides the startup choice; that path is checked below.
                let overridden = components.contains(.tabs) ? ["session.restore_on_startup"] : []
                wrong += s.mismatches(in: secure).filter { !overridden.contains($0) }
                wrong += s.paths.filter { !signer!.verify($0, in: secure) }.map { "\($0) (signature)" }
            }
            guard wrong.isEmpty else { throw ManagerError("\(c.title) did not verify: \(wrong.joined(separator: ", "))") }

            if let spec = c.table, let t = d["table"] {
                let dump = try rowsToRestore(TableDump(json: t), component: c, data: d).dump
                let db = try Database(profileDir.appendingPathComponent(spec.database), readOnly: true)
                try db.integrityCheck()
                let list = dump.columns.map { "\"\($0)\"" }.joined(separator: ",")
                let actual = try db.query("SELECT \(list) FROM \"\(spec.table)\"")
                let enc = dump.columns.firstIndex(of: spec.encryptedColumn)
                func key(_ row: [SQLValue], _ crypt: OSCrypt?) -> String {
                    var row = row
                    if let enc, let b = row[enc].bytes, let plain = crypt?.decrypt(b) { row[enc] = .blob(plain) }
                    return JSON.array(row.map(\.json)).serialized()
                }
                let expected = dump.rows.map { key($0, source) }.sorted()
                guard actual.map({ key($0, target) }).sorted() == expected else {
                    throw ManagerError("\(c.title) did not verify: database rows differ from the backup")
                }
            }
            if let item = c.profileItem, let itemPath = c.profileItemPath {
                let live = profileDir.appendingPathComponent(item)
                let matches = package.holdsProfileItem(c)
                    ? try ExtensionStore.sameItem(package.url.appendingPathComponent(itemPath), live)
                    : !FileManager.default.fileExists(atPath: live.path)
                guard matches else {
                    throw ManagerError("\(item) did not verify")
                }
            }
            if c == .tabs {
                guard secure.value(at: "session.restore_on_startup") == .number("1"),
                      signer!.verify("session.restore_on_startup", in: secure) else {
                    throw ManagerError("Startup setting for restored tabs did not verify")
                }
            }
        }
        if components.contains(where: { !$0.securePaths.isEmpty || $0 == .tabs }), let signer {
            var resealed = secure
            try signer.seal(&resealed)
            guard resealed.value(at: "protection.super_mac") == secure.value(at: "protection.super_mac") else {
                throw ManagerError("Secure Preferences signature did not verify")
            }
        }
    }

    // MARK: Helpers

    static func writePrefs(_ json: JSON, to url: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        try FileManager.default.writeAtomically(json.data, to: url, permissions: perms)
    }

    /// Compares dotted versions numerically, component by component ("149.0.7827.155").
    static func isOlder(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let (p, q) = (i < x.count ? x[i] : 0, i < y.count ? y[i] : 0)
            if p != q { return p < q }
        }
        return false
    }
}

/// Byte-for-byte copies of every file a restore may touch, so it can be undone completely.
struct Snapshot {
    let root: URL
    /// Each live path, where its copy is in the snapshot, and whether it existed before the restore.
    let entries: [(live: URL, saved: String, existed: Bool)]

    /// `extra` are paths outside the user data folder (extension folders), saved under "Other".
    static func take(install: ChromiumInstall, profile: String, components: [Component], extra: [URL] = [],
                     step: (Int, Int) throws -> Void = { _, _ in }) throws -> Snapshot {
        let fm = FileManager.default
        var paths = ["Local State", "\(profile)/Preferences", "\(profile)/Secure Preferences"]
        for c in components {
            if let spec = c.table {
                paths += ["\(profile)/\(spec.database)", "\(profile)/\(spec.database)-journal", "\(profile)/\(spec.database)-wal",
                          "\(profile)/\(spec.database)-shm"]
            }
            if let item = c.profileItem { paths.append("\(profile)/\(item)") }
        }
        try fm.createDirectory(at: RestoreEngine.snapshotRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var root = RestoreEngine.snapshotRoot.appendingPathComponent("\(BackupEngine.timestamp()) \(profile)")
        var n = 2
        while fm.fileExists(atPath: root.path) {
            root = RestoreEngine.snapshotRoot.appendingPathComponent("\(BackupEngine.timestamp()) \(profile) \(n)")
            n += 1
        }
        try fm.createDirectory(at: root.appendingPathComponent(profile), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let targets = paths.map { (install.userDataDir.appendingPathComponent($0), $0) }
            + extra.enumerated().map { ($0.element, "Other/\($0.offset + 1)/\($0.element.lastPathComponent)") }
        var entries: [(URL, String, Bool)] = []
        do {
            for (i, (live, saved)) in targets.enumerated() {
                try step(i, targets.count)
                let exists = fm.fileExists(atPath: live.path)
                if exists {
                    let copy = root.appendingPathComponent(saved)
                    try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
                    try fm.copyItem(at: live, to: copy)
                }
                entries.append((live, saved, exists))
            }
        } catch {
            try? fm.removeItem(at: root)
            if error is CancellationError { throw error }
            throw ManagerError("Could not snapshot the current files (nothing was changed): \(error.localizedDescription)")
        }
        let list: JSON = .object([
            ("userDataDir", .string(install.userDataDir.path)),
            ("entries", .array(entries.map { .object([("path", .string($0.0.path)), ("saved", .string($0.1)), ("existed", .bool($0.2))]) })),
        ])
        try fm.writeAtomically(list.data, to: root.appendingPathComponent("snapshot.json"))
        return Snapshot(root: root, entries: entries)
    }

    /// How many snapshots are kept; older ones are removed after each successful restore.
    static let kept = 5

    /// Removes all but the newest `count` snapshots (by creation date), never `current`. Only
    /// folders with a snapshot.json are counted or removed. Failures are logged, not thrown: the
    /// restore itself has already succeeded.
    static func prune(keeping count: Int, except current: URL, root: URL = RestoreEngine.snapshotRoot, log: Log) {
        let fm = FileManager.default
        func created(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
        let listed: [URL] = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        let folders: [URL] = listed
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("snapshot.json").path) }
            .sorted { a, b in
                let (x, y) = (created(a), created(b))
                return x != y ? x > y : a.lastPathComponent > b.lastPathComponent
            }
        var keep: Set<String> = [current.standardizedFileURL.path]
        for f in folders.prefix(count) { keep.insert(f.standardizedFileURL.path) }
        var removed = 0
        for folder in folders where !keep.contains(folder.standardizedFileURL.path) {
            do { try fm.removeItem(at: folder); removed += 1 }
            catch { log("  Could not remove the old snapshot \(folder.lastPathComponent): \(error.localizedDescription)") }
        }
        if removed > 0 { log("Removed \(removed) older snapshot\(removed == 1 ? "" : "s"); the newest \(count) are kept") }
    }

    /// Puts every snapshotted path back. Paths that are already identical are skipped, and a
    /// failure on one path does not stop the others; all failures are reported together.
    func rollBack() throws {
        let fm = FileManager.default
        var failures: [String] = []
        for (live, path, existed) in entries {
            do {
                if existed {
                    let saved = root.appendingPathComponent(path)
                    if !fm.contentsEqual(atPath: saved.path, andPath: live.path) { try fm.replaceCopy(from: saved, to: live) }
                } else if fm.fileExists(atPath: live.path) {
                    try fm.removeItem(at: live)
                }
            } catch {
                failures.append("\(live.path): \(error.localizedDescription)")
            }
        }
        guard failures.isEmpty else {
            throw ManagerError("Could not fully undo the restore. Copy these back by hand from \(root.path): \(failures.joined(separator: "; "))")
        }
    }
}
