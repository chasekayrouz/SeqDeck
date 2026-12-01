import Foundation

// Predicted protein effects of proposed reference edits in the Changes list.

extension ChangeReview {
    /// Protein consequences of each proposal applied alone to the reference CDS annotations, one array per
    /// proposal in `proposals` order (empty outside every CDS). Display only; nothing is stored.
    ///
    /// Each proposal is analyzed by `AlignmentConsequences` as an alignment showing only that change.
    /// Substituted bases combine only with reference bases in their codon,
    /// and an indel is applied alone to the reference CDS. A length-changing replacement is shown as its
    /// paired substitutions followed by the remaining deleted or inserted bases, as an alignment shows it.
    /// A change across a circular origin (never eligible) has none.
    ///
    /// For speed, proposals in single-piece CDSs that lie more than a codon apart share one analysis: no
    /// codon then holds bases of two of them, so each event is assessed exactly as it would be alone.
    public func proteinEffects(features: [SequenceFeature]) throws -> [[ProteinConsequence]] {
        let coding = features.filter { $0.type == "CDS" }
        var effects = [[ProteinConsequence]](repeating: [], count: proposals.count)
        guard !coding.isEmpty else { return effects }
        let r = Array(reference.bases.utf8), n = r.count, circular = reference.topology == .circular
        let pieces = coding.map { $0.location.segments.map(\.range) }
        var batches = [[(proposal: Int, affected: [Int])]](), reaches = [Int](), alone = [(proposal: Int, affected: [Int])]()
        for proposal in proposals where proposal.range.upperBound <= n {
            // Only CDSs reaching the change or its flanking bases can be affected.
            let reach = (proposal.range.lowerBound - 1)..<(proposal.range.upperBound + 1)
            let shifted = circular ? [reach, (reach.lowerBound + n)..<(reach.upperBound + n), (reach.lowerBound - n)..<(reach.upperBound - n)] : [reach]
            let affected = coding.indices.filter { index in pieces[index].contains { piece in shifted.contains(where: piece.overlaps) } }
            guard !affected.isEmpty else { continue }
            // A codon of a joined CDS can span distant bases: such changes are analyzed alone.
            if affected.contains(where: { pieces[$0].count > 1 }) { alone.append((proposal.id, affected)); continue }
            if let batch = reaches.firstIndex(where: { $0 + 6 <= reach.lowerBound }) {
                batches[batch].append((proposal.id, affected)); reaches[batch] = reach.upperBound
            } else {
                batches.append([(proposal.id, affected)]); reaches.append(reach.upperBound)
            }
        }
        for group in batches + alone.map({ [$0] }) {
            try Task.checkCancellation()
            let (comparison, owners) = Self.isolated(group.map { proposals[$0.proposal] }, reference: reference, bases: r, circular: circular)
            let used = Set(group.flatMap(\.affected)).sorted()
            for consequence in try AlignmentConsequences.analyze(comparison, features: used.map { coding[$0] }).consequences {
                if let owner = owners[consequence.differenceID] { effects[owner].append(consequence) }
            }
        }
        return effects
    }

    /// An alignment showing only the given changes on the reference: only their own columns, so no other
    /// reference base is paired and codons fall back to the reference. Returns the owning proposal of each
    /// event (by `ComparisonDifference.id`). Changes are in position order and do not overlap.
    static func isolated(_ changes: [ChangeProposal], reference: ComparisonInput, bases r: [UInt8], circular: Bool) -> (SequenceComparison, [Int: Int]) {
        let n = r.count
        var columns = [AlignmentColumn](), differences = [ComparisonDifference](), owners = [Int: Int]()
        func event(_ kind: DifferenceKind, _ range: Range<Int>, _ owner: Int) {
            differences.append(ComparisonDifference(id: range.lowerBound, kind: kind, columns: range)); owners[range.lowerBound] = owner
        }
        for proposal in changes {
            let a = proposal.range.lowerBound, k = proposal.range.count, s = Array(proposal.replacement.utf8), m = s.count
            let paired = min(k, m), first = columns.count
            for i in 0..<paired {
                columns.append(AlignmentColumn(referencePosition: a + i, queryPosition: i, referenceBoundary: a + i, referenceBase: r[a + i], queryBase: s[i]))
            }
            // Runs of mismatched paired columns are substitution (or ambiguous) events; matching bases are not events.
            var i = first
            while i < first + paired {
                guard columns[i].kind != nil else { i += 1; continue }
                var j = i + 1
                while j < first + paired, columns[j].kind != nil { j += 1 }
                event(columns[i..<j].contains { $0.kind == .ambiguous } ? .ambiguous : .substitution, i..<j, proposal.id)
                i = j
            }
            if k > m {
                let start = columns.count
                for offset in paired..<k {
                    columns.append(AlignmentColumn(referencePosition: a + offset, queryPosition: nil, referenceBoundary: a + offset, referenceBase: r[a + offset], queryBase: nil))
                }
                event(.deletion, start..<columns.count, proposal.id)
            } else if m > k {
                let start = columns.count, bond = circular && a + k == n ? 0 : a + k
                for offset in paired..<m {
                    columns.append(AlignmentColumn(referencePosition: nil, queryPosition: offset, referenceBoundary: bond, referenceBase: nil, queryBase: s[offset]))
                }
                event(.insertion, start..<columns.count, proposal.id)
            }
        }
        let query = ComparisonInput(id: "changes", name: "Proposed changes", bases: changes.map(\.replacement).joined(), source: "Change review")
        let comparison = SequenceComparison(reference: reference, query: query, intent: .partial, orientation: .forward, columns: columns,
                                            differences: differences, editDistance: nil, alignmentCost: nil, alternativePlacements: 0,
                                            placementSearchLimited: false, warning: nil)
        return (comparison, owners)
    }
}
