// MARK: - Extensions.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import CryptoKit
import Foundation

/// The extensions component: every unpacked extension's folder, plus the data it stored, so it can
/// be loaded again from `~/Documents/Chromium Manager/Extensions`. Chromium can't be made to load
/// them on its own, so the user adds each one with "Load unpacked".
///
/// An unpacked extension's ID is a hash of its folder's path, unless its manifest has a "key".
/// Moving the folder changes the ID, so its stored settings are restored under the ID it will have
/// in its new place. IndexedDB names its origin inside its files, so it comes along only when the
/// ID stays the same.
///
/// Package layout: `extensions/<folder>/` (the extension) and `extension-data/<folder>/<kind>/`.
enum ExtensionStore {
    /// `~/Documents/Chromium Manager/Extensions`, created and kept by the app.
    static var folder: URL { BackupEngine.defaultFolder.appendingPathComponent("Extensions") }

    /// Profile folders holding chrome.storage data, one subfolder per extension ID. Only the folder
    /// name carries the ID, so the data moves to a new ID unchanged.
    static let storageKinds = ["Local Extension Settings", "Sync Extension Settings"]

    /// Chromium's `location` value for an extension loaded with "Load unpacked".
    static let unpackedLocation = JSON.number("4")

    struct Entry {
        let id: String
        let folder: String
        let sourcePath: String
        let storage: [String]
        let indexedDB: [String]

        var json: JSON {
            .object([("id", .string(id)), ("folder", .string(folder)), ("sourcePath", .string(sourcePath)),
                     ("storage", .array(storage.map { .string($0) })), ("indexedDB", .array(indexedDB.map { .string($0) }))])
        }

        init(id: String, folder: String, sourcePath: String, storage: [String], indexedDB: [String]) {
            (self.id, self.folder, self.sourcePath, self.storage, self.indexedDB) = (id, folder, sourcePath, storage, indexedDB)
        }

        init(json: JSON) throws {
            func strings(_ key: String) throws -> [String] {
                guard let a = json[key]?.arrayValue else { throw ManagerError("Malformed extension entry") }
                return try a.map { guard let s = $0.stringValue else { throw ManagerError("Malformed extension entry") }; return s }
            }
            guard let id = json["id"]?.stringValue, ExtensionStore.isValidID(id), let folder = json["folder"]?.stringValue,
                  let source = json["sourcePath"]?.stringValue,
                  !folder.isEmpty, !folder.contains("/"), folder != ".", folder != ".." else {
                throw ManagerError("Malformed extension entry")
            }
            (self.id, self.folder, self.sourcePath) = (id, folder, source)
            storage = try strings("storage").filter(ExtensionStore.storageKinds.contains)
            indexedDB = try strings("indexedDB").filter { $0.hasPrefix("chrome-extension_\(id)_") && !$0.contains("/") }
        }
    }

    // MARK: Backup

    /// Copies every unpacked extension of the profile into `work` and returns the list to save.
    /// `step` is told before each extension, and may throw to stop the backup.
    /// An extension whose files can't be read is reported to `salvage`; salvaging, it is left out.
    static func capture(secure: JSON, prefs: JSON, profileDir: URL, into work: URL, salvage: Salvage = .strict, log: Log,
                        step: (Int, Int) throws -> Void = { _, _ in }) throws -> [Entry] {
        let fm = FileManager.default
        // Chromium on macOS keeps extension settings in Secure Preferences; older files used Preferences.
        var seen = Set<String>()
        var found: [(id: String, path: String)] = []
        for doc in [secure, prefs] {
            guard case .object(let settings)? = doc.value(at: "extensions.settings") else { continue }
            for (id, e) in settings where e["location"] == unpackedLocation && !seen.contains(id) {
                guard let path = e["path"]?.stringValue, path.hasPrefix("/") else { continue }
                seen.insert(id)
                found.append((id, path))
            }
        }
        var entries: [Entry] = []
        var names = Set<String>()
        for (index, (id, path)) in found.sorted(by: { $0.path < $1.path }).enumerated() {
            try step(index, found.count)
            let source = URL(fileURLWithPath: path)
            guard fm.fileExists(atPath: source.appendingPathComponent("manifest.json").path) else {
                log("  Skipped \(id): its folder \(path) no longer exists")
                continue
            }
            // The package's checksums cover regular files only, so a link could change unnoticed.
            if let link = try firstSymbolicLink(in: source) {
                log("  Skipped \(source.lastPathComponent): it contains a symbolic link (\(link)), which a backup can't carry safely")
                continue
            }
            // Two extensions can live in folders with the same name.
            var folder = source.lastPathComponent, n = 2
            while names.contains(folder.lowercased()) { folder = "\(source.lastPathComponent) \(n)"; n += 1 }
            names.insert(folder.lowercased())

            let copy = work.appendingPathComponent("extensions/\(folder)")
            let data = work.appendingPathComponent("extension-data/\(folder)")
            var storage: [String] = [], indexedDB: [String] = []
            do {
                try createFolder(work.appendingPathComponent("extensions"))
                try fm.copyItem(at: source, to: copy)
                for kind in storageKinds {
                    let src = profileDir.appendingPathComponent("\(kind)/\(id)")
                    guard fm.fileExists(atPath: src.path) else { continue }
                    try createFolder(data.appendingPathComponent(kind), intermediate: true)
                    try fm.copyItem(at: src, to: data.appendingPathComponent("\(kind)/\(id)"))
                    storage.append(kind)
                }
                let idb = profileDir.appendingPathComponent("IndexedDB")
                for name in ((try? fm.contentsOfDirectory(atPath: idb.path)) ?? []).sorted() where name.hasPrefix("chrome-extension_\(id)_") {
                    try createFolder(data.appendingPathComponent("IndexedDB"), intermediate: true)
                    try fm.copyItem(at: idb.appendingPathComponent(name), to: data.appendingPathComponent("IndexedDB/\(name)"))
                    indexedDB.append(name)
                }
            } catch where !(error is CancellationError) && !Salvage.isWriteFailure(error) {
                try? fm.removeItem(at: copy)
                try? fm.removeItem(at: data)
                try salvage.damaged("Extension \(source.lastPathComponent) can't be read (\(error.localizedDescription))")
                salvage.note("Extension \(source.lastPathComponent): left out")
                continue
            }
            entries.append(Entry(id: id, folder: folder, sourcePath: path, storage: storage, indexedDB: indexedDB))
        }
        log("\(Component.extensions.title): \(entries.count) unpacked extensions")
        return entries
    }

