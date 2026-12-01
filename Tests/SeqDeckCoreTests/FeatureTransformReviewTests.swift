import Foundation
import Testing
@testable import SeqDeckCore

/// A second, independent reference model for ADR 0002 (separate from the tagged-molecule
/// oracle). A feature is its biological traversal of elements; pieces own tagged bases and
/// keep 5′/3′ partial flags, so strand handling never goes through coordinate formulas.
/// Membership is restated per base:
/// - surviving bases stay in their piece, and a substitution keeps every tag;
/// - new bases join a piece only when inserted strictly inside it, at a contiguous `join`
///   junction, by absorption (the whole replaced region lies inside a piece that keeps a
///   base), or by an explicit Extend;
/// - a site follows its left flanking base, else its right one;
/// - a lost or exposed outer end becomes partial, and existing markers are kept;
/// - rotation splits a piece wherever its bases stop being adjacent and merges origin
///   junctions (N3) that were not moved to the origin earlier in the same operation;
/// - reverse complement keeps traversal, 5′/3′ flags and remote strands.
private struct BaseModel {
    struct Piece: Equatable {
        var tags: [Int] // biological order
        var reverse: Bool
        var five: Bool
        var three: Bool
    }
    enum Element: Equatable {
        case piece(Piece)
        case site(left: Int, right: Int) // flanking base tags
        case remote(String, reverse: Bool)
    }
    enum State: Equatable { case alive, removed, blocked }

    var tags: [Int]
    var letters: [UInt8]
    let circular: Bool
    var elements: [Element]
    let ordered: Bool
    var state = State.alive
    /// False once this operation put an authored junction (or one made by deleting an
    /// intron) at the origin; N3 then leaves the feature's origin junctions alone.
    var originMergeable = true
    var nextTag: Int

    init(_ location: FeatureLocation, dna: String, circular: Bool) {
        letters = Array(dna.utf8); tags = Array(letters.indices); nextTag = letters.count
        self.circular = circular
        ordered = location.containsOrder
        elements = Self.read(location, tags: tags)
    }

    static func read(_ location: FeatureLocation, tags: [Int], reverse: Bool = false) -> [Element] {
        switch location {
        case let .span(s, e, l, u):
            let bases = Array(tags[s..<e])
            return [.piece(Piece(tags: reverse ? bases.reversed() : bases, reverse: reverse, five: reverse ? u : l, three: reverse ? l : u))]
        case let .between(l, r): return [.site(left: tags[l], right: tags[r])]
        case .unresolved(let text): return [.remote(text, reverse: reverse)]
        case .join(let parts), .order(let parts): return parts.flatMap { read($0, tags: tags, reverse: reverse) }
        case .complement(let inner): return read(inner, tags: tags, reverse: !reverse).reversed()
        }
    }

    var dna: String { String(decoding: letters, as: UTF8.self) }

    static func positions(_ tags: [Int]) -> [Int: Int] { Dictionary(uniqueKeysWithValues: tags.enumerated().map { ($1, $0) }) }

    /// The bond of a contiguous `join` junction between consecutive traversal pieces; `n`
    /// stands for the circular origin.
    func junction(_ u: Piece, _ v: Piece, _ pos: [Int: Int], _ n: Int) -> Int? {
        guard !ordered, u.reverse == v.reverse, !u.three, !v.five else { return nil }
        let x = pos[u.tags.last!]!, y = pos[v.tags.first!]!
        if !u.reverse {
            if y == x + 1 { return y }
            if circular && x == n - 1 && y == 0 { return n }
        } else {
            if y == x - 1 { return x }
            if circular && x == 0 && y == n - 1 { return n }
        }
        return nil
    }

    func junctionBonds(_ pos: [Int: Int], _ n: Int) -> [(index: Int, bond: Int)] {
        elements.indices.dropLast().compactMap { i in
            guard case .piece(let u) = elements[i], case .piece(let v) = elements[i + 1], let bond = junction(u, v, pos, n) else { return nil }
            return (i, bond)
        }
    }

    /// Pieces (by element index) that would take bases inserted at `bond`, and the piece an
    /// explicit Extend would grow when none does.
    func insertionTargets(_ a: Int) -> (junction: Set<Int>, interior: Set<Int>, extendable: Int?) {
        let n = tags.count, pos = Self.positions(tags)
        func low(_ p: Piece) -> Int { p.tags.map { pos[$0]! }.min()! }
        func high(_ p: Piece) -> Int { p.tags.map { pos[$0]! }.max()! }
        func piece(_ i: Int) -> Piece? { if case .piece(let p) = elements[i] { return p }; return nil }
        var junction = Set<Int>(), interior = Set<Int>()
        for (i, bond) in junctionBonds(pos, n) where bond == a || (bond == n && a == 0) {
            let u = piece(i)!, v = piece(i + 1)!
            // The piece ending at the bond in linear coordinates, else the one starting there.
            if a > 0 && high(u) == a - 1 { junction.insert(i) } else if a > 0 && high(v) == a - 1 { junction.insert(i + 1) }
            else if a < n && low(u) == a { junction.insert(i) } else { junction.insert(i + 1) }
        }
        for i in elements.indices { if let p = piece(i), low(p) < a, high(p) >= a { interior.insert(i) } }
        var extendable: Int?
        if junction.isEmpty {
            extendable = elements.indices.first { i in piece(i).map { a > 0 && high($0) == a - 1 } ?? false }
                ?? elements.indices.first { i in piece(i).map { a < n && low($0) == a } ?? false }
        }
        return (junction, interior, extendable)
    }

    func hasOriginJunction() -> Bool {
        circular && junctionBonds(Self.positions(tags), tags.count).contains { $0.bond == tags.count }
    }

    mutating func apply(_ primitive: DNAPrimitive, extend: Bool) {
        guard state == .alive else { // the DNA still changes
            switch primitive {
            case let .replace(a, b, text):
                letters.replaceSubrange(a..<b, with: Array(text.utf8))
                tags.replaceSubrange(a..<b, with: nextTag..<(nextTag + text.utf8.count)); nextTag += text.utf8.count
            case let .rotate(k): tags = Array(tags[k...] + tags[..<k]); letters = Array(letters[k...] + letters[..<k])
            case .reverseComplement: let elements = self.elements; reverseComplement(); self.elements = elements
            }
            return
        }
        switch primitive {
        case let .replace(a, b, text): replace(a, b, Array(text.utf8), extend: extend)
        case let .rotate(k): rotate(k)
        case .reverseComplement: reverseComplement()
        }
    }

