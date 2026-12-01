import AppKit
import SwiftUI
import SeqDeckCore

/// One "Annotate from My Library" session: a cancellable search, then review.
struct LibraryAnnotationRun: Identifiable {
    enum Phase { case reading, matching(features: Int), review, failed(String) }
    /// Sheet identity; kept when the search runs again.
    let id: UUID
    /// Identifies one search, so a cancelled one can never publish results.
    let generation = UUID()
    let recordID: String
    let recordName: String
    var phase = Phase.reading
    /// Taken when the search starts; committing refuses if the record changed since.
    var baseline: AnnotationSnapshot?
    var proposals: [AnnotationProposal] = []
    var commitError: String?
}

extension AppModel {
    var canAnnotateFromLibrary: Bool {
        canMutate && dnaDraft == nil && libraryAnnotation == nil && !comparisonVisible && active.map { $0.summary.deletedAt == nil } == true && !activeIsScratch
    }

    func annotateFromLibrary() {
        guard canAnnotateFromLibrary, let record = active else {
            // Context menus cannot see model state; explain instead of doing nothing.
            if active != nil { NSSound.beep(); message = "Annotate from My Library is unavailable for Trash records and unsaved scratch tabs, while editing DNA, during a comparison or while SeqDeck is busy." }
            return
        }
        runLibraryAnnotation(recordID: record.id, name: record.summary.name, sheet: UUID())
    }

    /// Reads the library's eligible features on the repository actor and matches them
    /// in a detached task; Cancel stops both.
    func runLibraryAnnotation(recordID: String, name: String, sheet: UUID) {
        guard let repository else { return }
        libraryAnnotationTask?.cancel()
        let run = LibraryAnnotationRun(id: sheet, recordID: recordID, recordName: name)
        let generation = run.generation
        libraryAnnotation = run
        libraryAnnotationTask = Task.detached(priority: .userInitiated) { [weak self] in
            func update(_ change: @escaping @Sendable (inout LibraryAnnotationRun) -> Void) async {
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled, var run = self.libraryAnnotation, run.generation == generation else { return }
                    change(&run)
                    self.libraryAnnotation = run
                }
            }
            do {
                let baseline = try await repository.annotationSnapshot(recordID: recordID)
                let catalog = try await repository.libraryFeatureCatalog(excluding: recordID)
                let count = catalog.count
                await update { $0.phase = .matching(features: count) }
                let proposals = try LibraryAnnotation.proposals(for: baseline.record, catalog: catalog)
                await update { $0.baseline = baseline; $0.proposals = proposals; $0.phase = .review }
            } catch is CancellationError {
            } catch {
                let message = error.localizedDescription
                await update { $0.phase = .failed(message) }
            }
        }
    }

    func cancelLibraryAnnotation() {
        libraryAnnotationTask?.cancel()
        libraryAnnotationTask = nil
        libraryAnnotation = nil
    }

    /// Adds the chosen proposals as ONE version and ONE undo step against the baseline
    /// taken when the search started.
    func addLibraryAnnotations(_ chosen: [AnnotationProposal]) async {
        guard let run = libraryAnnotation, let baseline = run.baseline, !chosen.isEmpty else { return }
        func fail(_ message: String) {
            if var current = libraryAnnotation, current.generation == run.generation { current.commitError = message; libraryAnnotation = current }
        }
        guard canMutate, let repository else { fail("SeqDeck is busy. Try again in a moment; nothing was changed."); return }
        busy = true
        defer { busy = false }
        do {
            try await repository.commitAnnotations(baseline: baseline, features: baseline.record.features + chosen.map(\.feature), name: "Annotate from Library")
        } catch { fail("Nothing was added. " + error.localizedDescription); return }
        libraryAnnotationTask = nil
        libraryAnnotation = nil
        do { try await annotationsChanged(recordID: run.recordID, selectedID: nil) } catch { self.error = error.localizedDescription }
        message = "Added \(chosen.count.formatted()) feature\(chosen.count == 1 ? "" : "s") from My Library · Undo available"
    }
}

/// Progress, review and commit for Annotate from My Library.
struct LibraryAnnotationSheet: View {
    @ObservedObject var model: AppModel
    /// The presented item; it stays on screen while the sheet animates closed.
    let run: LibraryAnnotationRun
    @State private var unchecked = Set<String>()
    @State private var filter = ""
    @State private var focused: String?
    static let rules = "Only exact matches are proposed (either strand, and across the origin of circular records) of complete, contiguous features at least \(LibraryAnnotation.minimumLength) bp long from your other records; records in Trash are not used. A feature already present at the same location with the same type or name is skipped. Features whose qualifiers cite positions in their own record (such as /transl_except) are not copied."

    var body: some View {
        switch run.phase {
        case .reading, .matching: progress(run)
        case .failed(let message): failure(run, message)
        case .review: if run.proposals.isEmpty { empty(run) } else { review(run) }
        }
    }

