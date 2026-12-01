import Foundation
import Testing
@testable import SeqDeckCore

/// Independent reference model: annotations own tagged bases, not endpoint formulas.
/// Small arrays deliberately trade speed for a direct restatement of ADR membership.
private struct TaggedMolecule {
    struct Part: Equatable {
        var tags: [Int] // biological order
        var reverse: Bool
        var partial5: Bool
        var partial3: Bool
    }
    enum Item: Equatable {
        case part(Part), site(Int), remote(String, Bool)
    }
    var tags: [Int]
    var letters: [UInt8]
    var items: [Item]
    let circular: Bool
    var ordered: Bool
    var nextTag: Int
    var blocked = false

    init(_ location: FeatureLocation, dna: String, circular: Bool) {
        tags = Array(0..<dna.utf8.count); letters = Array(dna.utf8)
        self.circular = circular; ordered = location.containsOrder; nextTag = letters.count
        items = Self.read(location, tags: tags)
    }

    static func read(_ location: FeatureLocation, tags: [Int], reverse: Bool = false) -> [Item] {
        switch location {
        case let .span(s, e, l, u):
            let bases = Array(tags[s..<e])
            return [.part(Part(tags: reverse ? bases.reversed() : bases, reverse: reverse,
                               partial5: reverse ? u : l, partial3: reverse ? l : u))]
        case let .between(_, r): return [.site(r)]
        case .unresolved(let text): return [.remote(text, reverse)]
        case .join(let parts), .order(let parts):
            return (reverse ? Array(parts.reversed()) : parts).flatMap { read($0, tags: tags, reverse: reverse) }
        case .complement(let inner): return read(inner, tags: tags, reverse: !reverse)
        }
    }

    var hasLocal: Bool { items.contains { if case .remote = $0 { return false }; return true } }
    var dna: String { String(decoding: letters, as: UTF8.self) }

