import Foundation
import Testing
@testable import SeqDeckCore

struct RegionExportTests {
    static let dna: String = {
        var seed: UInt64 = 42
        return String((0..<120).map { _ -> Character in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Array("ACGT")[Int(seed >> 62)]
        })
    }()

    /// Features are (type, location, qualifiers); CDSs with "translation" get the DNA-derived value.
    func record(_ topology: Topology, _ features: [(String, String, [(String, String)])]) throws -> DNARecord {
        let length = Self.dna.count
        let built = try features.enumerated().map { index, item -> SequenceFeature in
            var qualifiers = try item.2.filter { $0.0 != "translation" }.map { try AnnotationForms.makeQualifier($0.0, $0.1) }
            qualifiers.insert(try AnnotationForms.makeQualifier("label", "f\(index)"), at: 0)
            var feature = try AnnotationForms.newFeature(type: item.0, label: "f\(index)", location: item.1, qualifiers: qualifiers, length: length)
            if item.2.contains(where: { $0.0 == "translation" }), let derived = Translation.evaluate(feature, bases: Self.dna)?.derived {
                qualifiers.append(try AnnotationForms.makeQualifier("translation", derived.hasSuffix("*") ? String(derived.dropLast()) : derived))
                feature = try AnnotationForms.newFeature(type: item.0, label: "f\(index)", location: item.1, qualifiers: qualifiers, length: length)
            }
            return feature.replacing(ordinal: index)
        }
        let summary = RecordSummary(id: UUID().uuidString, folderID: nil, name: "Test", folderPath: "", length: length, sourceName: "test.gb",
                                    importedAt: "", deletedAt: nil, currentVersionID: UUID().uuidString, topology: topology)
        return DNARecord(summary: summary, bases: Self.dna, originalHeader: "", sha256: Repository.digest(Data(Self.dna.utf8)),
                         topology: topology, metadata: RecordMetadata(locus: "Test", definition: "", accession: "X1", version: "X1.2"), features: built)
    }

    func region(_ start: Int, _ count: Int) -> SequenceRegion { SequenceRegion(start: start, count: count, length: Self.dna.count, circular: true)! }

    /// Every clipped codon reads the same source bases and residue as an original codon, and
    /// every original codon wholly inside the region survives.
    func expectConsistentTranslation(_ original: SequenceFeature, _ source: DNARecord, _ clipped: SequenceFeature, _ result: DNARecord, _ region: SequenceRegion) {
        guard let before = Translation.evaluate(original, bases: source.bases), let after = Translation.evaluate(clipped, bases: result.bases),
              after.derived != nil else { Issue.record("Missing translation for \(clipped.rawLocation)"); return }
        let residues = Dictionary(before.codons.map { ($0.positions, $0.aminoAcid) }, uniquingKeysWith: { a, _ in a })
        let mapped = after.codons.map { $0.positions.map { ($0 + region.start) % region.length } }
        for (codon, positions) in zip(after.codons, mapped) {
            #expect(residues[positions] == codon.aminoAcid, "\(clipped.rawLocation) codon \(positions)")
        }
        let inside = before.codons.map(\.positions).filter { $0.allSatisfy { ($0 - region.start + region.length) % region.length < region.count } }
        #expect(Set(inside) == Set(mapped), "\(clipped.rawLocation)")
    }

    @Test func selectionTextAndFASTA() throws {
        let circular = try record(.circular, [])
        #expect(try RegionExport.locationString(region: region(10, 10), length: 120, topology: .circular) == "11..20")
        #expect(try RegionExport.locationString(region: region(115, 10), length: 120, topology: .circular) == "join(116..120,1..5)")
        #expect(try RegionExport.locationString(region: region(4, 1), length: 120, topology: .linear) == "5..5")
        #expect(throws: (any Error).self) { try RegionExport.locationString(region: region(115, 10), length: 120, topology: .linear) }
        #expect(throws: (any Error).self) { try RegionExport.locationString(region: region(1, 10), length: 121, topology: .linear) }
        let bytes = Array(Self.dna.utf8), crossing = Array(bytes[115...] + bytes[..<5])
        let fasta = String(decoding: try RegionExport.fasta(circular, region: region(115, 10)), as: UTF8.self)
        #expect(fasta == ">Test join(116..120,1..5)\n" + String(decoding: crossing, as: UTF8.self) + "\n")
        let reverse = try FASTA.parse(String(decoding: try RegionExport.fasta(circular, region: region(115, 10), reverseComplement: true), as: UTF8.self))
        #expect(reverse[0].name == "Test complement(join(116..120,1..5))")
        #expect(reverse[0].bases == String(decoding: DNAAlphabet.reverseComplement(crossing), as: UTF8.self))
        // Origin-crossing selections are refused on DNA not known to be circular.
        let linear = try record(.linear, [])
        #expect(throws: (any Error).self) { try RegionExport.fasta(linear, region: region(115, 10)) }
        #expect(throws: (any Error).self) { try RegionExport.clip(linear, region: region(115, 10)) }
        let long = try RegionExport.fasta(linear, region: region(0, 120))
        #expect(String(decoding: long, as: UTF8.self).split(separator: "\n").map(\.count) == [12, 80, 40])
    }

