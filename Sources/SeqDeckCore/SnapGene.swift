import Foundation

/// SnapGene `.dna` reader. The file is a packet stream (1-byte type, 4-byte big-endian length,
/// payload) that must start with the 0x09 cookie. Only DNA (0x00) and features (0x0A) are
/// interpreted; every other packet stays only in the retained original bytes and is reported as
/// a warning. Coordinates are never guessed: a feature that cannot be expressed exactly is
/// skipped with a warning, and framing, cookie or DNA damage rejects the whole file.
enum SnapGene {
    /// Detects the cookie header on raw bytes, independent of its declared length.
    static func hasCookie(_ data: Data) -> Bool {
        data.count >= 13 && data.first == 0x09 && data.dropFirst(5).prefix(8).elementsEqual("SnapGene".utf8)
    }

    static func parse(_ data: Data, name: String, header: String) throws -> ImportedSequence {
        let bytes = [UInt8](data)
        var packets = [(type: UInt8, body: ArraySlice<UInt8>)](), offset = 0
        while offset < bytes.count {
            guard bytes.count - offset >= 5 else { throw SeqDeckError.message("Truncated SnapGene packet header at byte \(offset).") }
            let length = bytes[(offset + 1)..<(offset + 5)].reduce(0) { $0 << 8 | Int($1) }
            guard length <= bytes.count - offset - 5 else {
                throw SeqDeckError.message("Truncated SnapGene packet \(hex(bytes[offset])) at byte \(offset): \(length) bytes declared, \(bytes.count - offset - 5) present.")
            }
            packets.append((bytes[offset], bytes[(offset + 5)..<(offset + 5 + length)]))
            offset += 5 + length
        }
        guard let cookie = packets.first?.body, packets[0].type == 0x09, cookie.count >= 14,
              cookie.prefix(8).elementsEqual("SnapGene".utf8) else { throw SeqDeckError.message("Missing or invalid SnapGene cookie.") }
        // Cookie: magic, then big-endian sequence type (1 = DNA), export and import versions.
        let kind = Int(cookie[cookie.startIndex + 8]) << 8 | Int(cookie[cookie.startIndex + 9])
        guard kind == 1 else { throw SeqDeckError.message("This SnapGene file is not a DNA sequence (type \(kind)); only .dna files are supported.") }

        let dnaPackets = packets.filter { $0.type == 0x00 }
        guard dnaPackets.count == 1 else {
            throw SeqDeckError.message(dnaPackets.isEmpty ? "SnapGene file has no DNA sequence packet." : "SnapGene file has more than one DNA sequence packet.")
        }
        let dna = dnaPackets[0].body
        guard let flags = dna.first, dna.count > 1 else { throw SeqDeckError.message("SnapGene DNA packet contains no bases.") }
        let alphabet = Set("ACGTRYSWKMBDHVNacgtryswkmbdhvn".utf8)
        if let bad = dna.dropFirst().firstIndex(where: { !alphabet.contains($0) }) {
            let shown = (33...126).contains(dna[bad]) ? "‘\(Character(UnicodeScalar(dna[bad])))’" : hex(dna[bad])
            throw SeqDeckError.message("Invalid DNA character \(shown) at base \(bad - dna.startIndex) of the SnapGene DNA packet. Use IUPAC DNA letters ACGTRYSWKMBDHVN.")
        }
        let bases = String(decoding: dna.dropFirst(), as: UTF8.self).uppercased()
        let topology: Topology = flags & 0x01 != 0 ? .circular : .linear

        var warnings = [String]()
        if flags & 0x02 == 0 { warnings.append("SnapGene marks this DNA as single-stranded; SeqDeck does not store strandedness.") }
        let methylation = [(0x04, "Dam"), (0x08, "Dcm"), (0x10, "EcoKI")].filter { Int(flags) & $0.0 != 0 }.map(\.1)
        if !methylation.isEmpty {
            warnings.append("\(methylation.joined(separator: ", ")) methylation \(methylation.count == 1 ? "flag is" : "flags are") not stored; restriction analysis ignores methylation.")
        }
        if flags & 0xE0 != 0 { warnings.append("Unrecognized SnapGene DNA flags \(hex(flags & 0xE0)) were ignored.") }
        var named = [String](), other = [String]()
        for packet in packets.dropFirst() where ![0x00, 0x0A].contains(packet.type) {
            if let label = [0x05: "primers", 0x06: "notes"][packet.type] { if !named.contains(label) { named.append(label) } }
            else if !other.contains(hex(packet.type)) { other.append(hex(packet.type)) }
        }
        if !other.isEmpty { named.append("other SnapGene data (\(other.joined(separator: ", ")))") }
        if !named.isEmpty { warnings.append("Not imported (kept in the original file): \(named.joined(separator: ", ")).") }

        var mapper = FeatureMapper(length: bases.utf8.count, topology: topology)
        for packet in packets where packet.type == 0x0A {
            let xml = FeatureXML()
            let parser = XMLParser(data: Data(packet.body))
            parser.delegate = xml
            guard parser.parse() else {
                throw SeqDeckError.message("Malformed SnapGene features XML: \(parser.parserError?.localizedDescription ?? "unknown error").")
            }
            for raw in xml.features { mapper.add(raw) }
        }
        return ImportedSequence(name: name, header: header, bases: bases, topology: topology, metadata: nil,
                                features: mapper.features, warnings: warnings + mapper.warnings)
    }

