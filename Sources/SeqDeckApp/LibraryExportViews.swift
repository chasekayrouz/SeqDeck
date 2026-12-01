import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SeqDeckCore

// Export Selected Sequences… writes one GenBank
// or FASTA file, or a folder of original sources; Export Folder… and Export Library…
// mirror library folders with a checksummed manifest. Exports only read the repository;
// while one runs, `busy` holds every library change back.

enum LibraryExportNames {
    /// A single path component: no `/` or `:`, no leading dot, never empty.
    static func safe(_ name: String) -> String {
        var result = String(name.map { $0 == "/" || $0 == ":" || $0.isNewline ? "-" : $0 }).trimmingCharacters(in: .whitespaces)
        while result.hasPrefix(".") { result = "_" + result.dropFirst() }
        return result.isEmpty ? "Untitled" : String(result.prefix(150))
    }
}

/// Repository ▸ Export Selected Sequences…, Export Folder…, Export Library….
struct LibraryExportMenuItems: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Button("Export Selected Sequences…") { model.promptSequencesExport(Array(model.selection)) }
            .disabled(model.selection.isEmpty || model.repository == nil || model.exportBlocker != nil)
        Button("Export Folder…") { if let id = model.folderID { model.promptLibraryExport(folderID: id) } }
            .disabled(model.folderID == nil || !model.canMutate)
        Button("Export Library…") { model.promptLibraryExport(folderID: nil) }
            .disabled(!model.canMutate)
    }
}

/// Presents the folder/library export sheet; attached once to the main window.
struct LibraryExportSheets: ViewModifier {
    @ObservedObject var model: AppModel
    func body(content: Content) -> some View {
        content.sheet(item: $model.libraryExport) { session in LibraryExportSheet(model: model, session: session) }
    }
}

// MARK: Export Selected Sequences

@MainActor final class SequencesExportOptions: ObservableObject {
    enum Format: String, CaseIterable, Identifiable {
        case genbank = "GenBank", fasta = "FASTA", originals = "Original Sources"
        var id: String { rawValue }
        var fileExtension: String? { self == .genbank ? "gb" : self == .fasta ? "fasta" : nil }
        var title: String {
            switch self {
            case .genbank: return "GenBank: one multi-record file"
            case .fasta: return "FASTA: one multi-record file"
            case .originals: return "Original sources: a new folder"
            }
        }
        var detail: String {
            switch self {
            case .genbank: return "Current DNA and annotations of each sequence, in library order."
            case .fasta: return "Current DNA, each named by its sequence name."
            case .originals: return "The imported files, byte for byte. Sequences imported from one file share one copy."
            }
        }
    }
    let count: Int
    @Published var format = Format.genbank { didSet { changed?() } }
    var changed: (() -> Void)?
    init(count: Int) { self.count = count }
}

struct SequencesExportAccessory: View {
    @ObservedObject var options: SequencesExportOptions
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Format:", selection: $options.format) {
                ForEach(SequencesExportOptions.Format.allCases) { Text($0.title).tag($0) }
            }.fixedSize()
            Text(options.format.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, 20).padding(.vertical, 12).frame(width: 460, alignment: .leading)
    }
}

extension AppModel {
    /// Exports in the library table's display order, like Open and FASTA export.
    func promptSequencesExport(_ ids: [String]) {
        guard repository != nil, exportAllowed("Export Sequences") else { return }
        let selected = Set(ids)
        let ordered = records.filter { selected.contains($0.id) }.map(\.id)
        guard !ordered.isEmpty else { return }
        let options = SequencesExportOptions(count: ordered.count)
        let single = ordered.count == 1 ? records.first { $0.id == ordered[0] }?.name : nil
        let stem = LibraryExportNames.safe(single ?? "SeqDeck \(ordered.count) sequences")
        func name(_ format: SequencesExportOptions.Format) -> String { format.fileExtension.map { "\(stem).\($0)" } ?? "\(stem) originals" }
        let panel = NSSavePanel()
        panel.title = "Export \(ordered.count == 1 ? "Sequence" : "\(ordered.count) Sequences")"
        panel.prompt = "Export"
        panel.message = "Reads the library without changing it."
        func types(_ format: SequencesExportOptions.Format) -> [UTType] { format.fileExtension.flatMap { UTType(filenameExtension: $0) }.map { [$0] } ?? [] }
        panel.allowedContentTypes = types(options.format)
        panel.nameFieldStringValue = name(options.format)
        panel.isExtensionHidden = false
        let accessory = NSHostingView(rootView: SequencesExportAccessory(options: options))
        accessory.frame.size = accessory.fittingSize
        panel.accessoryView = accessory
        options.changed = { [weak panel, weak options] in
            guard let panel, let options else { return }
            // The name field names a new folder for original sources.
            panel.allowedContentTypes = types(options.format)
            panel.nameFieldStringValue = name(options.format)
        }
        Task {
            guard exportAllowed("Export Sequences") else { return }
            let response: NSApplication.ModalResponse
            if let window = nativeWindow ?? NSApp.keyWindow, window.attachedSheet == nil { response = await panel.beginSheetModal(for: window) } else { response = panel.runModal() }
            guard response == .OK, let url = panel.url else { return }
            switch options.format {
            case .fasta: await exportFASTA(ordered, to: url)
            case .genbank: await exportGenBank(ordered, to: url)
            case .originals: await exportOriginalSources(ordered, to: url)
            }
        }
    }

