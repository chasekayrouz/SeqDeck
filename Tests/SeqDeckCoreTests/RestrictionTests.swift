import Foundation
import Testing
@testable import SeqDeckCore

struct RestrictionTests {
    private func enzyme(_ name: String) -> RestrictionEnzyme { RestrictionCatalog.enzymes.first { $0.name == name }! }

    @Test func catalogAndCleavageClasses() {
        #expect(RestrictionCatalog.enzymes.count == 729)
        #expect(enzyme("EcoRI").topOffset == 1 && enzyme("EcoRI").bottomOffset == 5)
        #expect(enzyme("EcoRI").overhang == .fivePrime(4))
        #expect(enzyme("SmaI").overhang == .blunt)
        #expect(enzyme("PstI").overhang == .threePrime(4))
        #expect(enzyme("BsaI").topOffset == 7 && enzyme("BsaI").bottomOffset == 11)
        #expect(!RestrictionCatalog.enzymes.contains { $0.name == "BaeI" }) // two double-strand cuts
    }
    @Test func recognitionStrandsAndAmbiguity() {
        let eco = RestrictionAnalysis.sites(bases: "GAATTCGAATTC", topology: .linear, enzyme: enzyme("EcoRI"))
        #expect(eco.count == 2 && eco.map(\.topCut) == [1, 7] && eco.map(\.bottomCut) == [5, 11])
        let apo = RestrictionAnalysis.sites(bases: "AAATTCGAATTT", topology: .linear, enzyme: enzyme("ApoI"))
        #expect(apo.count == 2)
        #expect(RestrictionAnalysis.sites(bases: "NAATTC", topology: .linear, enzyme: enzyme("EcoRI")).isEmpty)
        let forward = RestrictionAnalysis.sites(bases: "GGTCTCAAAAAA", topology: .linear, enzyme: enzyme("BsaI"))
        #expect(forward.count == 1 && forward[0].strand == .forward)
        #expect(forward[0].topCut == 7 && forward[0].bottomCut == 11)
        let reverse = RestrictionAnalysis.sites(bases: "AAAAAAGAGACC", topology: .linear, enzyme: enzyme("BsaI"))
        #expect(reverse.count == 1 && reverse[0].strand == .reverse)
        #expect(reverse[0].topCut == 1 && reverse[0].bottomCut == 5)
    }
    @Test func circularRecognitionAndOffsiteBoundaries() {
        let circle = RestrictionAnalysis.sites(bases: "AATTCG", topology: .circular, enzyme: enzyme("EcoRI"))
        #expect(circle.count == 1 && circle[0].recognitionStart == 5)
        #expect(circle[0].topCut == 0 && circle[0].bottomCut == 4)
        #expect(RestrictionAnalysis.sites(bases: "AATTCG", topology: .linear, enzyme: enzyme("EcoRI")).isEmpty)
        let offsite = RestrictionAnalysis.sites(bases: "GGTCTCA", topology: .circular, enzyme: enzyme("BsaI"))
        #expect(offsite.count == 1 && offsite[0].topCut == 0 && offsite[0].bottomCut == 4)
        #expect(RestrictionAnalysis.sites(bases: "GGTCTCA", topology: .linear, enzyme: enzyme("BsaI")).isEmpty)
    }
    @Test func filtersAndDigestFragments() {
        #expect(CutterCountFilter.none.includes(0) && !CutterCountFilter.none.includes(1))
        #expect(CutterCountFilter.one.includes(1) && !CutterCountFilter.one.includes(2))
        #expect(CutterCountFilter.two.includes(2) && CutterCountFilter.threeOrMore.includes(4))
        #expect(CutterCountFilter.exactly(7).includes(7) && !CutterCountFilter.exactly(7).includes(6))
        let dna = "GAATTCGGATCC"
        let enzymes = [enzyme("EcoRI"), enzyme("BamHI")]
        let sites = enzymes.flatMap { RestrictionAnalysis.sites(bases: dna, topology: .linear, enzyme: $0) }
        #expect(CutRegionFilter.inside.includes(sites, selection: 0..<5))
        #expect(CutRegionFilter.outside.includes(sites, selection: 0..<5))
        #expect(!CutRegionFilter.onlyInside.includes(sites, selection: 0..<5))
        #expect(CutRegionFilter.onlyOutside.includes(Array(sites.suffix(1)), selection: 0..<5))
        let linear = VirtualDigest.run(length: dna.count, topology: .linear, sites: sites, enzymes: enzymes)
        #expect(linear.fragments.map(\.length) == [1, 6, 5])
        #expect(linear.fragments.reduce(0) { $0 + $1.length } == dna.count)
        #expect(linear.fragments[1].range == 1..<7)
        #expect(linear.fragments[1].left.first?.enzyme.name == "EcoRI")
        #expect(linear.fragments[1].right.first?.enzyme.name == "BamHI")
        let circular = VirtualDigest.run(length: dna.count, topology: .circular, sites: sites, enzymes: enzymes)
        #expect(circular.fragments.map(\.length) == [6, 6])
        #expect(circular.fragments[1].wrapsOrigin)
        #expect(circular.fragments.reduce(0) { $0 + $1.length } == dna.count)
        let uncut = VirtualDigest.run(length: dna.count, topology: .circular, sites: [], enzymes: enzymes)
        #expect(uncut.fragments.count == 1 && uncut.fragments[0].length == dna.count)
    }
    @Test func mapLayoutUsesCanonicalSegmentsAndStableLabels() throws {
        let origin = SequenceFeature(id: "origin", ordinal: 1, type: "CDS", label: "origin CDS", rawLocation: "join(9..10,1..2)",
            location: try LocationParser.parse("join(9..10,1..2)", length: 10), qualifiers: [], provenance: "test")
        let reverse = SequenceFeature(id: "reverse", ordinal: 2, type: "gene", label: "reverse", rawLocation: "complement(4..8)",
            location: try LocationParser.parse("complement(4..8)", length: 10), qualifiers: [], provenance: "test")
        let first = MoleculeMapLayout(length: 10, topology: .circular, features: [origin, reverse])
        let second = MoleculeMapLayout(length: 10, topology: .circular, features: [origin, reverse])
        #expect(first.segments.filter { $0.featureID == "origin" }.map(\.range) == [8..<10, 0..<2])
        #expect(first.segments.first { $0.featureID == "reverse" }?.strand == .reverse)
        #expect(first.labels.map(\.y) == second.labels.map(\.y))
        #expect(MoleculeMapLayout(length: 10, topology: .linear, features: [origin]).segments.count == 2)
        #expect(AnnotatedSequenceLayout(bases: String(repeating: "A", count: 10), features: [origin]).rows[0].tracks.count == 2)
        let crowded = (0..<100).map { index in
            SequenceFeature(id: "f\(index)", ordinal: index, type: "misc_feature", label: "feature \(index)",
                rawLocation: "1..5", location: origin.location, qualifiers: [], provenance: "test")
        }
        let crowdedLayout = MoleculeMapLayout(length: 10, topology: .circular, features: crowded)
        #expect(crowdedLayout.labels.count == 28)
        for side in [false, true] {
            let ys = crowdedLayout.labels.filter { $0.right == side }.map(\.y).sorted()
            #expect(zip(ys, ys.dropFirst()).allSatisfy { $1 - $0 >= 0.02 })
        }
    }
    @Test func gelMigrationIsLogarithmic() {
        #expect(GelScale.position(bp: 10000) == 0)
        #expect(GelScale.position(bp: 100) == 1)
        #expect(abs(GelScale.position(bp: 1000) - 0.5) < 0.0001)
        #expect(GelScale.position(bp: 5000) < GelScale.position(bp: 500))
    }
    @Test func committedBiopythonOracle() throws {
        struct Oracle: Decodable {
            struct Case: Decodable {
                let name: String; let sequence: String; let circular: Bool
                let enzymes: [String]; let topCuts: [Int]; let fragmentSizes: [Int]
            }
            let biopython: String; let cases: [Case]
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let oracle = try JSONDecoder().decode(Oracle.self, from: Data(contentsOf: root.appendingPathComponent("Fixtures/Restriction/oracle.json")))
        #expect(oracle.biopython == "1.85" && oracle.cases.count == 10)
        for example in oracle.cases {
            let enzymes = example.enzymes.map(enzyme)
            let topology: Topology = example.circular ? .circular : .linear
            let sites = enzymes.flatMap { RestrictionAnalysis.sites(bases: example.sequence, topology: topology, enzyme: $0) }
            #expect(sites.map(\.topCut).sorted() == example.topCuts, "Top-strand cut positions: \(example.name)")
            let digest = VirtualDigest.run(length: example.sequence.count, topology: topology, sites: sites, enzymes: enzymes)
            #expect(digest.fragments.map(\.length).sorted() == example.fragmentSizes, "Fragment sizes: \(example.name)")
        }
    }
    @Test func ordinaryPlasmidAnalysisTiming() {
        // Deterministic synthetic 74-bp block; see Fixtures/README.md.
        let repeatUnit = String(repeating: "ACGT", count: 8) + "GAATTC"
            + String(repeating: "TGCA", count: 6) + "GGATCC" + "ACGTAC"
        let dna = String(repeating: repeatUnit, count: 70)
        let start = Date()
        let result = RestrictionAnalysis.analyze(bases: dna, topology: .circular)
        let milliseconds = Date().timeIntervalSince(start) * 1000
        #expect(result.count == 729)
        print("Restriction benchmark: 729 enzymes x \(dna.count) bp circular = \(String(format: "%.2f", milliseconds)) ms")
    }
}