    private func progress(_ run: LibraryAnnotationRun) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Annotate from My Library").font(.headline)
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                if case .matching(let count) = run.phase { Text("Matching \(count.formatted()) library feature\(count == 1 ? "" : "s") against “\(run.recordName)”…") }
                else { Text("Reading features from your library…") }
            }
            Text("Looking for exact copies of features from your other records.").font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Cancel") { model.cancelLibraryAnnotation() }.keyboardShortcut(.cancelAction) }
        }.padding(20).frame(width: 460)
    }

    private func failure(_ run: LibraryAnnotationRun, _ message: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Annotate from My Library").font(.headline)
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Close") { model.cancelLibraryAnnotation() }.keyboardShortcut(.cancelAction)
                Button("Run Again") { rerun(run) }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 460)
    }

    private func empty(_ run: LibraryAnnotationRun) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("No library features found in “\(run.recordName)”").font(.headline)
            Text(Self.rules).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Close") { model.cancelLibraryAnnotation() }.keyboardShortcut(.defaultAction) }
        }.padding(20).frame(width: 480)
    }

    private func review(_ run: LibraryAnnotationRun) -> some View {
        let length = run.baseline?.record.summary.length ?? 1
        let needle = filter.trimmingCharacters(in: .whitespaces)
        let rows = needle.isEmpty ? run.proposals : run.proposals.filter {
            "\($0.feature.displayLabel) \($0.feature.type) \($0.sourceRecordName)".localizedCaseInsensitiveContains(needle)
        }
        let chosen = run.proposals.filter { !unchecked.contains($0.id) }
        let hiddenChosen = chosen.count - rows.filter { !unchecked.contains($0.id) }.count
        let sources = Set(run.proposals.map(\.sourceRecordID)).count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Annotate from My Library").font(.headline)
                    Text("\(run.proposals.count.formatted()) proposed feature\(run.proposals.count == 1 ? "" : "s") for “\(run.recordName)” from \(sources) record\(sources == 1 ? "" : "s")"
                         + (run.proposals.count >= LibraryAnnotation.maximumProposals ? " · showing the first \(LibraryAnnotation.maximumProposals.formatted())" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                TextField("Filter by name, type or source", text: $filter).textFieldStyle(.roundedBorder).frame(width: 230)
            }.padding(16)
            Table(rows, selection: $focused) {
                TableColumn("") { proposal in
                    Toggle("", isOn: Binding(get: { !unchecked.contains(proposal.id) }, set: { if $0 { unchecked.remove(proposal.id) } else { unchecked.insert(proposal.id) } }))
                        .toggleStyle(.checkbox).labelsHidden()
                }.width(22)
                TableColumn("Name") { proposal in Text(proposal.feature.displayLabel).lineLimit(1).help(proposal.feature.displayLabel) }.width(min: 120, ideal: 180)
                TableColumn("Type") { proposal in Text(proposal.feature.type).foregroundStyle(.secondary) }.width(min: 70, ideal: 95)
                TableColumn("Location") { proposal in
                    Text("\((proposal.start + 1).formatted())–\(((proposal.start + proposal.count - 1) % length + 1).formatted())").monospacedDigit()
                }.width(min: 100, ideal: 130)
                TableColumn("Strand") { proposal in Text(proposal.reverse ? "−" : "+").foregroundStyle(.secondary) }.width(min: 45, ideal: 55)
                TableColumn("Length") { proposal in Text("\(proposal.count.formatted()) bp").monospacedDigit().foregroundStyle(.secondary) }.width(min: 65, ideal: 80)
                TableColumn("Source") { proposal in
                    let others = proposal.sourceCount - 1
                    Text(proposal.sourceRecordName + (others > 0 ? " +\(others) record\(others == 1 ? "" : "s")" : "")).lineLimit(1).help(proposal.feature.provenance)
                }.width(min: 140, ideal: 220)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                Button("Check") { unchecked.subtract(ids) }.disabled(ids.isEmpty)
                Button("Uncheck") { unchecked.formUnion(ids) }.disabled(ids.isEmpty)
            }
            .onChange(of: focused) { _, id in reveal(id, run: run) }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button("Select All") { unchecked.subtract(rows.map(\.id)) }.disabled(rows.isEmpty)
                    Button("Select None") { unchecked.formUnion(rows.map(\.id)) }.disabled(rows.isEmpty)
                    Text("\(chosen.count.formatted()) of \(run.proposals.count.formatted()) checked" + (hiddenChosen > 0 ? " · \(hiddenChosen.formatted()) hidden by the filter" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }.controlSize(.small)
                Text(Self.rules).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let error = run.commitError {
                    HStack(spacing: 10) {
                        Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Run Again") { rerun(run) }.controlSize(.small).help("Search again against the record's current annotations")
                    }
                }
                HStack {
                    Spacer()
                    Button("Cancel") { model.cancelLibraryAnnotation() }.keyboardShortcut(.cancelAction)
                    Button("Add \(chosen.count.formatted()) Feature\(chosen.count == 1 ? "" : "s")") { Task { await model.addLibraryAnnotations(chosen) } }
                        .keyboardShortcut(.defaultAction).disabled(chosen.isEmpty || !model.canMutate)
                }
            }.padding(16)
        }
        .frame(minWidth: 800, idealWidth: 900, minHeight: 460, idealHeight: 580)
    }

    /// Selects the proposal's bases in the record's views (one shared selection).
    private func reveal(_ id: String?, run: LibraryAnnotationRun) {
        guard let id, let proposal = run.proposals.first(where: { $0.id == id }), let record = model.active, record.id == run.recordID,
              record.sha256 == run.baseline?.record.sha256,
              let region = SequenceRegion(start: proposal.start, count: proposal.count, length: record.summary.length, circular: record.topology == .circular)
        else { return }
        model.chooseSequence(SequenceSelection(region: region), reveal: true)
    }

    private func rerun(_ run: LibraryAnnotationRun) {
        unchecked = []; focused = nil
        model.runLibraryAnnotation(recordID: run.recordID, name: run.recordName, sheet: run.id)
    }
}
