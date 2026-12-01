import Foundation
import Testing
@testable import SeqDeckCore

/// ADR 0002 "Accept change from a comparison": aggregation, staging and the DNA engine.
struct ChangeAggregationTests {
    let dna = "ACGATAGCCTGCCGATTGAACCTGAGCAGATCCGCTATAACCAGCGCCACTAGACTTAGAATGAGGCGAGCTACTCACGCGTCCACGGTAGCAGGTAA"

    func reference(_ bases: String? = nil, circular: Bool = false) -> ComparisonInput {
        ComparisonInput(id: "reference", name: "Expected", bases: bases ?? dna, topology: circular ? .circular : .linear)
    }
    func edited(_ changes: [(Int, Int, String)], in text: String? = nil) -> String {
        var bases = Array(text ?? dna)
        for (start, end, replacement) in changes.sorted(by: { $0.0 > $1.0 }) { bases.replaceSubrange(start..<end, with: Array(replacement)) }
        return String(bases)
    }
    func compare(_ reference: ComparisonInput, _ reads: [(String, String)], intent: ComparisonIntent = .whole) throws -> [SequenceComparison] {
        try reads.map { try ComparisonEngine.compare(reference: reference, query: ComparisonInput(id: $0.0, name: $0.0, bases: $0.1), intent: intent) }
    }
    /// A pairwise comparison from a gapped alignment ("-" is a gap) that starts at reference `offset`.
    /// The query row is oriented to the reference; `reverse` stores its reverse complement as the read.
    func aligned(_ reference: ComparisonInput, _ alignedReference: String, _ alignedQuery: String, offset: Int = 0, id: String,
                 intent: ComparisonIntent = .whole, reverse: Bool = false, alternatives: Int = 0) -> SequenceComparison {
        let r = Array(reference.bases.utf8), n = r.count, circular = reference.topology == .circular
        let oriented = String(alignedQuery.filter { $0 != "-" })
        let length = oriented.utf8.count
        var columns = [AlignmentColumn](), ri = offset, qi = 0
        for (a, b) in zip(alignedReference.utf8, alignedQuery.utf8) {
            let position = a == 45 ? nil : (circular ? ri % n : ri)
            if let position { precondition(r[position] == a, "aligned reference disagrees at \(position)") }
            columns.append(AlignmentColumn(referencePosition: position, queryPosition: b == 45 ? nil : (reverse ? length - 1 - qi : qi),
                                           referenceBoundary: circular ? ri % n : ri, referenceBase: a == 45 ? nil : a, queryBase: b == 45 ? nil : b))
            if a != 45 { ri += 1 }; if b != 45 { qi += 1 }
        }
        var differences = [ComparisonDifference](), i = 0
        while i < columns.count {
            guard let kind = columns[i].kind else { i += 1; continue }
            let start = i; i += 1
            while i < columns.count && columns[i].kind == kind { i += 1 }
            differences.append(ComparisonDifference(id: start, kind: kind, columns: start..<i))
        }
        let query = ComparisonInput(id: id, name: id, bases: reverse ? ComparisonEngine.reverseComplement(oriented) : oriented)
        return SequenceComparison(reference: reference, query: query, intent: intent, orientation: reverse ? .reverse : .forward, columns: columns,
                                  differences: differences, editDistance: 0, alignmentCost: 0, alternativePlacements: alternatives,
                                  placementSearchLimited: false, warning: nil)
    }
    /// Gapped rows showing ascending, non-overlapping (possibly touching) edits of `text`.
    func rows(_ text: String, _ edits: [(Int, Int, String)]) -> (String, String) {
        let bases = Array(text)
        var top = "", bottom = "", position = 0
        for (start, end, replacement) in edits.sorted(by: { ($0.0, $0.1) < ($1.0, $1.1) }) {
            top += String(bases[position..<start]); bottom += String(bases[position..<start])
            if end - start == replacement.count {
                top += String(bases[start..<end]); bottom += replacement
            } else {
                top += String(bases[start..<end]) + String(repeating: "-", count: replacement.count)
                bottom += String(repeating: "-", count: end - start) + replacement
            }
            position = end
        }
        return (top + String(bases[position...]), bottom + String(bases[position...]))
    }
    func names(_ reads: [ReadRef]) -> [String] { reads.map(\.name) }
    func names(_ support: [ChangeSupport]) -> [String] { support.map(\.read.name) }
    func replace(_ start: Int, _ end: Int, _ bases: String) -> DNAPrimitive { .replace(start: start, end: end, bases: bases) }

    // MARK: Aggregation

    @Test func unanimousSubstitutionAcrossOrientations() throws {
        let read = edited([(30, 31, "G")])
        let comparisons = try compare(reference(), [("one", read), ("two", read), ("three", ComparisonEngine.reverseComplement(read))])
        #expect(comparisons[2].orientation == .reverse)
        let review = try ChangeReview(comparisons: comparisons)
        let proposal = try #require(review.proposals.first)
        #expect(review.proposals.count == 1 && review.conflicts.isEmpty && review.excludedReads.isEmpty)
        #expect(proposal.kind == .substitution && proposal.range == 30..<31 && proposal.referenceBases == "T" && proposal.replacement == "G")
        #expect(proposal.isEligible && proposal.isUnanimous && proposal.coverage == 3 && !proposal.canonicalized)
        #expect(names(proposal.support) == ["one", "two", "three"] && proposal.support.map(\.read.id) == ["one", "two", "three"])
        #expect(proposal.summary == "T→G at 31 · 3 of 3 reads" && proposal.title == "T→G at 31" && proposal.edit == replace(30, 31, "G"))
        // The reverse read keeps its original coordinates: oriented base 30 of 98 is original base 67.
        #expect(proposal.support[0].queryRange == 30..<31 && proposal.support[2].queryRange == 67..<68)
        #expect(review.unconflictedEligible == [0])
    }

    @Test func majorityWithOppositionMergesRunsFromTheSameReads() throws {
        // A 3 bp substitution and a 2 bp deletion in two reads; the third read shows the reference.
        let changed = edited([(40, 42, ""), (60, 63, "GCA")])
        let review = try ChangeReview(comparisons: try compare(reference(), [("a", changed), ("b", changed), ("plain", dna)]))
        #expect(review.proposals.map(\.kind) == [.deletion, .substitution])
        let deletion = review.proposals[0], substitution = review.proposals[1]
        #expect(deletion.range == 40..<42 && deletion.referenceBases == "CC" && deletion.replacement.isEmpty)
        #expect(deletion.summary == "Deletion of 2 bp at 41–42 · 2 of 3 reads, 1 opposes")
        // Three single-base events with identical evidence are one proposal.
        #expect(substitution.range == 60..<63 && substitution.referenceBases == "ATG" && substitution.replacement == "GCA")
        #expect(substitution.summary == "ATG→GCA at 61–63 · 2 of 3 reads, 1 opposes" && substitution.support[0].queryRange == 58..<61)
        #expect(review.proposals.allSatisfy { names($0.opposition) == ["plain"] && $0.isEligible && $0.conflict == nil })
        // Staging both reproduces the reads, right to left; a rerun then agrees.
        let staged = try review.stage(ChangeSelection(accepted: Set(review.unconflictedEligible)))
        #expect(staged.script.steps == [replace(60, 63, "GCA"), replace(40, 42, "")])
        #expect(staged.changes.map(\.step) == [1, 0] && staged.lengthAfter == 96)
        let updated = try staged.updatedReference(review.reference)
        #expect(updated.bases == changed && updated.id == "reference" && updated.topology == .linear)
        let rerun = try review.rerun(against: updated)
        #expect(rerun.comparisons[0].differences.isEmpty && rerun.comparisons[1].differences.isEmpty)
        #expect(rerun.proposals.allSatisfy { names($0.support) == ["plain"] && names($0.opposition) == ["a", "b"] })
    }