    mutating func replace(_ a: Int, _ b: Int, _ text: [UInt8], extend: Bool) {
        let n = tags.count, k = b - a, m = text.count
        letters.replaceSubrange(a..<b, with: text)
        if k == m { return } // substitution: every tag stays where it is
        let hadOriginJunction = hasOriginJunction()
        var takers = Set<Int>()
        if k == 0 {
            let targets = insertionTargets(a)
            takers = targets.junction.union(targets.interior)
            if extend, let leaf = targets.extendable { takers.insert(leaf) }
        }
        let pos = Self.positions(tags)
        let deleted = Set(tags[a..<b]), fresh = Array(nextTag..<(nextTag + m))
        nextTag += m
        if k > 0 {
            for (i, element) in elements.enumerated() {
                if case .piece(let p) = element, deleted.isSubset(of: p.tags), p.tags.count > k { takers.insert(i) }
            }
        }
        var newTags = tags
        newTags.replaceSubrange(a..<b, with: fresh)
        let newPos = Self.positions(newTags), n2 = newTags.count
        var next = [Element?](), lost5 = [Bool](), lost3 = [Bool]()
        for (i, element) in elements.enumerated() {
            var five = false, three = false
            switch element {
            case .piece(let p):
                let survivors = p.tags.filter { !deleted.contains($0) }
                guard !survivors.isEmpty else { next.append(nil); break }
                var members = (survivors + (takers.contains(i) ? fresh : [])).sorted { newPos[$0]! < newPos[$1]! }
                precondition(zip(members, members.dropFirst()).allSatisfy { newPos[$1]! == newPos[$0]! + 1 }, "oracle piece not contiguous")
                if p.reverse { members.reverse() }
                five = deleted.contains(p.tags.first!) && !fresh.contains(members.first!)
                three = deleted.contains(p.tags.last!) && !fresh.contains(members.last!)
                next.append(.piece(Piece(tags: members, reverse: p.reverse, five: p.five, three: p.three)))
            case let .site(l, r):
                var bond: Int?
                if let x = newPos[l] { bond = x + 1 } else if let y = newPos[r] { bond = y }
                else if pos[l] == n - 1 && pos[r] == 0 && a == 0 && b == n { bond = n2 } // bond a ≡ bond b ≡ origin
                if let j = bond, j > 0, j < n2 { next.append(.site(left: newTags[j - 1], right: newTags[j])) }
                else if bond != nil && circular { next.append(.site(left: newTags[n2 - 1], right: newTags[0])) }
                else { next.append(nil) }
            case .remote:
                next.append(element)
            }
            lost5.append(five); lost3.append(three)
        }
        tags = newTags
        let kept = next.indices.filter { index in
            if case .remote? = next[index] { return true }
            return next[index] != nil
        }
        guard kept.contains(where: { if case .remote? = next[$0] { return false }; return true }) else { state = .removed; return }
        let firstRemoved = next.first! == nil, lastRemoved = next.last! == nil
        for i in kept {
            guard case .piece(var p)? = next[i] else { continue }
            let first = i == kept.first, last = i == kept.last
            p.five = p.five || (first && (lost5[i] || firstRemoved))
            p.three = p.three || (last && (lost3[i] || lastRemoved))
            next[i] = .piece(p)
        }
        elements = kept.map { next[$0]! }
        if !hadOriginJunction && hasOriginJunction() { originMergeable = false }
    }

    mutating func rotate(_ k: Int) {
        let n = tags.count, pos = Self.positions(tags)
        let authoredAtK = junctionBonds(pos, n).contains { $0.bond == k }
        var merged = [Element]()
        for element in elements {
            if originMergeable, case .piece(let v) = element, case .piece(let u)? = merged.last, junction(u, v, pos, n) == n {
                merged[merged.count - 1] = .piece(Piece(tags: u.tags + v.tags, reverse: u.reverse, five: u.five, three: v.three))
            } else { merged.append(element) }
        }
        let newTags = Array(tags[k...] + tags[..<k]), newPos = Self.positions(newTags)
        defer { tags = newTags; letters = Array(letters[k...] + letters[..<k]) }
        var split = [Element]()
        for element in merged {
            guard case .piece(let p) = element else { split.append(element); continue } // sites keep their cyclic flanks
            var runs = [[Int]]()
            for tag in p.tags {
                if let last = runs.last?.last, newPos[tag]! - newPos[last]! == (p.reverse ? -1 : 1) { runs[runs.count - 1].append(tag) }
                else { runs.append([tag]) }
            }
            if ordered && runs.count > 1 { state = .blocked; return }
            for (j, run) in runs.enumerated() {
                split.append(.piece(Piece(tags: run, reverse: p.reverse, five: j == 0 && p.five, three: j == runs.count - 1 && p.three)))
            }
        }
        elements = split
        originMergeable = !authoredAtK
    }

    mutating func reverseComplement() {
        let pairs: [UInt8: UInt8] = [65: 84, 84: 65, 67: 71, 71: 67]
        tags.reverse(); letters = letters.reversed().map { pairs[$0]! }
        elements = elements.map { element in
            switch element {
            case .piece(var p): p.reverse.toggle(); return .piece(p)
            case let .site(l, r): return .site(left: r, right: l)
            case .remote: return element
            }
        }
    }
}

struct FeatureTransformReviewTests {
    typealias Fixture = FeatureTransformTests

    private struct RNG {
        var state: UInt64
        mutating func int(_ bound: Int) -> Int {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Int(state % UInt64(max(bound, 1)))
        }
        mutating func chance(_ inverse: Int) -> Bool { int(inverse) == 0 }
        mutating func bases(_ count: Int) -> String { String((0..<count).map { _ in Array("ACGT")[int(4)] }) }
    }

    /// Feature shapes: spans, mixed-strand and nested joins, orders, authored contiguous
    /// junctions, origin artefacts, sites (including the origin site), remote parts and
    /// partial single bases.
    private static func location(_ rng: inout RNG, n: Int, circular: Bool) -> FeatureLocation {
        func span() -> FeatureLocation {
            let s = rng.int(n), e = s + 1 + rng.int(min(n - s, 1 + n / 2))
            return .span(start: s, end: e, partialStart: rng.chance(5), partialEnd: rng.chance(5))
        }
        func stranded(_ x: FeatureLocation) -> FeatureLocation { rng.chance(3) ? .complement(x) : x }
        func site() -> FeatureLocation? {
            if circular && rng.chance(3) { return .between(left: n - 1, right: 0) }
            guard n > 1 else { return nil }
            let j = 1 + rng.int(n - 1)
            return .between(left: j - 1, right: j)
        }
        switch rng.int(12) {
        case 0: return span()
        case 1: return .complement(span())
        case 2: return .join((0..<(2 + rng.int(3))).map { _ in stranded(span()) })
        case 3: return .complement(.join((0..<(2 + rng.int(2))).map { _ in span() }))
        case 4: return .order((0..<(2 + rng.int(2))).map { _ in stranded(span()) })
        case 5:
            guard n > 1 else { return span() }
            let p = 1 + rng.int(n - 1), x = rng.int(p), y = p + 1 + rng.int(n - p)
            let parts: [FeatureLocation] = [.span(start: x, end: p, partialStart: rng.chance(4), partialEnd: false),
                                            .span(start: p, end: y, partialStart: false, partialEnd: rng.chance(4))]
            return rng.chance(2) ? .complement(.join(parts)) : .join(parts + (rng.chance(3) ? [span()] : []))
        case 6:
            guard circular && n > 1 else { return stranded(span()) }
            let tail = 1 + rng.int(n - 1), head = 1 + rng.int(tail)
            let join = FeatureLocation.join([.span(start: tail, end: n, partialStart: rng.chance(4), partialEnd: false),
                                             .span(start: 0, end: head, partialStart: false, partialEnd: rng.chance(4))])
            return rng.chance(2) ? .complement(join) : join
        case 7: return site() ?? span()
        case 8:
            var parts = [span(), site() ?? span(), FeatureLocation.unresolved("J00194.1:100..202")]
            let turn = rng.int(3)
            parts = Array(parts[turn...] + parts[..<turn])
            if rng.chance(2) { parts.swapAt(0, parts.count - 1) }
            return rng.chance(2) ? .complement(.join(parts)) : .join(parts)
        case 9: return .join([stranded(span()), .join([span(), span()])])
        case 10: return .complement(.order([span(), span()]))
        default:
            let s = rng.int(n)
            return stranded(.span(start: s, end: s + 1, partialStart: rng.chance(2), partialEnd: rng.chance(2)))
        }
    }

