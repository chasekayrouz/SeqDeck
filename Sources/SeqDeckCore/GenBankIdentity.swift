import Foundation

/// The public identity a GenBank export may claim (ADR 0002, Consequences). Stored metadata
/// keeps ACCESSION and VERSION unchanged; only what an export writes depends on the DNA.
public struct GenBankIdentity: Equatable, Sendable {
    public let accession: String
    public let version: String
    /// The identity the DNA was derived from (`accession.version`, else the accession), when
    /// DNA operations changed it since import; nil otherwise.
    public let derivedFrom: String?

    public init(accession: String, version: String, derivedFrom: String?) {
        self.accession = accession; self.version = version; self.derivedFrom = derivedFrom
    }

    /// Unchanged DNA keeps the metadata's ACCESSION and VERSION. Once DNA operations changed the
    /// DNA, both are left blank, so a modified sequence never claims a public accession, and the
    /// original is named as "derived from". Only the first word of each value is used, so a
    /// legacy `VERSION  L09137.2  GI:…` line yields `L09137.2`.
    public static func resolve(_ metadata: RecordMetadata?, dnaChanged: Bool) -> GenBankIdentity {
        let accession = metadata?.accession ?? "", version = metadata?.version ?? ""
        guard dnaChanged else { return GenBankIdentity(accession: accession, version: version, derivedFrom: nil) }
        func first(_ text: String) -> String? { text.split(whereSeparator: \.isWhitespace).first.map(String.init) }
        return GenBankIdentity(accession: "", version: "", derivedFrom: first(version) ?? first(accession))
    }
}

extension Repository {
    /// Whether the record's current DNA differs from its original import. When the original
    /// version is absent, retained source bytes can establish the import's DNA. An ambiguous
    /// source is treated conservatively as changed for export.
    public func dnaChangedSinceImport(recordID: String) throws -> Bool {
        try db.readSnapshot {
            let current = try record(id: recordID)
            return try current.sha256 != importedDNAChecksum(for: current)
        }
    }

    /// What a current-record GenBank export of `recordID` may claim (ADR 0002, Consequences).
    public func genBankIdentity(recordID: String) throws -> GenBankIdentity {
        try db.readSnapshot { try genBankIdentity(for: record(id: recordID)) }
    }

    /// What an export of `record`, a stored version of it captured at any time (a historical
    /// one included), may claim (ADR 0002, Consequences). It describes exactly that version's DNA and
    /// metadata, whatever the head is now. It is refused unless `record.versionID` is a version of
    /// `record.id` with the same DNA checksum, bases, metadata and original header.
    public func genBankIdentity(of record: DNARecord) throws -> GenBankIdentity {
        try db.readSnapshot {
            let stored = try VersionStorage.load(db, versionID: record.versionID)
            guard stored.recordID == record.id, stored.sha256 == record.sha256, stored.content.bases == record.bases,
                  stored.content.metadata == record.metadata, stored.content.originalHeader == record.originalHeader else {
                throw SeqDeckError.message(VersionStorage.missingVersion)
            }
            return try genBankIdentity(for: record)
        }
    }

    func genBankIdentity(for record: DNARecord) throws -> GenBankIdentity {
        let identity = GenBankIdentity.resolve(record.metadata, dnaChanged: true)
        guard identity.derivedFrom != nil, try record.sha256 == importedDNAChecksum(for: record) else { return identity }
        return GenBankIdentity.resolve(record.metadata, dnaChanged: false)
    }

    /// The DNA checksum of the version that started the record's lineage.
    private func importedDNAChecksum(for record: DNARecord) throws -> String? {
        var id = record.id, seen = Set<String>()
        while seen.insert(id).inserted {
            guard let first = try db.query("SELECT kind, sha256 FROM record_versions WHERE record_id = ? AND number = 1", [.text(id)]).first else {
                throw SeqDeckError.message("This record no longer exists.")
            }
            switch first.string("kind") {
            case RecordVersionKind.bundleImport.rawValue:
                return try retainedDNAChecksum(for: record)
            case RecordVersionKind.duplicate.rawValue:
                guard let source = try db.query("""
                    SELECT v.record_id FROM record_links l JOIN record_versions v
                    ON v.id = l.source_version_id AND v.record_id = l.source_record_id
                    WHERE l.record_id = ? AND l.kind = 'duplicate'
                    """, [.text(id)]).first?.string("record_id") else { return try retainedDNAChecksum(for: record) }
                id = source
            default:
                return first.string("sha256")
            }
        }
        throw SeqDeckError.message("The record's duplicate links form a cycle.")
    }

    private func retainedDNAChecksum(for record: DNARecord) throws -> String? {
        let source = try originalSource(recordID: record.id)
        let sequences: [ImportedSequence]
        if source.filename == PastedText.filename, let text = String(data: source.bytes, encoding: .utf8),
           let pasted = try? PastedText.parse(text) {
            sequences = pasted.file.sequences
        } else {
            sequences = (try? ParsedImportFile.parse(source.bytes, filename: source.filename))?.sequences ?? []
        }
        let matches = sequences.filter { $0.header == record.originalHeader && $0.metadata == record.metadata }
        guard let bases = matches.first?.bases, matches.allSatisfy({ $0.bases == bases }) else { return nil }
        return Self.digest(Data(bases.utf8))
    }
}
