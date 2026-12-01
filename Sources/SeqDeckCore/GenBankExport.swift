import Foundation
import Darwin
import CryptoKit

public enum GenBankExport {
    /// `identity` (ADR 0002, Consequences) replaces the metadata's ACCESSION and VERSION; a `derivedFrom`
    /// is recorded in the SeqDeck names comment. Without it the metadata is written as stored.
    public static func encode(_ record:DNARecord, identity:GenBankIdentity? = nil) throws -> Data {
        func safe(_ value:String) throws -> String {
            guard !value.unicodeScalars.contains(where:{$0.value < 32}) else {throw SeqDeckError.message("GenBank export cannot represent control characters in metadata or qualifiers.")};return value
        }
        func locationSupported(_ location:FeatureLocation) -> Bool {
            switch location {
            case .unresolved(let text):
                return text.range(of:"^[A-Za-z][A-Za-z0-9_.]*:[<>]?[0-9]+(\\.\\.[<>]?[0-9]+)?$",options:.regularExpression) != nil
            case .join(let parts),.order(let parts):return parts.allSatisfy(locationSupported)
            case .complement(let inner):return locationSupported(inner)
            default:return true
            }
        }
        func key(_ value:String)->Bool { !value.isEmpty && value.utf8.allSatisfy { "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-'".utf8.contains($0) } }
        // Preserve the modeled locus independently from the current repository label.
        let originalLocus=record.metadata?.locus ?? record.summary.name
        _ = try safe(originalLocus)
        // Keep fixed positions for readers that lose topology on extended, undated LOCUS lines.
        // The alias is an export token, never a repository identity or fabricated accession.
        let needsAlias = originalLocus.isEmpty || !originalLocus.utf8.allSatisfy { (33...126).contains($0) }
            || originalLocus.count + String(record.bases.count).count + 1 > 28
        let locus = needsAlias ? GenBankNames.alias(originalLocus) : originalLocus
        let topology=record.topology == .unknown ? "" : record.topology.rawValue
        let nameLength=locus + String(repeating:" ",count:28-locus.count-String(record.bases.count).count) + String(record.bases.count)
        var output="LOCUS       " + nameLength + " bp    DNA     " + topology.padding(toLength:8,withPad:" ",startingAt:0) + String(repeating:" ",count:15) + "\n"
        if let metadata=record.metadata {
            for (k,value) in [("DEFINITION",metadata.definition),("ACCESSION",identity?.accession ?? metadata.accession),("VERSION",identity?.version ?? metadata.version)] where !value.isEmpty {
                output += k.padding(toLength:12,withPad:" ",startingAt:0) + (try safe(value)) + "\n"
            }
        }
        _ = try safe(record.summary.name)
        if needsAlias || identity?.derivedFrom != nil {
            output += try GenBankNames.comment(name: record.summary.name, locus: originalLocus, derivedFrom: identity?.derivedFrom.map(safe))
        } else {
            output += "COMMENT     SeqDeck record name: " + record.summary.name + "\n"
        }
        output += "FEATURES             Location/Qualifiers\n"
        for feature in record.features {
            guard key(feature.type),feature.type.count <= 15,locationSupported(feature.location),
                  try LocationParser.parse(feature.rawLocation,length:record.bases.count) == feature.location else {
                throw SeqDeckError.message("Cannot safely export location/type for ‘\(feature.displayLabel)’ (\(feature.rawLocation)). The annotation and original source remain intact.")
            }
            if feature.type == "CDS" {
                guard feature.values("translation").count <= 1,feature.values("codon_start").count <= 1,feature.values("transl_table").count <= 1,
                      ["1","2","3"].contains(feature.values("codon_start").first ?? "1"),
                      (Int(feature.values("transl_table").first ?? "1") ?? 0) > 0 else {
                    throw SeqDeckError.message("Ambiguous or invalid CDS frame/code/translation qualifiers in ‘\(feature.displayLabel)’ prevent faithful export.")
                }
            }
            if let translation=Translation.evaluate(feature,bases:record.bases),translation.disagrees {
                throw SeqDeckError.message("‘\(feature.displayLabel)’ has a /translation that disagrees with DNA. Edit it and choose Refresh translation before exporting; the previous value will be retained as a note.")
            }
            output += "     " + feature.type.padding(toLength:16,withPad:" ",startingAt:0) + (try safe(feature.rawLocation)) + "\n"
            var qualifiers=feature.qualifiers
            if !qualifiers.contains(where:{$0.key == "label"}),feature.displayLabel != SequenceFeature.preferredLabel(type:feature.type,qualifiers:qualifiers) {
                qualifiers.append(AnnotationForms.qualifier("label",feature.displayLabel))
            }
            for qualifier in qualifiers {
                guard key(qualifier.key) else {throw SeqDeckError.message("Cannot safely serialize qualifier key /\(qualifier.key).")}
                var line="/"+qualifier.key
                if let value=qualifier.value {line += "=\"" + (try safe(value)).replacingOccurrences(of:"\"",with:"\"\"") + "\""}
                // Wrap only at a single space so GenBank continuation folding is lossless.
                while line.count > 58 {
                    let chars=Array(line)
                    guard let split=(1..<min(58,chars.count-1)).reversed().first(where:{chars[$0] == " " && chars[$0-1] != " " && chars[$0+1] != " "}) else {break}
                    output += String(repeating:" ",count:21)+String(chars[..<split])+"\n"
                    line=String(chars[(split+1)...])
                }
                output += String(repeating:" ",count:21)+line+"\n"
            }
        }
        output += "ORIGIN\n"
        let bytes=Array(record.bases.lowercased().utf8)
        for start in stride(from:0,to:bytes.count,by:60) {
            let words=stride(from:start,to:min(start+60,bytes.count),by:10).map {String(decoding:bytes[$0..<min($0+10,bytes.count)],as:UTF8.self)}
            output += String(format:"%9d",start+1)+" "+words.joined(separator:" ")+"\n"
        }
        output += "//\n"
        return Data(output.utf8)
    }
}

