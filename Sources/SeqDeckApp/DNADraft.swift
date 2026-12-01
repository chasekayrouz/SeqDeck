import AppKit
import Combine
import SeqDeckCore

/// Edit DNA (ADR 0002 decision 10): an in-memory draft of one record's DNA. Every edit is an
/// exact `Replace` primitive in the draft's current coordinates, which are the coordinates the
/// next script step uses, so the committed script reproduces the draft exactly and nothing is
/// inferred by comparing sequences. A run of keystrokes at one place is one step, as if made at
/// once: typed text, a replaced selection with the text typed over it, or a run of deleted
/// bases (so a between-base site whose two flanking bases were both deleted is removed, exactly as
/// when the selection is deleted). For feature spans this equals the separate keystrokes.
/// Typing after a deletion stays a separate step, so a trimmed feature end is never absorbed.
/// The draft has its own Undo history; nothing is stored until the reviewed commit. Pure.
struct DNADraftBuffer {
    enum EditKind: String, Equatable { case typing = "Typing", delete = "Delete", paste = "Paste", cut = "Cut" }
    /// Bases new in the draft (tinted) and bonds where bases were removed (marked), in draft coordinates.
    struct Marks: Equatable {
        var inserted: [Range<Int>] = []
        var deletions: [Int] = []
    }
    /// One change to the bases, recorded so Undo and Redo replay it exactly.
    struct Splice: Equatable {
        let start: Int
        let removed: [UInt8]
        let inserted: [UInt8]
    }
    struct State: Equatable {
        var steps: [DNAPrimitive]
        var marks: Marks
        var caret: Int
        var anchor: Int
    }
    struct Group {
        let kind: EditKind
        let before: State
        var after: State
        var splices: [Splice]
    }

    static let alphabet = Set("ACGTRYSWKMBDHVN".utf8)
    static let undoLimit = 500

    let original: [UInt8]
    private(set) var bases: [UInt8]
    private(set) var steps: [DNAPrimitive] = []
    private(set) var marks = Marks()
    /// The insertion point, a bond `0...n`; the selection runs between it and `anchor`.
    private(set) var caret: Int
    private(set) var anchor: Int
    private var undoStack: [Group] = []
    private var redoStack: [Group] = []
    /// Whether the next edit of the same kind continues the last Undo group.
    private var coalescing = false
    /// Increments on every change to the bases (edits, Undo and Redo).
    private(set) var revision = 0
    /// The splice the last edit applied.
    private(set) var lastSplice: Splice?

    init(bases: [UInt8], selection: Range<Int>? = nil) {
        original = bases; self.bases = bases
        let range = selection.map { max(0, min($0.lowerBound, bases.count))..<max(0, min($0.upperBound, bases.count)) } ?? 0..<0
        anchor = range.lowerBound; caret = range.upperBound
    }

    var script: EditScript { EditScript(steps) }
    var hasChanges: Bool { !steps.isEmpty }
    var selection: Range<Int> { min(anchor, caret)..<max(anchor, caret) }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var undoName: String? { undoStack.last?.kind.rawValue }
    var redoName: String? { redoStack.last?.kind.rawValue }
    private var state: State { State(steps: steps, marks: marks, caret: caret, anchor: anchor) }

    // MARK: Caret and selection

    mutating func moveCaret(to bond: Int, extending: Bool = false) {
        caret = max(0, min(bond, bases.count))
        if !extending { anchor = caret }
        coalescing = false
    }
    mutating func select(_ range: Range<Int>) {
        anchor = max(0, min(range.lowerBound, bases.count)); caret = max(anchor, min(range.upperBound, bases.count))
        coalescing = false
    }

    // MARK: Edits

