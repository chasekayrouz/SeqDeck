import Foundation

/// A read in a change review, identified by its comparison query.
public struct ReadRef: Sendable, Hashable {
    public let id: String
    public let name: String
}

/// One read's evidence for a proposal.
public struct ChangeSupport: Sendable, Equatable {
    public let read: ReadRef
    /// Original zero-based, half-open query coordinates of the read's bases for this change; empty at the
    /// query bond of a deletion. Reverse-complement reads keep their original coordinates.
    public let queryRange: Range<Int>
    /// Reference range (a bond for an insertion) of the alignment event that showed the change, before
    /// trimming, splitting and left-normalization. Its end exceeds the length only across a circular origin.
    public let placedRange: Range<Int>
    /// The read's alignment placed or spelled the change differently from its canonical form.
    public let canonicalized: Bool
}

/// One canonical reference change seen in aligned reads (ADR 0002, "Accept change from a comparison").
public struct ChangeProposal: Identifiable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// Equal-length: no feature moves.
        case substitution
        case insertion, deletion
        /// Adjacent deleted and inserted bases of different lengths in one read: one length-changing `Replace`.
        case replacement
    }
    public enum Ineligibility: String, Codable, Sendable, CaseIterable {
        case ambiguousBase, ambiguousPlacement, crossesOrigin, insufficientCoverage
        public var explanation: String {
            switch self {
            case .ambiguousBase: return "The read shows an ambiguous base; only A, C, G and T are written."
            case .ambiguousPlacement: return "Only reads with more than one equally good placement show it."
            case .crossesOrigin: return "It crosses the circular origin, or could sit on either side of it; use Set Origin first."
            case .insufficientCoverage: return "No supporting read spans the whole change and its flanking bases."
            }
        }
    }

    /// Position in `ChangeReview.proposals`, which are in reference order.
    public let id: Int
    public let kind: Kind
    /// Replaced reference bases, zero-based half-open; empty at the bond of an insertion. Only an ineligible
    /// origin-crossing change has an upper bound beyond the reference length.
    public let range: Range<Int>
    public let referenceBases: String
    /// Canonical replacement bases: for an indel, those of its leftmost equivalent placement.
    public let replacement: String
    /// Reference bases spanned by every equivalent placement (the repeat an indel can slide across);
    /// `range` for substitutions and replacements. Coverage and contradiction are judged over it.
    public let window: Range<Int>
    /// Whether any supporting read showed it at another placement or spelling before normalization.
    public let canonicalized: Bool
    /// Counted reads containing exactly this change.
    public let support: [ChangeSupport]
    /// Counted covering reads that show the reference allele (contradiction).
    public let opposition: [ReadRef]
    /// Counted covering reads that show a different change here.
    public let differing: [ReadRef]
    /// Counted covering reads with ambiguous bases here (or an ambiguous reference allele); they neither
    /// support nor contradict.
    public let ambiguous: [ReadRef]
    /// Counted reads that do not span the window (and an inserting change's flanking bases). Never opposition.
    public let notCovering: [ReadRef]
    /// Reads with this change that are not counted (non-unique placement).
    public let excludedSupport: [ChangeSupport]
    public let ineligibility: [Ineligibility]
    /// Other proposals whose windows overlap this one, eligible or not.
    public let overlapping: [Int]
    /// Eligible proposals that cannot be staged with this one: their windows overlap and no read shows both.
    public let incompatible: [Int]
    /// Conflict group, set only on eligible proposals with an incompatible eligible alternative.
    public let conflict: Int?
    /// A supporting read's placement search was capped or unproven; show its warning.
    public let placementSearchLimited: Bool
    /// The change in one-based terms, for example "C→T at 1,204" or "Deletion of 2 bp at 501–502".
    public let title: String
    /// For example "3 of 3 reads" or "2 of 3 reads, 1 opposes".
    public let evidence: String

    public var summary: String { "\(title) · \(evidence)" }
    public var isEligible: Bool { ineligibility.isEmpty }
    /// Counted reads spanning the change.
    public var coverage: Int { support.count + opposition.count + differing.count + ambiguous.count }
    public var isUnanimous: Bool { !support.isEmpty && support.count == coverage }
    /// The engine primitive in reference (predecessor) coordinates.
    public var edit: DNAPrimitive { .replace(start: range.lowerBound, end: range.upperBound, bases: replacement) }
}