/// Stage beside the destination and publish atomically. Never truncate the existing file.
public enum SafeExport {
    /// Exports never land inside the library folder, where the live database, its WAL,
    /// workspace and backups live. Symlinks are resolved before comparison.
    public static func validate(_ destination: URL, protectedDirectory: URL) throws {
        func resolved(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        let directory = resolved(protectedDirectory)
        let parent = resolved(destination.deletingLastPathComponent())
        let target = parent + "/" + destination.lastPathComponent
        guard parent != directory, !parent.hasPrefix(directory + "/"), target != directory else {
            throw SeqDeckError.message("Exports cannot be saved inside the SeqDeck library folder. Choose another location.")
        }
    }
    public static func write(_ bytes: Data, to destination: URL, protecting protectedDirectory: URL) throws {
        try validate(destination, protectedDirectory: protectedDirectory)
        try write(bytes, to: destination)
    }
    public static func write(_ bytes:Data,to destination:URL) throws {
        let fm=FileManager.default
        let staging=destination.deletingLastPathComponent().appendingPathComponent(".seqdeck-export-\(UUID().uuidString)")
        try bytes.write(to:staging,options:.withoutOverwriting)
        defer {try? fm.removeItem(at:staging)}
        let result=staging.path.withCString { from in destination.path.withCString { to in Darwin.rename(from,to) } }
        guard result == 0 else {throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno))}
    }
}
extension Repository {
    /// The current record, labelled under ADR 0002's export rule (`genBankIdentity(recordID:)`); the bytes of `genbankExport(recordID:)`.
    public func genbank(recordID:String) throws -> Data { try genbankExport(recordID:recordID).data }
    /// The current record's name and GenBank bytes, read from one version.
    public func genbankExport(recordID:String) throws -> (name:String,data:Data) {
        try db.readSnapshot {
            let current=try record(id:recordID)
            return (current.summary.name,try GenBankExport.encode(current,identity:genBankIdentity(for:current)))
        }
    }
}

/// Versioned, human-readable structured comment. JSON strings preserve spaces and escaping.
/// This is an interchange convention; the database model and source bytes do not change.
enum GenBankNames {
    static let start = "##SeqDeck-Names-START##"
    static let end = "##SeqDeck-Names-END##"
    static func alias(_ locus: String) -> String {
        "SeqDeck_" + SHA256.hash(data: Data(locus.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }
    /// `derivedFrom` (ADR 0002, Consequences) adds a `Derived from` field; readers ignore fields they do not know.
    static func comment(name: String, locus: String, derivedFrom: String? = nil) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        func quoted(_ value: String) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
        return "COMMENT     \(start)\n"
            + "            Version :: 1\n"
            + "            Record name :: \(try quoted(name))\n"
            + "            Full locus :: \(try quoted(locus))\n"
            + (try derivedFrom.map { "            Derived from :: \(try quoted($0))\n" } ?? "")
            + "            \(end)\n"
    }
    static func decode(_ lines: [String]) throws -> (name: String, locus: String)? {
        guard let begin = lines.firstIndex(of: start) else { return nil }
        guard let finish = lines[(begin + 1)...].firstIndex(of: end),
              lines.filter({ $0 == start }).count == 1 else { throw SeqDeckError.message("Malformed SeqDeck names comment.") }
        var fields = [String: String]()
        for line in lines[(begin + 1)..<finish] {
            guard let separator = line.range(of: " :: ") else { throw SeqDeckError.message("Malformed SeqDeck names field.") }
            let key = String(line[..<separator.lowerBound])
            guard fields[key] == nil else { throw SeqDeckError.message("Duplicate SeqDeck names field.") }
            fields[key] = String(line[separator.upperBound...])
        }
        guard fields["Version"] == "1", let name = fields["Record name"], let locus = fields["Full locus"] else {
            throw SeqDeckError.message("Unsupported SeqDeck names comment version or missing names.")
        }
        let decoder = JSONDecoder()
        return (try decoder.decode(String.self, from: Data(name.utf8)), try decoder.decode(String.self, from: Data(locus.utf8)))
    }
}