    @Test func proteinFASTAForCDSAndSelectionFrames() throws {
        let source = try record(.circular, [("CDS", "join(111..120,1..8)", [])])
        let derived = Translation.evaluate(source.features[0], bases: Self.dna)!.derived!
        let protein = String(decoding: try RegionExport.proteinFASTA(feature: source.features[0], in: source), as: UTF8.self)
        #expect(protein == ">f0 Test join(111..120,1..8)\n" + (derived.hasSuffix("*") ? String(derived.dropLast()) : derived) + "\n")
        let text = String(decoding: try RegionExport.proteinFASTA(source, region: region(110, 18), frame: 0, reverse: false), as: UTF8.self)
        #expect(text.hasPrefix(">Test join(111..120,1..8) frame +1\n"))
        // A literal frame translation equals the CDS translation except for initiation.
        #expect(text.split(separator: "\n")[1].dropFirst() == derived.dropFirst())
        let reverse = String(decoding: try RegionExport.proteinFASTA(source, region: region(110, 18), frame: 2, reverse: true), as: UTF8.self)
        #expect(reverse.hasPrefix(">Test complement(join(111..120,1..8)) frame -3\n") && reverse.split(separator: "\n")[1].count == 5)
        #expect(throws: (any Error).self) { try RegionExport.proteinFASTA(source, region: region(0, 2), frame: 0, reverse: false) }
    }

    @Test func clippingPolicyInsideALinearSelection() throws {
        let source = try record(.circular, [
            ("gene", "21..40", []),                                                     // inside: shifted
            ("CDS", "6..35", [("codon_start", "1"), ("translation", "")]),              // lower end clipped
            ("CDS", "complement(41..76)", [("translation", "")]),                       // upper (start) clipped
            ("mRNA", "join(5..15,25..35,45..80)", []),                                  // both ends clipped
            ("CDS", "join(1..8,30..45,90..100)", []),                                   // outer exons dropped
            ("misc_feature", "30^31", []),                                              // site inside
            ("misc_feature", "60^61", []),                                              // site on the boundary
            ("misc_feature", "join(15..20,J00194.1:100..202)", []),                     // remote part overlapping
            ("misc_feature", "join(1..5,J00194.1:100..202)", []),                       // remote, local part outside
            ("repeat_region", "100..110", []),                                          // outside
            ("CDS", "12..47", [("transl_except", "(pos:15..17,aa:Sec)")]),              // coordinate qualifier
            ("misc_feature", "order(5..12,20..25,70..80)", []),                         // order keeps no joins
            ("source", "1..120", [("organism", "synthetic construct")])
        ])
        let selection = region(10, 50)
        let result = try RegionExport.clip(source, region: selection)
        #expect(result.excluded.map(\.label) == ["f6", "f7", "f10"])
        let expected = ["f0": "11..30", "f1": "<1..25", "f2": "complement(31..>50)", "f3": "join(<1..5,15..25,35..>50)",
                        "f4": "<20..>35", "f5": "20^21", "f11": "order(<1..2,10..15)", "f12": "1..50"]
        #expect(Dictionary(uniqueKeysWithValues: result.record.features.map { ($0.label, $0.rawLocation) }) == expected)
        #expect(result.record.features.map(\.ordinal) == Array(0..<expected.count))
        let byLabel = Dictionary(uniqueKeysWithValues: result.record.features.map { ($0.label, $0) })
        // Frames: 5 bases removed from f1's start, 16 from f2's, one 8-base exon from f4's.
        #expect(byLabel["f1"]!.values("codon_start") == ["2"] && byLabel["f2"]!.values("codon_start") == ["3"] && byLabel["f4"]!.values("codon_start") == ["2"])
        #expect(byLabel["f1"]!.values("translation").isEmpty && byLabel["f2"]!.values("translation").isEmpty)
        #expect(byLabel["f1"]!.values("note") == ["Clipped from Test 6..35"])
        #expect(byLabel["f12"]!.values("note") == ["Clipped from Test 1..120"] && byLabel["f12"]!.values("organism") == ["synthetic construct"])
        #expect(byLabel["f0"]!.values("note").isEmpty && byLabel["f5"]!.values("note").isEmpty)
        #expect(byLabel["f0"]!.provenance.hasPrefix("Region 11..60 of ‘Test’; "))
        for label in ["f1", "f2", "f4"] {
            let original = source.features.first { $0.label == label }!
            expectConsistentTranslation(original, source, byLabel[label]!, result.record, selection)
        }
        // The GenBank output re-imports as the expected linear molecule and locations.
        let parsed = try GenBank.parse(String(decoding: try result.genbank(), as: UTF8.self))[0]
        #expect(parsed.topology == .linear && parsed.bases == String(Array(Self.dna)[10..<60]))
        #expect(parsed.name == "Test 11..60" && parsed.metadata?.locus == "Test_11-60")
        #expect(parsed.metadata?.definition == "Region 11..60 of Test (X1.2)")
        #expect(parsed.features.map(\.rawLocation) == result.record.features.map(\.rawLocation))
        #expect(parsed.features.map(\.location) == result.record.features.map(\.location))
        #expect(parsed.features.map { $0.qualifiers.map(\.key) } == result.record.features.map { $0.qualifiers.map(\.key) })
        #expect(parsed.features[1].qualifiers.first { $0.key == "codon_start" }?.value == "2")
    }

