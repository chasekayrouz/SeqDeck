import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SeqDeckCore

/// One import from the panel, a drop, Finder or the Dock. Files are read off the main actor;
/// the sheet appears once the batch needs a decision or reading takes more than a moment.
/// Nothing is stored until the person confirms, except a single clean file (no warnings,
/// duplicates or errors), which imports directly as before.
@MainActor final class ImportReview: ObservableObject, Identifiable {
    enum Phase: Equatable { case reading(done: Int, total: Int), ready, importing, failed(String) }

    /// A duplicate or in-batch match shown under a sequence name.
    struct Badge: Hashable {
        let text: String
        let kind: String
        let exact: Bool
    }
    /// What a badge compares with: a library record's topology or another sequence in this batch.
    enum BadgeSource: Hashable { case library(Topology), batch(ImportItemID) }

    /// Display strings computed once, so scrolling a large batch only lays out rows.
    struct Row: Identifiable {
        let id: ImportItemID
        let name: String
        let filename: String
        let format: String
        let length: String
        let topology: String
        let circular: Bool
        /// FASTA establishes no topology, so its rows take a declared one (default Unknown).
        let declarable: Bool
        let topologyValue: Topology
        let features: String
        let warnings: [String]
        let duplicateCount: Int
        /// A bounded sample for the tooltip; the count and skip decision include every match.
        let badges: [Badge]
        let sources: [BadgeSource]
        var duplicateHelp: String {
            let details = badges.map { "\($0.text) · \($0.kind)" }.joined(separator: "\n")
            return duplicateCount > badges.count ? details + "\nShowing \(badges.count) of \(duplicateCount.formatted()) matches." : details
        }
    }

    struct FileGroup: Identifiable {
        let id: Int
        let filename: String
        let detail: String
        let error: String?
        var rows: [Row]
    }

    let id = UUID()
    let urls: [URL]
    let destination: String?
    let destinationName: String
    /// Import into the Scratchpad instead of the destination (off unless the Scratchpad is shown).
    @Published var scratch: Bool
    /// Declared topologies of FASTA rows; absent rows stay Unknown.
    @Published private(set) var declaredTopologies: [ImportItemID: Topology] = [:]
    @Published var phase: Phase
    @Published var included = Set<ImportItemID>()
    @Published var expanded = Set<ImportItemID>()
    /// Why the last Import failed; the batch was rolled back and nothing was stored.
    @Published var failure: String?
    private(set) var preview: ImportPreview?
    private(set) var groups: [FileGroup] = []
    private(set) var exactDuplicates = Set<ImportItemID>()
    private(set) var itemCount = 0
    private(set) var declarable = Set<ImportItemID>()
    private var itemsByID: [ImportItemID: ImportPreview.Item] = [:]
    private var rowPositions: [ImportItemID: (group: Int, row: Int)] = [:]
    var task: Task<Void, Never>?

    init(urls: [URL], destination: String?, destinationName: String, scratch: Bool = false) {
        self.urls = urls; self.destination = destination; self.destinationName = destinationName; self.scratch = scratch
        phase = .reading(done: 0, total: urls.count)
    }

    func progressed(_ done: Int, _ total: Int) {
        if case .reading = phase { phase = .reading(done: done, total: total) }
    }

