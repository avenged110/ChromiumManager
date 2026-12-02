// MARK: - FolderWatcher.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import CoreServices
import Foundation

/// Calls `handler` on the main queue when something changes at or near the watched folders,
/// including when a folder that does not exist yet is created.
///
/// Uses FSEvents rather than polling. Each folder is watched through its nearest existing
/// ancestor, so creation is seen; only events for the folder itself, its ancestors or its
/// direct children are passed on (Chromium writes deeper files constantly while running).
/// Unchecked Sendable: its events are delivered on the main queue, its only thread.
final class FolderWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let targets: [String]
    private let handler: @MainActor () -> Void

    init(folders: [URL], handler: @escaping @MainActor () -> Void) {
        targets = folders.map { Self.canonical($0).path }
        self.handler = handler
        let roots = Array(Set(folders.map { Self.nearestExisting(Self.canonical($0).deletingLastPathComponent()).path }))
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
                                             | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
        stream = FSEventStreamCreate(nil, { _, info, count, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            guard list.prefix(count).contains(where: watcher.isRelevant) else { return }
            MainActor.assumeIsolated { watcher.handler() }
        }, &context, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private func isRelevant(_ path: String) -> Bool {
        return targets.contains { target in
            target == path || target.hasPrefix(path + "/") || (path as NSString).deletingLastPathComponent == target
        }
    }

    /// The path FSEvents reports for `url`: symlinks resolved (e.g. /tmp → /private/tmp) in the
    /// part that exists, the rest appended as is.
    private static func canonical(_ url: URL) -> URL {
        let url = url.standardizedFileURL
        let existing = nearestExisting(url)
        let rest = url.pathComponents.dropFirst(existing.pathComponents.count)
        // realpath, not resolvingSymlinksInPath, which turns /private/tmp back into /tmp.
        let resolved = realpath(existing.path, nil).map { p in defer { free(p) }; return URL(fileURLWithPath: String(cString: p)) } ?? existing
        return rest.reduce(resolved) { $0.appendingPathComponent($1) }
    }

    private static func nearestExisting(_ url: URL) -> URL {
        var url = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        return url
    }
}
