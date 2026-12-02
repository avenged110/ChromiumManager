// MARK: - GlobalUtilities.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The window-attached alert helper, copied unchanged from nvNotes (90.00 GlobalUtilities.swift),
// and Chromium Manager's two open panels. The path bar and the panel presenter are in UtilityKit.

import AppKit
import SwiftUI

// MARK: - Window-Attached Presentation

extension NSApplication {
    /// The window a sheet should hang from: the key window, else the main one. Nil during
    /// the launch window in which no window exists yet.
    @MainActor
    var windowForSheets: NSWindow? { keyWindow ?? mainWindow }
}

extension NSAlert {
    /// Shows the alert as a sheet on the front window, or app-modally when there is none.
    ///
    /// Window-modal wherever there is a window to attach to: every caller describes ONE
    /// note or one action, and none may block a quit — which `runModal` would. The
    /// app-modal fallback is for the launch window in which no window exists yet; an alert
    /// with nowhere to hang is still better shown than dropped.
    @MainActor
    func presentAttached() {
        if let window = NSApp.windowForSheets {
            beginSheetModal(for: window)
        } else {
            runModal()
        }
    }
}

// MARK: - Chromium Manager Panels

/// The app's two open panels, shown through UtilityKit's `OpenPanelPresenter` (a fixed-size,
/// immovable sheet on the window).
@MainActor
enum ChromiumManagerPanels {

    /// Chooses a folder (the Chromium data folder or the backup destination).
    static func chooseFolder(title: String, message: String, startingAt current: URL?) async -> URL? {
        await choose(OpenPanelConfiguration(
            canChooseFiles: false, canChooseDirectories: true, title: title, message: message,
            prompt: "Select", directoryURL: current ?? FileManager.default.homeDirectoryForCurrentUser,
            canCreateDirectories: true))
    }

    /// Chooses a `.crbackup` package.
    ///
    /// Filtered by extension in a delegate rather than with `allowedContentTypes`: a type
    /// filter depends on Launch Services knowing this app's exported package type, and
    /// while it does not (a fresh or moved build), every backup shows as a plain folder
    /// and cannot be selected.
    static func chooseBackup(startingAt current: URL?) async -> URL? {
        await choose(OpenPanelConfiguration(
            canChooseFiles: true, canChooseDirectories: true,
            title: "Open Backup", message: "Select a Chromium Manager backup (.\(BackupPackage.fileExtension)).",
            prompt: "Select", directoryURL: current ?? FileManager.default.homeDirectoryForCurrentUser,
            delegate: BackupFilter()))
    }

    private static func choose(_ configuration: OpenPanelConfiguration) async -> URL? {
        guard case .urls(let urls) = await OpenPanelPresenter.present(configuration: configuration) else { return nil }
        return urls.first
    }

    /// Shows plain folders (to browse) and backups; only a backup can be chosen. Other packages
    /// (apps, other apps' documents and backups) are folders on disk but grayed out here.
    private final class BackupFilter: NSObject, NSOpenSavePanelDelegate {
        func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
            guard !isBackup(url) else { return true }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            return values?.isDirectory == true && values?.isPackage != true
        }

        func panel(_ sender: Any, validate url: URL) throws {
            guard isBackup(url) else {
                throw ManagerError("“\(url.lastPathComponent)” is not a Chromium Manager backup.")
            }
        }

        private func isBackup(_ url: URL) -> Bool {
            url.pathExtension.caseInsensitiveCompare(BackupPackage.fileExtension) == .orderedSame
        }
    }
}
