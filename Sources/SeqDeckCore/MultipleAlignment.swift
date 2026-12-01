import Foundation

/// Center-star multiple alignment. Each query is placed on the reference by
/// `ComparisonEngine.compare` (orientation, circular rotation and intent unchanged),
/// then the pairwise paths are merged on reference coordinates. Queries are never
/// aligned to each other, so read-to-read columns are related only through the
/// reference. Read-only analysis; nothing here touches Repository.
///
/// Layout: for each reference bond b (0...N linear, 0..<N circular, 0 = the N|1 bond)
/// an insertion group as wide as the longest insertion any query has at b, then
/// reference base b. Insertions are LEFT-aligned in their group; shorter or absent
/// insertions are padded on the right. A full circular lap that meets its starting
/// bond twice joins the trailing run before the leading run (circular reading order).
/// Columns depend only on the set of queries, never on their order.
public struct MultipleAlignment: Sendable {
    public static let maximumQueries = 32
    /// Row cell inside the row's compared span without a base (deletion or padding).
    public static let gap: UInt8 = 45 // "-"
    /// Row cell a partial read does not cover; never a deletion.
    public static let outside: UInt8 = 32 // " "

    public struct Column: Sendable, Equatable {
        public let referencePosition: Int? // nil in insertion columns
        /// Bond before this column, as in `AlignmentColumn`.
        public let referenceBoundary: Int
        /// Offset within the bond's insertion group; nil for reference columns.
        public let insertionOffset: Int?
        /// Query rows covering the column (bases or gaps, not `outside`).
        public let depth: Int
        /// Equal unambiguous A/C/G/T bases, as in exact agreement.
        public let exact: Int
        public let substitutions: Int
        public let insertions: Int
        public let deletions: Int
        /// Paired bases where either side is an IUPAC ambiguity symbol.
        public let ambiguous: Int
        /// Unique most frequent covering query symbol (gap included); nil on a tie or no depth.
        public let consensus: UInt8?
        public var isInsertion: Bool { referencePosition == nil }
    }
    /// One pairwise discrepancy event in reference and multiple-alignment coordinates.
    public struct Difference: Sendable, Equatable, Identifiable {
        public let id: Int // pairwise ComparisonDifference.id
        public let kind: DifferenceKind
        /// Bond before the event; the insertion bond for insertions.
        public let referenceBoundary: Int
        /// Reference bases spanned (0 for insertions); may cross a circular origin.
        public let referenceLength: Int
        /// Multiple-alignment columns in query traversal order.
        public let columns: [Int]
        public var affectedBases: Int { columns.count }
    }
    public struct Row: Sendable, Identifiable {
        public let id: String
        public let name: String
        public let isReference: Bool
        public let orientation: QueryOrientation
        public let placed: Bool
        /// One cell per column: a base oriented to the reference, `gap` or `outside`.
        public let bases: [UInt8]
        /// Zero-based original input position per column, or -1.
        public let positions: [Int32]
        public let differences: [Difference]
        public func position(at column: Int) -> Int? { positions[column] < 0 ? nil : Int(positions[column]) }
    }

    public let reference: ComparisonInput
    /// Row `i + 1` is `comparisons[i]`; row 0 is the reference.
    public let comparisons: [SequenceComparison]
    public let columns: [Column]
    public let rows: [Row]
    /// Column of each reference position.
    public let referenceColumns: [Int]
    private let groupStarts: [Int], groupWidths: [Int]

    /// Columns of the insertion group at a bond (empty when no query inserts there).
    public func insertionColumns(bond: Int) -> Range<Int> { groupStarts[bond]..<(groupStarts[bond] + groupWidths[bond]) }

    public static func build(reference: ComparisonInput, queries: [ComparisonInput], intent: ComparisonIntent) throws -> MultipleAlignment {
        guard !queries.isEmpty, queries.count <= maximumQueries else {
            throw SeqDeckError.message("Align 1–\(maximumQueries) queries to one reference.")
        }
        var comparisons = [SequenceComparison]()
        for query in queries {
            try Task.checkCancellation()
            comparisons.append(try ComparisonEngine.compare(reference: reference, query: query, intent: intent))
        }
        return try MultipleAlignment(merging: comparisons)
    }

