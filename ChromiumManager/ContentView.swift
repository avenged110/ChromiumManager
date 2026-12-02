// MARK: - ContentView.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // While work runs every control is locked except its progress row's Cancel button;
            // the console stays usable (scroll, select, copy).
            source.disabled(model.busy)
            // Fitted to their content, and stretched to the taller of the two.
            HStack(alignment: .top, spacing: 14) {
                card("Back Up") {
                    Button("Back Up Now") { model.backup() }
                        .keyboardShortcut("b")
                        .disabled(model.busy || model.chromiumPID != nil || model.backupComponents.isEmpty || model.profile.isEmpty || model.dataProblem != nil || model.destinationProblem != nil)
                } content: {
                    backupContent.padding(14)
                }
                card("Restore") {
                    Button("Open Backup…") { Task { await model.choosePackage() } }
                        .disabled(model.busy)
                } content: {
                    restoreContent.padding(14)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            card("Console") {
                EmptyView()
            } content: {
                // Fills the card below the divider; the card's shape clips it at the bottom.
                LogView(lines: model.log)
            }
        }
        .padding(16)
        .frame(width: 800, height: 720)
        .alert("Restore Backup?", isPresented: $model.confirmRestore) {
            Button("Cancel", role: .cancel) {}
            Button("Restore", role: .destructive) { model.restore() }
        } message: {
            Text("This will replace the existing content for the selected items and cannot be undone.")
        }
        .alert("Damaged Data Found", isPresented: Binding(
            get: { model.salvagePrompt != nil }, set: { if !$0 { model.salvagePrompt = nil } }
        ), presenting: model.salvagePrompt) { prompt in
            Button("Cancel", role: .cancel) { model.say(prompt.canceled) }
            Button("Continue") { prompt.proceed() }
        } message: { prompt in
            Text("\(prompt.problem)\n\nIf you continue, the rest is done on a best-effort basis: anything damaged or unreadable is left out, and everything that can still be read is used.")
        }
    }

    private var source: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Chromium data:").fixedSize()
                PathBarView(url: model.userDataDir,
                            isUnavailable: !FileManager.default.fileExists(atPath: model.userDataDir.path))
                Button("Change…") { Task { await model.chooseUserDataDir() } }
            }
            HStack {
                Picker("Profile:", selection: $model.profile) {
                    ForEach(model.profiles, id: \.directory) { p in
                        Text(p.name == p.directory ? p.directory : "\(p.name) (\(p.directory))").tag(p.directory)
                    }
                }
                .frame(maxWidth: 320)
                .disabled(model.profiles.isEmpty)
                Spacer()
                if let pid = model.chromiumPID {
                    notice("Chromium is running (pid \(pid))", glyph: "exclamationmark", color: .orange)
                    Button("Quit Chromium") { model.requestQuitChromium() }
                } else {
                    notice("Chromium is not running", glyph: "checkmark", color: .green)
                }
            }
            ForEach([model.dataProblem, model.dataWarning, model.destinationProblem].compactMap { $0 }, id: \.self) { problem in
                notice(problem, glyph: "exclamationmark", color: .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // Here rather than with the window's other alerts, so each keeps its own presentation.
        .alert("Quit Chromium?", isPresented: $model.confirmQuit) {
            Button("Cancel", role: .cancel) {}
            Button("Quit") { model.quitChromium() }
        }
    }

    /// A notice line in its color, led by a white glyph on a badge of that color.
    private func notice(_ text: String, glyph: String, color: Color) -> some View {
        Label {
            Text(text).foregroundStyle(color)
        } icon: {
            GlyphBadge(systemName: glyph, color: color)
        }
    }

    /// A card: a header row (title left, optional action right, vertically centered
    /// between the card's top edge and the divider), then the content.
    private func card<Action: View, Content: View>(
        _ title: String, @ViewBuilder action: () -> Action, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text(title).font(.headline)
                Spacer()
                action()
            }
            // Same height with or without a button, so every header lines up.
            .frame(minHeight: 22)
            .padding(.horizontal, 14)
            // 2 points less below, so the header reads as centered above the divider.
            .padding(.top, 9)
            .padding(.bottom, 7)
            Divider().padding(.horizontal, 14)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .fieldEdgeChrome(FieldEdgeStyle(cornerRadius: 12), clipsContent: true)
    }

    private var backupContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            topSlot {
                HStack(alignment: .firstTextBaseline) {
                    Text("To:")
                    // The card's own fill is the bar's default; the window's sets the bar apart from it.
                    PathBarView(url: model.destination, isUnavailable: model.destinationProblem != nil,
                                fill: Color(NSColor.windowBackgroundColor))
                    Button("Change…") { Task { await model.chooseDestination() } }
                }
            }
            .disabled(model.busy)
            componentList(Component.allCases, selection: $model.backupComponents)
                .disabled(model.busy)
            Spacer(minLength: 0)
            progressRow(for: .backup)
        }
    }

    /// Always the same shape, with or without a backup open, so the cards never change height.
    private var restoreContent: some View {
        let p = model.package
        return VStack(alignment: .leading, spacing: 12) {
            topSlot {
                VStack(alignment: .leading, spacing: 1) {
                    if let p {
                        Text(p.url.lastPathComponent).bold().lineLimit(1).truncationMode(.middle)
                        Text("Chromium \(p.chromiumVersion ?? "?"), profile \(p.profile ?? "?"), \(p.created ?? "")")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text("No Backup Selected").bold().foregroundStyle(.secondary)
                        Text("Open a backup to choose what to restore.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            // With no backup open, the rows show unchecked and disabled.
            componentList(Component.allCases,
                          selection: p == nil ? .constant([]) : $model.restoreComponents,
                          available: p.map { Set($0.components) }, damaged: Set(p?.leftOut ?? []))
                .disabled(p == nil || model.busy)
            Spacer(minLength: 0)
            // The progress row takes the Restore button's place while a restore runs.
            ZStack {
                HStack {
                    Spacer()
                    Button("Restore…") { model.confirmRestore = true }
                        .disabled(model.busy || p == nil || model.dataProblem != nil || model.chromiumPID != nil || model.restoreComponents.isEmpty || model.profile.isEmpty)
                }
                .opacity(model.job == .restore ? 0 : 1)
                .animation(.easeInOut(duration: 0.2), value: model.job == .restore)
                progressRow(for: .restore)
            }
        }
    }

    /// The progress row for a backup or restore, shown while that job runs.
    private func progressRow(for kind: Model.Job) -> some View {
        TaskProgressRow(title: kind == .backup ? "Backup in Progress…" : "Restore in Progress…",
                        isRunning: model.job == kind, progress: model.jobProgress,
                        isCanceling: model.cancelRequested, canCancel: !model.jobFinishing) {
            model.cancelJob()
        }
    }

    /// The first row of both cards, one fixed height, so the checkbox rows below line up
    /// across the two cards.
    private func topSlot<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
    }

    /// Every component's row. Components not in `available` are disabled, unchecked and
    /// say so (or that they're `damaged`), so the list keeps the same shape for every backup.
    private func componentList(_ components: [Component], selection: Binding<Set<Component>>,
                               available: Set<Component>? = nil, damaged: Set<Component> = []) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(components) { c in
                let isAvailable = available?.contains(c) ?? true
                Toggle(isOn: Binding(
                    get: { isAvailable && selection.wrappedValue.contains(c) },
                    set: { if $0 { selection.wrappedValue.insert(c) } else { selection.wrappedValue.remove(c) } }
                )) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(c.title)
                        Text(isAvailable ? c.detail
                             : damaged.contains(c) ? "Damaged in this backup, so it can't be restored."
                             : "Not included in this backup.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(!isAvailable)
            }
        }
    }
}

/// A running backup's or restore's progress, with Cancel: Film Tracker's export progress row (STabExport).
///
/// Always in the tree, faded rather than inserted: an `if` here would hand its height back to
/// the card's Spacer on every appearance and disappearance. Hidden, it still reserves its row,
/// so the card is the same height mid-job as at rest. Both cards' rows sit at the same level.
private struct TaskProgressRow: View {
    let title: String
    let isRunning: Bool
    let progress: Double
    let isCanceling: Bool
    let canCancel: Bool
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(isCanceling ? "Canceling…" : title)
                .font(.system(size: 12))
                .foregroundStyle(.primary)

            ProgressView(value: progress)
                .frame(maxWidth: .infinity)

            Button("Cancel") { cancel() }
                .controlSize(.regular)
                .disabled(isCanceling || !canCancel)
        }
        .opacity(isRunning ? 1 : 0)
        .allowsHitTesting(isRunning)
        .accessibilityHidden(!isRunning)
        .animation(.easeInOut(duration: 0.2), value: isRunning)
    }
}

