import Foundation

// Comparison inputs, alignment selections and the differences report.
// Read-only analysis helpers; nothing here touches Repository.

extension ComparisonInput {
    public static let maximumBases = 100_000
    public static let maximumQueries = MultipleAlignment.maximumQueries

    /// Queries typed or pasted as FASTA, GenBank or bare DNA. Validation is as strict as
    /// file import: whitespace is ignored, but digits, gaps, RNA and protein symbols are
    /// rejected rather than stripped. Bare DNA becomes one query called `name`.
    public static func pasted(_ text: String, name: String = "Pasted sequence") throws -> [ComparisonInput] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SeqDeckError.message("Paste a FASTA record or a DNA sequence.") }
        let checksum = Self.checksum(Data(text.utf8))
        let sequences: [(name: String, bases: String, topology: Topology)]
        if trimmed.hasPrefix(">") {
            sequences = try FASTA.parse(trimmed).map { ($0.name, $0.bases, .unknown) }
        } else if trimmed.hasPrefix("LOCUS ") {
            sequences = try GenBank.parse(trimmed).map { ($0.name, $0.bases, $0.topology) }
        } else {
            let alphabet = Set("ACGTRYSWKMBDHVN".utf8)
            var bases = [UInt8](), line = 1, column = 0
            for scalar in trimmed.unicodeScalars {
                if scalar == "\n" { line += 1; column = 0; continue }
                column += 1
                if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
                let value = scalar.value, upper = value >= 97 && value <= 122 ? value - 32 : value
                guard upper < 128, alphabet.contains(UInt8(upper)) else {
                    let shown = scalar.properties.isWhitespace ? "U+\(String(value, radix: 16, uppercase: true))" : String(scalar)
                    throw SeqDeckError.message("‘\(shown)’ on line \(line), column \(column) is not a DNA letter. Use IUPAC DNA (ACGTRYSWKMBDHVN), or paste FASTA starting with “>”. RNA, gaps, digits and protein symbols are not accepted.")
                }
                bases.append(UInt8(upper))
            }
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
            sequences = [(label.isEmpty ? "Pasted sequence" : label, String(decoding: bases, as: UTF8.self), .unknown)]
        }
        guard sequences.count <= maximumQueries else { throw SeqDeckError.message("Compare at most \(maximumQueries) sequences in one session.") }
        return try sequences.enumerated().map { ordinal, sequence in
            guard !sequence.bases.isEmpty else { throw SeqDeckError.message("‘\(sequence.name)’ has no sequence.") }
            guard sequence.bases.utf8.count <= maximumBases else {
                throw SeqDeckError.message("‘\(sequence.name)’ has \(sequence.bases.utf8.count.formatted()) bases; comparison accepts at most \(maximumBases.formatted()).")
            }
            return ComparisonInput(name: sequence.name, bases: sequence.bases, topology: sequence.topology,
                                   source: "Pasted text · record \(ordinal + 1)", sourceSHA256: checksum)
        }
    }
}

/// Reference bases standing for alignment columns. An insertion has no reference base,
/// so it stands for the two bases flanking its bond (one at a linear end).
public enum ComparisonReferenceSpan {
    public static func region(bond: Int, length n: Int, circular: Bool) -> SequenceRegion? {
        guard n > 0, bond >= 0, bond <= n else { return nil }
        if circular { return SequenceRegion(start: (bond - 1 + n) % n, count: min(2, n), length: n, circular: true) }
        if bond == 0 { return SequenceRegion(start: 0, count: 1, length: n, circular: false) }
        if bond == n { return SequenceRegion(start: n - 1, count: 1, length: n, circular: false) }
        return SequenceRegion(start: bond - 1, count: 2, length: n, circular: false)
    }
}

extension MultipleAlignment {
    /// The reference region covered by a column range: its reference bases, or the
    /// flanking bases of the bond when every column is an insertion column.
    public func referenceRegion(columns range: Range<Int>) -> SequenceRegion? {
        let range = range.clamped(to: columns.indices)
        guard !range.isEmpty else { return nil }
        let n = reference.bases.utf8.count, circular = reference.topology == .circular
        let positions = columns[range].compactMap(\.referencePosition)
        // Columns follow bond order, so reference positions only increase.
        if let first = positions.first, let last = positions.last {
            return SequenceRegion(start: first, count: last - first + 1, length: n, circular: false)
        }
        return ComparisonReferenceSpan.region(bond: columns[range.lowerBound].referenceBoundary, length: n, circular: circular)
    }
}

