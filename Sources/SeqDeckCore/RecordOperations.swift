import Foundation

/// What Set Topology would do to a record's features (ADR 0002). It never changes coordinates.
public struct TopologyReview: Sendable {
    /// Features that cannot be valid on the new topology: origin sites (`n^1`), in locations or
    /// coordinate qualifiers, which INSDC allows only on circular molecules. Each must be
    /// removed explicitly, or the change cancelled.
    public let blocked: [SequenceFeature]
    /// Joins across the origin. They stay valid INSDC joins of the two ends; show a warning.
    public let originJoins: [SequenceFeature]
}

public enum TopologyChange {
    /// Pure; the review sheet, the repository commit and validation use the engine's rule
    /// (`FeatureTransform.planTopology`). Only circular → linear or unknown blocks anything.
    public static func review(_ content: RecordVersionContent, to topology: Topology) -> TopologyReview {
        let plan = FeatureTransform.planTopology(record: content, to: topology)
        return TopologyReview(blocked: plan.blocked.map(\.before),
                              originJoins: plan.outcomes.filter { $0.effects.contains(.originJoinNowEnds) }.map(\.before))
    }
}

/// Thrown when an operation would have to guess about features (ADR 0002). Nothing was
/// changed; the caller may retry, explicitly removing them.
public struct BlockedFeaturesError: LocalizedError, Sendable {
    public let features: [SequenceFeature]
    /// Why each feature (same order) is blocked.
    public let reasons: [FeatureBlockReason]
    public init(features: [SequenceFeature], reasons: [FeatureBlockReason]) { self.features = features; self.reasons = reasons }
    public var errorDescription: String? {
        let names = features.prefix(5).map { "‘\($0.displayLabel)’ (\($0.type) \($0.rawLocation))" }.joined(separator: ", ")
        let more = features.count > 5 ? " and \(features.count - 5) more" : ""
        return "These features cannot follow this change without guessing: \(names)\(more). Remove them or cancel; nothing was changed."
    }
}

/// Text pasted as a new sequence, parsed exactly as it will be stored. The original bytes
/// are kept byte-exact as the record's import evidence.
public struct PastedText: Sendable {
    public enum Format: String, Sendable { case fasta = "FASTA", genBank = "GenBank", raw = "Plain sequence" }
    public struct Item: Sendable {
        public let name: String
        public let length: Int
        public let topology: Topology
        public let featureCount: Int
    }
    public let format: Format
    public let items: [Item]
    /// Whitespace and digits (such as GenBank line numbers) removed from plain sequence text.
    public let removedWhitespace: Int
    public let removedDigits: Int
    let file: ParsedImportFile

    public static let filename = "Pasted text"
    public static let defaultName = "Pasted sequence"

    /// FASTA (starting with `>`) and GenBank (starting with `LOCUS`) use the import parsers.
    /// Plain text accepts IUPAC DNA letters in either case; whitespace and digits are removed
    /// and counted. Anything else (U, gaps, `*`, punctuation) is refused with its positions:
    /// nothing is coerced.
    public static func parse(_ text: String) throws -> PastedText {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SeqDeckError.message("The pasted text is empty.") }
        let bytes = Data(text.utf8)
        if trimmed.hasPrefix(">") || trimmed.hasPrefix("LOCUS ") {
            let genBank = trimmed.hasPrefix("LOCUS ")
            let sequences = genBank ? try GenBank.parse(text) : try FASTA.parse(text).map {
                ImportedSequence(name: $0.name, header: $0.header, bases: $0.bases, topology: .unknown, metadata: nil, features: [])
            }
            return PastedText(format: genBank ? .genBank : .fasta, items: sequences.map(Self.item), removedWhitespace: 0, removedDigits: 0,
                              file: ParsedImportFile(filename: filename, bytes: bytes, format: genBank ? .genBank : .fasta, sequences: sequences))
        }
        let alphabet = Set("ACGTRYSWKMBDHVN".utf8)
        var bases = [UInt8](), whitespace = 0, digits = 0, invalid = [String]()
        for (offset, character) in text.enumerated() {
            if character.isWhitespace { whitespace += 1; continue }
            if character.isASCII, character.isNumber { digits += 1; continue }
            if let ascii = character.asciiValue, alphabet.contains(ascii & ~0x20) { bases.append(ascii & ~0x20); continue }
            invalid.append("‘\(character)’ at \(offset + 1)")
        }
        guard invalid.isEmpty else {
            let more = invalid.count > 5 ? " and \(invalid.count - 5) more" : ""
            throw SeqDeckError.message("The pasted text has characters that are not DNA: \(invalid.prefix(5).joined(separator: ", "))\(more). Use IUPAC DNA letters ACGTRYSWKMBDHVN; RNA, gaps and protein symbols are not accepted.")
        }
        guard !bases.isEmpty else { throw SeqDeckError.message("The pasted text contains no DNA.") }
        let sequence = ImportedSequence(name: defaultName, header: "", bases: String(decoding: bases, as: UTF8.self), topology: .unknown, metadata: nil, features: [])
        // Plain text, like FASTA, establishes no topology and takes a declared one.
        return PastedText(format: .raw, items: [item(sequence)], removedWhitespace: whitespace, removedDigits: digits,
                          file: ParsedImportFile(filename: filename, bytes: bytes, format: .fasta, sequences: [sequence]))
    }

    private static func item(_ sequence: ImportedSequence) -> Item {
        Item(name: sequence.name, length: sequence.bases.utf8.count, topology: sequence.topology, featureCount: sequence.features.count)
    }
}