    /// Replaces the selection (or inserts at the caret) with uppercase IUPAC letters.
    @discardableResult mutating func insert(_ text: [UInt8], kind: EditKind = .typing) throws -> Bool {
        guard text.allSatisfy(Self.alphabet.contains) else {
            throw SeqDeckError.message("Edits accept IUPAC DNA letters only (ACGTRYSWKMBDHVN).")
        }
        let range = selection
        return try replace(range.lowerBound, range.upperBound, with: text, kind: kind)
    }
    /// Deletes the selection, or the base before the caret. False when there is nothing to delete.
    @discardableResult mutating func deleteBackward() throws -> Bool {
        let range = selection
        if !range.isEmpty { return try replace(range.lowerBound, range.upperBound, with: [], kind: .delete) }
        guard caret > 0 else { return false }
        return try replace(caret - 1, caret, with: [], kind: .delete)
    }
    /// Deletes the selection, or the base after the caret.
    @discardableResult mutating func deleteForward() throws -> Bool {
        let range = selection
        if !range.isEmpty { return try replace(range.lowerBound, range.upperBound, with: [], kind: .delete) }
        guard caret < bases.count else { return false }
        return try replace(caret, caret + 1, with: [], kind: .delete)
    }
    /// Deletes the selection as a Cut.
    @discardableResult mutating func cut() throws -> Bool {
        let range = selection
        guard !range.isEmpty else { return false }
        return try replace(range.lowerBound, range.upperBound, with: [], kind: .cut)
    }

    private mutating func replace(_ a: Int, _ b: Int, with text: [UInt8], kind: EditKind) throws -> Bool {
        guard a >= 0, a <= b, b <= bases.count, a < b || !text.isEmpty else { return false }
        guard bases.count - (b - a) + text.count > 0 else {
            throw SeqDeckError.message("A record keeps at least one base. Move an unwanted record to Trash instead.")
        }
        let before = state
        let splice = Splice(start: a, removed: Array(bases[a..<b]), inserted: text)
        bases.replaceSubrange(a..<b, with: text)
        lastSplice = splice
        steps = Self.appending(.replace(start: a, end: b, bases: String(decoding: text, as: UTF8.self)), to: steps)
        marks = Self.marks(marks, replacing: a..<b, with: text.count)
        caret = a + text.count; anchor = caret
        revision += 1
        if coalescing, kind == .typing || kind == .delete, undoStack.last?.kind == kind {
            let index = undoStack.count - 1
            undoStack[index].splices.append(splice)
            undoStack[index].after = state
        } else {
            undoStack.append(Group(kind: kind, before: before, after: state, splices: [splice]))
            if undoStack.count > Self.undoLimit { undoStack.removeFirst(undoStack.count - Self.undoLimit) }
        }
        redoStack = []
        coalescing = kind == .typing || kind == .delete
        return true
    }

    /// Undoes the last group. Returns its splices (inverted, in application order) for display.
    @discardableResult mutating func undo() -> [Splice]? {
        guard let group = undoStack.popLast() else { return nil }
        var applied = [Splice]()
        for splice in group.splices.reversed() {
            bases.replaceSubrange(splice.start..<(splice.start + splice.inserted.count), with: splice.removed)
            applied.append(Splice(start: splice.start, removed: splice.inserted, inserted: splice.removed))
        }
        restore(group.before); redoStack.append(group); revision += 1
        return applied
    }
    @discardableResult mutating func redo() -> [Splice]? {
        guard let group = redoStack.popLast() else { return nil }
        for splice in group.splices {
            bases.replaceSubrange(splice.start..<(splice.start + splice.removed.count), with: splice.inserted)
        }
        restore(group.after); undoStack.append(group); revision += 1
        return group.splices
    }
    private mutating func restore(_ value: State) {
        steps = value.steps; marks = value.marks; caret = value.caret; anchor = value.anchor; coalescing = false
    }

    // MARK: Script and marks

    /// Appends `Replace(a, b, S)` (current coordinates) to the script, continuing the last step:
    /// - typing straight after the last step's new text extends that text;
    /// - deleting the end of that new text shortens it (an emptied insertion disappears);
    /// - deleting next to a deletion widens it.
    static func appending(_ primitive: DNAPrimitive, to steps: [DNAPrimitive]) -> [DNAPrimitive] {
        guard case let .replace(a, b, text) = primitive, let last = steps.last, case let .replace(a0, b0, text0) = last else { return steps + [primitive] }
        let t = text0.utf8.count
        var merged: DNAPrimitive?
        if a == b, t > 0, a == a0 + t {
            merged = .replace(start: a0, end: b0, bases: text0 + text)
        } else if text.isEmpty, t > 0, b == a0 + t, a >= a0 {
            let kept = String(decoding: text0.utf8.prefix(t - (b - a)), as: UTF8.self)
            if kept.isEmpty && a0 == b0 { return Array(steps.dropLast()) }
            merged = .replace(start: a0, end: b0, bases: kept)
        } else if text.isEmpty, t == 0, a0 < b0, b == a0 {
            merged = .replace(start: a, end: b0, bases: "")
        } else if text.isEmpty, t == 0, a0 < b0, a == a0 {
            merged = .replace(start: a0, end: b0 + (b - a), bases: "")
        }
        guard let merged else { return steps + [primitive] }
        return Array(steps.dropLast()) + [merged]
    }

