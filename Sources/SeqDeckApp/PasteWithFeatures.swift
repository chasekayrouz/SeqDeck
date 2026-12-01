import AppKit
import SwiftUI
import SeqDeckCore

// Edit ▸ Copy with Features writes the selected bases as
// plain text plus a private SeqDeck reference (record, version, region). Edit ▸ Paste with
// Features… previews `FeatureTransform.planPaste` off the main thread and commits ONE `paste`
// version through `Repository.commitPaste`, always from the version captured at copy time. A
// clipboard without a reference pastes plain bases through the Edit DNA commit (`dna_edit`).
// Nothing here writes SQL.

// MARK: - Clipboard

/// The private reference Copy with Features writes beside the plain bases.
struct FeatureCopyReference: Codable, Equatable, Sendable {
    static let pasteboardType = NSPasteboard.PasteboardType("com.chasekayrouz.seqdeck.copy-with-features")
    static let currentFormat = 1
    var format = FeatureCopyReference.currentFormat
    let recordID: String
    let versionID: String
    /// The record's name when copied (display only; IDs identify the source).
    let recordName: String
    /// Zero-based start and count in the copied version; the region may cross a circular origin.
    let start: Int
    let count: Int
    let length: Int
    let circular: Bool
    /// The copied top-strand bases, also written as the plain text.
    let bases: String

    var region: SequenceRegion? { SequenceRegion(start: start, count: count, length: length, circular: circular) }
}

enum FeatureClipboard {
    enum Contents: Equatable { case reference(FeatureCopyReference), text(String), empty }

    static func write(_ reference: FeatureCopyReference, to pasteboard: NSPasteboard) throws {
        let data = try JSONEncoder().encode(reference)
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, FeatureCopyReference.pasteboardType], owner: nil)
        pasteboard.setString(reference.bases, forType: .string)
        pasteboard.setData(data, forType: FeatureCopyReference.pasteboardType)
    }

    /// A reference counts only when it is well formed, of a known format, and its plain text
    /// (when present) is still exactly its bases; otherwise the text is pasted as plain bases.
    static func read(_ pasteboard: NSPasteboard) -> Contents {
        let text = pasteboard.string(forType: .string)
        if let data = pasteboard.data(forType: FeatureCopyReference.pasteboardType),
           let reference = try? JSONDecoder().decode(FeatureCopyReference.self, from: data),
           reference.format == FeatureCopyReference.currentFormat, reference.region != nil,
           reference.bases.utf8.count == reference.count, text == nil || text == reference.bases {
            return .reference(reference)
        }
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .text(text) }
        return .empty
    }
}

// MARK: - Planning (pure; runs off the main thread)

enum FeaturePastePlacement: Hashable, Sendable { case replaceSelection, insert }

/// The user's choices in the preview sheet. Every change replans.
struct FeaturePasteChoices: Equatable, Sendable {
    var placement: FeaturePastePlacement
    /// The insertion bond (`0...n`), shown one-based as "after base `bond`".
    var bond: Int
    var options = PasteOptions()
    /// Extend choices; only those the plan offers apply.
    var extensions = Set<FeatureExtension>()
    /// Blocked target features the user removes; only currently blocked ones apply.
    var removals = Set<String>()
}

/// Immutable inputs loaded once per sheet.
struct FeaturePasteInputs: Sendable {
    let target: RecordVersionContent
    let selection: SequenceRegion?
    /// The copied region of a library version; nil for plain bases.
    let source: PasteSource?
    /// Cleaned IUPAC bases when `source` is nil.
    let bases: String
}

/// One computed preview, made by the functions the repository runs at commit.
struct FeaturePastePreview: Sendable {
    let choices: FeaturePasteChoices
    let target: PasteTarget
    /// The target's own transform with the applied removals; its script is what commits.
    let edit: EditPlan
    let carried: [CarriedFeature]
    let notCarried: [UncarriedFeature]
    /// Target features this paste blocks (before any removal), in feature order.
    let blocked: [FeatureOutcome]
    /// Features abutting an insertion that may be extended.
    let insertionChoices: [InsertionChoice]
    /// The commit's options: Extend choices that applied and removals of blocked features.
    let applied: EditOptions
    let fragmentLength: Int
    /// The first pasted base's position in the result.
    let landing: Int
    let isNoOp: Bool

    var unremovedBlocked: [FeatureOutcome] { edit.blocked }
    var canCommit: Bool { edit.canCommit && !isNoOp }
    /// Partly overlapping features that the clipped option carries, or would carry.
    var clippedCount: Int {
        choices.options.includeClipped ? carried.filter(\.clipped).count : notCarried.filter { $0.reason == .partlyOutside }.count
    }
    var sourceFeatureCount: Int {
        choices.options.includeSourceFeatures ? carried.filter { $0.feature.type == "source" }.count : notCarried.filter { $0.reason == .sourceFeature }.count
    }
    /// The pasted bases in the result, selected after the commit.
    var pastedRegion: SequenceRegion? {
        SequenceRegion(start: landing, count: fragmentLength, length: edit.lengthAfter, circular: edit.topology == .circular)
    }
}

enum FeaturePastePlanner {
    static func target(_ inputs: FeaturePasteInputs, _ choices: FeaturePasteChoices) throws -> PasteTarget {
        let n = inputs.target.bases.utf8.count
        switch choices.placement {
        case .replaceSelection:
            guard let selection = inputs.selection else { throw SeqDeckError.message("Select the bases to replace before pasting.") }
            return .replacement(selection)
        case .insert:
            guard (0...n).contains(choices.bond) else { throw SeqDeckError.message("Enter a base from 0 to \(n.formatted()); 0 inserts before base 1.") }
            return .insertion(bond: choices.bond)
        }
    }

