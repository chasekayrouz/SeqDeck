import Foundation
import Testing
@testable import SeqDeckCore

struct FeaturePasteTests {
    typealias Fixture = FeatureTransformTests

    @Test func wholeCircleIncludesFeaturesAcrossTheCut() throws {
        let source = try Fixture.content(Fixture.dna(30), .circular, [
            ("CDS", "6..25", [("translation", "")]), ("misc_feature", "join(26..30,1..5)", []),
            ("misc_feature", "14^15", []), ("misc_feature", "30^1", []),
            ("misc_feature", "order(6..25,27..29)", [])
        ])
        let target = try Fixture.content("ACGTACGTACGTACGTACGT", .linear, [])
        let copy = PasteSource(recordID: UUID().uuidString, versionID: UUID().uuidString, content: source,
                               region: SequenceRegion(start: 14, count: 30, length: 30, circular: true)!)
        let plan = try FeatureTransform.planPaste(from: copy, into: target, at: .insertion(bond: 5))
        #expect(plan.carried.map(\.feature.rawLocation) == ["join(27..35,6..16)", "17..26", "21^22"])
        #expect(plan.carried.allSatisfy { !$0.clipped })
        #expect(plan.carried[0].feature.values("translation") == source.features[0].values("translation"))
        #expect(plan.notCarried.map(\.reason) == [.siteOnBoundary, .blocked(.orderNeedsJoin)])
        #expect(plan.needsReview && plan.canCommit && !plan.isNoOp)
        _ = try plan.apply()
    }

    @Test func containedPasteMatchesIndependentPerBaseMap() throws {
        for seed in 0..<120 {
            let n = 16 + seed % 49, circular = seed % 2 == 0
            let start = (seed * 17) % n
            let count = circular ? 1 + seed % n : 1 + seed % (n - start)
            let middle = n / 2
            let source = try Fixture.content(Fixture.dna(n, seed: UInt64(seed)), circular ? .circular : .linear, [
                ("CDS", "2..\(n - 1)", [("translation", "")]),
                ("misc_feature", "complement(join(1..3,\(n - 3)..\(n)))", []),
                ("misc_feature", "\(middle)^\(middle + 1)", []),
                ("misc_feature", "\(1 + seed % n)", [])
            ])
            let target = try Fixture.content(Fixture.dna(20), .linear, [])
            let region = SequenceRegion(start: start, count: count, length: n, circular: circular)!
            let reverse = seed % 3 == 0, bond = seed % 21
            let copy = PasteSource(recordID: UUID().uuidString, versionID: UUID().uuidString, content: source, region: region)
            let plan = try FeatureTransform.planPaste(from: copy, into: target, at: .insertion(bond: bond),
                                                      options: PasteOptions(reverseComplement: reverse))
            let sourceBytes = Array(source.bases.utf8)
            let selected = region.ranges.flatMap { Array(sourceBytes[$0]) }
            let expectedDNA = reverse ? selected.reversed().map { DNAAlphabet.complement($0) } : selected
            #expect(Array(plan.fragment.utf8) == expectedDNA, "seed \(seed)")
            for feature in source.features {
                let contained = feature.location.segments.allSatisfy { segment in
                    segment.range.allSatisfy { ($0 - start + n) % n < count }
                } && feature.location.betweenSites.allSatisfy { site in
                    let offset = (site.right - start + n) % n
                    return offset > 0 && offset < count
                }
                let carried = plan.carried.first { $0.sourceFeatureID == feature.id }
                #expect((carried != nil) == contained, "seed \(seed), \(feature.rawLocation)")
                guard let carried else { continue }
                var expected = [(Int, Strand)]()
                for segment in feature.location.segments {
                    let positions = segment.strand == .forward ? Array(segment.range) : Array(segment.range.reversed())
                    expected += positions.map { position in
                        let offset = (position - start + n) % n
                        let strand = reverse ? (segment.strand == .forward ? Strand.reverse : .forward) : segment.strand
                        return (bond + (reverse ? count - 1 - offset : offset), strand)
                    }
                }
                let actual = carried.feature.location.segments.flatMap { segment -> [(Int, Strand)] in
                    let positions = segment.strand == .forward ? Array(segment.range) : Array(segment.range.reversed())
                    return positions.map { ($0, segment.strand) }
                }
                #expect(actual.map { $0.0 } == expected.map { $0.0 }, "seed \(seed)")
                #expect(actual.map { $0.1 } == expected.map { $0.1 }, "seed \(seed)")
                #expect(carried.feature.values("translation") == feature.values("translation"))
                for (old, new) in zip(feature.location.betweenSites, carried.feature.location.betweenSites) {
                    let offset = (old.right - start + n) % n
                    #expect(new.right == bond + (reverse ? count - offset : offset))
                }
            }
            let result = try plan.apply()
            #expect(Set(result.features.map(\.id)).isDisjoint(with: source.features.map(\.id)))
        }
    }

