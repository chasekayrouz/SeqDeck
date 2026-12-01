import Foundation

/// A commercial DNA size standard with the vendor's published fragment sizes.
public struct DNALadder: Hashable, Identifiable, Sendable {
    public struct Band: Hashable, Sendable {
        /// Fragment sizes in bp; a vendor-listed doublet (NEB "500/517") has two.
        public let sizes: [Int]
        /// Published mass in this band at the ladder's `loadMicrograms`, when given.
        public let nanograms: Double?
        /// Increased-intensity reference band as marked by the vendor.
        public let reference: Bool
    }
    public let id: String // catalog number
    public let vendor: String
    public let name: String
    /// Ascending by size.
    public let bands: [Band]
    public let loadMicrograms: Double?
    /// Product page or datasheet the sizes were checked against.
    public let source: String
    public var sizes: [Int] { bands.flatMap(\.sizes) }
    public var label: String { "\(vendor) \(name)" }
}

/// Built-in ladders. Sizes, masses and reference bands are copied exactly from each
/// cited vendor page/datasheet (checked 2026-11-17); ladders that could not be checked
/// are omitted. Masses are the vendor's per-band values at the stated load.
public enum LadderCatalog {
    private static func ladder(_ id: String, _ vendor: String, _ name: String, load: Double?, source: String,
                               _ bands: [(sizes: [Int], ng: Double?, reference: Bool)]) -> DNALadder {
        DNALadder(id: id, vendor: vendor, name: name, bands: bands.map { DNALadder.Band(sizes: $0.sizes, nanograms: $0.ng, reference: $0.reference) },
                  loadMicrograms: load, source: source)
    }
    // NEB "Properties & Usage" tables. NEB pages refuse scripted access; they were read
    // through Internet Archive snapshots of the cited URLs (2026-02/03).
    // 1 kb Plus (N3200) and its Quick-Load Purple form (N0550) list identical bands.
    private static let nebOneKbPlus: [(sizes: [Int], ng: Double?, reference: Bool)] = [
        ([100], 61, false), ([200], 32, false), ([300], 37, false), ([400], 49, false), ([500, 517], 124, true),
        ([600], 23, false), ([700], 27, false), ([800], 31, false), ([900], 34, false), ([1000], 122, true),
        ([1200], 45, false), ([1517], 57, false), ([2017], 40, false), ([3001], 120, true), ([4001], 32, false),
        ([5001], 40, false), ([6001], 48, false), ([8001], 40, false), ([10002], 40, false)
    ]
    public static let ladders: [DNALadder] = [
        // https://www.neb.com/en-us/products/n3232-1-kb-dna-ladder — 10 bands; band 10 is the
        // 517 (10a) + 500 (10b) pair, listed separately at 21 ng each; 3.0 kb (3,001 bp) reference.
        ladder("N3232", "NEB", "1 kb DNA Ladder", load: 0.5, source: "https://www.neb.com/en-us/products/n3232-1-kb-dna-ladder", [
            ([500], 21, false), ([517], 21, false), ([1000], 42, false), ([1500], 36, false), ([2000], 48, false),
            ([3001], 125, true), ([4001], 33, false), ([5001], 42, false), ([6001], 50, false), ([8001], 42, false), ([10002], 42, false)
        ]),
        // https://www.neb.com/en-us/products/n3200-1-kb-plus-dna-ladder — 19 bands; mass for a
        // 1.0 µg load; 0.5, 1.0 and 3.0 kb reference bands.
        ladder("N3200", "NEB", "1 kb Plus DNA Ladder", load: 1.0, source: "https://www.neb.com/en-us/products/n3200-1-kb-plus-dna-ladder", nebOneKbPlus),
        // https://www.neb.com/en-us/products/n0550-quick-load-purple-1-kb-plus-dna-ladder — 19 bands, 1 µg/lane.
        ladder("N0550", "NEB", "Quick-Load Purple 1 kb Plus DNA Ladder", load: 1.0,
               source: "https://www.neb.com/en-us/products/n0550-quick-load-purple-1-kb-plus-dna-ladder", nebOneKbPlus),
        // https://www.neb.com/en-us/products/n3231-100-bp-dna-ladder — 12 bands; 500 and 1,000 bp reference.
        ladder("N3231", "NEB", "100 bp DNA Ladder", load: 0.5, source: "https://www.neb.com/en-us/products/n3231-100-bp-dna-ladder", [
            ([100], 48, false), ([200], 25, false), ([300], 29, false), ([400], 38, false), ([500, 517], 97, true), ([600], 18, false),
            ([700], 21, false), ([800], 24, false), ([900], 27, false), ([1000], 95, true), ([1200], 35, false), ([1517], 45, false)
        ]),
        // User guide MAN0013004 Rev. D.00 — 14 fragments; 6000, 3000 and 1000 bp reference; ng per 0.5 µg.
        ladder("SM0311", "Thermo Scientific", "GeneRuler 1 kb DNA Ladder", load: 0.5,
               source: "https://assets.thermofisher.com/TFS-Assets/LSG/manuals/MAN0013004_GeneRuler_1kb_DNALadder_250ug_UG.pdf", [
            ([250], 25, false), ([500], 25, false), ([750], 25, false), ([1000], 60, true), ([1500], 25, false), ([2000], 25, false),
            ([2500], 25, false), ([3000], 70, true), ([3500], 30, false), ([4000], 30, false), ([5000], 30, false), ([6000], 70, true),
            ([8000], 30, false), ([10000], 30, false)
        ]),
        // User guide MAN0013047 Rev. D.00 — 15 fragments; 5000, 1500 and 500 bp reference; ng per 0.5 µg.
        ladder("SM1331", "Thermo Scientific", "GeneRuler 1 kb Plus DNA Ladder", load: 0.5,
               source: "https://assets.thermofisher.com/TFS-Assets/LSG/manuals/MAN0013047_GeneRuler_1kb_Plus_DNALadder_250ug_UG.pdf", [
            ([75], 25, false), ([200], 25, false), ([300], 25, false), ([400], 25, false), ([500], 75, true), ([700], 25, false),
            ([1000], 25, false), ([1500], 80, true), ([2000], 20, false), ([3000], 20, false), ([4000], 20, false), ([5000], 75, true),
            ([7000], 20, false), ([10000], 20, false), ([20000], 20, false)
        ]),
        // User guide MAN0013008 Rev. D.00 — 14 fragments; 1000 and 500 bp reference; ng per 0.5 µg (agarose).
        ladder("SM0321", "Thermo Scientific", "GeneRuler 100 bp Plus DNA Ladder", load: 0.5,
               source: "https://assets.thermofisher.com/TFS-Assets/LSG/manuals/MAN0013008_GeneRuler_100bp_Plus_DNALadder_50ug_UG.pdf", [
            ([100], 30, false), ([200], 30, false), ([300], 30, false), ([400], 30, false), ([500], 80, true), ([600], 27, false),
            ([700], 27, false), ([800], 27, false), ([900], 27, false), ([1000], 80, true), ([1200], 28, false), ([1500], 28, false),
            ([2000], 28, false), ([3000], 28, false)
        ]),
        // Product information sheet MAN0000898 Rev. A.0 (2017 formulation, 100–15,000 bp; older
        // 10787018 lots ran to 12 kb) — 18 fragments; 1,500 bp reference; no per-band mass published.
        ladder("10787018", "Invitrogen", "1 Kb Plus DNA Ladder", load: nil,
               source: "https://assets.thermofisher.com/TFS-Assets/LSG/manuals/1Kb_Plus_DNA_ladder_man.pdf", [
            ([100], nil, false), ([200], nil, false), ([300], nil, false), ([400], nil, false), ([500], nil, false), ([650], nil, false),
            ([850], nil, false), ([1000], nil, false), ([1500], nil, true), ([2000], nil, false), ([3000], nil, false), ([4000], nil, false),
            ([5000], nil, false), ([6000], nil, false), ([7000], nil, false), ([8000], nil, false), ([10000], nil, false), ([15000], nil, false)
        ]),
        // https://www.thermofisher.com/order/catalog/product/AM7720 — complete HindIII digest of
        // lambda DNA. The 4,361 bp cos-end annealing with 23,130 bp is not modeled.
        ladder("AM7720", "Invitrogen", "Lambda DNA/HindIII Markers", load: nil,
               source: "https://www.thermofisher.com/order/catalog/product/AM7720",
               [125, 564, 2027, 2322, 4361, 6557, 9416, 23130].map { ([$0], nil, false) })
    ]
    public static func ladder(id: String) -> DNALadder? { ladders.first { $0.id == id } }
}

