import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SeqDeckCore

/// Drag payloads within the app. Identity is always the UUID, never a name.
enum LibraryPayload {
    static let record = "seqdeck-record:", folder = "seqdeck-folder:", tab = "seqdeck-tab:"
    static func provider(_ prefix: String, _ id: String) -> NSItemProvider { NSItemProvider(object: (prefix + id) as NSString) }
}

/// Where a drop lands in the sidebar or window.
enum DropTarget: Equatable { case folder(String?), trash, currentLocation, scratchpad }

extension AppModel {
    // MARK: History
    func goBack() { navigate(from: &backStack, to: &forwardStack) }
    func goForward() { navigate(from: &forwardStack, to: &backStack) }
    private func navigate(from source: inout [String], to destination: inout [String]) {
        guard let target = source.popLast() else { return }
        let known = ["all", "root", "trash", "favorites", Self.scratchpadLocation].contains(target) || folders.contains { $0.id == target }
        guard known else { return }
        destination.append(location)
        navigatingHistory = true; location = target; navigatingHistory = false
    }

    // MARK: Quick Look and opening
    func toggleQuickLook() {
        if quickLookID != nil { quickLookID = nil; return }
        guard selection.count == 1, let id = selection.first else { NSSound.beep(); return }
        quickLookID = id
    }
    func flushPendingOpens() {
        if let review = importReviewPending { presentImportReview(review); return }
        guard canReviewImport, !pendingImports.isEmpty else { return }
        let next = pendingImports.removeFirst()
        reviewImport(next.urls, destination: next.destination, scratch: next.scratch)
    }
    /// Imports go to the folder being viewed; All Sequences, search results and Trash import to the root.
    var importDestination: String? { globalSearch || inTrash ? nil : folderID }
    /// Finder "Open With", Dock drops and window drops import durable copies; the files are untouched.
    func openExternal(_ urls: [URL]) {
        let files = urls.filter { url in
            var isDirectory: ObjCBool = false
            return url.isFileURL && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        guard !files.isEmpty else { if !urls.isEmpty { message = "Folders cannot be imported; drop the sequence files themselves." }; return }
        reviewImport(files, destination: importDestination, scratch: inScratchpad)
    }

    // MARK: Drops
    /// Handles record, folder and file drops. Returns false when nothing usable was offered.
    func handleDrop(_ providers: [NSItemProvider], on target: DropTarget, modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags) -> Bool {
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        let strings = providers.filter { $0.canLoadObject(ofClass: NSString.self) && !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !files.isEmpty || !strings.isEmpty, canMutate else { return false }
        // Capture the modifier at the drop, before providers load asynchronously.
        let opensScratch = !files.isEmpty && modifiers.contains(.option)
        guard !opensScratch || canOpenScratchFiles else { return false }
        let fileDestination: String?
        switch target {
        case .folder(let id): fileDestination = id
        case .trash, .scratchpad: fileDestination = nil
        case .currentLocation: fileDestination = importDestination
        }
        let toScratchpad = target == .scratchpad || (target == .currentLocation && inScratchpad)
        // The drop is accepted before its URLs load. Until they are handed on, restore must not clear
        // them, and this window must not close (nor the app quit) under them.
        library.dropsLoading += files.count
        dropsLoading += files.count
        Task { @MainActor in
            defer { library.dropsLoading -= files.count; dropsLoading -= files.count }
            var urls = [URL](), payloads = [String]()
            for provider in files {
                let item = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier)
                if let url = item as? URL { urls.append(url) }
                else if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) { urls.append(url) }
            }
            if opensScratch {
                if urls.isEmpty { message = "Could not read the dropped file URLs." }
                else { await openScratchFiles(urls) }
                return
            }
            for provider in strings {
                if let text = try? await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<String?, Error>) in
                    _ = provider.loadObject(ofClass: NSString.self) { object, error in
                        if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: object as? String) }
                    }
                }) { payloads.append(text) }
            }
            if !urls.isEmpty {
                openExternalImport(urls, destination: fileDestination, scratch: toScratchpad)
            }
            let records = payloads.filter { $0.hasPrefix(LibraryPayload.record) }.map { String($0.dropFirst(LibraryPayload.record.count)) }
            let folders = payloads.filter { $0.hasPrefix(LibraryPayload.folder) }.map { String($0.dropFirst(LibraryPayload.folder.count)) }
            switch target {
            case .folder(let destination):
                if !records.isEmpty { await moveRecords(ids: records, folderID: destination) }
                for folder in folders where folder != destination { await moveFolder(id: folder, parentID: destination) }
            case .trash:
                // A drop on Trash only ever trashes (with confirmation); it never restores.
                if !records.isEmpty && !inTrash { promptTrash(records) }
            case .currentLocation, .scratchpad: break
            }
        }
        return true
    }
    private func openExternalImport(_ urls: [URL], destination: String?, scratch: Bool) {
        let files = urls.filter { !$0.hasDirectoryPath }
        guard !files.isEmpty else { message = "Folders cannot be imported; drop the sequence files themselves."; return }
        reviewImport(files, destination: destination, scratch: scratch)
    }

    // MARK: Folders
    func promptNewFolder(parentID: String?, moving ids: [String] = []) {
        guard canMutate, let window = nativeWindow ?? NSApp.keyWindow, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = ids.isEmpty ? "New Folder" : "New Folder with \(ids.count) Sequence\(ids.count == 1 ? "" : "s")"
        alert.informativeText = parentID.map { "Inside \(folderDisplayPath($0))." } ?? "At the repository root."
        alert.addButton(withTitle: "Create"); alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: ""); field.placeholderString = "Folder name"; field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = field; alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let name = field.stringValue
            Task { @MainActor in
                if !ids.isEmpty {
                    // The moves are one undoable step; tabs reload their folder paths.
                    var created: String?
                    await self.metadataMutation { created = try await self.journalNewFolder(name: name, parentID: parentID, moving: ids, in: $0) }
                    guard let created else { return }
                    self.message = "Moved \(ids.count) sequence\(ids.count == 1 ? "" : "s") into the new folder"
                    self.globalSearch = false; self.location = created
                    return
                }
                var created: String?
                await self.metadataMutation(ids: []) { created = try await $0.createFolder(name: name, parentID: parentID) }
                if let created { self.globalSearch = false; self.location = created }
            }
        }
    }

    // MARK: Tabs
    func moveTab(_ id: String, before target: String?) {
        guard let from = tabs.firstIndex(where: { $0.id == id }), id != target else { return }
        let tab = tabs.remove(at: from)
        let to = target.flatMap { t in tabs.firstIndex { $0.id == t } } ?? tabs.count
        tabs.insert(tab, at: to)
        if previewID == id { previewID = nil }
    }
}

