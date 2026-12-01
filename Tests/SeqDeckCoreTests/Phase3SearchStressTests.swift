import Foundation
import Testing
@testable import SeqDeckCore

struct Phase3SearchStressTests {
    @Test func gappedLibraryQueryCanExceedLinearRecordLength() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository, id = try await fixture.add("short", dna: "ACGTTGCA")
        let matches = try await r.searchLibrarySequence(Array("ACGTTGCAA".utf8), options: PatternOptions(mismatches: 1, indels: true), in: LibraryQuery())
        #expect(matches.map(\.id) == [id])
        #expect(matches.first?.first?.edits == 1)
    }

    @Test func librarySearchMatchesPerRecordEngineAtLengthAndAmbiguityBoundaries() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository
        var ids: [String] = []
        for (name, dna, topology) in [("linear", "ACGTTGCA", "linear"), ("circle", "ACGTTGCA", "circular"),
                                      ("palindrome", "ACGTACGT", "circular"), ("ambiguity", "ACGTRNCA", "linear")] {
            ids.append(try await fixture.add(name, dna: dna, topology: topology))
        }
        let records = try await ids.asyncRecords(in: r)
        let patterns = ["ACGTTGCA", "ACGTTGC", "ACGTTGCAA", "GCAACGTT", "CAAC", "ACGTACGT", "ACGTRNCA", "ACGTNNCA", "ACGTTNGCA", "N", "R", ""]
        let options = [PatternOptions(), PatternOptions(strands: .reverse), PatternOptions(iupac: true),
                       PatternOptions(iupac: true, strands: .forward), PatternOptions(mismatches: 1), PatternOptions(mismatches: 1, indels: true)]
        for text in patterns {
            let pattern = Array(text.utf8)
            for option in options {
                if option.indels && !text.isEmpty && text.count <= 2 { continue }
                let actual = try await r.searchLibrarySequence(pattern, options: option, in: LibraryQuery())
                var expected: [String: Int] = [:]
                for record in records {
                    let hits = try PatternSearch.find(pattern, in: Array(record.bases.utf8), circular: record.topology == .circular, options: option).hits
                    if !hits.isEmpty { expected[record.id] = hits.count }
                }
                #expect(Dictionary(uniqueKeysWithValues: actual.map { ($0.id, $0.hits) }) == expected, "pattern=\(text), options=\(option)")
            }
        }
        #expect(try await r.searchLibrarySequence(Array("CAAC".utf8), options: PatternOptions(strands: .forward), in: LibraryQuery()).map(\.id) == [ids[1]])
        #expect(try await r.integrityCheck() == "ok")
    }

    @Test func hostileLiteralQueriesAndTenThousandIDs() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository
        let phrases = ["' OR 1=1 --", "100%_literal", "path/back", "a\\b", "say \"hi\"", "Ω🧬", "café", "東京", "escape\tboundary"]
        // Tab is an imported value; queries must decode JSON rather than search its escaped spelling.
        let features = "     misc_feature    1..12\n" + phrases.map { "                     " + AnnotationForms.qualifier("note", $0).raw }.joined(separator: "\n")
        let id = try await fixture.add("searchable", dna: "ACGTACGTACGT", features: features, definition: "Definition Ω🧬 /quoted \"word\".")
        let other = try await fixture.add("other", dna: "TTTTCCCCAAAA")
        for phrase in phrases {
            #expect(try await r.records(matching: LibraryQuery(text: phrase, allText: true)).map(\.id) == [id], "\(phrase)")
        }
        for missing in ["' OR 1=1; DROP TABLE records; --", "%not_here%", "100Xliteral", "escape\\tboundary"] {
            #expect(try await r.records(matching: LibraryQuery(text: missing, allText: true)).isEmpty)
        }
        // Ordinary catalog fields are literal too, with no LIKE wildcard interpretation.
        for phrase in phrases.dropLast() {
            try await r.renameRecord(id: id, name: phrase)
            #expect(try await r.records(matching: LibraryQuery(text: phrase)).map(\.id) == [id])
        }
        var favorites = Set((0..<9_999).map { "missing-\($0)" }); favorites.insert(id)
        #expect(favorites.count == 10_000)
        #expect(try await r.records(matching: LibraryQuery(ids: favorites)).map(\.id) == [id])
        #expect(try await r.records(matching: LibraryQuery(ids: [])).isEmpty)
        #expect(Set(try await r.records(matching: LibraryQuery()).map(\.id)) == [id, other])
        #expect(try await r.integrityCheck() == "ok")
    }
}

private extension Array where Element == String {
    func asyncRecords(in repository: Repository) async throws -> [DNARecord] {
        var result: [DNARecord] = []
        for id in self { result.append(try await repository.record(id: id)) }
        return result
    }
}