    /// Every item starts included, exact duplicates too; "Skip Duplicates" unchecks them.
    func load(_ preview: ImportPreview, folderPath: (String?) -> String) {
        self.preview = preview
        exactDuplicates = preview.exactDuplicates
        itemCount = preview.items.count
        included = Set(preview.items.map(\.id))
        declaredTopologies = [:]
        rowPositions = [:]
        itemsByID = Dictionary(uniqueKeysWithValues: preview.items.map { ($0.id, $0) })
        declarable = Set(preview.files.filter { $0.format == .fasta }.flatMap { $0.items.map(\.id) })
        let names = Dictionary(uniqueKeysWithValues: preview.items.map { ($0.id, $0.name) })
        groups = preview.files.enumerated().map { groupIndex, file in
            let format = file.format?.rawValue ?? "Unreadable"
            let rows = file.items.enumerated().map { rowIndex, item -> Row in
                rowPositions[item.id] = (groupIndex, rowIndex)
                var badges = item.duplicates.prefix(8).map { duplicate -> Badge in
                    let place = duplicate.record.isScratch ? "Scratchpad" : folderPath(duplicate.record.folderID)
                    return Badge(text: duplicate.inTrash ? "Already in Trash: \(duplicate.record.name) (from \(place))" : "Already in library: \(duplicate.record.name) (\(place))",
                                 kind: Self.kind(duplicate.match == .sameDNAAndTopology), exact: duplicate.match == .sameDNAAndTopology)
                }
                var sources = item.duplicates.prefix(8).map { BadgeSource.library($0.record.topology) }
                badges += item.batchDuplicates.prefix(8 - badges.count).map { other in
                    let file = preview.files[other.item.file].filename
                    return Badge(text: "Also in this import: \(names[other.item] ?? "sequence") (\(file))", kind: Self.kind(other.match == .sameDNAAndTopology),
                                 exact: other.match == .sameDNAAndTopology)
                }
                sources += item.batchDuplicates.prefix(8 - sources.count).map { BadgeSource.batch($0.item) }
                return Row(id: item.id, name: item.name, filename: file.filename, format: format,
                           length: "\(item.length.formatted()) bp",
                           topology: Self.topologyName(item.topology), circular: item.topology == .circular,
                           declarable: declarable.contains(item.id), topologyValue: item.topology, features: item.featureCount.formatted(),
                           warnings: item.warnings, duplicateCount: item.duplicates.count + item.batchDuplicates.count, badges: badges, sources: sources)
            }
            let count = file.items.count
            return FileGroup(id: file.id, filename: file.filename,
                             detail: file.error == nil ? "\(format) · \(count) sequence\(count == 1 ? "" : "s")" : "Could not be read; it will not be imported",
                             error: file.error, rows: rows)
        }
        phase = .ready
    }

    private static func kind(_ sameTopology: Bool) -> String { sameTopology ? "same DNA and topology" : "same DNA, different topology" }
    private static func topologyName(_ topology: Topology) -> String { topology == .unknown ? "Unknown" : topology.rawValue.capitalized }

    func topology(of id: ImportItemID) -> Topology { declaredTopologies[id] ?? itemsByID[id]?.topology ?? .unknown }

    /// Declares the topology of FASTA rows (others are ignored). Duplicate badges and Skip
    /// Duplicates follow: a match is exact only when DNA and the declared topology agree.
    func declare(_ topology: Topology, for ids: [ImportItemID]) {
        var affected = Set<ImportItemID>()
        for id in ids where declarable.contains(id) {
            let declared: Topology? = topology == itemsByID[id]?.topology ? nil : topology
            guard declaredTopologies[id] != declared else { continue }
            declaredTopologies[id] = declared
            affected.insert(id)
            if let item = itemsByID[id] { for other in item.batchDuplicates { affected.insert(other.item) } }
        }
        for id in affected { refreshTopology(id) }
    }

    private func refreshTopology(_ id: ImportItemID) {
        guard let position = rowPositions[id], let item = itemsByID[id] else { return }
        let old = groups[position.group].rows[position.row], topology = topology(of: id)
        let badges = zip(old.badges, old.sources).map { badge, source -> Badge in
            let same: Bool
            switch source { case .library(let other): same = other == topology; case .batch(let other): same = self.topology(of: other) == topology }
            return Badge(text: badge.text, kind: Self.kind(same), exact: same)
        }
        groups[position.group].rows[position.row] = Row(
            id: old.id, name: old.name, filename: old.filename, format: old.format, length: old.length,
            topology: Self.topologyName(topology), circular: topology == .circular, declarable: old.declarable, topologyValue: topology,
            features: old.features, warnings: old.warnings, duplicateCount: old.duplicateCount, badges: badges, sources: old.sources)
        // Exact: the same topology as a library or Trash record, or as an earlier sequence in this batch.
        let exact = item.duplicates.contains { $0.record.topology == topology }
            || item.batchDuplicates.contains { $0.item < id && self.topology(of: $0.item) == topology }
        if exact { exactDuplicates.insert(id) } else { exactDuplicates.remove(id) }
    }