    /// Merges existing pairwise results; they must share one reference snapshot.
    public init(merging comparisons: [SequenceComparison]) throws {
        guard let reference = comparisons.first?.reference, comparisons.count <= Self.maximumQueries else {
            throw SeqDeckError.message("Align 1–\(Self.maximumQueries) queries to one reference.")
        }
        guard comparisons.allSatisfy({ $0.reference.id == reference.id && $0.reference.sha256 == reference.sha256 && $0.reference.topology == reference.topology }) else {
            throw SeqDeckError.message("Multiple alignment requires one shared reference snapshot.")
        }
        let r = Array(reference.bases.utf8), n = r.count, circular = reference.topology == .circular
        guard n > 0, n <= 100_000 else { throw SeqDeckError.message("Comparison requires 1–100,000 reference bases.") }
        let bonds = circular ? n : n + 1

        // Insertion runs per query keyed by bond (pairwise column indices).
        var runs = [[Int: [Int]]](), widths = [Int](repeating: 0, count: bonds)
        for comparison in comparisons {
            try Task.checkCancellation()
            var byBond = [Int: [Int]](), i = 0
            let pairwise = comparison.columns
            while i < pairwise.count {
                guard pairwise[i].referencePosition == nil else { i += 1; continue }
                let start = i, bond = pairwise[i].referenceBoundary
                while i < pairwise.count && pairwise[i].referencePosition == nil { i += 1 }
                guard bond >= 0, bond < bonds else { throw SeqDeckError.message("Alignment bond outside the reference.") }
                // Only a full circular lap revisits a bond; its trailing run precedes the leading one.
                byBond[bond] = Array(start..<i) + (byBond[bond] ?? [])
            }
            for (bond, run) in byBond { widths[bond] = max(widths[bond], run.count) }
            runs.append(byBond)
        }

        var starts = [Int](repeating: 0, count: bonds), referenceColumns = [Int](repeating: 0, count: n), total = 0
        for bond in 0..<bonds {
            starts[bond] = total; total += widths[bond]
            if bond < n { referenceColumns[bond] = total; total += 1 }
        }

        var referenceBases = [UInt8](repeating: Self.gap, count: total), referencePositions = [Int32](repeating: -1, count: total)
        var boundaries = [Int](repeating: 0, count: total), offsets = [Int](repeating: -1, count: total)
        for bond in 0..<bonds {
            for offset in 0..<widths[bond] { boundaries[starts[bond] + offset] = bond; offsets[starts[bond] + offset] = offset }
            if bond < n { let c = referenceColumns[bond]; referenceBases[c] = r[bond]; referencePositions[c] = Int32(bond); boundaries[c] = bond }
        }
        var rows = [Row(id: reference.id, name: reference.name, isReference: true, orientation: .forward, placed: true,
                        bases: referenceBases, positions: referencePositions, differences: [])]
        rows.reserveCapacity(comparisons.count + 1)

        for (index, comparison) in comparisons.enumerated() {
            try Task.checkCancellation()
            let pairwise = comparison.columns
            var mapped = [Int](repeating: 0, count: pairwise.count)
            for (column, item) in pairwise.enumerated() {
                if let position = item.referencePosition {
                    guard position >= 0, position < n else { throw SeqDeckError.message("Alignment position outside the reference.") }
                    mapped[column] = referenceColumns[position]
                }
            }
            for (bond, run) in runs[index] { for (offset, column) in run.enumerated() { mapped[column] = starts[bond] + offset } }
            var bases = [UInt8](repeating: Self.outside, count: total), positions = [Int32](repeating: -1, count: total)
            if let first = mapped.first, let last = mapped.last {
                // Whole intent covers every bond; a partial read covers only its placed span.
                if comparison.intent == .whole { bases = [UInt8](repeating: Self.gap, count: total) }
                else if first <= last { for c in first...last { bases[c] = Self.gap } }
                else { for c in first..<total { bases[c] = Self.gap }; for c in 0...last { bases[c] = Self.gap } }
            }
            for (column, item) in pairwise.enumerated() {
                guard let base = item.queryBase, let position = item.queryPosition else { continue }
                bases[mapped[column]] = base; positions[mapped[column]] = Int32(position)
            }
            let differences = comparison.differences.map { event in
                Difference(id: event.id, kind: event.kind, referenceBoundary: pairwise[event.columns.lowerBound].referenceBoundary,
                           referenceLength: pairwise[event.columns].reduce(0) { $0 + ($1.referencePosition == nil ? 0 : 1) },
                           columns: event.columns.map { mapped[$0] })
            }
            rows.append(Row(id: comparison.query.id, name: comparison.query.name, isReference: false, orientation: comparison.orientation,
                            placed: comparison.placed, bases: bases, positions: positions, differences: differences))
        }

        var columns = [Column](), tally = [Int](repeating: 0, count: 256), touched = [UInt8]()
        let queryCells = rows.dropFirst().map(\.bases)
        columns.reserveCapacity(total)
        for c in 0..<total {
            if c & 4095 == 0 { try Task.checkCancellation() }
            let reference = referenceBases[c], insertion = referencePositions[c] < 0
            var depth = 0, exact = 0, substitutions = 0, insertions = 0, deletions = 0, ambiguous = 0
            for cells in queryCells {
                let cell = cells[c]
                guard cell != Self.outside else { continue }
                depth += 1
                if tally[Int(cell)] == 0 { touched.append(cell) }
                tally[Int(cell)] += 1
                if insertion { if cell != Self.gap { insertions += 1 } }
                else if cell == Self.gap { deletions += 1 }
                else if !Self.unambiguous(reference) || !Self.unambiguous(cell) { ambiguous += 1 }
                else if cell == reference { exact += 1 } else { substitutions += 1 }
            }
            var consensus: UInt8?, best = 0
            for symbol in touched {
                let count = tally[Int(symbol)]
                if count > best { best = count; consensus = symbol } else if count == best { consensus = nil }
                tally[Int(symbol)] = 0
            }
            touched.removeAll(keepingCapacity: true)
            columns.append(Column(referencePosition: insertion ? nil : Int(referencePositions[c]), referenceBoundary: boundaries[c],
                                  insertionOffset: insertion ? offsets[c] : nil, depth: depth, exact: exact, substitutions: substitutions,
                                  insertions: insertions, deletions: deletions, ambiguous: ambiguous, consensus: consensus))
        }
        self.reference = reference; self.comparisons = comparisons; self.columns = columns; self.rows = rows
        self.referenceColumns = referenceColumns; groupStarts = starts; groupWidths = widths
    }

    private static func unambiguous(_ base: UInt8) -> Bool { base == 65 || base == 67 || base == 71 || base == 84 }
}
