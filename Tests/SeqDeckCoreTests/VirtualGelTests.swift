import Foundation
import Testing
@testable import SeqDeckCore

struct VirtualGelTests {
    func sample(_ sizes: [Int], record: String = "record", label: String = "Digest") -> GelLaneContent {
        .sample(GelSample(recordID: record, label: label, fragments: sizes.enumerated().map { GelFragment(size: $1, label: "Fragment \($0 + 1)") }))
    }

    @Test func ladderCatalogIntegrity() throws {
        let ladders = LadderCatalog.ladders
        #expect(Set(ladders.map(\.id)) == ["N3232", "N3200", "N0550", "N3231", "SM0311", "SM1331", "SM0321", "10787018", "AM7720"])
        #expect(Set(ladders.map(\.id)).count == ladders.count)
        for ladder in ladders {
            let sizes = ladder.sizes
            #expect(!sizes.isEmpty && sizes.allSatisfy { $0 > 0 }, "\(ladder.id)")
            #expect(zip(sizes, sizes.dropFirst()).allSatisfy { $0 < $1 }, "\(ladder.id) sorted and unique")
            #expect(ladder.bands.allSatisfy { !$0.sizes.isEmpty && ($0.nanograms ?? 1) > 0 }, "\(ladder.id)")
            #expect(ladder.source.hasPrefix("https://"), "\(ladder.id)")
            #expect(ladder.loadMicrograms == nil || ladder.bands.allSatisfy { $0.nanograms != nil }, "\(ladder.id)")
        }
        // Spot checks against the cited vendor tables.
        let neb1kb = try #require(LadderCatalog.ladder(id: "N3232"))
        #expect(neb1kb.sizes == [500, 517, 1000, 1500, 2000, 3001, 4001, 5001, 6001, 8001, 10002])
        #expect(neb1kb.bands.filter(\.reference).map(\.sizes) == [[3001]] && neb1kb.bands.compactMap(\.nanograms).reduce(0, +) == 502)
        let nebPlus = try #require(LadderCatalog.ladder(id: "N3200"))
        #expect(nebPlus.bands.count == 19 && nebPlus.bands.filter(\.reference).map(\.sizes) == [[500, 517], [1000], [3001]])
        #expect(LadderCatalog.ladder(id: "N0550")?.bands == nebPlus.bands)
        #expect(LadderCatalog.ladder(id: "N3231")?.bands.count == 12 && LadderCatalog.ladder(id: "N3231")?.sizes.last == 1517)
        #expect(LadderCatalog.ladder(id: "SM0311")?.sizes == [250, 500, 750, 1000, 1500, 2000, 2500, 3000, 3500, 4000, 5000, 6000, 8000, 10000])
        #expect(LadderCatalog.ladder(id: "SM1331")?.sizes == [75, 200, 300, 400, 500, 700, 1000, 1500, 2000, 3000, 4000, 5000, 7000, 10000, 20000])
        #expect(LadderCatalog.ladder(id: "SM0321")?.sizes == [100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 1200, 1500, 2000, 3000])
        #expect(LadderCatalog.ladder(id: "10787018")?.sizes.count == 18 && LadderCatalog.ladder(id: "10787018")?.sizes.last == 15000)
        #expect(LadderCatalog.ladder(id: "AM7720")?.sizes == [125, 564, 2027, 2322, 4361, 6557, 9416, 23130])
        // Vendor mass tables sum to the stated load (0.5 µg = 500 ng; 1 µg = 1000 ng).
        for id in ["SM0311", "SM1331", "SM0321"] {
            let ladder = try #require(LadderCatalog.ladder(id: id))
            #expect(ladder.bands.compactMap(\.nanograms).reduce(0, +) == 500, "\(id)")
        }
    }