/// One fragment loaded in a sample lane.
public struct GelFragment: Hashable, Sendable {
    public let size: Int
    public let label: String
    public let digestFragmentID: Int?
    public init(size: Int, label: String, digestFragmentID: Int? = nil) {
        self.size = size; self.label = label; self.digestFragmentID = digestFragmentID
    }
}

/// A sample lane's predicted fragments; every sample in one gel comes from one record.
public struct GelSample: Sendable {
    public let recordID: String
    public let label: String
    public let fragments: [GelFragment]
    public init(recordID: String, label: String, fragments: [GelFragment]) {
        self.recordID = recordID; self.label = label; self.fragments = fragments
    }
    public init(recordID: String, digest: DigestResult, label: String? = nil) {
        self.init(recordID: recordID, label: label ?? (digest.enzymes.isEmpty ? "Uncut" : digest.enzymes.map(\.name).joined(separator: " + ")),
                  fragments: digest.fragments.map { GelFragment(size: $0.length, label: "Fragment \($0.id + 1)", digestFragmentID: $0.id) })
    }
}

public enum GelLaneContent: Sendable {
    case ladder(DNALadder)
    case sample(GelSample)
}

/// Fragments drawn as one band; co-migrating fragments keep their count.
public struct GelBand: Hashable, Sendable {
    /// Ascending fragment sizes in this band.
    public let sizes: [Int]
    public let labels: [String]
    public let digestFragmentIDs: [Int]
    /// 0 at the well (largest) ... 1 at the far end, from `GelScale.position`.
    public let position: Double
    public let nanograms: Double?
    public let reference: Bool
    public var count: Int { sizes.count }
}

