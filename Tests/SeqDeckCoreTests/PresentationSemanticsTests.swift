import Foundation
import Testing
@testable import SeqDeckCore

/// Display-supporting semantics added for map/sequence presentation. None of these
/// change stored DNA; they derive strand, codon, overhang and catalog facts.
struct PresentationSemanticsTests {
    private func hits(_ motif: String, _ dna: String, circular: Bool = false) throws -> MotifResults {
        try MotifSearch.find(DNAAlphabet.normalizeMotif(motif), in: Array(dna.utf8), circular: circular)
    }
    private func enzyme(_ name: String) -> RestrictionEnzyme { RestrictionCatalog.enzymes.first { $0.name == name }! }

    @Test func motifCoverageIsStrandSpecific() throws {
        // AAA forward at 0...2, reverse (TTT) at 5.
        let result = try hits("AAA", "AAAAATTTC")
        #expect(result.forwardCoverage == [0..<5])
        #expect(result.reverseCoverage == [5..<8])
        #expect(result.coverage == [0..<8])
        // A palindrome matches both strands at every hit.
        let palindrome = try hits("GAATTC", "AAGAATTCAA")
        #expect(palindrome.forwardCoverage == [2..<8] && palindrome.reverseCoverage == [2..<8])
        // Circular origin hits fold onto zero on the matching strand only.
        let circular = try hits("TAC", "AACCGT", circular: true) // GTA on top strand at 4 wraps
        #expect(circular.forwardCoverage.isEmpty)
        #expect(circular.reverseCoverage == [0..<1, 4..<6])
        let empty = try hits("GGG", "AAAA")
        #expect(empty.forwardCoverage.isEmpty && empty.reverseCoverage.isEmpty)
    }

    @Test func codonSelectionFollowsStrandAndOrigin() {
        let forward = SequenceSelection(codon: [9, 10, 11], reverse: false, length: 30, circular: false)!
        #expect(forward.ranges == [9..<12] && forward.region?.start == 9 && forward.count == 3)
        let reverse = SequenceSelection(codon: [11, 10, 9], reverse: true, length: 30, circular: false)!
        #expect(reverse.ranges == [9..<12])
        let wrapped = SequenceSelection(codon: [29, 0, 1], reverse: false, length: 30, circular: true)!
        #expect(wrapped.ranges == [29..<30, 0..<2] && wrapped.region?.start == 29)
        let wrappedReverse = SequenceSelection(codon: [1, 0, 29], reverse: true, length: 30, circular: true)!
        #expect(wrappedReverse.ranges == [29..<30, 0..<2])
        // A codon split by a join keeps two pieces and has no single region.
        let split = SequenceSelection(codon: [5, 6, 12], reverse: false, length: 30, circular: false)!
        #expect(split.ranges == [5..<7, 12..<13] && split.region == nil)
        #expect(split.copiedBases(Array("AAAAACCAAAAAGAAAAAAAAAAAAAAAAA".utf8)) == "CCG")
        #expect(SequenceSelection(codon: [30, 31, 32], reverse: false, length: 30, circular: false) == nil)
    }

    @Test func codonsSplitByLongIntronsKeepReferenceOrder() throws {
        // A gap longer than half the molecule must not flip the strand.
        var dna = Array(repeating: UInt8(ascii: "A"), count: 1000)
        dna[99] = UInt8(ascii: "C"); dna[700] = UInt8(ascii: "T"); dna[701] = UInt8(ascii: "G")
        let forward = SequenceSelection(codon: [99, 700, 701], reverse: false, length: 1000, circular: false)!
        #expect(forward.ranges == [99..<100, 700..<702] && forward.copiedBases(dna) == "CTG")
        let reverse = SequenceSelection(codon: [900, 298, 297], reverse: true, length: 1000, circular: false)!
        #expect(reverse.ranges == [297..<299, 900..<901])
        // End to end against derived translation codons of a long-intron reverse join.
        let bases = String(repeating: "ACGTTGCA", count: 125)
        let feature = SequenceFeature(id: UUID().uuidString, ordinal: 0, type: "CDS", label: "split", rawLocation: "complement(join(1..299,901..1000))",
                                      location: try LocationParser.parse("complement(join(1..299,901..1000))", length: 1000), qualifiers: [], provenance: "test")
        let translation = try #require(Translation.evaluate(feature, bases: bases))
        let bytes = Array(bases.utf8)
        for codon in translation.codons {
            let selection = try #require(SequenceSelection(codon: codon.positions, reverse: true, length: 1000, circular: false))
            let expected = String(decoding: DNAAlphabet.reverseComplement(codon.positions.sorted().map { bytes[$0] }), as: UTF8.self)
            #expect(selection.copiedBases(bytes, reverse: true) == expected)
        }
    }

