// MARK: - CLI.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

// Debug builds only: a command-line front end used to test against throwaway Chromium profiles.
// Release builds are GUI-only.
#if DEBUG

import AppKit
import Foundation
import SwiftUI

enum CLI {
    static let commands: Set<String> = ["backup", "restore", "verify", "check-signatures", "snapshot", "help"]

    static let usage = """
    Usage:
      chromium-manager backup  [--out DIR] [--components LIST] [options]
      chromium-manager restore PACKAGE [--components LIST] [options]
      chromium-manager verify  PACKAGE [--salvage]
      chromium-manager check-signatures [options]

    Options:
      --user-data-dir DIR   Chromium user data folder (default: ~/Library/Application Support/Chromium)
      --profile NAME        Profile folder, e.g. "Default" or "Profile 1" (default: last used)
      --extensions-dir DIR  Where restore puts extensions (default: ~/Documents/Chromium Manager/Extensions)
      --mock-keychain       Use Chromium's --use-mock-keychain key (test profiles only)
      --cancel-at FRACTION  backup, restore: cancel once progress reaches FRACTION (0–1), as Cancel does
      --salvage             Work around damaged data on a best-effort basis instead of stopping (as Continue does)

    Components: \(Component.allCases.map(\.rawValue).joined(separator: ", ")) (default: all)
    """

    static func run(_ args: [String]) -> Int32 {
        var positional: [String] = []
        var options: [String: String] = [:]
        var flags = Set<String>()
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--mock-keychain" || a == "--dark" || a == "--salvage" { flags.insert(a) }
            else if a.hasPrefix("--") {
                guard i + 1 < args.count else { return fail("\(a) needs a value") }
                options[a] = args[i + 1]; i += 1
            } else { positional.append(a) }
            i += 1
        }
        guard let command = positional.first else { print(usage); return 64 }

        var install = ChromiumInstall(userDataDir: options["--user-data-dir"].map { URL(fileURLWithPath: $0) } ?? ChromiumInstall.defaultUserDataDir)
        if flags.contains("--mock-keychain") { install.keychainOverride = SafeStorage.mockPassword }
        if let pw = options["--test-keychain-password"] { install.keychainOverride = pw }
        let log: Log = { print($0) }
        let salvage = Salvage(enabled: flags.contains("--salvage"), log: log)

