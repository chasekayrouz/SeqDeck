import Foundation

extension FeatureLocation {
    /// Canonical one-based INSDC text (ADR 0002): no whitespace; spans `s+1..e` with `<`/`>`
    /// for partial ends; an exact single base `s+1`; sites `l+1^r+1`; remote and unresolved
    /// leaves verbatim. For parser-backed locations, `LocationParser.parse(insdcText) == self`.
    public var insdcText: String {
        switch self {
        case let .span(start, end, lower, upper):
            if end - start == 1 && !lower && !upper { return "\(end)" }
            return (lower ? "<" : "") + "\(start + 1).." + (upper ? ">" : "") + "\(end)"
        case let .between(left, right): return "\(left + 1)^\(right + 1)"
        case .join(let parts): return "join(" + parts.map(\.insdcText).joined(separator: ",") + ")"
        case .order(let parts): return "order(" + parts.map(\.insdcText).joined(separator: ",") + ")"
        case .complement(let inner): return "complement(" + inner.insdcText + ")"
        case .unresolved(let raw): return raw
        }
    }
}

/// Why a feature cannot follow a DNA operation without guessing. The user must remove it
/// or cancel; a blocked feature is never kept with stale coordinates.
public enum FeatureBlockReason: String, Codable, Sendable, CaseIterable {
    case unresolvedLocation = "unresolved_location"
    case originSiteNeedsCircular = "origin_site_needs_circular"
    case orderNeedsJoin = "order_needs_join"
    case unreadableCoordinateQualifier = "unreadable_coordinate_qualifier"
    case coordinateQualifierChangesBases = "coordinate_qualifier_changes_bases"
    case translationExceptionChanged = "translation_exception_changed"
    case ambiguousCodonStart = "ambiguous_codon_start"
    case unverifiable

    public var message: String {
        switch self {
        case .unresolvedLocation: return "Its location has an uncertain or unresolved local position (such as one-of, 3.9 or gap()) that SeqDeck cannot place."
        case .originSiteNeedsCircular: return "Its between-base site at the origin (n^1) needs a circular sequence."
        case .orderNeedsJoin: return "A segment of its order() location would have to be split at the origin, which would need a join() inside order()."
        case .unreadableCoordinateQualifier: return "A coordinate qualifier (/transl_except, /anticodon, /rpt_unit_range or /tag_peptide) cannot be read, so it cannot be moved."
        case .coordinateQualifierChangesBases: return "The edit would add or remove bases in the location of a coordinate qualifier (/transl_except, /anticodon, /rpt_unit_range or /tag_peptide)."
        case .translationExceptionChanged: return "It has a translation exception (/transl_except, /exception or /ribosomal_slippage), and the edit would change its bases or extent."
        case .ambiguousCodonStart: return "Its 5′ end moves, but its /codon_start is repeated or invalid, so the new reading frame cannot be set."
        case .unverifiable: return "SeqDeck could not verify the transformed location."
        }
    }
}

/// How a DNA operation changed one feature, for the review sheet.
public enum FeatureEditEffect: String, Codable, Sendable, CaseIterable {
    /// Coordinates changed (shift, origin, reverse complement or any change below).
    case relocated
    /// The feature now contains new bases (interior insertion, junction or absorbing replacement).
    case grown
    /// The user's Extend choice added bases inserted at its boundary.
    case extended
    /// An outer end lost bases (or a removed outer part exposed an end) and is now partial.
    case trimmed
    /// Some of its bases were deleted or replaced without making an end partial.
    case basesRemoved
    /// Whole segments or sites were removed; the feature survives.
    case partsRemoved
    case splitAtOrigin
    case mergedAtOrigin
    /// A between-base site whose flanking bases changed.
    case flankChanged
    /// Bases inside it were substituted; no coordinate changed.
    case basesSubstituted
    case codonStartAdjusted
    /// The previous /translation became a note.
    case translationSuperseded
    /// A /translation was derived from the new DNA.
    case translationDerived
    case coordinateQualifiersMoved
    /// Circular → linear or unknown: a join across the origin now reads as a join of the two ends.
    case originJoinNowEnds
}