    /// One random operation (one or two primitives) on a molecule of length `n`.
    private static func operation(_ rng: inout RNG, n: Int, circular: Bool) throws -> EditScript {
        switch rng.int(circular ? 9 : 6) {
        case 0:
            let bond = rng.chance(4) ? (rng.chance(2) ? 0 : n) : rng.int(n + 1)
            return EditScript([.replace(start: bond, end: bond, bases: rng.bases(1 + rng.int(4)))])
        case 1 where n > 1:
            let a = rng.int(n), b = a + 1 + rng.int(min(n - a, n - 1))
            return EditScript([.replace(start: a, end: b, bases: "")])
        case 2:
            let a = rng.int(n), b = a + 1 + rng.int(n - a)
            var m = rng.int(6)
            if m == b - a || (a == 0 && b == n && m == 0) { m += 1 }
            return EditScript([.replace(start: a, end: b, bases: rng.bases(m))])
        case 3:
            let a = rng.int(n), b = a + 1 + rng.int(n - a)
            return EditScript([.replace(start: a, end: b, bases: rng.bases(b - a))])
        case 4: return .reverseComplement
        case 6 where n > 1, 7 where n > 1: return EditScript([.rotate(origin: 1 + rng.int(n - 1))])
        case 8 where n > 1:
            let start = 1 + rng.int(n - 1), count = n - start + 1 + rng.int(start)
            let region = SequenceRegion(start: start, count: count, length: n, circular: true)!
            let text = rng.chance(3) ? rng.bases(count) : rng.bases(count == n ? 1 + rng.int(3) : rng.int(4))
            return try .replacement(of: region, with: text, topology: .circular)
        default:
            let bond = rng.int(n + 1)
            return EditScript([.replace(start: bond, end: bond, bases: "G")])
        }
    }

