import Foundation
import Testing
@testable import SeqDeckCore

struct FeatureTransformSemanticsTests {
    typealias Fixture = FeatureTransformTests

    @Test func rotationAndReverseComplementAlgebra() throws {
        let locations = ["<7..>31", "complement(<7..>31)", "join(51..64,1..5)",
                         "complement(join(51..64,1..5))", "join(7..12,21..40)",
                         "join(complement(7..12),21..40)", "join(7..12,J00194.1:4..7,31^32)",
                         "order(7..12,21..40)", "complement(order(7..12,21..40))"]
        for location in locations {
            let original = try Fixture.content(Fixture.dna(64), .circular, [("misc_feature", location, [])])
            let twice = try FeatureTransform.plan(record: original, edits: .reverseComplement + .reverseComplement)
            if !location.contains("complement(order(") {
                #expect(twice.isNoOp && twice.outcomes[0].after == original.features[0])
            }
            let flipped = try FeatureTransform.plan(record: original, edits: .reverseComplement).apply()
            let back = try FeatureTransform.plan(record: flipped, edits: .reverseComplement).apply()
            if !location.contains("complement(order(") {
                #expect(back.features.map(\.location) == original.features.map(\.location))
            } else {
                // The ADR's T/R table distributes this complement over order(); N4
                // refactors join() only. The ordered, stranded traversal is identical.
                #expect(back.features[0].location.segments == original.features[0].location.segments)
            }
            for k in 1..<64 {
                let first = try FeatureTransform.plan(record: original, edits: EditScript([.rotate(origin: k)]))
                if first.canCommit {
                    let returned = try FeatureTransform.plan(record: first.apply(), edits: EditScript([.rotate(origin: 64 - k)]))
                    #expect(returned.outcomes[0].after?.location == original.features[0].location, "\(location), k=\(k)")
                }
            }
            if !location.contains("order(") {
                for a in stride(from: 1, to: 64, by: 9) {
                    for b in stride(from: 1, to: 64, by: 11) {
                        let composed = try FeatureTransform.plan(record: original, edits: EditScript([.rotate(origin: a), .rotate(origin: b)]))
                        let single = try FeatureTransform.plan(record: original, edits: .setOrigin((a + b) % 64, length: 64, topology: .circular))
                        #expect(composed.outcomes[0].after?.location == single.outcomes[0].after?.location)
                    }
                }
            }
        }
    }

    @Test func insertionDeletionAndNonoverlappingEditsAlgebra() throws {
        for circular in [false, true] {
            let record = try Fixture.content(Fixture.dna(64), circular ? .circular : .linear, [
                ("misc_feature", "<7..>31", []), ("misc_feature", "complement(join(7..12,21..40))", []),
                ("misc_feature", "join(21..30,31..40)", []), ("misc_feature", "30^31", []),
                ("misc_feature", "join(51..64,1..5)", [])
            ])
            for bond in 0...64 {
                let script = EditScript([.replace(start: bond, end: bond, bases: "GTA"),
                                         .replace(start: bond, end: bond + 3, bases: "")])
                let plan = try FeatureTransform.plan(record: record, edits: script)
                #expect(plan.isNoOp, "bond \(bond), circular \(circular)")
                #expect(try plan.apply() == record)
            }
            // Two initial-coordinate intervals, with the second adjusted after the first.
            let leftThenRight = EditScript([.replace(start: 5, end: 9, bases: "A"),
                                           .replace(start: 47, end: 49, bases: "GGGG")])
            let rightThenLeft = EditScript([.replace(start: 50, end: 52, bases: "GGGG"),
                                           .replace(start: 5, end: 9, bases: "A")])
            let a = try FeatureTransform.plan(record: record, edits: leftThenRight).apply()
            let b = try FeatureTransform.plan(record: record, edits: rightThenLeft).apply()
            #expect(a == b)
        }
    }