    var summary: String {
        guard let preview else { return "Reading \(urls.count) file\(urls.count == 1 ? "" : "s")…" }
        var parts = ["\(urls.count) file\(urls.count == 1 ? "" : "s")", "\(itemCount.formatted()) sequence\(itemCount == 1 ? "" : "s")"]
        let duplicates = preview.items.filter { !$0.duplicates.isEmpty || !$0.batchDuplicates.isEmpty }.count
        if duplicates > 0 { parts.append("\(duplicates) with duplicates") }
        let failed = preview.failedFiles.count
        if failed > 0 { parts.append("\(failed) file\(failed == 1 ? "" : "s") could not be read") }
        return parts.joined(separator: " · ")
    }

    /// Extensions registered for SeqDeck documents, plus plain text for FASTA saved as .txt.
    static let panelTypes: [UTType] = {
        let extensions = ["gb", "gbk", "gbf", "gbff", "genbank", "ape", "fasta", "fa", "fas", "fna", "ffn", "fsa", "mfa", "seq", "dna"]
        var types = extensions.compactMap { UTType(filenameExtension: $0) } + [.plainText]
        if let snapGene = UTType("com.gslbiotech.dna") { types.append(snapGene) }
        return types
    }()
}

struct PendingImport {
    let urls: [URL]
    let destination: String?
    var scratch = false
}

extension AppModel {
    /// Finder opens wait for both model-owned and native sheets to finish.
    var importPresentationBlocked: Bool {
        annotationEditor != nil || orfAnnotation != nil || moveRequest != nil || bulkRename != nil || pasteSequence != nil || scratchDetails != nil || duplicateRequest != nil
            || dnaReview != nil || topologyChange != nil || featurePaste != nil
            || recordHistory != nil || libraryAnnotation != nil || goToVisible || quickOpenVisible
            || libraryExport != nil || backupVerification != nil || imageExportProgress != nil || bundleExchangePresented
            || nativeWindow?.attachedSheet != nil
    }
    var canReviewImport: Bool { canMutate && importReviewPending == nil && !importPresentationBlocked }
    /// No exchange session or pending publication may outlive a replaced library.
    func resetExchangeState() {
        importReviewPending?.task?.cancel(); importReviewPending = nil; importReview = nil; pendingImports = []
        libraryExport?.task?.cancel(); libraryExport = nil
        imageExportTask?.cancel(); imageExportTask = nil; imageExportToken = nil; imageExportRecordID = nil; imageExportProgress = nil
        imageExportOptions = ImageExportOptions(); richTextToken = nil
        backupVerification = nil; resetBundleExchange()
        moveRequest = nil; quickOpenVisible = false; quickLookID = nil; goToVisible = false
        gelLadderIDs = [GelSession.defaultLadder]
        clearImageExport()
        clearComparisons()
    }

    func presentImportReview(_ review: ImportReview) {
        guard canMutate, importReviewPending === review, importReview == nil, !importPresentationBlocked else { return }
        importReview = review
    }

