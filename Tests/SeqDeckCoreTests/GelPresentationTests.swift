import Foundation
import Testing
@testable import SeqDeckCore

struct GelPresentationTests {
    @Test func labelPlacementPrefersReferenceBandsAndEnds() {
        // Five labels 6 pt apart with 11.5 pt spacing: the reference (index 2) wins, then the ends.
        #expect(GelPresentation.labelIndices(positions: [0, 6, 12, 18, 24], priorities: [1, 0, 2, 0, 1], spacing: 11.5) == [0, 2, 4])
        // Without priorities, earlier positions claim space first.
        #expect(GelPresentation.labelIndices(positions: [0, 6, 12, 18, 24], priorities: [0, 0, 0, 0, 0], spacing: 11.5) == [0, 2, 4])
        #expect(GelPresentation.labelIndices(positions: [0, 5, 30], priorities: [0, 2, 0], spacing: 11.5) == [1, 2])
        // Every label fits when spacing allows; nothing to place is not an error.
        #expect(GelPresentation.labelIndices(positions: [40, 0, 20], priorities: [0, 0, 0], spacing: 11.5) == [0, 1, 2])
        #expect(GelPresentation.labelIndices(positions: [], priorities: [], spacing: 11.5).isEmpty)
    }

    @Test func brightnessIsGentleAndBounded() {
        #expect(GelPresentation.brightness(mass: 100, maximum: 100) == 1)
        #expect(GelPresentation.brightness(mass: 25, maximum: 100) == 0.55 + 0.45 * 0.5)
        #expect(GelPresentation.brightness(mass: 1, maximum: 100) > 0.55 && GelPresentation.brightness(mass: 1, maximum: 100) < 0.6)
        // Unknown masses read as the midpoint; no mass can exceed full brightness or fall below the floor.
        #expect(GelPresentation.brightness(mass: nil, maximum: 100) == 0.775)
        #expect(GelPresentation.brightness(mass: 50, maximum: 0) == 0.775 && GelPresentation.brightness(mass: -3, maximum: 100) == 0.775)
        #expect(GelPresentation.brightness(mass: 400, maximum: 100) == 1)
    }

    @Test func bandMassFollowsLengthForSamplesAndVendorMassForLadders() throws {
        let plus = try #require(LadderCatalog.ladder(id: "N3200"))
        let sample = GelSample(recordID: "r", label: "Digest", fragments: [GelFragment(size: 1000, label: "F1", digestFragmentID: 0),
                                                                          GelFragment(size: 1002, label: "F2", digestFragmentID: 1),
                                                                          GelFragment(size: 4000, label: "F3", digestFragmentID: 2)])
        let gel = try VirtualGel(lanes: [.ladder(plus), .sample(sample)])
        // Bands run from the well (largest) down, the reverse of the catalog's ascending order.
        #expect(gel.lanes[0].bands.map(\.relativeMass) == plus.bands.reversed().map(\.nanograms))
        // Co-migrating 1,000 + 1,002 bp carry their summed length; the 4 kb fragment its own.
        #expect(gel.lanes[1].bands.map(\.relativeMass) == [4000, 2002])
        // A lane without digest fragment identities and a ladder without masses have no comparable mass.
        let plain = try VirtualGel(lanes: [.sample(GelSample(recordID: "r", label: "x", fragments: [GelFragment(size: 500, label: "a")])),
                                           .ladder(try #require(LadderCatalog.ladder(id: "AM7720")))])
        #expect(plain.lanes.flatMap(\.bands).allSatisfy { $0.relativeMass == nil })
    }

    @Test func uncutCircleIsOnlyACircularMoleculeWithoutCuts() throws {
        let bases = "GAATTCAAAAAAAAAAGGATCCAAAAAAAAAAAAAAAAAAAA"
        let ecoRI = try #require(RestrictionCatalog.enzymes.first { $0.name == "EcoRI" })
        let circularSites = RestrictionAnalysis.sites(bases: bases, topology: .circular, enzyme: ecoRI)
        let uncut = VirtualDigest.run(length: bases.count, topology: .circular, sites: [], enzymes: [])
        #expect(uncut.isUncutCircle && uncut.fragments.map(\.length) == [bases.count])
        // One cut linearizes the circle: a real linear band, not the caveat.
        let linearized = VirtualDigest.run(length: bases.count, topology: .circular, sites: circularSites, enzymes: [ecoRI])
        #expect(!linearized.isUncutCircle && linearized.fragments.map(\.length) == [bases.count])
        // An enzyme with no site leaves the circle uncut; uncut linear DNA is an ordinary band.
        let smaI = try #require(RestrictionCatalog.enzymes.first { $0.name == "SmaI" })
        #expect(VirtualDigest.run(length: bases.count, topology: .circular, sites: [], enzymes: [smaI]).isUncutCircle)
        #expect(!VirtualDigest.run(length: bases.count, topology: .linear, sites: [], enzymes: []).isUncutCircle)
    }

    @Test func ladderShortNames() throws {
        #expect(try #require(LadderCatalog.ladder(id: "N3200")).shortName == "1 kb Plus")
        #expect(try #require(LadderCatalog.ladder(id: "SM0311")).shortName == "GeneRuler 1 kb")
        #expect(try #require(LadderCatalog.ladder(id: "AM7720")).shortName == "Lambda DNA/HindIII")
        #expect(LadderCatalog.ladders.allSatisfy { !$0.shortName.isEmpty && $0.shortName.count <= $0.name.count })
    }
}
