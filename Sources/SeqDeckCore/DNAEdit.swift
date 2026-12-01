import Foundation

/// One exact DNA primitive (ADR 0002). Coordinates are zero-based: a molecule of length
/// `n` has bases `0..<n` and bonds `0...n`, bond `j` lying immediately before base `j`.
/// Every DNA operation is an ordered list of these, never a diff inferred afterwards.
public enum DNAPrimitive: Equatable, Hashable, Sendable {
    /// Replaces bases `start..<end` with uppercase IUPAC `bases`. Insertion (`start == end`),
    /// deletion (empty `bases`) and substitution (equal lengths) are special cases.
    case replace(start: Int, end: Int, bases: String)
    /// Set origin: new base `i` is old base `(i + origin) mod n`. Circular only, `0 < origin < n`.
    case rotate(origin: Int)
    /// New base `i` is the complement of old base `n − 1 − i`; every strand flips.
    case reverseComplement

    /// The molecule length after this primitive.
    func length(after n: Int) -> Int {
        if case let .replace(start, end, bases) = self { return n - (end - start) + bases.utf8.count }
        return n
    }

    /// Bases may change but no base moves, so no feature coordinate changes.
    public var isSubstitution: Bool {
        if case let .replace(start, end, bases) = self { return end > start && end - start == bases.utf8.count }
        return false
    }

    /// Checks the primitive against the molecule it applies to. Nothing is coerced.
    public func validate(length n: Int, topology: Topology) throws {
        guard n > 0 else { throw SeqDeckError.message("A record keeps at least one base.") }
        switch self {
        case let .replace(start, end, bases):
            guard start >= 0, start <= end, end <= n else {
                throw SeqDeckError.message("The edit range \(start)..<\(end) is outside the \(n) bp sequence.")
            }
            guard start < end || !bases.isEmpty else { throw SeqDeckError.message("The edit changes nothing.") }
            guard bases.utf8.allSatisfy(DNAText.alphabet.contains) else {
                throw SeqDeckError.message("Edits accept uppercase IUPAC DNA letters only (ACGTRYSWKMBDHVN).")
            }
            let (newLength, overflow) = (n - (end - start)).addingReportingOverflow(bases.utf8.count)
            guard !overflow, newLength > 0 else { throw SeqDeckError.message("The edit must leave a representable, nonempty sequence. Move an empty record to Trash instead.") }
        case let .rotate(origin):
            guard topology == .circular else { throw SeqDeckError.message("Set Origin needs a circular sequence.") }
            guard origin > 0, origin < n else { throw SeqDeckError.message("The new origin must be a base other than base 1.") }
        case .reverseComplement:
            break
        }
    }

    func apply(to dna: inout [UInt8]) {
        switch self {
        case let .replace(start, end, bases): dna.replaceSubrange(start..<end, with: Array(bases.utf8))
        case let .rotate(origin): dna = Array(dna[origin...] + dna[..<origin])
        case .reverseComplement: dna = DNAAlphabet.reverseComplement(dna)
        }
    }
}

extension DNAPrimitive: Codable {
    private enum CodingKeys: String, CodingKey { case op, start, end, bases, origin }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .op) {
        case "replace":
            self = .replace(start: try container.decode(Int.self, forKey: .start), end: try container.decode(Int.self, forKey: .end),
                            bases: try container.decode(String.self, forKey: .bases))
        case "rotate": self = .rotate(origin: try container.decode(Int.self, forKey: .origin))
        case "reverse_complement": self = .reverseComplement
        default: throw DecodingError.dataCorruptedError(forKey: .op, in: container, debugDescription: "Unknown DNA edit primitive.")
        }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .replace(start, end, bases):
            try container.encode("replace", forKey: .op)
            try container.encode(start, forKey: .start); try container.encode(end, forKey: .end); try container.encode(bases, forKey: .bases)
        case let .rotate(origin):
            try container.encode("rotate", forKey: .op); try container.encode(origin, forKey: .origin)
        case .reverseComplement:
            try container.encode("reverse_complement", forKey: .op)
        }
    }
}