    /// Plans as the commit will: first without removals (which features the paste blocks, as
    /// the repository checks), then, when the user removes blocked features, with those removals
    /// and the same carried-feature IDs, so the preview's IDs are the committed ones.
    static func preview(_ inputs: FeaturePasteInputs, choices: FeaturePasteChoices) throws -> FeaturePastePreview {
        let target = try target(inputs, choices)
        let extensions = EditOptions(extensions: choices.extensions)
        let review: EditPlan, final: EditPlan, carried: [CarriedFeature], notCarried: [UncarriedFeature], fragment: Int, noOp: Bool
        if let source = inputs.source {
            var ids = [String]()
            let first = try FeatureTransform.planPaste(from: source, into: inputs.target, at: target, options: choices.options, edit: extensions,
                                                       newID: { let id = UUID().uuidString; ids.append(id); return id })
            let removals = choices.removals.intersection(first.edit.blocked.map(\.id))
            var plan = first
            if !removals.isEmpty {
                var supplied = ids.makeIterator()
                plan = try FeatureTransform.planPaste(from: source, into: inputs.target, at: target, options: choices.options,
                                                      edit: EditOptions(extensions: choices.extensions, removedFeatureIDs: removals),
                                                      newID: { supplied.next() ?? UUID().uuidString })
            }
            review = first.edit; final = plan.edit; carried = plan.carried; notCarried = plan.notCarried
            fragment = plan.fragment.utf8.count; noOp = plan.isNoOp
        } else {
            var bytes = Array(inputs.bases.utf8)
            if choices.options.reverseComplement { bytes = DNAAlphabet.reverseComplement(bytes) }
            let text = String(decoding: bytes, as: UTF8.self), n = inputs.target.bases.utf8.count
            let script: EditScript
            switch target {
            case .insertion(let bond): script = try .insertion(text, at: bond, length: n)
            case .replacement(let region): script = try .replacement(of: region, with: text, topology: inputs.target.topology)
            }
            let operation = DNAOperation.edit(script)
            review = try operation.plan(on: inputs.target, options: extensions)
            let removals = choices.removals.intersection(review.blocked.map(\.id))
            final = removals.isEmpty ? review : try operation.plan(on: inputs.target, options: EditOptions(extensions: choices.extensions, removedFeatureIDs: removals))
            carried = []; notCarried = []; fragment = bytes.count; noOp = final.isNoOp
        }
        var landing = 0
        if case let .replace(start, _, _)? = final.script.steps.first { landing = start }
        return FeaturePastePreview(choices: choices, target: target, edit: final, carried: carried, notCarried: notCarried,
                                   blocked: review.blocked, insertionChoices: review.insertionChoices, applied: final.options,
                                   fragmentLength: fragment, landing: landing, isNoOp: noOp)
    }
}

// MARK: - Session

/// One open Paste with Features preview. The sheet observes this object, so toggles and
/// replanning never republish the whole AppModel.
@MainActor final class FeaturePasteSession: ObservableObject, Identifiable {
    enum Source: Equatable {
        case reference(FeatureCopyReference)
        /// Clipboard text without a usable reference; `notice` says why no features are carried.
        case text(String, notice: String)
    }

    let id = UUID()
    let recordID: String
    let recordName: String
    /// The target version the preview plans on and the commit expects as current.
    let targetVersionID: String
    let length: Int
    let topology: Topology
    /// The selection a replacement uses, captured when the sheet opened.
    let selection: SequenceRegion?
    /// Why the selection cannot be replaced (nil when it can).
    let selectionNote: String?
    /// The selected feature's name, when a feature is the selection.
    let selectionLabel: String?
    @Published private(set) var source: Source
    @Published var choices: FeaturePasteChoices { didSet { if choices != oldValue { schedule() } } }
    @Published var bondText: String { didSet { if bondText != oldValue { bondEdited() } } }
    @Published private(set) var preview: FeaturePastePreview?
    @Published private(set) var loading = true
    @Published private(set) var computing = false
    @Published private(set) var failure: String?
    @Published var commitError: String?
    /// "“contig7”, bases 101–1,300 of version 5", or the cleaned clipboard text.
    @Published private(set) var sourceDetail = ""
    /// The source changed since the copy, is in Trash, or cannot carry features.
    @Published private(set) var sourceNotice: String?
    private let repository: Repository
    private var inputs: FeaturePasteInputs?
    private var loader: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var bondTask: Task<Void, Never>?
    private var generation = 0
    private var inFlight = false
    private var cancelled = false

    init(repository: Repository, record: DNARecord, selection: SequenceRegion?, selectionNote: String?, selectionLabel: String? = nil, source: Source) {
        self.repository = repository
        recordID = record.id; recordName = record.summary.name; targetVersionID = record.versionID
        length = record.summary.length; topology = record.topology
        self.selection = selection; self.selectionNote = selectionNote; self.selectionLabel = selectionLabel; self.source = source
        // A deliberate multi-base selection is replaced (the plasmid-insert case); a clicked
        // single base or no selection inserts, before that base or at the end.
        let bond = selection?.start ?? record.summary.length
        choices = FeaturePasteChoices(placement: (selection?.count ?? 0) > 1 ? .replaceSelection : .insert, bond: bond)
        bondText = String(bond)
    }

    var isPlainText: Bool { if case .text = source { return true }; return false }
    /// The source and target loaded, so the form has something to describe.
    var inputsReady: Bool { !loading && inputs != nil }
    var reference: FeatureCopyReference? { if case .reference(let reference) = source { return reference }; return nil }

