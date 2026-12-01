import Foundation

public enum Topology: String, Codable, Sendable { case unknown, linear, circular }
public enum Strand: String, Codable, Sendable { case forward, reverse }
public struct FeatureQualifier: Codable, Equatable, Sendable {
    public let key: String
    public let value: String?
    public let raw: String
}
public struct RecordMetadata: Codable, Equatable, Sendable {
    public let locus: String
    public let definition: String
    public let accession: String
    public let version: String
}

/// Resolved local coordinates are ALWAYS zero-based, half-open. The expression
/// preserves nesting/order; raw INSDC text remains alongside it for provenance.
public indirect enum FeatureLocation: Codable, Equatable, Sendable {
    case span(start: Int, end: Int, partialStart: Bool, partialEnd: Bool)
    case between(left: Int, right: Int) // zero-based flanking nucleotide indices
    case join([FeatureLocation])
    case order([FeatureLocation])
    case complement(FeatureLocation)
    case unresolved(String)

    public var segments: [FeatureSegment] {
        switch self {
        case let .span(start, end, a, b): return [FeatureSegment(range: start..<end, strand: .forward, partialLower: a, partialUpper: b)]
        case .between, .unresolved: return []
        case .join(let items), .order(let items): return items.flatMap(\.segments)
        case .complement(let inner): return inner.segments.reversed().map {
            FeatureSegment(range: $0.range, strand: $0.strand == .forward ? .reverse : .forward, partialLower: $0.partialLower, partialUpper: $0.partialUpper)
        }
        }
    }
    /// Between-base sites as zero-based (left, right) flanking indices, for drawing only.
    public var betweenSites: [(left: Int, right: Int)] {
        switch self {
        case let .between(left, right): return [(left, right)]
        case .join(let items), .order(let items): return items.flatMap(\.betweenSites)
        case .complement(let inner): return inner.betweenSites
        default: return []
        }
    }
    /// `order(...)` asserts no connection between pieces; `join(...)` does.
    public var containsOrder: Bool {
        switch self {
        case .order: return true
        case .join(let parts): return parts.contains(where: \.containsOrder)
        case .complement(let inner): return inner.containsOrder
        default: return false
        }
    }
    /// Partiality of the first/last base in biological traversal order.
    public var partialEnds: (start: Bool, end: Bool) {
        switch self {
        case .span(_, _, let a, let b): return (a, b)
        case .complement(let inner): return (inner.partialEnds.end, inner.partialEnds.start)
        case .join(let parts), .order(let parts): return (parts.first?.partialEnds.start ?? true, parts.last?.partialEnds.end ?? true)
        default: return (true, true)
        }
    }
    public var canTranslate: Bool {
        switch self {
        case .span: return true
        case .join(let parts): return parts.allSatisfy(\.canTranslate)
        case .complement(let inner): return inner.canTranslate
        default: return false
        }
    }
    public var hasUnresolvedParts: Bool {
        switch self {
        case .unresolved: return true
        case .join(let items), .order(let items): return items.contains(where: \.hasUnresolvedParts)
        case .complement(let inner): return inner.hasUnresolvedParts
        default: return false
        }
    }
    func validate(length: Int) throws {
        for segment in segments {
            guard segment.range.lowerBound >= 0, segment.range.upperBound <= length, !segment.range.isEmpty else {
                throw SeqDeckError.message("Feature location is outside the stored sequence.")
            }
        }
        switch self {
        case .between(let left, let right):
            guard left >= 0, left < length, right >= 0, right < length,
                  right == left + 1 || (left == length - 1 && right == 0) else {
                throw SeqDeckError.message("Invalid between-base location.")
            }
        case .join(let parts), .order(let parts):
            guard !parts.isEmpty else { throw SeqDeckError.message("Empty compound location.") }
            for part in parts { try part.validate(length: length) }
        case .complement(let inner): try inner.validate(length: length)
        default: break
        }
    }
}
public struct FeatureSegment: Equatable, Sendable {
    public let range: Range<Int>
    public let strand: Strand
    /// Partial (`<`/`>`) boundaries by coordinate side, independent of strand.
    public let partialLower: Bool
    public let partialUpper: Bool
    public var partial: Bool { partialLower || partialUpper }
    public init(range: Range<Int>, strand: Strand, partialLower: Bool = false, partialUpper: Bool = false) {
        self.range = range; self.strand = strand; self.partialLower = partialLower; self.partialUpper = partialUpper
    }
}
public struct SequenceFeature: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let ordinal: Int
    public let type: String
    public let label: String
    public let rawLocation: String
    public let location: FeatureLocation
    public let qualifiers: [FeatureQualifier]
    public let provenance: String // GenBank feature ordinal within the retained source record
    static func preferredLabel(type: String, qualifiers: [FeatureQualifier]) -> String {
        for key in ["label", "gene", "standard_name", "product"] {
            if let value = qualifiers.first(where: { $0.key == key })?.value, !value.isEmpty { return value }
        }
        return type
    }
    /// Old v2 records may have promoted /note into their persisted label.
    /// Correct their presentation without rewriting any imported feature JSON.
    public var displayLabel: String {
        let preferred = Self.preferredLabel(type: type, qualifiers: qualifiers)
        if preferred != type { return preferred }
        return values("note").contains(label) ? type : label
    }
    public var searchNames: String {
        ([label] + qualifiers.filter { ["label", "gene", "standard_name", "product"].contains($0.key) }.compactMap(\.value)).joined(separator: "\n")
    }
    public func values(_ key: String) -> [String] { qualifiers.filter { $0.key == key }.compactMap(\.value) }
}