    @Test func degenerateCodonsResolveOnlyWhenUnambiguous() {
        func aa(_ codon: String) -> Character { Translation.aminoAcid(Array(codon.utf8)) }
        #expect(aa("GCT") == "A" && aa("GCN") == "A")       // alanine fourfold
        #expect(aa("TAR") == "*")                            // TAA/TAG both stop
        #expect(aa("TRA") == "*")                            // TAA and TGA are both stops
        #expect(aa("TAY") == "Y" && aa("YTA") == "L")         // TAC/TAT; CTA/TTA
        #expect(aa("ATH") == "I")                            // ATA/ATC/ATT isoleucine
        #expect(aa("ATN") == "X")                            // ATG is methionine
        #expect(aa("NNN") == "X")
        #expect(aa("GCU") == "X")                            // RNA letters are not DNA
        #expect(Translation.threeLetter("K") == "Lys" && Translation.threeLetter("*") == "Ter" && Translation.threeLetter("X") == "Xaa")
    }

    private func cds(_ bases: String, translation: String?, table: Int = 1) throws -> FeatureTranslation {
        let location = "1..\(bases.count)"
        var qualifiers = [FeatureQualifier(key: "transl_table", value: "\(table)", raw: "/transl_table=\(table)")]
        if let translation { qualifiers.append(FeatureQualifier(key: "translation", value: translation, raw: "/translation=\"\(translation)\"")) }
        let feature = SequenceFeature(id: UUID().uuidString, ordinal: 0, type: "CDS", label: "cds", rawLocation: location,
                                      location: try LocationParser.parse(location, length: bases.count), qualifiers: qualifiers, provenance: "test")
        return try #require(Translation.evaluate(feature, bases: bases))
    }

    @Test func storedXAtAmbiguousCodonsStillAgrees() throws {
        // Earlier releases stored X for GCN; the resolved derivation (A) is not a conflict.
        #expect(try !cds("ATGGCNAAATAA", translation: "MXK").disagrees)
        #expect(try cds("ATGGCNAAATAA", translation: "MXK").derived == "MAK*")
        #expect(try !cds("ATGGCNAAATAA", translation: "MAK").disagrees)
        // X at an unambiguous codon, or a different residue, still disagrees.
        #expect(try cds("ATGGCTAAATAA", translation: "MXK").disagrees)
        #expect(try cds("ATGGCNAAATAA", translation: "MGK").disagrees)
    }

    @Test func ambiguousStartCodonsInitiateOnlyWhenEveryExpansionIsAStart() throws {
        #expect(try cds("YTGAAA", translation: nil).derived == "MK")            // CTG/TTG, table 1
        #expect(try cds("ATHAAA", translation: nil, table: 11).derived == "MK") // ATA/ATC/ATT, table 11
        #expect(try cds("ATHAAA", translation: nil, table: 1).derived == "IK")  // not starts in table 1
        #expect(try cds("ATNAAA", translation: nil, table: 11).derived == "MK") // ATA/ATC/ATG/ATT all starts in 11
        #expect(try cds("NTGAAA", translation: nil).derived == "XK")            // GTG is not a table-1 start
    }

