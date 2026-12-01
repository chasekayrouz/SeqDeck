import Foundation
import Testing
@testable import SeqDeckCore

/// Fixed SplitMix64 seeds make every generated case reproducible, including on CI.
struct Phase3Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func bool() -> Bool { next() & 1 == 0 }
}

struct Phase3Repository {
    let directory: URL
    let repository: Repository
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeck-Phase3-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        repository = try Repository(url: directory.appendingPathComponent("library.sqlite"))
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    func add(_ name: String, dna: String, topology: String = "linear", features: String = "", definition: String = "Synthetic stress fixture.") async throws -> String {
        let url = directory.appendingPathComponent(UUID().uuidString + ".gb")
        let text = LibraryOperationTests().genbank(name, dna, topology: topology, features: features, definition: definition)
        try Data(text.utf8).write(to: url)
        return try await repository.importSequences(urls: [url], folderID: nil)[0]
    }
}

struct Phase3LocationStressTests {
    @Test func randomizedDraftsPreserveTraversalAndPartials() throws {
        var rng = Phase3Random(state: 0x10CA710)
        for trial in 0..<240 {
            let length = rng.int(1...250), circular = rng.bool()
            let kind: LocationDraft.Kind = rng.bool() ? .join : .order
            let rows = (0..<rng.int(1...7)).map { _ in
                LocationSegmentDraft(start: rng.int(1...length), end: rng.int(1...length), reverse: rng.bool(),
                                     partialStart: rng.bool(), partialEnd: rng.bool())
            }
            let draft = LocationDraft(segments: rows, kind: kind)
            let topology: Topology = circular ? .circular : .linear
            let crosses = rows.contains { $0.start > $0.end }
            if crosses && (!circular || (kind == .order && rows.count > 1)) {
                #expect(throws: (any Error).self) { try draft.expression(length: length, topology: topology) }
                continue
            }
            // Independent expansion of each row into reference spans, in traversal order.
            let expected: [FeatureSegment] = rows.flatMap { row in
                let strand: Strand = row.reverse ? .reverse : .forward
                if row.start <= row.end {
                    return [FeatureSegment(range: (row.start - 1)..<row.end, strand: strand,
                                           partialLower: row.partialStart, partialUpper: row.partialEnd)]
                }
                let head = FeatureSegment(range: (row.start - 1)..<length, strand: strand, partialLower: row.partialStart)
                let tail = FeatureSegment(range: 0..<row.end, strand: strand, partialUpper: row.partialEnd)
                return row.reverse ? [tail, head] : [head, tail]
            }
            let text = try draft.expression(length: length, topology: topology)
            let parsed = try LocationParser.parse(text, length: length)
            #expect(parsed.segments == expected, "seed=0x10CA710 trial=\(trial) \(text)")
            let reloaded = try #require(LocationDraft(location: parsed, length: length, topology: topology))
            #expect(try LocationParser.parse(reloaded.expression(length: length, topology: topology), length: length).segments == expected)
            #expect(parsed.containsOrder == (kind == .order && rows.count > 1))
        }
    }