    @Test func laneLimitsAndSameRecord() throws {
        let ladder = try #require(LadderCatalog.ladder(id: "N3232"))
        let gel = try VirtualGel(lanes: [.ladder(ladder), sample([3000]), sample([2000, 1000]), sample([500]), .ladder(ladder)])
        #expect(gel.lanes.map(\.id) == [0, 1, 2, 3, 4] && gel.recordID == "record")
        #expect(gel.lanes[0].label == "NEB 1 kb DNA Ladder" && gel.lanes[0].ladder == ladder && gel.lanes[1].ladder == nil)
        #expect(throws: (any Error).self) { try VirtualGel(lanes: [sample([1]), sample([2]), sample([3]), sample([4])]) }
        #expect(throws: (any Error).self) { try VirtualGel(lanes: [sample([100]), sample([200], record: "other")]) }
        #expect(throws: (any Error).self) { try VirtualGel(lanes: [.ladder(ladder), .ladder(ladder), .ladder(ladder)]) }
        #expect(throws: (any Error).self) { try VirtualGel(lanes: []) }
        #expect(throws: (any Error).self) { try VirtualGel(lanes: [sample([0])]) }
        #expect(throws: (any Error).self) { try VirtualGel(lanes: [sample([])]) }
    }

    @Test func bandPositionsAreMonotonicInSize() throws {
        let gel = try VirtualGel(lanes: [.ladder(try #require(LadderCatalog.ladder(id: "SM1331"))), .ladder(try #require(LadderCatalog.ladder(id: "AM7720"))),
                                         sample([90, 350, 1234, 8000, 30000])])
        // Bounds follow the digest view: ≥10 kb and twice the largest band; down to the smallest band.
        #expect(gel.minimumBP == 75 && gel.maximumBP == 60000)
        let bands = gel.lanes.flatMap(\.bands)
        for a in bands { for b in bands where a.sizes.max()! < b.sizes.min()! { #expect(a.position > b.position) } }
        for lane in gel.lanes { #expect(zip(lane.bands, lane.bands.dropFirst()).allSatisfy { $0.position < $1.position }) }
        #expect(gel.position(bp: 75) == 1 && gel.position(bp: 60000) == 0 && gel.position(bp: 10) == 1)
    }

    @Test func coMigratingBandsMergeWithCount() throws {
        let gel = try VirtualGel(lanes: [sample([1000, 1003, 5000])])
        #expect(gel.lanes[0].bands.map(\.count) == [1, 2])
        #expect(gel.lanes[0].bands[1].sizes == [1000, 1003] && gel.lanes[0].bands[1].labels == ["Fragment 2", "Fragment 1"])
        // NEB's vendor doublet stays one band with its published mass; 500 and 517 listed apart merge only within tolerance.
        let plus = try VirtualGel(lanes: [.ladder(try #require(LadderCatalog.ladder(id: "N3200")))])
        let doublet = try #require(plus.lanes[0].bands.first { $0.sizes == [500, 517] })
        #expect(doublet.nanograms == 124 && doublet.reference && doublet.labels == ["500/517 bp"])
        let neb1kb = try #require(LadderCatalog.ladder(id: "N3232"))
        #expect(try VirtualGel(lanes: [.ladder(neb1kb)]).lanes[0].bands.count == 11)
        let wide = try VirtualGel(lanes: [.ladder(neb1kb)], tolerance: 0.01).lanes[0].bands
        #expect(wide.count == 10 && wide.last?.sizes == [500, 517] && wide.last?.nanograms == 42)
        // Digest lanes keep fragment identities and the enzyme label.
        let bases = "GAATTCAAAAAAAAAAGAATTCAAAAAAAAAAAAAAAAAAAAGAATTC"
        let enzyme = try #require(RestrictionCatalog.enzymes.first { $0.name == "EcoRI" })
        let digest = VirtualDigest.run(length: bases.count, topology: .circular,
                                       sites: RestrictionAnalysis.sites(bases: bases, topology: .circular, enzyme: enzyme), enzymes: [enzyme])
        let lane = try VirtualGel(lanes: [.sample(GelSample(recordID: "r", digest: digest))]).lanes[0]
        #expect(lane.label == "EcoRI" && lane.bands.flatMap(\.digestFragmentIDs).sorted() == digest.fragments.map(\.id))
        #expect(lane.bands.map(\.count).reduce(0, +) == digest.fragments.count)
    }
}