    /// The typed bond, when it is a whole number from 0 to n.
    var parsedBond: Int? {
        let digits = bondText.trimmingCharacters(in: .whitespaces).filter { !",. '\u{00A0}\u{202F}".contains($0) }
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), let value = Int(digits), (0...length).contains(value) else { return nil }
        return value
    }

    /// The preview Paste commits: current, computed for exactly the visible choices, and committable.
    var committablePreview: FeaturePastePreview? {
        guard !loading, !computing, failure == nil, let preview, preview.choices == choices, preview.canCommit,
              choices.placement == .replaceSelection || parsedBond == choices.bond else { return nil }
        return preview
    }

    /// Loads the target version and the copied source version (or cleans the text), then plans.
    func start() {
        let repository = repository, targetVersionID = targetVersionID, recordID = recordID, selection = selection, source = source
        loader = Task { [weak self] in
            do {
                let target = try await repository.version(id: targetVersionID)
                guard target.recordID == recordID else { throw SeqDeckError.message("The record changed. Close this preview and paste again.") }
                var pasteSource: PasteSource?, bases = "", detail = "", notice: String?, fallback: Source?
                switch source {
                case .reference(let reference):
                    var unreadable = "it is not in this library"
                    let loaded: RecordVersion?
                    do { loaded = try await repository.version(id: reference.versionID) } catch { loaded = nil; unreadable = error.localizedDescription }
                    if let version = loaded, version.recordID == reference.recordID,
                       let region = reference.region, region.length == version.content.bases.utf8.count {
                        let content = version.content
                        let matches = await Task.detached(priority: .userInitiated) {
                            let bytes = Array(content.bases.utf8)
                            return region.ranges.flatMap { bytes[$0] } == Array(reference.bases.utf8)
                        }.value
                        guard matches else {
                            throw SeqDeckError.message("The clipboard's bases do not match the copied version of “\(content.name)”. Nothing can be pasted; copy the bases again.")
                        }
                        pasteSource = PasteSource(recordID: version.recordID, versionID: version.id, content: content, region: region)
                        let same = version.recordID == recordID
                        detail = (same ? "This record" : "“\(content.name)”") + ", " + FeaturePasteText.range(region) + " (" + FeaturePasteText.bp(region.count) + ") of version \(version.number.formatted())"
                        if let current = try? await repository.sequenceRecord(id: reference.recordID) {
                            if current.deletedAt != nil {
                                notice = "“\(content.name)” is in Trash. Its copied version can still be pasted."
                            } else if current.currentVersionID != version.id {
                                let now = (try? await repository.version(id: current.currentVersionID)).map { " (it is now at version \($0.number.formatted()))" } ?? ""
                                notice = (same ? "This record" : "“\(content.name)”") + " has changed since you copied\(now). The paste uses the copied version \(version.number.formatted()), and its history records that source."
                            }
                        }
                    } else {
                        bases = reference.bases
                        let note = "The copied version of “\(reference.recordName)” cannot be read here (\(unreadable)); it may come from another SeqDeck library. Its features cannot be carried, but its bases can be pasted without features."
                        fallback = .text(reference.bases, notice: note)
                        detail = "\(FeaturePasteText.bp(reference.count)) copied from “\(reference.recordName)”"
                        notice = note
                    }
                case .text(let raw, let note):
                    let cleaned = try await Task.detached(priority: .userInitiated) { try DNAText.clean(raw) }.value
                    guard !cleaned.bases.isEmpty else { throw SeqDeckError.message("The clipboard holds no DNA letters. Nothing can be pasted.") }
                    bases = cleaned.bases
                    var removed = [String]()
                    if cleaned.removedWhitespace > 0 { removed.append("\(cleaned.removedWhitespace.formatted()) space\(cleaned.removedWhitespace == 1 ? "" : "s") or line break\(cleaned.removedWhitespace == 1 ? "" : "s")") }
                    if cleaned.removedDigits > 0 { removed.append("\(cleaned.removedDigits.formatted()) digit\(cleaned.removedDigits == 1 ? "" : "s")") }
                    detail = "Clipboard text, \(FeaturePasteText.bp(cleaned.bases.utf8.count)) without features" + (removed.isEmpty ? "" : " · removed " + removed.joined(separator: " and "))
                    notice = note
                }
                guard let self, !self.cancelled else { return }
                if let fallback { self.source = fallback }
                self.sourceDetail = detail; self.sourceNotice = notice
                self.inputs = FeaturePasteInputs(target: target.content, selection: selection, source: pasteSource, bases: bases)
                self.loading = false
                self.schedule()
            } catch {
                guard let self, !self.cancelled else { return }
                self.failure = error.localizedDescription; self.loading = false
            }
        }
    }

    func cancel() {
        cancelled = true
        loader?.cancel(); worker?.cancel(); bondTask?.cancel()
    }

    /// Replans for the current choices. At most one plan runs at a time; changes made while one
    /// runs are planned when it finishes, so rapid toggles never queue stale work.
    private func schedule() {
        guard inputs != nil, !cancelled else { return }
        generation += 1
        computing = true; commitError = nil
        if !inFlight { run() }
    }

    private enum Outcome: Sendable { case ready(FeaturePastePreview), failed(String) }

    private func run() {
        guard let inputs else { return }
        inFlight = true
        let generation = generation, choices = choices
        worker = Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { () -> Outcome in
                do { return .ready(try FeaturePastePlanner.preview(inputs, choices: choices)) } catch { return .failed(error.localizedDescription) }
            }.value
            self?.finish(outcome, generation: generation)
        }
    }

    private func finish(_ outcome: Outcome, generation: Int) {
        inFlight = false
        guard !cancelled else { return }
        guard generation == self.generation else { run(); return }
        switch outcome {
        case .ready(let preview): self.preview = preview; failure = nil
        case .failed(let message): preview = nil; failure = message
        }
        computing = false
    }

    private func bondEdited() {
        bondTask?.cancel()
        bondTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.applyBondText()
        }
    }

    func applyBondText() {
        if let bond = parsedBond, bond != choices.bond { choices.bond = bond }
    }

    func setBond(_ bond: Int) {
        bondText = String(bond)
        bondTask?.cancel()
        if choices.bond != bond { choices.bond = bond }
    }
}

