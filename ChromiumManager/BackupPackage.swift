// MARK: - BackupPackage.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

typealias Log = @Sendable (String) -> Void

/// Reports how far a backup or restore has got, and stops it at safe points once its task is canceled.
/// Each phase owns a slice of the bar; `step` places a count of finished items in that slice.
struct TaskProgress: Sendable {
    let report: @Sendable (Double) -> Void

    static let none = TaskProgress(report: { _ in })

    /// Throws `CancellationError` if the work was canceled, then reports `done` of `total`
    /// items finished within `lower...upper`.
    func step(_ lower: Double, _ upper: Double, _ done: Int, of total: Int) throws {
        try Task.checkCancellation()
        report(lower + (upper - lower) * Double(min(done, total)) / Double(max(total, 1)))
    }
}

/// A `.crbackup` package: a folder of plain JSON files (plus raw session files), with a
/// manifest listing the SHA-256 of every file. A package is only ever created complete:
/// it is assembled under a hidden temporary name and renamed into place after verification.
struct BackupPackage {
    static let fileExtension = "crbackup"
    static let formatVersion = 1

    let url: URL
    let manifest: JSON
    /// The components that can be restored: those the backup lists, minus any found damaged.
    let components: [Component]
    /// Components the backup lists but that were left out as damaged (only when salvaging).
    let leftOut: [Component]
    /// Package paths found damaged, missing or unexpected (only when salvaging).
    let damagedPaths: Set<String>
    /// Opened on a best-effort basis: damage was found and worked around.
    var salvaged: Bool { !damagedPaths.isEmpty || !leftOut.isEmpty || !verified }
    /// False when the manifest was unreadable, so no file could be checked against a checksum.
    let verified: Bool
    /// Component data replaced in memory by its usable part (extensions with damaged entries removed).
    private let overrides: [Component: JSON]

    var chromiumVersion: String? { manifest["chromiumVersion"]?.stringValue }
    var profile: String? { manifest["profile"]?.stringValue }
    var created: String? { manifest["created"]?.stringValue }