    /// Routes UI imports through the review. Harnesses call `importURLs(_:destination:)`
    /// directly and never see the sheet. Files offered while another import is being
    /// reviewed wait and are reviewed afterwards.
    func reviewImport(_ urls: [URL], destination: String?, scratch: Bool = false) {
        guard !urls.isEmpty else { return }
        guard canReviewImport, let repository else { pendingImports.append(PendingImport(urls: urls, destination: destination, scratch: scratch)); return }
        // Open the bundle preview for `.seqdeck` files (BundleExchange.swift).
        guard let urls = routeBundles(urls, destination: destination, scratch: scratch) else { return }
        let review = ImportReview(urls: urls, destination: destination, destinationName: folderDisplayPath(destination), scratch: scratch)
        importReviewPending = review
        review.task = Task { [weak self] in
            let reveal = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let self, self.importReviewPending === review else { return }
                self.presentImportReview(review)
            }
            defer { reveal.cancel() }
            do {
                let step = max(1, urls.count / 100)
                let preview = try await repository.previewImport(urls: urls) { done, total in
                    guard done == total || done % step == 0 else { return }
                    Task { @MainActor in review.progressed(done, total) }
                }
                reveal.cancel()
                await self?.previewed(review, preview)
            } catch is CancellationError {
                self?.endImportReview(review)
            } catch {
                guard let self, self.importReviewPending === review else { return }
                review.phase = .failed(error.localizedDescription)
                self.presentImportReview(review)
            }
        }
    }

    private func previewed(_ review: ImportReview, _ preview: ImportPreview) async {
        guard !Task.isCancelled, importReviewPending === review else { return }
        review.load(preview) { folderDisplayPath($0) }
        if !preview.needsReview && canMutate && !importPresentationBlocked { await commitImportReview(review); return }
        // One unreadable file has nothing to review; say why, as a direct import would.
        if preview.files.count == 1, let failure = preview.files[0].error {
            endImportReview(review)
            error = failure
            return
        }
        presentImportReview(review)
    }

    /// Imports the checked items atomically into the review's folder.
    func commitImportReview(_ review: ImportReview) async {
        guard importReviewPending === review, let preview = review.preview, let repository, canMutate, !review.included.isEmpty else { return }
        review.phase = .importing
        review.failure = nil
        busy = true
        defer { busy = false }
        let skipped = review.itemCount - review.included.count, failed = preview.failedFiles.count
        do {
            let ids = try await repository.importSequences(preview, folderID: review.scratch ? nil : review.destination,
                                                           skipping: preview.skipping(including: review.included),
                                                           declaredTopologies: review.declaredTopologies, scratch: review.scratch)
            var text = "Imported \(ids.count) sequence\(ids.count == 1 ? "" : "s")" + (review.scratch ? " into the Scratchpad" : "")
            if skipped > 0 { text += " · skipped \(skipped)" }
            if failed > 0 { text += " · \(failed) file\(failed == 1 ? "" : "s") could not be read" }
            message = text
            endImportReview(review, flush: false, cancel: false)
            library.didCommit(from: self, ids: Set(ids))
            await refresh()
            selection = Set(ids).intersection(Set(records.map(\.id)))
            if let first = ids.first { await open(first, duringOperation: true) }
        } catch {
            if importReview === review {
                review.failure = "Nothing was imported. \(error.localizedDescription)"
                review.phase = .ready
            } else {
                endImportReview(review, flush: false)
                self.error = error.localizedDescription
            }
        }
    }

    /// Cancels reading, closes the sheet and reviews any files that arrived meanwhile.
    func endImportReview(_ review: ImportReview, flush: Bool = true, cancel: Bool = true) {
        if cancel { review.task?.cancel() }
        review.task = nil
        if importReviewPending === review { importReviewPending = nil }
        if importReview === review { importReview = nil }
        if flush { flushPendingOpens() }
    }
}