// MARK: - Model

/// A context-menu or Edit-menu request; context menus name their target explicitly.
enum FeaturePasteAction { case copy, paste }

extension AppModel {
    /// Why Copy with Features is unavailable, or nil.
    var featureCopyBlocker: String? {
        guard active != nil else { return "Open a sequence and select the bases to copy." }
        if activeIsScratch { return "Save the scratch tab to copy its features. Copy still copies the selected bases." }
        if comparisonVisible { return "Close the comparison to copy from the sequence." }
        if digestWorkspace { return "Go back to the map to copy from the sequence." }
        if dnaDraft != nil { return "Save or discard the Edit DNA draft first; its features are not saved yet." }
        let availability = SelectionCopyAvailability(model: self)
        return availability.region == nil ? (availability.reason ?? "Select one continuous region.") : nil
    }

    /// Why Paste with Features is unavailable, or nil. The clipboard is read when it runs:
    /// menus are not refreshed when another app changes the clipboard.
    var featurePasteBlocker: String? {
        guard let record = active else { return "Open the sequence to paste into." }
        if record.summary.deletedAt != nil { return "Records in Trash cannot be changed. Restore the record first." }
        if activeIsScratch { return "A scratch tab is not saved. Save it to the Scratchpad or the library before pasting into it." }
        if comparisonVisible { return "Close the comparison first; a paste changes the DNA it compares." }
        if digestWorkspace { return "Go back to the map first; a paste changes the DNA the digest describes." }
        if dnaDraft != nil { return "In Edit DNA, paste plain bases with ⌘V; save or discard the draft before pasting with features." }
        if importPresentationBlocked || importReview != nil { return "Finish the open sheet first." }
        if !canMutate { return "SeqDeck is busy. Try again in a moment." }
        return nil
    }

    /// A shortcut typed while a text field has the keyboard is not meant for the sequence (it
    /// would replace the clipboard or open a sheet unexpectedly); choosing the menu item is.
    /// Explains and returns false for such a shortcut.
    private func keyboardReachesSequence() -> Bool {
        guard NSApp.currentEvent?.type == .keyDown, NSApp.keyWindow?.firstResponder is NSTextView else { return true }
        message = "Click the sequence first: a text field has the keyboard."; NSSound.beep()
        return false
    }

    func performFeaturePaste(_ action: FeaturePasteAction) {
        switch action {
        case .copy: copyWithFeatures(explicit: true)
        case .paste: pasteWithFeatures(explicit: true)
        }
    }

    /// Plain bases for other apps, and a private reference for Paste with Features. Only one
    /// continuous region (which may cross a circular origin) can be copied this way.
    func copyWithFeatures(to pasteboard: NSPasteboard = .general, explicit: Bool = false) {
        guard explicit || keyboardReachesSequence(), NSApp.modalWindow == nil,
              NSApp.keyWindow?.attachedSheet == nil, NSApp.keyWindow?.sheetParent == nil else { return }
        guard let record = active else { return }
        if let blocker = featureCopyBlocker { message = blocker; NSSound.beep(); return }
        guard let region = SelectionCopyAvailability(model: self).region else { return }
        let bytes = sequenceBytes
        guard region.length == bytes.count else { return }
        let reference = FeatureCopyReference(recordID: record.id, versionID: record.versionID, recordName: record.summary.name,
                                             start: region.start, count: region.count, length: region.length,
                                             circular: record.topology == .circular,
                                             bases: String(decoding: region.ranges.flatMap { bytes[$0] }, as: UTF8.self))
        do { try FeatureClipboard.write(reference, to: pasteboard) } catch {
            message = "The selection could not be copied: \(error.localizedDescription)"; NSSound.beep(); return
        }
        message = "Copied \(FeaturePasteText.bp(region.count)) with features from “\(record.summary.name)” \(FeaturePasteText.range(region)) · Paste with Features (⌃⌘V) previews them"
    }

    /// Opens the preview for the clipboard: a SeqDeck reference carries features; any other
    /// text is pasted as plain bases (cleaned as in Edit DNA) through the same preview.
    func pasteWithFeatures(from pasteboard: NSPasteboard = .general, explicit: Bool = false) {
        guard explicit || keyboardReachesSequence(), NSApp.modalWindow == nil,
              NSApp.keyWindow?.attachedSheet == nil, NSApp.keyWindow?.sheetParent == nil else { return }
        if let blocker = featurePasteBlocker { message = blocker; NSSound.beep(); return }
        guard let record = active, let repository else { return }
        let source: FeaturePasteSession.Source
        switch FeatureClipboard.read(pasteboard) {
        case .empty:
            message = "The clipboard holds no DNA. Select bases and choose Edit ▸ Copy with Features (⌃⌘C) first."; NSSound.beep(); return
        case .reference(let reference): source = .reference(reference)
        case .text(let text):
            // Short text that is not DNA is explained at once; long text is checked in the sheet.
            if text.utf8.count <= 200_000 {
                do { _ = try DNAText.clean(text) } catch { message = error.localizedDescription; NSSound.beep(); return }
            }
            source = .text(text, notice: "The clipboard has no SeqDeck features (it was copied with Copy or from another app), so only bases are pasted. To carry features, use Edit ▸ Copy with Features in the source record.")
        }
        pinActiveTab()
        let availability = SelectionCopyAvailability(model: self)
        let note: String? = availability.region != nil ? nil : sequenceSelection == nil
            ? "To replace bases instead, select them (or a feature) before pasting."
            : "\(availability.reason ?? "The selection cannot be replaced.") The bases are inserted instead."
        var label: String?
        if availability.region != nil, case .feature(let id) = sequenceSelection?.source { label = record.features.first { $0.id == id }?.displayLabel }
        let session = FeaturePasteSession(repository: repository, record: record, selection: availability.region, selectionNote: note,
                                          selectionLabel: label, source: source)
        featurePaste = session
        session.start()
    }

