import AppKit
import SwiftUI
import SeqDeckCore

/// One temporary query in a comparison session, with its own alignment status.
struct ComparisonQuery: Identifiable {
    enum State: Equatable { case queued, aligning, done, failed(String), cancelled }
    let input: ComparisonInput
    var state = State.queued
    var result: SequenceComparison?
    /// Protein consequences against the reference's current annotations.
    var translation: AlignmentTranslation?
    /// Rejects late work after a retry, rerun or removal.
    var token = UUID()
    var id: String { input.id }
    var active: Bool { state == .queued || state == .aligning }
    var statusText: String {
        switch state {
        case .queued: return "Queued"
        case .aligning: return "Aligning…"
        case .done: return result?.placed == true ? "Placed" : "Not placed"
        case .failed(let reason): return "Failed: " + reason
        case .cancelled: return "Cancelled"
        }
    }
}

enum ComparisonMode: String, CaseIterable { case pairwise = "Pairwise", multiple = "Multiple" }

/// One owner per immutable reference/tab. No state depends on view lifecycle callbacks.
@MainActor final class ComparisonSession: ObservableObject {
    /// The reference snapshot; annotation-only changes rebind it (same DNA and topology).
    @Published private(set) var reference: DNARecord
    @Published var intent: ComparisonIntent = .partial {
        didSet { if oldValue != intent && !queries.isEmpty { rerun() } }
    }
    @Published private(set) var queries: [ComparisonQuery] = []
    /// Completed comparisons in query order.
    @Published private(set) var results: [SequenceComparison] = []
    @Published private(set) var loading = 0
    @Published private(set) var status = "Add FASTA or GenBank sequencing results, library records or pasted DNA. Queries stay outside the repository."
    /// Problems adding queries (invalid paste, limits, unreadable files).
    @Published var problem: String?
    @Published var selectedID: String?
    @Published var differenceIndex = -1
    @Published var focusColumn = 0
    @Published var navigationToken = 0
    @Published var selection: Range<Int>?
    /// Increments when the reference annotations (and so the translations) change.
    @Published private(set) var annotationVersion = 0
    // Multiple alignment
    @Published var mode = ComparisonMode.pairwise { didSet { if mode == .multiple { updateAlignment() } } }
    @Published private(set) var alignment: MultipleAlignment?
    @Published private(set) var aligningRows = false
    @Published var msaSelection: Range<Int>?
    /// Multiple-alignment columns to reveal on the next navigation token.
    @Published var msaTarget: Range<Int>?
    // Differences and translation display
    @Published var codingOnly = false
    @Published var translationsVisible = true
    /// Multiple view: bases agreeing with the reference are drawn as dots.
    @Published var dots = false
    /// Selects reference coordinates in the record's own views (set by AppModel).
    var onReferenceSelection: ((SequenceRegion, Bool) -> Void)?
    /// Library access for "Add from Library…" and record drops (set by AppModel).
    var repository: Repository?
    // Accept changes
    /// The aggregated Changes list and the user's accept and reject decisions (session only).
    let changes = ComparisonChanges()
    /// The side panel shows the Changes list instead of the selected query's differences.
    @Published var showsChanges = false { didSet { if showsChanges != oldValue { changes.update() } } }
    /// The record's newer version when its DNA or topology no longer matches `reference`. Results then
    /// describe the earlier snapshot until the comparison is re-run against it.
    @Published private(set) var changedReference: DNARecord?