    /// Moves marks through one splice of `range` by `count` new bases.
    static func marks(_ marks: Marks, replacing range: Range<Int>, with count: Int) -> Marks {
        let a = range.lowerBound, b = range.upperBound, delta = count - range.count
        var inserted = [Range<Int>]()
        for r in marks.inserted {
            if r.lowerBound < a { inserted.append(r.lowerBound..<min(r.upperBound, a)) }
            if r.upperBound > b { inserted.append((max(r.lowerBound, b) + delta)..<(r.upperBound + delta)) }
        }
        if count > 0 { inserted.append(a..<(a + count)) }
        inserted.sort { $0.lowerBound < $1.lowerBound }
        var joined = [Range<Int>]()
        for r in inserted where !r.isEmpty {
            if let last = joined.last, last.upperBound >= r.lowerBound { joined[joined.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound) }
            else { joined.append(r) }
        }
        var deletions = marks.deletions.compactMap { d -> Int? in d <= a ? d : d >= b ? d + delta : nil }
        if count == 0 && b > a { deletions.append(a) }
        return Marks(inserted: joined, deletions: Array(Set(deletions)).sorted())
    }

}

/// Totals and one-based descriptions of an edit script's `Replace` steps.
struct DNAChangeSummary: Equatable {
    var inserted = 0, deleted = 0, substituted = 0, replaced = 0, replacedWith = 0
    let lengthBefore: Int
    var lengthAfter: Int
    var lines: [String] = []

    init(_ steps: [DNAPrimitive], lengthBefore: Int) {
        self.lengthBefore = lengthBefore; lengthAfter = lengthBefore
        for step in steps {
            guard case let .replace(a, b, text) = step else { continue }
            let k = b - a, m = text.utf8.count
            lengthAfter += m - k
            let span = k == 1 ? "base \((a + 1).formatted())" : "\((a + 1).formatted())–\(b.formatted())"
            if k == 0 {
                inserted += m
                lines.append("Insert \(Self.bp(m)) " + (a == 0 ? "before base 1" : "after base \(a.formatted())") + Self.preview(text))
            } else if m == 0 {
                deleted += k; lines.append("Delete \(span) (\(Self.bp(k)))")
            } else if k == m {
                substituted += k; lines.append("Substitute \(span) with \(text.count <= 12 ? text : Self.bp(m))")
            } else {
                replaced += k; replacedWith += m; lines.append("Replace \(span) (\(Self.bp(k))) with \(Self.bp(m))" + Self.preview(text))
            }
        }
    }
    static func bp(_ count: Int) -> String { "\(count.formatted()) bp" }
    private static func preview(_ text: String) -> String { text.utf8.count <= 12 ? " (\(text))" : "" }