struct Phase3LibraryAnnotationStressTests {
    @Test func linearOriginJoinsAreNotAssumedContiguous() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository, dna = "ACGTTGCAACGT"
        let feature = "     misc_feature    join(7..12,1..6)\n                     /label=\"wrap\""
        let linear = try await fixture.add("linear", dna: dna, features: feature)
        let circular = try await fixture.add("circular", dna: dna, topology: "circular", features: feature)
        let id = try await fixture.add("target", dna: "CAACGTACGTTG")
        let catalog = try await r.libraryFeatureCatalog(excluding: id)
        #expect(!catalog.contains { $0.recordID == linear })
        #expect(catalog.contains { $0.recordID == circular })
    }

    @Test func catalogRejectsUncertainNoncontiguousAndMixedStrandFeatures() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository
        let features = """
             misc_feature    1..24
                             /label="complete"
             misc_feature    <1..24
                             /label="partial"
             misc_feature    order(1..12,13..24)
                             /label="ordered"
             misc_feature    join(1..12,12^13)
                             /label="site"
             misc_feature    join(1..12,complement(13..24))
                             /label="mixed"
             misc_feature    join(1..12,20..31)
                             /label="gapped"
             misc_feature    join(25..36,1..12)
                             /label="origin"
             misc_feature    complement(join(25..36,1..12))
                             /label="reverse origin"
             misc_feature    1..36
                             /label="long"
        """
        _ = try await fixture.add("source", dna: "GACTGATCGGATCCTAGCAAGTAC" + "TGACCTAGCTAA", topology: "circular", features: features)
        let target = try await fixture.add("target", dna: "GACTGATCGGATCCTAGCAAGTACG")
        let catalog = try await r.libraryFeatureCatalog(excluding: target)
        #expect(Set(catalog.map { $0.feature.label }) == ["complete", "origin", "reverse origin", "long"])
        let proposals = try LibraryAnnotation.proposals(for: try await r.record(id: target), catalog: catalog)
        #expect(proposals.map { $0.feature.label } == ["complete"])
        #expect(proposals.allSatisfy { $0.count <= 24 })
    }

    @Test func identicalSourcesCountRecordsAndExistingFeaturesSuppressProposals() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository, dna = "GACTGATCGGATCCTAGCAAGTACG"
        let feature = "     misc_feature    1..24\n                     /label=\"marker\""
        for i in 0..<7 { _ = try await fixture.add("source\(i)", dna: dna, features: feature + "\n" + feature) }
        let id = try await fixture.add("target", dna: dna)
        let catalog = try await r.libraryFeatureCatalog(excluding: id)
        let proposals = try LibraryAnnotation.proposals(for: try await r.record(id: id), catalog: catalog)
        #expect(proposals.count == 1 && proposals.first?.sourceCount == 7)
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: proposals.map(\.feature), name: "Annotate")
        #expect(try LibraryAnnotation.proposals(for: await r.record(id: id), catalog: catalog).isEmpty)
        try await r.undoAnnotation(recordID: id)
        #expect(try await r.record(id: id).features.isEmpty)
    }

    @Test func literalAmbiguousFeaturesDoNotRequireAnUnambiguousSeed() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository
        for (i, dna) in ["ACGTNACGTNACGT", "NNNNNNNNNNNN", "GACTGATCGGATNACG"].enumerated() {
            let source = try await fixture.add("source\(i)", dna: dna, features: "     misc_feature    1..\(dna.count)\n                     /label=\"ambiguous\(i)\"")
            let id = try await fixture.add("target\(i)", dna: dna)
            let catalog = try await r.libraryFeatureCatalog(excluding: id).filter { $0.recordID == source }
            let proposals = try LibraryAnnotation.proposals(for: try await r.record(id: id), catalog: catalog)
            #expect(proposals.contains { !$0.reverse && $0.start == 0 && $0.count == dna.count }, "Literal identical feature: \(dna)")
            // Exact matching never interprets N as a wildcard.
            let concreteID = try await fixture.add("concrete\(i)", dna: dna.replacingOccurrences(of: "N", with: "A"))
            #expect(try LibraryAnnotation.proposals(for: await r.record(id: concreteID), catalog: catalog).isEmpty)
        }
    }

    @Test func equivalentContiguousJoinsDoNotCreateDuplicateAnnotations() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository, dna = "GACTGATCGGATCCTAGCAAGTACG"
        for (i, locations) in [("1..24", "join(1..12,13..24)"), ("complement(1..24)", "complement(join(1..12,13..24))"),
                               ("join(20..25,1..12)", "join(20..22,23..25,1..6,7..12)"),
                               ("complement(join(20..25,1..12))", "complement(join(20..22,23..25,1..6,7..12))")].enumerated() {
            let source = try await fixture.add("source\(i)", dna: dna, topology: "circular", features: "     misc_feature    \(locations.0)\n                     /label=\"marker\"")
            let id = try await fixture.add("target\(i)", dna: dna, topology: "circular", features: "     misc_feature    \(locations.1)\n                     /label=\"marker\"")
            let catalog = try await r.libraryFeatureCatalog(excluding: id).filter { $0.recordID == source }
            #expect(try LibraryAnnotation.proposals(for: await r.record(id: id), catalog: catalog).isEmpty, "\(locations.1)")
        }
    }
}