/// The molecule seen by one primitive.
struct MoleculeShape: Equatable {
    let length: Int
    let circular: Bool
}

/// The result of one primitive on one location expression.
enum LocationStepResult: Equatable {
    /// `fivePrime` is the change in length at the biological 5′ end: `+t` for an explicit
    /// extension, `−t` when `t` bases were lost there (for `/codon_start`).
    case kept(FeatureLocation, effects: Set<FeatureEditEffect>, fivePrime: Int)
    case removed(effects: Set<FeatureEditEffect>)
    case blocked(FeatureBlockReason)
}

/// The pure, deterministic location engine of ADR 0002. It never inspects DNA.
enum LocationTransform {
    struct Leaf {
        let location: FeatureLocation
        let reverse: Bool
        let underOrder: Bool
        var span: (start: Int, end: Int, lower: Bool, upper: Bool)? {
            if case let .span(s, e, l, u) = location { return (s, e, l, u) }
            return nil
        }
        var isLocal: Bool {
            switch location {
            case .span, .between: return true
            case .unresolved(let text): return !LocationTransform.isRemote(text)
            default: return false
            }
        }
        var isLocalUnresolved: Bool {
            if case .unresolved(let text) = location { return !LocationTransform.isRemote(text) }
            return false
        }
        /// The 5′ boundary bond of a span: its start, or its end on the reverse strand.
        var fivePrimeBond: Int? { span.map { reverse ? $0.end : $0.start } }
    }