    @Test func originCrossingSelectionsMapOriginFeatures() throws {
        let source = try record(.circular, [
            ("CDS", "join(111..120,1..8)", [("translation", "")]),
            ("CDS", "complement(join(111..120,1..8))", [("translation", "")]),
            ("gene", "join(complement(1..8),complement(111..120))", []),
            ("misc_feature", "15..110", []),                // both ends inside, middle outside
            ("CDS", "15..110", []),                         // a CDS cannot keep one frame across that gap
            ("source", "1..120", []),
            ("misc_feature", "120^1", []),
            ("CDS", "complement(95..115)", [])              // lower (final) end clipped on the reverse strand
        ])
        let selection = region(100, 40)
        let result = try RegionExport.clip(source, region: selection)
        #expect(result.excluded.map(\.label) == ["f4"])
        #expect(result.excluded[0].reason.contains("internal part"))
        #expect(result.record.features.map(\.rawLocation) == ["11..28", "complement(11..28)", "complement(11..28)", "join(35..>40,<1..10)",
                                                              "1..40", "20^21", "complement(<1..15)"])
        let kept = result.record.features
        #expect(kept[0].values("translation") == source.features[0].values("translation") && kept[0].values("note").isEmpty)
        expectConsistentTranslation(source.features[0], source, kept[0], result.record, selection)
        expectConsistentTranslation(source.features[1], source, kept[1], result.record, selection)
        expectConsistentTranslation(source.features[7], source, kept[6], result.record, selection)
        let parsed = try GenBank.parse(String(decoding: try result.genbank(), as: UTF8.self))[0]
        #expect(parsed.bases == String(Array(Self.dna)[100...] + Array(Self.dna)[..<20]))
        #expect(parsed.name == "Test join(101..120,1..20)")
        #expect(parsed.features.map(\.location) == kept.map(\.location))
    }

    @Test func wholeCircleAndIdentitySelectionsKeepCompleteFeatures() throws {
        let source = try record(.circular, [
            ("CDS", "40..60", [("translation", "")]),
            ("CDS", "join(111..120,1..8)", [("translation", "")]),
            ("CDS", "12..47", [("transl_except", "(pos:15..17,aa:Sec)")])
        ])
        // A whole circle starting at 51 splits 40..60 at the new ends; every base remains.
        let rotated = try RegionExport.clip(source, region: region(50, 120))
        #expect(rotated.excluded.map(\.label) == ["f2"])
        #expect(rotated.record.features.map(\.rawLocation) == ["join(110..120,1..10)", "61..78"])
        #expect(rotated.record.features.allSatisfy { $0.values("note").isEmpty && $0.values("translation").count == 1 })
        expectConsistentTranslation(source.features[0], source, rotated.record.features[0], rotated.record, region(50, 120))
        // The identity selection keeps the original spelling and coordinate qualifiers.
        let identity = try RegionExport.clip(source, region: region(0, 120))
        #expect(identity.excluded.isEmpty)
        #expect(identity.record.features.map(\.rawLocation) == source.features.map(\.rawLocation))
        #expect(identity.record.features[2].values("transl_except") == ["(pos:15..17,aa:Sec)"])
        _ = try identity.genbank()
    }

    @Test func unresolvedLegacyPositionsAreReportedNotPlaced() throws {
        var source = try record(.linear, [("misc_feature", "join(100..110,J00194.1:1..5)", [])])
        let legacy = SequenceFeature(id: UUID().uuidString, ordinal: 1, type: "misc_feature", label: "legacy", rawLocation: "3.9",
                                     location: try LocationParser.parse("3.9", length: 120), qualifiers: [], provenance: "test")
        source = DNARecord(summary: source.summary, bases: source.bases, originalHeader: "", sha256: source.sha256, topology: .linear,
                           metadata: nil, features: source.features + [legacy])
        let result = try RegionExport.clip(source, region: region(20, 10))
        #expect(result.excluded.map(\.label) == ["legacy"])
        #expect(result.record.features.isEmpty)
        let parsed = try GenBank.parse(String(decoding: try result.genbank(), as: UTF8.self))[0]
        #expect(parsed.name == "Test 21..30" && parsed.metadata?.locus == "Test_21-30" && parsed.features.isEmpty)
    }
}