/// An immutable record of where a record came from (schema 4 `record_links`).
public struct RecordLink: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case duplicate, bundleImport = "bundle_import", backupRestore = "backup_restore" }
    public let id: String
    public let recordID: String
    /// The record's version 1, which the link describes.
    public let versionID: String
    public let kind: Kind
    public let sourceLibraryID: String?
    public let sourceRecordID: String
    public let sourceVersionID: String
    public let sourceContentSHA256: String
    /// The bundle or backup file, when the source was one.
    public let sourceFileSHA256: String?
    public let createdAt: String

    struct Draft {
        let kind: Kind
        let sourceLibraryID: String?
        let sourceRecordID: String
        let sourceVersionID: String
        let sourceContentSHA256: String
        let sourceFileSHA256: String?
    }
}

extension LibraryChange {
    /// Undo of a record-creating operation (duplicate, paste, import) moves the new records to
    /// Trash, keeping any Scratchpad membership; Redo restores them. Pass their current placements.
    public static func creation(_ name: String, placements: [RecordPlacement]) -> LibraryChange {
        LibraryChange(name: name, before: placements.map { var placement = $0; placement.trashed = true; return placement }, after: placements)
    }
    public static let duplicateTitle = "Duplicate", pasteTitle = "New Sequence from Paste", discardScratchpadTitle = "Discard Scratchpad"
}

extension Repository {
    /// One content operation on a live record: checks the expected head inside BEGIN IMMEDIATE,
    /// appends exactly one version (none when `build` returns nil) and makes it one undo step.
    func commitContentOperation(recordID: String, expectedCurrentVersionID: String, name: String,
                                build: (RecordVersion) throws -> (content: RecordVersionContent, kind: RecordVersionKind, operation: VersionOperation?)?) throws -> String? {
        try annotationTransaction {
            try checkExternalAnnotationWrites()
            let current = try checkedCurrentVersion(recordID: recordID, expectedID: expectedCurrentVersionID)
            guard let change = try build(current) else { return nil }
            let version = try commitVersion(current: current, content: change.content, kind: change.kind, operation: change.operation)
            remember(recordID: recordID, before: current.id, after: version.id, name: name)
            return version.id
        }
    }

    /// Saves free-text notes as a `notes` version. Text is kept exactly as entered (newlines
    /// included); NUL is refused, and empty text clears the notes. Returns the new version, or
    /// nil when the notes are unchanged.
    @discardableResult public func setNotes(recordID: String, notes: String?, expectedCurrentVersionID: String) throws -> String? {
        let notes = notes?.isEmpty == false ? notes : nil
        guard VersionStorage.validNotes(notes) else { throw SeqDeckError.message("Notes cannot contain NUL characters. Nothing was saved.") }
        return try commitContentOperation(recordID: recordID, expectedCurrentVersionID: expectedCurrentVersionID, name: "Edit Notes") { current in
            guard current.content.notes != notes else { return nil }
            return (current.content.replacing(notes: .some(notes)), .notes, nil)
        }
    }

