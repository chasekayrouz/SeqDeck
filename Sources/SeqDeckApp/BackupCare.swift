import AppKit
import SwiftUI
import SeqDeckCore

struct BackupVerificationRequest: Identifiable {
    let id = UUID()
    let url: URL
}

extension AppModel {
    static let backUpOnQuitKey = "backUpOnQuit"
    /// A per-library preference (isolated libraries keep their own); on unless turned off.
    var backUpOnQuit: Bool {
        get { libraryPreferences.object(forKey: Self.backUpOnQuitKey) as? Bool ?? true }
        set { libraryPreferences.set(newValue, forKey: Self.backUpOnQuitKey); library.notify() }
    }

    /// Lists the Backups folder off the main thread. Only deliberate backups count.
    func refreshBackupStatus() { library.refreshBackupStatus() }

    /// Work a quit backup does not wait for, such as an export's file encoding, an import's
    /// follow-up or a drop whose file URLs are still loading. Quit and window closing check it
    /// through `WindowLifecycleIssues.working`.
    var hasUnfinishedLibraryWork: Bool {
        busy || importReviewPending != nil || !pendingImports.isEmpty || libraryExport?.running == true || imageExportTask != nil
            || selectionExports > 0 || dropsLoading > 0 || bundleImport?.phase == .reading || backupRecordRestore?.phase == .reading
    }

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter(); formatter.unitsStyle = .full; formatter.dateTimeStyle = .numeric
        return formatter
    }()
    /// "Last backup: 3 hours ago" or "Last backup: Never".
    var backupStatusText: String {
        guard let date = lastBackup?.date else { return "Last backup: Never" }
        let age = Date().timeIntervalSince(date)
        return "Last backup: " + (age < 60 ? "just now" : Self.relative.localizedString(for: date, relativeTo: Date()))
    }
    /// More than 7 days old, or never made for a library that holds sequences.
    var backupIsStale: Bool {
        guard let date = lastBackup?.date else { return folderCounts.total + folderCounts.trash + folderCounts.scratch > 0 }
        return Date().timeIntervalSince(date) > 7 * 24 * 60 * 60
    }

    func verifyLatestBackup() {
        guard repository != nil else { return }
        guard let latest = lastBackup, FileManager.default.fileExists(atPath: latest.url.path) else {
            refreshBackupStatus(); message = "No backup found in SeqDeck Backups"; NSSound.beep(); return
        }
        backupVerification = BackupVerificationRequest(url: latest.url)
    }

    /// Opens at the newest backup; any file can be chosen and only a private copy is read.
    func promptVerifyBackup() {
        guard repository != nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Verify Backup"
        panel.message = "SeqDeck checks a private copy; the backup file is never opened by SQLite or changed."
        panel.prompt = "Verify"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // A file URL opens its folder with that file selected.
        panel.directoryURL = lastBackup?.url ?? backupDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        backupVerification = BackupVerificationRequest(url: url)
    }

    /// Harnesses quit on their own schedule and inspect their Backups folders, so they never back up on quit.
    /// Only a launch whose library came from a valid `--smoke-test <dir>` is one; a dangling flag is refused at launch.
    static var isHarnessRun: Bool { SeqDeckLauncher.isHarnessRun }

    /// Called by `RepositoryWindows.terminationReply` once Quit is approved. Backs up into this
    /// library's own Backups folder when the newest deliberate backup is over 24 hours old (or
    /// missing) and the library holds anything. A failure is shown and quitting stays possible;
    /// a slow backup can be skipped.
    func beginQuitBackup(reply: @escaping @MainActor (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }) -> NSApplication.TerminateReply {
        guard backUpOnQuit, !Self.isHarnessRun, let repository,
              repository.needsBackup(olderThan: 24 * 60 * 60) else { return .terminateNow }
        library.quitBackupRunning = true
        library.notify()
        // A running DNA scan or library annotation holds the repository actor.
        for model in library.workspaces {
            model.sequenceSearchTask?.cancel()
            if let run = model.libraryAnnotation {
                switch run.phase { case .reading, .matching: model.cancelLibraryAnnotation(); default: break }
            }
            model.comparisons.values.forEach { $0.cancel() }
        }
        let quit = QuitBackup { [weak library] willQuit in
            defer { reply(willQuit) }
            guard !willQuit, let library else { return }
            library.quitBackupRunning = false
            library.terminating = false
            library.notify()
            for model in library.workspaces {
                model.flushPendingOpens()
                Task {
                    if model.initialWorkspaceLoaded { await model.refresh() }
                    else { await model.start() }
                }
            }
        }
        Task { @MainActor in
            let reveal = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled && !quit.answered { quit.showProgress() }
            }
            do {
                _ = try await repository.backUpOnQuitIfNeeded()
                reveal.cancel()
                quit.answer(true)
            } catch {
                reveal.cancel()
                guard !quit.answered else { return }
                quit.closeProgress()
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "SeqDeck could not back up before quitting"
                alert.informativeText = error.localizedDescription + "\n\nYour library was not changed. You can quit without a backup, or cancel and try Repository ▸ Back Up Repository…."
                alert.addButton(withTitle: "Quit Without Backup")
                alert.addButton(withTitle: "Cancel")
                quit.answer(alert.runModal() == .alertFirstButtonReturn)
            }
        }
        return .terminateLater
    }
}