/// Eligible proposals linked by incompatibility (`ChangeProposal.incompatible`). Nothing in a conflict is
/// staged without an explicit choice.
public struct ChangeConflict: Identifiable, Sendable, Equatable {
    public let id: Int
    /// Proposal IDs in position order.
    public let alternatives: [Int]
    public let window: Range<Int>
    public let summary: String
}

/// Aggregated "accept change" review for one reference snapshot. Pure analysis; it never writes DNA.
///
/// Each counted read contributes its discrepancies in reference coordinates:
/// - Every paired mismatch is a single-base substitution, including one that replaces an ambiguous
///   reference base. Adjacent substitutions become one proposal only when every read has the same status
///   at both bases (the same supporting reads, opposition and so on) and no read inserts between them.
/// - A run of unpaired columns (deleted and/or inserted bases) loses the bases it shares with the
///   reference at either end. Equal lengths become per-base substitutions; otherwise it is a deletion, an
///   insertion or, when both remain, one length-changing replacement.
/// - Indels are left-normalized through bases the read itself shows unchanged, never across bond 0, so
///   reads that place one gap differently in a repeat support the same change.
/// A partial read's ends beyond its first and last paired bases are not evidence: missing coverage is
/// not a deletion. A read's status for a change it does not show is judged over the change's window:
/// any of its own changes there makes it differ (or ambiguous, with ambiguous bases); otherwise it
/// contradicts with the reference allele.
public struct ChangeReview: Sendable {
    public struct Read: Sendable, Identifiable, Equatable {
        public enum Exclusion: String, Codable, Sendable {
            case notPlaced, ambiguousPlacement
            public var explanation: String {
                self == .notPlaced ? "Not placed on the reference." : "More than one equally good placement; not counted."
            }
        }
        public let id: String
        public let name: String
        public let orientation: QueryOrientation
        public let intent: ComparisonIntent
        /// Excluded reads neither support nor contradict anything.
        public let exclusion: Exclusion?
        public let placementSearchLimited: Bool
        /// Query bases at a partial read's ends, beyond its first and last paired bases.
        public let unanchoredBases: Int
        public var isCounted: Bool { exclusion == nil }
        public var ref: ReadRef { ReadRef(id: id, name: name) }
    }

    public let reference: ComparisonInput
    public let comparisons: [SequenceComparison]
    /// One per comparison, in input order.
    public let reads: [Read]
    /// Ordered by position.
    public let proposals: [ChangeProposal]
    public let conflicts: [ChangeConflict]

    public var excludedReads: [Read] { reads.filter { !$0.isCounted } }
    /// Eligible proposals without alternatives, for an "accept all uncontested" action. Never preselected.
    public var unconflictedEligible: [Int] { proposals.filter { $0.isEligible && $0.conflict == nil }.map(\.id) }

    public init(alignment: MultipleAlignment) throws { try self.init(comparisons: alignment.comparisons) }