extension SequenceComparison {
    /// The reference region covered by pairwise columns, in traversal order (it may cross
    /// a circular origin), or the bond's flanking bases for insertion-only columns.
    public func referenceRegion(columns range: Range<Int>) -> SequenceRegion? {
        let range = range.clamped(to: columns.indices)
        guard !range.isEmpty else { return nil }
        let n = reference.bases.utf8.count, circular = reference.topology == .circular
        let positions = columns[range].compactMap(\.referencePosition)
        if let first = positions.first, let last = positions.last {
            let count = circular ? (last - first + n) % n + 1 : last - first + 1
            return SequenceRegion(start: first, count: count, length: n, circular: circular)
        }
        return ComparisonReferenceSpan.region(bond: columns[range.lowerBound].referenceBoundary, length: n, circular: circular)
    }

    /// One-based reference text for columns: a base, a span in traversal order, or an
    /// insertion bond (`1100|1101`, `N|1`, `before 1`, `after N`).
    public func referenceText(columns range: Range<Int>) -> String {
        let slice = columns[range.clamped(to: columns.indices)], n = reference.bases.utf8.count
        let positions = slice.compactMap(\.referencePosition)
        if let first = positions.first, let last = positions.last { return first == last ? "\(first + 1)" : "\(first + 1)-\(last + 1)" }
        let bond = slice.first?.referenceBoundary ?? 0
        if bond == 0 { return reference.topology == .circular ? "\(n)|1" : "before 1" }
        return bond == n ? "after \(n)" : "\(bond)|\(bond + 1)"
    }

    /// One-based original query positions (descending for a reverse-complement read).
    public func queryText(columns range: Range<Int>) -> String {
        let positions = columns[range.clamped(to: columns.indices)].compactMap(\.queryPosition)
        guard let first = positions.first, let last = positions.last else { return "-" }
        return first == last ? "\(first + 1)" : "\(first + 1)-\(last + 1)"
    }
}

/// Tab-separated differences with their predicted protein effects. One line per
/// discrepancy event; several overlapping CDS are joined with "; ".
public enum ComparisonReport {
    public static let header = ["Query", "Event", "Kind", "Reference", "Query position", "Affected bases",
                                "Reference bases", "Query bases", "CDS", "Protein effect", "Effect kind", "Note"]

    public static func differencesTSV(_ items: [(comparison: SequenceComparison, translation: AlignmentTranslation?)],
                                      codingOnly: Bool = false) -> String {
        var lines = [header.joined(separator: "\t")]
        for (comparison, translation) in items {
            for (index, event) in comparison.differences.enumerated() {
                let effects = translation?.consequences(for: event.id) ?? []
                if codingOnly && effects.isEmpty { continue }
                let slice = comparison.columns[event.columns]
                let reference = String(decoding: slice.compactMap(\.referenceBase), as: UTF8.self)
                let query = String(decoding: slice.compactMap(\.queryBase), as: UTF8.self)
                let notes = effects.compactMap(\.note)
                let fields = [comparison.query.name, "\(index + 1)", event.kind.rawValue,
                              comparison.referenceText(columns: event.columns), comparison.queryText(columns: event.columns),
                              "\(event.affectedBases)", reference.isEmpty ? "-" : reference, query.isEmpty ? "-" : query,
                              effects.map(\.featureLabel).joined(separator: "; "),
                              translation == nil ? "not analysed" : effects.map(\.notation).joined(separator: "; "),
                              effects.map(\.kind.rawValue).joined(separator: "; "),
                              notes.joined(separator: " ")]
                lines.append(fields.map(clean).joined(separator: "\t"))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func clean(_ field: String) -> String {
        String(field.map { $0 == "\t" || $0 == "\n" || $0 == "\r" ? " " : $0 })
    }
}