/// An ordered list of primitives, each in the coordinates left by the one before it.
/// An Edit DNA draft is one script; composition is concatenation. Replay is pure and
/// deterministic: `apply(to:topology:)` validates every step against the current length
/// and the record's topology (which no primitive changes), then splices, rotates or
/// reverse-complements exactly. Encoded as `{"steps":[{"op":"replace","start":…,"end":…,
/// "bases":"…"},{"op":"rotate","origin":…},{"op":"reverse_complement"}]}`.
public struct EditScript: Codable, Equatable, Hashable, Sendable {
    public private(set) var steps: [DNAPrimitive]
    public init(_ steps: [DNAPrimitive] = []) { self.steps = steps }
    public var isEmpty: Bool { steps.isEmpty }
    public static func + (lhs: EditScript, rhs: EditScript) -> EditScript { EditScript(lhs.steps + rhs.steps) }
    public mutating func append(_ other: EditScript) { steps += other.steps }

    /// The molecule length before each step, then after the last one (`steps.count + 1` values).
    public func lengths(from n: Int, topology: Topology) throws -> [Int] {
        guard n > 0 else { throw SeqDeckError.message("A record keeps at least one base.") }
        var result = [n]
        for (index, step) in steps.enumerated() {
            do { try step.validate(length: result[index], topology: topology) } catch {
                throw SeqDeckError.message("Edit step \(index + 1): \(error.localizedDescription)")
            }
            result.append(step.length(after: result[index]))
        }
        return result
    }

    /// Replays the script on nonempty uppercase IUPAC DNA; invalid inputs throw before
    /// any splice. Decoding alone does not validate coordinates. Every step uses the
    /// preceding step's coordinates and the supplied, unchanged topology. The owning
    /// version-operation envelope supplies its own format/version and predecessor.
    public func apply(to bases: String, topology: Topology) throws -> String {
        String(decoding: try apply(to: Array(bases.utf8), topology: topology), as: UTF8.self)
    }
    public func apply(to dna: [UInt8], topology: Topology) throws -> [UInt8] {
        guard dna.allSatisfy(DNAText.alphabet.contains) else {
            throw SeqDeckError.message("Replay requires uppercase IUPAC DNA (ACGTRYSWKMBDHVN).")
        }
        _ = try lengths(from: dna.count, topology: topology)
        var result = dna
        for step in steps { step.apply(to: &result) }
        return result
    }

    /// Where an old base ends up after the script, or nil when it was deleted or replaced
    /// by a length-changing edit. A substitution keeps each base's position.
    func position(ofOldBase index: Int, lengths: [Int]) -> Int? {
        var i = index
        for (step, n) in zip(steps, lengths) {
            switch step {
            case let .replace(a, b, bases):
                let m = bases.utf8.count
                if i >= b { i += m - (b - a) } else if i >= a && b - a != m { return nil }
            case let .rotate(k): i = (i - k + n) % n
            case .reverseComplement: i = n - 1 - i
            }
        }
        return i
    }

    /// The old base now at `index`, or nil when that base is new text.
    func oldBase(atNewPosition index: Int, lengths: [Int]) -> Int? {
        var i = index
        for (offset, step) in steps.enumerated().reversed() {
            let n = lengths[offset]
            switch step {
            case let .replace(a, b, bases):
                let m = bases.utf8.count
                if i >= a + m { i -= m - (b - a) } else if i >= a && b - a != m { return nil }
            case let .rotate(k): i = (i + k) % n
            case .reverseComplement: i = n - 1 - i
            }
        }
        return i
    }
}