/// The import review: one row per sequence with its file, format, size, notes and duplicates.
struct ImportReviewSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var review: ImportReview
    private let formatWidth = 78.0, lengthWidth = 96.0, topologyWidth = 100.0, featuresWidth = 64.0

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer.padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(minWidth: 720, idealWidth: 860, maxWidth: .infinity, minHeight: 380, idealHeight: 540, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "square.and.arrow.down.on.square").font(.system(size: 26)).foregroundStyle(.teal)
            VStack(alignment: .leading, spacing: 3) {
                Text("Import Sequences").font(.headline)
                Text(review.summary).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 16)
            Label(review.scratch ? "Scratchpad" : review.destinationName, systemImage: review.scratch ? "scribble.variable" : "folder")
                .font(.callout).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 280, alignment: .trailing)
                .help("Sequences are imported into \(review.scratch ? "the Scratchpad" : review.destinationName).")
        }
    }

    @ViewBuilder private var content: some View {
        switch review.phase {
        case .reading(let done, let total):
            VStack(spacing: 10) {
                ProgressView(value: Double(done), total: Double(max(total, 1))).frame(width: 320)
                Text("Reading \(done.formatted()) of \(total.formatted()) file\(total == 1 ? "" : "s")…").foregroundStyle(.secondary)
                Text("Nothing is stored until you choose Import.").font(.caption).foregroundStyle(.tertiary)
            }
        case .failed(let message):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.orange)
                Text("SeqDeck could not check these files.").font(.headline)
                Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled).frame(maxWidth: 480)
            }
        case .ready, .importing:
            VStack(spacing: 0) {
                // Rows end before a legacy (always shown) scroller; keep the column titles over them.
                columnHeader.padding(.leading, 18).padding(.trailing, 18 + Self.scrollerInset).padding(.vertical, 6)
                Divider()
                List {
                    ForEach(review.groups) { group in
                        Section { rows(group) } header: { fileHeader(group) }
                    }
                }
                .listStyle(.inset)
                .disabled(review.phase == .importing)
            }
        }
    }

    private static var scrollerInset: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    private var columnHeader: some View {
        HStack(spacing: 10) {
            Toggle("Include all", isOn: Binding(get: { !review.included.isEmpty && review.included.count == review.itemCount },
                                                set: { all in review.included = all ? Set(review.groups.flatMap { $0.rows.map(\.id) }) : [] }))
                .toggleStyle(.checkbox).labelsHidden().help("Include or exclude every sequence")
                .disabled(review.itemCount == 0 || review.phase == .importing)
            Text("Sequence").frame(maxWidth: .infinity, alignment: .leading)
            Text("Format").frame(width: formatWidth, alignment: .leading)
            Text("Length").frame(width: lengthWidth, alignment: .trailing)
            topologyHeader.frame(width: topologyWidth, alignment: .leading)
            Text("Features").frame(width: featuresWidth, alignment: .trailing)
        }.font(.caption.weight(.medium)).foregroundStyle(.secondary)
    }

    private func fileHeader(_ group: ImportReview.FileGroup) -> some View {
        HStack(spacing: 6) {
            Image(systemName: group.error == nil ? "doc" : "exclamationmark.triangle.fill")
                .foregroundStyle(group.error == nil ? Color.secondary : Color.orange)
            Text(group.filename).lineLimit(1).truncationMode(.middle).help(group.filename)
            Text(group.detail).foregroundStyle(.secondary)
        }.font(.caption)
    }

    @ViewBuilder private func rows(_ group: ImportReview.FileGroup) -> some View {
        if let error = group.error {
            Text(error).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true).padding(.vertical, 2)
        }
        ForEach(group.rows) { row in rowView(row) }
    }

    private func rowView(_ row: ImportReview.Row) -> some View {
        let on = review.included.contains(row.id)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Toggle("Include \(row.name)", isOn: Binding(get: { review.included.contains(row.id) }, set: { include(row.id, $0) }))
                .toggleStyle(.checkbox).labelsHidden()
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: row.circular ? "circle.dashed" : "line.3.horizontal").foregroundStyle(.teal)
                    Text(row.name).lineLimit(1).truncationMode(.middle).foregroundStyle(on ? .primary : .secondary).help(row.name)
                }
                if !row.badges.isEmpty { badges(row) }
                if !row.warnings.isEmpty { notes(row) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(row.format).frame(width: formatWidth, alignment: .leading).foregroundStyle(.secondary)
            Text(row.length).monospacedDigit().frame(width: lengthWidth, alignment: .trailing).foregroundStyle(.secondary)
            topologyCell(row).frame(width: topologyWidth, alignment: .leading)
            Text(row.features).monospacedDigit().frame(width: featuresWidth, alignment: .trailing).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .contextMenu {
            Button(on ? "Exclude" : "Include") { include(row.id, !on) }
            Button("Include Only This Sequence") { review.included = [row.id] }
            if !row.warnings.isEmpty {
                Button(review.expanded.contains(row.id) ? "Hide Import Notes" : "Show Import Notes") { toggleNotes(row.id) }
            }
            Divider()
            Button("Copy Name") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(row.name, forType: .string) }
        }
    }

    /// FASTA rows take a declared topology; other formats show the file's own.
    @ViewBuilder private func topologyCell(_ row: ImportReview.Row) -> some View {
        if row.declarable {
            Picker("Topology of \(row.name)", selection: Binding(get: { row.topologyValue }, set: { review.declare($0, for: [row.id]) })) {
                ForEach(Self.topologies, id: \.self) { Text(ImportReviewSheet.name($0)).tag($0) }
            }
            .pickerStyle(.menu).labelsHidden().controlSize(.small).fixedSize()
            .help("FASTA does not establish topology. Choose Linear or Circular only if you know it; otherwise it is stored as Unknown.")
        } else {
            Text(row.topology).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var topologyHeader: some View {
        if review.declarable.isEmpty || review.phase != .ready {
            Text("Topology")
        } else {
            Menu("Topology") {
                Section("Declare for Every FASTA Sequence") {
                    ForEach(Self.topologies, id: \.self) { topology in
                        Button(ImportReviewSheet.name(topology)) { review.declare(topology, for: Array(review.declarable)) }
                    }
                }
            }
            .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
            .help("Declare one topology for all FASTA sequences in this import")
        }
    }

    private static let topologies: [Topology] = [.unknown, .linear, .circular]
    private static func name(_ topology: Topology) -> String { topology == .unknown ? "Unknown" : topology.rawValue.capitalized }

    /// Exact matches are orange; same DNA with another topology is neutral. When the row is
    /// narrow the match kind (also in the help) gives way, so the matched record stays readable.
    private func badges(_ row: ImportReview.Row) -> some View {
        let first = row.badges[0], rest = row.duplicateCount - 1
        let badge = Label(first.text, systemImage: first.exact ? "doc.on.doc.fill" : "doc.on.doc")
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 7).padding(.vertical, 1)
            .foregroundStyle(first.exact ? Color.orange : Color.secondary)
            .background((first.exact ? Color.orange : Color.secondary).opacity(0.13), in: Capsule())
        let more = Text("+\(rest) more").foregroundStyle(.secondary)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { badge; Text(first.kind).foregroundStyle(.secondary).lineLimit(1); if rest > 0 { more } }
            HStack(spacing: 6) { badge; if rest > 0 { more } }
        }
        .font(.caption)
        .help(row.duplicateHelp)
    }

    /// SnapGene content that was not imported is information, not an error.
    private func notes(_ row: ImportReview.Row) -> some View {
        let open = review.expanded.contains(row.id)
        return VStack(alignment: .leading, spacing: 3) {
            Button { toggleNotes(row.id) } label: {
                Label("\(row.warnings.count) import note\(row.warnings.count == 1 ? "" : "s")", systemImage: open ? "chevron.down" : "info.circle")
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help(row.warnings.joined(separator: "\n"))
            if open {
                ForEach(Array(row.warnings.enumerated()), id: \.offset) { _, warning in
                    Text(warning).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }.padding(.leading, 18)
            }
        }.font(.caption)
    }

    private var footer: some View {
        let count = review.included.count
        let skippable = review.exactDuplicates.intersection(review.included).count
        return VStack(alignment: .leading, spacing: 8) {
            if let failure = review.failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Toggle("Import into Scratchpad", isOn: $review.scratch)
                    .toggleStyle(.checkbox).disabled(review.phase == .importing)
                    .help("Scratchpad sequences are real, versioned records outside every folder. All Sequences and search leave them out, and Discard Scratchpad moves them all to Trash.")
                if !review.exactDuplicates.isEmpty {
                    Button("Skip Duplicates\(skippable > 0 ? " (\(skippable))" : "")") { review.included.subtract(review.exactDuplicates) }
                        .disabled(skippable == 0 || review.phase != .ready)
                        .help("Unchecks sequences whose DNA and topology exactly match a library record, a record in Trash, or an earlier sequence in this import. Rotations and reverse complements are not detected.")
                }
                if review.phase == .importing { ProgressView().controlSize(.small); Text("Importing…").foregroundStyle(.secondary) }
                Spacer()
                if review.phase == .ready || review.phase == .importing {
                    Text("\(count.formatted()) of \(review.itemCount.formatted()) selected").foregroundStyle(.secondary).monospacedDigit()
                }
                Button("Cancel") { model.endImportReview(review) }
                    .keyboardShortcut(.cancelAction).disabled(review.phase == .importing)
                Button(count == 0 ? "Import" : "Import \(count.formatted()) Sequence\(count == 1 ? "" : "s")") {
                    Task { await model.commitImportReview(review) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(review.phase != .ready || count == 0 || !model.canMutate)
            }
        }
    }

    private func include(_ id: ImportItemID, _ on: Bool) {
        if on { review.included.insert(id) } else { review.included.remove(id) }
    }
    private func toggleNotes(_ id: ImportItemID) {
        if review.expanded.contains(id) { review.expanded.remove(id) } else { review.expanded.insert(id) }
    }
}