/// Spacebar preview of a library row: a small map and a few facts, without a tab.
struct QuickLookCard: View {
    @ObservedObject var model: AppModel
    let id: String
    @State private var record: DNARecord?
    @State private var failure: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let record {
                Text(record.summary.name).font(.headline).lineLimit(2)
                MoleculeMapView(record: record, mode: record.topology == .circular ? .plasmid : .linear, selectedFeatureID: nil, selectedBases: nil,
                                selectedFragment: nil, sites: [], selectedSite: nil,
                                hidden: Set(record.features.filter { $0.type == "source" }.map(\.id)),
                                onFeature: { _ in }, onSite: { _ in }, onInterval: { _ in })
                    .frame(width: 420, height: 300).allowsHitTesting(false)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    GridRow { Text("Length").foregroundStyle(.secondary); Text("\(record.summary.length.formatted()) bp") }
                    GridRow { Text("Topology").foregroundStyle(.secondary); Text(record.topology.rawValue.capitalized) }
                    GridRow { Text("GC").foregroundStyle(.secondary); Text(String(format: "%.1f%%", record.gcPercent)) }
                    GridRow { Text("Features").foregroundStyle(.secondary); Text("\(record.features.count)") }
                    GridRow { Text("Folder").foregroundStyle(.secondary); Text(model.placementPath(record.summary)).lineLimit(1) }
                }.font(.callout)
                HStack { Spacer(); Button("Open") { model.quickLookID = nil; Task { await model.open(record.id) } }.keyboardShortcut(.defaultAction) }
            } else if let failure { Text(failure).foregroundStyle(.secondary) }
            else { ProgressView().frame(width: 420, height: 300) }
        }
        .padding(16)
        .frame(width: 452, height: record == nil ? 340 : 560, alignment: .top)
        .task(id: id) {
            do { record = try await model.repository?.record(id: id) } catch { failure = error.localizedDescription }
        }
        .onKeyPress(.space) { model.quickLookID = nil; return .handled }
    }
}