    static func hex(_ byte: UInt8) -> String { String(format: "0x%02X", byte) }

    /// SnapGene stores rich text as `<html><body>…</body></html>`. Such values are reduced to
    /// their text (tags removed, `<br>` as a space, entities decoded, whitespace collapsed);
    /// any other value is kept exactly.
    static func plainText(_ value: String) -> String {
        guard value.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("<html") else { return value }
        let text = value.replacingOccurrences(of: "<br\\s*/?>", with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        // One left-to-right pass, so decoded text is never decoded again.
        var result = "", rest = text[...]
        let named = ["lt": "<", "gt": ">", "amp": "&", "quot": "\"", "apos": "'", "nbsp": " "]
        while let range = rest.range(of: "&(#x[0-9A-Fa-f]{1,6}|#[0-9]{1,7}|[a-z]+);", options: .regularExpression) {
            let code = rest[range].dropFirst().dropLast()
            // Control characters other than whitespace stay as their entity text.
            let scalar = (code.hasPrefix("#x") ? UInt32(code.dropFirst(2), radix: 16) : code.hasPrefix("#") ? UInt32(code.dropFirst()) : nil)
                .flatMap { $0 >= 0x20 || [9, 10, 13].contains($0) ? $0 : nil }
            result += rest[..<range.lowerBound] + (named[String(code)] ?? scalar.flatMap(UnicodeScalar.init).map { String(Character($0)) } ?? String(rest[range]))
            rest = rest[range.upperBound...]
        }
        return (result + rest).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Converts parsed XML features to SeqDeck features, counting skipped content for warnings.
    struct FeatureMapper {
        let length: Int
        let topology: Topology
        var features = [SequenceFeature](), notices = [String]()
        var number = 0, namedSegments = [String](), mixedColors = 0, otherColors = Set<String>(), otherElements = Set<String>()

        init(length: Int, topology: Topology) { self.length = length; self.topology = topology }

        var warnings: [String] {
            var result = notices
            if !namedSegments.isEmpty {
                result.append("Segment names on \(namedSegments.count) feature\(namedSegments.count == 1 ? "" : "s") are not stored (for example ‘\(namedSegments[0])’).")
            }
            if mixedColors > 0 { result.append("\(mixedColors) feature\(mixedColors == 1 ? " has" : "s have") differently colored segments; only the first segment color is kept.") }
            if !otherColors.isEmpty { result.append("Segment colors that are not #RRGGBB were not kept: \(otherColors.sorted().joined(separator: ", ")).") }
            if !otherElements.isEmpty { result.append("Unrecognized SnapGene feature elements were not imported: \(otherElements.sorted().joined(separator: ", ")).") }
            return result
        }

        mutating func add(_ raw: FeatureXML.Feature) {
            number += 1
            otherElements.formUnion(raw.otherElements)
            let name = raw.attributes["name"].map(SnapGene.plainText) ?? ""
            let title = "Feature \(number)\(name.isEmpty ? "" : " ‘\(name)’")"
            do { features.append(try feature(raw, name: name, title: title)) }
            catch { notices.append("\(title) was not imported: \(error.localizedDescription)") }
        }

        private mutating func feature(_ raw: FeatureXML.Feature, name: String, title: String) throws -> SequenceFeature {
            let type = raw.attributes["type"].map(SnapGene.plainText).flatMap { $0.isEmpty ? nil : $0 } ?? "misc_feature"
            let direction: String
            switch raw.attributes["directionality"] ?? "0" {
            case "1", "2": direction = ""
            case "0": direction = "; no direction in SnapGene, stored without complement"
            case "3": direction = "; bidirectional in SnapGene, stored without complement"
            case let other: throw SeqDeckError.message("unsupported directionality ‘\(other)’.")
            }
            var pieces = [String](), colors = [String](), segmentName: String?
            func span(_ a: Int, _ b: Int) -> String { a == b ? "\(a)" : "\(a)..\(b)" }
            for segment in raw.segments {
                switch segment["type"] ?? "standard" {
                case "gap": continue // SnapGene draws gaps but never includes them in the feature.
                case "standard": break
                case let other: throw SeqDeckError.message("unsupported segment type ‘\(other)’.")
                }
                let ends = (segment["range"] ?? "").trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
                guard ends.count == 2, ends.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                      let a = Int(ends[0]), let b = Int(ends[1]) else {
                    throw SeqDeckError.message("unreadable segment range ‘\(segment["range"] ?? "")’.")
                }
                guard (1...length).contains(a), (1...length).contains(b) else {
                    throw SeqDeckError.message("segment \(a)-\(b) is outside the \(length) bp sequence.")
                }
                if a <= b { pieces.append(span(a, b)) }
                else {
                    // Same canonical origin join as GenBank import of a descending circular range.
                    guard topology == .circular else { throw SeqDeckError.message("descending segment \(a)-\(b) on linear DNA.") }
                    pieces += [span(a, length), span(1, b)]
                }
                if let color = segment["color"], color != "noColor" { colors.append(color) }
                if segmentName == nil, let value = segment["name"], !value.isEmpty { segmentName = value }
            }
            guard !pieces.isEmpty else { throw SeqDeckError.message("it has no non-gap segments.") }
            var text = pieces.count == 1 ? pieces[0] : "join(\(pieces.joined(separator: ",")))"
            if raw.attributes["directionality"] == "2" { text = "complement(\(text))" }
            let location = try LocationParser.parse(text, length: length)

            var qualifiers = [FeatureQualifier]()
            for q in raw.qualifiers {
                guard let key = q.name, AnnotationForms.qualifierKey(key) else {
                    notices.append("\(title): \(q.name.map { "qualifier ‘\($0)’ has an unsupported name and" } ?? "a qualifier without a name") was not imported."); continue
                }
                if q.values.isEmpty { qualifiers.append(FeatureQualifier(key: key, value: nil, raw: "/\(key)")) }
                for v in q.values {
                    var value: String
                    // text plus predef is SnapGene's controlled prefix, e.g. db_xref GI:123 or mobile_element_type transposon:Tn7.
                    if let text = v["text"] { value = v["predef"].map { SnapGene.plainText($0) + ":" } ?? ""; value += SnapGene.plainText(text) }
                    else if let predef = v["predef"] { value = SnapGene.plainText(predef) }
                    else if let int = v["int"] { value = int }
                    else { notices.append("\(title): an empty /\(key) value was not imported."); continue }
                    // SnapGene separates per-segment translations with commas.
                    if key == "translation" { value = value.filter { !$0.isWhitespace && $0 != "," } }
                    qualifiers.append(AnnotationForms.qualifier(key, value))
                }
            }
            if !name.isEmpty, !qualifiers.contains(where: { $0.key == "label" && $0.value == name }) {
                qualifiers.insert(AnnotationForms.qualifier("label", name), at: 0)
            }
            if let color = colors.first {
                if color.count == 7, color.first == "#", UInt32(color.dropFirst(), radix: 16) != nil {
                    qualifiers.append(AnnotationForms.qualifier("ApEinfo_fwdcolor", color))
                } else { otherColors.insert(color) }
                if Set(colors.map { $0.lowercased() }).count > 1 { mixedColors += 1 }
            }
            if let segmentName { namedSegments.append(segmentName) }
            return SequenceFeature(id: UUID().uuidString, ordinal: features.count, type: type,
                                   label: SequenceFeature.preferredLabel(type: type, qualifiers: qualifiers),
                                   rawLocation: text, location: location, qualifiers: qualifiers,
                                   provenance: "Imported from SnapGene .dna, feature \(number)\(direction)")
        }
    }

    /// Collects `Feature` elements with their `Segment` and `Q`/`V` children in source order.
    final class FeatureXML: NSObject, XMLParserDelegate {
        struct Feature {
            var attributes: [String: String]
            var segments = [[String: String]]()
            var qualifiers = [(name: String?, values: [[String: String]])]()
            var otherElements = Set<String>()
        }
        var features = [Feature]()
        private var current: Feature?, inQualifier = false

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            switch element {
            case "Feature": current = Feature(attributes: attributes)
            case "Segment" where current != nil: current!.segments.append(attributes)
            case "Q" where current != nil: current!.qualifiers.append((attributes["name"], [])); inQualifier = true
            case "V" where current != nil && inQualifier: current!.qualifiers[current!.qualifiers.count - 1].values.append(attributes)
            default: if current != nil { current!.otherElements.insert(element) }
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            if element == "Q" { inQualifier = false }
            if element == "Feature", let feature = current { features.append(feature); current = nil }
        }
    }
}