        do {
            let components: [Component]
            if let list = options["--components"] {
                components = try list.split(separator: ",").map {
                    guard let c = Component(rawValue: String($0)) else { throw ManagerError("Unknown component \($0)") }
                    return c
                }
            } else {
                components = Component.allCases
            }
            func profile() throws -> String {
                if let p = options["--profile"] ?? install.lastUsedProfile() { return p }
                throw ManagerError("No profile found; pass --profile")
            }

            switch command {
            case "backup":
                let out = options["--out"].map { URL(fileURLWithPath: $0) } ?? BackupEngine.defaultFolder
                let (p, install) = (try profile(), install)
                print(url: try cancelable(at: options["--cancel-at"]) { progress in
                    try BackupEngine.backup(install: install, profile: p, components: components,
                                            destination: out, salvage: salvage, progress: progress, log: log)
                })
            case "restore":
                guard positional.count == 2 else { return fail("restore needs a PACKAGE") }
                let package = try BackupPackage.open(URL(fileURLWithPath: positional[1]), salvage: salvage)
                let chosen = options["--components"] == nil ? package.components : components
                let (p, install) = (try profile(), install)
                let folder = options["--extensions-dir"].map { URL(fileURLWithPath: $0) } ?? ExtensionStore.folder
                try cancelable(at: options["--cancel-at"]) { progress in
                    try RestoreEngine.restore(package: package, components: chosen, install: install, profile: p,
                                              extensionsFolder: folder, salvage: salvage, progress: progress, log: log)
                }
            case "verify":
                guard positional.count == 2 else { return fail("verify needs a PACKAGE") }
                let package = try BackupPackage.open(URL(fileURLWithPath: positional[1]), salvage: salvage)
                if !package.leftOut.isEmpty { print("Damaged, left out: \(package.leftOut.map(\.rawValue).joined(separator: ", "))") }
                print("\(package.salvaged ? "Usable" : "OK"): \(package.components.map(\.rawValue).joined(separator: ", ")) from Chromium \(package.chromiumVersion ?? "?"), profile \(package.profile ?? "?")")
            case "snapshot":
                guard positional.count == 2 else { return fail("snapshot needs an output .png path") }
                return MainActor.assumeIsolated {
                    renderSnapshot(to: URL(fileURLWithPath: positional[1]), package: options["--package"], userDataDir: options["--user-data-dir"], destination: options["--out"],
                                   dark: flags.contains("--dark"))
                }
            case "check-signatures":
                return try checkSignatures(install: install, profile: try profile())
            default:
                print(usage); return 64
            }
            return 0
        } catch let error as DamagedDataError {
            return fail("Damaged data: \(error.problem) (pass --salvage to work around it)")
        } catch {
            return fail(error.localizedDescription)
        }
    }

    /// Recomputes every MAC in a profile's Secure Preferences with our implementation of
    /// Chromium's algorithm. Read-only; proves the signer matches this Chromium build.
    static func checkSignatures(install: ChromiumInstall, profile: String) throws -> Int32 {
        let secure = try JSON.read(install.profileDir(profile).appendingPathComponent("Secure Preferences"))
        // MACs do not involve the Keychain key, so no key (and no Keychain prompt) is needed here.
        let signer = PrefSigner(deviceID: try PrefSigner.machineDeviceID(), crypt: OSCrypt(password: ""))
        var paths: [String] = []
        func walk(_ node: JSON, _ prefix: String) {
            guard case .object(let pairs) = node else { return }
            for (k, v) in pairs where !k.hasSuffix("_encrypted_hash") {
                if case .object = v { walk(v, prefix + k + ".") } else { paths.append(prefix + k) }
            }
        }
        walk(secure.value(at: "protection.macs") ?? .object([]), "")
        let bad = paths.filter { !signer.verify($0, in: secure) }
        var sealed = secure
        try signer.seal(&sealed)
        let superOK = sealed.value(at: "protection.super_mac") == secure.value(at: "protection.super_mac")
        print("\(paths.count - bad.count)/\(paths.count) MACs verified; super MAC \(superOK ? "verified" : "MISMATCH")")
        bad.forEach { print("  mismatch: \($0)") }
        return bad.isEmpty && superOK ? 0 : 1
    }

    /// Renders the main window offscreen to a PNG, to check the layout without screen access.
    @MainActor
    static func renderSnapshot(to url: URL, package: String?, userDataDir: String?, destination: String?, dark: Bool) -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let model = Model()
        if let userDataDir { model.userDataDir = URL(fileURLWithPath: userDataDir) }
        if let destination { model.destination = URL(fileURLWithPath: destination); model.reload() }
        model.log = (1...14).map { "Sample console line \($0): Search engines: 84 rows" }
        if let package { model.openPackage(URL(fileURLWithPath: package)) }
        let host = NSHostingView(rootView: ContentView().environmentObject(model))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return fail("cannot render") }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return fail("cannot encode PNG") }
        do { try png.write(to: url) } catch { return fail(error.localizedDescription) }
        print(url.path)
        return 0
    }

    static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("Error: \(message)\n".utf8))
        return 1
    }
}

/// A mutable holder shared between the CLI's waiting thread and its task.
private final class Box<T>: @unchecked Sendable { var value: T? }

/// Runs `work` in a task, as the app does, and with `at` cancels it once progress reaches that
/// fraction, so a cancel takes the same path as the Cancel button.
private func cancelable<T: Sendable>(at: String?, _ work: @escaping @Sendable (TaskProgress) throws -> T) throws -> T {
    let fraction = at.flatMap(Double.init)
    let done = DispatchSemaphore(value: 0)
    let outcome = Box<Result<T, any Error>>()
    // Reports come from inside the work, so they cancel the task they run in.
    let progress = TaskProgress(report: { f in
        guard let fraction else { return }
        print(String(format: "progress %.3f", f))
        if f >= fraction { withUnsafeCurrentTask { $0?.cancel() } }
    })
    Task.detached {
        outcome.value = Result { try work(progress) }
        done.signal()
    }
    done.wait()
    return try outcome.value!.get()
}

private func print(url: URL) { print(url.path) }

#endif