    @Test func overhangSequencesReadTheTopStrand() {
        func site(_ bases: String, _ name: String, _ topology: Topology = .linear) -> (RestrictionSite, [UInt8]) {
            (RestrictionAnalysis.sites(bases: bases, topology: topology, enzyme: enzyme(name))[0], Array(bases.utf8))
        }
        let (eco, ecoBases) = site("CCGAATTCCC", "EcoRI")
        #expect(eco.overhangSequence(ecoBases, topology: .linear) == "AATT")
        let (pst, pstBases) = site("CCCTGCAGCC", "PstI")
        #expect(pst.overhangSequence(pstBases, topology: .linear) == "TGCA")
        let (sma, smaBases) = site("CCCCCGGGCC", "SmaI")
        #expect(sma.overhangSequence(smaBases, topology: .linear).isEmpty)
        // BsaI cuts outside its site: GGTCTC N^NNNN in either orientation.
        let (bsa, bsaBases) = site("GGTCTCAACGTAAAAA", "BsaI")
        #expect(bsa.overhangSequence(bsaBases, topology: .linear) == "ACGT")
        let (reverse, reverseBases) = site("AAAAAGTCCAGAGACC", "BsaI")
        #expect(reverse.strand == .reverse && reverse.overhangSequence(reverseBases, topology: .linear) == "GTCC")
        // A circular stagger crossing the origin reads through it.
        let (wrapped, wrappedBases) = site("ATTCCCCCCCCGA", "EcoRI", .circular)
        #expect(wrapped.overhangSequence(wrappedBases, topology: .circular) == "AATT")
        #expect(wrapped.cutPosition(length: 13, topology: .circular) == 12)
        // Tiny circles use the enzyme's own stagger, never a shorter-arc guess.
        let (tiny, tinyBases) = site("CGAATT", "EcoRI", .circular)
        #expect(tiny.overhangSequence(tinyBases, topology: .circular) == "AATT")
    }

    @Test func enzymeClassesAndBuiltInSets() {
        #expect(enzyme("EcoRI").specifiedLength == 6 && enzyme("BglI").specifiedLength == 6 && enzyme("HaeIII").specifiedLength == 4)
        #expect(enzyme("BsaI").cutsOutsideRecognition && !enzyme("EcoRI").cutsOutsideRecognition)
        #expect(RestrictionCatalog.commonLab.contains("EcoRI") && RestrictionCatalog.commonLab.count > 50)
        // Exactly one prototype per identical recognition and cleavage pattern.
        let keys = RestrictionCatalog.enzymes.filter { RestrictionCatalog.prototypeNames.contains($0.name) }.map { "\($0.recognition)|\($0.topOffset)|\($0.bottomOffset)" }
        #expect(Set(keys).count == keys.count)
        #expect(Set(RestrictionCatalog.enzymes.map { "\($0.recognition)|\($0.topOffset)|\($0.bottomOffset)" }).count == keys.count)
        #expect(RestrictionCatalog.prototypeNames.contains("EcoRI") && RestrictionCatalog.prototypeNames.contains("BamHI"))
        let dna = "GAATTCAAAAGGATCCAAAAGGATCCAAAAGGTCTCAAAAAAAAAA"
        let results = RestrictionAnalysis.analyze(bases: dna, topology: .linear)
        let unique = EnzymeSet.uniqueSixPlus.names(results: results)
        #expect(unique.contains("EcoRI") && !unique.contains("BamHI")) // BamHI cuts twice
        #expect(unique.allSatisfy { results[$0]?.count == 1 && enzyme($0).specifiedLength >= 6 })
        #expect(EnzymeSet.typeIIS.names(results: results).contains("BsaI"))
        #expect(EnzymeSet.commonLab.names(results: results).isSuperset(of: ["EcoRI", "BamHI"]))
    }

    @Test func locationGlyphFacts() throws {
        let order = try LocationParser.parse("order(<45..50,60..>70)", length: 180)
        let pieces = order.segments
        #expect(pieces.map(\.partialLower) == [true, false] && pieces.map(\.partialUpper) == [false, true])
        #expect(order.containsOrder)
        let complement = try LocationParser.parse("complement(<31..39)", length: 180)
        #expect(complement.segments[0].partialLower && !complement.segments[0].partialUpper && complement.segments[0].strand == .reverse)
        #expect(!(try LocationParser.parse("join(1..6,10..12)", length: 180)).containsOrder)
        let between = try LocationParser.parse("90^91", length: 180)
        #expect(between.betweenSites.count == 1 && between.betweenSites[0].left == 89 && between.betweenSites[0].right == 90)
        #expect(between.segments.isEmpty)
    }