    private var tasks: [String: Task<Void, Never>] = [:]
    private var loaders: [UUID: Task<Void, Never>] = [:]
    private var alignmentTask: Task<Void, Never>?
    private var alignmentKey: [UUID] = []
    private var translationTask: Task<Void, Never>?
    private var translationGeneration = UUID()
    private let concurrency = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))

    var inputs: [ComparisonInput] { queries.map(\.input) }
    var running: Bool { loading > 0 || aligningRows || queries.contains(where: \.active) }
    var selected: SequenceComparison? { results.first { $0.id == selectedID } }
    var selectedTranslation: AlignmentTranslation? { queries.first { $0.id == selectedID }?.translation }
    var placedResults: [SequenceComparison] { results.filter(\.placed) }
    /// The workspace shows the Multiple view (or its merge progress) rather than one pairwise result.
    var showsMultipleAlignment: Bool { mode == .multiple && placedResults.count >= 2 }
    var hasCDS: Bool { reference.features.contains { $0.type == "CDS" } }
    func translation(for id: String) -> AlignmentTranslation? { queries.first { $0.id == id }?.translation }

    init(reference: DNARecord) { self.reference = reference; changes.session = self }

    // MARK: Adding and replacing queries
    func cancel() {
        alignmentTask?.cancel(); alignmentTask = nil; alignmentKey = []
        if aligningRows { mode = .pairwise }
        aligningRows = false
        translationTask?.cancel(); translationTask = nil; translationGeneration = UUID()
        for task in tasks.values { task.cancel() }; tasks = [:]
        for task in loaders.values { task.cancel() }; loaders = [:]; loading = 0
        for index in queries.indices where queries[index].active { queries[index].state = .cancelled; queries[index].token = UUID() }
        status = "Cancelled. Completed results remain temporary."
        changes.cancelWork()
    }
    func chooseFiles() {
        let panel = NSOpenPanel(); panel.title = "Add Queries · FASTA or GenBank"
        panel.message = "Compare independently against \(reference.summary.name). No records will be imported."
        panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        add(urls: panel.urls)
    }
    /// Replaces every query with the files' sequences.
    func load(urls: [URL]) { enqueue(replacing: true) { try ComparisonInput.load(urls: urls) } }
    /// Replaces every query.
    func compare(inputs: [ComparisonInput]) { enqueue(replacing: true) { inputs } }
    func add(urls: [URL]) { enqueue(replacing: false) { try ComparisonInput.load(urls: urls) } }
    func add(inputs: [ComparisonInput]) { enqueue(replacing: false) { inputs } }
    /// Library records by ID; the reference itself is never a query.
    func add(recordIDs: [String]) {
        var seen = Set<String>()
        let ids = recordIDs.filter { $0 != reference.id && seen.insert($0).inserted }
        if ids.count < recordIDs.count && recordIDs.contains(reference.id) { problem = "The reference itself cannot be added as a query." }
        guard !ids.isEmpty else { return }
        guard let repository else { problem = "The library is not open."; return }
        enqueue(replacing: false) {
            var inputs = [ComparisonInput]()
            for id in ids {
                try Task.checkCancellation()
                inputs.append(ComparisonInput(record: try await repository.record(id: id)))
            }
            return inputs
        }
    }
    /// Pasted or dropped text; failures are reported, never stripped.
    @discardableResult func add(pasted text: String, name: String) -> String? {
        do {
            let inputs = try ComparisonInput.pasted(text, name: name)
            if let reason = limitProblem(adding: inputs.count) { return reason }
            add(inputs: inputs); return nil
        } catch { return error.localizedDescription }
    }
    private func limitProblem(adding count: Int) -> String? {
        queries.count + count > ComparisonInput.maximumQueries
            ? "A session compares at most \(ComparisonInput.maximumQueries) queries; \(queries.count) are already listed. Remove some first." : nil
    }
    private func enqueue(replacing: Bool, _ load: @escaping @Sendable () async throws -> [ComparisonInput]) {
        problem = nil
        if replacing { cancel(); queries = []; publishResults(); resetNavigation(); selectedID = nil }
        let key = UUID(); loading += 1
        status = "Loading queries…"
        loaders[key] = Task { [weak self] in
            let outcome: Result<[ComparisonInput], Error>
            let work = Task.detached(priority: .userInitiated) { try await load() }
            do { outcome = .success(try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }) }
            catch { outcome = .failure(error) }
            guard let self, self.loaders.removeValue(forKey: key) != nil else { return }
            self.loading -= 1
            switch outcome {
            case .success(let inputs): self.append(inputs)
            case .failure(let error):
                if !(error is CancellationError) { self.problem = error.localizedDescription }
                self.pump()
            }
        }
    }
    private func append(_ inputs: [ComparisonInput]) {
        let existing = Set(queries.map(\.id))
        let fresh = inputs.filter { !existing.contains($0.id) && $0.id != reference.id }
        if fresh.count < inputs.count { problem = "Skipped \(inputs.count - fresh.count) already listed or reference sequence\(inputs.count - fresh.count == 1 ? "" : "s")." }
        if let reason = limitProblem(adding: fresh.count) { problem = reason; pump(); return }
        queries += fresh.map { ComparisonQuery(input: $0) }
        pump()
    }

    // MARK: Per-query control
    func remove(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        queries.removeAll { $0.id == id }
        if selectedID == id { selectedID = nil; resetNavigation() }
        publishResults(); pump()
    }
    func removeAll() {
        cancel(); queries = []; selectedID = nil; resetNavigation(); publishResults()
        status = "No queries. Add files, library records or pasted DNA."
    }
    func retry(_ id: String) {
        guard let index = queries.firstIndex(where: { $0.id == id }) else { return }
        tasks.removeValue(forKey: id)?.cancel()
        queries[index].state = .queued; queries[index].result = nil; queries[index].translation = nil; queries[index].token = UUID()
        publishResults(); pump()
    }
    /// Reruns every query (Compare Again and intent changes), against the record's current version when it changed.
    func rerun() {
        if let changedReference { adopt(changedReference); return }
        for task in tasks.values { task.cancel() }; tasks = [:]
        for index in queries.indices {
            queries[index].state = .queued; queries[index].result = nil; queries[index].translation = nil; queries[index].token = UUID()
        }
        resetNavigation(); publishResults(); pump()
    }
    private func resetNavigation() {
        selection = nil; differenceIndex = -1; focusColumn = 0; msaSelection = nil; msaTarget = nil; navigationToken += 1
    }

    // MARK: Alignment queue
    private func pump() {
        while tasks.count < concurrency, let index = queries.firstIndex(where: { $0.state == .queued }) { start(index) }
        updateStatus()
        changes.update()
    }
    private func start(_ index: Int) {
        let token = UUID(), input = queries[index].input, id = input.id
        queries[index].state = .aligning; queries[index].token = token
        let reference = ComparisonInput(record: reference), intent = intent, features = self.reference.features, version = annotationVersion
        tasks[id] = Task.detached(priority: .userInitiated) { [weak self] in
            let outcome: Result<(SequenceComparison, AlignmentTranslation?), Error>
            do {
                let result = try ComparisonEngine.compare(reference: reference, query: input, intent: intent)
                try Task.checkCancellation()
                let translation = result.placed ? try AlignmentConsequences.analyze(result, features: features) : nil
                outcome = .success((result, translation))
            } catch is CancellationError { return }
            catch { outcome = .failure(error) }
            await self?.complete(id: id, token: token, version: version, outcome: outcome)
        }
    }
    private func complete(id: String, token: UUID, version: Int, outcome: Result<(SequenceComparison, AlignmentTranslation?), Error>) {
        guard let index = queries.firstIndex(where: { $0.id == id }), queries[index].token == token else { return }
        tasks[id] = nil
        switch outcome {
        case .success(let (result, translation)):
            if result.reference.id == reference.id && result.reference.sha256 == reference.sha256 {
                queries[index].state = .done; queries[index].result = result
                queries[index].translation = version == annotationVersion ? translation : nil
                if version != annotationVersion { retranslate() }
            } else { queries[index].state = .failed("The reference changed during alignment.") }
        case .failure(let error): queries[index].state = .failed(error.localizedDescription)
        }
        publishResults(); pump()
    }
    private func publishResults() {
        results = queries.compactMap(\.result)
        if let selectedID, !queries.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
        if selectedID == nil, let first = results.first { select(first.id) }
        updateAlignment()
        changes.update()
    }
    private func updateStatus() {
        guard loading == 0 else { status = "Loading queries…"; return }
        let done = queries.filter { $0.state == .done }.count, failed = queries.filter { if case .failed = $0.state { return true }; return false }.count
        if queries.contains(where: \.active) { status = "Compared \(done) of \(queries.count) queries"; return }
        if queries.isEmpty { status = "No queries. Add files, library records or pasted DNA."; return }
        var parts = ["\(results.count) independent comparison\(results.count == 1 ? "" : "s")"]
        let unplaced = results.filter { !$0.placed }.count
        if unplaced > 0 { parts.append("\(unplaced) not placed") }
        if failed > 0 { parts.append("\(failed) failed") }
        let cancelled = queries.filter { $0.state == .cancelled }.count
        if cancelled > 0 { parts.append("\(cancelled) cancelled") }
        status = parts.joined(separator: " · ") + " · temporary session"
    }

    // MARK: Multiple alignment
    private func updateAlignment() {
        let placed = placedResults, key = placed.map(\.analysisID)
        guard placed.count >= 2 else { alignmentTask?.cancel(); alignment = nil; alignmentKey = []; aligningRows = false; msaSelection = nil; return }
        guard mode == .multiple, key != alignmentKey else { return }
        alignmentKey = key; alignmentTask?.cancel(); alignment = nil; msaSelection = nil; aligningRows = true
        alignmentTask = Task { [weak self] in
            // Coalesce results that arrive together; a newer set cancels this merge.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { try MultipleAlignment(merging: placed) }
            let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, self.alignmentKey == key else { return }
            self.aligningRows = false
            switch outcome {
            case .success(let merged): self.alignment = merged; self.msaSelection = nil
            case .failure(let error):
                if !(error is CancellationError) { self.problem = "Multiple alignment unavailable: " + error.localizedDescription; self.mode = .pairwise }
                self.alignmentKey = []
            }
        }
    }
    /// Row of a query in the current multiple alignment (0 is the reference).
    func alignmentRow(_ id: String) -> Int? { alignment?.rows.firstIndex { !$0.isReference && $0.id == id } }

    // MARK: Reference annotations
    /// Keeps results when only annotations changed. If DNA or topology differs, the session shows
    /// the earlier snapshot until the comparison runs again. Returns false only for a different record.
    func rebind(_ record: DNARecord) -> Bool {
        guard record.id == reference.id else { return false }
        guard record.sha256 == reference.sha256, record.topology == reference.topology,
              record.bases.utf8.count == reference.bases.utf8.count else { changedReference = record; return true }
        changedReference = nil
        let changed = record.features != reference.features
        reference = record
        if changed { annotationVersion += 1; retranslate(); changes.annotationsChanged() }
        return true
    }
    /// Compares the same queries, with their intents, against a newer version of the reference record
    /// (after accepting changes, or Re-run after the record changed). Change decisions are cleared.
    func adopt(_ record: DNARecord) {
        guard record.id == reference.id else { return }
        changedReference = nil
        reference = record; annotationVersion += 1
        changes.referenceReplaced()
        rerun()
        status = "Re-running \(queries.count) quer\(queries.count == 1 ? "y" : "ies") against the current version of \(record.summary.name)"
    }
    func rerunAgainstChangedReference() { if let changedReference { adopt(changedReference) } }
    /// Selects reference coordinates in the record's own views, unless the record's DNA has since changed.
    func selectReference(_ region: SequenceRegion, reveal: Bool) {
        guard changedReference == nil else { return }
        onReferenceSelection?(region, reveal)
    }
    private func retranslate() {
        let version = annotationVersion, features = reference.features, generation = UUID()
        translationGeneration = generation
        let pending = queries.compactMap { query in query.result.flatMap { $0.placed ? (query.id, query.token, $0) : nil } }
        for index in queries.indices { queries[index].translation = nil }
        translationTask?.cancel()
        translationTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                pending.compactMap { id, token, result in (try? AlignmentConsequences.analyze(result, features: features)).map { (id, token, $0) } }
            }
            let translated = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, version == self.annotationVersion, self.translationGeneration == generation else { return }
            for (id, token, translation) in translated {
                if let index = self.queries.firstIndex(where: { $0.id == id && $0.token == token }) { self.queries[index].translation = translation }
            }
        }
    }

    // MARK: Selection and navigation
    func select(_ id: String) {
        selectedID = id; selection = nil; differenceIndex = -1; focusColumn = 0; msaTarget = nil; navigationToken += 1
    }
    /// Differences of the selected query shown in the list (all, or coding only).
    var visibleDifferences: [Int] {
        guard let result = selected else { return [] }
        guard codingOnly else { return Array(result.differences.indices) }
        guard let translation = selectedTranslation else { return [] }
        let coding = Set(translation.consequences.map(\.differenceID))
        return result.differences.indices.filter { coding.contains(result.differences[$0].id) }
    }
    func step(_ delta: Int) {
        let visible = visibleDifferences
        guard !visible.isEmpty else { return }
        let position = visible.firstIndex(of: differenceIndex)
        let next = position.map { ($0 + delta + visible.count) % visible.count } ?? (delta > 0 ? 0 : visible.count - 1)
        navigate(visible[next])
    }
    func navigate(_ index: Int) {
        guard let result = selected, !result.differences.isEmpty else { return }
        differenceIndex = (index + result.differences.count) % result.differences.count
        let difference = result.differences[differenceIndex]
        focusColumn = difference.id; selection = difference.columns
        if let row = alignmentRow(result.id), let event = alignment?.rows[row].differences.first(where: { $0.id == difference.id }),
           let low = event.columns.min(), let high = event.columns.max() {
            msaTarget = low..<(high + 1); msaSelection = msaTarget
        }
        if let region = result.referenceRegion(columns: difference.columns) { selectReference(region, reveal: false) }
        navigationToken += 1
    }
    func focus(referencePosition: Int) {
        if let alignment, alignment.referenceColumns.indices.contains(referencePosition) {
            let column = alignment.referenceColumns[referencePosition]; msaTarget = column..<(column + 1)
        }
        guard let result = selected, let column = result.columns.firstIndex(where: { $0.referencePosition == referencePosition }) else { navigationToken += 1; return }
        focusColumn = column; navigationToken += 1
    }
    /// Pairwise column selection; also selects the reference bases in the record views.
    func selectColumns(_ range: Range<Int>?) {
        selection = range
        if let range, let region = selected?.referenceRegion(columns: range) { selectReference(region, reveal: false) }
    }
    /// Multiple-alignment column selection, optionally choosing the clicked query row.
    func selectAlignmentColumns(_ range: Range<Int>?, row: Int?, reveal: Bool = false) {
        msaSelection = range
        if let row, let alignment, alignment.rows.indices.contains(row), !alignment.rows[row].isReference, alignment.rows[row].id != selectedID {
            select(alignment.rows[row].id)
        }
        if let range, let region = alignment?.referenceRegion(columns: range) { selectReference(region, reveal: reveal) }
    }
    func copy(query: Bool, original: Bool = false) {
        guard let result = selected, let selection else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result.copiedBases(columns:selection,query:query,originalQueryOrientation:original),forType:.string)
    }
    /// Differences as TSV with protein effects; the selected query or every query.
    func copyDifferences(all: Bool) {
        let chosen = all ? queries : queries.filter { $0.id == selectedID }
        let items = chosen.compactMap { query in query.result.map { (comparison: $0, translation: query.translation) } }
        guard !items.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ComparisonReport.differencesTSV(items, codingOnly: codingOnly), forType: .string)
        status = "Copied differences as tab-separated text" + (codingOnly ? " (coding only)" : "")
    }
}

