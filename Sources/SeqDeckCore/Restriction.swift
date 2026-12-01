import Foundation

/// Offsets count bonds from the first recognition base on the forward strand.
/// They may lie outside the recognition sequence for Type IIS enzymes.
public struct RestrictionEnzyme: Hashable, Sendable, Identifiable {
    public let name: String
    public let recognition: String
    public let topOffset: Int
    public let bottomOffset: Int
    public var id: String { name }
    public init(name: String, recognition: String, topOffset: Int, bottomOffset: Int) {
        self.name = name; self.recognition = recognition
        self.topOffset = topOffset; self.bottomOffset = bottomOffset
    }
    public var overhang: Overhang {
        if topOffset == bottomOffset { return .blunt }
        return topOffset < bottomOffset ? .fivePrime(bottomOffset - topOffset) : .threePrime(topOffset - bottomOffset)
    }
    public var cleavagePattern: String {
        "top +\(topOffset), bottom +\(bottomOffset) from recognition start"
    }
    /// Recognition bases other than N; "6-cutter" conventionally counts these.
    public var specifiedLength: Int { recognition.utf8.filter { $0 != 78 }.count }
    /// Type IIS-style cleavage: at least one strand is cut outside the recognition sequence.
    public var cutsOutsideRecognition: Bool {
        let m = recognition.utf8.count
        return topOffset < 0 || topOffset > m || bottomOffset < 0 || bottomOffset > m
    }
}

public enum Overhang: Hashable, Sendable {
    case blunt, fivePrime(Int), threePrime(Int)
    public var label: String {
        switch self {
        case .blunt: return "Blunt"
        case .fivePrime(let n): return "5′ overhang · \(n) nt"
        case .threePrime(let n): return "3′ overhang · \(n) nt"
        }
    }
}

public enum RestrictionCatalog {
    /// Biopython 1.85 Restriction_Dictionary, REBASE emboss v404 (2024).
    /// Only one fully specified double-strand cut per recognition is included.
    public static let enzymes: [RestrictionEnzyme] = {
        guard let url = Bundle.main.url(forResource: "Enzymes", withExtension: "tsv") ?? Bundle.module.url(forResource: "Enzymes", withExtension: "tsv"),
              let data = try? String(contentsOf: url, encoding: .utf8) else { preconditionFailure("Bundled enzyme catalog missing") }
        return data.split(separator: "\n").filter { !$0.hasPrefix("#") }.map { row in
            let fields = row.split(separator: "\t")
            precondition(fields.count == 4)
            return RestrictionEnzyme(name: String(fields[0]), recognition: String(fields[1]),
                                     topOffset: Int(fields[2])!, bottomOffset: Int(fields[3])!)
        }
    }()
}

extension RestrictionCatalog {
    /// Familiar commercially common enzymes, used only to choose display defaults and
    /// a representative among identical isoschizomers. It is not an inventory claim.
    public static let commonLab: [String] = [
        "AatII", "AclI", "AflII", "AgeI", "ApaI", "AscI", "AseI", "AvrII", "BamHI", "BbsI", "BglII", "BsaI", "BsiWI", "BsmBI",
        "BspEI", "BsrGI", "BstBI", "BstEII", "ClaI", "DraI", "EcoRI", "EcoRV", "FseI", "HindIII", "HpaI", "KasI", "KpnI", "MfeI",
        "MluI", "MscI", "NarI", "NcoI", "NdeI", "NheI", "NotI", "NruI", "NsiI", "PacI", "PciI", "PmeI", "PstI", "PvuI", "PvuII",
        "SacI", "SacII", "SalI", "SapI", "SbfI", "ScaI", "SfiI", "SmaI", "SnaBI", "SpeI", "SphI", "StuI", "SwaI", "XbaI", "XhoI", "XmaI"
    ].filter { name in enzymes.contains { $0.name == name } }
    /// Exactly one representative per identical recognition and cleavage pattern.
    /// Neoschizomers (same site, different cut) remain distinct.
    public static let prototypeNames: Set<String> = {
        let preferred = Set(commonLab)
        var chosen = [String: String]()
        for enzyme in enzymes {
            let key = "\(enzyme.recognition)|\(enzyme.topOffset)|\(enzyme.bottomOffset)"
            guard let current = chosen[key] else { chosen[key] = enzyme.name; continue }
            let better = preferred.contains(enzyme.name) != preferred.contains(current)
                ? preferred.contains(enzyme.name) : enzyme.name < current
            if better { chosen[key] = enzyme.name }
        }
        return Set(chosen.values)
    }()
}