    func exportGenBank(_ ids: [String], to url: URL) async {
        guard let repository, exportAllowed("Export GenBank", saving: true) else { return }
        busy = true
        defer { busy = false }
        do {
            let bytes = try await repository.genbank(ids: ids)
            let protected = libraryDirectory
            try await Task.detached(priority: .userInitiated) { try SafeExport.write(bytes, to: url, protecting: protected) }.value
            message = "Exported \(ids.count) sequence\(ids.count == 1 ? "" : "s") as GenBank"
        } catch { self.error = error.localizedDescription }
    }

    func exportOriginalSources(_ ids: [String], to url: URL) async {
        guard let repository, exportAllowed("Export Original Sources", saving: true) else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await repository.exportOriginalSources(ids: ids, to: url, protecting: libraryDirectory)
            message = "Exported \(result.files.count) original source file\(result.files.count == 1 ? "" : "s") for \(result.recordCount) sequence\(result.recordCount == 1 ? "" : "s")"
            if !result.problems.isEmpty {
                let alert = NSAlert()
                alert.messageText = "\(result.problems.count) original source\(result.problems.count == 1 ? " was" : "s were") not exported"
                alert.informativeText = result.problems.prefix(12).joined(separator: "\n") + (result.problems.count > 12 ? "\n…and \(result.problems.count - 12) more" : "")
                    + "\n\nThe other \(result.files.count) file\(result.files.count == 1 ? " was" : "s were") written."
                alert.addButton(withTitle: "Show in Finder"); alert.addButton(withTitle: "OK")
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([result.directory]) }
            } else { NSWorkspace.shared.activateFileViewerSelecting([result.directory]) }
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: Export Folder / Export Library

@MainActor final class LibraryExportSession: ObservableObject, Identifiable {
    enum Phase {
        case options, running, finished(LibraryExportResult), stopped(String)
    }
    enum Verification: Equatable { case none, running, passed(Int), failed([String]) }
    let id = UUID()
    /// nil exports the whole library.
    let folderID: String?
    let scopeName: String
    let liveCount: Int
    @Published var genbank = true
    @Published var fasta = false
    @Published var originals = true
    @Published var includeSubfolders = true
    @Published var includeTrash = false
    @Published var phase = Phase.options
    @Published var progress: (done: Int, total: Int)?
    @Published var verification = Verification.none
    var task: Task<Void, Never>?

    init(folderID: String?, scopeName: String, liveCount: Int) {
        self.folderID = folderID; self.scopeName = scopeName; self.liveCount = liveCount
    }
    var formats: LibraryExportOptions {
        var options = LibraryExportOptions()
        if genbank { options.insert(.currentGenBank) }
        if fasta { options.insert(.fasta) }
        if originals { options.insert(.originalSources) }
        return options
    }
    var running: Bool { if case .running = phase { return true }; return false }
}

extension AppModel {
    func promptLibraryExport(folderID: String?) {
        guard repository != nil, canMutate, importReviewPending == nil, !importPresentationBlocked, libraryExport == nil else { return }
        if let folderID, !folders.contains(where: { $0.id == folderID }) { return }
        libraryExport = LibraryExportSession(folderID: folderID, scopeName: folderID.map { folderDisplayPath($0) } ?? "Library",
                                             liveCount: folderID.map { liveCount(folder: $0, subfolders: true) } ?? folderCounts.total)
    }

    /// Live (non-Trash) records in a folder and, optionally, every folder below it.
    func liveCount(folder id: String, subfolders: Bool) -> Int {
        guard subfolders else { return folderCounts.folders[id] ?? 0 }
        let children = Dictionary(grouping: folders, by: \.parentID)
        var pending = [id], seen = Set<String>(), total = 0
        while let next = pending.popLast() {
            guard seen.insert(next).inserted else { continue }
            total += folderCounts.folders[next] ?? 0
            pending += (children[next] ?? []).map(\.id)
        }
        return total
    }