    mutating func apply(_ edit: DNAPrimitive, extend: Bool = false) {
        guard !blocked else { return }
        let n = tags.count
        let positions = Dictionary(uniqueKeysWithValues: tags.enumerated().map { ($1, $0) })
        switch edit {
        case let .rotate(k):
            // Origin artefacts are one uninterrupted biological piece once the old
            // origin is internal. All other junctions remain explicit.
            if !ordered {
                var merged = [Item]()
                for item in items {
                    if case .part(let b) = item, case .part(let a)? = merged.last,
                       a.reverse == b.reverse, !a.partial3, !b.partial5,
                       positions[a.tags.last!] == (a.reverse ? 0 : n - 1),
                       positions[b.tags.first!] == (b.reverse ? n - 1 : 0) {
                        merged[merged.count - 1] = .part(Part(tags: a.tags + b.tags, reverse: a.reverse,
                                                                          partial5: a.partial5, partial3: b.partial3))
                    } else { merged.append(item) }
                }
                items = merged
            }
            tags = Array(tags[k...] + tags[..<k]); letters = Array(letters[k...] + letters[..<k])
            let newPositions = Dictionary(uniqueKeysWithValues: tags.enumerated().map { ($1, $0) })
            var split = [Item]()
            for item in items {
                switch item {
                case .part(let part):
                    var groups = [[Int]]()
                    for tag in part.tags {
                        if let last = groups.last?.last, newPositions[tag]! - newPositions[last]! == (part.reverse ? -1 : 1) {
                            groups[groups.count - 1].append(tag)
                        } else { groups.append([tag]) }
                    }
                    if ordered && groups.count > 1 { blocked = true; return }
                    for (i, group) in groups.enumerated() {
                        split.append(.part(Part(tags: group, reverse: part.reverse,
                                                partial5: i == 0 && part.partial5,
                                                partial3: i == groups.count - 1 && part.partial3)))
                    }
                case .site(let j): split.append(.site((j - k + n) % n))
                default: split.append(item)
                }
            }
            items = split
        case .reverseComplement:
            tags.reverse(); letters = letters.reversed().map { byte in
                let a = Array("ACGTRYSWKMBDHVN".utf8), b = Array("TGCAYRSWMKVHDBN".utf8)
                return b[a.firstIndex(of: byte)!]
            }
            items = items.map {
                switch $0 {
                case .part(var part): part.reverse.toggle(); return .part(part)
                case .site(let j): return .site(j == 0 ? 0 : n - j)
                case .remote: return $0
                }
            }
        case let .replace(a, b, text):
            let newLetters = Array(text.utf8)
            if b - a == newLetters.count {
                letters.replaceSubrange(a..<b, with: newLetters)
                return // substitutions retain every tag and every annotation
            }
            let removed = Set(tags[a..<b])
            let fresh = Array(nextTag..<(nextTag + newLetters.count)); nextTag += fresh.count
            var absorbs = Set<Int>()
            if a == b {
                var junction = false
                for (i, item) in items.enumerated() {
                    if case .part(let p) = item, a > 0, a < n,
                       p.tags.contains(tags[a - 1]), p.tags.contains(tags[a]) { absorbs.insert(i) }
                }
                if !ordered && items.count > 1 {
                    for i in 0..<(items.count - 1) {
                        guard case .part(let p) = items[i], case .part(let q) = items[i + 1],
                              p.reverse == q.reverse, !p.partial3, !q.partial5 else { continue }
                        let x = positions[p.tags.last!]!, y = positions[q.tags.first!]!
                        let adjacent = p.reverse ? x - 1 == y : x + 1 == y
                        let origin = circular && (p.reverse ? x == 0 && y == n - 1 : x == n - 1 && y == 0)
                        let bond = max(x, y)
                        guard (adjacent && a == bond) || (origin && (a == 0 || a == n)) else { continue }
                        junction = true
                        // The linear left flank owns inserted bases, regardless of strand.
                        if p.tags.contains(where: { positions[$0] == a - 1 }) { absorbs.insert(i) }
                        else if q.tags.contains(where: { positions[$0] == a - 1 }) { absorbs.insert(i + 1) }
                        else if p.tags.contains(where: { positions[$0] == a }) { absorbs.insert(i) }
                        else { absorbs.insert(i + 1) }
                    }
                }
                if extend && !junction {
                    let ending = items.indices.first { i in
                        if case .part(let p) = items[i] { return p.tags.map { positions[$0]! }.max() == a - 1 }; return false
                    }
                    let starting = items.indices.first { i in
                        if case .part(let p) = items[i] { return p.tags.map { positions[$0]! }.min() == a }; return false
                    }
                    if let i = ending ?? starting { absorbs.insert(i) }
                }
            }
            let oldItems = items
            tags.replaceSubrange(a..<b, with: fresh); letters.replaceSubrange(a..<b, with: newLetters)
            let newPositions = Dictionary(uniqueKeysWithValues: tags.enumerated().map { ($1, $0) })
            var results = [Item?]()
            for (i, item) in oldItems.enumerated() {
                switch item {
                case .part(var p):
                    let old = p.tags
                    let kept = old.filter { !removed.contains($0) }
                    let absorbing = !kept.isEmpty && !removed.isEmpty && removed.isSubset(of: Set(old))
                    var members = kept
                    if absorbing || absorbs.contains(i) { members += fresh }
                    guard !members.isEmpty else { results.append(nil); continue }
                    p.tags = members.sorted { p.reverse ? newPositions[$0]! > newPositions[$1]! : newPositions[$0]! < newPositions[$1]! }
                    if !absorbing || fresh.isEmpty {
                        // Existing markers on trimmed junction ends are kept (ADR 0002 partial markers).
                        if removed.contains(old.first!) { p.partial5 = p.partial5 || i == 0 }
                        if removed.contains(old.last!) { p.partial3 = p.partial3 || i == oldItems.count - 1 }
                    }
                    results.append(.part(p))
                case .site(let j):
                    var bond: Int?
                    if j == 0 && circular { bond = a == n && a == b ? n : tags.count }
                    else if a == b { bond = j <= a ? j : j + fresh.count }
                    else if a < j && j < b { bond = nil }
                    else if j == a { bond = a }
                    else if j == b { bond = a + fresh.count }
                    else { bond = j < a ? j : j + fresh.count - removed.count }
                    if let bond, bond > 0 && bond < tags.count { results.append(.site(bond)) }
                    else if bond != nil && circular { results.append(.site(0)) }
                    else { results.append(nil) }
                case .remote: results.append(item)
                }
            }
            if results.first == nil || results.first! == nil,
               let first = results.firstIndex(where: { $0 != nil }), case .part(var p)? = results[first] {
                p.partial5 = true; results[first] = .part(p)
            }
            if results.last == nil || results.last! == nil,
               let last = results.lastIndex(where: { $0 != nil }), case .part(var p)? = results[last] {
                p.partial3 = true; results[last] = .part(p)
            }
            items = results.compactMap { $0 }
            if !hasLocal { items = [] }
            if items.count <= 1 { ordered = false }
        }
    }
}

struct FeatureTransformOracleTests {
    private struct RNG {
        var value: UInt64
        mutating func int(_ n: Int) -> Int {
            value = value &* 6364136223846793005 &+ 1442695040888963407
            return Int(value >> 32) % n
        }
    }