    /// Opens a package and verifies every file against the manifest. Any missing, altered or
    /// unexpected file is damage, reported to `salvage`: strict, the package doesn't open;
    /// salvaging, each component (or extension) a damaged file belongs to is left out, and the
    /// rest opens. `step` is told after each file.
    static func open(_ url: URL, salvage: Salvage = .strict, step: (Int, Int) throws -> Void = { _, _ in }) throws -> BackupPackage {
        let fm = FileManager.default
        let manifestURL = url.appendingPathComponent("manifest.json")
        var manifest: JSON?
        if fm.fileExists(atPath: manifestURL.path) {
            manifest = try salvage.readJSON(manifestURL, "The backup's manifest")
        } else if Component.allCases.contains(where: { fm.fileExists(atPath: url.appendingPathComponent($0.file).path)
                                                      || fm.fileExists(atPath: url.appendingPathComponent($0.rawValue).path) }) {
            try salvage.damaged("The backup's manifest is missing")
        } else {
            throw ManagerError("\(url.lastPathComponent) is not a Chromium Manager backup (no manifest)")
        }
        if let manifest {
            guard manifest["format"]?.stringValue == "chromium-manager-backup" else {
                throw ManagerError("\(url.lastPathComponent) is not a Chromium Manager backup")
            }
            guard manifest["formatVersion"] == .number(String(formatVersion)) else {
                throw ManagerError("Unsupported backup format version")
            }
        }
        var files: [(String, JSON)]?
        if case .object(let list)? = manifest?["files"] { files = list }
        else if manifest != nil { try salvage.damaged("The backup's manifest has no file list") }
        if files == nil { salvage.note("Without the manifest's checksums, files are checked only by whether they can be read") }

        // Before reading anything: a link could point at a huge or never-ending file. Links are
        // never read or restored; whatever they belong to is left out.
        var damaged = Set<String>()
        for link in try symbolicLinks(in: url) {
            try salvage.damaged("The backup contains a symbolic link, which its checksums can't cover: \(link)")
            damaged.insert(link)
        }
        func underLink(_ path: String) -> Bool { damaged.contains { path == $0 || path.hasPrefix($0 + "/") } }

        let present = try relativeFiles(in: url).filter { $0 != "manifest.json" && !underLink($0) }
        var intact = Set<String>()
        if let files {
            for (i, (path, hash)) in files.enumerated() {
                try step(i, files.count)
                guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else {
                    try salvage.damaged("The backup's manifest has an invalid path: \(path)")
                    continue
                }
                guard !underLink(path) else { continue }
                guard let data = fm.contents(atPath: url.appendingPathComponent(path).path) else {
                    try salvage.damaged("\(path) is missing from the backup")
                    damaged.insert(path)
                    continue
                }
                guard sha256Hex(data) == hash.stringValue else {
                    try salvage.damaged("\(path) does not match its checksum")
                    damaged.insert(path)
                    continue
                }
                intact.insert(path)
            }
            let listed = Set(files.map(\.0))
            for path in present where !listed.contains(path) {
                try salvage.damaged("The backup contains an unexpected file: \(path)")
                damaged.insert(path)
            }
        } else {
            for (i, path) in present.enumerated() {
                try step(i, present.count)
                if fm.isReadableFile(atPath: url.appendingPathComponent(path).path) { intact.insert(path) }
                else { try salvage.damaged("\(path) can't be read"); damaged.insert(path) }
            }
        }

        // Which components survive. Listed components (all of them, without a manifest) need
        // their files whole; any damaged file of theirs leaves the whole component out, except
        // extensions, which lose only the damaged extensions.
        let listed: [Component] = manifest.map { m in
            (m["components"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap(Component.init(rawValue:)) }
        } ?? Component.allCases.filter { c in
            intact.contains(c.file) || c.profileItemPath.map { item in intact.contains { $0.hasPrefix(item + "/") || $0 == item } } == true
        }
        // Without checksums, the key counts only if it parses.
        let keychainUsable = intact.contains("keychain.json")
            && (files != nil || (try? JSON.read(url.appendingPathComponent("keychain.json")))?["password"]?.stringValue != nil)
        var kept: [Component] = [], leftOut: [Component] = [], overrides: [Component: JSON] = [:]
        for c in listed {
            func drop(_ problem: String?) throws {
                if let problem { try salvage.damaged(problem) }
                salvage.note("\(c.title): left out of the restore")
                leftOut.append(c)
            }
            let has = c.profileItemPath.map { item in intact.contains { $0 == item || $0.hasPrefix(item + "/") } }
                .map { $0 || (c.profileItemMayBeAbsent && intact.contains(c.file)) }
                ?? intact.contains(c.file)
            let owned = [c.file] + (c.table != nil ? ["keychain.json"] : [])
            let hit = damaged.first { p in owned.contains(p) || c.profileItemPath.map { p == $0 || p.hasPrefix($0 + "/") } == true }
            if hit != nil { try drop(nil); continue }
            guard has else { try drop("The backup's \(c.title) data is missing"); continue }
            if c.table != nil && !keychainUsable { try drop("The backup's keychain.json is missing or unreadable"); continue }
            // Without checksums, a file is used only if it parses.
            if files == nil, intact.contains(c.file), (try? JSON.read(url.appendingPathComponent(c.file))) == nil {
                try drop("\(c.file) in the backup is not valid JSON"); continue
            }
            if c == .extensions {
                guard let data = try? JSON.read(url.appendingPathComponent(c.file)) else {
                    try drop("\(c.file) in the backup is not valid JSON"); continue
                }
                let usable = try ExtensionStore.usableEntries(data, package: url, damaged: damaged, salvage: salvage)
                if usable.count != data["extensions"]?.arrayValue?.count ?? 0 {
                    var trimmed = data
                    try trimmed.set("extensions", .array(usable))
                    overrides[c] = trimmed
                }
            }
            kept.append(c)
        }
        return BackupPackage(url: url, manifest: manifest ?? .object([]), components: kept, leftOut: leftOut,
                             damagedPaths: damaged, verified: files != nil, overrides: overrides)
    }

    /// Whether the package carries the component's profile item (rather than a record that the profile had none).
    func holdsProfileItem(_ component: Component) -> Bool {
        component.profileItemPath.map { FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) } ?? false
    }

    func read(_ component: Component) throws -> JSON {
        if let data = overrides[component] { return data }
        return try JSON.read(url.appendingPathComponent(component.file))
    }

    /// The backup's Keychain key; nil when it is absent or damaged.
    var safeStorage: OSCrypt? {
        guard !damagedPaths.contains("keychain.json"), let json = try? JSON.read(url.appendingPathComponent("keychain.json")),
              let pw = json["password"]?.stringValue else { return nil }
        return OSCrypt(password: pw)
    }

