// MARK: - ChromiumManagerApp.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

struct ChromiumManagerApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var model = Model()

    var body: some Scene {
        Window("Chromium Manager", id: "main") {
            ContentView()
                .environmentObject(model)
                .onAppear { delegate.model = model }
        }
        .windowResizability(.contentSize)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// A backup double-clicked in Finder can arrive before the window (and model) exists.
    private var pendingURL: URL?
    weak var model: Model? {
        didSet { if let url = pendingURL, let model { pendingURL = nil; model.openPackage(url) } }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        if let model { model.openPackage(url) } else { pendingURL = url }
    }
}

@MainActor
final class Model: ObservableObject {
    @Published var userDataDir: URL { didSet { reload() } }
    @Published var profiles: [ChromiumInstall.Profile] = []
    @Published var profile = ""
    @Published var chromiumPID: pid_t?
    @Published var backupComponents = Set(Component.allCases)
    @Published var destination: URL
    /// Problems that keep backup or restore from working, each with what to do about it.
    @Published var dataProblem: String?
    @Published var destinationProblem: String?
    /// Damage in Chromium's data that doesn't stop backup or restore (they ask before working around it).
    @Published var dataWarning: String?
    @Published var package: BackupPackage?
    @Published var restoreComponents = Set<Component>()
    @Published var log: [String] = []
    @Published var busy = false
    /// A backup or restore with a progress row: its card shows the row, with Cancel.
    enum Job { case backup, restore }
    @Published var job: Job?
    @Published var jobProgress = 0.0
    @Published var cancelRequested = false
    /// The job's work has returned; only the presentation is left, so it can't be canceled.
    @Published var jobFinishing = false
    @Published var confirmRestore = false
    @Published var confirmQuit = false
    /// Damaged data was found: asks whether to cancel or to go on on a best-effort basis.
    @Published var salvagePrompt: SalvagePrompt?

    struct SalvagePrompt: Identifiable {
        let id = UUID()
        let problem: String
        /// Logged when the user cancels.
        let canceled: String
        let proceed: () -> Void
    }

    private var jobTask: Task<Void, Never>?
    private var watcher: FolderWatcher?
    private var workspaceObservers: [any NSObjectProtocol] = []
    var install: ChromiumInstall { ChromiumInstall(userDataDir: userDataDir) }