    /// "+12 bp · −3 bp · 2 substituted", or nil when nothing changed.
    var totals: String? {
        var parts = [String]()
        if inserted > 0 { parts.append("+\(Self.bp(inserted)) inserted") }
        if deleted > 0 { parts.append("−\(Self.bp(deleted)) deleted") }
        if replaced > 0 { parts.append("\(Self.bp(replaced)) replaced by \(Self.bp(replacedWith))") }
        if substituted > 0 { parts.append("\(Self.bp(substituted)) substituted") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    var lengthChange: String { "\(lengthBefore.formatted()) → \(lengthAfter.formatted()) bp" }
}

extension Notification.Name {
    /// The Edit DNA draft's Undo or Redo availability or title changed (refreshes the Edit menu).
    static let dnaDraftUndoChanged = Notification.Name("SeqDeckDNADraftUndoChanged")
}

/// The live Edit DNA session for one record: the draft buffer, its baseline, and the feature
/// transform recomputed off the main thread after a pause in typing. Keystrokes mutate the buffer
/// and notify the canvas directly; only the banner observes the published counters.
@MainActor final class DNADraftSession: ObservableObject {
    /// What to do after the draft is saved or discarded from a Save / Discard / Cancel prompt.
    enum Exit: Equatable { case leave, switchTo(String), closeTabs([String]) }
    /// The feature transform of the draft at `revision` (display only; the review recomputes it).
    struct LivePlan {
        let revision: Int
        let features: [SequenceFeature]
        let removed: Int, blocked: Int, trimmed: Int, grown: Int, superseded: Int
        var originMoved = false
    }

    let recordID: String
    let recordName: String
    let topology: Topology
    /// The version the draft started from; the commit requires it (or identical DNA and topology).
    private(set) var baselineVersionID: String
    /// The baseline's DNA checksum and features, for the stale-baseline check before saving.
    let baselineSHA256: String
    let baselineFeatures: [SequenceFeature]
    private(set) var baselineContent: RecordVersionContent?
    private(set) var buffer: DNADraftBuffer
    @Published private(set) var changeCount = 0
    @Published private(set) var lengthAfter: Int
    @Published private(set) var live: LivePlan? { didSet { liveGeneration += 1 } }
    /// Changes whenever `live` is replaced, so the canvas re-lays out feature lanes only then.
    private(set) var liveGeneration = 0
    @Published private(set) var planning = false
    @Published private(set) var planError: String?
    /// A transient explanation (refused key, paste summary).
    @Published var notice: String?
    /// The caret or selection in one-based terms, for the banner.
    @Published private(set) var position = ""
    var pendingExit: Exit?
    @Published var isReviewing = false {
        didSet { NotificationCenter.default.post(name: .dnaDraftUndoChanged, object: self) }
    }
    /// A Save / Discard / Cancel prompt is showing; further requests wait for it.
    var prompting = false
    /// Splices since the live plan's revision, so features can follow typing until it refreshes.
    private(set) var journal: [(revision: Int, start: Int, end: Int, count: Int)] = []
    enum Change { case caret, bases, features }
    /// Tells the canvas what changed; only `caret` and `bases` scroll the caret into view.
    var onChange: ((Change) -> Void)?
    private var planTask: Task<Void, Never>?
    private var undoSnapshot = (false, false, "", "")
    private var noticeToken = UUID()

    init(record: DNARecord, selection: Range<Int>?) {
        recordID = record.id; recordName = record.summary.name; topology = record.topology
        baselineVersionID = record.versionID; baselineSHA256 = record.sha256; baselineFeatures = record.features
        buffer = DNADraftBuffer(bases: Array(record.bases.utf8), selection: selection)
        lengthAfter = record.summary.length
        position = Self.describe(buffer)
        live = LivePlan(revision: 0, features: record.features, removed: 0, blocked: 0, trimmed: 0, grown: 0, superseded: 0)
    }

    var hasChanges: Bool { buffer.hasChanges }
    var canUndo: Bool { !isReviewing && buffer.canUndo }
    var canRedo: Bool { !isReviewing && buffer.canRedo }
    func undoTitle(redo: Bool) -> String {
        let name = redo ? buffer.redoName : buffer.undoName
        return (redo ? "Redo" : "Undo") + (name.map { " " + $0 } ?? "")
    }
    var liveIsCurrent: Bool { live?.revision == buffer.revision }

    func loaded(_ content: RecordVersionContent, versionID: String) {
        baselineContent = content; baselineVersionID = versionID
        schedulePlan(delay: .zero)
    }

    // MARK: Editing (called by the canvas)

    func moveCaret(to bond: Int, extending: Bool = false) {
        guard !isReviewing else { return }
        buffer.moveCaret(to: bond, extending: extending)
        caretMoved()
    }
    func select(_ range: Range<Int>) {
        guard !isReviewing else { return }
        buffer.select(range)
        caretMoved()
    }
    private func caretMoved() {
        let text = Self.describe(buffer)
        if text != position { position = text }
        onChange?(.caret)
    }
    /// "After base 1,234", "Before base 1", or "101–120 · 20 bp".
    static func describe(_ buffer: DNADraftBuffer) -> String {
        let range = buffer.selection
        if !range.isEmpty { return range.count == 1 ? "Base \((range.lowerBound + 1).formatted())" : "\((range.lowerBound + 1).formatted())–\(range.upperBound.formatted()) · \(range.count.formatted()) bp" }
        return buffer.caret == 0 ? "Before base 1" : "After base \(buffer.caret.formatted())"
    }

    /// Runs an edit; refusals beep and explain in the banner without changing anything.
    @discardableResult func edit(_ body: (inout DNADraftBuffer) throws -> Bool) -> Bool {
        guard !isReviewing else { return false }
        let start = buffer.revision
        let didChange: Bool
        do { didChange = try body(&buffer) } catch { refuse(error.localizedDescription); return false }
        guard didChange, buffer.revision != start, let splice = buffer.lastSplice else { NSSound.beep(); return false }
        journal([splice])
        changed()
        return true
    }
    func undo() { if canUndo, let splices = buffer.undo() { journal(splices); changed() } }
    func redo() { if canRedo, let splices = buffer.redo() { journal(splices); changed() } }

    func refuse(_ text: String) { NSSound.beep(); show(text) }
    func show(_ text: String) {
        notice = text
        let token = UUID(); noticeToken = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.noticeToken == token else { return }
            self.notice = nil
        }
    }

    private func journal(_ splices: [DNADraftBuffer.Splice]) {
        for splice in splices { journal.append((buffer.revision, splice.start, splice.start + splice.removed.count, splice.inserted.count)) }
    }

    private func changed() {
        if changeCount != buffer.steps.count { changeCount = buffer.steps.count }
        if lengthAfter != buffer.bases.count { lengthAfter = buffer.bases.count }
        let text = Self.describe(buffer)
        if text != position { position = text }
        let snapshot = (buffer.canUndo, buffer.canRedo, buffer.undoName ?? "", buffer.redoName ?? "")
        if snapshot != undoSnapshot { undoSnapshot = snapshot; NotificationCenter.default.post(name: .dnaDraftUndoChanged, object: self) }
        onChange?(.bases)
        schedulePlan(delay: .milliseconds(450))
    }

    // MARK: Live feature transform

    /// Plans the draft after a pause, off the main thread; an older result is dropped.
    func schedulePlan(delay: Duration) {
        planTask?.cancel()
        guard let content = baselineContent else { return }
        let revision = buffer.revision, script = buffer.script
        if script.isEmpty {
            planning = false; planError = nil
            live = LivePlan(revision: revision, features: content.features, removed: 0, blocked: 0, trimmed: 0, grown: 0, superseded: 0)
            journal.removeAll { $0.revision <= revision }
            onChange?(.features)
            return
        }
        planning = true
        planTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { () -> Result<LivePlan, Error> in
                Result {
                    let plan = try DNAOperation.edit(script).plan(on: content)
                    let outcomes = plan.outcomes
                    return LivePlan(revision: revision, features: outcomes.compactMap(\.after),
                                    removed: outcomes.filter { $0.status == .removed }.count, blocked: plan.blocked.count,
                                    trimmed: outcomes.filter { $0.category == .trimmed }.count,
                                    grown: outcomes.filter { $0.category == .grown }.count,
                                    superseded: outcomes.filter { $0.effects.contains(.translationSuperseded) }.count,
                                    originMoved: plan.origin?.sideEffect == true)
                }
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, self.buffer.revision == revision else { return }
            self.planning = false
            switch result {
            case .success(let plan):
                self.live = plan; self.planError = nil
                self.journal.removeAll { $0.revision <= revision }
            case .failure(let error): self.planError = error.localizedDescription
            }
            self.onChange?(.features)
        }
    }

    /// Features to draw: the live plan's, moved through the edits made since it (display only).
    func displayFeatures() -> (features: [SequenceFeature], pending: [(start: Int, end: Int, count: Int)], current: Bool) {
        let revision = live?.revision ?? 0
        let pending = journal.filter { $0.revision > revision }.map { ($0.start, $0.end, $0.count) }
        return (live?.features ?? baselineFeatures, pending, pending.isEmpty && !planning)
    }

    /// The baseline moved without changing DNA, topology or features (a rename, notes): the draft's
    /// script still applies to identical content, so it continues from the new version.
    func rebase(to content: RecordVersionContent, versionID: String) {
        baselineContent = content; baselineVersionID = versionID
        schedulePlan(delay: .zero)
    }

    func cancelPlanning() { planTask?.cancel(); planTask = nil }
}