    @Test func reversePasteEqualsReverseComplementThenPaste() throws {
        let source = try Fixture.content(Fixture.dna(60), .linear, [
            ("CDS", "complement(12..45)", [("translation", "")]),
            ("tRNA", "11..50", [("anticodon", "(pos:complement(20..22),aa:Phe,seq:gaa)")]),
            ("misc_feature", "25^26", [])
        ])
        let target = try Fixture.content(Fixture.dna(30), .linear, [])
        let region = SequenceRegion(start: 10, count: 40, length: 60, circular: false)!
        let reversed = try FeatureTransform.plan(record: source, edits: .reverseComplement).apply()
        let mirrored = SequenceRegion(start: 10, count: 40, length: 60, circular: false)!
        let a = try FeatureTransform.planPaste(from: PasteSource(recordID: "r", versionID: "v", content: source, region: region),
                                               into: target, at: .insertion(bond: 15), options: PasteOptions(reverseComplement: true))
        let b = try FeatureTransform.planPaste(from: PasteSource(recordID: "r", versionID: "v", content: reversed, region: mirrored),
                                               into: target, at: .insertion(bond: 15))
        #expect(a.fragment == b.fragment)
        #expect(a.carried.map(\.feature.location) == b.carried.map(\.feature.location))
        #expect(a.carried.map(\.feature.qualifiers) == b.carried.map(\.feature.qualifiers))
    }

    @Test func clippedCDSFrameAndExceptionCases() throws {
        let source = try Fixture.content(Fixture.dna(90), .linear, [
            ("CDS", "11..70", [("codon_start", "1"), ("translation", "")]),
            ("CDS", "complement(11..70)", [("codon_start", "2"), ("translation", "")]),
            ("CDS", "11..70", [("exception", "RNA editing")]),
            ("tRNA", "11..70", [("anticodon", "(pos:15..17,aa:Phe,seq:gaa)")]),
            ("misc_feature", "join(12..20,80..85)", [])
        ])
        let target = try Fixture.content(Fixture.dna(40), .linear, [])
        let region = SequenceRegion(start: 20, count: 40, length: 90, circular: false)!
        let plan = try FeatureTransform.planPaste(from: PasteSource(recordID: "r", versionID: "v", content: source, region: region),
                                                  into: target, at: .insertion(bond: 0), options: PasteOptions(includeClipped: true))
        #expect(plan.carried.map(\.feature.rawLocation) == ["<1..>40", "complement(<1..>40)"])
        #expect(plan.carried.map { $0.feature.values("codon_start") } == [["3"], ["1"]])
        #expect(plan.carried.allSatisfy { $0.clipped && $0.effects.contains(.translationSuperseded) })
        #expect(plan.notCarried.map(\.reason) == [.blocked(.translationExceptionChanged), .blocked(.coordinateQualifierChangesBases)])
        for carried in plan.carried {
            let protein = try #require(Translation.evaluate(carried.feature, bases: plan.edit.bases)?.derived)
            #expect(carried.feature.values("translation") == [protein.hasSuffix("*") ? String(protein.dropLast()) : protein])
            #expect(carried.feature.values("note").count == 1)
        }
        _ = try plan.apply()
    }

    @Test func targetOriginCrossingAndFreshIdentityValidation() throws {
        let source = try Fixture.content("ACGTTG", .linear, [("misc_feature", "1..6", [])])
        let target = try Fixture.content("AAAAAAAAAAAA", .circular, [])
        let sourceRegion = SequenceRegion(start: 0, count: 6, length: 6, circular: false)!
        let copy = PasteSource(recordID: "r", versionID: "v", content: source, region: sourceRegion)
        // Equal-length crossing: keep target origin; the carried feature wraps.
        let sameLength = SequenceRegion(start: 9, count: 6, length: 12, circular: true)!
        let same = try FeatureTransform.planPaste(from: copy, into: target, at: .replacement(sameLength))
        #expect(same.edit.origin == nil && same.edit.bases == "TTGAAAAAAACG")
        #expect(same.carried[0].feature.rawLocation == "join(10..12,1..3)")
        _ = try same.apply()
        // A length-changing crossing paste moves the origin to the fragment.
        let different = SequenceRegion(start: 9, count: 4, length: 12, circular: true)!
        let moved = try FeatureTransform.planPaste(from: copy, into: target, at: .replacement(different))
        #expect(moved.edit.bases == "ACGTTGAAAAAAAA" && moved.edit.origin?.sideEffect == true)
        #expect(moved.carried[0].feature.rawLocation == "1..6")
        _ = try moved.apply()
        for id in ["bad", source.features[0].id, source.features[0].id.lowercased()] {
            #expect(throws: (any Error).self) {
                try FeatureTransform.planPaste(from: copy, into: target, at: .insertion(bond: 0), newID: { id })
            }
        }
        let two = try Fixture.content("ACGTTG", .linear, [("misc_feature", "1..3", []), ("misc_feature", "4..6", [])])
        let duplicateID = UUID().uuidString
        #expect(throws: (any Error).self) {
            try FeatureTransform.planPaste(from: PasteSource(recordID: "r", versionID: "v", content: two, region: sourceRegion),
                                           into: target, at: .insertion(bond: 0), newID: { duplicateID })
        }
        let wrong = SequenceRegion(start: 0, count: 4, length: 8, circular: false)!
        #expect(throws: (any Error).self) {
            try FeatureTransform.planPaste(from: PasteSource(recordID: "r", versionID: "v", content: source, region: wrong),
                                           into: target, at: .insertion(bond: 0))
        }
    }
}