    /// Checks the package's copies against the live folders they came from.
    static func verifyCapture(_ entries: [Entry], package: URL, profileDir: URL) throws {
        for e in entries {
            guard try sameTree(package.appendingPathComponent("extensions/\(e.folder)"), URL(fileURLWithPath: e.sourcePath)) else {
                throw ManagerError("Extension \(e.folder) did not read back identically; the backup was discarded")
            }
            let data = package.appendingPathComponent("extension-data/\(e.folder)")
            let pairs = e.storage.map { (data.appendingPathComponent("\($0)/\(e.id)"), profileDir.appendingPathComponent("\($0)/\(e.id)")) }
                + e.indexedDB.map { (data.appendingPathComponent("IndexedDB/\($0)"), profileDir.appendingPathComponent("IndexedDB/\($0)")) }
            for (a, b) in pairs where try !sameTree(a, b) {
                throw ManagerError("Data of extension \(e.folder) did not read back identically; the backup was discarded")
            }
        }
    }

    /// Checks that every listed extension and data folder is in the package, and that no two
    /// extensions would land in the same folder.
    static func checkPackage(_ data: JSON, package: URL) throws {
        _ = try usableEntries(data, package: package)
    }

    /// The package's extension entries that are whole: well-formed, with every listed folder
    /// present and none of their files in `damaged`. Each problem is reported to `salvage`;
    /// salvaging, the extension it belongs to is left out.
    static func usableEntries(_ data: JSON, package: URL, damaged: Set<String> = [], salvage: Salvage = .strict) throws -> [JSON] {
        let fm = FileManager.default
        var names = Set<String>()
        var kept: [JSON] = []
        for item in data["extensions"]?.arrayValue ?? [] {
            guard let e = try? Entry(json: item) else {
                try salvage.damaged("The backup has a malformed extension entry")
                continue
            }
            guard names.insert(e.folder.lowercased()).inserted else {
                try salvage.damaged("The backup lists the extension folder \(e.folder) twice")
                continue
            }
            let data = "extension-data/\(e.folder)"
            let required = ["extensions/\(e.folder)/manifest.json"] + e.storage.map { "\(data)/\($0)/\(e.id)" }
                + e.indexedDB.map { "\(data)/IndexedDB/\($0)" }
            if let missing = required.first(where: { !fm.fileExists(atPath: package.appendingPathComponent($0).path) }) {
                try salvage.damaged("\(missing) is missing from the backup")
                salvage.note("Extension \(e.folder): left out")
                continue
            }
            let owned = ["extensions/\(e.folder)/", "\(data)/"]
            if damaged.contains(where: { path in owned.contains { path.hasPrefix($0) } }) {
                salvage.note("Extension \(e.folder): left out")
                continue
            }
            kept.append(item)
        }
        return kept
    }

    // MARK: Restore

    /// Where one extension goes, and under which ID its data goes.
    struct Placement {
        let entry: Entry
        let destination: URL
        let newID: String
        /// The target's IndexedDB folders for this ID that the backup doesn't have; removed so the
        /// extension's IndexedDB matches the backup exactly.
        var staleIndexedDB: [String] = []
        var keepsID: Bool { newID == entry.id }