extension EditScript {
    /// Inserts IUPAC text at a bond (`0...n`). On a circular record bond 0 puts the text
    /// before base 1 and bond `n` appends it after base `n`.
    public static func insertion(_ bases: String, at bond: Int, length n: Int) throws -> EditScript {
        let script = EditScript([.replace(start: bond, end: bond, bases: bases)])
        _ = try script.lengths(from: n, topology: .unknown)
        return script
    }

    /// Replaces (or with empty text deletes) a contiguous region, which may cross a circular
    /// origin. An equal-length substitution across the origin keeps the origin (two
    /// substitutions); any other crossing edit is `Rotate(a)` then `Replace(0, k, S)`, which
    /// moves the origin to the start of the new text, or after a deletion to the next base.
    public static func replacement(of region: SequenceRegion, with bases: String, topology: Topology) throws -> EditScript {
        let n = region.length, a = region.start, k = region.count
        let script: EditScript
        if k <= n - a {
            script = EditScript([.replace(start: a, end: a + k, bases: bases)])
        } else {
            guard topology == .circular else { throw SeqDeckError.message("Only circular sequences can be edited across the origin.") }
            let letters = Array(bases.utf8)
            if letters.count == k && letters.allSatisfy(DNAText.alphabet.contains) {
                script = EditScript([.replace(start: a, end: n, bases: String(decoding: letters[..<(n - a)], as: UTF8.self)),
                                     .replace(start: 0, end: k - (n - a), bases: String(decoding: letters[(n - a)...], as: UTF8.self))])
            } else {
                script = EditScript([.rotate(origin: a), .replace(start: 0, end: k, bases: bases)])
            }
        }
        _ = try script.lengths(from: n, topology: topology)
        return script
    }

    /// Makes old base `base` (zero-based) the new base 1. Base 0 is a no-op: an empty script.
    public static func setOrigin(_ base: Int, length n: Int, topology: Topology) throws -> EditScript {
        guard topology == .circular else { throw SeqDeckError.message("Set Origin needs a circular sequence.") }
        guard n > 0, base >= 0, base < n else { throw SeqDeckError.message("The new origin must be within the sequence.") }
        return base == 0 ? EditScript() : EditScript([.rotate(origin: base)])
    }

    public static let reverseComplement = EditScript([.reverseComplement])
}

/// Text typed or pasted into Edit DNA (plain paste carries no features).
public enum DNAText {
    static let alphabet = Set("ACGTRYSWKMBDHVN".utf8)

    public struct Cleaned: Equatable, Sendable {
        public let bases: String
        /// Whitespace and digit characters removed (GenBank line numbers and wrapping).
        public let removedWhitespace: Int
        public let removedDigits: Int
    }

    /// Removes and counts whitespace and digits and uppercases letters. `U`, gaps, `*` and
    /// every other character are refused with their one-based positions; nothing is coerced.
    public static func clean(_ text: String) throws -> Cleaned {
        var bases = [UInt8](), whitespace = 0, digits = 0, refused = [(Character, Int)]()
        for (offset, character) in text.enumerated() {
            if character.isWhitespace { whitespace += 1; continue }
            guard let ascii = character.asciiValue else { refused.append((character, offset + 1)); continue }
            if (48...57).contains(ascii) { digits += 1; continue }
            let upper = (97...122).contains(ascii) ? ascii - 32 : ascii
            if alphabet.contains(upper) { bases.append(upper) } else { refused.append((character, offset + 1)) }
        }
        guard refused.isEmpty else {
            let listed = refused.prefix(5).map { "‘\($0.0)’ at \($0.1)" }.joined(separator: ", ")
            let more = refused.count > 5 ? " and \(refused.count - 5) more" : ""
            throw SeqDeckError.message("Not DNA: \(listed)\(more). Use IUPAC letters (ACGTRYSWKMBDHVN); nothing was inserted.")
        }
        return Cleaned(bases: String(decoding: bases, as: UTF8.self), removedWhitespace: whitespace, removedDigits: digits)
    }
}
