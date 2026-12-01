import Foundation

/// INSDC flat-file framing with a stateful feature/quoted-qualifier lexer.
/// Source bytes are retained by Repository, including fields not interpreted here.
public enum GenBank {
    static func parse(_ text: String) throws -> [ImportedSequence] {
        var records = [ImportedSequence](), lines = [String]()
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("LOCUS ") {
                guard lines.isEmpty else { throw SeqDeckError.message("Missing // record terminator.") }
                lines.append(line)
            } else if line.trimmingCharacters(in: .whitespaces) == "//" {
                guard !lines.isEmpty else { throw SeqDeckError.message("Unexpected GenBank terminator.") }
                records.append(try parseRecord(lines, ordinal: records.count)); lines = []
            } else if !lines.isEmpty { lines.append(line) }
            else if !line.trimmingCharacters(in: .whitespaces).isEmpty { throw SeqDeckError.message("Expected a GenBank LOCUS record.") }
        }
        guard lines.isEmpty, !records.isEmpty else { throw SeqDeckError.message("Incomplete or empty GenBank file.") }
        return records
    }

    private static func parseRecord(_ lines: [String], ordinal: Int) throws -> ImportedSequence {
        let locus = lines[0].split(whereSeparator: \.isWhitespace).map(String.init)
        guard locus.count >= 4, let bp = locus.firstIndex(of: "bp"), bp >= 3,
              let declaredLength = Int(locus[bp - 1]), declaredLength > 0 else {
            throw SeqDeckError.message("Expected a nucleotide LOCUS with a positive bp length.")
        }
        guard !locus.dropFirst(bp + 1).contains(where: { $0.uppercased().contains("RNA") }) else { throw SeqDeckError.message("RNA records are not supported as DNA.") }
        let topology: Topology = locus.dropFirst(bp + 1).contains("circular") ? .circular : (locus.dropFirst(bp + 1).contains("linear") ? .linear : .unknown)
        var headers = [String: String](), headerKey = "", origin = false, inFeatures = false, bases = ""
        var commentLines = [String]()
        var drafts = [FeatureDraft](), current: FeatureDraft?
        for line in lines.dropFirst() {
            if line.hasPrefix("ORIGIN") {
                if let feature = current { drafts.append(feature); current = nil }
                guard !origin else { throw SeqDeckError.message("Duplicate ORIGIN section.") }
                origin = true; inFeatures = false; continue
            }
            if origin {
                var tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
                if let first = tokens.first, first.allSatisfy({ $0.isASCII && $0.isNumber }) {
                    guard Int(first) == bases.utf8.count + 1 else { throw SeqDeckError.message("ORIGIN line numbering does not match sequence length.") }
                    tokens.removeFirst()
                }
                let letters = tokens.joined()
                guard letters.utf8.allSatisfy({ "ACGTRYSWKMBDHVNacgtryswkmbdhvn".utf8.contains($0) }) else {
                    throw SeqDeckError.message("Invalid DNA character in ORIGIN.")
                }
                bases += letters.uppercased()
                continue
            }
            if line.hasPrefix("CONTIG") { throw SeqDeckError.message("CONTIG assembly records without explicit DNA are not supported.") }
            if line.hasPrefix("FEATURES") { inFeatures = true; continue }
            if inFeatures && !line.hasPrefix(" ") && !line.isEmpty {
                if let feature = current { drafts.append(feature); current = nil }
                inFeatures = false
            }
            if inFeatures {
                guard line.hasPrefix("     ") || line.isEmpty else { throw SeqDeckError.message("Malformed feature indentation.") }
                let chars = Array(line)
                guard chars.count >= 21 || line.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw SeqDeckError.message("Malformed GenBank feature columns.")
                }
                if chars.count < 21 { continue }
                let key = String(chars[5..<21]).trimmingCharacters(in: .whitespaces)
                let value = String(chars.dropFirst(21)).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty {
                    if let feature = current { drafts.append(feature) }
                    current = FeatureDraft(type: key, location: value)
                } else {
                    guard current != nil else { throw SeqDeckError.message("Feature continuation without a feature.") }
                    try current!.append(value)
                }
            } else {
                let key = String(line.prefix(12)).trimmingCharacters(in: .whitespaces)
                let value = String(line.dropFirst(12)).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty { headerKey = key }
                if headerKey == "COMMENT" { commentLines.append(value) }
                if !headerKey.isEmpty { headers[headerKey, default: ""] += (headers[headerKey] == nil ? "" : " ") + value }
            }
        }
        guard origin, bases.utf8.count == declaredLength else {
            throw SeqDeckError.message("LOCUS length does not match explicit ORIGIN DNA (expected \(declaredLength), read \(bases.count)).")
        }
        let features = try drafts.enumerated().map { index, draft -> SequenceFeature in
            let qualifiers = try draft.qualifiers()
            let label = SequenceFeature.preferredLabel(type: draft.type, qualifiers: qualifiers)
            let location = try LocationParser.parseImport(draft.location, length: bases.count, topology: topology)
            return SequenceFeature(id: UUID().uuidString, ordinal: index, type: draft.type, label: label,
                                   rawLocation: location.text, location: location.location,
                                   qualifiers: qualifiers, provenance: "GenBank record \(ordinal + 1), feature \(index + 1)")
        }
        let fullNames = try GenBankNames.decode(commentLines)
        let seqdeckName = headers["COMMENT"].flatMap { $0.hasPrefix("SeqDeck record name: ") ? String($0.dropFirst("SeqDeck record name: ".count)) : nil }
        return ImportedSequence(name: fullNames?.name ?? seqdeckName ?? locus[1], header: lines[0], bases: bases, topology: topology,
            metadata: RecordMetadata(locus: fullNames?.locus ?? locus[1], definition: headers["DEFINITION"] ?? "", accession: headers["ACCESSION"] ?? "", version: headers["VERSION"] ?? ""), features: features)
    }

    private struct FeatureDraft {
        let type: String
        var location: String
        var blocks = [String]()
        var quoted = false
        mutating func append(_ text: String) throws {
            if text.hasPrefix("/") && !quoted {
                blocks.append(text)
            } else if blocks.isEmpty { location += text; return }
            else { blocks[blocks.count - 1] += "\n" + text }
            // An even number of quotes closes a quoted value; doubled quotes are
            // literal quotes and do not change this parity across physical lines.
            quoted = blocks.last!.filter { $0 == "\"" }.count % 2 != 0
        }
        func qualifiers() throws -> [FeatureQualifier] {
            guard !quoted else { throw SeqDeckError.message("Unterminated quoted feature qualifier.") }
            return try blocks.map { raw in
                let body = raw.dropFirst()
                guard let equal = body.firstIndex(of: "=") else {
                    guard !body.isEmpty, !body.contains(where: \.isWhitespace) else { throw SeqDeckError.message("Malformed flag qualifier.") }
                    return FeatureQualifier(key: String(body), value: nil, raw: raw)
                }
                let key = String(body[..<equal])
                var value = String(body[body.index(after: equal)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if value.hasPrefix("\"") {
                    guard value.hasSuffix("\""), value.count >= 2 else { throw SeqDeckError.message("Malformed quoted qualifier.") }
                    value = String(value.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
                }
                value = key == "translation" ? value.filter { !$0.isWhitespace } : value.components(separatedBy: .newlines).joined(separator: " ")
                guard !key.isEmpty else { throw SeqDeckError.message("Empty qualifier key.") }
                return FeatureQualifier(key: key, value: value, raw: raw)
            }
        }
    }
}