    @Test func emptyMoleculeCannotProduceAValidDraftExpression() {
        for length in [0, -1] {
            #expect(throws: (any Error).self) {
                try LocationDraft(segments: [.init(start: 1, end: 1)]).expression(length: length, topology: .linear)
            }
        }
    }

    @Test func untouchedLocationsKeepExactSpellingAndStructure() throws {
        for text in [" complement( join( <1..3, 9..>12 ) ) ", "order(1..3,7..9)", "7^8", "join(1..3,AB123.1:9..20)", "3.9", "join(order(1..3,7..9),12)"] {
            let old = try AnnotationForms.newFeature(type: "misc_feature", label: "old", location: text, length: 30)
            let edited = try old.edited(type: old.type, label: "new", location: nil, qualifiers: old.qualifiers, length: 30)
            #expect(edited.rawLocation == text && edited.location == old.location)
        }
    }

    @Test func hostileQualifierInputsAndLosslessExport() async throws {
        for key in ["", "bad key", "note=oops", "x/y", "x\"y", "x\ny", "x\u{0}y", "🧬", String(repeating: "x", count: 41)] {
            #expect(throws: (any Error).self) { try QualifierDraft(key: key, value: "payload").qualifier() }
        }
        for scalar in [0, 1, 9, 13, 31] {
            let value = "a" + String(UnicodeScalar(scalar)!) + "b"
            #expect(throws: (any Error).self) { try QualifierDraft(key: "note", value: value).qualifier() }
        }
        let values: [String?] = [nil, "", "a \"quoted\" /path \\backslash", "line one\nline two", "λ🧬 café", String(repeating: "x\"", count: 8_000)]
        let qualifiers = try values.map { try QualifierDraft(key: "note", value: $0).qualifier() }
        #expect(qualifiers.map(\.value) == values.map { $0?.replacingOccurrences(of: "\n", with: " ") })
        #expect(try [QualifierDraft](qualifiers: qualifiers).qualifiers() == qualifiers)
        #expect(qualifiers[0].raw == "/note" && qualifiers[1].raw == "/note=\"\"")
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository, id = try await fixture.add("qualifiers", dna: "ACGTACGTACGT")
        let feature = try AnnotationForms.newFeature(type: "misc_feature", label: "misc_feature", location: "1..12", qualifiers: qualifiers, length: 12)
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: [feature], name: "Hostile qualifiers")
        let saved = try await r.record(id: id)
        let parsed = try GenBank.parse(String(decoding: GenBankExport.encode(saved), as: UTF8.self))
        #expect(parsed[0].features[0].qualifiers.map(\.value) == qualifiers.map(\.value))
        #expect(parsed[0].features[0].qualifiers.map(\.key) == qualifiers.map(\.key))
        #expect(try await r.integrityCheck() == "ok")
    }

    @Test func unicodeControlAndLineSeparatorsCannotCorruptQualifierExport() {
        for scalar in [0x7F, 0x85, 0x2028, 0x2029] {
            let value = "before" + String(UnicodeScalar(scalar)!) + "after"
            #expect(throws: (any Error).self) { try QualifierDraft(key: "note", value: value).qualifier() }
        }
    }
}

struct Phase3AnalysisStressTests {
    @Test func degenerateORFsAndFramesMatchIndependentTraversal() throws {
        var rng = Phase3Random(state: 0x0FF123)
        var sequences = ["", "A", "AT", "ATG", "ATGT", "ATGTA", String(repeating: "N", count: 60),
                         String(repeating: "TAATAGTGA", count: 4), "ATGATGATG", "ATGTAA", "AATGTAA", "ATGAAAA"]
        // ATGAAAA's first in-frame stop follows two origin crossings (15 bp on 7 bp DNA).
        sequences += (0..<80).map { _ in String(decoding: (0..<rng.int(6...90)).map { _ in Array("ACGTN".utf8)[rng.int(0...4)] }, as: UTF8.self) }
        for sequence in sequences {
            let dna = Array(sequence.utf8), n = dna.count
            for circular in [false, true] {
                for table in [1, 11] {
                    let orfs = try ORFFinder.find(dna, circular: circular, minimumCodons: 1, table: table)
                    #expect(Set(orfs.map { "\($0.reverse)|\($0.start)|\($0.count)" }) == ORFFinderTests().reference(dna, circular: circular, minimum: 1, table: table), "\(sequence), circular=\(circular), table=\(table)")
                    for orf in orfs {
                        #expect(orf.count <= n && orf.count % 3 == 0)
                        #expect(orf.codingBases(dna).count == orf.count)
                        #expect(FrameTranslation.translate(orf.codingBases(dna)).hasSuffix("*"))
                    }
                }
            }
            for frame in ReadingFrame.all {
                let strand = frame.reverse ? DNAAlphabet.reverseComplement(dna) : dna
                let expected = FrameTranslation.translate(Array(strand.dropFirst(frame.frame - 1)))
                let displayed = frame.codons(dna, touching: 0..<n)
                #expect(String((frame.reverse ? Array(displayed.reversed()) : displayed).map(\.residue)) == expected)
                #expect((0...n).allSatisfy { frame.codons(dna, touching: $0..<$0).isEmpty }, "Empty range, \(sequence), \(frame.label)")
                #expect(displayed.allSatisfy { $0.positions.allSatisfy { (0..<n).contains($0) } })
            }
        }
        #expect(try ORFFinder.find(Array("ATGAAAA".utf8), circular: true, minimumCodons: 1, table: 1).isEmpty)
    }