    @Test func normalizationLimitsDoNotChangeTraversalOrSites() throws {
        let dna = Fixture.dna(100)
        let authored = try Fixture.content(dna, .circular, [("misc_feature", "join(1..4,5..9)", [])])
        // Within one operation the run knows the junction it moved to the origin is authored,
        // so N3 keeps it and the round trip is exact.
        let plan = try FeatureTransform.plan(record: authored, edits: EditScript([.rotate(origin: 4), .rotate(origin: 96)]))
        #expect(plan.isNoOp && plan.outcomes[0].after == authored.features[0])
        // Across two versions the stored join(97..100,1..5) carries no history: its origin
        // junction is an origin artefact, and the second Set Origin merges it (N3).
        let moved = try FeatureTransform.plan(record: authored, edits: EditScript([.rotate(origin: 4)])).apply()
        #expect(moved.features[0].rawLocation == "join(97..100,1..5)")
        let back = try FeatureTransform.plan(record: moved, edits: EditScript([.rotate(origin: 96)]))
        #expect(back.outcomes[0].after?.rawLocation == "1..9" && back.outcomes[0].effects.contains(.mergedAtOrigin))
        #expect(FeatureTransform.traversal(back.outcomes[0].after!.location, Array(back.bases.utf8)) ==
                FeatureTransform.traversal(authored.features[0].location, Array(dna.utf8)))
        let ordered = try Fixture.content(dna, .linear, [("misc_feature", "complement(order(10..20,30..40))", [])])
        let twice = try FeatureTransform.plan(record: ordered, edits: .reverseComplement + .reverseComplement)
        #expect(twice.outcomes[0].after?.rawLocation == "order(complement(30..40),complement(10..20))")
        #expect(twice.outcomes[0].after?.location.segments == ordered.features[0].location.segments)
        // Sites and remotes obey the T/R table without invented strand information.
        let siteUnder = try Fixture.content(dna, .linear, [("misc_feature", "complement(join(10..20,25^26))", [])])
        #expect(try FeatureTransform.plan(record: siteUnder, edits: .reverseComplement + .reverseComplement).outcomes[0].after?.rawLocation ==
                "join(25^26,complement(10..20))")
        let mixed = try Fixture.content(dna, .circular, [("misc_feature", "complement(join(30^31,J00194.1:1..3,10..20))", [])])
        let flipped = try FeatureTransform.plan(record: mixed, edits: .reverseComplement)
        #expect(flipped.outcomes[0].after?.rawLocation == "join(81..91,complement(J00194.1:1..3),70^71)")
        #expect(try FeatureTransform.plan(record: mixed, edits: .reverseComplement + .reverseComplement).outcomes[0].after?.location.segments ==
                mixed.features[0].location.segments)
    }

    @Test func remoteOnlyAndTopologyQualifierSites() throws {
        let empty = try Fixture.content(Fixture.dna(100), .circular, [])
        let explicit = try FeatureTransform.plan(record: empty, edits: EditScript([.rotate(origin: 10), .replace(start: 30, end: 30, bases: "AA")]))
        #expect(explicit.origin == OriginChange(oldBase: 10, sideEffect: false) && !explicit.needsReview)
        let remote = try Fixture.content(Fixture.dna(100), .circular, [("misc_feature", "J00194.1:100..202", [])])
        for script in [Fixture.insert(2, at: 50), EditScript([.rotate(origin: 10)]), .reverseComplement] {
            let plan = try FeatureTransform.plan(record: remote, edits: script)
            #expect(plan.removed.count == 1 && plan.needsReview)
            #expect(try plan.apply().features.isEmpty)
        }
        let withRemote = try Fixture.content(Fixture.dna(100), .linear, [("misc_feature", "join(41..50,J00194.1:100..202)", [])])
        #expect(try FeatureTransform.plan(record: withRemote, edits: Fixture.delete(41, 50)).removed.count == 1)
        let qualifierSite = try Fixture.content(Fixture.dna(100), .circular, [("misc_feature", "10..20", [("tag_peptide", "100^1")])])
        #expect(FeatureTransform.planTopology(record: qualifierSite, to: .linear).blocked.first?.blockReason == .originSiteNeedsCircular)
        let same = FeatureTransform.planTopology(record: qualifierSite, to: .circular)
        #expect(same.isNoOp && !same.needsReview)
        let choice = EditOptions(removedFeatureIDs: [qualifierSite.features[0].id])
        #expect(try FeatureTransform.planTopology(record: qualifierSite, to: .linear, options: choice).apply().features.isEmpty)
        for text in ["one-of(1,2)", "X.version:4..5", "3.9", "gap(10)"] {
            let unresolved = try Fixture.content(Fixture.dna(100), .linear, [("misc_feature", text, [])])
            #expect(try FeatureTransform.plan(record: unresolved, edits: Fixture.insert(2, at: 100)).outcomes[0].after == unresolved.features[0])
            #expect(try FeatureTransform.plan(record: unresolved, edits: .reverseComplement).blocked.first?.blockReason == .unresolvedLocation)
        }
    }

    @Test func cdsTrimsPreserveEveryRemainingCodon() throws {
        for reverse in [false, true] {
            for frame in 1...3 {
                for loss in 1...34 {
                    let location = reverse ? "complement(join(11..20,31..60))" : "join(11..20,31..60)"
                    let record = try Fixture.content(Fixture.dna(90, seed: UInt64(loss)), .linear,
                                                     [("CDS", location, [("codon_start", String(frame)), ("translation", "")])])
                    // A deletion removes the first loss feature bases, including a gap
                    // when it takes a whole leading segment.
                    let a = reverse ? (loss <= 30 ? 60 - loss : 20 - (loss - 30)) : 10
                    let b = reverse ? 60 : (loss <= 10 ? 10 + loss : 30 + loss - 10)
                    let script = EditScript([.replace(start: a, end: b, bases: "")])
                    let plan = try FeatureTransform.plan(record: record, edits: script)
                    let after = try #require(plan.outcomes[0].after)
                    let expectedFrame = ((frame - 1 - loss) % 3 + 3) % 3 + 1
                    #expect(after.values("codon_start") == [String(expectedFrame)])
                    let old = try #require(Translation.evaluate(record.features[0], bases: record.bases))
                    let new = try #require(Translation.evaluate(after, bases: plan.bases))
                    let survivors = Array(0..<90).filter { !(a..<b).contains($0) }
                    let map = Dictionary(uniqueKeysWithValues: survivors.enumerated().map { ($1, $0) })
                    let expected = old.codons.filter { $0.positions.allSatisfy { map[$0] != nil } }.map {
                        TranslatedCodon(positions: $0.positions.map { map[$0]! }, aminoAcid: $0.aminoAcid)
                    }
                    #expect(new.codons == expected, "reverse \(reverse), frame \(frame), loss \(loss)")
                    #expect(plan.outcomes[0].cds?.frameShift == 0)
                }
            }
        }
    }

    @Test func translationChangesAndUnsupportedBiology() throws {
        let record = try Fixture.content("ATGAAACCCTAATTT", .linear, [("CDS", "1..12", [("translation", "")])])
        let substitutions: [(Int, Int, String)] = [(3, 6, "TGA"), (9, 12, "CCC"), (0, 3, "CCC")]
        for (index, edit) in substitutions.enumerated() {
            let plan = try FeatureTransform.plan(record: record, edits: EditScript([.replace(start: edit.0, end: edit.1, bases: edit.2)]))
            let result = try #require(plan.outcomes[0].after)
            #expect(result.rawLocation == "1..12")
            #expect(result.values("note") == ["SeqDeck previous /translation (superseded annotation): MKP"])
            #expect(plan.needsReview && plan.outcomes[0].effects.contains(.translationDerived))
            #expect(plan.outcomes[0].cds?.prematureStop == (index == 0))
            #expect(plan.outcomes[0].cds?.lostStop == (index == 1))
            #expect(plan.outcomes[0].cds?.initiationChanged == (index == 2))
            let again = try FeatureTransform.plan(record: plan.apply(), edits: EditScript([.replace(start: 12, end: 13, bases: "A")]))
            #expect(again.outcomes[0].after?.values("note").count == 1)
        }
        for qualifiers in [[("transl_table", "2")], [("pseudo", "")], [("codon_start", "x")],
                           [("transl_table", "1"), ("transl_table", "11")]] {
            let original = try Fixture.content(Fixture.dna(40), .linear, [("CDS", "4..30", qualifiers)])
            let feature = original.features[0].replacing(qualifiers: original.features[0].qualifiers +
                [AnnotationForms.qualifier("translation", "source1"), AnnotationForms.qualifier("translation", "source2")])
            let input = FeatureTransform.content(original, bases: original.bases, topology: original.topology, features: [feature])
            let plan = try FeatureTransform.plan(record: input, edits: EditScript([.replace(start: 5, end: 6, bases: "N")]))
            let result = try #require(plan.outcomes[0].after)
            #expect(result.values("translation").isEmpty && result.values("note").count == 2)
            #expect(!plan.outcomes[0].effects.contains(.translationDerived))
        }
        let absent = try Fixture.content("ATGAAACCCTAATTT", .linear, [("CDS", "1..12", [])])
        let derived = try FeatureTransform.plan(record: absent, edits: EditScript([.replace(start: 3, end: 6, bases: "TGA")]))
        #expect(derived.needsReview && derived.outcomes[0].effects.contains(.translationDerived))
    }

    @Test func rawSpellingsAndQualifierGrammar() throws {
        let record = try Fixture.content(Fixture.dna(100), .circular, [
            ("misc_feature", " join( 2..5 , 8..10 ) ", [("note", "a \"quoted\" note"), ("note", "second")]),
            ("tRNA", " 10..70 ", [("anticodon", "(pos:join(30..31,40),aa:Leu,seq:taa)"),
                                   ("rpt_unit_range", "  30..31  "), ("tag_peptide", "complement(30..32)")])
        ])
        let shift = try FeatureTransform.plan(record: record, edits: Fixture.insert(2, at: 20))
        #expect(shift.outcomes[0].after == record.features[0])
        #expect(shift.outcomes[1].after?.values("anticodon") == ["(pos:join(32..33,42),aa:Leu,seq:taa)"])
        #expect(shift.outcomes[1].after?.values("rpt_unit_range") == ["32..33"])
        // A coordinate qualifier moving on an otherwise fixed location canonicalizes it.
        let fixed = try Fixture.content(Fixture.dna(100), .linear, [("misc_feature", " 2..5 ", [("tag_peptide", "60..62")])])
        let moved = try FeatureTransform.plan(record: fixed, edits: Fixture.insert(2, at: 20))
        #expect(moved.outcomes[0].after?.rawLocation == "2..5")
        #expect(moved.outcomes[0].after?.values("tag_peptide") == ["62..64"])
        for bad in ["(pos:one-of(30,31),aa:Leu)", "(pos:30..31", "(aa:Leu,pos:30..31)", "(pos:300..301,aa:Leu)"] {
            let input = try Fixture.content(Fixture.dna(100), .linear, [("tRNA", "10..70", [("anticodon", bad)])])
            let plan = try FeatureTransform.plan(record: input, edits: Fixture.insert(1, at: 1))
            #expect(plan.blocked.first?.blockReason == .unreadableCoordinateQualifier)
        }
        for q in ["transl_except", "exception", "ribosomal_slippage"] {
            let original = try Fixture.content(Fixture.dna(100), .linear, [("CDS", "21..60", [])])
            let flag = FeatureQualifier(key: q, value: q == "transl_except" ? "(pos:25..27,aa:Sec)" : nil, raw: "/\(q)")
            let feature = original.features[0].replacing(qualifiers: [flag])
            let input = FeatureTransform.content(original, bases: original.bases, topology: .linear, features: [feature])
            #expect(try FeatureTransform.plan(record: input, edits: Fixture.insert(1, at: 30)).blocked.first?.blockReason == .translationExceptionChanged)
            #expect(try FeatureTransform.plan(record: input, edits: Fixture.insert(1, at: 5)).canCommit)
        }
    }

    @Test func inputValidationAndReplayFailClosed() throws {
        for dna in ["", "acgt", "ACGU", "ACG-", "ACGé"] {
            #expect(throws: (any Error).self) { try EditScript().apply(to: dna, topology: .linear) }
        }
        #expect(throws: (any Error).self) { try EditScript([.replace(start: 0, end: 0, bases: "A")]).lengths(from: Int.max, topology: .linear) }
        #expect(throws: (any Error).self) { try EditScript.setOrigin(0, length: -1, topology: .circular) }
        let enormous = SequenceRegion(start: Int.max - 1, count: Int.max, length: Int.max, circular: true)!
        let bounded = try EditScript.replacement(of: enormous, with: "A", topology: .circular)
        #expect(bounded.steps == [.rotate(origin: Int.max - 1), .replace(start: 0, end: Int.max, bases: "A")])
        let record = try Fixture.content(Fixture.dna(40), .linear, [("misc_feature", "10..20", [])])
        let feature = record.features[0].replacing(location: .span(start: -1, end: 20, partialStart: false, partialEnd: false))
        let invalid = FeatureTransform.content(record, bases: record.bases, topology: .linear, features: [feature])
        #expect(throws: (any Error).self) { try FeatureTransform.plan(record: invalid, edits: .reverseComplement) }
        let duplicate = FeatureTransform.content(record, bases: record.bases, topology: .linear, features: [record.features[0], record.features[0]])
        #expect(throws: (any Error).self) { try FeatureTransform.plan(record: duplicate, edits: .reverseComplement) }
        for json in [#"{"steps":[{"op":"replace","start":0,"end":1}]}"#,
                     #"{"steps":[{"op":"rotate","origin":1.5}]}"#,
                     #"{"steps":[{"op":"newer_op"}]}"#] {
            #expect(throws: (any Error).self) { try AnnotationCoding.decode(EditScript.self, json) }
        }
        let encoded = try AnnotationCoding.encode(EditScript([.replace(start: -1, end: 1, bases: "A")]))
        let decoded = try AnnotationCoding.decode(EditScript.self, encoded)
        #expect(throws: (any Error).self) { try decoded.apply(to: record.bases, topology: .linear) }
        #expect(try EditScript().apply(to: "ACGTRYSWKMBDHVN", topology: .unknown) == "ACGTRYSWKMBDHVN")
    }
}