/// One quit waiting for a backup. It replies to AppKit exactly once, and its progress
/// window can always skip the backup.
@MainActor final class QuitBackup {
    private(set) var answered = false
    private var panel: NSPanel?
    private let finished: (Bool) -> Void
    init(finished: @escaping (Bool) -> Void) { self.finished = finished }

    func answer(_ quit: Bool) {
        guard !answered else { return }
        answered = true
        closeProgress()
        finished(quit)
    }

    func showProgress() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Backing Up SeqDeck"
        panel.isReleasedWhenClosed = false
        panel.worksWhenModal = true
        panel.level = .modalPanel
        panel.contentView = NSHostingView(rootView: QuitBackupView { [weak self] in self?.answer(true) })
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
    }
    func closeProgress() { panel?.close(); panel = nil }
}

private struct QuitBackupView: View {
    let skip: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Backing up before quitting…").font(.headline)
                    Text("Saving a snapshot to SeqDeck Backups.").font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack { Spacer(); Button("Skip Backup and Quit", action: skip) }
        }.padding(18).frame(width: 380)
    }
}

/// Repository menu: verification and a disabled status line.
struct BackupMenuItems: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Button("Verify Latest Backup") { model.verifyLatestBackup() }.disabled(model.repository == nil || model.lastBackup == nil)
        Button("Verify Backup…") { model.promptVerifyBackup() }.disabled(model.repository == nil)
        Button(model.backupStatusText) {}.disabled(true)
    }
}

/// Sidebar footer: a quiet backup icon, with an orange dot when the last backup is old.
struct BackupStatusBadge: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let stale = model.backupIsStale
        Menu {
            Text(model.backupStatusText)
            Divider()
            Button("Back Up Now") { Task { _ = await model.backUp() } }.disabled(!model.canMutate)
            Button("Verify Latest Backup") { model.verifyLatestBackup() }.disabled(model.lastBackup == nil)
            Button("Show Backups in Finder") { model.showBackups() }
        } label: {
            Image(systemName: "externaldrive")
                .overlay(alignment: .topTrailing) {
                    if stale { Circle().fill(Color.orange).frame(width: 6, height: 6).offset(x: 3, y: -2) }
                }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(.secondary)
        .help(model.backupStatusText + (stale ? (model.lastBackup == nil ? "" : " · more than 7 days old") : ""))
        .accessibilityLabel(model.backupStatusText)
    }
}