    func cancelFeaturePaste() {
        guard !busy else { return }
        featurePaste?.cancel()
        featurePaste = nil
    }

    /// Commits the previewed paste as ONE version and ONE undo step, against the version the
    /// preview planned on. A reference pastes from its captured source version.
    func commitFeaturePaste(_ session: FeaturePasteSession) async {
        guard featurePaste === session, let preview = session.committablePreview else { return }
        guard canMutate, let repository else { session.commitError = "SeqDeck is busy. Try again in a moment; nothing was changed."; return }
        busy = true
        defer { busy = false }
        let committed: String?
        do {
            switch session.source {
            case .reference(let reference):
                guard let region = reference.region else { throw SeqDeckError.message("The copied region is invalid.") }
                committed = try await repository.commitPaste(recordID: session.recordID, expectedCurrentVersionID: session.targetVersionID,
                                                             sourceVersionID: reference.versionID, region: region, at: preview.target,
                                                             options: preview.choices.options, edit: preview.applied,
                                                             featureIDs: preview.carried.map(\.feature.id))
            case .text:
                committed = try await repository.commitDNAOperation(.edit(preview.edit.script), recordID: session.recordID,
                                                                    expectedCurrentVersionID: session.targetVersionID, options: preview.applied)
            }
        } catch {
            session.commitError = "Nothing was pasted. " + error.localizedDescription
            return
        }
        guard committed != nil else { session.commitError = "This paste changes nothing, so no version was added."; return }
        // The shared content-operation hook stamps ⌘Z recency and refreshes state bound to the old DNA.
        let record = await noteContentOperation(recordID: session.recordID, name: session.isPlainText ? "Edit DNA" : "Paste with Features")
        if activeID == session.recordID, let region = preview.pastedRegion, let record, region.length == record.summary.length {
            chooseSequence(SequenceSelection(region: region), reveal: true)
        }
        let features = preview.carried.count, removed = preview.edit.removed.count
        message = "Pasted \(FeaturePasteText.bp(preview.fragmentLength))" + (session.isPlainText ? " without features" : " with \(features.formatted()) feature\(features == 1 ? "" : "s")")
            + " into “\(session.recordName)”" + (removed > 0 ? " · \(removed.formatted()) feature\(removed == 1 ? "" : "s") removed" : "") + " · Undo available"
        session.cancel()
        featurePaste = nil
    }

}

// MARK: - Menus

/// Edit ▸ Copy with Features and Paste with Features….
struct FeaturePasteMenuItems: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let copyBlocker = model.featureCopyBlocker, pasteBlocker = model.featurePasteBlocker
        Button("Copy with Features") { model.copyWithFeatures() }
            .keyboardShortcut("c", modifiers: [.command, .control])
            .disabled(copyBlocker != nil).help(copyBlocker ?? FeaturePasteText.copyHelp)
        Button("Paste with Features…") { model.pasteWithFeatures() }
            .keyboardShortcut("v", modifiers: [.command, .control])
            .disabled(pasteBlocker != nil).help(pasteBlocker ?? FeaturePasteText.pasteHelp)
    }
}

/// The same two items for the native canvas and map context menus. AppKit menus have no
/// model of their own, so they read the attached one for enabled states and explanations.
enum FeaturePasteMenu {
    @MainActor static func add(to menu: NSMenu, in window: NSWindow?, perform: @escaping (CanvasAction) -> Void) {
        let model = ImageExportRegistry.model(in: window)
        let copyBlocker = model.map { $0.featureCopyBlocker } ?? "Open a sequence first."
        let pasteBlocker = model.map { $0.featurePasteBlocker } ?? "Open a sequence first."
        let copy = ClosureMenuItem(title: "Copy with Features") { perform(.featurePaste(.copy)) }
        copy.isEnabled = copyBlocker == nil
        copy.toolTip = copyBlocker ?? FeaturePasteText.copyHelp
        menu.addItem(copy)
        let paste = ClosureMenuItem(title: "Paste with Features…") { perform(.featurePaste(.paste)) }
        paste.isEnabled = pasteBlocker == nil
        paste.toolTip = pasteBlocker ?? FeaturePasteText.pasteHelp
        menu.addItem(paste)
    }
}

/// Presents the preview sheet from the main window.
struct FeaturePastePresenter: ViewModifier {
    @ObservedObject var model: AppModel
    func body(content: Content) -> some View {
        content.sheet(item: $model.featurePaste, onDismiss: { model.flushPendingOpens() }) { session in
            FeaturePasteSheet(model: model, session: session)
        }
    }
}

// MARK: - Text

enum FeaturePasteText {
    static let copyHelp = "Copies the selected bases with the features inside them. Other apps receive plain DNA."
    static let pasteHelp = "Previews the clipboard's bases and features replacing the selection or inserted at a position, then pastes them as one undoable version."

