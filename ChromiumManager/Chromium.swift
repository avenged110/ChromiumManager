// MARK: - Chromium.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Darwin
import Foundation

/// A Chromium user data directory (the folder holding `Local State` and the profile folders).
struct ChromiumInstall {
    static let bundleID = "org.chromium.Chromium"
    static let defaultUserDataDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Chromium")

    let userDataDir: URL
    /// Uses this Safe Storage password instead of the Keychain (test profiles only; see --mock-keychain).
    var keychainOverride: String?

    var localState: URL { userDataDir.appendingPathComponent("Local State") }

    func profileDir(_ name: String) -> URL { userDataDir.appendingPathComponent(name) }

    /// Chromium version that last ran this user data directory, e.g. "149.0.7827.155".
    var lastVersion: String? {
        (try? String(contentsOf: userDataDir.appendingPathComponent("Last Version"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct Profile: Hashable { let directory: String; let name: String }

    func profiles() throws -> [Profile] {
        let state = try JSON.read(localState)
        guard case .object(let cache)? = state.value(at: "profile.info_cache") else { return [] }
        return cache.map { Profile(directory: $0.0, name: $0.1["name"]?.stringValue ?? $0.0) }
            .sorted { $0.directory < $1.directory }
    }

    /// The profile folders on disk (those with a Preferences file), for when Chromium's own list
    /// in Local State can't be read. Named by folder, since their names are kept in that list.
    func profileFolders() -> [Profile] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: userDataDir.path)) ?? [])
            .filter { !["System Profile", "Guest Profile"].contains($0)
                && fm.fileExists(atPath: profileDir($0).appendingPathComponent("Preferences").path) }
            .sorted().map { Profile(directory: $0, name: $0) }
    }

    func lastUsedProfile() -> String? {
        (try? JSON.read(localState))?.value(at: "profile.last_used")?.stringValue
    }

    /// PID of a Chromium process holding this user data directory, from its SingletonLock
    /// symlink ("hostname-pid"). A stale lock left by a dead process is ignored.
    func runningPID() -> pid_t? {
        let lock = userDataDir.appendingPathComponent("SingletonLock").path
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: lock),
              let dash = target.lastIndex(of: "-"), let pid = pid_t(target[target.index(after: dash)...]),
              pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return path.contains("Chromium") ? pid : nil
    }

    func requireNotRunning() throws {
        if let pid = runningPID() {
            throw ManagerError("Chromium is running (pid \(pid)) with this profile. Quit it first.")
        }
    }

    func safeStorage() throws -> OSCrypt? {
        if let keychainOverride { return OSCrypt(password: keychainOverride) }
        return try SafeStorage.read().map(OSCrypt.init(password:))
    }

    /// Asks Chromium to quit and waits up to `timeout` seconds for it to exit.
    func quit(timeout: TimeInterval = 30) async throws {
        guard let pid = runningPID() else { return }
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.terminate()
        } else {
            kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while runningPID() != nil {
            guard Date() < deadline else { throw ManagerError("Chromium did not quit within \(Int(timeout)) seconds") }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }
}

extension FileManager {
    /// Writes data atomically: temp file in the same directory, fsync, rename over the target.
    func writeAtomically(_ data: Data, to url: URL, permissions: Int = 0o600) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).cm-\(UUID().uuidString)")
        guard createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: permissions]) else {
            throw ManagerError("Cannot create \(temp.path)")
        }
        do {
            let handle = try FileHandle(forWritingTo: temp)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard rename(temp.path, url.path) == 0 else {
                throw ManagerError("Cannot replace \(url.path): \(String(cString: strerror(errno)))")
            }
        } catch {
            try? removeItem(at: temp)
            throw error
        }
    }

    /// Copies a file or directory, replacing anything at the destination.
    func replaceCopy(from source: URL, to destination: URL) throws {
        if fileExists(atPath: destination.path) { try removeItem(at: destination) }
        try copyItem(at: source, to: destination)
    }
}
