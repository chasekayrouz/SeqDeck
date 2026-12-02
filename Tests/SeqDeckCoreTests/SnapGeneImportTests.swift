import Foundation
import Testing
@testable import SeqDeckCore

/// Hand-built SnapGene packet streams. The Biopython 1.85 oracle values in the tests were read
/// (`SeqIO.read(path, "snapgene")`) from files with the SHA-256 checked below, so the Swift and
/// oracle inputs are byte-identical.
enum SnapGeneFixture {
    static func packet(_ type: UInt8, _ body: [UInt8]) -> [UInt8] {
        let n = UInt32(body.count)
        return [type, UInt8(n >> 24), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)] + body
    }
    static let cookie = packet(0x09, Array("SnapGene".utf8) + [0, 1, 0, 15, 0, 19])
    static func file(flags: UInt8, dna: String, features: String? = nil, extra: [(UInt8, String)] = []) -> Data {
        var bytes = cookie + packet(0x00, [flags] + Array(dna.utf8))
        for (type, body) in extra { bytes += packet(type, Array(body.utf8)) }
        if let features { bytes += packet(0x0A, Array(features.utf8)) }
        return Data(bytes)
    }

    // Matches 39 of 40 bases of pUC19 (GenBank M77789.2, 216–255) after case normalization.
    // The mixed-case fixture substitutes N for G at fixture position 39.
    static let circularDNA = "atgaccatgattacgccaagCTTGCATGCCTGCAGGTCnA"
    /// Circular, Dam/Dcm/EcoKI flags, primers/notes/unknown packets, HTML and predef qualifiers,
    /// forward, reverse, gap-skipping, reverse multi-segment, origin-crossing and bidirectional features.
    static let circular = file(flags: 0x1F, dna: circularDNA, features: [
        ##"<?xml version="1.0"?><Features nextValidID="7">"##,
        ##"<Feature recentID="0" name="lacZ alpha" directionality="1" type="CDS" translationMW="1.0">"##,
        ##"<Segment range="1-12" color="#ccffcc" type="standard" translated="1"/>"##,
        ##"<Q name="codon_start"><V int="1"/></Q>"##,
        ##"<Q name="gene"><V text="&lt;html&gt;&lt;body&gt;&lt;i&gt;lacZ&lt;/i&gt;  fragment&lt;/body&gt;&lt;/html&gt;"/></Q>"##,
        ##"<Q name="note"><V text="first note"/><V text="&lt;html&gt;&lt;body&gt;a &amp;lt; b &amp;amp;lt; c&lt;br&gt;d&lt;/body&gt;&lt;/html&gt;"/></Q>"##,
        ##"<Q name="db_xref"><V text="12345" predef="GeneID"/></Q>"##,
        ##"<Q name="translation"><V text="M,TMI"/></Q>"##,
        ##"</Feature>"##,
        ##"<Feature recentID="1" name="rev promoter" directionality="2" type="promoter"><Segment range="20-25" color="#ff0000" type="standard"/></Feature>"##,
        ##"<Feature recentID="2" name="split" directionality="1" type="misc_feature"><Segment range="2-4" color="#00ff00" type="standard"/>"##,
        ##"<Segment range="5-9" color="noColor" type="gap"/><Segment name="exon2" range="10-12" color="#0000ff" type="standard"/></Feature>"##,
        ##"<Feature recentID="3" name="revsplit" directionality="2" type="CDS"><Segment range="16-18" color="#999999" type="standard"/>"##,
        ##"<Segment range="22-24" color="#999999" type="standard"/></Feature>"##,
        ##"<Feature recentID="4" name="ori" type="rep_origin"><Segment range="36-5" color="#ffff00" type="standard"/><Q name="direction"><V text="RIGHT"/></Q></Feature>"##,
        ##"<Feature recentID="5" name="revwrap" directionality="2" type="misc_feature"><Segment range="38-3" color="#123456" type="standard"/></Feature>"##,
        ##"<Feature recentID="6" name="bidir" directionality="3" type="protein_bind"><Segment range="30-30" color="#abcdef" type="standard"/>"##,
        ##"<Q name="bound_moiety"><V predef="lac repressor"/></Q><Q name="mobile_element_type"><V text="Tn7" predef="transposon"/></Q></Feature>"##,
        ##"</Features>"##].joined(), extra: [
        (0x05, ##"<Primers><Primer name="M13 fwd"><BindingSite location="5-15" boundStrand="0"/></Primer></Primers>"##),
        (0x06, "<Notes><Type>Synthetic</Type><Description>demo</Description></Notes>"), (0x42, "\u{1}\u{2}\u{3}"), (0x05, "<Primers/>")])

    /// Linear, double-stranded flag only, uniform colors: no warnings expected.
    static let linear = file(flags: 0x02, dna: "GGATCCAAAGAATTCTTTCTGCAG", features: [
        "<Features>",
        ##"<Feature name="fwd" directionality="1" type="misc_feature"><Segment range="1-6" color="#111111" type="standard"/></Feature>"##,
        ##"<Feature name="multi-rev" directionality="2" type="CDS"><Segment range="3-5" color="#222222" type="standard"/>"##,
        ##"<Segment range="8-10" color="#222222" type="standard"/><Segment range="20-24" color="#222222" type="standard"/></Feature>"##,
        ##"<Feature name="nodir" type="misc_feature"><Segment range="7-7" color="#333333" type="standard"/></Feature>"##,
        "</Features>"].joined())

    static let tailHead = ##"<Feature name="tail-head" directionality="1" type="misc_feature"><Segment range="10-1" color="#444444" type="standard"/></Feature>"##
    static let whole = ##"<Feature name="whole" directionality="2" type="misc_feature"><Segment range="5-4" color="#555555" type="standard"/></Feature>"##
    static let edgeCircle = file(flags: 0x03, dna: "ACGTACGTAC", features: "<Features>" + tailHead + whole + "</Features>")
    static let edgeCircleWithoutWhole = file(flags: 0x03, dna: "ACGTACGTAC", features: "<Features>" + tailHead + "</Features>")
}