    static func bp(_ count: Int) -> String { "\(count.formatted()) bp" }
    /// One-based inclusive; a range crossing the origin reads "2,901–100".
    static func range(_ region: SequenceRegion) -> String {
        region.count == 1 ? (region.start + 1).formatted() : "\((region.start + 1).formatted())–\((region.endInclusive + 1).formatted())"
    }
    static func bond(_ bond: Int, length: Int) -> String {
        if bond == 0 { return "before base 1" }
        if bond == length { return "after the last base" }
        return "between bases \(bond.formatted()) and \((bond + 1).formatted())"
    }
    static func reason(_ reason: UncarriedFeature.Reason) -> String {
        switch reason {
        case .partlyOutside: return "Partly outside the copied bases. Include partly overlapping features to carry it trimmed and marked partial."
        case .sourceFeature: return "A source feature describes the whole source record. Include source features to carry it."
        case .siteOnBoundary: return "Its between-base site lies on an end of the copied bases, where it has no neighbour."
        case .blocked(let blocked): return blocked.message
        }
    }
    static func topology(_ topology: Topology) -> String {
        switch topology {
        case .circular: return "circular"
        case .linear: return "linear"
        case .unknown: return "topology not declared"
        }
    }
    static func signed(_ value: Int) -> String { value > 0 ? "+\(value.formatted())" : value < 0 ? "−\((-value).formatted())" : "±0" }