/// Named starting selections. Applying a set replaces the per-tab selection; it never
/// changes the catalog or analysis results.
public enum EnzymeSet: String, CaseIterable, Sendable {
    case uniqueSixPlus = "Unique 6+ cutters", uniqueAny = "Unique cutters", commonLab = "Common lab enzymes", typeIIS = "Type IIS (outside cutters)"
    public func names(results: [String: [RestrictionSite]]) -> Set<String> {
        let prototypes = RestrictionCatalog.prototypeNames
        return Set(RestrictionCatalog.enzymes.filter { enzyme in
            let count = results[enzyme.name]?.count ?? 0
            switch self {
            case .uniqueSixPlus: return count == 1 && enzyme.specifiedLength >= 6 && prototypes.contains(enzyme.name)
            case .uniqueAny: return count == 1 && prototypes.contains(enzyme.name)
            case .commonLab: return count > 0 && RestrictionCatalog.commonLab.contains(enzyme.name)
            case .typeIIS: return count > 0 && enzyme.cutsOutsideRecognition && prototypes.contains(enzyme.name)
            }
        }.map(\.name))
    }
}

public struct RestrictionSite: Hashable, Sendable, Identifiable {
    public let enzyme: RestrictionEnzyme
    /// Zero-based first recognition base; may cross the origin on a circle.
    public let recognitionStart: Int
    public let strand: Strand
    /// Zero-based bond positions; circular positions are modulo molecule length.
    public let topCut: Int
    public let bottomCut: Int
    public let overhang: Overhang
    public var id: String { "\(enzyme.name):\(recognitionStart):\(strand.rawValue)" }
    public func cutLabel(length: Int, topology: Topology) -> String {
        if topCut == 0 { return topology == .circular ? "origin (between \(length) and 1)" : "before base 1" }
        return "after base \(topCut)"
    }
    /// Compact one-based display coordinate: the base preceding the top-strand cut.
    /// A circular origin cut is shown as the final base; a linear start as 0.
    public func cutPosition(length: Int, topology: Topology) -> Int {
        topCut == 0 && topology == .circular ? length : topCut
    }
    /// Single-stranded bases between the two cut bonds, read 5′→3′ on the top strand.
    /// Blunt cuts return an empty string; circular stagger may cross the origin.
    public func overhangSequence(_ bases: [UInt8], topology: Topology) -> String {
        // The stagger length is fixed by the enzyme; a 5′ overhang starts at the top cut
        // and a 3′ overhang at the bottom cut, reading forward (through a circular origin).
        let n = bases.count, count = abs(enzyme.topOffset - enzyme.bottomOffset)
        guard n > 0, count > 0, count < n else { return "" }
        let from = overhang.isFivePrime ? topCut : bottomCut
        guard topology == .circular || from + count <= n else { return "" }
        return String(decoding: (0..<count).map { bases[(from + $0) % n] }, as: UTF8.self)
    }
}

extension Overhang {
    public var isFivePrime: Bool { if case .fivePrime = self { return true }; return false }
}

public enum RestrictionAnalysis {
    // A target ambiguity matches only if every possible nucleotide satisfies the
    // enzyme pattern. This deliberately avoids reporting speculative cuts as certain.
    private static func mask(_ base: UInt8) -> UInt8 {
        switch base {
        case 65: return 1; case 67: return 2; case 71: return 4; case 84: return 8
        case 82: return 5; case 89: return 10; case 83: return 6; case 87: return 9
        case 75: return 12; case 77: return 3; case 66: return 14; case 68: return 13
        case 72: return 11; case 86: return 7; case 78: return 15
        default: return 0
        }
    }
    private static func complement(_ mask: UInt8) -> UInt8 {
        ((mask & 1) << 3) | ((mask & 8) >> 3) | ((mask & 2) << 1) | ((mask & 4) >> 1)
    }
    public static func sites(bases: String, topology: Topology, enzyme: RestrictionEnzyme) -> [RestrictionSite] {
        search(masks: Array(bases.uppercased().utf8).map(mask), topology: topology, enzyme: enzyme)
    }
    private static func search(masks dna: [UInt8], topology: Topology, enzyme: RestrictionEnzyme) -> [RestrictionSite] {
        let pattern = Array(enzyme.recognition.utf8)
        let n = dna.count, m = pattern.count
        guard n > 0, m > 0, pattern.allSatisfy({ mask($0) != 0 }) else { return [] }
        if topology != .circular && m > n { return [] }
        let masks = pattern.map(mask)
        let reverseMasks = masks.reversed().map(complement)
        let palindrome = masks == reverseMasks
        let limit = topology == .circular ? n : n - m + 1
        var found: [RestrictionSite] = []
        for start in 0..<limit {
            for reverse in 0..<(palindrome ? 1 : 2) {
                let expected = reverse == 1 ? reverseMasks : masks
                var matches = true
                for offset in 0..<m {
                    let index = start + offset
                    let target = dna[index < n ? index : index % n]
                    if target == 0 || target & ~expected[offset] != 0 { matches = false; break }
                }
                guard matches else { continue }
                let top = start + (reverse == 1 ? m - enzyme.bottomOffset : enzyme.topOffset)
                let bottom = start + (reverse == 1 ? m - enzyme.topOffset : enzyme.bottomOffset)
                if topology != .circular && !(0...n).contains(top) { continue }
                if topology != .circular && !(0...n).contains(bottom) { continue }
                let t = topology == .circular ? ((top % n) + n) % n : top
                let b = topology == .circular ? ((bottom % n) + n) % n : bottom
                // Orientation reverses the stagger, but overhang polarity does not.
                found.append(RestrictionSite(enzyme: enzyme, recognitionStart: start,
                    strand: reverse == 1 ? .reverse : .forward, topCut: t, bottomCut: b, overhang: enzyme.overhang))
            }
        }
        return found.sorted { ($0.topCut, $0.recognitionStart, $0.strand.rawValue) < ($1.topCut, $1.recognitionStart, $1.strand.rawValue) }
    }
    public static func analyze(bases: String, topology: Topology, enzymes: [RestrictionEnzyme] = RestrictionCatalog.enzymes) -> [String: [RestrictionSite]] {
        let dna = Array(bases.uppercased().utf8).map(mask)
        return Dictionary(uniqueKeysWithValues: enzymes.map { ($0.name, search(masks: dna, topology: topology, enzyme: $0)) })
    }
}

