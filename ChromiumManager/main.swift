// MARK: - main.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

// Debug builds also act as a command-line test tool when the first argument is one of its
// commands. Other arguments are ignored because Xcode, Launch Services and AppKit pass their own
// (e.g. -NSDocumentRevisionsDebugMode YES).
#if DEBUG
if let first = CommandLine.arguments.dropFirst().first, CLI.commands.contains(first) {
    exit(CLI.run(Array(CommandLine.arguments.dropFirst())))
}
#endif
ChromiumManagerApp.main()
