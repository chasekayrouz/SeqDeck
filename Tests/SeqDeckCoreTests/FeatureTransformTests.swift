import Foundation
import Testing
@testable import SeqDeckCore

/// ADR 0002 case table, worked examples, blocked reasons and qualifier consequences.
struct FeatureTransformTests {
    static func dna(_ length: Int, seed: UInt64 = 7) -> String {
        var state = seed
        return String((0..<length).map { _ -> Character in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Array("ACGT")[Int(state >> 62)]
        })
    }

    /// Features are (type, location, qualifiers); a "translation" qualifier gets the DNA-derived value.
    static func content(_ bases: String, _ topology: Topology = .linear, _ features: [(String, String, [(String, String)])]) throws -> RecordVersionContent {
        let length = bases.utf8.count
        let built = try features.enumerated().map { index, item -> SequenceFeature in
            var qualifiers = try item.2.filter { $0.0 != "translation" }.map { try AnnotationForms.makeQualifier($0.0, $0.1) }
            var feature = try AnnotationForms.newFeature(type: item.0, label: "f\(index)", location: item.1, qualifiers: qualifiers, provenance: "test", length: length)
            if item.2.contains(where: { $0.0 == "translation" }), let derived = Translation.evaluate(feature, bases: bases)?.derived {
                qualifiers.append(try AnnotationForms.makeQualifier("translation", derived.hasSuffix("*") ? String(derived.dropLast()) : derived))
                feature = try AnnotationForms.newFeature(type: item.0, label: "f\(index)", location: item.1, qualifiers: qualifiers, provenance: "test", length: length)
            }
            return feature.replacing(ordinal: index)
        }
        return RecordVersionContent(name: "Test", originalHeader: "", bases: bases, topology: topology, metadata: nil, features: built, notes: nil)
    }

    static func insert(_ count: Int, at bond: Int) -> EditScript { EditScript([.replace(start: bond, end: bond, bases: String(repeating: "A", count: count))]) }
    static func delete(_ first: Int, _ last: Int) -> EditScript { EditScript([.replace(start: first - 1, end: last, bases: "")]) }
    static func replace(_ first: Int, _ last: Int, by count: Int) -> EditScript {
        EditScript([.replace(start: first - 1, end: last, bases: String(repeating: "G", count: count))])
    }
    static func region(_ first: Int, _ last: Int, _ n: Int) -> SequenceRegion {
        SequenceRegion(start: first - 1, count: (last - first + n) % n + 1, length: n, circular: true)!
    }

    enum Expected: Equatable { case kept, text(String), removed, blocked(FeatureBlockReason) }

    /// One feature through one script: the outcome as kept spelling, canonical text, removal or block.
    func outcome(_ location: String, n: Int = 100, type: String = "misc_feature",
                 _ script: EditScript, extend: Bool = false) throws -> (Expected, FeatureOutcome, EditPlan) {
        try outcome(location, n: n, .linear, type: type, script, extend: extend)
    }