    /// `accession.version:location` — coordinates of another entry (ADR 0002 syntax rule).
    static func isRemote(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        func letter(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) }
        func digit(_ c: UInt8) -> Bool { (48...57).contains(c) }
        guard let first = bytes.first, letter(first) else { return false }
        var i = 1
        while i < bytes.count, letter(bytes[i]) || digit(bytes[i]) || bytes[i] == 95 { i += 1 }
        if i < bytes.count, bytes[i] == 46 {
            var j = i + 1
            while j < bytes.count, digit(bytes[j]) { j += 1 }
            guard j > i + 1 else { return false }
            i = j
        }
        return i < bytes.count && bytes[i] == 58
    }

    static func isOriginSite(_ location: FeatureLocation, length n: Int) -> Bool {
        if case let .between(left, right) = location { return left == n - 1 && right == 0 }
        return false
    }

    /// Leaves in expression (pre-)order, their biological traversal order, and whether each
    /// consecutive traversal pair is joined by `join` (rather than only listed by `order`).
    static func walk(_ location: FeatureLocation, reverse: Bool = false, underOrder: Bool = false,
                     into leaves: inout [Leaf]) -> (order: [Int], joined: [Bool]) {
        switch location {
        case .span, .between, .unresolved:
            leaves.append(Leaf(location: location, reverse: reverse, underOrder: underOrder))
            return ([leaves.count - 1], [])
        case .join(let parts), .order(let parts):
            var isJoin = false
            if case .join = location { isJoin = true }
            var order = [Int](), joined = [Bool]()
            for part in parts {
                let inner = walk(part, reverse: reverse, underOrder: underOrder || !isJoin, into: &leaves)
                if !order.isEmpty && !inner.order.isEmpty { joined.append(isJoin) }
                order += inner.order; joined += inner.joined
            }
            return (order, joined)
        case .complement(let inner):
            let result = walk(inner, reverse: !reverse, underOrder: underOrder, into: &leaves)
            return (result.order.reversed(), result.joined.reversed())
        }
    }

    /// Replaces each leaf (in expression order) by its new form; nil removes it, and a
    /// compound left without children disappears. No normalization.
    static func rebuild(_ location: FeatureLocation, _ replacements: [FeatureLocation?], _ next: inout Int) -> FeatureLocation? {
        switch location {
        case .span, .between, .unresolved:
            defer { next += 1 }
            return replacements[next]
        case .join(let parts):
            let items = parts.compactMap { rebuild($0, replacements, &next) }
            return items.isEmpty ? nil : .join(items)
        case .order(let parts):
            let items = parts.compactMap { rebuild($0, replacements, &next) }
            return items.isEmpty ? nil : .order(items)
        case .complement(let inner):
            return rebuild(inner, replacements, &next).map(FeatureLocation.complement)
        }
    }

    // MARK: Normalization (transformed features only)

    /// N1–N5. Each step preserves the ordered, stranded traversal and every site. With
    /// `mergeBond` (the old origin after a rotation), consecutive `join` children that met
    /// at the old origin merge (N3).
    static func normalized(_ location: FeatureLocation, mergeBond: Int? = nil, merged: inout Bool) -> FeatureLocation {
        switch location {
        case .complement(let inner):
            let x = normalized(inner, mergeBond: mergeBond, merged: &merged)
            if case .complement(let y) = x { return y } // N5
            return .complement(x)
        case .order(let parts):
            let items = parts.map { normalized($0, mergeBond: mergeBond, merged: &merged) }
            return items.count == 1 ? items[0] : .order(items) // N1
        case .join(let parts):
            var items = [FeatureLocation]()
            for part in parts.map({ normalized($0, mergeBond: mergeBond, merged: &merged) }) {
                if case .join(let inner) = part { items += inner } else { items.append(part) } // N2
            }
            if let bond = mergeBond {
                var result = [FeatureLocation]()
                for item in items {
                    if let last = result.last, let joined = mergeAtBond(last, item, bond) {
                        result[result.count - 1] = joined; merged = true
                    } else { result.append(item) }
                }
                items = result
            }
            if items.count == 1 { return items[0] } // N1
            let inner = items.compactMap { item -> FeatureLocation? in
                if case .complement(let x) = item { return x }
                return nil
            }
            if inner.count == items.count { // N4
                return normalized(.complement(.join(inner.reversed())), mergeBond: mergeBond, merged: &merged)
            }
            return .join(items)
        default:
            return location
        }
    }

    static func normalized(_ location: FeatureLocation) -> FeatureLocation {
        var merged = false
        return normalized(location, merged: &merged)
    }

    /// N3: two exact spans of one strand meeting at `bond` become one span.
    private static func mergeAtBond(_ a: FeatureLocation, _ b: FeatureLocation, _ bond: Int) -> FeatureLocation? {
        switch (a, b) {
        case let (.span(s1, e1, l1, false), .span(s2, e2, false, u2)) where e1 == bond && s2 == bond:
            return .span(start: s1, end: e2, partialStart: l1, partialEnd: u2)
        case let (.complement(.span(s1, e1, false, u1)), .complement(.span(s2, e2, l2, false))) where s1 == bond && e2 == bond:
            return .complement(.span(start: s2, end: e1, partialStart: l2, partialEnd: u1))
        default:
            return nil
        }
    }

    /// N3 also applies across join boundaries nested under complements. Looking only at
    /// direct span children misses these junctions in mixed-strand compound expressions.
    private static func mergeOriginJunctions(_ location: FeatureLocation, bond: Int, merged: inout Bool) -> FeatureLocation {
        var leaves = [Leaf]()
        let (order, joined) = walk(location, into: &leaves)
        var replacements = leaves.map { Optional($0.location) }
        for (i, connected) in joined.enumerated() where connected {
            let a = order[i], b = order[i + 1]
            guard let x = replacements[a], let y = replacements[b], leaves[a].reverse == leaves[b].reverse else { continue }
            let first = leaves[a].reverse ? FeatureLocation.complement(x) : x
            let second = leaves[b].reverse ? FeatureLocation.complement(y) : y
            guard let combined = mergeAtBond(first, second, bond) else { continue }
            if case .complement(let span) = combined { replacements[a] = span }
            else { replacements[a] = combined }
            replacements[b] = nil
            merged = true
        }
        var next = 0
        return rebuild(location, replacements, &next) ?? location
    }

    // MARK: Primitives

    /// `mergeOrigin` false leaves junctions at the old origin unmerged (see `originMergeable`).
    static func apply(_ primitive: DNAPrimitive, to location: FeatureLocation, molecule: MoleculeShape,
                      extend: Bool = false, mergeOrigin: Bool = true) -> LocationStepResult {
        switch primitive {
        case let .replace(a, b, bases): return replace(location, a: a, b: b, m: bases.utf8.count, molecule: molecule, extend: extend)
        case let .rotate(k): return rotate(location, k: k, n: molecule.length, mergeOrigin: mergeOrigin)
        case .reverseComplement: return reverseComplement(location, n: molecule.length)
        }
    }

    /// For an insertion at `bond`: the leaves that absorb the new bases through contiguous
    /// `join` junctions, and the leaf an explicit Extend choice would grow when none does.
    static func insertionTargets(_ leaves: [Leaf], order: [Int], joined: [Bool], bond a: Int,
                                 molecule: MoleculeShape) -> (junction: Set<Int>, extendable: Int?) {
        let n = molecule.length
        var junction = Set<Int>()
        for (index, isJoin) in joined.enumerated() where isJoin {
            let u = order[index], v = order[index + 1]
            guard let x = leaves[u].span, let y = leaves[v].span, leaves[u].reverse == leaves[v].reverse else { continue }
            // Molecularly adjacent in traversal direction with no partial marker at the junction.
            let bondAt: Int?
            if !leaves[u].reverse {
                guard !x.upper && !y.lower else { continue }
                bondAt = x.end == y.start ? x.end : (molecule.circular && x.end == n && y.start == 0 ? 0 : nil)
            } else {
                guard !x.lower && !y.upper else { continue }
                bondAt = x.start == y.end ? x.start : (molecule.circular && x.start == 0 && y.end == n ? 0 : nil)
            }
            guard let bond = bondAt, bond == a || (bond == 0 && (a == 0 || a == n)) else { continue }
            // Attach to the segment ending at the bond in linear coordinates, else the one starting there.
            if x.end == a { junction.insert(u) } else if y.end == a { junction.insert(v) } else if x.start == a { junction.insert(u) } else { junction.insert(v) }
        }
        var extendable: Int?
        if junction.isEmpty {
            extendable = order.first { leaves[$0].span?.end == a } ?? order.first { leaves[$0].span?.start == a }
        }
        return (junction, extendable)
    }

    /// Whether the expression has a contiguous `join` junction at `bond` (0 or `n`: the origin).
    static func hasContiguousJunction(_ location: FeatureLocation, at bond: Int, molecule: MoleculeShape) -> Bool {
        var leaves = [Leaf]()
        let (order, joined) = walk(location, into: &leaves)
        return !insertionTargets(leaves, order: order, joined: joined, bond: bond, molecule: molecule).junction.isEmpty
    }

    /// N3 within one operation. The expression carries no history, so a contiguous junction
    /// at the origin when an operation begins is an origin artefact. During the operation the
    /// run knows more: a junction it moved to the origin (an authored junction at a rotation
    /// bond, or one made by deleting an intron across the origin) is not an artefact, and a
    /// later rotation in the same operation keeps it ("No other merging happens"). Junctions
    /// made by rotation splits stay mergeable. Returns the flag for the next step.
    static func originMergeable(_ mergeable: Bool, after primitive: DNAPrimitive, from old: FeatureLocation,
                                to new: FeatureLocation, molecule: MoleculeShape) -> Bool {
        guard molecule.circular else { return mergeable }
        switch primitive {
        case let .rotate(k):
            return !hasContiguousJunction(old, at: k, molecule: molecule)
        case .replace:
            let next = MoleculeShape(length: primitive.length(after: molecule.length), circular: true)
            let made = !hasContiguousJunction(old, at: 0, molecule: molecule) && hasContiguousJunction(new, at: 0, molecule: next)
            return mergeable && !made
        case .reverseComplement:
            return mergeable
        }
    }

    /// Whether an explicit Extend choice would change this location at an insertion bond.
    static func isExtendable(_ location: FeatureLocation, bond: Int, molecule: MoleculeShape) -> Bool {
        var leaves = [Leaf]()
        let (order, joined) = walk(location, into: &leaves)
        guard !leaves.contains(where: \.isLocalUnresolved) else { return false }
        return insertionTargets(leaves, order: order, joined: joined, bond: bond, molecule: molecule).extendable != nil
    }

    /// `Replace(a, b, S)` with `m = |S|` (ADR 0002 segment, site and partial-marker rules).
    static func replace(_ location: FeatureLocation, a: Int, b: Int, m: Int, molecule: MoleculeShape, extend: Bool) -> LocationStepResult {
        let n = molecule.length, k = b - a, n2 = n - k + m
        var leaves = [Leaf]()
        let (order, joined) = walk(location, into: &leaves)
        if k == m {
            // Substitution: nothing moves, so even an unresolved location needs no placing.
            let touched = leaves.contains { leaf in leaf.span.map { $0.start < b && a < $0.end } ?? false }
            return .kept(location, effects: touched ? [.basesSubstituted] : [], fivePrime: 0)
        }
        let appendOnly = k == 0 && a == n && !molecule.circular
        if leaves.contains(where: \.isLocalUnresolved) && !appendOnly { return .blocked(.unresolvedLocation) }
        if !molecule.circular && leaves.contains(where: { isOriginSite($0.location, length: n) }) { return .blocked(.originSiteNeedsCircular) }

        var absorb = Set<Int>(), effects = Set<FeatureEditEffect>(), fivePrime = 0
        if k == 0 {
            let targets = insertionTargets(leaves, order: order, joined: joined, bond: a, molecule: molecule)
            absorb = targets.junction
            if extend, let leaf = targets.extendable {
                absorb.insert(leaf); effects.insert(.extended)
                if leaf == order.first, leaves[leaf].fivePrimeBond == a { fivePrime = m }
            }
        }

        var replacements = [FeatureLocation?](), lostLower = [Int](), lostUpper = [Int]()
        for (index, leaf) in leaves.enumerated() {
            var lower = 0, upper = 0
            switch leaf.location {
            case let .span(s, e, l, u):
                var range: Range<Int>?
                if k == 0 {
                    if absorb.contains(index) || (s < a && a < e) { range = s..<(e + m); effects.insert(.grown) }
                    else if e <= a { range = s..<e }
                    else { range = (s + m)..<(e + m) }
                } else if e <= a {
                    range = s..<e
                } else if s >= b {
                    range = (s + m - k)..<(e + m - k)
                } else if s <= a && b <= e && !(s == a && e == b) {
                    range = s..<(e + m - k)
                    effects.insert(.basesRemoved)
                    if m > 0 { effects.insert(.grown) }
                    if m == 0 && s == a { lower = k }
                    if m == 0 && e == b { upper = k }
                } else if a <= s && e <= b {
                    range = nil
                } else if s < a {
                    range = s..<a; upper = e - a; effects.insert(.basesRemoved)
                } else {
                    range = (a + m)..<(e + m - k); lower = b - s; effects.insert(.basesRemoved)
                }
                replacements.append(range.map { .span(start: $0.lowerBound, end: $0.upperBound, partialStart: l, partialEnd: u) })
            case let .between(_, right):
                let origin = isOriginSite(leaf.location, length: n)
                var bond: Int?
                if origin {
                    // Bond 0 ≡ n. An insertion at bond n leaves the site after old base n − 1.
                    if k == 0 && a == n { bond = n } else { bond = n2 }
                    if a == 0 || (k > 0 && b == n) || (k == 0 && a == n) { effects.insert(.flankChanged) }
                } else {
                    let j = right
                    if k == 0 { bond = j < a ? j : (j > a ? j + m : j); if j == a { effects.insert(.flankChanged) } }
                    else if a < j && j < b { bond = nil }
                    else if j == a { bond = a; effects.insert(.flankChanged) }
                    else if j == b { bond = a + m; effects.insert(.flankChanged) }
                    else { bond = j < a ? j : j + m - k }
                }
                if let j = bond, j > 0, j < n2 { replacements.append(.between(left: j - 1, right: j)) }
                else if let _ = bond, molecule.circular { replacements.append(.between(left: n2 - 1, right: 0)) }
                else { replacements.append(nil) } // destroyed, or no flanking base remains on a linear end
            default:
                replacements.append(leaf.location) // remote, or local unresolved during a linear append
            }
            lostLower.append(lower); lostUpper.append(upper)
        }

        let survivors = order.filter { replacements[$0] != nil }
        guard survivors.contains(where: { leaves[$0].isLocal }) else { return .removed(effects: effects) }
        if survivors.count < order.count { effects.insert(.partsRemoved) }

        // Trim rule: a boundary that lost bases, or that a removed outer part exposed, and is
        // now an outer end becomes partial. Junction ends never gain markers, and existing
        // markers on surviving boundaries are kept, even when that boundary lost bases.
        let removedBefore = order.first.map { replacements[$0] == nil } ?? false
        let removedAfter = order.last.map { replacements[$0] == nil } ?? false
        for index in survivors {
            guard case let .span(s, e, l, u)? = replacements[index] else { continue }
            let isFirst = index == survivors.first, isLast = index == survivors.last, reverse = leaves[index].reverse
            let lowerOuter = reverse ? isLast : isFirst, upperOuter = reverse ? isFirst : isLast
            let lowerExposed = lowerOuter && (reverse ? removedAfter : removedBefore)
            let upperExposed = upperOuter && (reverse ? removedBefore : removedAfter)
            let lower = l || (lostLower[index] > 0 && lowerOuter) || lowerExposed
            let upper = u || (lostUpper[index] > 0 && upperOuter) || upperExposed
            if (lostLower[index] > 0 && lowerOuter) || lowerExposed || (lostUpper[index] > 0 && upperOuter) || upperExposed {
                effects.insert(.trimmed)
            }
            replacements[index] = .span(start: s, end: e, partialStart: lower, partialEnd: upper)
        }

        // Bases lost at the biological 5′ end: whole leading parts plus a 5′ trim.
        if fivePrime == 0 {
            var lost = 0
            for index in order {
                guard replacements[index] != nil else { lost += leaves[index].span.map { $0.end - $0.start } ?? 0; continue }
                if leaves[index].span != nil { lost += leaves[index].reverse ? lostUpper[index] : lostLower[index] }
                break
            }
            fivePrime = -lost
        }

        var next = 0
        guard let rebuilt = rebuild(location, replacements, &next) else { return .removed(effects: effects) }
        if rebuilt == location { return .kept(location, effects: effects, fivePrime: fivePrime) }
        effects.insert(.relocated)
        return .kept(normalized(rebuilt), effects: effects, fivePrime: fivePrime)
    }

    /// `Rotate(k)`: positions map by `(i − k) mod n`; a segment straddling `k` splits into
    /// `join(tail..n,1..head)` in its own frame; old origin junctions merge (N3) unless
    /// `mergeOrigin` is false.
    static func rotate(_ location: FeatureLocation, k: Int, n: Int, mergeOrigin: Bool = true) -> LocationStepResult {
        var leaves = [Leaf]()
        _ = walk(location, into: &leaves)
        if leaves.contains(where: \.isLocalUnresolved) { return .blocked(.unresolvedLocation) }
        guard leaves.contains(where: \.isLocal) else { return .removed(effects: []) }
        var replacements = [FeatureLocation?](), effects = Set<FeatureEditEffect>()
        for leaf in leaves {
            switch leaf.location {
            case let .span(s, e, l, u):
                if s >= k { replacements.append(.span(start: s - k, end: e - k, partialStart: l, partialEnd: u)) }
                else if e <= k { replacements.append(.span(start: s - k + n, end: e - k + n, partialStart: l, partialEnd: u)) }
                else {
                    guard !leaf.underOrder else { return .blocked(.orderNeedsJoin) }
                    effects.insert(.splitAtOrigin)
                    replacements.append(.join([.span(start: s - k + n, end: n, partialStart: l, partialEnd: false),
                                               .span(start: 0, end: e - k, partialStart: false, partialEnd: u)]))
                }
            case let .between(_, right):
                let bond = (isOriginSite(leaf.location, length: n) ? 0 : right) - k
                let j = (bond + n) % n
                replacements.append(j == 0 ? .between(left: n - 1, right: 0) : .between(left: j - 1, right: j))
            default:
                replacements.append(leaf.location)
            }
        }
        var next = 0
        guard let rebuilt = rebuild(location, replacements, &next), rebuilt != location else {
            return .kept(location, effects: [], fivePrime: 0)
        }
        var merged = false
        let coalesced = mergeOrigin ? mergeOriginJunctions(rebuilt, bond: n - k, merged: &merged) : rebuilt
        let result = normalized(coalesced, mergeBond: mergeOrigin ? n - k : nil, merged: &merged)
        effects.insert(.relocated)
        if merged { effects.insert(.mergedAtOrigin) }
        return .kept(result, effects: effects, fivePrime: 0)
    }

    /// Reverse complement of the whole molecule: `T` for the expression as written and `R`
    /// inside a complement (ADR 0002 table). Traversal, sites and partial flags are preserved.
    static func reverseComplement(_ location: FeatureLocation, n: Int) -> LocationStepResult {
        var leaves = [Leaf]()
        _ = walk(location, into: &leaves)
        if leaves.contains(where: \.isLocalUnresolved) { return .blocked(.unresolvedLocation) }
        guard leaves.contains(where: \.isLocal) else { return .removed(effects: []) }
        func site(_ left: Int, _ right: Int) -> FeatureLocation {
            if left == n - 1 && right == 0 { return .between(left: left, right: right) }
            return .between(left: n - right - 1, right: n - right)
        }
        func mirror(_ s: Int, _ e: Int, _ l: Bool, _ u: Bool) -> FeatureLocation { .span(start: n - e, end: n - s, partialStart: u, partialEnd: l) }
        func t(_ x: FeatureLocation) -> FeatureLocation {
            switch x {
            case let .span(s, e, l, u): return .complement(mirror(s, e, l, u))
            case let .between(l, r): return site(l, r)
            case .join(let c): return .join(c.map(t))
            case .order(let c): return .order(c.map(t))
            case .complement(let y): return r(y)
            case .unresolved: return x
            }
        }
        func r(_ x: FeatureLocation) -> FeatureLocation {
            switch x {
            case let .span(s, e, l, u): return mirror(s, e, l, u)
            case let .between(l, r): return site(l, r)
            case .join(let c): return .join(c.reversed().map(r))
            case .order(let c): return .order(c.reversed().map(r))
            case .complement(let y): return t(y)
            case .unresolved: return .complement(x)
            }
        }
        let result = t(location)
        guard result != location, leaves.contains(where: \.isLocal) else { return .kept(location, effects: [], fivePrime: 0) }
        return .kept(normalized(result), effects: [.relocated], fivePrime: 0)
    }
}