struct RecordInspectionState {
    var coordinates = SequenceSelectionState()
    var motif = MotifState()
    var navigationToken = 0
    var selectedSite: RestrictionSite?
    var selectedFragment: DigestFragment?
    var digestResult: DigestResult?
    var digestWorkspace = false
    var gelVisible = false
    /// Virtual gel sample lanes; session only.
    var gel = GelSession()
    var comparisonVisible = false
    /// Features hidden in this tab only (display; they remain listed and inspectable).
    var hiddenFeatures = Set<String>()
    /// Features explicitly shown even though their type is hidden.
    var shownFeatures = Set<String>()
    /// Linear Map horizontal magnification (1 = whole molecule fits).
    var linearZoom: Double = 1
    /// Most recent non-feature region, offered by the annotation editor.
    var lastRegion: SequenceRegion?
}

extension AppModel {
    func showComparison() {
        guard let reference = active, dnaDraft == nil else { return }
        pinActiveTab()
        if comparisons[reference.id] == nil {
            let session = ComparisonSession(reference: reference)
            let id = reference.id
            session.onReferenceSelection = { [weak self] region, reveal in self?.selectComparedReference(id, region: region, reveal: reveal) }
            session.changes.commit = { [weak self] staged, options, versionID in
                guard let self else { throw CancellationError() }
                return try await self.commitAcceptedChanges(staged, recordID: id, expectedCurrentVersionID: versionID, options: options)
            }
            comparisons[reference.id] = session
        }
        comparisons[reference.id]?.repository = repository
        comparisonVisible = true
    }
    func clearComparisons() {
        comparisons.values.forEach { $0.cancel() }; comparisons = [:]
    }
    /// Comparison columns select reference bases in the record's own views (the same tab).
    /// `reveal` returns to the sequence with the selection scrolled into view.
    func selectComparedReference(_ recordID: String, region: SequenceRegion, reveal: Bool) {
        guard activeID == recordID, let record = active, region.length == record.summary.length else { return }
        chooseSequence(SequenceSelection(region: region), reveal: reveal)
        if reveal { comparisonVisible = false; sequenceFocusRequest += 1 }
    }
    /// Annotation-only changes keep the comparison (same DNA and topology); a DNA change keeps it as a stale
    /// snapshot that offers Re-run. Returns whether the session was discarded.
    func rebindComparison(_ record: DNARecord) -> Bool {
        guard let session = comparisons[record.id] else { return false }
        if session.rebind(record) { return false }
        session.cancel(); comparisons[record.id] = nil
        return true
    }
}