    /// Chooses (or creates) an empty folder, then exports on the repository actor.
    func startLibraryExport(_ session: LibraryExportSession) {
        guard repository != nil, canMutate, libraryExport === session, !session.formats.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = session.folderID == nil ? "Export Library" : "Export Folder"
        panel.message = "Choose or create an empty folder. SeqDeck never overwrites existing files."
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let validator = EmptyExportFolderValidator(protecting: libraryDirectory)
        panel.delegate = validator
        let response = withExtendedLifetime(validator) { panel.runModal() }
        guard response == .OK, let url = panel.url, canMutate, libraryExport === session else { return }
        runLibraryExport(session, to: url)
    }

    /// Runs the reviewed options after a destination has been chosen. Kept separate
    /// from panel presentation so cancellation and publication can be tested directly.
    func runLibraryExport(_ session: LibraryExportSession, to url: URL) {
        guard let repository, canMutate, libraryExport === session, !session.formats.isEmpty else { return }
        let protected = libraryDirectory, folderID = session.folderID, formats = session.formats
        let subfolders = folderID == nil || session.includeSubfolders, trash = session.includeTrash
        busy = true
        session.phase = .running
        session.progress = nil
        let report: @Sendable (Int, Int) -> Void = { [weak session] done, total in
            // About a hundred updates per export keep the sheet responsive without flooding it.
            guard done == 0 || done == total || done % max(1, total / 100) == 0, let session else { return }
            Task { @MainActor in session.progress = (done, total) }
        }
        session.task = Task { [weak self, weak session] in
            let phase: LibraryExportSession.Phase
            do {
                let result = try await repository.exportLibrary(folderID: folderID, includeSubfolders: subfolders, to: url, options: formats,
                                                                includeTrash: trash, protecting: protected, progress: report)
                phase = .finished(result)
            } catch is CancellationError {
                phase = .stopped("Export cancelled. SeqDeck removed the files it had written.")
            } catch { phase = .stopped(error.localizedDescription) }
            guard let self, let session, self.libraryExport === session else { return }
            session.phase = phase
            self.busy = false
            if case .finished(let result) = phase {
                self.message = "Exported \(result.manifest.records.count) sequence\(result.manifest.records.count == 1 ? "" : "s") to \(result.directory.lastPathComponent)"
            }
        }
    }

    func verifyLibraryExport(_ session: LibraryExportSession, _ result: LibraryExportResult) {
        guard session.verification != .running else { return }
        session.verification = .running
        let directory = result.directory
        Task { [weak session] in
            let outcome = await Task.detached(priority: .userInitiated) { () -> LibraryExportSession.Verification in
                do {
                    let problems = try LibraryExport.verify(directory, expecting: result.manifest)
                    return problems.isEmpty ? .passed(Set(result.manifest.records.flatMap(\.files).map(\.path)).count) : .failed(problems)
                } catch { return .failed(["The manifest could not be read: \(error.localizedDescription)"]) }
            }.value
            session?.verification = outcome
        }
    }
}

/// Refuses non-empty folders and the library folder inside the open panel, so the user
/// can pick again without losing the panel.
final class EmptyExportFolderValidator: NSObject, NSOpenSavePanelDelegate {
    let protectedDirectory: URL
    init(protecting: URL) { protectedDirectory = protecting }
    func panel(_ sender: Any, validate url: URL) throws {
        try SafeExport.validate(url, protectedDirectory: protectedDirectory)
        let contents = try FileManager.default.contentsOfDirectory(atPath: url.path)
        guard contents.allSatisfy({ $0 == ".DS_Store" }) else {
            throw SeqDeckError.message("‘\(url.lastPathComponent)’ is not empty. Choose or create an empty folder; SeqDeck never overwrites existing files.")
        }
    }
}

struct LibraryExportSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: LibraryExportSession

    var body: some View {
        Group {
            switch session.phase {
            case .options: options
            case .running: running
            case .finished(let result): finished(result)
            case .stopped(let reason): stopped(reason)
            }
        }
        .padding(20).frame(width: 480)
        .interactiveDismissDisabled(session.running)
    }

    private var title: String { session.folderID == nil ? "Export Library" : "Export Folder" }