        func storageFolder(_ kind: String, in profileDir: URL) -> URL { profileDir.appendingPathComponent("\(kind)/\(newID)") }
    }

    /// Records, in the Extensions folder, which original extension folder each restored folder
    /// came from, so a restore never overwrites a different extension that another profile loads.
    static let sourcesFile = ".chromium-manager-sources.json"

    /// Folder name (lowercased) → the `sourcePath` of the extension restored there.
    static func readSources(in base: URL) -> [String: String] {
        guard case .object(let pairs)? = try? JSON.read(base.appendingPathComponent(sourcesFile)) else { return [:] }
        return Dictionary(pairs.compactMap { k, v in v.stringValue.map { (k.lowercased(), $0) } }, uniquingKeysWith: { _, last in last })
    }

    /// Decides each extension's place in `folder` (which must exist) before anything is written,
    /// so the snapshot can cover every path the restore will touch.
    ///
    /// An extension goes back into the folder it had before (same original folder, or identical
    /// contents from before this record existed). A folder held by a different extension is left
    /// alone, and this one gets the next free name ("Name 2", "Name 3", …), so its ID differs too.
    static func plan(_ data: JSON, package: URL, folder: URL, profileDir: URL) throws -> [Placement] {
        try checkPackage(data, package: package)
        let entries = try (data["extensions"]?.arrayValue ?? []).map(Entry.init(json:))
        // Chromium resolves the chosen folder's real path (symlinks and all) before hashing it.
        let base = try realPath(folder)
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: profileDir.appendingPathComponent("IndexedDB").path)) ?? []
        let sources = readSources(in: base)
        var claimed = Set<String>()
        return try entries.map { e in
            var name = e.folder, n = 2
            while true {
                let key = name.lowercased()
                let candidate = base.appendingPathComponent(name)
                if !claimed.contains(key) {
                    if !FileManager.default.fileExists(atPath: candidate.path) { break }
                    if let owner = sources[key] {
                        if owner == e.sourcePath { break }
                    } else if try sameTree(package.appendingPathComponent("extensions/\(e.folder)"), candidate) {
                        break
                    }
                }
                name = "\(e.folder) \(n)"; n += 1
            }
            claimed.insert(name.lowercased())
            let destination = base.appendingPathComponent(name)
            let id = keyID(manifest: package.appendingPathComponent("extensions/\(e.folder)/manifest.json"))
                ?? pathID(destination.path)
            var p = Placement(entry: e, destination: destination, newID: id)
            if p.keepsID {
                p.staleIndexedDB = existing.filter { $0.hasPrefix("chrome-extension_\(id)_") && !e.indexedDB.contains($0) }.sorted()
            }
            return p
        }
    }

    /// The paths a restore replaces, for the snapshot: the extension folders, the data folders,
    /// and the record of where each folder came from.
    static func touchedPaths(_ placements: [Placement], profileDir: URL) -> [URL] {
        var paths: [URL] = []
        if let first = placements.first {
            paths.append(first.destination.deletingLastPathComponent().appendingPathComponent(sourcesFile))
        }
        return paths + placements.flatMap { p -> [URL] in
            [p.destination] + p.entry.storage.map { p.storageFolder($0, in: profileDir) }
                + (p.keepsID ? (p.entry.indexedDB + p.staleIndexedDB).map { profileDir.appendingPathComponent("IndexedDB/\($0)") } : [])
        }
    }

    static func apply(_ placements: [Placement], package: URL, profileDir: URL, log: Log,
                      step: (Int, Int) throws -> Void = { _, _ in }) throws {
        let fm = FileManager.default
        for (i, p) in placements.enumerated() {
            try step(i, placements.count)
            try fm.replaceCopy(from: package.appendingPathComponent("extensions/\(p.entry.folder)"), to: p.destination)
            let data = package.appendingPathComponent("extension-data/\(p.entry.folder)")
            for kind in p.entry.storage {
                try createFolder(profileDir.appendingPathComponent(kind))
                try fm.replaceCopy(from: data.appendingPathComponent("\(kind)/\(p.entry.id)"), to: p.storageFolder(kind, in: profileDir))
            }
            if p.keepsID {
                for name in p.staleIndexedDB { try fm.removeItem(at: profileDir.appendingPathComponent("IndexedDB/\(name)")) }
                for name in p.entry.indexedDB {
                    try createFolder(profileDir.appendingPathComponent("IndexedDB"))
                    try fm.replaceCopy(from: data.appendingPathComponent("IndexedDB/\(name)"),
                                       to: profileDir.appendingPathComponent("IndexedDB/\(name)"))
                }
            } else if !p.entry.indexedDB.isEmpty {
                log("  \(p.entry.folder): its ID changes with its new place, so its IndexedDB data was left out")
            }
            if p.destination.lastPathComponent != p.entry.folder {
                log("  \(p.entry.folder): a different extension already uses that folder, so this one was restored to “\(p.destination.lastPathComponent)”")
            }
        }
        // Remember where each folder came from, keeping the other folders' records.
        if let base = placements.first?.destination.deletingLastPathComponent() {
            var sources = readSources(in: base)
            for p in placements { sources[p.destination.lastPathComponent.lowercased()] = p.entry.sourcePath }
            let json = JSON.object(sources.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) })
            try fm.writeAtomically(json.data, to: base.appendingPathComponent(sourcesFile))
        }
    }

    static func verify(_ placements: [Placement], package: URL, profileDir: URL,
                       step: (Int, Int) throws -> Void = { _, _ in }) throws {
        for (i, p) in placements.enumerated() {
            try step(i, placements.count)
            let data = package.appendingPathComponent("extension-data/\(p.entry.folder)")
            var pairs = [(package.appendingPathComponent("extensions/\(p.entry.folder)"), p.destination)]
            pairs += p.entry.storage.map { (data.appendingPathComponent("\($0)/\(p.entry.id)"), p.storageFolder($0, in: profileDir)) }
            if p.keepsID {
                pairs += p.entry.indexedDB.map { (data.appendingPathComponent("IndexedDB/\($0)"), profileDir.appendingPathComponent("IndexedDB/\($0)")) }
            }
            for (a, b) in pairs where try !sameTree(a, b) {
                throw ManagerError("Extension \(p.entry.folder) did not verify: \(b.path) differs from the backup")
            }
            for name in p.staleIndexedDB where FileManager.default.fileExists(atPath: profileDir.appendingPathComponent("IndexedDB/\(name)").path) {
                throw ManagerError("Extension \(p.entry.folder) did not verify: IndexedDB/\(name) is still there")
            }
        }
    }

    // MARK: IDs

    /// Chromium's ID for an extension loaded from `path`: SHA-256 of the path, first 16 bytes,
    /// each half-byte written as a letter from a to p.
    static func pathID(_ path: String) -> String { letters(SHA256.hash(data: Data(path.utf8))) }

    /// The ID fixed by the manifest's "key" (SHA-256 of the decoded public key), if it has one.
    static func keyID(manifest: URL) -> String? {
        guard let data = FileManager.default.contents(atPath: manifest.path),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any],
              let key = object["key"] as? String,
              // Chromium also accepts the key wrapped in PEM header and footer lines.
              let der = Data(base64Encoded: key.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }
                  .joined().filter { !$0.isWhitespace }), !der.isEmpty else { return nil }
        return letters(SHA256.hash(data: der))
    }

    private static func letters(_ digest: SHA256.Digest) -> String {
        String(digest.prefix(16).flatMap { [Character(UnicodeScalar(97 + ($0 >> 4))), Character(UnicodeScalar(97 + ($0 & 15)))] })
    }

    static func isValidID(_ id: String) -> Bool {
        id.count == 32 && id.allSatisfy { ("a"..."p").contains($0) }
    }

    // MARK: Helpers

    /// The first symbolic link inside `folder`, relative to it, if there is one.
    static func firstSymbolicLink(in folder: URL) throws -> String? {
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return nil }
        for case let url as URL in e where try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            return String(url.standardizedFileURL.path.dropFirst(folder.standardizedFileURL.path.count + 1))
        }
        return nil
    }

    /// Whether two folders hold the same files with the same contents.
    static func sameTree(_ a: URL, _ b: URL) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: a.path), fm.fileExists(atPath: b.path) else { return false }
        let files = try BackupPackage.relativeFiles(in: a)
        guard files == (try BackupPackage.relativeFiles(in: b)) else { return false }
        return files.allSatisfy { fm.contentsEqual(atPath: a.appendingPathComponent($0).path, andPath: b.appendingPathComponent($0).path) }
    }

    /// Whether two files, or two folders, have the same contents.
    static func sameItem(_ a: URL, _ b: URL) throws -> Bool {
        var aDir: ObjCBool = false, bDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: a.path, isDirectory: &aDir), fm.fileExists(atPath: b.path, isDirectory: &bDir),
              aDir.boolValue == bDir.boolValue else { return false }
        return aDir.boolValue ? try sameTree(a, b) : fm.contentsEqual(atPath: a.path, andPath: b.path)
    }

    static func realPath(_ url: URL) throws -> URL {
        guard let p = realpath(url.path, nil) else { throw ManagerError("\(url.path) does not exist") }
        defer { free(p) }
        return URL(fileURLWithPath: String(cString: p))
    }

    private static func createFolder(_ url: URL, intermediate: Bool = false) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: intermediate, attributes: [.posixPermissions: 0o700])
    }
}