/// Settings ▸ General rows.
struct BackupPreferenceRows: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Toggle("Back up when quitting if the last backup is older than 24 hours", isOn: $model.backUpOnQuit)
        LabeledContent("Backups") {
            Text("\(model.backupStatusText). Snapshots go to this library's SeqDeck Backups folder. Keep independent copies on another disk.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The import review and backup verification sheets, and backup status refreshes.
struct ImportAndBackupSheets: ViewModifier {
    @ObservedObject var model: AppModel
    func body(content: Content) -> some View {
        content
            // Every dismissal goes through Cancel or Import (`endImportReview`), never the binding alone.
            .sheet(item: $model.importReview) { review in ImportReviewSheet(model: model, review: review) }
            .sheet(item: $model.backupVerification) { request in BackupVerificationSheet(model: model, request: request) }
            .task { model.refreshBackupStatus() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshBackupStatus() }
    }
}

/// Verification result. It reports; it never repairs, restores or changes the file.
struct BackupVerificationSheet: View {
    @ObservedObject var model: AppModel
    let request: BackupVerificationRequest
    @State private var result: BackupVerification?
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if let result { details(result) }
            else if failure == nil { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Reading a private copy…").foregroundStyle(.secondary) } }
            Text("Verification checks SQLite integrity, the SeqDeck schema and the same record checks as Restore, using a private copy. The active repository and files with a journal or WAL are refused before copying. The backup itself is never opened by SQLite or changed. Keep independent copies on another disk.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([request.url]) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                // Esc closes too; a Return-bound Done alone would leave Esc doing nothing.
                Button("") { dismiss() }.keyboardShortcut(.cancelAction).frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
        .padding(20).frame(width: 580)
        .task(id: request.id) {
            guard let repository = model.repository else { failure = "The repository is not open."; return }
            do { result = try await repository.verifyBackup(at: request.url) }
            catch { failure = error.localizedDescription }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if let result {
                    Image(systemName: result.isValid ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(result.isValid ? Color.green : Color.orange)
                } else if failure != nil {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                } else { Image(systemName: "externaldrive").foregroundStyle(.secondary) }
            }.font(.system(size: 28))
            VStack(alignment: .leading, spacing: 3) {
                Text(result.map { $0.isValid ? "Backup verified" : "This backup has problems" } ?? (failure == nil ? "Verifying Backup…" : "SeqDeck could not read this file"))
                    .font(.title3.weight(.semibold))
                Text(request.url.lastPathComponent).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(request.url.path)
                if let failure { Text(failure).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }

    private func details(_ result: BackupVerification) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !result.problems.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(result.problems.enumerated()), id: \.offset) { _, problem in
                        Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }.font(.callout)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                row("Date", result.date.map { "\($0.formatted(date: .abbreviated, time: .shortened)) (from the filename)" } ?? "Not named by SeqDeck")
                row("Schema", result.schemaVersion.map { version in
                    "Version \(version)" + (version < Repository.schemaVersion && result.isValid ? " · Restore would upgrade a private copy" : "")
                } ?? "—")
                row("Records", result.records.map { "\($0.formatted())" + (result.trashed.map { " (\($0.formatted()) in Trash)" } ?? "") } ?? "—")
                row("Versions", result.versions.map { $0.formatted() } ?? "—")
                row("Imports", result.imports.map { $0.formatted() } ?? "—")
                row("Folders", result.folders.map { $0.formatted() } ?? "—")
                row("Size", ByteCountFormatter.string(fromByteCount: Int64(result.bytes), countStyle: .file) + " (\(result.bytes.formatted()) bytes)")
                GridRow(alignment: .firstTextBaseline) {
                    Text("SHA-256").foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(result.sha256).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Copy") {
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(result.sha256, forType: .string)
                        }.controlSize(.small).help("Copy the SHA-256 of the file as read")
                    }
                }
            }.font(.callout)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}