    private static func check(_ plan: EditPlan, _ model: BaseModel, original: SequenceFeature, _ context: String) throws {
        #expect(plan.bases == model.dna, "DNA \(context)")
        let outcome = plan.outcomes[0]
        switch model.state {
        case .blocked:
            #expect(outcome.status == .blocked && outcome.blockReason == .orderNeedsJoin, "\(context)")
        case .removed:
            #expect(outcome.status == .removed, "\(context)")
        case .alive:
            let after = try #require(outcome.after, "\(context): \(outcome.status) \(String(describing: outcome.blockReason))")
            let n = plan.lengthAfter
            #expect(BaseModel.read(after.location, tags: model.tags) == model.elements, "\(context): got \(after.rawLocation)")
            #expect(after.location.containsOrder == (model.ordered && model.elements.count > 1), "\(context): \(after.rawLocation)")
            try after.location.validate(length: n)
            #expect(try LocationParser.parse(after.location.insdcText, length: n) == after.location, "\(context)")
            #expect(try LocationParser.parse(after.rawLocation, length: n) == after.location, "\(context)")
            if after.location == original.location { #expect(after.rawLocation == original.rawLocation, "\(context)") }
            else { #expect(after.rawLocation == after.location.insdcText, "\(context)") }
        }
    }

    /// One feature through a script on a 100 bp record (canonical spelling checked).
    private static func after(_ location: String, n: Int = 100, topology: Topology = .linear, type: String = "misc_feature",
                              qualifiers: [(String, String)] = [], _ script: EditScript, extend: Bool = false) throws -> FeatureOutcome {
        let record = try Fixture.content(Fixture.dna(n), topology, [(type, location, qualifiers)])
        let extensions: Set<FeatureExtension> = extend ? Set(script.steps.indices.map { FeatureExtension(step: $0, featureID: record.features[0].id) }) : []
        let plan = try FeatureTransform.plan(record: record, edits: script, options: EditOptions(extensions: extensions))
        if let after = plan.outcomes[0].after {
            #expect(try LocationParser.parse(after.rawLocation, length: plan.lengthAfter) == after.location, "\(location) \(script.steps)")
        }
        return plan.outcomes[0]
    }

    @Test func junctionEndMarkersSurviveTrims() throws {
        // Trim rule: only outer ends gain markers, and existing markers are kept.
        let rows: [(String, EditScript, String)] = [
            ("join(10..>20,30..40)", Fixture.delete(19, 20), "join(10..>18,28..38)"),
            ("join(10..20,<30..40)", Fixture.delete(30, 31), "join(10..20,<30..38)"),
            ("complement(join(30..>40,50..60))", Fixture.delete(39, 40), "complement(join(30..>38,48..58))"),
            ("order(7..>13,15..20)", EditScript([.replace(start: 10, end: 14, bases: "C")]), "order(7..>10,12..17)"),
            ("join(10..20,30..40)", Fixture.delete(19, 20), "join(10..18,28..38)"),
            ("join(<10..20,30..>40)", Fixture.delete(10, 11), "join(<10..18,28..>38)")
        ]
        for (location, script, expected) in rows {
            #expect(try Self.after(location, script).after?.rawLocation == expected, "\(location)")
        }
    }

    @Test func originJunctionsMergeOnlyWhenTheyWereArtefacts() throws {
        let n = 40
        let locations = ["join(1..4,5..9)", "complement(join(11..20,21..30))", "join(<5..10,11..>20)", "join(35..40,1..5)",
                         "join(31..35,36..40,1..5)", "10..20", "complement(join(36..40,1..3))", "complement(join(1..4,5..9))"]
        let record = try Fixture.content(Fixture.dna(n), .circular, locations.map { ("misc_feature", $0, []) })
        for k in 1..<n {
            // Set Origin k then n − k in one operation is exact, raw spelling included.
            let plan = try FeatureTransform.plan(record: record, edits: EditScript([.rotate(origin: k), .rotate(origin: n - k)]))
            #expect(plan.isNoOp && plan.outcomes.map(\.after) == record.features.map(Optional.some), "k=\(k)")
        }
        for a in stride(from: 1, to: n, by: 3) {
            for b in stride(from: 2, to: n, by: 5) where (a + b) % n != 0 {
                let composed = try FeatureTransform.plan(record: record, edits: EditScript([.rotate(origin: a), .rotate(origin: b)]))
                let single = try FeatureTransform.plan(record: record, edits: .setOrigin((a + b) % n, length: n, topology: .circular))
                #expect(composed.outcomes.map { $0.after?.location } == single.outcomes.map { $0.after?.location }, "a=\(a) b=\(b)")
            }
        }
        // An intron deleted at the end of the molecule makes an origin junction; within the
        // same operation it is information (ADR "No other merging happens"), not an artefact.
        let spliced = try Fixture.content(Fixture.dna(n), .circular, [("misc_feature", "join(31..35,1..10)", [])])
        let oneOperation = try FeatureTransform.plan(record: spliced, edits: EditScript([.replace(start: 35, end: 40, bases: ""), .rotate(origin: 20)]))
        #expect(oneOperation.outcomes[0].after?.rawLocation == "join(11..15,16..25)")
        let crossing = try Fixture.content(Fixture.dna(n), .circular, [("misc_feature", "join(31..35,6..10)", [])])
        let region = SequenceRegion(start: 35, count: 10, length: n, circular: true)!
        let draft = try EditScript.replacement(of: region, with: "", topology: .circular) + EditScript([.rotate(origin: 10)])
        #expect(try FeatureTransform.plan(record: crossing, edits: draft).outcomes[0].after?.rawLocation == "join(16..20,21..25)")
        // Stored, the junction is an origin artefact for the next operation (N3).
        let stored = try FeatureTransform.plan(record: spliced, edits: EditScript([.replace(start: 35, end: 40, bases: "")])).apply()
        #expect(stored.features[0].rawLocation == "join(31..35,1..10)")
        let next = try FeatureTransform.plan(record: stored, edits: EditScript([.rotate(origin: 20)]))
        #expect(next.outcomes[0].after?.rawLocation == "11..25" && next.outcomes[0].effects.contains(.mergedAtOrigin))
        // A split made inside the operation stays an artefact: it absorbs an insertion at the
        // origin and merges back: 10..20 → join(35..40,1..5) → join(37..42,1..7) → 10..22.
        let split = try FeatureTransform.plan(record: record, edits: EditScript([.rotate(origin: 15), .replace(start: 0, end: 0, bases: "GG"), .rotate(origin: 27)]))
        #expect(split.outcomes[5].after?.rawLocation == "10..22" && split.outcomes[5].effects.contains(.mergedAtOrigin))
    }

    @Test func boundaryInsertionsOnBothStrandsAndCodonStart() throws {
        for frame in 1...3 {
            for m in 1...5 {
                let insertion = { (bond: Int) in EditScript([.replace(start: bond, end: bond, bases: String(repeating: "C", count: m))]) }
                let shifted = ((frame - 1 + m) % 3) + 1
                // (location, bond, Extend result, Extend /codon_start, default result)
                let rows: [(String, Int, String, Int, String?)] = [
                    ("31..60", 30, "31..\(60 + m)", shifted, "\(31 + m)..\(60 + m)"),            // forward 5′
                    ("31..60", 60, "31..\(60 + m)", frame, nil),                                  // forward 3′
                    ("complement(31..60)", 60, "complement(31..\(60 + m))", shifted, nil),        // reverse 5′ (upper coordinate)
                    ("complement(31..60)", 30, "complement(31..\(60 + m))", frame, "complement(\(31 + m)..\(60 + m))") // reverse 3′
                ]
                for (location, bond, extended, codonStart, plain) in rows {
                    let qualifiers = [("codon_start", String(frame))]
                    let base = try Self.after(location, type: "CDS", qualifiers: qualifiers, insertion(bond))
                    #expect(base.after?.rawLocation == (plain ?? location) && base.after?.values("codon_start") == [String(frame)], "\(location) @\(bond)")
                    let grown = try Self.after(location, type: "CDS", qualifiers: qualifiers, insertion(bond), extend: true)
                    #expect(grown.after?.rawLocation == extended && grown.effects.contains(.extended), "\(location) @\(bond) extend")
                    #expect(grown.after?.values("codon_start") == [String(codonStart)], "\(location) @\(bond) frame \(frame) +\(m)")
                    // The adjusted frame keeps every old codon in register.
                    let record = try Fixture.content(Fixture.dna(100), .linear, [("CDS", location, qualifiers)])
                    let old = try #require(Translation.evaluate(record.features[0], bases: record.bases))
                    let grownFeature = try #require(grown.after)
                    let new = try #require(Translation.evaluate(grownFeature, bases: try insertion(bond).apply(to: record.bases, topology: .linear)))
                    let lengths = try insertion(bond).lengths(from: 100, topology: .linear)
                    let mapped = old.codons.map { codon in
                        TranslatedCodon(positions: codon.positions.map { insertion(bond).position(ofOldBase: $0, lengths: lengths)! }, aminoAcid: codon.aminoAcid)
                    }
                    #expect(Set(mapped.map(\.positions)).isSubset(of: Set(new.codons.map(\.positions))), "\(location) @\(bond) frame \(frame) +\(m)")
                }
            }
        }
        // A reverse-strand contiguous junction gives the bases to the segment ending at the
        // bond in linear coordinates; no Extend is offered and the frame stays.
        let junction = try Self.after("complement(join(21..30,31..40))", type: "CDS", qualifiers: [("codon_start", "2")], Fixture.insert(4, at: 30), extend: true)
        #expect(junction.after?.rawLocation == "complement(join(21..34,35..44))" && !junction.effects.contains(.extended))
        #expect(junction.after?.values("codon_start") == ["2"] && junction.cds?.frameShift == 1)
    }

    @Test func fivePrimeTrimsAcrossTheOriginKeepCodons() throws {
        let n = 60
        for frame in 1...3 {
            let record = try Fixture.content(Fixture.dna(n, seed: UInt64(frame)), .circular, [
                ("CDS", "1..30", [("codon_start", String(frame))]),
                ("CDS", "complement(31..60)", [("codon_start", String(frame))]),
                ("CDS", "complement(join(51..60,1..12))", [("codon_start", String(frame))])
            ])
            // Delete 56..5 across the origin: Rotate(55) then Replace(0, 10, "").
            let script = try EditScript.replacement(of: SequenceRegion(start: 55, count: 10, length: n, circular: true)!, with: "", topology: .circular)
            let plan = try FeatureTransform.plan(record: record, edits: script)
            let expected = ((frame - 1 - 5) % 3 + 3) % 3 + 1
            #expect(plan.outcomes.map { $0.after?.rawLocation } == ["<1..25", "complement(26..>50)", "complement(join(46..50,1..7))"])
            #expect(plan.outcomes.map { $0.after?.values("codon_start") } == [[String(expected)], [String(expected)], [String(frame)]])
            #expect(plan.outcomes[2].cds?.frameShift == -1 && plan.origin == OriginChange(oldBase: 5, sideEffect: true))
            let lengths = try script.lengths(from: n, topology: .circular)
            for index in 0..<2 {
                let old = try #require(Translation.evaluate(record.features[index], bases: record.bases))
                let trimmed = try #require(plan.outcomes[index].after)
                let new = try #require(Translation.evaluate(trimmed, bases: plan.bases))
                let survivors = old.codons.compactMap { codon -> TranslatedCodon? in
                    let positions = codon.positions.compactMap { script.position(ofOldBase: $0, lengths: lengths) }
                    return positions.count == 3 ? TranslatedCodon(positions: positions, aminoAcid: codon.aminoAcid) : nil
                }
                #expect(new.codons == survivors, "frame \(frame), feature \(index)")
            }
        }
    }

    @Test func coordinateQualifiersFollowBasesExactlyOrBlock() throws {
        let n = 100
        let record = try Fixture.content(Fixture.dna(n), .circular, [
            ("tRNA", "20..80", [("anticodon", "(pos:40..42,aa:Phe,seq:gaa)")]),
            ("CDS", "complement(1..60)", [("transl_except", "(pos:complement(10..12),aa:Sec)")]),
            ("repeat_region", "join(91..100,1..10)", [("rpt_unit_range", "join(99..100,1..2)")]),
            ("misc_feature", "30..50", [("tag_peptide", "30..35")])
        ])
        let keys = ["anticodon", "transl_except", "rpt_unit_range", "tag_peptide"]
        func qualifierLocation(_ feature: SequenceFeature, _ key: String, length: Int) throws -> FeatureLocation {
            var value = try #require(feature.values(key).first)
            if value.hasPrefix("(pos:") {
                var depth = 0
                value = String(value.dropFirst(5).prefix { c in
                    if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
                    return depth >= 0 && !(c == "," && depth == 0)
                })
            }
            return try LocationParser.parse(value, length: length)
        }
        let scripts: [EditScript] = [Fixture.insert(3, at: 85), .reverseComplement, EditScript([.rotate(origin: 41)]), EditScript([.rotate(origin: 99)]),
                                     EditScript([.rotate(origin: 11)]), Fixture.delete(85, 88), .reverseComplement + EditScript([.rotate(origin: 50)])]
        for script in scripts {
            let plan = try FeatureTransform.plan(record: record, edits: script)
            #expect(plan.canCommit, "\(script.steps)")
            let lengths = try script.lengths(from: n, topology: .circular)
            for (feature, outcome) in zip(record.features, plan.outcomes) {
                let after = try #require(outcome.after)
                let key = keys[feature.ordinal]
                let old = try qualifierLocation(feature, key, length: n), new = try qualifierLocation(after, key, length: plan.lengthAfter)
                // Same bases in the same order and strand, wherever they now are.
                #expect(FeatureTransform.positions(new) == FeatureTransform.positions(old).map { script.position(ofOldBase: $0, lengths: lengths)! }, "\(key) \(script.steps)")
                let flips = script.steps.filter { $0 == .reverseComplement }.count % 2 == 1
                func strands(_ location: FeatureLocation) -> [Strand] { location.segments.flatMap { Array(repeating: $0.strand, count: $0.range.count) } }
                #expect(strands(new) == strands(old).map { flips ? ($0 == .forward ? .reverse : .forward) : $0 }, "\(key) \(script.steps)")
                if after.values(key) == feature.values(key) { #expect(after.qualifiers.first == feature.qualifiers.first) }
            }
        }
        let rpt = try FeatureTransform.plan(record: record, edits: EditScript([.rotate(origin: 99)]))
        #expect(rpt.outcomes[2].after?.values("rpt_unit_range") == ["join(100,1..3)"] && rpt.outcomes[2].after?.rawLocation == "join(92..100,1..11)")
        // Gaining or losing bases blocks, including through a contiguous origin junction.
        let blocked: [(EditScript, Int, FeatureBlockReason)] = [
            (Fixture.delete(41, 41), 0, .coordinateQualifierChangesBases),
            (Fixture.insert(1, at: 32), 3, .coordinateQualifierChangesBases),
            (Fixture.insert(1, at: 0), 2, .coordinateQualifierChangesBases),
            (Fixture.insert(1, at: 100), 2, .coordinateQualifierChangesBases),
            (EditScript([.replace(start: 10, end: 11, bases: "N")]), 1, .translationExceptionChanged)
        ]
        for (script, index, reason) in blocked {
            #expect(try FeatureTransform.plan(record: record, edits: script).outcomes[index].blockReason == reason, "\(script.steps)")
        }
        // Boundary insertions leave a qualifier's bases alone.
        for bond in [29, 35] { #expect(try FeatureTransform.plan(record: record, edits: Fixture.insert(2, at: bond)).outcomes[3].status == .changed) }
    }

    @Test func translationExceptionFeaturesBlockExactlyWhenBasesOrExtentsChange() throws {
        for key in ["transl_except", "exception", "ribosomal_slippage"] {
            let base = try Fixture.content(Fixture.dna(100), .circular, [("CDS", "21..60", [])])
            let value = key == "transl_except" ? "(pos:30..32,aa:Sec)" : (key == "exception" ? "RNA editing" : nil)
            let flag = FeatureQualifier(key: key, value: value, raw: value.map { "/\(key)=\($0)" } ?? "/\(key)")
            let record = FeatureTransform.content(base, bases: base.bases, topology: .circular, features: [base.features[0].replacing(qualifiers: [flag])])
            let bases = Array(record.bases.utf8)
            let same = String(UnicodeScalar(bases[40])), other = bases[40] == UInt8(ascii: "A") ? "C" : "A"
            let rows: [(EditScript, Bool, Bool)] = [ // (script, Extend, commits)
                (Fixture.insert(2, at: 5), false, true), (.reverseComplement, false, true), (EditScript([.rotate(origin: 40)]), false, true),
                (Fixture.insert(2, at: 20), false, true), (Fixture.insert(2, at: 60), false, true),
                (Fixture.insert(2, at: 20), true, false), (Fixture.insert(2, at: 60), true, false), (Fixture.insert(2, at: 40), false, false),
                (EditScript([.replace(start: 40, end: 41, bases: same)]), false, true), (EditScript([.replace(start: 40, end: 41, bases: other)]), false, false),
                (EditScript([.replace(start: 70, end: 71, bases: other)]), false, true), (Fixture.delete(21, 22), false, false),
                (Fixture.delete(15, 65), false, true)
            ]
            for (script, extend, commits) in rows {
                let extensions: Set<FeatureExtension> = extend ? [FeatureExtension(step: 0, featureID: record.features[0].id)] : []
                let plan = try FeatureTransform.plan(record: record, edits: script, options: EditOptions(extensions: extensions))
                #expect(plan.canCommit == commits, "\(key) \(script.steps) extend \(extend)")
                if !commits { #expect(plan.outcomes[0].blockReason == .translationExceptionChanged) }
            }
        }
    }

    @Test func pasteCarriesClippedCodonsInRegisterOnBothStrands() throws {
        let n = 90
        for frame in 1...3 {
            let source = try Fixture.content(Fixture.dna(n, seed: UInt64(10 + frame)), .linear, [
                ("CDS", "11..70", [("codon_start", String(frame))]), ("CDS", "complement(11..70)", [("codon_start", String(frame))])
            ])
            let target = try Fixture.content(Fixture.dna(30), .linear, [])
            for (start, count) in [(14, 40), (20, 60), (5, 50), (12, 55)] {
                for reverse in [false, true] {
                    let region = SequenceRegion(start: start, count: count, length: n, circular: false)!
                    let plan = try FeatureTransform.planPaste(from: PasteSource(recordID: "r", versionID: "v", content: source, region: region),
                                                              into: target, at: .insertion(bond: 7),
                                                              options: PasteOptions(reverseComplement: reverse, includeClipped: true))
                    #expect(plan.carried.count == 2 && plan.carried.allSatisfy(\.clipped))
                    func place(_ position: Int) -> Int? {
                        let offset = position - start
                        guard offset >= 0 && offset < count else { return nil }
                        return 7 + (reverse ? count - 1 - offset : offset)
                    }
                    for (feature, carried) in zip(source.features, plan.carried) {
                        let old = try #require(Translation.evaluate(feature, bases: source.bases))
                        let new = try #require(Translation.evaluate(carried.feature, bases: plan.edit.bases))
                        let expected = old.codons.compactMap { codon -> TranslatedCodon? in
                            let positions = codon.positions.compactMap(place)
                            return positions.count == 3 ? TranslatedCodon(positions: positions, aminoAcid: codon.aminoAcid) : nil
                        }
                        #expect(new.codons == expected, "frame \(frame) region \(start)+\(count) reverse \(reverse) \(feature.rawLocation)")
                        // Clipped biological ends are partial; strand follows the paste orientation.
                        let segments = feature.location.segments, cut5 = place(FeatureTransform.positions(feature.location).first!) == nil
                        let cut3 = place(FeatureTransform.positions(feature.location).last!) == nil
                        #expect(carried.feature.location.partialEnds == (cut5, cut3), "\(carried.feature.rawLocation)")
                        #expect(carried.feature.location.segments.map(\.strand) == segments.map { reverse ? ($0.strand == .forward ? .reverse : .forward) : $0.strand })
                    }
                }
            }
        }
        // ADR worked example, reverse-complement paste with the clipped opt-in.
        let contig = try Fixture.content(Fixture.dna(2000, seed: 11), .linear, [("primer_bind", "1290..1320", [])])
        let pVec = try Fixture.content(Fixture.dna(3000, seed: 3), .circular, [])
        let plan = try FeatureTransform.planPaste(from: PasteSource(recordID: "r", versionID: "v", content: contig,
                                                                    region: SequenceRegion(start: 100, count: 1200, length: 2000, circular: false)!),
                                                  into: pVec, at: .replacement(Fixture.region(1001, 1500, 3000)),
                                                  options: PasteOptions(reverseComplement: true, includeClipped: true))
        #expect(plan.carried.map(\.feature.rawLocation) == ["complement(<1001..1011)"])
    }

    @Test func betweenSitesAtEditBoundaries() throws {
        let replace4 = Fixture.replace(41, 50, by: 4)
        let crossing = try EditScript.replacement(of: Fixture.region(96, 5, 100), with: "", topology: .circular)
        let crossingReplace = try EditScript.replacement(of: Fixture.region(96, 5, 100), with: "TTTT", topology: .circular)
        let rows: [(String, Topology, EditScript, String?)] = [
            ("50^51", .linear, replace4, "44^45"), ("40^41", .linear, replace4, "40^41"), ("45^46", .linear, replace4, nil),
            ("100^1", .circular, Fixture.insert(5, at: 0), "105^1"), ("100^1", .circular, Fixture.insert(5, at: 100), "100^101"),
            ("100^1", .circular, Fixture.delete(1, 5), "95^1"), ("100^1", .circular, Fixture.delete(96, 100), "95^1"),
            ("5^6", .circular, Fixture.delete(1, 5), "95^1"), ("5^6", .linear, Fixture.delete(1, 5), nil),
            ("95^96", .circular, Fixture.delete(96, 100), "95^1"), ("95^96", .linear, Fixture.delete(96, 100), nil),
            ("100^1", .circular, crossing, nil), ("100^1", .circular, crossingReplace, nil), ("95^96", .circular, crossing, "90^1"),
            ("5^6", .circular, crossing, "90^1"), ("6^7", .circular, crossing, "1^2"),
            ("100^1", .circular, EditScript([.replace(start: 0, end: 100, bases: "ACG")]), "3^1"),
            ("join(10..20,20^21)", .linear, Fixture.insert(5, at: 20), "join(10..20,20^21)"),
            ("100^1", .circular, .reverseComplement, "100^1"), ("1^2", .circular, .reverseComplement, "99^100"),
            ("100^1", .circular, EditScript([.rotate(origin: 30)]), "70^71"), ("30^31", .circular, EditScript([.rotate(origin: 30)]), "100^1")
        ]
        for (location, topology, script, expected) in rows {
            let outcome = try Self.after(location, topology: topology, script)
            #expect(outcome.after?.rawLocation == expected, "\(location) \(topology) \(script.steps)")
            if expected == nil { #expect(outcome.status == .removed, "\(location) \(script.steps)") }
        }
        let extended = try Self.after("join(10..20,20^21)", Fixture.insert(5, at: 20), extend: true)
        #expect(extended.after?.rawLocation == "join(10..25,20^21)")
    }

    @Test func substitutionsNeverBlockUnplaceableFeatures() throws {
        let substitution = EditScript([.replace(start: 60, end: 62, bases: "NN")])
        let record = try Fixture.content(Fixture.dna(100), .linear, [
            ("misc_feature", "(25.27)..40", []), ("misc_feature", "join(10..20,one-of(30,35))", []),
            ("tRNA", "10..50", [("anticodon", "(pos:one-of(30,31),aa:Leu)")]), ("CDS", "join(10..20,gap(5))", [])
        ])
        let withTranslation = record.features[3].replacing(qualifiers: [AnnotationForms.qualifier("translation", "MKV")])
        let input = FeatureTransform.content(record, bases: record.bases, topology: .linear,
                                             features: Array(record.features.prefix(3)) + [withTranslation])
        let plan = try FeatureTransform.plan(record: input, edits: substitution)
        #expect(plan.outcomes.prefix(3).allSatisfy { $0.status == .unchanged && $0.after == $0.before })
        // Whether its unplaceable bases changed cannot be known, so its /translation blocks.
        #expect(plan.outcomes[3].blockReason == .unresolvedLocation)
        // Edits that move them still block.
        let shift = try FeatureTransform.plan(record: input, edits: Fixture.insert(1, at: 2))
        #expect(shift.outcomes.map(\.blockReason) == [.unresolvedLocation, .unresolvedLocation, .unreadableCoordinateQualifier, .unresolvedLocation])
    }

    @Test func editScriptReplayContractIsDeterministic() throws {
        for seed in 1...150 {
            var rng = RNG(state: UInt64(seed) &* 0xD1B5_4A32_D192_ED03 | 1)
            let circular = seed % 2 == 0, n = 3 + rng.int(30)
            let dna = rng.bases(n)
            let record = try Fixture.content(dna, circular ? .circular : .linear, [("misc_feature", Self.location(&rng, n: n, circular: circular).insdcText, [])])
            var script = EditScript(), length = n
            for _ in 0..<(1 + rng.int(6)) {
                let op = try Self.operation(&rng, n: length, circular: circular)
                script.append(op); length = try op.lengths(from: length, topology: record.topology).last!
            }
            let options = EditOptions(extensions: Set(script.steps.indices.filter { _ in rng.chance(2) }.map { FeatureExtension(step: $0, featureID: record.features[0].id) }))
            let json = try AnnotationCoding.encode(script), optionsJSON = try AnnotationCoding.encode(options)
            #expect(try AnnotationCoding.encode(AnnotationCoding.decode(EditScript.self, json)) == json, "seed \(seed)")
            let decoded = try AnnotationCoding.decode(EditScript.self, json), decodedOptions = try AnnotationCoding.decode(EditOptions.self, optionsJSON)
            #expect(decoded == script && decodedOptions == options)
            let plan = try FeatureTransform.plan(record: record, edits: script, options: options)
            #expect(try FeatureTransform.plan(record: record, edits: decoded, options: decodedOptions) == plan, "seed \(seed)")
            #expect(try decoded.apply(to: record.bases, topology: record.topology) == plan.bases)
            // The recorded options replay to themselves.
            #expect(try FeatureTransform.plan(record: record, edits: decoded, options: plan.options) == plan)
            // Base map against an independent tag replay.
            var tags = Array(0..<n), next = n
            for step in script.steps {
                switch step {
                case let .replace(a, b, bases):
                    let fresh = b - a == bases.utf8.count ? Array(tags[a..<b]) : Array(next..<(next + bases.utf8.count))
                    if b - a != bases.utf8.count { next += bases.utf8.count }
                    tags.replaceSubrange(a..<b, with: fresh)
                case let .rotate(k): tags = Array(tags[k...] + tags[..<k])
                case .reverseComplement: tags.reverse()
                }
            }
            let lengths = try script.lengths(from: n, topology: record.topology)
            for old in 0..<n { #expect(script.position(ofOldBase: old, lengths: lengths) == tags.firstIndex(of: old), "seed \(seed) base \(old)") }
            for (new, tag) in tags.enumerated() { #expect(script.oldBase(atNewPosition: new, lengths: lengths) == (tag < n ? tag : nil)) }
        }
        // Each step is validated against the length the previous step left.
        for bad in [EditScript([.replace(start: 0, end: 2, bases: ""), .replace(start: 7, end: 8, bases: "")]),
                    EditScript([.replace(start: 0, end: 7, bases: ""), .rotate(origin: 1)]),
                    EditScript([.replace(start: 0, end: 0, bases: "AA"), .rotate(origin: 10)])] {
            #expect(throws: (any Error).self) { try bad.apply(to: "ACGTACGT", topology: .circular) }
            #expect(throws: (any Error).self) { try FeatureTransform.plan(record: Fixture.content("ACGTACGT", .circular, []), edits: bad) }
        }
        #expect(try EditScript([.replace(start: 0, end: 0, bases: "AA"), .replace(start: 9, end: 10, bases: "")]).apply(to: "ACGTACGT", topology: .linear) == "AAACGTACG")
    }

    /// ADR algebra on random canonical expressions (fixpoints of N1–N5), within one
    /// operation: RC·RC and Rotate(k)·Rotate(n − k) are exact, and Rotate(a)·Rotate(b) is
    /// Rotate(a + b). The T/R table distributes a complement over its children, and N4
    /// factors it back out only of a join whose children are all complements, so a complement
    /// over an order or over a strandless site returns distributed (same traversal and sites).
    @Test func rotationAndReverseComplementAlgebraOnCanonicalExpressions() throws {
        func distributes(_ location: FeatureLocation, under complement: Bool = false) -> Bool {
            switch location {
            case .between: return complement
            case .order(let parts): return complement || parts.contains { distributes($0, under: complement) }
            case .join(let parts): return parts.contains { distributes($0, under: complement) }
            case .complement(let inner): return distributes(inner, under: true)
            default: return false
            }
        }
        var checked = 0
        for seed in 1...600 {
            var rng = RNG(state: UInt64(seed) &* 0xA24B_AED4_963E_E407 | 1)
            let circular = seed % 4 != 0, n = 2 + rng.int(40)
            let location = Self.location(&rng, n: n, circular: circular)
            let record = try Fixture.content(rng.bases(n), circular ? .circular : .linear, [("misc_feature", location.insdcText, [])])
            guard LocationTransform.normalized(location) == location, !distributes(location) else {
                let twice = try FeatureTransform.plan(record: record, edits: .reverseComplement + .reverseComplement).outcomes[0]
                #expect(twice.after?.location.segments == location.segments && twice.after?.location.betweenSites.count == location.betweenSites.count)
                continue
            }
            checked += 1
            let twice = try FeatureTransform.plan(record: record, edits: .reverseComplement + .reverseComplement)
            #expect(twice.isNoOp && twice.outcomes[0].after == record.features[0], "seed \(seed) \(location.insdcText)")
            let flipped = try FeatureTransform.plan(record: record, edits: .reverseComplement).apply()
            #expect(try FeatureTransform.plan(record: flipped, edits: .reverseComplement).apply().features[0].location == location)
            guard circular else { continue }
            let k = 1 + rng.int(n - 1), a = 1 + rng.int(n - 1), b = 1 + rng.int(n - 1)
            let back = try FeatureTransform.plan(record: record, edits: EditScript([.rotate(origin: k), .rotate(origin: n - k)]))
            if back.canCommit { #expect(back.isNoOp, "seed \(seed) \(location.insdcText) k=\(k): \(back.outcomes[0].after?.rawLocation ?? "-")") }
            let composed = try FeatureTransform.plan(record: record, edits: EditScript([.rotate(origin: a), .rotate(origin: b)]))
            let single = try FeatureTransform.plan(record: record, edits: .setOrigin((a + b) % n, length: n, topology: .circular))
            #expect(composed.outcomes[0].after?.location == single.outcomes[0].after?.location || (!composed.canCommit && !single.canCommit) ||
                    composed.outcomes[0].blockReason == .orderNeedsJoin,
                    "seed \(seed) \(location.insdcText) a=\(a) b=\(b): \(composed.outcomes[0].after?.rawLocation ?? "-") vs \(single.outcomes[0].after?.rawLocation ?? "-")")
        }
        #expect(checked > 300)
    }

    /// Clipped and reverse-complement paste against the base model: the copied bases of each
    /// overlapping source feature, trimmed by the ADR rules, land at the paste bond.
    @Test func clippedPasteAgreesWithBaseModel() throws {
        var clipped = 0, contained = 0
        for seed in 1...300 {
            var rng = RNG(state: UInt64(seed) &* 0x8CB9_2BA7_2F3D_8DD7 | 1)
            let circular = seed % 2 == 0, sn = 4 + rng.int(36)
            let sourceDNA = rng.bases(sn)
            let locations = (0..<4).map { _ in Self.location(&rng, n: sn, circular: circular) }
            let source = try Fixture.content(sourceDNA, circular ? .circular : .linear, locations.map { ("misc_feature", $0.insdcText, []) })
            let start = rng.int(sn), count = circular ? 1 + rng.int(sn) : 1 + rng.int(sn - start)
            let region = SequenceRegion(start: start, count: count, length: sn, circular: circular)!
            let target = try Fixture.content(rng.bases(3 + rng.int(12)), .linear, [])
            let bond = rng.int(target.bases.utf8.count + 1), reverse = rng.chance(2)
            let plan = try FeatureTransform.planPaste(from: PasteSource(recordID: "r", versionID: "v", content: source, region: region),
                                                      into: target, at: .insertion(bond: bond),
                                                      options: PasteOptions(reverseComplement: reverse, includeClipped: true))
            for (feature, location) in zip(source.features, locations) {
                let context = "seed \(seed) \(location.insdcText) n=\(sn) \(circular ? "circular" : "linear") region \(start)+\(count) reverse \(reverse)"
                if plan.notCarried.contains(where: { $0.feature.id == feature.id && $0.reason == .siteOnBoundary }) { continue }
                var model = BaseModel(location, dna: sourceDNA, circular: circular)
                if circular {
                    if start != 0 { model.apply(.rotate(origin: start), extend: false) }
                    if count < sn { model.apply(.replace(start: count, end: sn, bases: ""), extend: false) }
                } else {
                    if start + count < sn { model.apply(.replace(start: start + count, end: sn, bases: ""), extend: false) }
                    if start > 0 { model.apply(.replace(start: 0, end: start, bases: ""), extend: false) }
                }
                if reverse { model.apply(.reverseComplement, extend: false) }
                #expect(model.dna == plan.fragment, "\(context)")
                let carried = plan.carried.first { $0.sourceFeatureID == feature.id }
                switch model.state {
                case .removed: #expect(carried == nil && !plan.notCarried.contains { $0.feature.id == feature.id }, "\(context)")
                case .blocked: #expect(plan.notCarried.contains { $0.feature.id == feature.id && $0.reason == .blocked(.orderNeedsJoin) }, "\(context)")
                case .alive:
                    let copy = try #require(carried, "\(context)")
                    if copy.clipped { clipped += 1 } else { contained += 1 }
                    var tags = Array(repeating: -1, count: plan.edit.lengthAfter)
                    tags.replaceSubrange(bond..<(bond + count), with: model.tags)
                    for i in tags.indices where tags[i] == -1 { tags[i] = -2 - i }
                    #expect(BaseModel.read(copy.feature.location, tags: tags) == model.elements, "\(context): got \(copy.feature.rawLocation)")
                    #expect(copy.feature.location.containsOrder == (model.ordered && model.elements.count > 1), "\(context)")
                    #expect(try LocationParser.parse(copy.feature.rawLocation, length: plan.edit.lengthAfter) == copy.feature.location)
                }
            }
            if plan.canCommit { _ = try plan.apply() }
        }
        #expect(clipped > 150 && contained > 50, "clipped \(clipped), contained \(contained)")
    }

    /// Every prefix of a seeded script is planned as one operation and compared with the
    /// base model; then the same operations are committed one version at a time.
    @Test func seededScriptsAgreeWithBaseModel() throws {
        for seed in 1...700 {
            var rng = RNG(state: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1)
            let circular = seed % 3 != 0
            let n = seed % 50 == 0 ? 1 : 2 + rng.int(40)
            let initial = Self.location(&rng, n: n, circular: circular)
            let dna = rng.bases(n)
            let record = try Fixture.content(dna, circular ? .circular : .linear, [("misc_feature", initial.insdcText, [])])
            let id = record.features[0].id
            var operations = [(EditScript, Bool)](), length = n
            for _ in 0..<(1 + rng.int(8)) {
                let op = try Self.operation(&rng, n: length, circular: circular)
                operations.append((op, rng.chance(2)))
                length = try op.lengths(from: length, topology: record.topology).last!
            }
            // One operation: every prefix of the concatenated script.
            var script = EditScript(), extensions = Set<FeatureExtension>(), model = BaseModel(initial, dna: dna, circular: circular)
            single: for (op, extend) in operations {
                for step in op.steps {
                    let index = script.steps.count
                    script.append(EditScript([step]))
                    var offered = false
                    if case let .replace(a, b, bases) = step, a == b, !bases.isEmpty, model.state == .alive {
                        let targets = model.insertionTargets(a)
                        offered = targets.extendable != nil
                    }
                    if extend { extensions.insert(FeatureExtension(step: index, featureID: id)) }
                    model.apply(step, extend: extend && offered)
                    let plan = try FeatureTransform.plan(record: record, edits: script, options: EditOptions(extensions: extensions))
                    #expect(plan.options.extensions.contains(FeatureExtension(step: index, featureID: id)) == (extend && offered),
                            "seed \(seed) step \(index): Extend offer")
                    let context = "seed \(seed), \(initial.insdcText) n=\(n) \(circular ? "circular" : "linear"), script \(script.steps), extend \(extensions.map(\.step).sorted())"
                    try Self.check(plan, model, original: record.features[0], context)
                    if model.state != .alive { break single }
                }
            }
            // One version per operation: N3 sees every stored origin junction as an artefact.
            var current = record
            model = BaseModel(initial, dna: dna, circular: circular)
            for (index, (op, extend)) in operations.enumerated() {
                model.originMergeable = true
                var offered = Set<Int>()
                for (step, primitive) in op.steps.enumerated() {
                    if case let .replace(a, b, bases) = primitive, a == b, !bases.isEmpty, model.state == .alive,
                       extend, model.insertionTargets(a).extendable != nil { offered.insert(step) }
                    model.apply(primitive, extend: offered.contains(step))
                }
                let choices = Set(extend ? op.steps.indices.map { FeatureExtension(step: $0, featureID: id) } : [])
                let plan = try FeatureTransform.plan(record: current, edits: op, options: EditOptions(extensions: choices))
                try Self.check(plan, model, original: current.features[0], "seed \(seed) committed operation \(index): \(op.steps)")
                guard model.state == .alive, plan.canCommit else { break }
                current = try plan.apply()
            }
        }
    }
}
