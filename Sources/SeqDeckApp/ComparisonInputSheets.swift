import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SeqDeckCore

/// Searchable, multi-select list of library records to add as queries (never the reference).
struct ComparisonLibraryPicker: View {
    @ObservedObject var session: ComparisonSession
    @Environment(\.dismiss) private var dismiss
    @State private var summaries: [RecordSummary] = []
    @State private var search = ""
    @State private var chosen = Set<String>()
    @State private var failure: String?
    @State private var loaded = false
    /// Filtered when the search or the records change, not on every selection change.
    @State private var shown: [RecordSummary] = []
    private var listed: Set<String> { Set(session.queries.map(\.id)) }
    private func filter() {
        let text = search.trimmingCharacters(in: .whitespaces)
        shown = text.isEmpty ? summaries : summaries.filter {
            $0.name.localizedCaseInsensitiveContains(text) || $0.folderPath.localizedCaseInsensitiveContains(text) || $0.sourceName.localizedCaseInsensitiveContains(text)
        }
    }
    private var room: Int { ComparisonInput.maximumQueries - session.queries.count }
    private func unavailable(_ record: RecordSummary, listed: Set<String>? = nil) -> String? {
        if (listed ?? self.listed).contains(record.id) { return "Already compared" }
        if record.length > ComparisonInput.maximumBases { return "Longer than 100 kb" }
        return nil
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add from Library").font(.headline)
            Text("Each record is compared independently to \(session.reference.summary.name). Nothing in the library changes.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Search names, folders or source files", text: $search).textFieldStyle(.roundedBorder)
                .onChange(of: search) { _, _ in filter() }
            List(selection: $chosen) {
                ForEach(shown) { record in
                    let reason = unavailable(record)
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(record.name).lineLimit(1)
                            Text(record.folderPath.isEmpty ? "Repository root" : record.folderPath).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if let reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
                        Text("\(record.length.formatted()) bp · \(record.topology.rawValue)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }.opacity(reason == nil ? 1 : 0.5).selectionDisabled(reason != nil)
                    // Tag last, as in the sidebar: a modifier after `.tag` can hide it from List selection.
                    .tag(record.id)
                }
            }
            .frame(minHeight: 260)
            .overlay {
                if !loaded { ProgressView().controlSize(.small) }
                else if shown.isEmpty { Text(summaries.isEmpty ? "No other records in the library" : "No matching records").foregroundStyle(.secondary) }
            }
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in add(ids) }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
            HStack {
                Text(chosen.count > room ? "Only \(room) more \(room == 1 ? "query fits" : "queries fit") in this session." : "\(chosen.count) selected · \(room) more \(room == 1 ? "query fits" : "queries fit")")
                    .font(.caption).foregroundStyle(chosen.count > room ? .red : .secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(chosen.count > 1 ? "Add \(chosen.count) Queries" : "Add Query") { add(chosen) }
                    .keyboardShortcut(.defaultAction).disabled(chosen.isEmpty || chosen.count > room)
            }
        }
        .padding(18).frame(width: 560, height: 470)
        .task {
            guard let repository = session.repository else { failure = "The library is not open."; loaded = true; return }
            do {
                let reference = session.reference.id
                summaries = try await repository.records().filter { $0.id != reference }
                filter()
            } catch { failure = error.localizedDescription }
            loaded = true
        }
    }
    private func add(_ ids: Set<String>) {
        let listed = self.listed
        let usable = summaries.filter { ids.contains($0.id) && unavailable($0, listed: listed) == nil }.map(\.id)
        guard !usable.isEmpty, usable.count <= room else { return }
        session.add(recordIDs: usable); dismiss()
    }
}

/// FASTA, GenBank or bare DNA typed or pasted as queries; validated before adding.
struct ComparisonPasteSheet: View {
    @ObservedObject var session: ComparisonSession
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var name = ""
    @State private var failure: String?
    private var raw: Bool { let t = text.trimmingCharacters(in: .whitespacesAndNewlines); return !t.hasPrefix(">") && !t.hasPrefix("LOCUS ") }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Paste Sequence").font(.headline)
            Text("FASTA (one or more records), GenBank, or bare DNA. Whitespace is ignored; other characters are reported, never removed. The text is not saved.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.system(size: 11, design: .monospaced)).frame(minHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: .separatorColor)))
                .onChange(of: text) { _, _ in failure = nil }
            HStack {
                Text("Name").foregroundStyle(raw ? .primary : .secondary)
                TextField(raw ? "Pasted sequence" : "Names come from the FASTA or GenBank text", text: $name).textFieldStyle(.roundedBorder).disabled(!raw)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            HStack {
                Button("Paste from Clipboard") { if let value = NSPasteboard.general.string(forType: .string) { text = value } }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    if let problem = session.add(pasted: text, name: name) { failure = problem } else { dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18).frame(width: 560, height: 460)
        .onAppear {
            // Start with clipboard DNA or FASTA when it looks like a sequence.
            if text.isEmpty, let value = NSPasteboard.general.string(forType: .string), value.utf8.count <= 200_000,
               (try? ComparisonInput.pasted(value)) != nil { text = value }
        }
    }
}

extension ComparisonSession {
    /// Files, library records or tabs, or plain text dropped onto the comparison.
    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        let strings = providers.filter { $0.canLoadObject(ofClass: NSString.self) && !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !files.isEmpty || !strings.isEmpty else { return false }
        Task { @MainActor in
            var urls = [URL](), records = [String](), texts = [String]()
            for provider in files {
                if let data = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil), !url.hasDirectoryPath { urls.append(url) }
            }
            for provider in strings {
                let text = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                    _ = provider.loadObject(ofClass: NSString.self) { object, _ in continuation.resume(returning: object as? String) }
                }
                guard let text else { continue }
                if let prefix = [LibraryPayload.record, LibraryPayload.tab].first(where: text.hasPrefix) { records.append(String(text.dropFirst(prefix.count))) }
                else if !text.hasPrefix(LibraryPayload.folder) { texts.append(text) }
            }
            if !urls.isEmpty { add(urls: urls) }
            if !records.isEmpty { add(recordIDs: records) }
            for text in texts { if let failure = add(pasted: text, name: "Dropped sequence") { problem = failure } }
            if urls.isEmpty && records.isEmpty && texts.isEmpty { problem = "Drop FASTA or GenBank files, library records or DNA text." }
        }
        return true
    }
}