    init() {
        let saved = UserDefaults.standard.string(forKey: "destination")
        destination = saved.map { URL(fileURLWithPath: $0) } ?? BackupEngine.defaultFolder
        userDataDir = UserDefaults.standard.string(forKey: "userDataDir").map { URL(fileURLWithPath: $0) }
            ?? ChromiumInstall.defaultUserDataDir
        reload()
        // No polling: Chromium launching or quitting creates or removes its SingletonLock (seen
        // by the folder watcher), and the workspace reports apps launching and terminating
        // (which also covers a crash that leaves the lock behind).
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload() }
            })
        }
    }

    /// Re-reads everything about the setup. Cheap, and safe to call on any change.
    func reload() {
        let fm = FileManager.default
        chromiumPID = install.runningPID()
        // A damaged Local State hides Chromium's profile list; the profile folders stand in for it.
        var localStateDamaged = false
        do { profiles = try install.profiles() } catch {
            profiles = []
            localStateDamaged = fm.fileExists(atPath: install.localState.path)
        }
        if profiles.isEmpty { profiles = install.profileFolders() }
        dataWarning = localStateDamaged
            ? "Chromium's Local State file is damaged. Backup and restore will ask before working around it." : nil
        if !profiles.contains(where: { $0.directory == profile }) {
            profile = install.lastUsedProfile() ?? profiles.first?.directory ?? ""
        }
        let firstRun = "You must first launch Chromium at least once so it can set up its data."
        if !fm.fileExists(atPath: userDataDir.path) {
            dataProblem = "Chromium's data folder doesn't exist. \(firstRun)"
        } else if !fm.fileExists(atPath: install.localState.path) || profiles.isEmpty {
            dataProblem = "Chromium hasn't finished setting up its data folder. \(firstRun)"
        } else {
            dataProblem = nil
        }
        // Documents/Chromium Manager and its Extensions folder are always kept in place.
        let documents = BackupEngine.defaultFolder.deletingLastPathComponent()
        if fm.fileExists(atPath: documents.path) {
            try? fm.createDirectory(at: ExtensionStore.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // A missing backup folder is created, but only when its parent exists: a missing parent
        // usually means a disconnected drive.
        if !fm.fileExists(atPath: destination.path), fm.fileExists(atPath: destination.deletingLastPathComponent().path) {
            try? fm.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        destinationProblem = fm.fileExists(atPath: destination.path) ? nil
            : "The backup folder's location isn't available. Connect its drive, or choose another folder."
        watchFolders()
    }

    /// Watches the three folders, re-created only when they change.
    private var watched: [URL] = []
    private func watchFolders() {
        let folders = [userDataDir, destination, ExtensionStore.folder]
        guard folders != watched else { return }
        watched = folders
        watcher = FolderWatcher(folders: folders) { [weak self] in
            guard let self, !self.busy else { return }
            self.reload()
        }
    }

    func say(_ line: String) { log.append(line) }

    /// Asks for an OK first, since quitting closes every Chromium window.
    func requestQuitChromium() { confirmQuit = true }

    func quitChromium() {
        run("Quitting Chromium…") { install, _ in try await install.quit() }
    }

    // MARK: Backup and restore progress
    //
    // Film Tracker's export timing (STabExport), so quick work reads as work being done
    // rather than a bar that flashes full and vanishes:
    //   1. Show the row, then wait for its fade-in before the work starts.
    //   2. Keep it on screen at least `minimumVisibleDuration` once the work starts.
    //   3. Hold the full bar, then raise the alert and unlock the controls in one turn, and
    //      only after the fade-out reset the bar to zero.

    /// Matches the progress row's fade, plus a frame's margin.
    private static let fadeDuration: Duration = .milliseconds(250)
    /// The floor on how long the bar is on screen and filling.
    private static let minimumVisibleDuration: Duration = .milliseconds(1200)
    /// The beat the finished bar is held at 100% before it fades.
    private static let completionHoldDuration: Duration = .milliseconds(600)

    func backup(salvaging: Bool = false) {
        guard !busy else { return }
        let components = Component.allCases.filter(backupComponents.contains)
        let (profile, destination) = (self.profile, self.destination)
        runJob(.backup, title: salvaging ? "Backing up \(profile) on a best-effort basis…" : "Backing up \(profile)…",
               salvaging: salvaging) { install, progress, salvage, log in
            try BackupEngine.backup(install: install, profile: profile, components: components,
                                    destination: destination, salvage: salvage, progress: progress, log: log)
        } succeeded: { url, damaged in
            Model.showAlert(style: damaged ? .warning : .informational, title: "Backup Complete",
                            text: "“\(url.lastPathComponent)” was saved and verified in \(url.deletingLastPathComponent().path)."
                                + (damaged ? "\n\nDamaged data was left out of it. The console lists what." : ""))
        } retrySalvaging: { [weak self] in
            self?.backup(salvaging: true)
        } canceled: {
            "Backup canceled. Nothing was saved."
        } failed: { error in
            Model.showAlert(style: .warning, title: "Backup Failed", text: "\(error.localizedDescription)\n\nNo backup was saved.")
        }
    }

    func restore(salvaging: Bool = false) {
        guard !busy, let package else { return }
        let components = Component.allCases.filter(restoreComponents.contains)
        let profile = self.profile
        runJob(.restore, title: salvaging ? "Restoring into \(profile) on a best-effort basis…" : "Restoring into \(profile)…",
               salvaging: salvaging) { install, progress, salvage, log in
            try RestoreEngine.restore(package: package, components: components, install: install, profile: profile,
                                      salvage: salvage, progress: progress, log: log)
        } succeeded: { [weak self] _, damaged in
            self?.say("Done. You can launch Chromium.")
            Model.showAlert(style: damaged ? .warning : .informational, title: "Restore Complete",
                            text: damaged
                                ? "Everything that could be read was restored into “\(profile)” and verified. Damaged data was left out; the console lists what. You can launch Chromium."
                                : "The selected items were restored into “\(profile)” and verified. You can launch Chromium.")
        } retrySalvaging: { [weak self] in
            self?.restore(salvaging: true)
        } canceled: {
            "Restore canceled. The profile is as it was before."
        } failed: { error in
            // The engine puts the snapshot back on failure, or says in the error why it couldn't.
            Model.showAlert(style: .warning, title: "Restore Failed", text: error.localizedDescription)
        }
    }

    /// Runs a backup or restore with its card's progress row and Cancel button.
    ///
    /// Damaged data stops a strict run before anything changes; the user is then asked whether to
    /// cancel or to run it again on a best-effort basis (`retrySalvaging`). `succeeded` is told
    /// whether damaged data was left out.
    private func runJob<Result: Sendable>(
        _ kind: Job, title: String, salvaging: Bool,
        work: @escaping @Sendable (ChromiumInstall, TaskProgress, Salvage, @escaping Log) throws -> Result,
        succeeded: @escaping (Result, Bool) -> Void, retrySalvaging: @escaping () -> Void,
        canceled: @escaping () -> String, failed: @escaping (any Error) -> Void
    ) {
        guard !busy else { return }
        let install = self.install
        // Raised synchronously, before the task exists, so no second click can start a second job.
        busy = true
        job = kind
        cancelRequested = false
        jobFinishing = false
        say(title)
        let log: Log = { line in DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.say(line) } } }
        // Reports from a canceled or finished job arrive late; only a running one moves the bar.
        // Reports come per file; a step under 0.2% doesn't move the bar visibly, so it isn't published.
        let progress = TaskProgress(report: { p in
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in
                guard let self, self.job == kind, !self.cancelRequested, !self.jobFinishing,
                      p - self.jobProgress >= 0.002 else { return }
                self.jobProgress = p
            } }
        })

        jobTask = Task { [weak self] in
            guard let self else { return }
            jobProgress = 0
            try? await Task.sleep(for: Self.fadeDuration)
            let startedAt = ContinuousClock.now
            let salvage = Salvage(enabled: salvaging, log: log)
            let task = Task.detached { try work(install, progress, salvage, log) }
            // Canceling this task (Cancel) cancels the work, which stops at its next safe point.
            let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
            jobFinishing = true
            if cancelRequested, case .success = result {
                say("It had already finished, so it was kept.")
            }

            switch result {
            case .success(let value):
                let elapsed = ContinuousClock.now - startedAt
                if elapsed < Self.minimumVisibleDuration { try? await Task.sleep(for: Self.minimumVisibleDuration - elapsed) }
                jobProgress = 1
                try? await Task.sleep(for: Self.completionHoldDuration)
                // One turn, no awaits: alert up and controls released together.
                succeeded(value, !salvage.problems.isEmpty)
            case .failure(is CancellationError):
                say(canceled())
            case .failure(let error as DamagedDataError):
                say("Damaged data found: \(error.problem)")
                salvagePrompt = SalvagePrompt(problem: error.problem,
                                              canceled: kind == .backup ? "Backup canceled. Nothing was saved."
                                                                        : "Restore canceled. Nothing was changed.",
                                              proceed: retrySalvaging)
            case .failure(let error):
                say("Error: \(error.localizedDescription)")
                failed(error)
            }
            job = nil
            busy = false
            jobTask = nil
            reload()
            try? await Task.sleep(for: Self.fadeDuration)
            // Left where it stopped until the row has faded out, unless a new job started.
            if job == nil { jobProgress = 0 }
        }
    }

    /// Stops the running backup or restore. Its own task does the teardown, so nothing here races it.
    func cancelJob() {
        guard job != nil, !cancelRequested, !jobFinishing else { return }
        cancelRequested = true
        say("Canceling…")
        jobTask?.cancel()
    }

    func openPackage(_ url: URL, salvaging: Bool = false) {
        // A backup double-clicked in Finder mid-job would swap the package under the running work's card.
        guard !busy else { say("Busy; \(url.lastPathComponent) was not opened. Open it again when this finishes."); return }
        if salvaging { say("Opening \(url.lastPathComponent) on a best-effort basis…") }
        do {
            let p = try BackupPackage.open(url, salvage: Salvage(enabled: salvaging, log: { [weak self] line in
                MainActor.assumeIsolated { self?.say(line) } }))
            package = p
            restoreComponents = Set(p.components)
            if !p.salvaged {
                say("Opened and verified \(url.lastPathComponent)")
            } else if p.components.isEmpty {
                say("Opened \(url.lastPathComponent), but nothing in it is usable")
            } else {
                say("Opened \(url.lastPathComponent); usable: \(p.components.map(\.title).joined(separator: ", "))")
            }
        } catch let error as DamagedDataError {
            package = nil
            say("Damaged data found: \(error.problem)")
            salvagePrompt = SalvagePrompt(problem: error.problem, canceled: "\(url.lastPathComponent) was not opened.",
                                          proceed: { [weak self] in self?.openPackage(url, salvaging: true) })
        } catch {
            package = nil
            say("Error: \(error.localizedDescription)")
        }
    }

    func choosePackage() async {
        let start = FileManager.default.fileExists(atPath: destination.path) ? destination : nil
        if let url = await ChromiumManagerPanels.chooseBackup(startingAt: start) { openPackage(url) }
    }

    func chooseDestination() async {
        guard let url = await ChromiumManagerPanels.chooseFolder(
            title: "Backup Folder", message: "Select the folder new backups are saved in.", startingAt: destination) else { return }
        destination = url
        UserDefaults.standard.set(url.path, forKey: "destination")
        reload()
    }

    func chooseUserDataDir() async {
        guard let url = await ChromiumManagerPanels.chooseFolder(
            title: "Chromium Data Folder",
            message: "Select Chromium's data folder (the one containing “Local State”).", startingAt: userDataDir) else { return }
        userDataDir = url
        UserDefaults.standard.set(url.path, forKey: "userDataDir")
    }

    /// A sheet on the window with an OK button.
    static func showAlert(style: NSAlert.Style, title: String, text: String) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        alert.presentAttached()
    }

    private func run(_ title: String, _ work: @escaping @Sendable (ChromiumInstall, @escaping Log) async throws -> Void) {
        guard !busy else { return }
        busy = true
        say(title)
        let install = self.install
        // The main queue is FIFO, so lines appear in order and before the run's end below
        // (separate Tasks have no ordering guarantee).
        let log: Log = { line in DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.say(line) } } }
        Task.detached {
            do { try await work(install, log) }
            catch { log("Error: \(error.localizedDescription)") }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    self?.busy = false
                    self?.reload()
                }
            }
        }
    }
}