@Suite final class SnapGeneImportTests {
    var directory: URL!
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckSnapGeneTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
    func repository(_ name: String = "repository.sqlite") throws -> Repository { try Repository(url: directory.appendingPathComponent(name)) }
    func file(_ name: String, _ data: Data) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
    func file(_ name: String, _ text: String) throws -> URL { try file(name, Data(text.utf8)) }
    func parts(_ feature: SequenceFeature) -> [[Int]] { feature.location.segments.map { [$0.range.lowerBound, $0.range.upperBound, $0.strand == .forward ? 1 : -1] } }
    func pairs(_ feature: SequenceFeature) -> [String] { feature.qualifiers.map { "\($0.key)=\($0.value ?? "<flag>")" } }

    @Test func binaryScratchPromotionPreservesEvidenceAndBothAnnotationSnapshots() async throws {
        let repo = try repository()
        let bytes = SnapGeneFixture.circular
        let url = try file("Scratch binary.dna", bytes)
        let scratch = try #require(ScratchSequence.read(url, idPrefix: "scratch:").first)
        let original = scratch.record
        #expect(scratch.format == .snapGene && original.topology == .circular)
        #expect(scratch.warnings.contains { $0.contains("primers, notes") })
        #expect(scratch.warnings.contains { $0.contains("Segment names") })
        #expect(original.originalHeader == "Scratch binary.dna")
        #expect(throws: (any Error).self) { try scratch.updating(topology: .linear) }
        let feature = original.features[3]
        let revised = try feature.edited(type: feature.type, label: "Reviewed split", location: nil, qualifiers: feature.qualifiers, length: original.summary.length)
        var features = original.features
        features[3] = revised
        let edited = try scratch.editingAnnotations(features)
        #expect(edited.record.features[3].location == feature.location)
        #expect(edited.record.features[3].rawLocation == "complement(join(16..18,22..24))")
        #expect(edited.record.features[3].qualifiers == feature.qualifiers)
        #expect(try await repo.records().isEmpty)
        let saved = try #require(await repo.promoteScratch([edited], folderID: nil, scratch: false).first)
        #expect(saved.features == edited.record.features && saved.sha256 == original.sha256)
        let imported = try #require(await repo.versionSummaries(recordID: saved.id).first)
        #expect(try await repo.version(id: imported.id).content.features == original.features)
        let source = try await repo.originalSource(recordID: saved.id)
        #expect(source.filename == url.lastPathComponent && source.bytes == bytes)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func testCircularFileMatchesBiopythonLocations() throws {
        let data = SnapGeneFixture.circular
        #expect(Repository.digest(data) == "3561122132599b260e6b8306bde57726e8facbc1e24056a603076d0d4fff7f47")
        let sequence = try SnapGene.parse(data, name: "circular", header: "circular.dna")
        // Biopython: seq "atgaccatgattacgccaagCTTGCATGCCTGCAGGTCnA", topology circular. SeqDeck uppercases as GenBank import does.
        #expect(sequence.bases == "ATGACCATGATTACGCCAAGCTTGCATGCCTGCAGGTCNA")
        #expect(sequence.topology == .circular)
        let features = sequence.features
        #expect(features.map(\.rawLocation) == ["1..12", "complement(20..25)", "join(2..4,10..12)", "complement(join(16..18,22..24))",
                                                "join(36..40,1..5)", "complement(join(38..40,1..3))", "30"])
        #expect(features.map(\.type) == ["CDS", "promoter", "misc_feature", "CDS", "rep_origin", "misc_feature", "protein_bind"])
        #expect(features.map(\.label) == ["lacZ alpha", "rev promoter", "split", "revsplit", "ori", "revwrap", "bidir"])
        #expect(features.map(\.ordinal) == Array(0..<7))
        // Biopython parts [start, end, strand]; its extra primer_bind feature (Primers packet) is not imported by SeqDeck.
        let oracle: [[[Int]]] = [[[0, 12, 1]], [[19, 25, -1]], [[1, 4, 1], [9, 12, 1]], [[21, 24, -1], [15, 18, -1]],
                                 [[35, 40, 1], [0, 5, 1]], [[37, 40, -1], [0, 3, -1]], [[29, 30, 1]]]
        for (feature, expected) in zip(features, oracle) { #expect(Set(parts(feature)) == Set(expected)) }
        // Same order except the reverse origin crossing: Biopython lists it in forward order,
        // SeqDeck keeps biological traversal (1..3 before 38..40 on the reverse strand).
        #expect(features.indices.filter { parts(features[$0]) != oracle[$0] } == [5])
        #expect(parts(features[5]) == [[0, 3, -1], [37, 40, -1]])
        for feature in features { #expect(try LocationParser.parse(feature.rawLocation, length: 40) == feature.location) }

        // Biopython keeps gene "lacZ  fragment", note "a &lt; b &amp;lt; cd", db_xref "12345", translation "M,TMI"
        // and mobile_element_type "Tn7"; SeqDeck renders the HTML text and keeps the predef prefix (INSDC db:id form).
        #expect(pairs(features[0]) == ["label=lacZ alpha", "codon_start=1", "gene=lacZ fragment", "note=first note", "note=a < b &lt; c d",
                                       "db_xref=GeneID:12345", "translation=MTMI", "ApEinfo_fwdcolor=#ccffcc"])
        #expect(pairs(features[6]) == ["label=bidir", "bound_moiety=lac repressor", "mobile_element_type=transposon:Tn7", "ApEinfo_fwdcolor=#abcdef"])
        #expect(pairs(features[2]) == ["label=split", "ApEinfo_fwdcolor=#00ff00"])
        #expect(features[0].qualifiers[2].raw == ##"/gene="lacZ fragment""##)
        let translation = try #require(Translation.evaluate(features[0], bases: sequence.bases))
        #expect(translation.source == "MTMI" && !translation.disagrees)
        #expect(features.map(\.provenance) == (1...7).map { "Imported from SnapGene .dna, feature \($0)" + ($0 == 5 ? "; no direction in SnapGene, stored without complement" : $0 == 7 ? "; bidirectional in SnapGene, stored without complement" : "") })
        #expect(sequence.warnings == [
            "Dam, Dcm, EcoKI methylation flags are not stored; restriction analysis ignores methylation.",
            "Not imported (kept in the original file): primers, notes, other SnapGene data (0x42).",
            "Segment names on 1 feature are not stored (for example ‘exon2’).",
            "1 feature has differently colored segments; only the first segment color is kept."])
    }

    @Test func testLinearFileMatchesBiopythonWithoutWarnings() throws {
        let data = SnapGeneFixture.linear
        #expect(Repository.digest(data) == "10dea5a82c869d4bb718b421edf0c93cd47e4111662038f87cbc6dab0199adc0")
        let sequence = try SnapGene.parse(data, name: "linear", header: "linear.dna")
        #expect(sequence.bases == "GGATCCAAAGAATTCTTTCTGCAG" && sequence.topology == .linear)
        #expect(sequence.features.map(\.rawLocation) == ["1..6", "complement(join(3..5,8..10,20..24))", "7"])
        // Biopython 1.85 parts, identical including order.
        #expect(sequence.features.map(parts) == [[[0, 6, 1]], [[19, 24, -1], [7, 10, -1], [2, 5, -1]], [[6, 7, 1]]])
        #expect(sequence.features[2].provenance == "Imported from SnapGene .dna, feature 3; no direction in SnapGene, stored without complement")
        #expect(sequence.warnings.isEmpty)
    }

    @Test func testOriginEdgesOnCircularDNA() throws {
        #expect(Repository.digest(SnapGeneFixture.edgeCircleWithoutWhole) == "1cd0ae3bfb517315dc180a20dff7832d20bd08d4f07550fdc268577e68679dda")
        #expect(Repository.digest(SnapGeneFixture.edgeCircle) == "a65ba1db2a94e38e05f4985c6c7204c46fe5178ae0f723293afeb95d7ee1f5b5")
        let features = try SnapGene.parse(SnapGeneFixture.edgeCircle, name: "edge", header: "edge.dna").features
        #expect(features.map(\.rawLocation) == ["join(10,1)", "complement(join(5..10,1..4))"])
        // Biopython: tail-head parts [[9,10,1],[0,1,1]]. It rejects the whole file for 5-4 ("Missing feature
        // location"); SeqDeck reads it as the whole circle from base 5, like GenBank import of 5..4.
        #expect(parts(features[0]) == [[9, 10, 1], [0, 1, 1]])
        #expect(parts(features[1]) == [[0, 4, -1], [4, 10, -1]])
    }

    @Test func testRichTextValuesBecomePlainText() {
        #expect(SnapGene.plainText("<html><body>synthetic promoter&nbsp;</body></html>") == "synthetic promoter")
        #expect(SnapGene.plainText("<HTML><body><i>E. coli</i>\n  gene<BR/>2 &#65;&#x42; &amp;lt; &#0; &bogus;</body></HTML>") == "E. coli gene 2 AB &lt; &#0; &bogus;")
        // Values that are not SnapGene rich text are kept exactly, including angle brackets and spacing.
        #expect(SnapGene.plainText("a <b> c  &amp;") == "a <b> c  &amp;")
    }

    @Test func testUnrepresentableContentIsSkippedWithWarnings() throws {
        let xml = ["<Features>",
            ##"<Feature name="ok" directionality="1" type="misc_feature"><Segment range="1-5" color="red" type="standard"/><Segment range="7-8" color="#00FF00" type="standard"/><Tag/>"##,
            ##"<Q name="bad key!"><V text="x"/></Q><Q><V text="y"/></Q><Q name="note"><V/></Q><Q name="pseudo"/></Feature>"##,
            ##"<Feature name="descending" directionality="1" type="misc_feature"><Segment range="8-3" type="standard"/></Feature>"##,
            ##"<Feature name="outside" directionality="2" type="misc_feature"><Segment range="5-99" type="standard"/></Feature>"##,
            ##"<Feature name="garbled" type="misc_feature"><Segment range="x-3" type="standard"/></Feature>"##,
            ##"<Feature name="allgap" type="misc_feature"><Segment range="2-4" type="gap"/></Feature>"##,
            ##"<Feature type="misc_feature"></Feature>"##,
            ##"<Feature name="weird dir" directionality="7" type="misc_feature"><Segment range="1-2" type="standard"/></Feature>"##,
            ##"<Feature name="weird seg" type="misc_feature"><Segment range="1-2" type="mystery"/></Feature>"##,
            ##"<Feature name="zero" type="misc_feature"><Segment range="0-2" type="standard"/></Feature>"##,
            "</Features>"].joined()
        let sequence = try SnapGene.parse(SnapGeneFixture.file(flags: 0x00, dna: "ACGTACGTACGTACGTACGT", features: xml), name: "edge", header: "edge.dna")
        #expect(sequence.topology == .linear)
        #expect(sequence.features.map(\.rawLocation) == ["join(1..5,7..8)"])
        #expect(pairs(sequence.features[0]) == ["label=ok", "pseudo=<flag>"])
        #expect(sequence.warnings == [
            "SnapGene marks this DNA as single-stranded; SeqDeck does not store strandedness.",
            "Feature 1 ‘ok’: qualifier ‘bad key!’ has an unsupported name and was not imported.",
            "Feature 1 ‘ok’: a qualifier without a name was not imported.",
            "Feature 1 ‘ok’: an empty /note value was not imported.",
            "Feature 2 ‘descending’ was not imported: descending segment 8-3 on linear DNA.",
            "Feature 3 ‘outside’ was not imported: segment 5-99 is outside the 20 bp sequence.",
            "Feature 4 ‘garbled’ was not imported: unreadable segment range ‘x-3’.",
            "Feature 5 ‘allgap’ was not imported: it has no non-gap segments.",
            "Feature 6 was not imported: it has no non-gap segments.",
            "Feature 7 ‘weird dir’ was not imported: unsupported directionality ‘7’.",
            "Feature 8 ‘weird seg’ was not imported: unsupported segment type ‘mystery’.",
            "Feature 9 ‘zero’ was not imported: segment 0-2 is outside the 20 bp sequence.",
            "1 feature has differently colored segments; only the first segment color is kept.",
            "Segment colors that are not #RRGGBB were not kept: red.",
            "Unrecognized SnapGene feature elements were not imported: Tag."])
    }

    @Test func testCorruptFilesFailWithClearErrors() async throws {
        typealias F = SnapGeneFixture
        let dna = F.packet(0x00, [0x03] + Array("ACGT".utf8))
        let cases: [(Data, String)] = [
            (F.linear.dropLast(10), "Truncated SnapGene packet 0x0A at byte"),
            (Data(F.cookie + [0x00, 0x00, 0x00]), "Truncated SnapGene packet header at byte 19."),
            (Data(F.packet(0x09, Array("SnapGenX".utf8) + [0, 1, 0, 15, 0, 19]) + dna), "Missing or invalid SnapGene cookie."),
            (Data(F.packet(0x09, Array("SnapGene".utf8)) + dna), "Missing or invalid SnapGene cookie."),
            (Data(dna + F.cookie), "Missing or invalid SnapGene cookie."),
            (Data(F.packet(0x09, Array("SnapGene".utf8) + [0, 2, 0, 15, 0, 19]) + dna), "not a DNA sequence (type 2)"),
            (Data(F.cookie + F.packet(0x0A, Array("<Features/>".utf8))), "SnapGene file has no DNA sequence packet."),
            (Data(F.cookie + dna + dna), "more than one DNA sequence packet"),
            (F.file(flags: 0x03, dna: "ACGU"), "Invalid DNA character ‘U’ at base 4"),
            (F.file(flags: 0x03, dna: "AC-GT"), "Invalid DNA character ‘-’ at base 3"),
            (F.file(flags: 0x03, dna: "AC\u{0}GT"), "Invalid DNA character 0x00 at base 3"),
            (F.file(flags: 0x03, dna: ""), "SnapGene DNA packet contains no bases."),
            (Data(F.cookie + F.packet(0x00, [])), "SnapGene DNA packet contains no bases."),
            (F.file(flags: 0x03, dna: "ACGT", features: ##"<Features><Feature name="x">"##), "Malformed SnapGene features XML"),
        ]
        for (data, message) in cases {
            #expect(throws: (any Error).self) { try SnapGene.parse(data, name: "x", header: "x.dna") }
            do { _ = try SnapGene.parse(data, name: "x", header: "x.dna") }
            catch { #expect(error.localizedDescription.contains(message), "\(error.localizedDescription) ≠ \(message)") }
        }

        // Through Repository: one damaged file rejects the whole batch and writes nothing.
        let repo = try repository()
        let fasta = try file("ok.fasta", ">ok\nACGT\n")
        for (name, data, message) in [("cut.dna", F.linear.dropLast(10), "cut.dna: Truncated SnapGene packet"),
                                      ("nocookie.dna", Data(dna + F.cookie), "nocookie.dna: Missing or invalid SnapGene cookie."),
                                      ("blob.bin", Data(dna + F.cookie), "blob.bin: expected a UTF-8 DNA text file or a SnapGene .dna file.")] {
            do { try await repo.importSequences(urls: [fasta, try file(name, data)], folderID: nil); Issue.record("Imported \(name)") }
            catch { #expect(error.localizedDescription == message || error.localizedDescription.hasPrefix(message)) }
        }
        #expect(try await repo.rowCounts().allSatisfy { $0 == 0 })
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func testRepositoryImportRetainsBytesAndRoundTripsThroughGenBank() async throws {
        let repo = try repository()
        let folder = try await repo.createFolder(name: "SnapGene", parentID: nil)
        let source = try file("pDemo v2.dna", SnapGeneFixture.circular)
        // GenBank text with a .dna extension (another tool's convention) still imports as text.
        let text = try file("text.dna", "LOCUS       textdna    4 bp    DNA     linear\nORIGIN\n        1 acgt\n//\n")
        let ids = try await repo.importSequences(urls: [source, text], folderID: folder)
        let record = try await repo.record(id: ids[0])
        #expect(record.summary.name == "pDemo v2" && record.summary.folderID == folder && record.topology == .circular)
        #expect(record.bases == "ATGACCATGATTACGCCAAGCTTGCATGCCTGCAGGTCNA" && record.originalHeader == "pDemo v2.dna")
        #expect(record.metadata == nil && record.features.count == 7)
        #expect(try await repo.originalSource(recordID: ids[0]).bytes == SnapGeneFixture.circular)
        #expect(try await repo.record(id: ids[1]).summary.name == "textdna")

        // Strict reopen validation accepts the stored rawLocation text and checksums.
        await repo.closeForRelaunch()
        let reopened = try repository()
        let loaded = try await reopened.record(id: ids[0])
        #expect(loaded.features == record.features)

        let exported = try file("export.gb", try GenBankExport.encode(loaded))
        let reimported = try await reopened.record(id: reopened.importSequences(urls: [exported], folderID: nil)[0])
        #expect(reimported.bases == record.bases && reimported.topology == .circular)
        #expect(reimported.features.map(\.rawLocation) == record.features.map(\.rawLocation))
        #expect(reimported.features.map(\.location) == record.features.map(\.location))
        #expect(reimported.features.map(pairs) == record.features.map(pairs))
    }

    @Test func testPreviewMatchesImportAndWritesNothing() async throws {
        let repo = try repository()
        _ = try await repo.importSequences(urls: [try file("seed.fasta", ">seed\nGGGG\n")], folderID: nil)
        let urls = [try file("circular.dna", SnapGeneFixture.circular), try file("multi.fasta", ">a\nAAAA\n>b\nCCCC\n"),
                    try file("broken.dna", SnapGeneFixture.linear.dropLast(3)), try file("linear.dna", SnapGeneFixture.linear)]
        let before = try await repo.rowCounts()
        let preview = try await repo.previewImport(urls: urls)
        #expect(try await repo.rowCounts() == before)
        #expect(try await repo.integrityCheck() == "ok")

        #expect(preview.files.map(\.format) == [.snapGene, .fasta, nil, .snapGene])
        #expect(preview.files.map(\.filename) == ["circular.dna", "multi.fasta", "broken.dna", "linear.dna"])
        #expect(preview.files[2].error?.hasPrefix("broken.dna: Truncated SnapGene packet 0x0A") == true)
        #expect(preview.files.map { $0.error == nil } == [true, true, false, true])
        #expect(preview.items.map(\.id) == [ImportItemID(file: 0, sequence: 0), ImportItemID(file: 1, sequence: 0), ImportItemID(file: 1, sequence: 1), ImportItemID(file: 3, sequence: 0)])
        #expect(preview.items[0].warnings == (try SnapGene.parse(SnapGeneFixture.circular, name: "x", header: "x").warnings))
        #expect(preview.items.allSatisfy { $0.duplicates.isEmpty && $0.batchDuplicates.isEmpty })

        // Importing the preview stores exactly what it showed (the broken file is never stored).
        let ids = try await repo.importSequences(preview, folderID: nil)
        #expect(ids.count == preview.items.count)
        for (id, item) in zip(ids, preview.items) {
            let record = try await repo.record(id: id)
            #expect(record.summary.name == item.name && record.summary.length == item.length && record.topology == item.topology)
            #expect(record.features.count == item.featureCount && record.sha256 == item.sha256)
        }
        #expect(try await repo.rowCounts()[0] == before[0] + 3)

        // A direct URL import of the same good files stores the same content.
        let direct = try repository("direct.sqlite")
        let directIDs = try await direct.importSequences(urls: [urls[0], urls[1], urls[3]], folderID: nil)
        for (a, b) in zip(ids, directIDs) {
            let (x, y) = (try await repo.record(id: a), try await direct.record(id: b))
            #expect(x.bases == y.bases && x.summary.name == y.summary.name && x.topology == y.topology)
            #expect(x.features.map(\.rawLocation) == y.features.map(\.rawLocation) && x.features.map(pairs) == y.features.map(pairs))
        }
    }

    @Test func testPreviewReportsLiveTrashAndBatchDuplicates() async throws {
        let repo = try repository()
        let parent = try await repo.createFolder(name: "Plasmids", parentID: nil)
        let folder = try await repo.createFolder(name: "Lab", parentID: parent)
        let live = try await repo.importSequences(urls: [try file("stored.dna", SnapGeneFixture.circular)], folderID: folder)[0]
        let trashed = try await repo.importSequences(urls: [try file("old.fasta", ">old\n\(SnapGeneFixture.circularDNA)\n")], folderID: nil)[0]
        try await repo.setTrashed(ids: [trashed], trashed: true)
        let preview = try await repo.previewImport(urls: [try file("again.dna", SnapGeneFixture.circular),
            try file("batch.fasta", ">copy\n\(SnapGeneFixture.circularDNA.lowercased())\n>unique\nTTTT\n")])
        let (snap, copy, unique) = (preview.items[0], preview.items[1], preview.items[2])

        #expect(snap.duplicates.map(\.record.id) == [live, trashed])
        #expect(snap.duplicates.map(\.match) == [.sameDNAAndTopology, .sameDNA])
        #expect(snap.duplicates.map(\.inTrash) == [false, true])
        #expect(snap.duplicates.map(\.record.folderPath) == ["Plasmids / Lab", "Repository root"])
        #expect(snap.duplicates[0].record.name == "stored" && snap.duplicates[0].record.folderID == folder)
        #expect(snap.batchDuplicates.map(\.item) == [copy.id] && snap.batchDuplicates.map(\.match) == [.sameDNA])

        #expect(copy.topology == .unknown && copy.sha256 == snap.sha256)
        #expect(copy.duplicates.map(\.record.id) == [live, trashed])
        #expect(copy.duplicates.map(\.match) == [.sameDNA, .sameDNAAndTopology])
        #expect(copy.batchDuplicates.map(\.item) == [snap.id])
        #expect(unique.duplicates.isEmpty && unique.batchDuplicates.isEmpty)
    }

    @Test func testSubsetImportSkipsChosenItemsAtomically() async throws {
        let repo = try repository()
        let multi = Data(">a\nAAAA\n>b\nCCCC\n>c\nGGGG\n".utf8)
        let preview = try await repo.previewImport(urls: [try file("multi.fasta", multi), try file("circular.dna", SnapGeneFixture.circular),
                                                          try file("linear.dna", SnapGeneFixture.linear)])
        let skip: Set = [ImportItemID(file: 0, sequence: 1), ImportItemID(file: 2, sequence: 0)]

        do { try await repo.importSequences(preview, folderID: nil, skipping: [ImportItemID(file: 9, sequence: 0)]); Issue.record("Unknown item accepted") }
        catch { #expect(error.localizedDescription.contains("does not match the preview")) }
        try await repo.failRecordInserts(named: "circular")
        do { try await repo.importSequences(preview, folderID: nil, skipping: skip); Issue.record("Injected failure ignored") } catch {}
        #expect(try await repo.rowCounts().allSatisfy { $0 == 0 })
        try await repo.removeRecordInsertFailure()

        let ids = try await repo.importSequences(preview, folderID: nil, skipping: skip)
        let names = try await repo.records().map(\.name)
        #expect(ids.count == 3 && Set(names) == ["a", "c", "circular"])
        // The partially skipped file is retained once, byte-exact; the fully skipped file is not stored.
        #expect(try await repo.rowCounts()[0] == 2)
        #expect(try await repo.originalSource(recordID: ids[0]).bytes == multi)
        #expect(try await repo.originalSource(recordID: ids[1]).bytes == multi)
        #expect(try await repo.records(search: "linear.dna").isEmpty)
        #expect(try await repo.importSequences(preview, folderID: nil, skipping: Set(preview.items.map(\.id))).isEmpty)
        #expect(try await repo.integrityCheck() == "ok")
    }
}

extension Repository {
    /// Row counts with imports first, for write-free and rollback checks.
    func rowCounts() throws -> [Int] {
        try ["imports", "records", "record_metadata", "features", "record_versions", "version_features", "record_heads"].map {
            try db.query("SELECT count(*) AS n FROM \($0)").first!.int("n")
        }
    }
    /// TEMP triggers affect only this test connection and do not alter supported DDL.
    func failRecordInserts(named name: String) throws {
        try db.execute("CREATE TEMP TRIGGER fail_record_insert BEFORE INSERT ON records WHEN NEW.name = '\(name)' BEGIN SELECT RAISE(ABORT, 'Synthetic import failure'); END")
    }
    func removeRecordInsertFailure() throws { try db.execute("DROP TRIGGER fail_record_insert") }
}