/// A recursive location parser, separate from flat-file framing and qualifier lexing.
/// Unknown INSDC expressions remain explicitly unresolved, never invented spans.
public enum LocationParser {
    public static func parse(_ raw: String, length: Int) throws -> FeatureLocation {
        try parseImport(raw, length: length, topology: .unknown).location
    }

    /// Only GenBank import opts into circular shorthand. Stored text is canonical
    /// so repository validation, editing and export retain their strict contract.
    static func parseImport(_ raw: String, length: Int, topology: Topology) throws -> (location: FeatureLocation, text: String) {
        let text = raw.filter { !$0.isWhitespace }
        var normalized = false
        func expression(_ text: String, depth: Int) throws -> (location: FeatureLocation, text: String) {
            guard !text.isEmpty, depth < 64 else { throw SeqDeckError.message("Empty or excessively nested feature location.") }
            for op in ["complement", "join", "order"] where text.hasPrefix(op + "(") {
                guard text.last == ")" else { throw SeqDeckError.message("Unclosed feature location: \(raw)") }
                let body = String(text.dropFirst(op.count + 1).dropLast())
                var level = 0, pieces = [String](), piece = ""
                for c in body {
                    if c == "(" { level += 1 }
                    if c == ")" { level -= 1 }
                    guard level >= 0 else { throw SeqDeckError.message("Unbalanced feature location.") }
                    if c == "," && level == 0 { pieces.append(piece); piece = "" } else { piece.append(c) }
                }
                guard level == 0 else { throw SeqDeckError.message("Unbalanced feature location.") }
                pieces.append(piece)
                let parts = try pieces.map { try expression($0, depth: depth + 1) }
                if op == "complement" {
                    guard parts.count == 1 else { throw SeqDeckError.message("Complement requires one location.") }
                    return (.complement(parts[0].location), "complement(\(parts[0].text))")
                }
                return (op == "join" ? .join(parts.map(\.location)) : .order(parts.map(\.location)), op + "(" + parts.map(\.text).joined(separator: ",") + ")")
            }
            if text.contains(":") || text.contains("(") || text.contains(")") || text.contains(",") { return (.unresolved(text), text) }
            func boundary(_ value: String) -> (Int, Bool)? {
                let partial = value.first == "<" || value.first == ">"
                let digits = partial ? String(value.dropFirst()) : value
                guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(digits), n > 0 else { return nil }
                return (n, partial)
            }
            let interval = text.components(separatedBy: "..")
            if interval.count == 2, let a = boundary(interval[0]), let b = boundary(interval[1]) {
                if a.0 > b.0 {
                    guard topology == .circular else { throw SeqDeckError.message("Descending range requires an explicit join across the origin.") }
                    // Check before constructing ranges, including an out-of-bounds start.
                    guard a.0 <= length, b.0 <= length else { throw SeqDeckError.message("Feature location is outside the stored sequence.") }
                    normalized = true
                    return (.join([
                        .span(start: a.0 - 1, end: length, partialStart: a.1, partialEnd: false),
                        .span(start: 0, end: b.0, partialStart: false, partialEnd: b.1)
                    ]), "join(\(interval[0])..\(length),1..\(interval[1]))")
                }
                return (.span(start: a.0 - 1, end: b.0, partialStart: a.1, partialEnd: b.1), text)
            }
            let between = text.components(separatedBy: "^")
            if between.count == 2, let a = Int(between[0]), let b = Int(between[1]), a > 0, b > 0 {
                return (.between(left: a - 1, right: b - 1), text)
            }
            if let a = boundary(text) { return (.span(start: a.0 - 1, end: a.0, partialStart: a.1, partialEnd: a.1), text) }
            if text.utf8.allSatisfy({ "0123456789.<>^-".utf8.contains($0) }) &&
                (text.contains("..") || text.contains("^") || !text.contains(".")) {
                throw SeqDeckError.message("Invalid numeric feature location: \(raw)")
            }
            // Legacy uncertain positions (e.g. 3.9) and unknown syntax are retained.
            return (.unresolved(text), text)
        }
        let result = try expression(text, depth: 0)
        try result.location.validate(length: length)
        return (result.location, normalized ? result.text : raw)
    }
}

struct ImportedSequence: Sendable {
    let name: String
    let header: String
    let bases: String
    let topology: Topology
    let metadata: RecordMetadata?
    let features: [SequenceFeature]
    /// Source content that was skipped or could not be represented exactly (not stored).
    var warnings = [String]()
}

enum AnnotationCoding {
    static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
    static func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(text.utf8))
    }
}