/// ⌘P: open any record by typing part of its name or folder path.
struct QuickOpenSheet: View {
    @ObservedObject var model: AppModel
    @State private var query = ""
    @State private var all: [RecordSummary] = []
    @State private var highlighted = 0
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var matches: [RecordSummary] = []
    nonisolated static func rankMatches(_ query: String, all: [RecordSummary]) -> [RecordSummary] {
        let needle = query.lowercased().filter { !$0.isWhitespace }
        guard !needle.isEmpty else { return Array(all.prefix(60)) }
        var scored = [(Int, RecordSummary)]()
        for (i, record) in all.enumerated() {
            if i % 128 == 0 && Task.isCancelled { return [] }
            if let score = Self.score(needle, in: record.name.lowercased()) { scored.append((score + 1000, record)) }
            else if let score = Self.score(needle, in: (record.folderPath + " " + record.name).lowercased()) { scored.append((score, record)) }
        }
        return scored.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1.name.localizedStandardCompare($1.1.name) == .orderedAscending }.prefix(60).map(\.1)
    }
    /// Subsequence match; contiguous runs and early matches score higher.
    nonisolated static func score(_ needle: String, in haystack: String) -> Int? {
        var score = 0, run = 0, index = haystack.startIndex
        for character in needle {
            guard let found = haystack[index...].firstIndex(of: character) else { return nil }
            run = found == index ? run + 1 : 0
            score += 1 + run * 3 - min(10, haystack.distance(from: index, to: found))
            index = haystack.index(after: found)
        }
        return score
    }
    var body: some View {
        let results = matches
        VStack(spacing: 0) {
            TextField("Open sequence…", text: $query).textFieldStyle(.plain).font(.title3).padding(14).focused($focused)
                .onSubmit { open(results) }
                .onKeyPress(.downArrow) { highlighted = min(results.count - 1, highlighted + 1); return .handled }
                .onKeyPress(.upArrow) { highlighted = max(0, highlighted - 1); return .handled }
                .onChange(of: query) { _, _ in highlighted = 0 }
            Divider()
            ScrollViewReader { proxy in
                List(Array(results.enumerated()), id: \.element.id) { index, record in
                    HStack {
                        Image(systemName: record.topology == .circular ? "circle.dashed" : "line.3.horizontal").foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(record.name).lineLimit(1)
                            Text(record.folderPath + " · \(record.length.formatted()) bp").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 2).contentShape(Rectangle())
                    .listRowBackground(index == highlighted ? Color.accentColor.opacity(0.18) : Color.clear)
                    .onTapGesture { highlighted = index; open(results) }
                    .id(index)
                }.listStyle(.plain)
                    .onChange(of: highlighted) { _, index in proxy.scrollTo(index) }
            }
            if results.isEmpty { Text(all.isEmpty ? "Loading…" : "No matching sequences").foregroundStyle(.secondary).padding() }
        }
        .frame(width: 520, height: 420)
        .onAppear { focused = true }
        .task { all = (try? await model.repository?.records(matching: LibraryQuery(scratchpad: .included))) ?? [] }
        .task(id: query + "|" + String(all.count)) {
            let needle = query, snapshot = all
            let task = Task.detached(priority: .userInitiated) { Self.rankMatches(needle, all: snapshot) }
            let value = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            matches = value
        }
        .onExitCommand { dismiss() }
    }
    private func open(_ results: [RecordSummary]) {
        guard results.indices.contains(highlighted) else { return }
        let id = results[highlighted].id
        dismiss()
        Task { await model.open(id) }
    }
}