    public init(comparisons: [SequenceComparison]) throws {
        guard let reference = comparisons.first?.reference, comparisons.count <= MultipleAlignment.maximumQueries else {
            throw SeqDeckError.message("Review changes from 1–\(MultipleAlignment.maximumQueries) reads of one reference.")
        }
        guard comparisons.allSatisfy({ $0.reference.id == reference.id && $0.reference.sha256 == reference.sha256 && $0.reference.topology == reference.topology }) else {
            throw SeqDeckError.message("Accepting changes requires one shared reference snapshot.")
        }
        guard Set(comparisons.map(\.query.id)).count == comparisons.count else {
            throw SeqDeckError.message("Each read in a change review needs its own identity.")
        }
        let r = Array(reference.bases.utf8), n = r.count, circular = reference.topology == .circular
        guard n > 0 else { throw SeqDeckError.message("The reference has no bases.") }

        var reads = [Read](), evidence = [Evidence]()
        for comparison in comparisons {
            try Task.checkCancellation()
            let (read, found) = try Self.extract(comparison, reference: r, circular: circular)
            reads.append(read); evidence.append(found)
        }
        var shapes = [Key: Shape]()
        for found in evidence { for key in found.changes.keys where shapes[key] == nil { shapes[key] = Self.shape(key, reference: r, circular: circular) } }
        let keys = shapes.keys.sorted(by: Key.precedes)

        // Each read's own changes on the half-step line (base i at 2i+1, bond j at 2j): 1, or 2 with ambiguous bases.
        let line = circular ? 2 * n : 2 * n + 1
        func slot(_ x: Int) -> Int { circular ? x % line : x }
        let marks = evidence.map { found -> [UInt8] in
            guard !found.changes.isEmpty else { return [] }
            var marks = [UInt8](repeating: 0, count: line)
            for key in found.changes.keys {
                let extent = shapes[key]!.extent, value: UInt8 = key.replacement.allSatisfy(DNAAlphabet.isDefinite) ? 1 : 2
                for x in extent { marks[slot(x)] = max(marks[slot(x)], value) }
            }
            return marks
        }

        // Every read's status for every change.
        var table = [[Status]](), supportCovers = [Bool]()
        table.reserveCapacity(keys.count)
        for (index, key) in keys.enumerated() {
            if index & 255 == 0 { try Task.checkCancellation() }
            let shape = shapes[key]!
            var row = [Status](repeating: .absent, count: reads.count), covered = false
            for (i, read) in reads.enumerated() where read.exclusion != .notPlaced {
                let found = evidence[i]
                if found.changes[key] != nil {
                    if read.isCounted {
                        row[i] = .support
                        covered = covered || Self.covers(found, read: read, shape: shape, length: n, circular: circular)
                    } else { row[i] = .excludedSupport }
                    continue
                }
                guard read.isCounted else { continue }
                guard Self.covers(found, read: read, shape: shape, length: n, circular: circular) else { row[i] = .notCovering; continue }
                var hit: UInt8 = 0
                if !marks[i].isEmpty { for x in shape.extent where hit < 2 { hit = max(hit, marks[i][slot(x)]) } }
                switch hit {
                case 0: row[i] = shape.window.allSatisfy({ DNAAlphabet.isDefinite(r[$0 % n]) }) ? .opposes : .ambiguous
                case 1: row[i] = .differs
                default: row[i] = .ambiguous
                }
            }
            table.append(row); supportCovers.append(covered)
        }
        let ineligibility = keys.indices.map { index -> [ChangeProposal.Ineligibility] in
            var reasons = [ChangeProposal.Ineligibility]()
            let supported = table[index].contains(.support)
            if !keys[index].replacement.allSatisfy(DNAAlphabet.isDefinite) { reasons.append(.ambiguousBase) }
            if !supported { reasons.append(.ambiguousPlacement) }
            if shapes[keys[index]]!.crossesOrigin { reasons.append(.crossesOrigin) }
            if supported && !supportCovers[index] { reasons.append(.insufficientCoverage) }
            return reasons
        }

        // Merge adjacent single-base substitutions with identical evidence. An equal-length `Replace` moves
        // no feature, so merging changes only how the review groups them. Never across an inserting bond.
        var insertionBonds = Set<Int>()
        for found in evidence { insertionBonds.formUnion(found.insertions.keys) }
        var substitutionsAt = [Int: [Int]]()
        for (index, key) in keys.enumerated() where shapes[key]!.kind == .substitution { substitutionsAt[key.start, default: []].append(index) }
        var consumed = [Bool](repeating: false, count: keys.count), groups = [[Int]]()
        for index in keys.indices where !consumed[index] {
            consumed[index] = true
            var group = [index]
            if shapes[keys[index]]!.kind == .substitution {
                var end = keys[index].end
                while end < n, !insertionBonds.contains(end), let next = substitutionsAt[end]?.first(where: {
                    !consumed[$0] && table[$0] == table[index] && ineligibility[$0] == ineligibility[index]
                }) {
                    consumed[next] = true; group.append(next); end += 1
                }
            }
            groups.append(group)
        }

        struct Draft {
            let key: Key, shape: Shape, row: [Status], reasons: [ChangeProposal.Ineligibility]
            let support: [ChangeSupport], excluded: [ChangeSupport]
        }
        var drafts = groups.map { group -> Draft in
            let first = keys[group[0]], last = keys[group.last!]
            let key = group.count == 1 ? first : Key(start: first.start, end: last.end, replacement: group.flatMap { keys[$0].replacement })
            let shape = group.count == 1 ? shapes[first]! : Shape(kind: .substitution, window: key.start..<key.end, crossesOrigin: false)
            let row = table[group[0]]
            func merged(_ row: Int) -> ChangeSupport {
                let parts = group.map { evidence[row].changes[keys[$0]]! }
                return ChangeSupport(read: parts[0].read,
                                     queryRange: parts.map(\.queryRange.lowerBound).min()!..<parts.map(\.queryRange.upperBound).max()!,
                                     placedRange: parts.map(\.placedRange.lowerBound).min()!..<parts.map(\.placedRange.upperBound).max()!,
                                     canonicalized: parts.contains(where: \.canonicalized))
            }
            return Draft(key: key, shape: shape, row: row, reasons: ineligibility[group[0]],
                         support: row.indices.filter { row[$0] == .support }.map(merged),
                         excluded: row.indices.filter { row[$0] == .excludedSupport }.map(merged))
        }
        drafts.sort { Key.precedes($0.key, $1.key) }

        // Overlapping windows. Eligible changes one read shows together, with disjoint footprints, are
        // compatible; any other overlapping eligible pair is incompatible and joins a conflict.
        var spans = drafts.indices.map { (extent: drafts[$0].shape.extent, index: $0) }
        if circular { for (index, draft) in drafts.enumerated() where draft.shape.extent.upperBound >= 2 * n {
            spans.append(((draft.shape.extent.lowerBound - 2 * n)...(draft.shape.extent.upperBound - 2 * n), index))
        } }
        spans.sort { ($0.extent.lowerBound, $0.extent.upperBound, $0.index) < ($1.extent.lowerBound, $1.extent.upperBound, $1.index) }
        let supporters = drafts.map { draft in Set(draft.row.indices.filter { draft.row[$0] == .support }) }
        var overlapping = [Set<Int>](repeating: [], count: drafts.count), incompatible = overlapping
        var parent = Array(drafts.indices)
        func root(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        for (i, item) in spans.enumerated() {
            var j = i + 1
            while j < spans.count && spans[j].extent.lowerBound <= item.extent.upperBound {
                let a = item.index, b = spans[j].index
                j += 1
                guard a != b else { continue }
                overlapping[a].insert(b); overlapping[b].insert(a)
                guard drafts[a].reasons.isEmpty && drafts[b].reasons.isEmpty else { continue }
                let together = !supporters[a].isDisjoint(with: supporters[b]) && !drafts[a].key.footprint.overlaps(drafts[b].key.footprint)
                if !together { incompatible[a].insert(b); incompatible[b].insert(a); parent[root(a)] = root(b) }
            }
        }
        var members = [Int: [Int]]()
        for index in drafts.indices where !incompatible[index].isEmpty { members[root(index), default: []].append(index) }
        let groupsInOrder = members.values.map { $0.sorted() }.sorted { $0[0] < $1[0] }
        var conflictOf = [Int: Int]()
        for (id, group) in groupsInOrder.enumerated() { for member in group { conflictOf[member] = id } }

        let proposals = drafts.enumerated().map { index, draft -> ChangeProposal in
            let key = draft.key, range = key.start..<key.end
            let referenceBases = String(decoding: range.map { r[$0 % n] }, as: UTF8.self)
            let replacement = String(decoding: key.replacement, as: UTF8.self)
            func refs(_ status: Status) -> [ReadRef] { draft.row.indices.filter { draft.row[$0] == status }.map { reads[$0].ref } }
            let opposition = refs(.opposes), differing = refs(.differs), ambiguous = refs(.ambiguous)
            return ChangeProposal(id: index, kind: draft.shape.kind, range: range, referenceBases: referenceBases, replacement: replacement,
                window: draft.shape.window, canonicalized: (draft.support + draft.excluded).contains(where: \.canonicalized),
                support: draft.support, opposition: opposition, differing: differing, ambiguous: ambiguous, notCovering: refs(.notCovering),
                excludedSupport: draft.excluded, ineligibility: draft.reasons, overlapping: overlapping[index].sorted(),
                incompatible: incompatible[index].sorted(), conflict: conflictOf[index],
                placementSearchLimited: supporters[index].contains { reads[$0].placementSearchLimited },
                title: ChangeText.change(kind: draft.shape.kind, range: range, referenceBases: referenceBases, replacement: replacement, length: n),
                evidence: ChangeText.evidence(support: draft.support.count, opposition: opposition.count, differing: differing.count,
                                              ambiguous: ambiguous.count, excluded: draft.excluded.count))
        }
        let conflicts = groupsInOrder.enumerated().map { id, group in
            let window = group.map { proposals[$0].window.lowerBound }.min()!..<group.map { proposals[$0].window.upperBound }.max()!
            return ChangeConflict(id: id, alternatives: group, window: window,
                                  summary: "\(group.count) alternatives \(ChangeText.place(window, insertion: window.isEmpty, length: n))")
        }
        self.reference = reference; self.comparisons = comparisons; self.reads = reads
        self.proposals = proposals; self.conflicts = conflicts
    }

    /// Compares the same reads, with their own intents, against a new reference (for example the version
    /// created by accepting changes).
    public static func rerun(_ comparisons: [SequenceComparison], against reference: ComparisonInput) throws -> [SequenceComparison] {
        try comparisons.map { try ComparisonEngine.compare(reference: reference, query: $0.query, intent: $0.intent) }
    }

    /// The review of the same reads against a new reference snapshot.
    public func rerun(against reference: ComparisonInput) throws -> ChangeReview {
        try ChangeReview(comparisons: Self.rerun(comparisons, against: reference))
    }

    // MARK: - Evidence

    /// Canonical change: replace reference `start..<end` (unwrapped) with `replacement`.
    struct Key: Hashable {
        let start: Int, end: Int, replacement: [UInt8]
        static func precedes(_ a: Key, _ b: Key) -> Bool {
            if a.start != b.start { return a.start < b.start }
            if a.end != b.end { return a.end < b.end }
            return a.replacement.lexicographicallyPrecedes(b.replacement)
        }
        /// Half-step footprint of the edit itself: touching edits do not overlap.
        var footprint: ClosedRange<Int> { start == end ? (2 * start)...(2 * start) : (2 * start + 1)...(2 * end - 1) }
    }
    struct Shape {
        let kind: ChangeProposal.Kind
        let window: Range<Int>
        let crossesOrigin: Bool
        /// Half-step extent judged for overlap and contradiction: the window's bases, plus the bonds at its
        /// edges for changes that insert text.
        var extent: ClosedRange<Int> {
            switch kind {
            case .substitution, .deletion: return (2 * window.lowerBound + 1)...(2 * window.upperBound - 1)
            case .insertion, .replacement: return (2 * window.lowerBound)...(2 * window.upperBound)
            }
        }
    }
    enum Status: UInt8 { case absent, support, excludedSupport, opposes, differs, ambiguous, notCovering }
    /// One read's view in reference coordinates, after canonicalizing its own events.
    struct Evidence {
        /// Per reference position: the read base, `MultipleAlignment.gap`, or 0 when not covered.
        var cells: [UInt8]
        /// Inserted bases by bond (modulo the length on a circle).
        var insertions: [Int: [UInt8]]
        var changes: [Key: ChangeSupport]
    }

    private static func extract(_ comparison: SequenceComparison, reference r: [UInt8], circular: Bool) throws -> (Read, Evidence) {
        let n = r.count, gap = MultipleAlignment.gap
        let exclusion: Read.Exclusion? = !comparison.placed ? .notPlaced : comparison.alternativePlacements > 0 ? .ambiguousPlacement : nil
        var columns = comparison.columns, unanchored = 0
        for column in columns {
            let position = column.referencePosition
            guard column.referenceBoundary >= 0, column.referenceBoundary <= (circular ? n - 1 : n),
                  (position == nil) == (column.referenceBase == nil), (column.queryPosition == nil) == (column.queryBase == nil),
                  position != nil || column.queryBase != nil, position.map({ $0 >= 0 && $0 < n && r[$0] == column.referenceBase }) ?? true else {
                throw SeqDeckError.message("The alignment of ‘\(comparison.query.name)’ does not match the reference.")
            }
        }
        let paired = { (column: AlignmentColumn) in column.referenceBase != nil && column.queryBase != nil }
        if comparison.intent == .partial {
            if let first = columns.firstIndex(where: paired), let last = columns.lastIndex(where: paired) {
                unanchored = columns[..<first].filter { $0.queryBase != nil }.count + columns[(last + 1)...].filter { $0.queryBase != nil }.count
                columns = Array(columns[first...last])
            } else {
                unanchored = columns.filter { $0.queryBase != nil }.count; columns = []
            }
        } else if circular, let start = columns.firstIndex(where: { paired($0) && $0.referenceBase == $0.queryBase }) {
            // A full lap starts at an arbitrary bond; start at a match so no event wraps the list.
            columns = Array(columns[start...] + columns[..<start])
        }
        let read = Read(id: comparison.query.id, name: comparison.query.name, orientation: comparison.orientation, intent: comparison.intent,
                        exclusion: exclusion, placementSearchLimited: comparison.placementSearchLimited, unanchoredBases: unanchored)
        var evidence = Evidence(cells: [UInt8](repeating: 0, count: n), insertions: [:], changes: [:])
        guard exclusion != .notPlaced else { return (read, evidence) }
        for column in columns {
            if let position = column.referencePosition { evidence.cells[position] = column.queryBase ?? gap }
            else { evidence.insertions[column.referenceBoundary, default: []].append(column.queryBase!) }
        }

        let reverse = comparison.orientation == .reverse
        /// Original query bond after an oriented query base.
        func bondAfter(_ position: Int) -> Int { reverse ? position : position + 1 }
        /// Original query bond before oriented column `index`, for a deletion without query bases.
        func bondBefore(_ index: Int) -> Int {
            for j in stride(from: index - 1, through: 0, by: -1) { if let p = columns[j].queryPosition { return bondAfter(p) } }
            for j in index..<columns.count { if let p = columns[j].queryPosition { return reverse ? p + 1 : p } }
            return 0
        }
        var i = 0
        while i < columns.count {
            let column = columns[i]
            if paired(column) {
                if column.referenceBase != column.queryBase, let p = column.referencePosition, let q = column.queryPosition {
                    evidence.changes[Key(start: p, end: p + 1, replacement: [column.queryBase!])] =
                        ChangeSupport(read: read.ref, queryRange: q..<(q + 1), placedRange: p..<(p + 1), canonicalized: false)
                }
                i += 1; continue
            }
            let start = i
            while i < columns.count && !paired(columns[i]) { i += 1 }
            let block = columns[start..<i]
            let a0 = block.first!.referenceBoundary, k0 = block.filter { $0.referenceBase != nil }.count
            let s0 = block.compactMap(\.queryBase), q0 = block.compactMap(\.queryPosition)
            for column in block where column.referencePosition == nil { evidence.insertions[column.referenceBoundary] = nil }
            // Drop the bases the block shares with the reference, trailing first.
            var lead = 0, trail = 0, k = k0
            while k > 0, lead + trail < s0.count, r[(a0 + lead + k - 1) % n] == s0[s0.count - 1 - trail] { k -= 1; trail += 1 }
            while k > 0, lead + trail < s0.count, r[(a0 + lead) % n] == s0[lead] { k -= 1; lead += 1 }
            var inserted = Array(s0[lead..<(s0.count - trail)])
            let queries = q0[lead..<(q0.count - trail)]
            if k == inserted.count {
                // Equal lengths: the read shows these bases in place, so they are substitutions.
                for offset in 0..<k0 { evidence.cells[(a0 + offset) % n] = s0[offset] }
                for offset in 0..<k0 where s0[offset] != r[(a0 + offset) % n] {
                    let p = (a0 + offset) % n, q = q0[offset]
                    evidence.changes[Key(start: p, end: p + 1, replacement: [s0[offset]])] =
                        ChangeSupport(read: read.ref, queryRange: q..<(q + 1), placedRange: a0..<(a0 + k0), canonicalized: true)
                }
                continue
            }
            for offset in 0..<k0 { evidence.cells[(a0 + offset) % n] = offset >= lead && offset < lead + k ? gap : r[(a0 + offset) % n] }
            var a = a0 + lead
            if circular && a >= n { a -= n }
            if !inserted.isEmpty { evidence.insertions[a] = inserted }
            if !(circular && a + k > n) {
                // Slide left only through bases this read shows unchanged, with nothing inserted between,
                // so an indel never merges into or crosses the read's own neighbouring changes.
                if inserted.isEmpty {
                    while a > 0, r[a - 1] == r[a + k - 1], evidence.cells[a - 1] == r[a - 1], evidence.insertions[a] == nil {
                        evidence.cells[a - 1] = gap; evidence.cells[a + k - 1] = r[a + k - 1]; a -= 1
                    }
                } else if k == 0 {
                    while a > 0, r[a - 1] == inserted.last!, evidence.cells[a - 1] == r[a - 1], evidence.insertions[a - 1] == nil {
                        evidence.insertions[a] = nil
                        inserted = [r[a - 1]] + inserted.dropLast(); a -= 1
                        evidence.insertions[a] = inserted
                    }
                }
            }
            let queryRange: Range<Int>
            if let low = queries.min(), let high = queries.max() { queryRange = low..<(high + 1) }
            else { let b = lead > 0 ? bondAfter(q0[lead - 1]) : bondBefore(start); queryRange = b..<b }
            let key = Key(start: a, end: a + k, replacement: inserted)
            evidence.changes[key] = ChangeSupport(read: read.ref, queryRange: queryRange, placedRange: a0..<(a0 + k0),
                                                  canonicalized: a != a0 || k != k0 || inserted != s0)
        }
        return (read, evidence)
    }

    /// Equivalent placements of a canonical change in the reference alone. An indel whose placements could
    /// slide across a circular origin, or a change spanning it, crosses the origin.
    static func shape(_ key: Key, reference r: [UInt8], circular: Bool) -> Shape {
        let n = r.count, a = key.start, k = key.end - key.start, s = key.replacement
        let kind: ChangeProposal.Kind = k == 0 ? .insertion : s.isEmpty ? .deletion : s.count == k ? .substitution : .replacement
        guard !(circular && key.end > n) else { return Shape(kind: kind, window: a..<key.end, crossesOrigin: true) }
        switch kind {
        case .deletion:
            var left = a, right = a
            while left > 0 && r[left - 1] == r[left + k - 1] { left -= 1 }
            while right + k < n && r[right] == r[right + k] { right += 1 }
            let crosses = circular && k < n && ((left == 0 && r[n - 1] == r[k - 1]) || (right + k == n && r[right] == r[0]))
            return Shape(kind: kind, window: left..<(right + k), crossesOrigin: crosses)
        case .insertion:
            var left = a, leftBases = s, right = a, rightBases = s
            while left > 0 && r[left - 1] == leftBases.last! { leftBases = [r[left - 1]] + leftBases.dropLast(); left -= 1 }
            while right < n && r[right] == rightBases.first! { rightBases = Array(rightBases.dropFirst()) + [r[right]]; right += 1 }
            // On a circle bond n is bond 0: reaching it from the left, or sliding left from 0, wraps.
            let crosses = circular && ((left == 0 && r[n - 1] == leftBases.last!) || right == n)
            return Shape(kind: kind, window: left..<right, crossesOrigin: crosses)
        case .substitution, .replacement:
            return Shape(kind: kind, window: a..<key.end, crossesOrigin: false)
        }
    }

    /// Whether a read spans the window, plus both flanking bases when the change inserts text.
    private static func covers(_ evidence: Evidence, read: Read, shape: Shape, length n: Int, circular: Bool) -> Bool {
        let window = shape.window
        let span = shape.kind == .insertion || shape.kind == .replacement ? (window.lowerBound - 1)..<(window.upperBound + 1) : window
        return span.allSatisfy { position in
            if circular { return evidence.cells[(position % n + n) % n] != 0 }
            // A whole-sequence read claims the molecule's ends; a partial read cannot.
            guard position >= 0 && position < n else { return read.intent == .whole }
            return evidence.cells[position] != 0
        }
    }
}

extension DNAAlphabet {
    /// A, C, G or T.
    static func isDefinite(_ base: UInt8) -> Bool { base == 65 || base == 67 || base == 71 || base == 84 }
}

/// One-based review text. Positions wrap on a circle only for (ineligible) origin-crossing changes.
enum ChangeText {
    static let shownBases = 10
    static func base(_ position: Int, length n: Int) -> String { ((position % n + n) % n + 1).formatted() }
    static func place(_ range: Range<Int>, insertion: Bool, length n: Int) -> String {
        if insertion { return range.lowerBound == 0 ? "before 1" : "after \(base(range.lowerBound - 1, length: n))" }
        return range.count == 1 ? "at \(base(range.lowerBound, length: n))"
            : "at \(base(range.lowerBound, length: n))–\(base(range.upperBound - 1, length: n))"
    }
    static func change(kind: ChangeProposal.Kind, range: Range<Int>, referenceBases: String, replacement: String, length n: Int) -> String {
        let k = range.count, m = replacement.utf8.count
        let place = place(range, insertion: kind == .insertion, length: n)
        let short = k <= shownBases && m <= shownBases
        switch kind {
        case .substitution: return short ? "\(referenceBases)→\(replacement) \(place)" : "Substitution of \(k.formatted()) bp \(place)"
        case .insertion: return short ? "Insertion of \(replacement) \(place)" : "Insertion of \(m.formatted()) bp \(place)"
        case .deletion: return "Deletion of \(k.formatted()) bp \(place)"
        case .replacement: return short ? "\(referenceBases)→\(replacement) \(place)" : "Replacement of \(k.formatted()) bp \(place) with \(m.formatted()) bp"
        }
    }
    static func evidence(support: Int, opposition o: Int, differing d: Int, ambiguous u: Int, excluded e: Int) -> String {
        let coverage = support + o + d + u
        var text = "\(support.formatted()) of \(coverage.formatted()) read\(coverage == 1 ? "" : "s")"
        if o > 0 { text += ", \(o.formatted()) oppose\(o == 1 ? "s" : "")" }
        if d > 0 { text += ", \(d.formatted()) differ\(d == 1 ? "s" : "")" }
        if u > 0 { text += ", \(u.formatted()) ambiguous" }
        if e > 0 { text += ", \(e.formatted()) excluded" }
        return text
    }
}