    @Test func perBaseEvidenceSplitsWhereReadsDisagree() throws {
        // ATG at 61–63: one read shows GNA, another GCA. Only the bases both show definitely agree.
        let review = try ChangeReview(comparisons: try compare(reference(), [("n", edited([(60, 63, "GNA")])), ("c", edited([(60, 63, "GCA")]))]))
        #expect(review.proposals.map(\.edit) == [replace(60, 61, "G"), replace(61, 62, "C"), replace(61, 62, "N"), replace(62, 63, "A")])
        #expect(review.proposals.map(\.summary) == ["A→G at 61 · 2 of 2 reads", "T→C at 62 · 1 of 2 reads, 1 ambiguous",
                                                    "T→N at 62 · 1 of 2 reads, 1 differs", "G→A at 63 · 2 of 2 reads"])
        #expect(review.proposals.map(\.isEligible) == [true, true, false, true] && review.conflicts.isEmpty)
        #expect(try review.stage(ChangeSelection(accepted: [0, 1, 3])).apply(to: review.reference) == edited([(60, 63, "GCA")]))
        // Equal-length deleted and inserted blocks are the same substitutions as paired mismatches.
        let ref = reference()
        let (top, bottom) = rows(dna, [(60, 63, "GCA")])
        let block = aligned(ref, String(dna.prefix(60)) + "ATG---" + String(dna.dropFirst(63)), String(dna.prefix(60)) + "---GCA" + String(dna.dropFirst(63)), id: "block")
        let both = try ChangeReview(comparisons: [aligned(ref, top, bottom, id: "paired"), block])
        #expect(both.proposals.count == 1 && both.proposals[0].edit == replace(60, 63, "GCA") && both.proposals[0].support.count == 2)
        #expect(both.proposals[0].support.map(\.canonicalized) == [false, true] && both.proposals[0].support[1].placedRange == 60..<63)
        // Two reads show TC→GA at 31–32; one also inserts G between them, so the bases stay apart and its
        // insertion can be staged with them.
        let (plainTop, plainBottom) = rows(dna, [(30, 32, "GA")])
        let (insertTop, insertBottom) = rows(dna, [(30, 31, "G"), (31, 31, "G"), (31, 32, "A")])
        let plain = aligned(ref, plainTop, plainBottom, id: "plain"), inserting = aligned(ref, insertTop, insertBottom, id: "inserting")
        #expect(try ChangeReview(comparisons: [plain, aligned(ref, plainTop, plainBottom, id: "again")]).proposals.map(\.summary) == ["TC→GA at 31–32 · 2 of 2 reads"])
        let split = try ChangeReview(comparisons: [plain, inserting])
        #expect(split.proposals.map(\.edit) == [replace(30, 31, "G"), replace(31, 31, "G"), replace(31, 32, "A")])
        #expect(split.proposals.map(\.summary) == ["T→G at 31 · 2 of 2 reads", "Insertion of G after 31 · 1 of 2 reads, 1 opposes", "C→A at 32 · 2 of 2 reads"])
        #expect(split.conflicts.isEmpty)
        #expect(try split.stage(ChangeSelection(accepted: [0, 1, 2])).apply(to: ref) == inserting.query.bases)
    }

    @Test func conflictingAlternativesNeedAnExplicitChoice() throws {
        let review = try ChangeReview(comparisons: try compare(reference(),
            [("t", edited([(30, 31, "C")])), ("g1", edited([(30, 31, "G")])), ("g2", edited([(30, 31, "G")]))]))
        #expect(review.proposals.map(\.replacement) == ["C", "G"])
        let c = review.proposals[0], g = review.proposals[1]
        #expect(c.conflict == 0 && g.conflict == 0 && c.overlapping == [1] && g.incompatible == [0])
        #expect(c.summary == "T→C at 31 · 1 of 3 reads, 2 differ" && g.summary == "T→G at 31 · 2 of 3 reads, 1 differs")
        #expect(review.conflicts.count == 1 && review.conflicts[0].alternatives == [0, 1] && review.conflicts[0].summary == "2 alternatives at 31")
        #expect(review.unconflictedEligible.isEmpty)
        #expect(throws: ChangeStagingError.unresolvedConflict(0)) { try review.stage(ChangeSelection(accepted: [1])) }
        #expect(throws: ChangeStagingError.notAnAlternative(conflict: 0, proposal: 5)) { try review.stage(ChangeSelection(choices: [0: [5]])) }
        #expect(throws: ChangeStagingError.unknownConflict(3)) { try review.stage(ChangeSelection(choices: [3: [1]])) }
        #expect(throws: ChangeStagingError.unresolvedConflict(0)) { try review.stage(ChangeSelection(accepted: [1], choices: [0: [0]])) }
        #expect(throws: ChangeStagingError.incompatible(0, 1)) { try review.stage(ChangeSelection(choices: [0: [0, 1]])) }
        #expect(throws: ChangeStagingError.nothingSelected) { try review.stage(ChangeSelection(choices: [0: []])) }
        var selection = ChangeSelection()
        selection.choose(1, in: 0)
        let chosen = try review.stage(selection)
        #expect(try chosen.apply(to: review.reference) == edited([(30, 31, "G")]))
        #expect(try review.stage(ChangeSelection(accepted: [1], choices: [0: [1]])) == chosen)
        #expect(chosen.provenance.changes.map(\.support) == [2] && chosen.provenance.changes[0].contradiction == 0 && chosen.provenance.changes[0].differing == 1)
    }

    @Test func compatibleAlternativesCanBeChosenTogether() throws {
        // AAAA at 19–22: one read deletes an A; another substitutes the first and last A. Both of the second
        // read's changes conflict with the deletion, but it shows them together.
        let text = "GCTAGCTCGTCAGTCGTCAAAAGCTGACTGACCGTGCATG"
        let ref = reference(text)
        let deleting = aligned(ref, text, String(text.prefix(18)) + "-" + String(text.dropFirst(19)), id: "deleting")
        let substituting = aligned(ref, text, edited([(18, 19, "G"), (21, 22, "C")], in: text), id: "substituting")
        let review = try ChangeReview(comparisons: [deleting, substituting])
        #expect(review.proposals.map(\.edit) == [replace(18, 19, ""), replace(18, 19, "G"), replace(21, 22, "C")])
        #expect(review.conflicts.count == 1 && review.conflicts[0].alternatives == [0, 1, 2] && review.conflicts[0].window == 18..<22)
        #expect(review.proposals[0].incompatible == [1, 2] && review.proposals[1].incompatible == [0] && review.proposals[2].incompatible == [0])
        let staged = try review.stage(ChangeSelection(choices: [0: [1, 2]]))
        #expect(try staged.apply(to: ref) == substituting.query.bases)
        #expect(throws: ChangeStagingError.incompatible(0, 1)) { try review.stage(ChangeSelection(choices: [0: [0, 1]])) }
    }

    @Test func homopolymerIndelsNormalizeToTheLeftmostPlacement() throws {
        // ADR 0002 worked example: AAAA at 19..22; a read lacking one A, wherever its gap is placed.
        let text = "GCTAGCTCGTCAGTCGTCAAAAGCTGACTGACCGTGCATG"
        let ref = reference(text)
        #expect(Array(text)[18..<22] == ["A", "A", "A", "A"])
        let deletions = (18..<22).map { gap in
            aligned(ref, text, String(text.prefix(gap)) + "-" + String(text.dropFirst(gap + 1)), id: "del\(gap)")
        }
        let insertions = (18...22).map { bond in
            aligned(ref, String(text.prefix(bond)) + "-" + String(text.dropFirst(bond)), String(text.prefix(bond)) + "A" + String(text.dropFirst(bond)), id: "ins\(bond)")
        }
        let deletionReview = try ChangeReview(comparisons: deletions)
        let deletion = try #require(deletionReview.proposals.first)
        #expect(deletionReview.proposals.count == 1 && deletion.range == 18..<19 && deletion.window == 18..<22 && deletion.canonicalized)
        #expect(deletion.support.count == 4 && deletion.support.map(\.placedRange.lowerBound) == [18, 19, 20, 21])
        #expect(deletion.support.map(\.queryRange) == [18..<18, 19..<19, 20..<20, 21..<21])
        #expect(deletion.summary == "Deletion of 1 bp at 19 · 4 of 4 reads")
        let insertionReview = try ChangeReview(comparisons: insertions)
        let insertion = try #require(insertionReview.proposals.first)
        #expect(insertionReview.proposals.count == 1 && insertion.kind == .insertion && insertion.range == 18..<18 && insertion.replacement == "A")
        #expect(insertion.window == 18..<22 && insertion.summary == "Insertion of A after 18 · 5 of 5 reads")
        // Mixed: one longer and one shorter run are alternatives over the same window.
        let mixed = try ChangeReview(comparisons: [deletions[0], deletions[3], insertions[2]])
        #expect(mixed.proposals.count == 2 && mixed.conflicts.count == 1 && mixed.conflicts[0].window == 18..<22)
        #expect(names(mixed.proposals.first { $0.kind == .deletion }!.differing) == ["ins20"])
        // Normalization is idempotent: a read already at the leftmost placement is not canonicalized.
        #expect(try ChangeReview(comparisons: [deletions[0]]).proposals[0].canonicalized == false)
        // A dinucleotide repeat insertion rotates to its leftmost spelling.
        let repeatText = "GCCGATATATCGGA"
        let repeatRef = reference(repeatText)
        let longer = Array("GCCGATATATATCGGA")
        let repeatReads = [4, 5, 7, 10].map { bond in
            aligned(repeatRef, String(repeatText.prefix(bond)) + "--" + String(repeatText.dropFirst(bond)),
                    String(repeatText.prefix(bond)) + String(longer[bond..<(bond + 2)]) + String(repeatText.dropFirst(bond)), id: "rep\(bond)")
        }
        let repeats = try ChangeReview(comparisons: repeatReads).proposals
        #expect(repeats.count == 1 && repeats[0].range == 4..<4 && repeats[0].replacement == "AT" && repeats[0].support.count == 4)
        #expect(repeats[0].window == 4..<10)
    }

    @Test func engineGapPlacementInARunIsCanonical() throws {
        let text = "GCTAGCTCGTCAGTCGTCAAAAAGCTGACTGACCGTGCATGTTCAGGCAT"
        let review = try ChangeReview(comparisons: try compare(reference(text),
            [("short", edited([(20, 21, "")], in: text)), ("long", edited([(22, 22, "A")], in: text))]))
        #expect(review.proposals.map(\.range) == [18..<18, 18..<19])
        #expect(review.conflicts.count == 1 && review.proposals.allSatisfy { $0.window == 18..<23 })
    }

    @Test func ambiguousReadBasesAreNeverWritten() throws {
        let review = try ChangeReview(comparisons: try compare(reference(),
            [("n", edited([(30, 31, "N")])), ("g", edited([(30, 31, "G")])), ("plain", dna)]))
        #expect(review.proposals.map(\.replacement) == ["G", "N"])
        let g = review.proposals[0], n = review.proposals[1]
        #expect(n.ineligibility == [.ambiguousBase] && n.conflict == nil && n.overlapping == [0] && n.incompatible.isEmpty)
        // The ambiguous read neither supports nor contradicts; G stays uncontested.
        #expect(g.isEligible && g.conflict == nil && names(g.ambiguous) == ["n"] && names(g.opposition) == ["plain"])
        #expect(g.summary == "T→G at 31 · 1 of 3 reads, 1 opposes, 1 ambiguous")
        #expect(throws: ChangeStagingError.ineligible(proposal: 1, reasons: [.ambiguousBase])) { try review.stage(ChangeSelection(accepted: [1])) }
        #expect(review.unconflictedEligible == [0])
        // An ambiguous reference base may be replaced by a definite read base; an equal N is not a change.
        let ambiguousReference = reference(edited([(30, 31, "N")]))
        let fixed = try ChangeReview(comparisons: try compare(ambiguousReference, [("fixed", dna), ("same", edited([(30, 31, "N")]))]))
        #expect(fixed.proposals.count == 1 && fixed.proposals[0].summary == "N→T at 31 · 1 of 2 reads, 1 ambiguous" && fixed.proposals[0].isEligible)
        #expect(try fixed.stage(ChangeSelection(accepted: [0])).apply(to: ambiguousReference) == dna)
        // An ambiguous insertion is refused too.
        let inserted = try ChangeReview(comparisons: try compare(reference(), [("ins", edited([(50, 50, "GNG")]))]))
        #expect(inserted.proposals.count == 1 && inserted.proposals[0].kind == .insertion && inserted.proposals[0].ineligibility == [.ambiguousBase])
    }

    @Test func partialReadsThatDoNotCoverAreNotOpposition() throws {
        let bases = Array(dna)
        let comparisons = try compare(reference(), [("left", String(bases[10..<60])), ("changed", edited([(30, 31, "A")], in: String(bases[40..<90]))),
                                                     ("right", String(bases[60..<95]))], intent: .partial)
        let review = try ChangeReview(comparisons: comparisons)
        let proposal = try #require(review.proposals.first)
        #expect(review.proposals.count == 1 && proposal.range == 70..<71 && proposal.referenceBases == "C" && proposal.isEligible)
        #expect(names(proposal.opposition) == ["right"] && names(proposal.notCovering) == ["left"] && proposal.coverage == 2)
        #expect(proposal.summary == "C→A at 71 · 1 of 2 reads, 1 opposes")
        #expect(proposal.support[0].queryRange == 30..<31)
        // Unpaired query bases beyond a partial read's ends are neither changes nor coverage.
        let ref = reference()
        let ragged = aligned(ref, "--" + String(bases[10..<30]) + "--", "TT" + String(bases[10..<30]) + "GG", offset: 10, id: "ragged", intent: .partial)
        let raggedReview = try ChangeReview(comparisons: [ragged])
        #expect(raggedReview.proposals.isEmpty && raggedReview.reads[0].unanchoredBases == 4)
        let trailingGap = aligned(ref, String(bases[10..<34]), String(bases[10..<30]) + "----", offset: 10, id: "gap", intent: .partial)
        #expect(try ChangeReview(comparisons: [trailingGap]).proposals.isEmpty)
    }

    @Test func reverseComplementReadsKeepOriginalQueryCoordinates() throws {
        let bases = Array(dna)
        let read = ComparisonEngine.reverseComplement(String(bases[20..<40]) + String(bases[42..<70]))
        let review = try ChangeReview(comparisons: try compare(reference(), [("reverse", read)], intent: .partial))
        let proposal = try #require(review.proposals.first)
        #expect(review.reads[0].orientation == .reverse && proposal.kind == .deletion && proposal.range == 40..<42)
        // Oriented bases 19 | 20 are original bases 28 | 27, so the deletion sits at original bond 28.
        #expect(proposal.support[0].queryRange == 28..<28)
        let provenance = try review.stage(ChangeSelection(accepted: [0])).provenance.changes[0].reads[0]
        #expect(provenance.orientation == "reverse" && provenance.intent == "partial" && provenance.queryStart == 28 && provenance.queryEnd == 28)
        let insertion = ComparisonEngine.reverseComplement(String(bases[20..<50]) + "GTG" + String(bases[50..<80]))
        let inserted = try ChangeReview(comparisons: try compare(reference(), [("ins", insertion)], intent: .partial)).proposals
        #expect(inserted.count == 1 && inserted[0].kind == .insertion && inserted[0].range == 50..<50 && inserted[0].replacement == "GTG")
        #expect(inserted[0].support[0].queryRange == 30..<33) // 63 bases; oriented 30..<33 are original 30..<33
    }

    @Test func circularOriginCrossingIsRefused() throws {
        let circle = reference(circular: true)
        let n = dna.count
        // Substitutions either side of the origin are separate single-base changes; neither crosses it.
        var crossing = Array(String(dna.suffix(25)) + String(dna.prefix(25)))
        crossing[24] = "C"; crossing[25] = "G"
        let review = try ChangeReview(comparisons: try compare(circle, [("crossing", String(crossing))], intent: .partial))
        #expect(review.proposals.map(\.edit) == [replace(0, 1, "G"), replace(97, 98, "C")] && review.proposals.allSatisfy(\.isEligible))
        #expect(review.proposals.map(\.summary) == ["A→G at 1 · 1 of 1 read", "A→C at 98 · 1 of 1 read"])
        // A length-changing replacement across the origin is refused.
        // A lap from base 91 deletes bases 98 and 1 and inserts GGG between them.
        let top = String(dna.dropFirst(90).prefix(7)) + String(dna.suffix(1)) + String(dna.prefix(1)) + "---" + String(dna.dropFirst(1).prefix(89))
        let bottom = String(dna.dropFirst(90).prefix(7)) + "--GGG" + String(dna.dropFirst(1).prefix(89))
        let across = try ChangeReview(comparisons: [aligned(circle, top, bottom, offset: 90, id: "across")])
        let replacement = try #require(across.proposals.first)
        #expect(across.proposals.count == 1 && replacement.kind == .replacement && replacement.range == 97..<99 && replacement.referenceBases == "AA")
        #expect(replacement.ineligibility == [.crossesOrigin] && replacement.summary == "AA→GGG at 98–1 · 1 of 1 read")
        #expect(throws: ChangeStagingError.ineligible(proposal: 0, reasons: [.crossesOrigin])) { try across.stage(ChangeSelection(accepted: [0])) }
        // The 98 bp circle reads ...TAA|AC...: one A deleted anywhere in that run could sit on either side of the origin.
        let atStart = aligned(circle, dna, "-" + String(dna.dropFirst()), id: "start")
        let atEnd = aligned(circle, dna, String(dna.dropLast(2)) + "-A", id: "end")
        let straddling = try ChangeReview(comparisons: [atStart, atEnd]).proposals
        #expect(straddling.count == 2 && straddling.allSatisfy { $0.ineligibility == [.crossesOrigin] })
        // An insertion at the origin itself is bond 0 and is accepted.
        let rotatedRead = String(dna.dropFirst(30)) + "G" + String(dna.prefix(30))
        let origin = try ChangeReview(comparisons: try compare(circle, [("origin", rotatedRead)]))
        let insertion = try #require(origin.proposals.first)
        #expect(origin.proposals.count == 1 && insertion.range == 0..<0 && insertion.replacement == "G" && insertion.isEligible)
        #expect(insertion.summary == "Insertion of G before 1 · 1 of 1 read")
        #expect(try origin.stage(ChangeSelection(accepted: [0])).apply(to: circle) == "G" + dna)
        // A whole circular alignment can start mid-event: its leading insertion at bond 5 and its trailing
        // deletion of zero-based base 4 are one change on the circle.
        let lap = aligned(circle, "--" + String(dna.dropFirst(5)) + String(dna.prefix(5)), "GG" + String(dna.dropFirst(5)) + String(dna.prefix(4)) + "-", offset: 5, id: "lap")
        let wrapped = try ChangeReview(comparisons: [lap]).proposals
        #expect(wrapped.count == 1 && wrapped[0].kind == .replacement && wrapped[0].edit == replace(4, 5, "GG") && wrapped[0].isEligible)
        #expect(wrapped[0].summary == "T→GG at 5 · 1 of 1 read")
        // A partial read must span both flanks of bond 0 (bases N and 1) to cover it.
        let flankless = try ChangeReview(comparisons: [try ComparisonEngine.compare(reference: circle, query: ComparisonInput(id: "o", name: "o", bases: rotatedRead), intent: .whole),
                                                        aligned(circle, String(dna.prefix(40)), String(dna.prefix(40)), id: "head", intent: .partial),
                                                        aligned(circle, String(dna.suffix(10)) + String(dna.prefix(10)), String(dna.suffix(10)) + String(dna.prefix(10)), offset: n - 10, id: "across", intent: .partial)])
        #expect(names(flankless.proposals[0].notCovering) == ["head"] && names(flankless.proposals[0].opposition) == ["across"])
    }

    @Test func ambiguousPlacementsAreExcludedAndReported() throws {
        let ref = reference()
        let unique = aligned(ref, dna, edited([(30, 31, "G")]), id: "unique")
        let tied = aligned(ref, dna, edited([(30, 31, "G"), (70, 71, "A")]), id: "tied", alternatives: 1)
        let unplaced = SequenceComparison(reference: ref, query: ComparisonInput(id: "lost", name: "lost", bases: "GGGG"), intent: .partial,
                                          orientation: .forward, columns: [], differences: [], editDistance: nil, alignmentCost: nil,
                                          alternativePlacements: 0, placementSearchLimited: false, warning: nil)
        let review = try ChangeReview(comparisons: [unique, tied, unplaced])
        #expect(review.excludedReads.map(\.exclusion) == [.ambiguousPlacement, .notPlaced])
        let shared = review.proposals[0], tiedOnly = review.proposals[1]
        #expect(shared.isEligible && names(shared.support) == ["unique"] && names(shared.excludedSupport) == ["tied"] && shared.coverage == 1)
        #expect(shared.summary == "T→G at 31 · 1 of 1 read, 1 excluded")
        #expect(tiedOnly.ineligibility == [.ambiguousPlacement] && names(tiedOnly.opposition) == ["unique"])
        #expect(tiedOnly.summary == "C→A at 71 · 0 of 1 read, 1 opposes, 1 excluded")
        let staged = try review.stage(ChangeSelection(accepted: [0]))
        #expect(staged.provenance.excludedReads.map(\.reason) == [.ambiguousPlacement, .notPlaced])
        #expect(staged.provenance.changes[0].reads.map(\.queryID) == ["unique"])
    }

    @Test func insufficientCoverageAndReplacements() throws {
        // A partial read ending inside a run cannot establish an insertion in it.
        let text = "GTCAGCAAAAATCGGTACG"
        let ref = reference(text)
        let short = aligned(ref, "GTCAGCA-A", "GTCAGCAAA", id: "short", intent: .partial)
        let proposal = try #require(try ChangeReview(comparisons: [short]).proposals.first)
        #expect(proposal.range == 6..<6 && proposal.window == 6..<11 && proposal.ineligibility == [.insufficientCoverage])
        let full = aligned(ref, "GTCAGCA-AAAATCGG", "GTCAGCAAAAAATCGG", id: "full", intent: .partial)
        let both = try ChangeReview(comparisons: [short, full])
        #expect(both.proposals.count == 1 && both.proposals[0].isEligible && both.proposals[0].support.count == 2)
        // Adjacent deleted and inserted bases of different lengths are one length-changing replacement.
        let complexRef = reference("ACGTTTGCATGACCA")
        let complex = try ChangeReview(comparisons: [aligned(complexRef, "ACGTTT--GCATGACCA", "ACG---CCGCATGACCA", id: "complex")])
        #expect(complex.proposals.count == 1 && complex.proposals[0].kind == .replacement && complex.proposals[0].edit == replace(3, 6, "CC"))
        #expect(complex.proposals[0].summary == "TTT→CC at 4–6 · 1 of 1 read" && complex.proposals[0].support[0].queryRange == 3..<5)
        // Shared bases are trimmed: deleting AT and inserting T is a deletion of A; deleting and inserting G is nothing.
        let trimmed = try ChangeReview(comparisons: [aligned(complexRef, "ACGTTTGCAT-GACCA", "ACGTTTGC--TGACCA", id: "trim")])
        #expect(trimmed.proposals.map(\.edit) == [replace(8, 9, "")] && trimmed.proposals[0].summary == "Deletion of 1 bp at 9 · 1 of 1 read")
        #expect(trimmed.proposals[0].canonicalized && trimmed.proposals[0].support[0].placedRange == 8..<10)
        #expect(try ChangeReview(comparisons: [aligned(complexRef, "ACGTTTG-CATGACCA", "ACGTTT-GCATGACCA", id: "noop")]).proposals.isEmpty)
        // A substitution next to a deletion stays a separate proposal. The same deletion placed either side of
        // a T normalizes to one change; a read's own substitution stops its deletion sliding further.
        let adjacentRef = reference("ACGTTCGGATCCA")
        let adjacent = try ChangeReview(comparisons: [aligned(adjacentRef, "ACGTTCGGATCCA", "ACCT-CGGATCCA", id: "x"),
                                                      aligned(adjacentRef, "ACGTTCGGATCCA", "ACC-TCGGATCCA", id: "y")])
        #expect(adjacent.proposals.map(\.edit) == [replace(2, 3, "C"), replace(3, 4, "")])
        #expect(adjacent.conflicts.isEmpty && adjacent.proposals[1].window == 3..<5 && adjacent.proposals[1].support.count == 2)
        #expect(try adjacent.stage(ChangeSelection(accepted: [0, 1])).apply(to: adjacentRef) == "ACCTCGGATCCA")
        let blocked = try ChangeReview(comparisons: [aligned(adjacentRef, "ACGTTCGGATCCA", "ACGG-CGGATCCA", id: "z")])
        #expect(blocked.proposals.map(\.edit) == [replace(3, 4, "G"), replace(4, 5, "")])
        // Their windows overlap, but one read shows both, so they are compatible rather than alternatives.
        #expect(blocked.proposals[1].window == 3..<5 && blocked.proposals[0].overlapping == [1] && blocked.proposals[0].incompatible.isEmpty && blocked.conflicts.isEmpty)
        #expect(try blocked.stage(ChangeSelection(accepted: [0, 1])).apply(to: adjacentRef) == "ACGGCGGATCCA")
    }

    @Test func multipleAlignmentInputMatchesPairwise() throws {
        let reads = [ComparisonInput(id: "a", name: "a", bases: edited([(30, 31, "G")])), ComparisonInput(id: "b", name: "b", bases: edited([(50, 50, "TT")]))]
        let msa = try MultipleAlignment.build(reference: reference(), queries: reads, intent: .whole)
        let fromAlignment = try ChangeReview(alignment: msa), fromPairs = try ChangeReview(comparisons: msa.comparisons)
        #expect(fromAlignment.proposals == fromPairs.proposals && fromAlignment.proposals.count == 2)
    }

    @Test func invalidReviewInputs() throws {
        #expect(throws: SeqDeckError.self) { try ChangeReview(comparisons: []) }
        let one = try compare(reference(), [("a", dna)])[0]
        #expect(throws: SeqDeckError.self) { try ChangeReview(comparisons: [one, one]) }
        let other = try compare(reference(edited([(0, 1, "G")])), [("b", dna)])[0]
        #expect(throws: SeqDeckError.self) { try ChangeReview(comparisons: [one, other]) }
        #expect(try ChangeReview(comparisons: [one]).proposals.isEmpty)
        // A column that disagrees with the reference snapshot is refused rather than trusted.
        let forged = SequenceComparison(reference: reference(), query: one.query, intent: .whole, orientation: .forward,
                                        columns: [AlignmentColumn(referencePosition: 0, queryPosition: 0, referenceBoundary: 0, referenceBase: 71, queryBase: 65)],
                                        differences: [], editDistance: 0, alignmentCost: 0, alternativePlacements: 0, placementSearchLimited: false, warning: nil)
        #expect(throws: SeqDeckError.self) { try ChangeReview(comparisons: [forged]) }
    }

    // MARK: Staging

    @Test func stagingAndScriptValidation() throws {
        let review = try ChangeReview(comparisons: try compare(reference(), [("a", edited([(30, 31, "G"), (70, 72, "")])), ("n", edited([(50, 51, "N")]))]))
        #expect(throws: ChangeStagingError.nothingSelected) { try review.stage(ChangeSelection()) }
        #expect(throws: ChangeStagingError.unknownProposal(9)) { try review.stage(ChangeSelection(accepted: [9])) }
        func script(_ edits: [(Int, Int, String)], length: Int = 20) throws -> (EditScript, [Int: Int]) {
            try ChangeReview.script(edits.enumerated().map { ($0, $1.0..<$1.1, $1.2) }, length: length, topology: .linear)
        }
        #expect(throws: ChangeStagingError.overlapping(2..<5, 4..<6)) { try script([(4, 6, "A"), (2, 5, "")]) }
        #expect(throws: ChangeStagingError.overlapping(3..<3, 3..<3)) { try script([(3, 3, "A"), (3, 3, "C")]) }
        #expect(throws: ChangeStagingError.overlapping(2..<5, 4..<4)) { try script([(2, 5, "AAA"), (4, 4, "C")]) }
        #expect(throws: ChangeStagingError.overlapping(0..<10, 3..<3)) { try script([(0, 10, ""), (3, 3, "G"), (6, 7, "C")]) }
        #expect(throws: ChangeStagingError.self) { try script([(3, 4, "N")]) }
        #expect(throws: ChangeStagingError.self) { try script([(3, 4, "a")]) }
        #expect(throws: ChangeStagingError.self) { try script([(18, 21, "")]) }
        #expect(throws: ChangeStagingError.self) { try script([(5, 5, "")]) }
        #expect(throws: ChangeStagingError.self) { try script([(0, 20, "")]) }
        // Touching edits run right to left: an insertion at a replaced range's edge lands outside it.
        let (touching, steps) = try script([(4, 4, "GG"), (4, 6, "T"), (6, 6, "C"), (0, 1, "")])
        #expect(touching.steps == [replace(6, 6, "C"), replace(4, 6, "T"), replace(4, 4, "GG"), replace(0, 1, "")])
        #expect(steps == [0: 2, 1: 1, 2: 0, 3: 3])
        #expect(try touching.apply(to: "ACGTACGTACGTACGTACGT", topology: .linear) == "CGTGGTCGTACGTACGTACGT")
        // A staged set refuses any other reference snapshot.
        let staged = try review.stage(ChangeSelection(accepted: Set(review.unconflictedEligible)))
        #expect(throws: ChangeStagingError.referenceMismatch) { try staged.apply(to: reference(edited([(0, 1, "G")]))) }
        #expect(throws: ChangeStagingError.referenceMismatch) { try staged.apply(to: reference(circular: true)) }
        let record = try FeatureTransformTests.content(edited([(0, 1, "G")]), .linear, [])
        #expect(throws: ChangeStagingError.referenceMismatch) { try staged.plan(record: record) }
        #expect(throws: ChangeStagingError.referenceMismatch) { try staged.plan(record: try FeatureTransformTests.content(dna, .circular, [])) }
        #expect(ChangeStagingError.overlapping(2..<5, 4..<4).errorDescription == "Changes at 3–5 and bond 4 overlap; accept at most one.")
    }

    @Test func provenanceRecordsEvidenceAndRoundTrips() throws {
        let read = edited([(30, 31, "G"), (50, 50, "TT")])
        let review = try ChangeReview(comparisons: try compare(reference(), [("a", read), ("b", ComparisonEngine.reverseComplement(read)), ("plain", dna)]))
        let staged = try review.stage(ChangeSelection(accepted: Set(review.unconflictedEligible)))
        let provenance = staged.provenance
        #expect(provenance.reference.sha256 == review.reference.sha256 && provenance.reference.length == 98 && provenance.reference.topology == .linear)
        #expect(provenance.method == .current && provenance.changes.count == 2 && provenance.changes.map(\.step) == [1, 0])
        let substitution = provenance.changes[0]
        #expect(substitution.start == 30 && substitution.end == 31 && substitution.referenceBases == "T" && substitution.replacement == "G")
        #expect(substitution.support == 2 && substitution.coverage == 3 && substitution.contradiction == 1 && substitution.kind == .substitution)
        let reads = substitution.reads
        #expect(reads.map(\.queryID) == ["a", "b"] && reads.map(\.orientation) == ["forward", "reverse"])
        #expect(reads[0].sequenceSHA256 == review.comparisons[0].query.sha256 && reads[0].sourceSHA256 == review.comparisons[0].query.sourceSHA256)
        #expect(reads[1].queryStart == 69 && reads[1].queryEnd == 70) // 100 bp read: oriented 30 is original 69
        #expect(reads[0].placedStart == 30 && reads[0].placedEnd == 31)
        #expect(provenance.reference.versionID == nil && provenance.changes.allSatisfy { $0.canonicalStart == $0.start && $0.canonicalReplacement == $0.replacement })
        #expect(provenance.changes[1].kind == .insertion && provenance.changes[1].windowStart <= 50 && provenance.changes[1].windowEnd >= 50)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(provenance)
        #expect(try JSONDecoder().decode(AcceptedChangesProvenance.self, from: data) == provenance)
        #expect(String(decoding: data, as: UTF8.self).contains(#""kind":"insertion""#))
        #expect(staged.changes.map(\.summary) == review.proposals.map(\.summary))
    }

    // MARK: The DNA engine

    /// ADR 0002 worked example: CDS 11..40 with AAAA at 19..22; reads lacking one A, wherever placed.
    @Test func stagedChangesPlanThroughTheEngine() throws {
        let cds = "ATGGCTCCAAAAGGCTTCGAGCTGGGCTAA"
        let text = "GCTAGCTCGT" + cds + "CAGTCGTCAGTGCATG"
        let ref = reference(text)
        let record = try FeatureTransformTests.content(text, .linear, [
            ("CDS", "11..40", [("codon_start", "1"), ("translation", "")]),
            ("repeat_region", "19..22", []),
            ("misc_feature", "45..50", []),
            ("misc_feature", "(30.32)..45", []),
        ])
        #expect(record.features[0].values("translation") == ["MAPKGFELG"])
        let lacking = String(text.prefix(21)) + String(text.dropFirst(22))
        let reads = (18..<22).map { gap in aligned(ref, text, String(text.prefix(gap)) + "-" + String(text.dropFirst(gap + 1)), id: "gap\(gap)") }
            + (try compare(ref, [("engine", lacking), ("reverse", ComparisonEngine.reverseComplement(lacking))]))
        let review = try ChangeReview(comparisons: reads)
        #expect(review.proposals.count == 1 && review.proposals[0].summary == "Deletion of 1 bp at 19 · 6 of 6 reads")
        #expect(review.proposals[0].window == 18..<22)
        // Without the record the canonical (leftmost) base is deleted. On the record that would trim the
        // repeat_region spanning exactly AAAA, so the equivalent deletion of base 20 is applied instead.
        let unplaced = try review.stage(ChangeSelection(accepted: [0]))
        #expect(unplaced.script == EditScript([replace(18, 19, "")]))
        #expect(throws: ChangeStagingError.placementMismatch) { try unplaced.plan(record: record) }
        let staged = try review.stage(ChangeSelection(accepted: [0]), against: record)
        #expect(staged.script == EditScript([replace(19, 20, "")]) && staged.changes[0].isRepositioned)
        #expect(staged.changes[0].canonicalRange == 18..<19 && staged.changes[0].window == 18..<22)
        #expect(staged.changes[0].summary == "Deletion of 1 bp at 20 · 6 of 6 reads")
        let evidence = staged.provenance.changes[0]
        #expect(evidence.start == 19 && evidence.end == 20 && evidence.canonicalStart == 18 && evidence.windowStart == 18 && evidence.windowEnd == 22)

        // The unresolved downstream location would have to move: it is blocked until removed.
        let blocked = try staged.plan(record: record)
        #expect(!blocked.canCommit && blocked.blocked.map(\.before.id) == [record.features[3].id])
        #expect(blocked.blocked[0].blockReason == .unresolvedLocation)
        #expect(throws: SeqDeckError.self) { try blocked.apply() }
        let plan = try staged.plan(record: record, options: EditOptions(removedFeatureIDs: [record.features[3].id]))
        #expect(plan.canCommit && plan.needsReview && plan.bases == lacking && plan.origin == nil)
        let content = try plan.apply()
        #expect(content.features.map(\.rawLocation) == ["11..39", "19..21", "44..49"])
        #expect(!plan.outcomes[1].effects.contains(.trimmed) && plan.outcomes[1].category == .basesChanged)
        let coding = plan.outcomes[0]
        #expect(coding.cds?.frameShift == -1 && coding.cds?.proteinLengthBefore == 9 && coding.effects.contains(.translationSuperseded))
        #expect(content.features[0].values("note").contains("SeqDeck previous /translation (superseded annotation): MAPKGFELG"))
        #expect(content.features[0].values("translation") != ["MAPKGFELG"])
        #expect(plan.outcomes[2].category == .shiftedOnly && plan.outcomes[3].removedByUser)

        // After apply the comparison reruns against the new version: nothing accepted remains.
        let rerun = try review.rerun(against: ComparisonInput(id: ref.id, name: ref.name, bases: content.bases, topology: content.topology))
        #expect(rerun.proposals.isEmpty && rerun.comparisons.allSatisfy { $0.differences.isEmpty })

        // A substitution moves nothing; only the CDS translation reacts. Base 28 C→A makes Phe6 Leu.
        let missense = try ChangeReview(comparisons: try compare(ref, [("missense", edited([(27, 28, "A")], in: text))]))
        let substitution = try missense.stage(ChangeSelection(accepted: [0]), against: record).plan(record: record, options: EditOptions(removedFeatureIDs: [record.features[3].id]))
        let changed = try substitution.apply()
        #expect(changed.features.map(\.rawLocation) == ["11..40", "19..22", "45..50"])
        #expect(changed.features[0].values("translation") == ["MAPKGLELG"] && substitution.outcomes[0].category == .basesChanged)
        #expect(substitution.outcomes[1].status == .unchanged && substitution.outcomes[1].after == record.features[1])
    }

    /// Non-overlapping accepted edits commute: applying a staged set in any order (with coordinates shifted by
    /// the edits already applied to their left) gives the same DNA, blocked and removed features, and content.
    @Test func nonOverlappingAcceptedEditsCommute() throws {
        var random = Phase3Random(state: 0xACCE_97ED)
        let letters: [Character] = ["A", "C", "G", "T"]
        var checked = 0, repositioned = 0
        for iteration in 0..<60 {
            let length = random.int(40...90), circular = iteration % 3 == 0
            let text = String((0..<length).map { _ in letters.randomElement(using: &random)! })
            // Random accepted changes from one read, including touching insertions and deletions.
            var edits = [(Int, Int, String)](), position = random.int(0...3)
            while position < length - 4 && edits.count < 6 {
                func bases(_ count: Int) -> String { String((0..<count).map { _ in letters.randomElement(using: &random)! }) }
                switch random.int(0...3) {
                case 0: edits.append((position, position + 1, String(letters.filter { $0 != Array(text)[position] }.randomElement(using: &random)!)))
                case 1: edits.append((position, position + random.int(1...3), ""))
                case 2: edits.append((position, position, bases(random.int(1...3))))
                default:
                    edits.append((position, position, bases(random.int(1...2))))
                    edits.append((position, position + random.int(1...2), ""))
                }
                position = edits.last!.1 + random.int(2...9)
            }
            let ref = reference(text, circular: circular)
            let (top, bottom) = rows(text, edits)
            let review = try ChangeReview(comparisons: [aligned(ref, top, bottom, id: "read")])
            guard !review.proposals.isEmpty, review.proposals.allSatisfy(\.isEligible) else { continue }
            #expect(review.conflicts.isEmpty, "iteration \(iteration)")
            var features = [(String, String, [(String, String)])]()
            for index in 0..<6 {
                let s = random.int(1...(length - 8)), e = random.int((s + 1)...min(length, s + 30))
                switch index % 3 {
                case 0: features.append(("CDS", "\(s)..\(e)", [("codon_start", "\(random.int(1...3))"), ("translation", "")]))
                case 1: features.append(("misc_feature", "complement(\(s)..\(e))", []))
                default:
                    let m = random.int(s...e)
                    features.append(("misc_feature", m < e ? "join(\(s)..\(m),\(m + 1)..\(e))" : "\(s)..\(e)", []))
                }
            }
            let record = try FeatureTransformTests.content(text, circular ? .circular : .linear, features)
            // Placed off feature boundaries, the changes still reproduce the read exactly.
            let staged = try review.stage(ChangeSelection(accepted: Set(review.proposals.map(\.id))), against: record)
            #expect(try staged.apply(to: ref) == bottom.filter { $0 != "-" }, "iteration \(iteration)")
            repositioned += staged.changes.filter(\.isRepositioned).count
            let expected = try staged.plan(record: record)
            // Any order, each edit shifted by the length changes of edits already applied to its left.
            let edits2 = staged.changes.map { ($0.range, $0.replacement) }
            var shuffled = Array(edits2.indices)
            shuffled.shuffle(using: &random)
            var applied = [Int](), steps = [DNAPrimitive]()
            for index in shuffled {
                let (range, bases) = edits2[index]
                let shift = applied.filter { edits2[$0].0.upperBound <= range.lowerBound }.reduce(0) { $0 + edits2[$1].1.count - edits2[$1].0.count }
                steps.append(.replace(start: range.lowerBound + shift, end: range.upperBound + shift, bases: bases))
                applied.append(index)
            }
            let permuted = try FeatureTransform.plan(record: record, edits: EditScript(steps))
            #expect(permuted.bases == expected.bases, "iteration \(iteration)")
            #expect(permuted.blocked.map(\.id) == expected.blocked.map(\.id) && permuted.removed.map(\.id) == expected.removed.map(\.id), "iteration \(iteration)")
            if expected.canCommit { #expect(try permuted.apply() == expected.apply(), "iteration \(iteration): \(steps)") }
            checked += 1
        }
        #expect(checked >= 40 && repositioned > 0, "\(repositioned) repositioned")
    }

    // MARK: Placement

    /// AAAA at 9..12 and CACACA at 16..21 (one-based).
    static let repeats = "GTCAGTCGAAAATCGCACACAGTCATGCAGT"

    /// One read showing `edits` of `text`, staged in full against misc_features at `locations`. The staged
    /// changes always reproduce the read.
    func placed(_ edits: [(Int, Int, String)], _ locations: [String], in text: String = ChangeAggregationTests.repeats, circular: Bool = false,
                accept: [Int]? = nil) throws -> (staged: StagedChangeSet, plan: EditPlan) {
        let ref = reference(text, circular: circular)
        let (top, bottom) = rows(text, edits)
        let review = try ChangeReview(comparisons: [aligned(ref, top, bottom, id: "read")])
        let record = try FeatureTransformTests.content(text, circular ? .circular : .linear, locations.map { ("misc_feature", $0, []) })
        let staged = try review.stage(ChangeSelection(accepted: Set(accept ?? review.proposals.map(\.id))), against: record)
        if accept == nil { #expect(try staged.apply(to: ref) == bottom.filter { $0 != "-" }) }
        // Unplaced, the same changes give the same DNA.
        #expect(try staged.apply(to: ref) == review.stage(ChangeSelection(accepted: Set(accept ?? review.proposals.map(\.id)))).apply(to: ref))
        return (staged, try staged.plan(record: record))
    }
    func locations(_ plan: EditPlan) throws -> [String] { try plan.apply().features.map(\.rawLocation) }

    @Test func homopolymerIndelsAvoidFeatureBoundariesOnBothStrands() throws {
        for strand in ["", "complement"] {
            func on(_ location: String) -> String { strand.isEmpty ? location : "\(strand)(\(location))" }
            // Deleting one A from a feature spanning exactly AAAA deletes an interior A: the feature shrinks
            // without becoming partial. Wherever the aligner put the gap, the canonical placement is base 9.
            for gap in 8..<12 {
                let exact = try placed([(gap, gap + 1, "")], [on("9..12")])
                #expect(exact.staged.script.steps == [replace(9, 10, "")] && exact.staged.changes[0].canonicalRange == 8..<9)
                #expect(try locations(exact.plan) == [on("9..11")] && exact.plan.outcomes[0].category == .basesChanged, "\(strand) \(gap)")
            }
            // At a feature start that continues past the run, and at a feature end inside it.
            let start = try placed([(10, 11, "")], [on("9..20")])
            #expect(try start.staged.script.steps == [replace(9, 10, "")] && (locations(start.plan)) == [on("9..19")])
            let end = try placed([(10, 11, "")], [on("3..9")])
            #expect(end.staged.script.steps == [replace(9, 10, "")] && end.plan.outcomes[0].status == .unchanged)
            // An inserted A lands inside the feature and grows it, rather than at its edge where only an
            // explicit Extend choice could include it.
            let grown = try placed([(10, 10, "A")], [on("9..12")])
            #expect(grown.staged.script.steps == [replace(9, 9, "A")] && grown.staged.changes[0].canonicalRange == 8..<8)
            #expect(try locations(grown.plan) == [on("9..13")] && grown.plan.insertionChoices.isEmpty)
            #expect(grown.plan.outcomes[0].effects.contains(.grown))
            // A feature ending just before the run is not offered an Extend choice for an A inside it.
            let before = try placed([(10, 10, "A")], [on("3..8")])
            #expect(before.staged.script.steps == [replace(9, 9, "A")] && before.plan.insertionChoices.isEmpty && before.plan.outcomes[0].status == .unchanged)
            // A canonical placement that lands on no boundary is kept.
            let inside = try placed([(10, 11, "")], [on("2..30")])
            #expect(inside.staged.script.steps == [replace(8, 9, "")] && !inside.staged.changes[0].isRepositioned)
            // Circular records follow the same rule away from the origin.
            let circle = try placed([(11, 12, "")], [on("9..12")], circular: true)
            #expect(try circle.staged.script.steps == [replace(9, 10, "")] && (locations(circle.plan)) == [on("9..11")])
        }
    }

    @Test func dinucleotideRepeatIndelsAvoidFeatureBoundariesOnBothStrands() throws {
        for strand in ["", "complement"] {
            func on(_ location: String) -> String { strand.isEmpty ? location : "\(strand)(\(location))" }
            // Deleting one CA unit of CACACA at 16..21: the canonical CA at 16–17 would trim the feature, AC at 17–18 does not.
            let deletion = try placed([(17, 19, "")], [on("16..21")])
            #expect(deletion.staged.changes[0].canonicalRange == 15..<17 && deletion.staged.changes[0].window == 15..<21)
            #expect(deletion.staged.script.steps == [replace(16, 18, "")] && deletion.staged.changes[0].referenceBases == "AC")
            #expect(try locations(deletion.plan) == [on("16..19")])
            // At the end of a feature that stops after the first unit.
            let end = try placed([(17, 19, "")], [on("12..17")])
            #expect(end.staged.script.steps == [replace(17, 19, "")] && end.plan.outcomes[0].status == .unchanged)
            // An inserted unit: canonical CA before base 16 is the feature's edge; AC after base 16 grows it.
            let insertion = try placed([(19, 19, "CA")], [on("16..21")])
            #expect(insertion.staged.changes[0].canonicalRange == 15..<15 && insertion.staged.changes[0].canonicalReplacement == "CA")
            #expect(insertion.staged.script.steps == [replace(16, 16, "AC")] && insertion.staged.changes[0].replacement == "AC")
            #expect(try locations(insertion.plan) == [on("16..23")] && insertion.plan.insertionChoices.isEmpty)
            let evidence = insertion.staged.provenance.changes[0]
            #expect(evidence.start == 16 && evidence.replacement == "AC" && evidence.canonicalStart == 15 && evidence.canonicalReplacement == "CA")
            #expect(evidence.windowStart == 15 && evidence.windowEnd == 21)
        }
    }

    @Test func placementWithoutAnInteriorChoiceKeepsTheCanonicalOne() throws {
        // AA|AA: every deletion of one A is flush with a feature end, so the canonical base 9 is deleted and
        // the first feature is trimmed, as before.
        let split = try placed([(10, 11, "")], ["9..10", "11..12"])
        #expect(split.staged.script.steps == [replace(8, 9, "")] && !split.staged.changes[0].isRepositioned)
        #expect(try locations(split.plan) == ["<9..9", "10..11"])
        // An A inserted beside a single A has only edge placements: it shifts the feature, which may be extended.
        let single = try placed([(3, 3, "A")], ["4"])
        #expect(try single.staged.script.steps == [replace(3, 3, "A")] && (locations(single.plan)) == ["5"])
        #expect(single.plan.insertionChoices.map(\.featureIDs.count) == [1])
        // A deletion in a run without features, and a substitution, have nothing to avoid.
        let plain = try placed([(10, 11, ""), (13, 14, "A")], [])
        #expect(plain.staged.script.steps == [replace(13, 14, "A"), replace(8, 9, "")])
        // A between-base site in the run is avoided like a boundary: its flanks stay unchanged.
        let site = try placed([(10, 10, "A")], ["8^9"])
        #expect(try site.staged.script.steps == [replace(9, 9, "A")] && (locations(site.plan)) == ["8^9"])
        #expect(!site.plan.outcomes[0].effects.contains(.flankChanged))
    }

    @Test func placementNeverCrossesAnotherStagedChange() throws {
        // The read deletes the first A of AAAA and changes the third to G; the feature covers the first two A.
        let edits = [(8, 9, ""), (10, 11, "G")]
        // Staged together, the deletion cannot pass the substitution, and both of its remaining placements
        // are flush with the feature's ends: the canonical one is kept.
        let both = try placed(edits, ["9..10"])
        #expect(both.staged.script.steps == [replace(10, 11, "G"), replace(8, 9, "")])
        #expect(try locations(both.plan) == ["<9..9"])
        // Staged alone, it can move past the feature, which then keeps both of its bases.
        let alone = try placed(edits, ["9..10"], accept: [0])
        #expect(alone.staged.changes.map(\.kind) == [.deletion] && alone.staged.script.steps == [replace(10, 11, "")])
        #expect(alone.plan.outcomes[0].status == .unchanged)
    }

    /// Brute-force oracle for placement, classified with the full feature engine: a single staged indel is
    /// applied at its canonical placement unless that lands on a feature boundary, and then at the leftmost
    /// equivalent placement that lands on none. The DNA never changes.
    @Test func placementMatchesEngineOracle() throws {
        var random = Phase3Random(state: 0x91_ACE5)
        var moved = 0, kept = 0
        for iteration in 0..<200 {
            let alphabet: [Character] = iteration % 3 == 2 ? ["A", "C", "G", "T"] : ["A", "C"]
            let length = random.int(14...36), circular = iteration % 4 == 3
            let text = String((0..<length).map { _ in alphabet.randomElement(using: &random)! }), bases = Array(text)
            let edit: (Int, Int, String)
            if random.bool() {
                let k = random.int(1...2), a = random.int(2...(length - k - 2))
                edit = (a, a + k, "")
            } else {
                let a = random.int(2...(length - 2))
                edit = (a, a, String((0..<random.int(1...2)).map { _ in alphabet.randomElement(using: &random)! }))
            }
            // Features with ends and sites near the edit, on both strands.
            var features = [String]()
            for index in 0..<random.int(1...4) {
                let s = random.int(max(1, edit.0 - 4)...min(length - 1, edit.0 + 3)), e = random.int(s...min(length, s + random.int(0...6)))
                switch index % 4 {
                case 0: features.append(s == e ? "\(s)" : "\(s)..\(e)")
                case 1: features.append("complement(\(s)..\(max(s, e)))")
                case 2: features.append(e > s + 1 ? "join(\(s)..\(s + 1),\(s + 2)..\(max(s + 2, e)))" : "\(s)..\(s + 1)")
                default: features.append("\(s)^\(s + 1)")
                }
            }
            let ref = reference(text, circular: circular)
            let (top, bottom) = rows(text, [edit])
            let target = Array(bottom.filter { $0 != "-" })
            let review = try ChangeReview(comparisons: [aligned(ref, top, bottom, id: "read")])
            guard review.proposals.count == 1, let proposal = review.proposals.first, proposal.isEligible else { continue }
            let record = try FeatureTransformTests.content(text, circular ? .circular : .linear, features.map { ("misc_feature", $0, []) })
            let staged = try review.stage(ChangeSelection(accepted: [0]), against: record)
            #expect(try staged.apply(to: ref) == String(target), "iteration \(iteration): \(text) \(edit)")
            // Every placement in the window that yields the read.
            let k = proposal.range.count, m = proposal.replacement.count
            let window = proposal.window
            let candidates: [DNAPrimitive] = k > 0
                ? (window.lowerBound...(window.upperBound - k)).filter { Array(bases[..<$0] + bases[($0 + k)...]) == target }.map { replace($0, $0 + k, "") }
                : (window.lowerBound...window.upperBound).compactMap { bond in
                    let inserted = String(target[bond..<(bond + m)])
                    return Array(bases[..<bond]) + Array(inserted) + Array(bases[bond...]) == target ? replace(bond, bond, inserted) : nil
                }
            #expect(candidates.contains(proposal.edit) && candidates.count == (k > 0 ? window.count - k + 1 : window.count + 1), "iteration \(iteration)")
            func lands(_ primitive: DNAPrimitive) throws -> Bool {
                let plan = try FeatureTransform.plan(record: record, edits: EditScript([primitive]))
                return !plan.insertionChoices.isEmpty || plan.outcomes.contains {
                    $0.status == .removed || !$0.effects.isDisjoint(with: [.trimmed, .partsRemoved, .flankChanged])
                }
            }
            var expected = proposal.edit
            if try lands(proposal.edit), let clean = try candidates.first(where: { try !lands($0) }) { expected = clean }
            #expect(staged.script.steps == [expected], "iteration \(iteration): \(text) \(edit) \(features)")
            if expected != proposal.edit { moved += 1 } else { kept += 1 }
        }
        #expect(moved >= 20 && kept >= 20)
    }

    // MARK: Properties

    /// Brute-force oracle: every placement of an indel that yields the same molecule is equivalent; the
    /// proposal is the leftmost and its window spans them all.
    @Test func normalizationMatchesBruteForceOracle() throws {
        var random = Phase3Random(state: 0x5EC_DECC)
        for iteration in 0..<80 {
            let length = random.int(12...36)
            let alphabet: [Character] = iteration % 2 == 0 ? ["A", "T"] : ["A", "C", "G", "T"]
            let text = String((0..<length).map { _ in alphabet.randomElement(using: &random)! })
            let ref = reference(text), bases = Array(text)
            var placements = [SequenceComparison]()
            let expected: (range: Range<Int>, replacement: String, window: Range<Int>)
            if iteration % 3 == 0 {
                let k = random.int(1...3), a = random.int(0...(length - k))
                let target = Array(bases[..<a] + bases[(a + k)...])
                let starts = (0...(length - k)).filter { Array(bases[..<$0] + bases[($0 + k)...]) == target }
                for start in starts {
                    placements.append(aligned(ref, text, String(bases[..<start]) + String(repeating: "-", count: k) + String(bases[(start + k)...]), id: "d\(start)"))
                }
                expected = (starts[0]..<(starts[0] + k), "", starts[0]..<(starts.last! + k))
            } else {
                let m = random.int(1...3), p = random.int(0...length)
                let inserted = (0..<m).map { _ in alphabet.randomElement(using: &random)! }
                let target = Array(bases[..<p]) + inserted + Array(bases[p...])
                let bonds = (0...length).filter { Array(bases[..<$0]) + Array(target[$0..<($0 + m)]) + Array(bases[$0...]) == target }
                for bond in bonds {
                    placements.append(aligned(ref, String(bases[..<bond]) + String(repeating: "-", count: m) + String(bases[bond...]),
                                              String(bases[..<bond]) + String(target[bond..<(bond + m)]) + String(bases[bond...]), id: "i\(bond)"))
                }
                expected = (bonds[0]..<bonds[0], String(target[bonds[0]..<(bonds[0] + m)]), bonds[0]..<bonds.last!)
            }
            let proposals = try ChangeReview(comparisons: placements).proposals
            #expect(proposals.count == 1, "iteration \(iteration): \(text)")
            guard let proposal = proposals.first else { continue }
            #expect(proposal.range == expected.range && proposal.replacement == expected.replacement && proposal.window == expected.window,
                    "iteration \(iteration): \(text)")
            #expect(proposal.support.count == placements.count && proposal.isEligible)
            #expect(try EditScript([proposal.edit]).apply(to: text, topology: .linear) == placements[0].query.bases, "iteration \(iteration)")
        }
    }

    /// Whatever gaps an alignment chooses, including adjacent mixed events and gaps placed anywhere in a
    /// repeat, accepting all of one read's changes reproduces that read and none of them conflict.
    @Test func arbitraryAlignmentsRoundTrip() throws {
        var random = Phase3Random(state: 0xA11_6ED)
        for iteration in 0..<300 {
            let alphabet: [Character] = iteration % 2 == 0 ? ["A", "C"] : ["A", "C", "G", "T"]
            let text = String((0..<random.int(6...40)).map { _ in alphabet.randomElement(using: &random)! })
            var top = "", bottom = ""
            for base in text {
                while random.int(0...9) == 0 { top.append("-"); bottom.append(alphabet.randomElement(using: &random)!) }
                top.append(base)
                switch random.int(0...9) {
                case 0: bottom.append("-")
                case 1: bottom.append(alphabet.filter { $0 != base }.randomElement(using: &random)!)
                default: bottom.append(base)
                }
            }
            if random.int(0...3) == 0 { top.append("-"); bottom.append(alphabet.randomElement(using: &random)!) }
            let read = bottom.filter { $0 != "-" }
            guard !read.isEmpty, read != text else { continue }
            let ref = reference(text)
            let review = try ChangeReview(comparisons: [aligned(ref, top, bottom, id: "r")])
            #expect(review.conflicts.isEmpty && review.proposals.allSatisfy(\.isEligible), "iteration \(iteration): \(top) / \(bottom)")
            guard !review.proposals.isEmpty, review.proposals.allSatisfy(\.isEligible) else { continue }
            let staged = try review.stage(ChangeSelection(accepted: Set(review.proposals.map(\.id))))
            #expect(try staged.apply(to: ref) == read, "iteration \(iteration): \(top) / \(bottom)")
            #expect(try staged.plan(record: FeatureTransformTests.content(text, .linear, [])).bases == read, "iteration \(iteration)")
        }
    }

    /// Accepting every change that identical reads show reproduces them, whatever the aligner's gap
    /// placement, and the rerun then agrees exactly.
    @Test func acceptingAllChangesReproducesTheReads() throws {
        var random = Phase3Random(state: 0xACCE_97ED)
        var checked = 0
        for iteration in 0..<30 {
            let length = random.int(120...220)
            var bases = (0..<length).map { _ in ["A", "C", "G", "T"].randomElement(using: &random)! }
            // Plant a homopolymer and a tandem repeat so indels can slide.
            let run = random.int(10...(length / 2 - 1))
            for i in run..<(run + 5) { bases[i] = "A" }
            let tandem = random.int((length / 2)...(length - 13))
            for i in 0..<8 { bases[tandem + i] = i % 2 == 0 ? "C" : "A" }
            let text = bases.joined()
            var changes = [(Int, Int, String)](), position = 4
            while changes.count < 6 {
                position += random.int(14...40)
                guard position < length - 8 else { break }
                func substitution(_ start: Int, _ k: Int) -> (Int, Int, String) {
                    (start, start + k, (0..<k).map { offset -> String in
                        let old = bases[start + offset]
                        return ["A", "C", "G", "T"].filter { $0 != old }.randomElement(using: &random)!
                    }.joined())
                }
                func insertion() -> String { (0..<random.int(1...4)).map { _ in ["A", "C", "G", "T"].randomElement(using: &random)! }.joined() }
                switch random.int(0...4) {
                case 0: changes.append(substitution(position, random.int(1...3)))
                case 1: changes.append((position, position + random.int(1...4), ""))
                case 2: changes.append((position, position, insertion()))
                // A substitution directly before an indel: the indel must not slide across it.
                case 3: changes.append(substitution(position, 1)); changes.append((position + 1, position + 1 + random.int(1...3), ""))
                default: changes.append(substitution(position, 1)); changes.append((position + 1, position + 1, insertion()))
                }
            }
            let read = edited(changes, in: text)
            let reverse = iteration % 2 == 1
            let ref = reference(text)
            let comparisons = try compare(ref, [("x", reverse ? ComparisonEngine.reverseComplement(read) : read), ("y", read)])
            guard comparisons.allSatisfy({ $0.placed && $0.alternativePlacements == 0 }) else { continue }
            let review = try ChangeReview(comparisons: comparisons)
            #expect(review.conflicts.isEmpty && review.proposals.allSatisfy { $0.isEligible && $0.support.count == 2 }, "iteration \(iteration)")
            let staged = try review.stage(ChangeSelection(accepted: Set(review.unconflictedEligible)))
            #expect(try staged.apply(to: ref) == read, "iteration \(iteration)")
            let rerun = try review.rerun(against: try staged.updatedReference(ref))
            #expect(rerun.comparisons.allSatisfy { $0.differences.isEmpty } && rerun.proposals.isEmpty, "iteration \(iteration)")
            checked += 1
        }
        #expect(checked >= 25)
    }
}
