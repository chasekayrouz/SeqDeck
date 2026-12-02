import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    @Test func syntheticCircularRangeRegression() async throws {
        let source = fixtureDirectory.appendingPathComponent("RegressionGenBank/synthetic-circle.gb")
        let bytes = try Data(contentsOf: source)
        let text = String(decoding: bytes, as: UTF8.self)
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importSequences(urls: [source], folderID: nil)[0]
        let record = try await repo.record(id: id)
        let origin = text.components(separatedBy: "ORIGIN")[1].components(separatedBy: "//")[0]
        let expectedDNA = origin.filter { $0.isLetter }.uppercased()
        #expect(record.bases == expectedDNA)
        #expect(record.sha256 == "138e4841ddb855a2f54bc79a3ef63bb1b88784d6e98bba27a408bff60a5808c9")
        #expect(record.summary.length == 10883 && record.topology == .circular)
        let promoter = try #require(record.features.last)
        #expect(promoter.type == "promoter" && promoter.label == "Synthetic origin marker")
        #expect(promoter.rawLocation == "join(10867..10883,1..2)")
        #expect(promoter.location.segments.map(\.range) == [10866..<10883, 0..<2])
        #expect(promoter.location.segments.allSatisfy { $0.strand == .forward })
        #expect(promoter.values("ApEinfo_fwdcolor") == ["#c6c9d1"])
        #expect(promoter.values("ApEinfo_revcolor") == ["#c6c9d1"])
        // Compare every feature/qualifier against the explicit canonical equivalent.
        let canonical = try GenBank.parse(text.replacingOccurrences(of: "10867..2", with: "join(10867..10883,1..2)"))[0]
        #expect(record.features.count == 40 && record.features.count == canonical.features.count)
        for (actual, expected) in zip(record.features, canonical.features) {
            #expect(actual.type == expected.type && actual.label == expected.label)
            #expect(actual.location == expected.location && actual.rawLocation == expected.rawLocation)
            #expect(actual.qualifiers == expected.qualifiers && actual.provenance == expected.provenance)
        }
        let map = MoleculeMapLayout(length: record.bases.count, topology: record.topology, features: record.features)
        #expect(map.segments.filter { $0.featureID == promoter.id }.map(\.range) == [10866..<10883, 0..<2])
        let layout = AnnotatedSequenceLayout(bases: record.bases, features: [promoter])
        #expect(layout.rows.flatMap(\.tracks).map(\.range).reduce(0) { $0 + $1.count } == 19)
        #expect(try await repo.originalSource(recordID: id).bytes == bytes)
        let backup = try await repo.backup()
        _ = try await repo.restore(from: backup)
        await repo.closeForRelaunch()
        let reopened = try Repository(url: databaseURL)
        #expect(try await reopened.record(id: id).features == record.features)
        #expect(try await reopened.originalSource(recordID: id).bytes == bytes)
        #expect(try await reopened.integrityCheck() == "ok")
    }

    @Test func normalizedLocationSurvivesEditingAndExport() async throws {
        let text = """
        LOCUS       circle 12 bp DNA circular
        FEATURES             Location/Qualifiers
             CDS             complement(<10..>6)
                             /label="origin"
                             /note="retained"
        ORIGIN
                1 AAATAACCCATG
        //
        """
        let repo = try Repository(url: databaseURL)
        let source = try file("circular.gb", text)
        let id = try await repo.importSequences(urls: [source], folderID: nil)[0]
        let before = try await repo.record(id: id)
        _ = try await repo.saveAnnotation(baseline: repo.annotationSnapshot(recordID: id), featureID: before.features[0].id,
            edit: AnnotationEdit(type: "CDS", label: "renamed"))
        let current = try await repo.record(id: id)
        #expect(current.features[0].location == before.features[0].location)
        #expect(current.features[0].rawLocation == "complement(join(<10..12,1..>6))")
        let exported = try await repo.genbank(recordID: id)
        let parsed = try GenBank.parse(String(decoding: exported, as: UTF8.self))[0]
        #expect(parsed.bases == before.bases && parsed.topology == .circular)
        #expect(parsed.features[0].location == before.features[0].location)
        #expect(parsed.features[0].label == "renamed")
        #expect(parsed.features[0].values("note") == ["retained"])
        #expect(try await repo.originalSource(recordID: id).bytes == Data(text.utf8))
    }

    @Test func descendingLinearImportRemainsAtomic() async throws {
        let source = fixtureDirectory.appendingPathComponent("RegressionGenBank/synthetic-circle.gb")
        let text = try String(contentsOf: source, encoding: .utf8)
        let repo = try Repository(url: databaseURL)
        for topology in ["linear", ""] {
            let invalid = try file("invalid.gb", text.replacingOccurrences(of: "circular", with: topology))
            await #expect(throws: (any Error).self) { try await repo.importSequences(urls: [source, invalid], folderID: nil) }
            #expect(try await repo.records().isEmpty)
        }
    }
}