public struct GelLane: Identifiable, Sendable {
    public let id: Int // lane order
    public let label: String
    public let ladder: DNALadder?
    public let bands: [GelBand]
}

/// Virtual agarose gel: at most three sample lanes of one record plus ladder lanes.
/// Migration reuses `GelScale.position` (linear in log bp between the display bounds,
/// clamped). It does not model gel percentage, topology-dependent mobility, band
/// intensity or digestion efficiency. Fragments whose positions lie within `tolerance`
/// (fraction of the run length) of a band's largest member merge into that band.
public struct VirtualGel: Sendable {
    public static let maximumSampleLanes = 3, maximumLadderLanes = 2
    /// About the digest view's 3-point hit tolerance on a ~600-point lane.
    public static let defaultTolerance = 0.005
    public let recordID: String?
    public let lanes: [GelLane]
    /// Display bounds: as the digest view, the larger of 10 kb and twice the largest
    /// band, down to 100 bp or the smallest band.
    public let minimumBP: Int, maximumBP: Int

    public init(lanes contents: [GelLaneContent], tolerance: Double = defaultTolerance) throws {
        let samples = contents.compactMap { if case .sample(let sample) = $0 { return sample } else { return nil } }
        guard !contents.isEmpty else { throw SeqDeckError.message("Add at least one gel lane.") }
        guard samples.count <= Self.maximumSampleLanes, contents.count - samples.count <= Self.maximumLadderLanes else {
            throw SeqDeckError.message("A gel holds at most \(Self.maximumSampleLanes) sample lanes and \(Self.maximumLadderLanes) ladders.")
        }
        guard Set(samples.map(\.recordID)).count <= 1 else { throw SeqDeckError.message("Gel sample lanes must come from the same record.") }
        guard samples.allSatisfy({ !$0.fragments.isEmpty && $0.fragments.allSatisfy { $0.size > 0 } }) else {
            throw SeqDeckError.message("Each sample lane needs fragments with positive sizes.")
        }
        guard tolerance >= 0 else { throw SeqDeckError.message("Co-migration tolerance must not be negative.") }
        let sizes = contents.flatMap { content -> [Int] in
            switch content { case .ladder(let ladder): return ladder.sizes; case .sample(let sample): return sample.fragments.map(\.size) }
        }
        let minimum = min(100, sizes.min() ?? 100), maximum = max(10_000, 2 * (sizes.max() ?? 0))
        func position(_ bp: Int) -> Double { GelScale.position(bp: bp, minimum: minimum, maximum: maximum) }

        typealias Item = (sizes: [Int], labels: [String], ids: [Int], position: Double, nanograms: Double?, reference: Bool)
        func merge(_ items: [Item]) -> [GelBand] {
            var bands = [GelBand](), group = [Item]()
            func close() {
                guard !group.isEmpty else { return }
                let masses = group.compactMap(\.nanograms)
                bands.append(GelBand(sizes: group.flatMap(\.sizes).sorted(), labels: group.flatMap(\.labels), digestFragmentIDs: group.flatMap(\.ids),
                                     position: group.map(\.position).reduce(0, +) / Double(group.count),
                                     nanograms: masses.count == group.count ? masses.reduce(0, +) : nil, reference: group.contains { $0.reference }))
                group = []
            }
            for item in items.sorted(by: { ($0.position, $0.sizes.first ?? 0) < ($1.position, $1.sizes.first ?? 0) }) {
                if let anchor = group.first, item.position - anchor.position > tolerance { close() }
                group.append(item)
            }
            close()
            return bands
        }
        lanes = contents.enumerated().map { index, content in
            switch content {
            case .ladder(let ladder):
                let items = ladder.bands.map { band -> Item in
                    (band.sizes, [band.sizes.map(String.init).joined(separator: "/") + " bp"], [],
                     band.sizes.map(position).reduce(0, +) / Double(band.sizes.count), band.nanograms, band.reference)
                }
                return GelLane(id: index, label: ladder.label, ladder: ladder, bands: merge(items))
            case .sample(let sample):
                let items = sample.fragments.map { fragment -> Item in
                    ([fragment.size], [fragment.label], fragment.digestFragmentID.map { [$0] } ?? [], position(fragment.size), nil, false)
                }
                return GelLane(id: index, label: sample.label, ladder: nil, bands: merge(items))
            }
        }
        recordID = samples.first?.recordID; minimumBP = minimum; maximumBP = maximum
    }

    public func position(bp: Int) -> Double { GelScale.position(bp: bp, minimum: minimumBP, maximum: maximumBP) }
}