    func outcome(_ location: String, n: Int = 100, _ topology: Topology, type: String = "misc_feature",
                 _ script: EditScript, extend: Bool = false) throws -> (Expected, FeatureOutcome, EditPlan) {
        let record = try Self.content(Self.dna(n), topology, [(type, location, [])])
        var options = EditOptions()
        if extend {
            let probe = try FeatureTransform.plan(record: record, edits: script)
            let step = try #require(probe.insertionChoices.first { $0.featureIDs == [record.features[0].id] }?.step)
            options.extensions = [FeatureExtension(step: step, featureID: record.features[0].id)]
        }
        let plan = try FeatureTransform.plan(record: record, edits: script, options: options)
        if extend { #expect(plan.options.extensions.count == 1) }
        let result = plan.outcomes[0]
        switch result.status {
        case .removed: return (.removed, result, plan)
        case .blocked: return (.blocked(try #require(result.blockReason)), result, plan)
        default:
            let after = try #require(result.after)
            // Invariants after every transform.
            try after.location.validate(length: plan.lengthAfter)
            #expect(try LocationParser.parse(after.location.insdcText, length: plan.lengthAfter) == after.location)
            #expect(try LocationParser.parse(after.rawLocation, length: plan.lengthAfter) == after.location)
            if after.location == record.features[0].location { #expect(after.rawLocation == record.features[0].rawLocation); return (.kept, result, plan) }
            return (.text(after.rawLocation), result, plan)
        }
    }

    @Test func caseTableInsertions() throws {
        let bond30 = Self.insert(5, at: 30)
        let rows: [(String, String, Expected)] = [
            ("I1", "10..20", .kept), ("I2", "40..50", .text("45..55")), ("I3", "20..40", .text("20..45")),
            ("I4", "31..40", .text("36..45")), ("I5", "21..30", .kept), ("I6", "join(21..30,41..50)", .text("join(21..30,46..55)")),
            ("I7", "join(21..30,31..40)", .text("join(21..35,36..45)")), ("I8", "order(21..30,31..40)", .text("order(21..30,36..45)")),
            ("I9", "30^31", .kept), ("I10", "40^41", .text("45^46")), ("I11", "complement(20..40)", .text("complement(20..45)")),
            ("I12", "<20..40", .text("<20..45")), ("I13", "(25.27)..40", .blocked(.unresolvedLocation)),
            ("I14", "join(10..20,J00194.1:100..202)", .kept)
        ]
        for (id, location, expected) in rows { #expect(try outcome(location, bond30).0 == expected, "\(id)") }
        #expect(try outcome("31..40", bond30, extend: true).0 == .text("31..45"))
        #expect(try outcome("21..30", bond30, extend: true).0 == .text("21..35"))
        let (_, i4, _) = try outcome("31..40", type: "CDS", bond30, extend: true)
        #expect(i4.after?.values("codon_start") == ["3"] && i4.effects.contains(.extended), "I4 CDS: /codon_start 1 + 5 mod 3")
        let (_, i9, _) = try outcome("30^31", bond30)
        #expect(i9.effects.contains(.flankChanged) && i9.category == .flankChanged)
        // A grown, shifted or junction-absorbing feature offers no Extend choice.
        let plan = try FeatureTransform.plan(record: try Self.content(Self.dna(100), .linear, [("a", "21..30", []), ("b", "31..40", []), ("c", "20..40", []),
                                                                                                ("d", "join(21..30,31..40)", []), ("e", "40..50", [])]), edits: bond30)
        #expect(plan.insertionChoices.map(\.featureIDs) == [[plan.record.features[0].id, plan.record.features[1].id]])
    }

    @Test func caseTableDeletionsAndReplacements() throws {
        let d = Self.delete(41, 50), r = Self.replace(41, 50, by: 4)
        let rows: [(String, String, EditScript, Expected)] = [
            ("D1", "60..70", d, .text("50..60")), ("D2", "30..60", d, .text("30..50")), ("D3", "41..50", d, .removed), ("D3", "43..47", d, .removed),
            ("D4", "35..45", d, .text("35..>40")), ("D5", "45..55", d, .text("<41..45")), ("D6", "41..60", d, .text("<41..50")),
            ("D7", "complement(41..60)", d, .text("complement(<41..50)")), ("D8", "join(30..45,48..60)", d, .text("join(30..40,41..50)")),
            ("D9", "join(30..35,41..50,55..60)", d, .text("join(30..35,45..50)")), ("D10", "join(41..50,55..60)", d, .text("<45..50")),
            ("D11", "order(30..35,41..50)", d, .text("30..>35")), ("D12", "45^46", d, .removed), ("D12", "40^41", d, .kept),
            ("D12", "50^51", d, .text("40^41")),
            ("R1", "30..60", r, .text("30..54")), ("R2", "41..50", r, .removed), ("R3", "41..60", r, .text("41..54")),
            ("R4", "30..50", r, .text("30..44")), ("R5", "35..45", r, .text("35..>40")), ("R6", "45..55", r, .text("<45..49"))
        ]
        for (id, location, script, expected) in rows { #expect(try outcome(location, script).0 == expected, "\(id) \(location)") }
        let (_, d12, _) = try outcome("50^51", d)
        #expect(d12.effects.contains(.flankChanged))
        let (_, d4, _) = try outcome("35..45", d)
        #expect(d4.category == .trimmed)
        let (_, d8, _) = try outcome("join(30..45,48..60)", d)
        #expect(d8.category == .basesChanged && !d8.effects.contains(.trimmed))
    }

    @Test func caseTableSubstitutionOriginAndReverseComplement() throws {
        let substitute = EditScript([.replace(start: 40, end: 50, bases: "CCCCCCCCCC")])
        for location in ["41..50", "45^46", "30..60", "join(10..20,J00194.1:100..202)"] { #expect(try outcome(location, substitute).0 == .kept, "S1 \(location)") }
        let origin = EditScript([.rotate(origin: 60)])
        let rows: [(String, String, Expected)] = [
            ("O1", "70..80", .text("10..20")), ("O2", "50..70", .text("join(90..100,1..10)")),
            ("O3", "complement(50..70)", .text("complement(join(90..100,1..10))")), ("O4", "join(95..100,1..5)", .text("35..45")),
            ("O5", "60^61", .text("100^1")), ("O6", "<50..70", .text("join(<90..100,1..10)")),
            ("O7", "order(50..70,80..85)", .blocked(.orderNeedsJoin))
        ]
        for (id, location, expected) in rows { #expect(try outcome(location, .circular, origin).0 == expected, "\(id)") }
        let (_, o2, _) = try outcome("50..70", .circular, origin)
        #expect(o2.category == .splitAtOrigin)
        let (_, o4, _) = try outcome("join(95..100,1..5)", .circular, origin)
        #expect(o4.effects.contains(.mergedAtOrigin))
        // O8: a CDS keeps /translation and /codon_start under Set Origin.
        let cds = try Self.content(Self.dna(100), .circular, [("CDS", "50..70", [("codon_start", "2"), ("translation", "")])])
        let o8 = try FeatureTransform.plan(record: cds, edits: origin).outcomes[0]
        #expect(o8.after?.rawLocation == "join(90..100,1..10)")
        #expect(o8.after?.qualifiers.filter { $0.key != "codon_start" } == cds.features[0].qualifiers.filter { $0.key != "codon_start" })
        #expect(o8.after?.qualifiers == cds.features[0].qualifiers && o8.cds == nil)

        let rc = EditScript.reverseComplement
        let complements: [(String, String, Topology, Expected)] = [
            ("C1", "10..20", .linear, .text("complement(81..91)")), ("C2", "complement(join(10..20,30..40))", .linear, .text("join(61..71,81..91)")),
            ("C3", "<10..20", .linear, .text("complement(81..>91)")), ("C4", "30^31", .linear, .text("70^71")),
            ("C5", "join(95..100,1..5)", .circular, .text("complement(join(96..100,1..6))")),
            ("C6", "join(10..20,J00194.1:100..202)", .linear, .text("join(complement(81..91),J00194.1:100..202)")),
            ("C7", "order(10..20,30..40)", .linear, .text("order(complement(81..91),complement(61..71))"))
        ]
        for (id, location, topology, expected) in complements { #expect(try outcome(location, topology, rc).0 == expected, "\(id)") }
    }

    @Test func caseTableCircularOriginEdits() throws {
        #expect(try outcome("join(91..100,1..10)", .circular, Self.insert(5, at: 0)).0 == .text("join(96..105,1..15)"), "X1")
        #expect(try outcome("join(91..100,1..10)", .circular, Self.insert(5, at: 100)).0 == .text("join(91..105,1..10)"), "X2")
        let crossing = Self.region(96, 5, 100)
        let deletion = try EditScript.replacement(of: crossing, with: "", topology: .circular)
        #expect(deletion.steps == [.rotate(origin: 95), .replace(start: 0, end: 10, bases: "")])
        let (x3, _, x3Plan) = try outcome("10..20", .circular, deletion)
        #expect(x3 == .text("5..15") && x3Plan.lengthAfter == 90, "X3")
        #expect(x3Plan.origin == OriginChange(oldBase: 5, sideEffect: true) && x3Plan.needsReview)
        let replacement = try EditScript.replacement(of: crossing, with: "TTTT", topology: .circular)
        let (x4, _, x4Plan) = try outcome("10..20", .circular, replacement)
        #expect(x4 == .text("9..19") && x4Plan.origin == OriginChange(oldBase: nil, sideEffect: true) && x4Plan.bases.hasPrefix("TTTT"), "X4")
        let substitution = try EditScript.replacement(of: crossing, with: "CCCCCCCCCC", topology: .circular)
        #expect(substitution.steps.count == 2 && substitution.steps.allSatisfy(\.isSubstitution))
        let (x5, _, x5Plan) = try outcome("10..20", .circular, substitution)
        #expect(x5 == .kept && x5Plan.origin == nil && x5Plan.bases.hasPrefix("CCCCC") && x5Plan.bases.hasSuffix("CCCCC"), "X5")

        // T1, T2: set topology.
        let record = try Self.content(Self.dna(100), .circular, [("misc_feature", "join(91..100,1..10)", []), ("misc_feature", "100^1", []),
                                                                  ("misc_feature", "10..20", [])])
        let linear = FeatureTransform.planTopology(record: record, to: .linear)
        #expect(linear.outcomes[0].status == .unchanged && linear.outcomes[0].effects == [.originJoinNowEnds], "T1")
        #expect(linear.outcomes[1].blockReason == .originSiteNeedsCircular && !linear.canCommit, "T2")
        #expect(linear.outcomes[2].effects.isEmpty && linear.needsReview)
        #expect(throws: (any Error).self) { try linear.apply() }
        let removed = FeatureTransform.planTopology(record: record, to: .linear, options: EditOptions(removedFeatureIDs: [record.features[1].id]))
        let applied = try removed.apply()
        #expect(applied.topology == .linear && applied.features.map(\.rawLocation) == ["join(91..100,1..10)", "10..20"] && applied.features.map(\.ordinal) == [0, 1])
        #expect(FeatureTransform.planTopology(record: try Self.content(Self.dna(100), .linear, [("misc_feature", "10..20", [])]), to: .circular).outcomes[0].effects.isEmpty)
    }

    @Test func workedExampleOriginCrossingDeletionAndCDSTrim() throws {
        let record = try Self.content(Self.dna(100), .circular, [("misc_feature", "join(91..100,1..10)", []), ("misc_feature", "10..20", [])])
        let plan = try FeatureTransform.plan(record: record, edits: try EditScript.replacement(of: Self.region(96, 5, 100), with: "", topology: .circular))
        #expect(plan.outcomes.map { $0.after?.rawLocation } == ["join(86..90,1..5)", "5..15"])
        #expect(plan.outcomes[0].effects.isDisjoint(with: [.trimmed]) && plan.lengthAfter == 90)
        #expect(Array(plan.bases.utf8)[0] == Array(record.bases.utf8)[5])

        // 5′ trim of a CDS: /codon_start 1 → 3, and same frame on the reverse strand.
        let forward = try Self.content(Self.dna(100), .linear, [("CDS", "41..60", [("codon_start", "1")]), ("CDS", "complement(41..60)", [("codon_start", "1")]),
                                                                 ("CDS", "41..60", [])])
        let trimmed = try FeatureTransform.plan(record: forward, edits: Self.delete(41, 50))
        #expect(trimmed.outcomes.map { $0.after?.rawLocation } == ["<41..50", "complement(<41..50)", "<41..50"])
        #expect(trimmed.outcomes.map { $0.after?.values("codon_start") } == [["3"], ["1"], ["3"]])
        #expect(trimmed.outcomes[0].effects.contains(.codonStartAdjusted) && !trimmed.outcomes[1].effects.contains(.codonStartAdjusted))
        #expect(trimmed.outcomes[2].after?.qualifiers.first(where: { $0.key == "codon_start" })?.raw == "/codon_start=\"3\"")
    }

    @Test func homopolymerDeletionReportsFrameshift() throws {
        var bases = Array(Self.dna(60).utf8)
        for i in 18..<22 { bases[i] = UInt8(ascii: "A") }
        let record = try Self.content(String(decoding: bases, as: UTF8.self), .linear, [("CDS", "11..40", [("translation", "")])])
        let plan = try FeatureTransform.plan(record: record, edits: Self.delete(19, 19))
        let outcome = plan.outcomes[0]
        #expect(outcome.after?.rawLocation == "11..39" && outcome.cds?.frameShift == -1)
        #expect(outcome.effects.isSuperset(of: [.translationSuperseded, .translationDerived]))
        let after = try #require(outcome.after)
        let derived = try #require(Translation.evaluate(after, bases: plan.bases)?.derived)
        #expect(outcome.after?.values("translation") == [derived.hasSuffix("*") ? String(derived.dropLast()) : derived])
        #expect(outcome.after?.values("note").count == 1 && outcome.after?.provenance == "test; edited in SeqDeck")
        // D2: a 10 bp internal deletion is a −1 frameshift.
        let d2 = try FeatureTransform.plan(record: try Self.content(Self.dna(100), .linear, [("CDS", "30..60", [])]), edits: Self.delete(41, 50))
        #expect(d2.outcomes[0].cds?.frameShift == -1 && d2.needsReview)
        let inFrame = try FeatureTransform.plan(record: try Self.content(Self.dna(100), .linear, [("CDS", "30..60", [])]), edits: Self.delete(41, 49))
        #expect(inFrame.outcomes[0].cds?.frameShift == 0)
    }

    @Test func translationKeptOnlyWhenTraversalAndFrameAreUnchanged() throws {
        let record = try Self.content(Self.dna(200), .circular, [("CDS", "21..80", [("translation", "")]), ("CDS", "complement(101..160)", [("translation", "")])])
        for script in [Self.insert(4, at: 5), Self.delete(170, 180), EditScript([.rotate(origin: 50)]), .reverseComplement,
                       EditScript([.rotate(origin: 90), .reverseComplement, .replace(start: 0, end: 0, bases: "ACGT")])] {
            let plan = try FeatureTransform.plan(record: record, edits: script)
            for (outcome, original) in zip(plan.outcomes, record.features) {
                #expect(outcome.after?.qualifiers == original.qualifiers, "\(script.steps)")
                let after = try #require(outcome.after)
                #expect(FeatureTransform.traversal(original.location, Array(record.bases.utf8)) == FeatureTransform.traversal(after.location, Array(plan.bases.utf8)))
            }
        }
        // A substitution under an unchanged location supersedes once and re-derives.
        var bases = Array(record.bases.utf8)
        let codon = Array("TGG".utf8) == Array(bases[30..<33]) ? "CCC" : "TGG"
        let substitution = EditScript([.replace(start: 30, end: 33, bases: codon)])
        let plan = try FeatureTransform.plan(record: record, edits: substitution)
        let changed = try #require(plan.outcomes[0].after)
        #expect(changed.rawLocation == record.features[0].rawLocation && plan.outcomes[0].effects.contains(.basesSubstituted))
        #expect(changed.values("note") == ["SeqDeck previous /translation (superseded annotation): \(record.features[0].values("translation")[0])"])
        bases.replaceSubrange(30..<33, with: Array(codon.utf8))
        #expect(changed.values("translation").first.map { Translation.evaluate(changed, dna: bases)?.derived?.hasPrefix($0) } == true)
        #expect(plan.outcomes[1].status == .unchanged && plan.outcomes[1].after == record.features[1])
        // Substituting identical letters changes nothing.
        let same = EditScript([.replace(start: 30, end: 33, bases: String(decoding: Array(record.bases.utf8)[30..<33], as: UTF8.self))])
        #expect(try FeatureTransform.plan(record: record, edits: same).outcomes[0].status == .unchanged)
    }

    @Test func blockedCasesReportTheirReason() throws {
        let n = 300, bases = Self.dna(n)
        func reason(_ location: String, _ script: EditScript) throws -> FeatureBlockReason? {
            try reason(location, [], type: "misc_feature", .linear, script)
        }
        func reason(_ location: String, _ topology: Topology, _ script: EditScript) throws -> FeatureBlockReason? {
            try reason(location, [], type: "misc_feature", topology, script)
        }
        func reason(_ location: String, _ qualifiers: [(String, String)], type: String = "misc_feature",
                    _ script: EditScript) throws -> FeatureBlockReason? {
            try reason(location, qualifiers, type: type, .linear, script)
        }
        func reason(_ location: String, _ qualifiers: [(String, String)], type: String = "misc_feature", _ topology: Topology,
                    _ script: EditScript) throws -> FeatureBlockReason? {
            try FeatureTransform.plan(record: try Self.content(bases, topology, [(type, location, qualifiers)]), edits: script).outcomes[0].blockReason
        }
        let shift = Self.insert(3, at: 5)
        for location in ["one-of(30,35)..40", "3.9", "gap()", "(25.27)..40", "join(10..20,one-of(30,35))"] {
            #expect(try reason(location, shift) == .unresolvedLocation, "\(location)")
            // A substitution moves nothing (S1, decision 7: only edits that would move it block).
            #expect(try reason(location, EditScript([.replace(start: 200, end: 201, bases: "C")])) == nil, "\(location) substitution")
            #expect(try reason(location, .reverseComplement) == .unresolvedLocation)
            #expect(try reason(location, .circular, EditScript([.rotate(origin: 9)])) == .unresolvedLocation)
            // Only a linear append and set topology leave it untouched.
            #expect(try reason(location, Self.insert(3, at: n)) == nil)
            #expect(try reason(location, .circular, Self.insert(3, at: n)) == .unresolvedLocation)
        }
        #expect(try reason("300^1", .unknown, shift) == .originSiteNeedsCircular)
        #expect(try reason("300^1", .unknown, EditScript([.replace(start: 10, end: 11, bases: "C")])) == nil)
        #expect(try reason("order(50..70,80..85)", .circular, EditScript([.rotate(origin: 60)])) == .orderNeedsJoin)
        #expect(try reason("order(50..70,80..85)", .circular, EditScript([.rotate(origin: 75)])) == nil)
        #expect(try reason("101..400".replacingOccurrences(of: "400", with: "160"), [("transl_except", "(pos:foo,aa:Trp)")], type: "CDS", shift) == .unreadableCoordinateQualifier)
        #expect(try reason("101..160", [("transl_except", "(pos:foo,aa:Trp)")], type: "CDS", Self.insert(3, at: n)) == nil)
        #expect(try reason("101..160", [("rpt_unit_range", "3.9")], EditScript([.replace(start: 120, end: 121, bases: "N")])) == nil)
        #expect(try reason("101..160", [("transl_except", "(pos:foo,aa:Trp)")], type: "CDS", EditScript([.replace(start: 1, end: 2, bases: "N")])) == nil)
        #expect(try reason("101..160", [("transl_except", "(pos:foo,aa:Trp)")], type: "CDS",
                           EditScript([.replace(start: 120, end: 121, bases: "N")])) == .translationExceptionChanged)
        #expect(try reason("101..160", [("rpt_unit_range", "3.9")], shift) == .unreadableCoordinateQualifier)
        #expect(try reason("31..120", [("anticodon", "(pos:64..66,aa:Phe,seq:gaa)")], type: "tRNA", Self.delete(65, 65)) == .coordinateQualifierChangesBases)
        #expect(try reason("31..120", [("anticodon", "(pos:64..66,aa:Phe,seq:gaa)")], type: "tRNA", Self.delete(40, 41)) == nil)
        #expect(try reason("101..160", [("transl_except", "(pos:113..115,aa:Sec)")], type: "CDS", Self.delete(150, 150)) == .translationExceptionChanged)
        #expect(try reason("101..160", [("ribosomal_slippage", "")], type: "CDS", Self.insert(1, at: 130)) == .translationExceptionChanged)
        #expect(try reason("101..160", [("exception", "RNA editing")], type: "CDS", EditScript([.replace(start: 120, end: 121, bases: "N")])) == .translationExceptionChanged)
        #expect(try reason("101..160", [("exception", "RNA editing")], type: "CDS", EditScript([.replace(start: 1, end: 2, bases: "N")])) == nil)
        #expect(try reason("101..160", [("codon_start", "1"), ("codon_start", "2")], type: "CDS", Self.delete(101, 102)) == .ambiguousCodonStart)
        #expect(try reason("101..160", [("codon_start", "x")], type: "CDS", Self.delete(101, 102)) == .ambiguousCodonStart)
        #expect(try reason("101..160", [("codon_start", "1"), ("codon_start", "2")], type: "CDS", Self.delete(150, 160)) == nil)
        for reason in FeatureBlockReason.allCases { #expect(!reason.message.isEmpty) }
    }

    @Test func blockedFeaturesMustBeRemovedBeforeApply() throws {
        let record = try Self.content(Self.dna(100), .linear, [("misc_feature", "10..20", []), ("misc_feature", "3.9", []), ("misc_feature", "60..70", [])])
        let plan = try FeatureTransform.plan(record: record, edits: Self.insert(2, at: 30))
        #expect(plan.blocked.map(\.id) == [record.features[1].id] && !plan.canCommit)
        #expect(throws: (any Error).self) { try plan.apply() }
        let removing = try FeatureTransform.plan(record: record, edits: Self.insert(2, at: 30),
                                                 options: EditOptions(removedFeatureIDs: [record.features[1].id, "not-a-feature"]))
        #expect(removing.options.removedFeatureIDs == [record.features[1].id] && removing.outcomes[1].removedByUser)
        let content = try removing.apply()
        #expect(content.features.map(\.rawLocation) == ["10..20", "62..72"] && content.features.map(\.ordinal) == [0, 1])
        #expect(content.features[0] == record.features[0])
        #expect(content.features[1].provenance == "test; edited in SeqDeck" && content.features[1].id == record.features[2].id)
        try VersionStorage.validateContent(content, length: 102, dnaChecksum: Repository.digest(Data(content.bases.utf8)))
        #expect(content.name == record.name && content.metadata == record.metadata && content.topology == record.topology)
    }

    @Test func coordinateQualifiersMoveWithTheirFeature() throws {
        let record = try Self.content(Self.dna(300), .circular, [
            ("CDS", "101..160", [("transl_except", "(pos:113..115,aa:Sec)"), ("note", "keep")]),
            ("tRNA", "complement(201..272)", [("anticodon", "(pos:complement(234..236),aa:Phe,seq:gaa)")]),
            ("repeat_region", "21..60", [("rpt_unit_range", "21..30")]), ("misc_feature", "1..5", [("tag_peptide", "2..4")])
        ])
        let shifted = try FeatureTransform.plan(record: record, edits: Self.insert(10, at: 10))
        let values = shifted.outcomes.compactMap { $0.after }.map { $0.qualifiers.first!.value! }
        #expect(values == ["(pos:123..125,aa:Sec)", "(pos:complement(244..246),aa:Phe,seq:gaa)", "31..40", "2..4"])
        #expect(shifted.outcomes[0].after?.qualifiers.first?.raw == "/transl_except=\"(pos:123..125,aa:Sec)\"")
        #expect(shifted.outcomes[0].after?.qualifiers[1] == record.features[0].qualifiers[1])
        #expect(shifted.outcomes[0].effects.contains(.coordinateQualifiersMoved) && shifted.outcomes[3].status == .unchanged)
        let flipped = try FeatureTransform.plan(record: record, edits: .reverseComplement)
        #expect(flipped.outcomes[0].after?.rawLocation == "complement(141..200)")
        #expect(flipped.outcomes[0].after?.values("transl_except") == ["(pos:complement(186..188),aa:Sec)"])
        #expect(flipped.outcomes[1].after?.values("anticodon") == ["(pos:65..67,aa:Phe,seq:gaa)"])
        // Twice is the identity, including the qualifiers' exact text.
        let back = try FeatureTransform.plan(record: try flipped.apply(), edits: .reverseComplement)
        #expect(back.outcomes.compactMap { $0.after }.map(\.qualifiers) == record.features.map(\.qualifiers))
        let rotated = try FeatureTransform.plan(record: record, edits: EditScript([.rotate(origin: 113)]))
        #expect(rotated.outcomes[0].after?.values("transl_except") == ["(pos:join(300,1..2),aa:Sec)"])
        #expect(rotated.outcomes[0].after?.rawLocation == "join(288..300,1..47)")
    }

    @Test func scriptReplayCodableAndValidation() throws {
        let script = EditScript([.replace(start: 2, end: 4, bases: "TTT"), .rotate(origin: 3), .reverseComplement, .replace(start: 0, end: 0, bases: "N")])
        let json = try AnnotationCoding.encode(script)
        #expect(json == #"{"steps":[{"bases":"TTT","end":4,"op":"replace","start":2},{"op":"rotate","origin":3},{"op":"reverse_complement"},{"bases":"N","end":0,"op":"replace","start":0}]}"#)
        #expect(try AnnotationCoding.decode(EditScript.self, json) == script)
        #expect(throws: (any Error).self) { try AnnotationCoding.decode(EditScript.self, #"{"steps":[{"op":"merge"}]}"#) }
        // ACGTACGT → ACTTTACGT → TTACGTACT → AGTACGTAA → NAGTACGTAA
        #expect(try script.apply(to: "ACGTACGT", topology: .circular) == "NAGTACGTAA")
        #expect(try script.lengths(from: 8, topology: .circular) == [8, 9, 9, 9, 10])
        #expect(throws: (any Error).self) { try script.apply(to: "ACGTACGT", topology: .linear) }
        for bad in [DNAPrimitive.replace(start: 3, end: 2, bases: ""), .replace(start: 0, end: 9, bases: "A"), .replace(start: 2, end: 2, bases: ""),
                    .replace(start: 0, end: 1, bases: "a"), .replace(start: 0, end: 1, bases: "U"), .replace(start: 0, end: 8, bases: ""),
                    .rotate(origin: 0), .rotate(origin: 8), .rotate(origin: -1)] {
            #expect(throws: (any Error).self, "\(bad)") { try EditScript([bad]).apply(to: "ACGTACGT", topology: .circular) }
        }
        #expect(try EditScript([.replace(start: 0, end: 8, bases: "G")]).apply(to: "ACGTACGT", topology: .linear) == "G")
        #expect(try EditScript.setOrigin(0, length: 8, topology: .circular).isEmpty)
        #expect(throws: (any Error).self) { try EditScript.setOrigin(3, length: 8, topology: .unknown) }
        #expect(throws: (any Error).self) { try EditScript.replacement(of: Self.region(7, 2, 8), with: "", topology: .linear) }
        let options = EditOptions(extensions: [FeatureExtension(step: 2, featureID: "b"), FeatureExtension(step: 0, featureID: "z")], removedFeatureIDs: ["y", "x"])
        let encoded = try AnnotationCoding.encode(options)
        #expect(encoded == #"{"extensions":[{"featureID":"z","step":0},{"featureID":"b","step":2}],"removedFeatureIDs":["x","y"]}"#)
        #expect(try AnnotationCoding.decode(EditOptions.self, encoded) == options)
        // Base map through a script, and its inverse.
        let lengths = try script.lengths(from: 8, topology: .circular)
        let replayed = Array(try script.apply(to: "ACGTACGT", topology: .circular).utf8), original = Array("ACGTACGT".utf8)
        for old in 0..<8 {
            guard let new = script.position(ofOldBase: old, lengths: lengths) else { #expect([2, 3].contains(old)); continue }
            #expect(script.oldBase(atNewPosition: new, lengths: lengths) == old)
            #expect(replayed[new] == DNAAlphabet.complement(original[old]))
        }
    }

    @Test func plainPasteText() throws {
        let cleaned = try DNAText.clean("  1 acgtn\n 61 RYKM\tbdhv sw")
        #expect(cleaned == DNAText.Cleaned(bases: "ACGTNRYKMBDHVSW", removedWhitespace: 8, removedDigits: 3))
        do { _ = try DNAText.clean("ACGU-T*é"); Issue.record("accepted") } catch {
            #expect(error.localizedDescription.contains("‘U’ at 4, ‘-’ at 5, ‘*’ at 7, ‘é’ at 8"))
        }
    }

    @Test func plasmidInsertReplacementPaste() throws {
        let pVec = try Self.content(Self.dna(3000, seed: 3), .circular, [
            ("rep_origin", "300..900", []), ("primer_bind", "complement(980..1000)", []), ("misc_feature", "1001..1500", [("label", "insert")]),
            ("CDS", "1010..1480", [("label", "GFP")]), ("misc_feature", "950..1550", [("label", "cassette")]),
            ("CDS", "2000..2800", [("label", "AmpR"), ("translation", "")])
        ])
        let contig = try Self.content(Self.dna(2000, seed: 11), .linear, [
            ("CDS", "201..911", [("label", "mCherry"), ("translation", "")]), ("terminator", "950..1000", []), ("primer_bind", "1290..1320", []),
            ("source", "1..2000", [("organism", "synthetic")])
        ])
        let source = PasteSource(recordID: UUID().uuidString, versionID: UUID().uuidString, content: contig,
                                 region: SequenceRegion(start: 100, count: 1200, length: 2000, circular: false)!)
        let target = PasteTarget.replacement(Self.region(1001, 1500, 3000))
        var ids = (0..<10).map { _ in UUID().uuidString }.makeIterator()
        let plan = try FeatureTransform.planPaste(from: source, into: pVec, at: target, newID: { ids.next()! })
        #expect(plan.edit.lengthAfter == 3700 && plan.fragment == String(contig.bases.dropFirst(100).prefix(1200)))
        #expect(plan.edit.outcomes.map { $0.after?.rawLocation } == ["300..900", "complement(980..1000)", nil, nil, "950..2250", "2700..3500"])
        #expect(plan.edit.outcomes[0].after == pVec.features[0] && plan.edit.outcomes[1].after == pVec.features[1])
        #expect(plan.edit.outcomes[5].after?.values("translation") == pVec.features[5].values("translation"))
        #expect(plan.carried.map(\.feature.rawLocation) == ["1101..1811", "1850..1900"])
        #expect(plan.carried[0].feature.values("translation") == contig.features[0].values("translation"))
        #expect(plan.carried.map(\.feature.ordinal) == [4, 5] && plan.carried.allSatisfy { !$0.clipped })
        #expect(plan.carried[0].feature.provenance == "Pasted in SeqDeck from record \(source.recordID), version \(source.versionID), feature \(contig.features[0].id)")
        #expect(plan.featureMap[plan.carried[1].feature.id] == contig.features[1].id && plan.carried[0].feature.id != contig.features[0].id)
        #expect(plan.notCarried.map(\.reason) == [.partlyOutside, .sourceFeature] && plan.notCarried[0].feature.id == contig.features[2].id)
        #expect(plan.sourceContentSHA256 == (try VersionStorage.checksum(contig)))
        let content = try plan.apply()
        #expect(content.features.count == 6 && content.bases.count == 3700)
        #expect(content.features.map(\.ordinal) == Array(0..<6))

        let clipped = try FeatureTransform.planPaste(from: source, into: pVec, at: target, options: PasteOptions(includeClipped: true))
        #expect(clipped.carried.map(\.feature.rawLocation) == ["1101..1811", "1850..1900", "2190..>2200"] && clipped.carried[2].clipped)
        let withSource = try FeatureTransform.planPaste(from: source, into: pVec, at: target, options: PasteOptions(includeClipped: true, includeSourceFeatures: true))
        #expect(withSource.carried.last?.feature.rawLocation == "<1001..>2200" && withSource.notCarried.isEmpty)

        let reverse = try FeatureTransform.planPaste(from: source, into: pVec, at: target, options: PasteOptions(reverseComplement: true))
        #expect(reverse.carried.map(\.feature.rawLocation) == ["complement(1390..2100)", "complement(1301..1351)"])
        #expect(reverse.carried[0].feature.values("translation") == contig.features[0].values("translation"))
        _ = try reverse.apply()
    }

    @Test func pasteCarriesOnlyContainedFeatures() throws {
        let source = try Self.content(Self.dna(60, seed: 5), .circular, [
            ("misc_feature", "join(51..60,1..5)", []), ("CDS", "10..30", [("translation", "")]), ("misc_feature", "20^21", []),
            ("misc_feature", "join(25..28,J00194.1:100..202)", []), ("misc_feature", "35..45", []), ("misc_feature", "45^46", []),
            ("misc_feature", "order(12..14,40..42)", []), ("misc_feature", "3.9", [])
        ])
        let target = try Self.content(Self.dna(40, seed: 9), .linear, [("misc_feature", "5..15", [])])
        // Region 46..20 crosses the source origin (35 bp).
        let region = Self.region(46, 20, 60)
        let plan = try FeatureTransform.planPaste(from: PasteSource(recordID: "r", versionID: "v", content: source, region: region),
                                                  into: target, at: .insertion(bond: 10))
        #expect(plan.carried.map(\.feature.rawLocation) == ["16..30"])
        #expect(plan.notCarried.map(\.feature.ordinal) == [1, 2, 5, 6, 7])
        #expect(plan.notCarried.map(\.reason) == [.partlyOutside, .siteOnBoundary, .siteOnBoundary, .partlyOutside, .blocked(.unresolvedLocation)])
        #expect(plan.edit.outcomes[0].after?.rawLocation == "5..50")
        let clipped = try FeatureTransform.planPaste(from: PasteSource(recordID: "r", versionID: "v", content: source, region: region),
                                                     into: target, at: .insertion(bond: 10), options: PasteOptions(includeClipped: true))
        #expect(clipped.carried.map(\.feature.rawLocation) == ["16..30", "35..>45", "37..>39"])
        let byID = Dictionary(uniqueKeysWithValues: clipped.carried.map { ($0.sourceFeatureID, $0.feature.rawLocation) })
        #expect(byID[source.features[1].id] == "35..>45" && byID[source.features[2].id] == nil)
        #expect(byID[source.features[3].id] == nil && byID[source.features[4].id] == nil)
        #expect(clipped.notCarried.map(\.reason).contains(.siteOnBoundary))
        _ = try clipped.apply()
    }
}