    /// CDS and qualifier consequences for one target feature, display only.
    static func consequences(_ outcome: FeatureOutcome) -> String? {
        var parts = [String]()
        if let cds = outcome.cds {
            if cds.frameShift != 0 { parts.append("frameshift \(signed(cds.frameShift))") }
            if cds.initiationChanged { parts.append("start codon changed") }
            if cds.prematureStop { parts.append("premature stop") }
            if cds.lostStop { parts.append("stop codon lost") }
            if let before = cds.proteinLengthBefore, let after = cds.proteinLengthAfter, before != after { parts.append("protein \(before.formatted()) → \(after.formatted()) aa") }
        }
        if outcome.effects.contains(.codonStartAdjusted) { parts.append("/codon_start adjusted") }
        if outcome.effects.contains(.translationSuperseded) { parts.append("previous /translation kept as a note") }
        if outcome.effects.contains(.translationDerived) { parts.append("/translation derived from the new DNA") }
        if outcome.effects.contains(.coordinateQualifiersMoved) { parts.append("coordinate qualifiers moved") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Preview sheet

struct FeaturePasteSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: FeaturePasteSession
    @State private var showMoved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 14)
            Divider()
            if session.loading {
                status("Preparing the preview…")
            } else if !session.inputsReady {
                VStack {
                    Spacer()
                    Label(session.failure ?? "The clipboard could not be read.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).frame(maxWidth: 520).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Spacer()
                }.frame(maxWidth: .infinity)
            } else {
                // A plan that failed for these choices keeps the form so they can be changed.
                form(session.preview).padding(.horizontal, 20).padding(.vertical, 14).disabled(model.busy)
                Divider()
                if let preview = session.preview { featureList(preview).opacity(session.computing ? 0.55 : 1).disabled(model.busy) }
                else if session.computing { status("Computing the preview…") }
                else { Spacer(minLength: 0) }
            }
            Divider()
            footer.padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(minWidth: 720, idealWidth: 820, minHeight: 560, idealHeight: 700)
        .interactiveDismissDisabled(model.busy)
        .onDisappear { session.cancel() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(session.isPlainText ? "Paste Bases Without Features" : "Paste with Features").font(.headline)
                Text("Into “\(session.recordName)” · \(FeaturePasteText.bp(session.length)) · \(FeaturePasteText.topology(session.topology))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func status(_ text: String) -> some View {
        VStack(spacing: 10) {
            Spacer()
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
            Spacer()
        }.frame(maxWidth: .infinity)
    }

    // MARK: Choices

    private func form(_ preview: FeaturePastePreview?) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 12) {
            GridRow {
                label("From")
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.sourceDetail).textSelection(.enabled)
                    if let notice = session.sourceNotice {
                        Label(notice, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            GridRow {
                label("Into")
                placement
            }
            GridRow {
                label("Options")
                options(preview)
            }
            if let preview, preview.choices == session.choices || session.computing {
                GridRow {
                    label("Result")
                    result(preview)
                }
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
    }

    private var placement: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.selection != nil {
                Picker("Placement", selection: $session.choices.placement) {
                    Text("Replace Selection").tag(FeaturePastePlacement.replaceSelection)
                    Text("Insert").tag(FeaturePastePlacement.insert)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            switch session.choices.placement {
            case .replaceSelection:
                if let selection = session.selection {
                    Text("Replaces " + (session.selectionLabel.map { "“\($0)”, " } ?? "") + "\(FeaturePasteText.range(selection)) (\(FeaturePasteText.bp(selection.count)))"
                         + (selection.start + selection.count > selection.length ? ", across the origin" : ""))
                }
            case .insert:
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("After base")
                    TextField("0", text: $session.bondText)
                        .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 96)
                        .onSubmit { session.applyBondText() }
                        .help("0 inserts before base 1; \(session.length.formatted()) inserts after the last base.")
                    Menu("Position") {
                        if let selection = session.selection {
                            Button("Before the Selection") { session.setBond(selection.start) }
                            if selection.start + selection.count <= selection.length { Button("After the Selection") { session.setBond(selection.start + selection.count) } }
                            Divider()
                        }
                        Button("Before Base 1") { session.setBond(0) }
                        Button("After the Last Base") { session.setBond(session.length) }
                    }.menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
                    .help("Insert before or after the selection, or at either end")
                    if let bond = session.parsedBond {
                        Text(FeaturePasteText.bond(bond, length: session.length)).foregroundStyle(.secondary)
                    }
                }
                if session.parsedBond == nil {
                    Text("Enter a base from 0 to \(session.length.formatted()). 0 inserts before base 1.").font(.caption).foregroundStyle(.red)
                }
                if let note = session.selectionNote {
                    Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func options(_ preview: FeaturePastePreview?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Reverse complement", isOn: $session.choices.options.reverseComplement)
                .help("Pastes the reverse complement; carried features flip strand.")
            if !session.isPlainText {
                let clipped = preview?.clippedCount ?? 0, sources = preview?.sourceFeatureCount ?? 0
                Toggle(isOn: $session.choices.options.includeClipped) {
                    Text("Include partly overlapping (clipped) features") + count(clipped)
                }
                .disabled(clipped == 0 && !session.choices.options.includeClipped)
                .help("Features crossing an end of the copied bases are carried trimmed, with partial (< or >) ends.")
                Toggle(isOn: $session.choices.options.includeSourceFeatures) {
                    Text("Include source features") + count(sources)
                }
                .disabled(sources == 0 && !session.choices.options.includeSourceFeatures)
                .help("A source feature describes the whole source record, so it is not carried unless you choose to.")
            }
        }
    }

    private func count(_ value: Int) -> Text {
        Text(value > 0 ? "  \(value.formatted())" : "").foregroundStyle(.secondary)
    }

    private func result(_ preview: FeaturePastePreview) -> some View {
        let edit = preview.edit
        return VStack(alignment: .leading, spacing: 4) {
            Text(operation(preview)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Text("\(FeaturePasteText.bp(edit.lengthBefore)) → \(FeaturePasteText.bp(edit.lengthAfter)) (\(FeaturePasteText.signed(edit.lengthAfter - edit.lengthBefore)) bp)")
                .foregroundStyle(.secondary).monospacedDigit()
            if edit.origin?.sideEffect == true {
                Label("This replacement crosses the origin and changes the length, so base 1 becomes the first pasted base. Set Origin can move it back afterwards.",
                      systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if preview.isNoOp {
                Label("This paste changes nothing.", systemImage: "equal.circle").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// The operation in one-based terms, as the review describes it.
    private func operation(_ preview: FeaturePastePreview) -> String {
        let reverse = preview.choices.options.reverseComplement ? ", reverse complement" : ""
        let what: String
        if let reference = session.reference, let region = reference.region {
            let source = reference.recordID == session.recordID ? "this record" : "“\(reference.recordName)”"
            what = "\(FeaturePasteText.bp(preview.fragmentLength)) from \(source) \(FeaturePasteText.range(region))\(reverse)"
        } else {
            what = "\(FeaturePasteText.bp(preview.fragmentLength)) of clipboard bases\(reverse)"
        }
        switch preview.target {
        case .replacement(let region): return "Replace \(FeaturePasteText.range(region)) (\(FeaturePasteText.bp(region.count))) with \(what)."
        case .insertion(let bond): return "Insert \(what) \(FeaturePasteText.bond(bond, length: session.length))."
        }
    }

    // MARK: Features

    private func featureList(_ preview: FeaturePastePreview) -> some View {
        let outcomes = preview.edit.outcomes
        let moved = outcomes.filter { $0.category == .shiftedOnly }
        let unchanged = outcomes.filter { $0.category == .unchanged }.count
        return List {
            if !preview.blocked.isEmpty { blockedSection(preview) }
            if !preview.insertionChoices.isEmpty { extendSection(preview) }
            if !session.isPlainText {
                Section {
                    if preview.carried.isEmpty {
                        Text(preview.notCarried.isEmpty ? "The copied bases contain no features." : "No features are carried with these options.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(preview.carried, id: \.feature.id) { carried in
                        FeaturePasteRow(type: carried.feature.type, label: carried.feature.displayLabel, location: carried.feature.rawLocation,
                                        badge: carried.clipped ? "clipped" : nil, detail: carriedDetail(carried), idHelp: carried.feature.id)
                    }
                } header: { sectionHeader("Carried into “\(session.recordName)”", preview.carried.count) }
                if !preview.notCarried.isEmpty {
                    Section {
                        ForEach(preview.notCarried, id: \.feature.id) { item in
                            FeaturePasteRow(type: item.feature.type, label: item.feature.displayLabel, location: item.feature.rawLocation,
                                            badge: nil, detail: FeaturePasteText.reason(item.reason))
                        }
                    } header: { sectionHeader("Not carried", preview.notCarried.count) }
                }
            }
            ForEach(Self.groups, id: \.0) { category, title in
                let items = outcomes.filter { $0.category == category && !$0.removedByUser }
                if !items.isEmpty {
                    Section {
                        ForEach(items) { outcome in
                            FeaturePasteRow(type: outcome.before.type, label: outcome.before.displayLabel, location: change(outcome),
                                            badge: nil, detail: FeaturePasteText.consequences(outcome))
                        }
                    } header: { sectionHeader(title, items.count) }
                }
            }
            if !moved.isEmpty || unchanged > 0 {
                Section {
                    if !moved.isEmpty {
                        DisclosureGroup(isExpanded: $showMoved) {
                            ForEach(moved) { outcome in
                                FeaturePasteRow(type: outcome.before.type, label: outcome.before.displayLabel, location: change(outcome), badge: nil, detail: nil)
                            }
                        } label: {
                            Text(moved.count == 1 ? "1 feature only moves; its bases and /translation are kept"
                                 : "\(moved.count.formatted()) features only move; their bases and /translation are kept")
                        }
                    }
                    if unchanged > 0 {
                        Text("\(unchanged.formatted()) feature\(unchanged == 1 ? " is" : "s are") unchanged.").foregroundStyle(.secondary)
                    }
                } header: { Text("Other features of “\(session.recordName)”") }
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
    }

    private static let groups: [(FeatureOutcome.Category, String)] = [
        (.removed, "Removed — all their bases are replaced"),
        (.trimmed, "Trimmed — cut ends become partial"),
        (.grown, "Grown — they now contain pasted bases"),
        (.basesChanged, "Bases or translation changed"),
        (.splitAtOrigin, "Split at the origin"),
        (.flankChanged, "Between-base sites with a changed neighbour")
    ]

    private func blockedSection(_ preview: FeaturePastePreview) -> some View {
        let ids = preview.blocked.map(\.id)
        let allRemoved = Set(ids).isSubset(of: session.choices.removals)
        return Section {
            ForEach(preview.blocked) { outcome in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Toggle("Remove", isOn: Binding(get: { session.choices.removals.contains(outcome.id) }, set: { remove in
                        if remove { session.choices.removals.insert(outcome.id) } else { session.choices.removals.remove(outcome.id) }
                    })).toggleStyle(.checkbox).labelsHidden().help("Remove this feature with the paste (Undo restores it)")
                    FeaturePasteRow(type: outcome.before.type, label: outcome.before.displayLabel, location: outcome.before.rawLocation,
                                    badge: nil, detail: (outcome.blockReason ?? .unverifiable).message)
                }
            }
        } header: {
            HStack {
                sectionHeader("Blocked — remove them or cancel", preview.blocked.count)
                Spacer()
                Button(allRemoved ? "Keep All" : "Remove All") {
                    if allRemoved { session.choices.removals.subtract(ids) } else { session.choices.removals.formUnion(ids) }
                }.controlSize(.small)
            }
        }
    }

    private func extendSection(_ preview: FeaturePastePreview) -> some View {
        let names = Dictionary(preview.edit.outcomes.map { ($0.id, $0.before) }, uniquingKeysWith: { first, _ in first })
        return Section {
            ForEach(preview.insertionChoices, id: \.step) { choice in
                ForEach(choice.featureIDs, id: \.self) { featureID in
                    let extension_ = FeatureExtension(step: choice.step, featureID: featureID)
                    Toggle(isOn: Binding(get: { session.choices.extensions.contains(extension_) }, set: { extend in
                        if extend { session.choices.extensions.insert(extension_) } else { session.choices.extensions.remove(extension_) }
                    })) {
                        Text("Extend “\(names[featureID]?.displayLabel ?? featureID)” (\(names[featureID]?.type ?? "feature")) to include the pasted bases")
                    }.toggleStyle(.checkbox)
                }
            }
        } header: {
            sectionHeader("Features ending at the insertion — off by default", preview.insertionChoices.reduce(0) { $0 + $1.featureIDs.count })
        }
    }

    private func sectionHeader(_ title: String, _ count: Int) -> some View {
        Text(title) + Text("  \(count.formatted())").foregroundStyle(.secondary)
    }

    private func change(_ outcome: FeatureOutcome) -> String {
        outcome.before.rawLocation + " → " + (outcome.after?.rawLocation ?? "removed")
    }

    private func carriedDetail(_ carried: CarriedFeature) -> String {
        var parts = ["new ID \(carried.feature.id.prefix(8))…", "copy of \(carried.sourceFeatureID.prefix(8))…"]
        if carried.effects.contains(.translationSuperseded) { parts.append("previous /translation kept as a note") }
        else if carried.feature.qualifiers.contains(where: { $0.key == "translation" }) { parts.append("/translation kept") }
        if carried.effects.contains(.translationDerived) { parts.append("/translation derived") }
        if carried.effects.contains(.codonStartAdjusted) { parts.append("/codon_start adjusted") }
        return parts.joined(separator: " · ")
    }

    // MARK: Footer

    private var footer: some View {
        HStack(alignment: .center, spacing: 10) {
            if let error = session.commitError ?? (session.inputsReady ? session.failure : nil) {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } else if model.busy && !session.loading {
                ProgressView().controlSize(.small); Text("Pasting…").font(.caption).foregroundStyle(.secondary)
            } else if session.computing {
                ProgressView().controlSize(.small); Text("Updating the preview…").font(.caption).foregroundStyle(.secondary)
            } else if let preview = session.preview, !preview.unremovedBlocked.isEmpty {
                Text("Remove the blocked features to paste, or cancel.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("One undoable version · new IDs for carried features").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { model.cancelFeaturePaste() }.keyboardShortcut(.cancelAction).disabled(model.busy)
            Button(session.isPlainText ? "Paste Bases" : "Paste") { Task { await model.commitFeaturePaste(session) } }
                .keyboardShortcut(.defaultAction)
                .disabled(session.committablePreview == nil || !model.canMutate)
        }
    }
}

/// One feature line: type, name, location and an optional explanation underneath.
private struct FeaturePasteRow: View {
    let type: String
    let label: String
    let location: String
    let badge: String?
    let detail: String?
    var idHelp: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(type).foregroundStyle(.secondary).lineLimit(1).frame(width: 96, alignment: .leading)
                Text(label).lineLimit(1).truncationMode(.middle)
                if let badge {
                    Text(badge).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(.quaternary))
                }
                Spacer(minLength: 12)
                Text(location).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(location)
            }
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).padding(.leading, 104)
                    .fixedSize(horizontal: false, vertical: true).help(idHelp.map { "New feature ID \($0)" } ?? detail)
            }
        }
        .padding(.vertical, 1)
    }
}