struct GenBankCircularRangeTests {
    private func record(_ location: String, topology: String = "circular") throws -> ImportedSequence {
        try GenBank.parse("""
        LOCUS       circle 12 bp DNA \(topology)
        FEATURES             Location/Qualifiers
             CDS             \(location)
                             /label="origin"
                             /note="first"
                             /note="second"
        ORIGIN
                1 AAATAACCCATG
        //
        """)[0]
    }

    @Test(arguments: [
        ("10..6", "join(10..12,1..6)"),
        ("complement(10..6)", "complement(join(10..12,1..6))"),
        ("<10..>6", "join(<10..12,1..>6)"),
        ("complement(>10..<6)", "complement(join(>10..12,1..<6))"),
        ("join(10..6,8..9)", "join(join(10..12,1..6),8..9)"),
        ("join(complement(10..6),complement(8..9))", "join(complement(join(10..12,1..6)),complement(8..9))")
    ]) func normalizesOnlyCircularShorthand(pair: (String, String)) throws {
        let parsed = try record(pair.0)
        let feature = parsed.features[0]
        let expected = try record(pair.1).features[0]
        #expect(feature.location == expected.location)
        #expect(feature.rawLocation == pair.1)
        #expect(feature.qualifiers == expected.qualifiers)
        #expect(try LocationParser.parse(feature.rawLocation, length: 12) == feature.location)
        #expect(Translation.evaluate(feature, bases: parsed.bases)?.codons == Translation.evaluate(expected, bases: parsed.bases)?.codons)
        for topology in ["linear", ""] {
            #expect(throws: (any Error).self) { try record(pair.0, topology: topology) }
        }
        #expect(throws: (any Error).self) { try LocationParser.parse(pair.0, length: 12) }
    }

    @Test(arguments: ["join(10..12,1..6)", "complement(join(10..12,1..6))",
        "join(complement(1..6),complement(10..12))", "<2..>6", "complement(2..6)", "7", "7..7", "2..6",
        "join( 10..12, 1..6 )", "REMOTE.1:10..6", "one-of(2,4)..6"])
    func unchangedLocations(location: String) throws {
        let feature = try record(location).features[0]
        #expect(feature.rawLocation == location)
        #expect(feature.location == (try LocationParser.parse(location, length: 12)))
    }

    @Test(arguments: ["13..2", "12..0", "0..2", "1..13", "join(10..2,13..14)", "complement(13..2)"])
    func invalidBoundsStillFail(location: String) {
        #expect(throws: (any Error).self) { try record(location) }
    }

    @Test func strandTraversalAndPartialEndpoints() throws {
        let forward = try record("10..6").features[0]
        #expect(forward.location.segments.map(\.range) == [9..<12, 0..<6])
        #expect(Translation.evaluate(forward, bases: "AAATAACCCATG")?.derived == "MK*")
        let reverse = try record("complement(10..6)").features[0]
        #expect(reverse.location.segments.map(\.range) == [0..<6, 9..<12])
        #expect(reverse.location.segments.allSatisfy { $0.strand == .reverse })
        let fuzzy = try record("complement(<10..6)").features[0]
        #expect(!fuzzy.location.partialEnds.start && fuzzy.location.partialEnds.end)
        #expect(fuzzy.location.segments.map(\.partial) == [false, true])
    }
}