    /// Declares the topology as a `set_topology` version. Coordinates never change (ADR 0002).
    /// Origin sites cannot stay on non-circular DNA: unless every blocked feature is listed in
    /// `removing`, this throws `BlockedFeaturesError` and changes nothing. Only blocked features
    /// may be removed. Returns the new version, or nil when the topology is unchanged.
    @discardableResult public func setTopology(recordID: String, to topology: Topology, expectedCurrentVersionID: String,
                                               removing: Set<String> = []) throws -> String? {
        try commitContentOperation(recordID: recordID, expectedCurrentVersionID: expectedCurrentVersionID, name: "Set Topology") { current in
            let content = current.content
            guard content.topology != topology else { return nil }
            let review = FeatureTransform.planTopology(record: content, to: topology)
            guard removing.isSubset(of: review.blocked.map(\.id)) else {
                throw SeqDeckError.message("Only features blocked by the new topology can be removed with it. Nothing was changed.")
            }
            let remaining = review.blocked.filter { !removing.contains($0.id) }
            guard remaining.isEmpty else {
                throw BlockedFeaturesError(features: remaining.map(\.before), reasons: remaining.map { $0.blockReason ?? .unverifiable })
            }
            let plan = FeatureTransform.planTopology(record: content, to: topology, options: EditOptions(removedFeatureIDs: removing))
            let removed = content.features.filter { removing.contains($0.id) }.map(\.id)
            return (try plan.apply(), .setTopology, .setTopology(TopologyOperation(from: content.topology, to: topology, removedFeatureIDs: removed)))
        }
    }

    /// A new record whose version 1 (`duplicate`) copies `versionID` (default: the current
    /// version) of record `id`: DNA, topology, metadata, notes and features with new feature IDs.
    /// It shares the source's `import_id`, so the one immutable original import stays the evidence
    /// for both, and a `duplicate` link names the source record and version. Undo moves it to Trash.
    @discardableResult public func duplicateRecord(id: String, versionID: String? = nil, name: String, folderID: String?, scratch: Bool = false) throws -> String {
        let name = try Self.validName(name)
        guard !scratch || folderID == nil else { throw SeqDeckError.message("Scratchpad records are not in a folder. Nothing was created.") }
        return try db.transaction {
            try requireFolder(folderID)
            let head = try VersionStorage.current(db, recordID: id)
            let source = try versionID.map { try VersionStorage.load(db, versionID: $0) } ?? head
            guard source.recordID == id, let row = try db.query("SELECT import_id FROM records WHERE id = ?", [.text(id)]).first else {
                throw SeqDeckError.message("The version belongs to another record. Nothing was created.")
            }
            var featureIDs = [String: String]()
            let features = source.content.features.map { feature -> SequenceFeature in
                let newID = UUID().uuidString
                featureIDs[newID] = feature.id
                return SequenceFeature(id: newID, ordinal: feature.ordinal, type: feature.type, label: feature.label, rawLocation: feature.rawLocation,
                                       location: feature.location, qualifiers: feature.qualifiers, provenance: feature.provenance)
            }
            let library = try libraryIdentityID()
            let copy = SourceCopy(sourceLibraryID: library, sourceRecordID: id, sourceVersionID: source.id, sourceContentSHA256: source.contentSHA256,
                                  sourceName: source.content.name, featureIDs: featureIDs)
            let newID = UUID().uuidString
            _ = try insertRecord(id: newID, importID: row.string("import_id"), folderID: folderID, createdAt: Self.now(),
                                 content: source.content.replacing(name: name, features: features), kind: .duplicate, operation: .duplicate(copy),
                                 link: RecordLink.Draft(kind: .duplicate, sourceLibraryID: library, sourceRecordID: id, sourceVersionID: source.id,
                                                        sourceContentSHA256: source.contentSHA256, sourceFileSHA256: nil),
                                 scratch: scratch)
            return newID
        }
    }