public enum CutterCountFilter: Equatable, Sendable {
    case all, none, one, two, threeOrMore, exactly(Int)
    public func includes(_ count: Int) -> Bool {
        switch self {
        case .all: return true; case .none: return count == 0; case .one: return count == 1
        case .two: return count == 2; case .threeOrMore: return count >= 3
        case .exactly(let number): return count == number
        }
    }
}

public enum CutRegionFilter: String, CaseIterable, Sendable {
    case anywhere = "Anywhere", inside = "Inside selection", outside = "Outside selection"
    case onlyInside = "Only inside", onlyOutside = "Only outside"
    public func includes(_ sites: [RestrictionSite], selection: Range<Int>?) -> Bool {
        includes(sites, ranges: selection.map { [$0] })
    }
    public func includes(_ sites: [RestrictionSite], ranges: [Range<Int>]?) -> Bool {
        guard let ranges else { return true }
        let inside = sites.filter { site in ranges.contains { $0.contains(site.topCut) } }.count
        switch self {
        case .anywhere: return true
        case .inside: return inside > 0
        case .outside: return inside < sites.count
        case .onlyInside: return !sites.isEmpty && inside == sites.count
        case .onlyOutside: return !sites.isEmpty && inside == 0
        }
    }
}

public struct DigestFragment: Sendable, Identifiable {
    public let id: Int
    public let start: Int // zero-based bond, inclusive
    public let end: Int // zero-based bond, exclusive for linear or modulo for circle
    public let length: Int
    public let wrapsOrigin: Bool
    public let left: [RestrictionSite]
    public let right: [RestrictionSite]
    public var range: Range<Int>? { wrapsOrigin ? nil : start..<end }
    public var leftEnd: String { Self.endLabel(left) }
    public var rightEnd: String { Self.endLabel(right) }
    private static func endLabel(_ sites: [RestrictionSite]) -> String {
        if sites.isEmpty { return "Native end" }
        let ends = Set(sites.map(\.overhang))
        return ends.count == 1 ? ends.first!.label : "Mixed cleavage patterns"
    }
}
public struct DigestResult: Sendable {
    public let length: Int
    public let topology: Topology
    public let enzymes: [RestrictionEnzyme]
    public let cuts: [RestrictionSite]
    public let fragments: [DigestFragment]
}
public enum VirtualDigest {
    public static func run(length: Int, topology: Topology, sites: [RestrictionSite], enzymes: [RestrictionEnzyme]) -> DigestResult {
        precondition(length > 0)
        let chosen = Set(enzymes.map(\.name))
        let filtered = sites.filter { chosen.contains($0.enzyme.name) }
        let grouped = Dictionary(grouping: filtered, by: \.topCut)
        let points = grouped.keys.sorted()
        var fragments: [DigestFragment] = []
        if topology == .circular {
            if points.isEmpty {
                fragments = [DigestFragment(id: 0, start: 0, end: 0, length: length, wrapsOrigin: true, left: [], right: [])]
            } else {
                for i in points.indices {
                    let a = points[i], b = points[(i + 1) % points.count]
                    let size = (b - a + length) % length
                    fragments.append(DigestFragment(id: i, start: a, end: b, length: points.count == 1 ? length : size,
                        wrapsOrigin: b <= a, left: grouped[a] ?? [], right: grouped[b] ?? []))
                }
            }
        } else {
            let interior = points.filter { $0 > 0 && $0 < length }
            let boundaries = [0] + interior + [length]
            for i in 0..<(boundaries.count - 1) {
                let a = boundaries[i], b = boundaries[i + 1]
                fragments.append(DigestFragment(id: i, start: a, end: b, length: b - a, wrapsOrigin: false,
                    left: grouped[a] ?? [], right: grouped[b] ?? []))
            }
        }
        return DigestResult(length: length, topology: topology, enzymes: enzymes, cuts: filtered, fragments: fragments)
    }
}

public enum GelScale {
    public static func position(bp: Int, minimum: Int = 100, maximum: Int = 10000) -> Double {
        guard bp > 0, minimum > 0, maximum > minimum else { return 0 }
        return min(1, max(0, (log(Double(maximum)) - log(Double(bp))) / (log(Double(maximum)) - log(Double(minimum)))))
    }
}