extension RepositoryTests {
    @Test func dnaPlansLeaveImportedEvidenceAndRepositoryUntouched() async throws {
        let repo = try Repository(url: databaseURL)
        let source = genbank()
        let originalBytes = try Data(contentsOf: source)
        let id = try await repo.importSequences(urls: [source], folderID: nil)[0]
        let record = try await repo.record(id: id)
        let version = try await repo.version(id: record.versionID)
        let content = version.content
        let plans = [
            try FeatureTransform.plan(record: content, edits: .reverseComplement),
            try FeatureTransform.plan(record: content, edits: EditScript([.replace(start: 0, end: 0, bases: "GTA")]))
        ]
        for plan in plans {
            if plan.canCommit {
                let result = try plan.apply()
                #expect(result.name == content.name && result.originalHeader == content.originalHeader && result.metadata == content.metadata)
                try VersionStorage.validateContent(result, length: result.bases.utf8.count, dnaChecksum: Repository.digest(Data(result.bases.utf8)))
            }
        }
        let stored = try await repo.record(id: id)
        #expect(stored.versionID == record.versionID && stored.bases == record.bases && stored.features == record.features)
        #expect(try await repo.version(id: record.versionID).content == content)
        #expect(try await repo.originalSource(recordID: id).bytes == originalBytes)
        #expect(try Data(contentsOf: source) == originalBytes)
        try RepositorySnapshots.validate(try SQLite(path: databaseURL.path))
    }
}