/// A read-only NSTextView, so any range across lines can be selected and copied (SwiftUI
/// Text views only select within one line). Follows new lines while scrolled to the bottom.
private struct LogView: NSViewRepresentable {
    let lines: [String]

    final class Coordinator { var shownCount = 0, firstLine = "" }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.textColor = .textColor
        // Transparent, so the card's fill shows through and the card's shape is the clip.
        textView.drawsBackground = false
        scrollView.drawsBackground = false
        // The card header's padding (14 × 9), so the text lines up with the title and divider.
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainerInset = NSSize(width: 14, height: 9)
        scrollView.borderType = .noBorder
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView, let storage = textView.textStorage else { return }
        let state = context.coordinator
        let atBottom = scrollView.documentVisibleRect.maxY >= textView.bounds.maxY - 20
        let attributes: [NSAttributedString.Key: Any] = [.font: textView.font as Any, .foregroundColor: NSColor.textColor]
        // Append when the log only grew; rebuild otherwise.
        if lines.first == state.firstLine, lines.count >= state.shownCount {
            let added = lines[state.shownCount...].map { $0 + "\n" }.joined()
            guard !added.isEmpty else { return }
            storage.append(NSAttributedString(string: added, attributes: attributes))
        } else {
            storage.setAttributedString(NSAttributedString(string: lines.map { $0 + "\n" }.joined(), attributes: attributes))
        }
        state.shownCount = lines.count
        state.firstLine = lines.first ?? ""
        if atBottom { textView.scrollToEndOfDocument(nil) }
    }
}