    private var options: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(scopeSummary).font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Formats").font(.subheadline.weight(.semibold))
                option("Current GenBank (.gb)", "Current DNA and annotations, one file per sequence.", $session.genbank)
                option("FASTA (.fasta)", "Current DNA, named by the sequence name.", $session.fasta)
                option("Original sources", "The imported files, byte for byte; sequences imported together share one copy.", $session.originals)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Include").font(.subheadline.weight(.semibold))
                if session.folderID != nil {
                    option("Subfolders", "Mirrors the folders below ‘\(session.scopeName)’.", $session.includeSubfolders)
                }
                option("Sequences in Trash", "Written under a Trash folder that mirrors their original folders.", $session.includeTrash)
            }
            Text("SeqDeck writes into a new or empty folder you choose, mirroring library folders, and adds manifest.json and manifest.tsv with a SHA-256 checksum for every file. The library is not changed.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if session.formats.isEmpty { Text("Choose at least one format.").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { model.libraryExport = nil }.keyboardShortcut(.cancelAction)
                Button("Choose Folder…") { model.startLibraryExport(session) }
                    .keyboardShortcut(.defaultAction).disabled(session.formats.isEmpty || model.busy)
            }
        }
    }

    private var scopeSummary: String {
        let count = session.folderID.map { model.liveCount(folder: $0, subfolders: session.includeSubfolders) } ?? session.liveCount
        let sequences = "\(count.formatted()) sequence\(count == 1 ? "" : "s")"
        guard session.folderID != nil else { return "All folders · \(sequences)" + (session.includeTrash ? " plus \(model.folderCounts.trash.formatted()) in Trash" : "") }
        return "\(session.scopeName) · \(sequences)" + (session.includeTrash ? " plus any in Trash" : "")
    }

    private func option(_ title: String, _ detail: String, _ value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.toggleStyle(.checkbox)
    }

    private var running: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            if let progress = session.progress, progress.total > 0 {
                ProgressView(value: Double(progress.done), total: Double(progress.total))
                Text("Exported \(progress.done.formatted()) of \(progress.total.formatted()) sequences…").font(.callout).foregroundStyle(.secondary).monospacedDigit()
            } else {
                ProgressView().progressViewStyle(.linear)
                Text("Preparing…").font(.callout).foregroundStyle(.secondary)
            }
            Text("The library is read-only until the export finishes. Cancelling removes the files written so far.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Cancel") { session.task?.cancel() }.keyboardShortcut(.cancelAction) }
        }
    }

    private func finished(_ result: LibraryExportResult) -> some View {
        let records = result.manifest.records
        let files = Set(records.flatMap(\.files).map(\.path)).count
        let trashed = records.filter(\.trashed).count
        let problems = result.problems
        let manifest = result.directory.appendingPathComponent(LibraryExport.manifestName)
        return VStack(alignment: .leading, spacing: 14) {
            Label("Export complete", systemImage: problems.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(problems.isEmpty ? Color.primary : Color.orange)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Sequences").foregroundStyle(.secondary)
                    Text(records.count.formatted() + (trashed > 0 ? " (\(trashed.formatted()) from Trash)" : "")).monospacedDigit()
                }
                GridRow { Text("Files").foregroundStyle(.secondary); Text("\(files.formatted()) plus manifest.json and manifest.tsv").monospacedDigit() }
                GridRow {
                    Text("Manifest").foregroundStyle(.secondary)
                    Text(manifest.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(manifest.path)
                }
            }.font(.callout)
            if !problems.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(problems.count) problem\(problems.count == 1 ? "" : "s"); the other formats of these sequences were written:")
                        .font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    ScrollView {
                        Text(problems.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: min(120, CGFloat(problems.count) * 16 + 8))
                }
            }
            verification
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([manifest]) }
                Button("Verify Export") { model.verifyLibraryExport(session, result) }.disabled(session.verification == .running)
                    .help("Re-reads every exported file and compares it with its manifest checksum")
                Spacer()
                Button("Done") { model.libraryExport = nil }.keyboardShortcut(.defaultAction)
                // Esc closes too; a Return-bound Done alone would leave Esc doing nothing.
                Button("") { model.libraryExport = nil }.keyboardShortcut(.cancelAction).frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var verification: some View {
        switch session.verification {
        case .none: EmptyView()
        case .running:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Verifying checksums…").font(.callout).foregroundStyle(.secondary) }
        case .passed(let count):
            Label("All \(count.formatted()) files match their manifest checksums.", systemImage: "checkmark.seal").font(.callout).foregroundStyle(.green)
        case .failed(let problems):
            VStack(alignment: .leading, spacing: 4) {
                Label("\(problems.count) file\(problems.count == 1 ? "" : "s") missing or changed", systemImage: "xmark.octagon").font(.callout).foregroundStyle(.red)
                Text(problems.prefix(8).joined(separator: "\n") + (problems.count > 8 ? "\n…" : "")).font(.caption).textSelection(.enabled)
            }
        }
    }

    private func stopped(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Close") { model.libraryExport = nil }.keyboardShortcut(.cancelAction)
                Button("Try Again…") { session.phase = .options; session.verification = .none }.keyboardShortcut(.defaultAction)
            }
        }
    }
}