    @Test func exportsAreRefusedInsideTheLibraryFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckGuard-\(UUID())")
        let library = root.appendingPathComponent("SeqDeck")
        try FileManager.default.createDirectory(at: library.appendingPathComponent("Backups"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for blocked in ["repository.sqlite", "repository.sqlite-wal", "repository.workspace.json", "Backups/old.sqlite", "new.gb"] {
            #expect(throws: (any Error).self) { try SafeExport.validate(library.appendingPathComponent(blocked), protectedDirectory: library) }
        }
        #expect(throws: (any Error).self) { try SafeExport.validate(library, protectedDirectory: library) }
        // A symlink pointing into the library is resolved before comparison.
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: library)
        #expect(throws: (any Error).self) { try SafeExport.validate(link.appendingPathComponent("x.fasta"), protectedDirectory: library) }
        try SafeExport.validate(root.appendingPathComponent("export.fasta"), protectedDirectory: library)
        try SafeExport.validate(root.appendingPathComponent("SeqDeck-copy/export.fasta"), protectedDirectory: library)
        try SafeExport.write(Data("ACGT".utf8), to: root.appendingPathComponent("ok.fasta"), protecting: library)
        #expect(throws: (any Error).self) { try SafeExport.write(Data("ACGT".utf8), to: library.appendingPathComponent("bad.fasta"), protecting: library) }
        #expect(!FileManager.default.fileExists(atPath: library.appendingPathComponent("bad.fasta").path))
    }
}

extension RepositoryTests {
    @Test func summariesCarryTableColumns() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importSequences(urls: [genbank()], folderID: nil)
        let fasta = try await repo.importSequences(urls: [try file(">plain\nACGT\n")], folderID: nil)
        let summaries = try await repo.records()
        let annotated = summaries.first { $0.id == ids[0] }!
        #expect(annotated.topology == .circular && annotated.featureCount == 9)
        #expect(annotated.definition == "Synthetic annotation fixture; not a laboratory construct.")
        #expect(annotated.modifiedAt == annotated.importedAt)
        let plain = summaries.first { $0.id == fasta[0] }!
        #expect(plain.topology == .unknown && plain.featureCount == 0 && plain.definition.isEmpty)
        try await Task.sleep(for: .milliseconds(1100))
        try await repo.renameRecord(id: plain.id, name: "renamed")
        let renamed = try await repo.records().first { $0.id == plain.id }!
        #expect(renamed.modifiedAt > renamed.importedAt)
    }

    @Test func migratedRecordsReportImportTimeAsModified() async throws {
        try releasedV1(at: databaseURL)
        let repo = try Repository(url: databaseURL, upgrade: .approved(from: 1))
        let summary = try #require(try await repo.records().first)
        #expect(summary.modifiedAt == summary.importedAt && summary.importedAt == "2026-01-01T00:00:00Z")
    }
}

extension RepositoryTests {
    @Test func folderWithSelectionIsAtomicAndCountsTrack() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importSequences(urls: [try file(">a\nACGT\n>b\nGGCC\n>c\nTTAA\n")], folderID: nil)
        let parent = try await repo.createFolder(name: "Project", parentID: nil)
        let folder = try await repo.createFolder(name: "Clones", parentID: parent, moving: [ids[0], ids[1]])
        var counts = try await repo.folderCounts()
        #expect(counts.folders[folder] == 2 && counts.root == 1 && counts.trash == 0 && counts.folders[parent] == nil && counts.total == 3)
        // A missing record rolls back both the folder and the moves.
        let before = try await repo.folders().count
        await #expect(throws: (any Error).self) { try await repo.createFolder(name: "Broken", parentID: nil, moving: [ids[2], "missing"]) }
        #expect(try await repo.folders().count == before)
        #expect(try await repo.records(rootOnly: true).map(\.id) == [ids[2]])
        try await repo.setTrashed(ids: [ids[0]], trashed: true)
        counts = try await repo.folderCounts()
        #expect(counts.folders[folder] == 1 && counts.trash == 1)
    }
}
