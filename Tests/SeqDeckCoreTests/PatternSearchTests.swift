import Foundation
import Testing
@testable import SeqDeckCore

struct PatternSearchTests {
    private func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }
    private func find(_ motif: String, _ dna: String, circular: Bool = false, _ options: PatternOptions) throws -> MotifResults {
        try PatternSearch.find(DNAAlphabet.normalizeMotif(motif), in: bytes(dna), circular: circular, options: options)
    }
    private static let sets: [UInt8: Set<UInt8>] = {
        let table: [Character: String] = ["A": "A", "C": "C", "G": "G", "T": "T", "R": "AG", "Y": "CT", "S": "CG", "W": "AT", "K": "GT", "M": "AC",
                                          "B": "CGT", "D": "AGT", "H": "ACT", "V": "ACG", "N": "ACGT"]
        return Dictionary(uniqueKeysWithValues: table.map { ($0.key.asciiValue!, Set($0.value.utf8)) })
    }()
    /// Independent oracle: a stored base matches when all its possibilities are allowed.
    private func oracle(_ pattern: [UInt8], _ dna: [UInt8], circular: Bool, iupac: Bool, k: Int) -> [(Int, Bool, Int)] {
        let n = dna.count, m = pattern.count
        var result = [(Int, Bool, Int)]()
        let rc = DNAAlphabet.reverseComplement(pattern)
        for (reverse, query) in [(false, pattern), (true, rc)] where !(reverse && rc == pattern) {
            for start in 0..<n where circular || start + m <= n {
                var mismatches = 0
                for i in 0..<m {
                    let q = query[i], t = dna[(start + i) % n]
                    let ok = iupac ? (Self.sets[t].map { $0.isSubset(of: Self.sets[q]!) } ?? false) : q == t
                    if !ok { mismatches += 1 }
                }
                if mismatches <= k { result.append((start, reverse, mismatches)) }
            }
        }
        return result.sorted { ($0.0, $0.1 ? 1 : 0) < ($1.0, $1.1 ? 1 : 0) }
    }

    @Test func iupacAndMismatchesMatchOracle() throws {
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array("ACGT".utf8), ambiguous = Array("ACGTACGTACGTRYN".utf8), query = Array("ACGTRYSWKMBDHVN".utf8)
        for trial in 0..<400 {
            let n = Int.random(in: 5...60, using: &generator)
            let dna = (0..<n).map { _ in (trial % 3 == 0 ? ambiguous : alphabet).randomElement(using: &generator)! }
            let m = Int.random(in: 1...min(8, n), using: &generator)
            let pattern = (0..<m).map { _ in (trial % 2 == 0 ? query : alphabet).randomElement(using: &generator)! }
            let circular = trial % 4 == 0, iupac = trial % 2 == 0, k = trial % 3
            let result = try PatternSearch.find(pattern, in: dna, circular: circular, options: PatternOptions(iupac: iupac, mismatches: k))
            let expected = oracle(pattern, dna, circular: circular, iupac: iupac, k: k)
            #expect(result.hits.map { [$0.region.start, $0.reverse ? 1 : 0, $0.edits] } == expected.map { [$0.0, $0.1 ? 1 : 0, $0.2] },
                    "trial \(trial): \(String(decoding: pattern, as: UTF8.self)) in \(String(decoding: dna, as: UTF8.self)) k=\(k) iupac=\(iupac) circular=\(circular)")
        }
    }

    @Test func iupacQueriesAndStoredAmbiguity() throws {
        let iupac = PatternOptions(iupac: true)
        #expect(try find("GANTC", "AAGAATCAAGACTCAA", iupac).hits.map(\.region.start) == [2, 9])
        #expect(try find("GANTC", "AAGAATCAA", PatternOptions()).hits.isEmpty)               // literal stays literal
        #expect(try find("GAATC", "AAGANTCAA", iupac).hits.isEmpty)                          // stored N is not a specific base
        #expect(try find("GANTC", "AAGANTCAA", iupac).hits.map(\.region.start) == [2])      // but N matches N
        let scoped = try find("AAC", "AACGTT", PatternOptions(iupac: true, strands: .forward))
        #expect(scoped.hits.allSatisfy { !$0.reverse } && scoped.hits.count == 1)
        let reverseOnly = try find("AAC", "AACGTT", PatternOptions(iupac: true, strands: .reverse))
        #expect(reverseOnly.hits.map(\.region.start) == [3] && reverseOnly.hits.allSatisfy(\.reverse))
        // A palindrome is reported once and covers both strands, in any scope.
        let palindrome = try find("GAATTC", "AAGAATTCAA", PatternOptions(iupac: true, strands: .reverse))
        #expect(palindrome.hits.count == 1 && palindrome.forwardCoverage == palindrome.reverseCoverage)
        let literalScope = try find("AAC", "AACGTT", PatternOptions(strands: .reverse))
        #expect(literalScope.hits.map(\.region.start) == [3])
    }

    @Test func gappedSearchFindsInsertionsAndDeletions() throws {
        // GAATTCAAGG with one base deleted and one inserted elsewhere.
        let options = PatternOptions(mismatches: 1, indels: true, strands: .forward)
        let deletion = try find("GAATTCAAGG", "TTTTGAATCAAGGTTTT", options)
        #expect(deletion.hits.count == 1 && deletion.hits[0].edits == 1 && deletion.hits[0].region.start == 4 && deletion.hits[0].region.count == 9)
        let insertion = try find("GAATTCAAGG", "TTTTGAATTCCAAGGTTTT", options)
        #expect(insertion.hits.count == 1 && insertion.hits[0].edits == 1 && insertion.hits[0].region.count == 11)
        let exact = try find("GAATTCAAGG", "TTTTGAATTCAAGGTTTT", options)
        #expect(exact.hits.count == 1 && exact.hits[0].edits == 0 && exact.hits[0].region.count == 10)
        #expect(try find("GAATTCAAGG", "TTTTGATTCCAGGTTTT", options).hits.isEmpty)    // two edits exceed k
        // Every reported gapped hit really is within k edits of the query.
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<150 {
            let dna = (0..<80).map { _ in Array("ACGT".utf8).randomElement(using: &generator)! }
            let start = Int.random(in: 0..<60, using: &generator)
            var pattern = Array(dna[start..<(start + 12)])
            pattern[Int.random(in: 0..<12, using: &generator)] = Array("ACGT".utf8).randomElement(using: &generator)!
            let results = try PatternSearch.find(pattern, in: dna, circular: false, options: PatternOptions(mismatches: 2, indels: true, strands: .forward))
            #expect(results.hits.contains { abs($0.region.start - start) <= 2 })
            for hit in results.hits {
                let window = Array(dna[hit.region.start..<(hit.region.start + hit.region.count)])
                #expect(PatternSearch.editDistance(pattern, window, iupac: false) == hit.edits && hit.edits <= 2)
            }
        }
        #expect(throws: (any Error).self) { try find(String(repeating: "A", count: 65), String(repeating: "A", count: 100), options) }
        #expect(throws: (any Error).self) { try find("ACGT", "ACGTACGT", PatternOptions(mismatches: 4)) }
    }

    @Test func circularApproximateHitsCrossTheOrigin() throws {
        let hit = try find("TTCCGA", "CGAAAAAAAAAAATTC", circular: true, PatternOptions(mismatches: 1, strands: .forward))
        #expect(hit.hits.map(\.region.start) == [13] && hit.hits[0].region.ranges == [13..<16, 0..<3])
    }

    @Test func proteinSearchInCDSAndFrames() throws {
        // ATG GAT TAC AAG GAT GAC GAT GAC AAG TAA = M D Y K D D D D K *
        let flag = "ATGGATTACAAGGATGACGATGACAAGTAA"
        let dna = "CC" + flag + "GGGG"
        let location = "3..\(2 + flag.count)"
        let cds = SequenceFeature(id: UUID().uuidString, ordinal: 0, type: "CDS", label: "FLAG-tag", rawLocation: location,
                                  location: try LocationParser.parse(location, length: dna.count), qualifiers: [], provenance: "test")
        let results = try ProteinSearch.find(ProteinSearch.normalize("dykddddk"), dna: bytes(dna), circular: false, features: [cds])
        #expect(results.hits.count == 1 && results.hits[0].label == "FLAG-tag" && results.hits[0].region.start == 5 && results.hits[0].region.count == 24)
        // Without the annotation the reading frame still finds it, labeled by frame.
        let frames = try ProteinSearch.find(ProteinSearch.normalize("DYKDDDDK"), dna: bytes(dna), circular: false, features: [])
        #expect(frames.hits.count == 1 && frames.hits[0].label == "frame +3")
        // Reverse-strand frame hits map back to forward coordinates.
        let reversed = String(decoding: DNAAlphabet.reverseComplement(bytes(dna)), as: UTF8.self)
        let reverse = try ProteinSearch.find(ProteinSearch.normalize("DYKDDDDK"), dna: bytes(reversed), circular: false, features: [])
        #expect(reverse.hits.count == 1 && reverse.hits[0].reverse && reverse.hits[0].region.start == reversed.count - 5 - 24)
        // X is a wildcard; letters outside the amino-acid alphabet are rejected.
        #expect(try ProteinSearch.find(ProteinSearch.normalize("DYKXDDDK"), dna: bytes(dna), circular: false, features: []).hits.count == 1)
        #expect(throws: (any Error).self) { try ProteinSearch.normalize("DYKB") }
        // A peptide crossing a join keeps its real pieces.
        let joined = "ATGGAT" + "CCCCCC" + "TACAAGTAA"
        let joinLocation = "join(1..6,13..21)"
        let split = SequenceFeature(id: UUID().uuidString, ordinal: 0, type: "CDS", label: "split", rawLocation: joinLocation,
                                    location: try LocationParser.parse(joinLocation, length: joined.count), qualifiers: [], provenance: "test")
        let across = try ProteinSearch.find(ProteinSearch.normalize("DYK"), dna: bytes(joined), circular: false, features: [split])
        let hit = try #require(across.hits.first { $0.label == "split" })
        #expect(hit.pieces == [3..<6, 12..<18])
    }

    @Test func compositionDescriptors() throws {
        let dna = bytes("GGGGCCCCAAAATTTT")
        let profile = SequenceComposition.gcProfile(dna, window: 4, samples: 4, circular: false)
        #expect(profile == [1, 1, 0, 0])
        let circular = SequenceComposition.gcProfile(bytes("GAAAAAAG"), window: 2, samples: 8, circular: true)
        #expect(circular.count == 8 && circular.allSatisfy { $0 >= 0 && $0 <= 1 })
        #expect(SequenceComposition.homopolymers(bytes("CAAAAAAAAGTTTTTTTTTT"), minimum: 8, circular: false).map { [$0.start, $0.count] } == [[1, 8], [10, 10]])
        // A run wrapping the origin is one region.
        let wrapped = SequenceComposition.homopolymers(bytes("AAAAACGTAAAA"), minimum: 8, circular: true)
        #expect(wrapped.map { [$0.start, $0.count] } == [[8, 9]])
        #expect(SequenceComposition.homopolymers(bytes("NNNNNNNNNN"), minimum: 8, circular: false).isEmpty)
        // Direct and inverted repeats of a random 20-mer.
        var generator = SystemRandomNumberGenerator()
        let unit = (0..<20).map { _ in Array("ACGT".utf8).randomElement(using: &generator)! }
        let spacer = { (0..<50).map { _ in Array("ACGT".utf8).randomElement(using: &generator)! } }
        let sequence = spacer() + unit + spacer() + unit + spacer() + DNAAlphabet.reverseComplement(unit) + spacer()
        let repeats = try SequenceComposition.repeats(sequence, minimum: 16)
        // Random flanks can extend a copy by chance, so require coverage rather than exact ends.
        #expect(repeats.contains { !$0.inverted && $0.first <= 50 && $0.first + $0.length >= 70 && $0.second - $0.first == 70 })
        #expect(repeats.contains { $0.inverted && $0.first <= 50 && $0.first + $0.length >= 70 && $0.second <= 190 && $0.second + $0.length >= 210 })
        for pair in repeats {
            let a = Array(sequence[pair.first..<(pair.first + pair.length)]), b = Array(sequence[pair.second..<(pair.second + pair.length)])
            #expect(pair.inverted ? DNAAlphabet.reverseComplement(a) == b : a == b)
        }
    }

    @Test func gappedSearchKeepsCloseCopiesAndCircularContext() throws {
        let options = PatternOptions(mismatches: 3, indels: true, strands: .forward)
        // Two exact copies 0 or 1 base apart stay two hits, exactly as Exact mode finds them.
        for spacer in ["", "G", "GG"] {
            let dna = "CCCCC" + "TATCTTAC" + spacer + "TATCTTAC" + "CCCCC"
            let gapped = try find("TATCTTAC", dna, options)
            let exact = try find("TATCTTAC", dna, PatternOptions(strands: .forward))
            #expect(Set(exact.hits.map(\.region.start)).isSubset(of: Set(gapped.hits.filter { $0.edits == 0 }.map(\.region.start))), "spacer \(spacer)")
        }
        // An origin-crossing occurrence is reported once, with full left context.
        let motif = "GAATTCAAGG"
        let body = String(repeating: "C", count: 30)
        let circle = String(motif.suffix(9)) + body + String(motif.prefix(1)) // starts at base 39 of 40
        for k in 1...3 {
            let hits = try find(motif, circle, circular: true, PatternOptions(mismatches: k, indels: true, strands: .forward)).hits
            #expect(hits.contains { $0.region.start == 39 && $0.edits == 0 }, "k=\(k)")
            #expect(!hits.contains { $0.region.start == 0 && $0.edits > 0 }, "k=\(k) clipped duplicate")
        }
        // Too many edits for the motif length, or a motif longer than a circle, are refused or empty.
        #expect(throws: (any Error).self) { try find("AGCT", "AGCTAGCTAGCT", PatternOptions(mismatches: 2, indels: true)) }
        #expect(try find("ACGTACGTACA", "ACGTACGTAC", circular: true, PatternOptions(mismatches: 1, indels: true)).hits.isEmpty)
    }

    @Test func palindromeReverseScopePaintsBothStrands() throws {
        for options in [PatternOptions(strands: .reverse), PatternOptions(iupac: true, strands: .reverse), PatternOptions(mismatches: 1, strands: .reverse)] {
            let result = try find("GAATTC", "AAGAATTCAA", options)
            #expect(result.forwardCoverage.contains(2..<8) && result.reverseCoverage.contains(2..<8))
        }
    }

    @Test func proteinWildcardAndOutOfOrderJoins() throws {
        // X never matches a stop codon.
        #expect(try ProteinSearch.find(ProteinSearch.normalize("MX"), dna: bytes("ATGTAACCC"), circular: false, features: []).hits.allSatisfy { $0.region.start != 0 || $0.reverse })
        // Linear joins listed out of genomic order still report their hits.
        let dna = "ATGCCC" + "GGGGGG" + "GATCCC"
        let location = "join(13..18,1..6)"
        let swapped = SequenceFeature(id: UUID().uuidString, ordinal: 0, type: "CDS", label: "swap", rawLocation: location,
                                      location: try LocationParser.parse(location, length: dna.count), qualifiers: [], provenance: "test")
        let hits = try ProteinSearch.find(ProteinSearch.normalize("DP"), dna: bytes(dna), circular: false, features: [swapped]).hits
        #expect(hits.contains { $0.label == "swap" })
    }

    @Test func repeatsHandleHairpinsAndTandemArrays() throws {
        var generator = SystemRandomNumberGenerator()
        let random = { (count: Int) in (0..<count).map { _ in Array("ACGT".utf8).randomElement(using: &generator)! } }
        let arm = random(20)
        let hairpin = random(30) + arm + DNAAlphabet.reverseComplement(arm) + random(30)
        let found = try SequenceComposition.repeats(hairpin, minimum: 16)
        #expect(found.contains { $0.inverted && $0.first <= 30 && $0.first + $0.length >= 50 && $0.second <= 50 && $0.second + $0.length >= 70 })
        let unit = random(20)
        let tandem = random(30) + unit + unit + unit + random(30)
        for pair in try SequenceComposition.repeats(tandem, minimum: 16) where !pair.inverted {
            #expect(pair.first + pair.length <= pair.second, "overlapping copies \(pair)")
        }
    }
}