    private func location(_ rng: inout RNG, n: Int, shape: Int, circular: Bool) -> FeatureLocation {
        func span(_ rng: inout RNG) -> FeatureLocation {
            let start = rng.int(n), end = start + 1 + rng.int(n - start)
            let x = FeatureLocation.span(start: start, end: end, partialStart: rng.int(4) == 0, partialEnd: rng.int(4) == 0)
            return rng.int(2) == 0 ? x : .complement(x)
        }
        switch shape % 7 {
        case 0: return span(&rng)
        case 1: return .join([span(&rng), span(&rng), span(&rng)])
        case 2: return .order([span(&rng), span(&rng)])
        case 3:
            if circular && n > 2 {
                let tail = 1 + rng.int(n - 1), head = 1 + rng.int(tail)
                let join = FeatureLocation.join([.span(start: tail, end: n, partialStart: false, partialEnd: false),
                                                  .span(start: 0, end: head, partialStart: false, partialEnd: false)])
                return rng.int(2) == 0 ? join : .complement(join)
            }
            return .complement(.join([span(&rng), span(&rng)]))
        case 4:
            let bond = circular ? rng.int(n) : (n > 1 ? 1 + rng.int(n - 1) : 0)
            if bond == 0 && !circular { return span(&rng) }
            return .join([span(&rng), .between(left: bond == 0 ? n - 1 : bond - 1, right: bond),
                           .unresolved("J00194.1:100..202")])
        case 5: return .complement(.join([span(&rng), .join([span(&rng), span(&rng)])]))
        default: return .complement(.order([span(&rng), .unresolved("AB_123.2:4..9"), span(&rng)]))
        }
    }

    @Test func seededScriptsAgreeWithTaggedBaseOracle() throws {
        // 560 molecules, each 1–12 steps, both topologies, 7 expression families.
        for seed in 1...560 {
            var rng = RNG(value: UInt64(seed))
            let n = 1 + rng.int(64), circular = seed % 2 == 0
            let initial = location(&rng, n: n, shape: seed, circular: circular)
            let dna = FeatureTransformTests.dna(n, seed: UInt64(seed))
            let record = try FeatureTransformTests.content(dna, circular ? .circular : .linear, [("misc_feature", initial.insdcText, [])])
            var oracle = TaggedMolecule(initial, dna: dna, circular: circular)
            var current = record
            var script = EditScript()
            var extensions = Set<FeatureExtension>()
            for index in 0..<(1 + rng.int(12)) {
                let length = current.bases.utf8.count
                let op: EditScript
                switch rng.int(circular ? 7 : 5) {
                case 0: op = EditScript([.reverseComplement])
                case 1:
                    let a = rng.int(length), size = 1 + rng.int(length - a)
                    op = EditScript([.replace(start: a, end: a + size, bases: FeatureTransformTests.dna(size))])
                case 2:
                    let bond = rng.int(length + 1)
                    op = EditScript([.replace(start: bond, end: bond, bases: "A")])
                case 5 where length > 1: op = EditScript([.rotate(origin: 1 + rng.int(length - 1))])
                case 6 where length > 1:
                    let a = 1 + rng.int(length - 1), size = length - a + 1 + rng.int(a)
                    let region = SequenceRegion(start: a, count: size, length: length, circular: true)!
                    op = try .replacement(of: region, with: "GC", topology: .circular)
                default:
                    let a = rng.int(length), b = a + 1 + rng.int(length - a)
                    let text = a == 0 && b == length ? "T" : String(repeating: "G", count: rng.int(4))
                    op = EditScript([.replace(start: a, end: b, bases: text)])
                }
                let steps = op.steps
                let next = EditScript(steps)
                let extend = steps.count == 1 && rng.int(2) == 0
                let localOptions = EditOptions(extensions: extend ? [FeatureExtension(step: 0, featureID: record.features[0].id)] : [])
                if extend { extensions.insert(FeatureExtension(step: script.steps.count, featureID: record.features[0].id)) }
                let context = "seed \(seed), first failing prefix \(index + 1), initial \(initial.insdcText), script \(script.steps + steps)"
                for step in steps { oracle.apply(step, extend: extend) }
                let plan = try FeatureTransform.plan(record: current, edits: next, options: localOptions)
                script.append(next)
                if oracle.blocked {
                    #expect(plan.blocked.first?.blockReason == .orderNeedsJoin, "\(context)")
                    break
                }
                #expect(plan.bases == oracle.dna, "\(context)")
                if oracle.items.isEmpty {
                    #expect(plan.outcomes.allSatisfy { $0.after == nil }, "\(context)")
                } else {
                    let feature = try #require(plan.outcomes.first?.after, "\(context)")
                    #expect(TaggedMolecule.read(feature.location, tags: oracle.tags) == oracle.items, "\(context)")
                    try feature.location.validate(length: oracle.tags.count)
                    #expect(try LocationParser.parse(feature.location.insdcText, length: oracle.tags.count) == feature.location, "\(context)")
                    #expect(!feature.location.containsOrder || !feature.rawLocation.contains("join("), "\(context)")
                    if feature.location == current.features[0].location { #expect(feature.rawLocation == current.features[0].rawLocation) }
                }
                current = try plan.apply()
                let composed = try FeatureTransform.plan(record: record, edits: script, options: EditOptions(extensions: extensions))
                #expect(try script.apply(to: dna, topology: record.topology) == current.bases, "\(context)")
                #expect(composed.outcomes.compactMap { $0.after?.location } == current.features.map(\.location), "\(context)")
            }
        }
    }
}