    @Test func emptyFrameWindowDoesNotOverlapACodon() throws {
        let frame = try #require(ReadingFrame(frame: 1, reverse: false))
        #expect(frame.codons(Array("ATG".utf8), touching: 1..<1).isEmpty)
    }

    @Test func proteinAndMeltingBoundaryInputs() throws {
        #expect(ProteinProperties(protein: "MW*XXX") == ProteinProperties(protein: "MW"))
        for protein in ["", "*MW", "MXW", "mw", "mW", "M W"] { #expect(ProteinProperties(protein: protein) == nil) }
        let mass = try #require(ProteinProperties(protein: "WCCY"))
        #expect(mass.extinctionReduced == 6990 && mass.extinctionCystines == 7115)
        #expect(mass.molecularWeight.isFinite && (0...14).contains(mass.isoelectricPoint))
        for length in [7, 8, 60, 61] {
            let dna = Array(String(repeating: "ACGT", count: 16).prefix(length).utf8)
            let value = MeltingTemperature.celsius(dna)
            #expect((value != nil) == (8...60).contains(length))
            if let value {
                let reverse = try #require(MeltingTemperature.celsius(DNAAlphabet.reverseComplement(dna)))
                #expect(value.isFinite && abs(value - reverse) < 1e-9)
            }
        }
        for symbol in "RYSWKMBDHVN" {
            #expect(MeltingTemperature.celsius(Array(("ACGT" + String(symbol) + "GTA").utf8)) == nil)
        }
        // Independent published-model oracle already pinned by AnalysisOracleTests.
        #expect(abs(try #require(MeltingTemperature.celsius(Array("GCGCGCGCGCGC".utf8))) - 63.265422501570754) < 0.000001)
    }
}

struct Phase3BulkRenameStressTests {
    @Test func numberingOverflowIsARefusedPreviewInsteadOfACrash() throws {
        let rows = BulkRename.preview([("a", "a"), ("b", "b")], mode: .number(base: "clone", start: .max, digits: .max))
        #expect(rows[0].new == "clone\(Int.max)" && rows[0].problem == nil)
        #expect(rows[1].problem != nil)
        #expect(throws: (any Error).self) {
            try BulkRename.placements(for: rows, current: [.init(id: "a", name: "a", folderID: nil, trashed: false), .init(id: "b", name: "b", folderID: nil, trashed: false)])
        }
        #expect(BulkRename.preview([("a", "a")], mode: .number(base: "", start: .min, digits: .min))[0].new == String(Int.min))
    }

    @Test func invalidGeneratedNamesAndUnicodeFolding() {
        for replacement in ["", " ", "\n\t", "\u{0}", "a\u{7}b", "a\u{7F}b"] {
            let row = BulkRename.preview([("a", "old")], mode: .replace(find: "old", with: replacement, caseSensitive: true))[0]
            #expect(row.problem != nil)
        }
        let names: [(String, String)] = [("a", "Straße"), ("b", "STRASSE"), ("c", "strasse")]
        #expect(BulkRename.preview(names, mode: .replace(find: "STRASSE", with: "clone", caseSensitive: false)).map(\.new) == ["clone", "clone", "clone"])
        #expect(BulkRename.preview([("a", "ÉCOLE")], mode: .replace(find: "école", with: "school", caseSensitive: false))[0].new == "school")
    }
}