    /// Every symbolic link inside `folder`, relative to it, not descending into linked folders.
    static func symbolicLinks(in folder: URL) throws -> [String] {
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return [] }
        let base = folder.standardizedFileURL.path.count + 1
        var links: [String] = []
        for case let url as URL in e where try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            links.append(String(url.standardizedFileURL.path.dropFirst(base)))
        }
        return links
    }

    static func relativeFiles(in root: URL) throws -> [String] {
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var out: [String] = []
        let base = root.standardizedFileURL.path + "/"
        for case let file as URL in e {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  file.lastPathComponent != ".DS_Store" else { continue }
            out.append(String(file.standardizedFileURL.path.dropFirst(base.count)))
        }
        return out.sorted()
    }
}

enum BackupEngine {
    static let defaultFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Documents/Chromium Manager")

    /// Creates a verified package in `destination` and returns its URL.
    ///
    /// Canceling the calling task stops it at the next safe point with `CancellationError`. The
    /// hidden work folder is then removed, so a canceled backup leaves nothing behind. The only
    /// step it can't be stopped in is the final rename, after which the backup is complete.
    ///
    /// Damaged Chromium data is reported to `salvage`. Salvaging, what comes from a damaged file
    /// is left out, a damaged database keeps the rows that can still be read, and a component
    /// with nothing usable left is left out of the backup (and its manifest).
    static func backup(install: ChromiumInstall, profile: String, components: [Component],
                       destination: URL, salvage: Salvage = .strict, progress: TaskProgress = .none, log: Log) throws -> URL {
        // Slices of the bar: reading the profile, then checksumming, then verifying.
        let (read, hashed) = (0.7, 0.8)
        // Canceled before it began (during the progress row's fade-in): touch nothing, and
        // don't read the Keychain, which can ask for access.
        try Task.checkCancellation()
        guard !components.isEmpty else { throw ManagerError("Nothing selected to back up") }
        try install.requireNotRunning()
        let fm = FileManager.default
        let profileDir = install.profileDir(profile)
        guard fm.fileExists(atPath: profileDir.appendingPathComponent("Preferences").path) else {
            throw ManagerError("Profile \"\(profile)\" not found in \(install.userDataDir.path)")
        }
        // Only the folder itself: a missing parent usually means a disconnected drive, and creating
        // it would put the backup on the startup disk under /Volumes.
        if !fm.fileExists(atPath: destination.path) {
            guard fm.fileExists(atPath: destination.deletingLastPathComponent().path) else {
                throw ManagerError("The backup folder's location \(destination.deletingLastPathComponent().path) does not exist")
            }
            try fm.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        // A backup interrupted by a crash or power loss leaves its hidden work folder behind.
        for leftover in (try? fm.contentsOfDirectory(atPath: destination.path)) ?? []
        where leftover.hasPrefix(".") && leftover.contains(".\(BackupPackage.fileExtension).partial-") {
            try? fm.removeItem(at: destination.appendingPathComponent(leftover))
        }

        let stamp = timestamp()
        let name = "Chromium \(profile) \(stamp).\(BackupPackage.fileExtension)"
        let final = destination.appendingPathComponent(name)
        guard !fm.fileExists(atPath: final.path) else { throw ManagerError("\(name) already exists") }
        let work = destination.appendingPathComponent(".\(name).partial-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }

        // Nil: damaged, and salvaging, so the parts that come from that file are left out.
        let localState = try salvage.readJSON(install.localState, "Chromium's Local State file")
        let prefs = try salvage.readJSON(profileDir.appendingPathComponent("Preferences"), "The profile's Preferences file")
        let securePrefsURL = profileDir.appendingPathComponent("Secure Preferences")
        let securePrefs = fm.fileExists(atPath: securePrefsURL.path)
            ? try salvage.readJSON(securePrefsURL, "The profile's Secure Preferences file") : .object([])
        var saved: [Component] = []

        var crypt: OSCrypt?
        if components.contains(where: { $0.table != nil }) {
            log("Reading the Chromium Safe Storage key from the Keychain…")
            guard let c = try install.safeStorage() else {
                throw ManagerError("The \"\(SafeStorage.service)\" Keychain item does not exist")
            }
            crypt = c
            try write(.object([("service", .string(SafeStorage.service)), ("account", .string(SafeStorage.account)),
                               ("password", .string(c.password))]), to: work.appendingPathComponent("keychain.json"))
        }

        for (index, component) in components.enumerated() {
            try progress.step(0, read, index, of: components.count)
            // One component's share of the reading slice, for the extensions' own steps.
            let share = (lower: read * Double(index) / Double(components.count), upper: read * Double(index + 1) / Double(components.count))
            var parts: [(String, JSON)] = []
            // Parts whose file is damaged; salvaging, the component is saved without them.
            var lost = false
            if !component.localStatePaths.isEmpty {
                if let localState {
                    parts.append(("localState", PrefSet(capturing: component.localStatePaths, from: localState).json))
                } else { lost = true }
            }
            if component == .settings {
                if let prefs {
                    parts.append(("preferences", PrefSet(capturing: Component.settingsPaths(in: prefs), from: prefs, complete: true).json))
                } else { lost = true }
                if let localState {
                    if let entry = localState.value(at: Component.profileInfoPath(profile)) {
                        parts.append(("profileInfo", PrefSet(capturing: Component.profileInfoKeys, from: entry).json))
                    } else if salvage.enabled {
                        // A salvaged profile list (read from the profile folders) may not hold this profile.
                        salvage.note("Settings: the profile's name and avatar aren't in Chromium's profile list, so they were left out")
                    } else {
                        throw ManagerError("Profile \"\(profile)\" is not in Chromium's profile list")
                    }
                } else { lost = true }
            } else if component == .extensions {
                // The list is in Secure Preferences, or in Preferences when there is none.
                let hasSecure = securePrefs != nil && fm.fileExists(atPath: securePrefsURL.path)
                guard hasSecure || prefs != nil else {
                    salvage.note("\(component.title): left out (the list of extensions is in the damaged files)")
                    continue
                }
                if securePrefs == nil || prefs == nil {
                    salvage.note("\(component.title): any extension listed only in the damaged file is left out")
                }
                parts.append(("extensions", .array(try ExtensionStore.capture(
                    secure: securePrefs ?? .object([]), prefs: prefs ?? .object([]), profileDir: profileDir, into: work,
                    salvage: salvage, log: log,
                    step: { try progress.step(share.lower, share.upper, $0, of: $1) }).map(\.json))))
            } else if !component.preferencesPaths.isEmpty {
                if let prefs {
                    parts.append(("preferences", PrefSet(capturing: component.preferencesPaths, from: prefs).json))
                } else { lost = true }
            }
            if !component.securePaths.isEmpty {
                if let securePrefs {
                    parts.append(("securePreferences", PrefSet(capturing: component.securePaths, from: securePrefs).json))
                } else { lost = true }
            }
            if lost {
                if parts.isEmpty && component.table == nil && component.profileItem == nil {
                    salvage.note("\(component.title): left out (all of it is in the damaged files)")
                    continue
                }
                salvage.note("\(component.title): saved without the parts kept in the damaged files")
            }
            if let spec = component.table {
                guard let dump = try TableDump.capture(spec, profileDir: profileDir, salvage: salvage) else {
                    salvage.note("\(component.title): left out")
                    continue
                }
                let stats = dump.decryptStats(column: spec.encryptedColumn, crypt: crypt)
                // Chromium leaves a few values it can no longer read; a wrong key leaves nearly all unreadable.
                if stats.encrypted > 0 && stats.readable * 2 < stats.encrypted {
                    throw ManagerError("The Keychain key decrypts only \(stats.readable) of \(stats.encrypted) \(spec.table) values; refusing to make an unusable backup")
                }
                if stats.readable < stats.encrypted {
                    log("  Note: \(stats.encrypted - stats.readable) \(spec.table) values were already unreadable in Chromium; kept as-is")
                }
                parts.append(("table", dump.json))
                log("\(component.title): \(dump.rows.count) rows")
            }
            if let item = component.profileItem, let itemPath = component.profileItemPath {
                let source = profileDir.appendingPathComponent(item)
                if !fm.fileExists(atPath: source.path), component.profileItemMayBeAbsent {
                    try write(.object([("absent", .bool(true))]), to: work.appendingPathComponent(component.file))
                    log("\(component.title): none in this profile")
                    saved.append(component)
                    continue
                }
                guard fm.fileExists(atPath: source.path) else { throw ManagerError("This profile has no saved session") }
                if component == .bookmarks {
                    // Chromium's own format; never back up a file it would reject.
                    guard case .object? = try? JSON.read(source).value(at: "roots") else {
                        try salvage.damaged("The profile's Bookmarks file is damaged (Chromium couldn't read it either)")
                        salvage.note("\(component.title): left out")
                        continue
                    }
                }
                let folder = work.appendingPathComponent(component.rawValue)
                // Outside the catch below: a failure here is the backup folder's, not the profile's.
                try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                do {
                    try fm.copyItem(at: source, to: work.appendingPathComponent(itemPath))
                } catch where !(error is CancellationError) && !Salvage.isWriteFailure(error) {
                    try? fm.removeItem(at: folder)
                    try salvage.damaged("The profile's \(item) can't be read (\(error.localizedDescription))")
                    salvage.note("\(component.title): left out")
                    continue
                }
                if component == .tabs {
                    log("\(component.title): \(try BackupPackage.relativeFiles(in: source).count) session files")
                } else {
                    log("\(component.title): saved")
                }
            } else {
                try write(.object(parts), to: work.appendingPathComponent(component.file))
                if component.table == nil && component != .extensions { log("\(component.title): saved") }
            }
            saved.append(component)
        }
        guard !saved.isEmpty else { throw ManagerError("None of the selected items could be read, so no backup was made") }
        let components = saved

        var files: [(String, JSON)] = []
        let written = try BackupPackage.relativeFiles(in: work)
        for (i, path) in written.enumerated() {
            try progress.step(read, hashed, i, of: written.count)
            guard let data = fm.contents(atPath: work.appendingPathComponent(path).path) else {
                throw ManagerError("Cannot read back \(path)")
            }
            files.append((path, .string(sha256Hex(data))))
        }
        let names = (try? install.profiles()) ?? []
        let manifest: JSON = .object([
            ("format", .string("chromium-manager-backup")),
            ("formatVersion", .number(String(BackupPackage.formatVersion))),
            ("created", .string(ISO8601DateFormatter().string(from: Date()))),
            ("chromiumVersion", install.lastVersion.map(JSON.string) ?? .null),
            ("userDataDir", .string(install.userDataDir.path)),
            ("profile", .string(profile)),
            ("profileName", names.first(where: { $0.directory == profile }).map { .string($0.name) } ?? .null),
            ("components", .array(components.map { .string($0.rawValue) })),
            ("files", .object(files)),
        ] + (salvage.problems.isEmpty ? [] : [("damageLeftOut", .array(salvage.problems.map { .string($0) }))]))
        try write(manifest, to: work.appendingPathComponent("manifest.json"))

        // Chromium must not have started while we were reading.
        try install.requireNotRunning()
        let opened = try BackupPackage.open(work, step: { try progress.step(hashed, 0.95, $0, of: $1) })
        try verifyContents(opened, components: components, profileDir: profileDir, salvage: salvage.quiet(),
                           step: { try progress.step(0.95, 1, $0, of: $1) })
        // The last point at which the backup can be canceled.
        try Task.checkCancellation()
        guard rename(work.path, final.path) == 0 else {
            throw ManagerError("Cannot finalize backup: \(String(cString: strerror(errno)))")
        }
        log("Backup verified and saved: \(final.lastPathComponent)")
        return final
    }

    /// Reads the finished package back the way a restore would and checks it holds exactly
    /// what was captured: every file decodes, and every table matches the live database.
    static func verifyContents(_ package: BackupPackage, components: [Component], profileDir: URL,
                               salvage: Salvage = .strict, step: (Int, Int) throws -> Void = { _, _ in }) throws {
        for (i, c) in components.enumerated() {
            if let item = c.profileItem, let itemPath = c.profileItemPath {
                let live = profileDir.appendingPathComponent(item)
                if !package.holdsProfileItem(c) {
                    guard try package.read(c)["absent"] == .bool(true), !FileManager.default.fileExists(atPath: live.path) else {
                        throw ManagerError("\(c.title) did not read back identically; the backup was discarded")
                    }
                    continue
                }
                guard try ExtensionStore.sameItem(package.url.appendingPathComponent(itemPath), live) else {
                    throw ManagerError("\(c.title) did not read back identically; the backup was discarded")
                }
                continue
            }
            try step(i, components.count)
            let json = try package.read(c)
            for key in ["localState", "preferences", "securePreferences", "profileInfo"] {
                if let set = json[key] { _ = try PrefSet(json: set) }
            }
            if c == .extensions {
                let entries = try (json["extensions"]?.arrayValue ?? []).map(ExtensionStore.Entry.init(json:))
                try ExtensionStore.verifyCapture(entries, package: package.url, profileDir: profileDir)
            }
            if let spec = c.table {
                guard let t = json["table"] else { throw ManagerError("\(c.file) has no table data") }
                let saved = try TableDump(json: t)
                guard let live = try TableDump.capture(spec, profileDir: profileDir, salvage: salvage) else {
                    throw ManagerError("\(c.title) could not be read back; the backup was discarded")
                }
                guard saved.columns == live.columns, saved.rows == live.rows else {
                    throw ManagerError("\(c.title) did not read back identically; the backup was discarded")
                }
            }
        }
    }

    static func write(_ json: JSON, to url: URL) throws {
        try FileManager.default.writeAtomically(json.data, to: url)
    }

    static func timestamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: Date())
    }
}