    /// New Sequence from Paste: one `import` version per sequence, and one `imports` row named
    /// "Pasted text" holding the exact UTF-8 bytes. `name` renames a single pasted sequence (plain
    /// text defaults to "Pasted sequence"). `declaredTopology` applies to FASTA and plain text;
    /// GenBank keeps its LOCUS topology. Undo moves the records to Trash.
    @discardableResult public func createRecords(pasted: PastedText, name: String? = nil, declaredTopology: Topology? = nil,
                                                 folderID: String?, scratch: Bool = false) throws -> [String] {
        var file = pasted.file
        if let name {
            guard file.sequences.count == 1 else { throw SeqDeckError.message("A name applies to a single pasted sequence. Nothing was created.") }
            let sequence = file.sequences[0]
            file = ParsedImportFile(filename: file.filename, bytes: file.bytes, format: file.format, sequences: [
                ImportedSequence(name: try Self.validName(name), header: sequence.header, bases: sequence.bases, topology: sequence.topology,
                                 metadata: sequence.metadata, features: sequence.features, warnings: sequence.warnings)
            ])
        }
        if pasted.format == .genBank, let declaredTopology, declaredTopology != .unknown {
            throw SeqDeckError.message("GenBank text keeps the topology of its LOCUS line. Nothing was created.")
        }
        return try insertImports([file], folderID: folderID, skipping: [], declaredTopology: declaredTopology, scratch: scratch, source: .pastedText)
    }

    @discardableResult public func createRecords(pastedText: String, name: String? = nil, declaredTopology: Topology? = nil,
                                                 folderID: String?, scratch: Bool = false) throws -> [String] {
        try createRecords(pasted: PastedText.parse(pastedText), name: name, declaredTopology: declaredTopology, folderID: folderID, scratch: scratch)
    }

    /// Moves every live Scratchpad record to Trash in one transaction, keeping membership so
    /// Restore returns it to the Scratchpad. `ids` are the records the user confirmed; if the
    /// Scratchpad changed since, nothing is discarded. Returns the change for library Undo.
    @discardableResult public func discardScratchpad(expecting ids: [String]) throws -> LibraryChange {
        let before: [RecordPlacement] = try db.transaction {
            let live = try db.query("SELECT r.id FROM records r JOIN scratch_records s ON s.record_id = r.id WHERE r.deleted_at IS NULL").map { $0.string("id") }
            guard Set(live) == Set(ids), live.count == ids.count else {
                throw SeqDeckError.message("The Scratchpad changed since you confirmed. Review it and try again; nothing was discarded.")
            }
            let placements = try recordPlacements(ids: ids)
            let timestamp = Self.now()
            for id in ids { try db.execute("UPDATE records SET deleted_at = ? WHERE id = ?", [.text(timestamp), .text(id)]) }
            return placements
        }
        for id in ids { discardAnnotationHistory(recordID: id) }
        return LibraryChange(name: LibraryChange.discardScratchpadTitle, before: before,
                             after: before.map { var placement = $0; placement.trashed = true; return placement })
    }

    /// The origin links of a record (empty for imported records).
    public func recordLinks(recordID: String) throws -> [RecordLink] {
        try db.query("SELECT * FROM record_links WHERE record_id = ? ORDER BY created_at, id", [.text(recordID)]).compactMap { row in
            guard let kind = RecordLink.Kind(rawValue: row.string("kind")) else { return nil }
            return RecordLink(id: row.string("id"), recordID: recordID, versionID: row.string("version_id"), kind: kind,
                              sourceLibraryID: row.optionalString("source_library_id"), sourceRecordID: row.string("source_record_id"),
                              sourceVersionID: row.string("source_version_id"), sourceContentSHA256: row.string("source_content_sha256"),
                              sourceFileSHA256: row.optionalString("source_file_sha256"), createdAt: row.string("created_at"))
        }
    }

    /// The verified operation record of a version, or nil when its kind has none.
    public func versionOperation(versionID: String) throws -> VersionOperation? {
        try db.readSnapshot {
            let version = try VersionStorage.load(db, versionID: versionID)
            return try VersionOperations.load(db, versionID: versionID, kind: version.kind)
        }
    }

    /// This library's identity (informational; record and version UUIDs remain the keys).
    public func libraryIdentity() throws -> String { try libraryIdentityID() }

    func libraryIdentityID() throws -> String {
        guard let id = try db.query("SELECT id FROM library_identity WHERE singleton = 1").first?.string("id") else {
            throw SeqDeckError.message("The library identity is missing.")
        }
        return id
    }
}
