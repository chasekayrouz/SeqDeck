import Foundation

/// One in-memory record and its immutable input. Siblings from one file share its bytes and
/// source identity, while their record snapshots can be edited and promoted independently.
public struct ScratchSequence: Sendable {
    private let source: ParsedImportFile
    fileprivate let sourceID: String
    fileprivate let origin: ImportOrigin.Source
    public let index: Int
    public let record: DNARecord

    public var count: Int { source.sequences.count }
    public var filename: String { source.filename }
    public var format: ImportFormat { source.format }
    public var isFile: Bool { origin == .file }
    public var takesDeclaredTopology: Bool { format == .fasta }
    public var originalFeatures: [SequenceFeature] { source.sequences[index].features }
    public var warnings: [String] { source.sequences[index].warnings }

    public static func read(_ url: URL, idPrefix: String) throws -> [ScratchSequence] {
        let file = try ParsedImportFile.read(url)
        let sourceID = UUID().uuidString
        return try file.sequences.indices.map {
            try Self(file: file, sourceID: sourceID, origin: .file, index: $0,
                     id: idPrefix + UUID().uuidString, name: nil, topology: .unknown)
        }
    }

    fileprivate init(file: ParsedImportFile, sourceID: String, origin: ImportOrigin.Source, index: Int,
                     id: String, name: String?, topology: Topology) throws {
        source = file
        self.sourceID = sourceID
        self.origin = origin
        self.index = index
        let sequence = file.sequences[index]
        guard file.format == .fasta || topology == .unknown || topology == sequence.topology else {
            throw SeqDeckError.message("This sequence keeps the topology declared in its source.")
        }
        let topology = file.format == .fasta ? topology : sequence.topology
        let name = try name.map(Repository.validName) ?? sequence.name
        let summary = RecordSummary(id: id, folderID: nil, name: name, folderPath: "", length: sequence.bases.utf8.count,
                                    sourceName: file.filename, importedAt: "", deletedAt: nil, currentVersionID: "",
                                    topology: topology, featureCount: sequence.features.count,
                                    definition: sequence.metadata?.definition ?? "")
        record = DNARecord(summary: summary, bases: sequence.bases, originalHeader: sequence.header,
                           sha256: Repository.digest(Data(sequence.bases.utf8)), topology: topology,
                           metadata: sequence.metadata, features: sequence.features)
    }

    private init(_ scratch: Self, name: String, topology: Topology, features: [SequenceFeature]) {
        source = scratch.source
        sourceID = scratch.sourceID
        origin = scratch.origin
        index = scratch.index
        let old = scratch.record
        let summary = RecordSummary(id: old.id, folderID: nil, name: name, folderPath: "", length: old.summary.length,
                                    sourceName: scratch.filename, importedAt: "", deletedAt: nil, currentVersionID: "",
                                    topology: topology, featureCount: features.count, definition: old.summary.definition)
        record = DNARecord(summary: summary, bases: old.bases, originalHeader: old.originalHeader,
                           sha256: old.sha256, topology: topology, metadata: old.metadata, features: features)
    }

    public func updating(name: String? = nil, topology: Topology? = nil) throws -> Self {
        let topology = topology ?? record.topology
        if topology != record.topology {
            guard takesDeclaredTopology, record.features.isEmpty else {
                throw SeqDeckError.message("Topology can be declared for a FASTA or plain sequence scratch tab before adding annotations.")
            }
        }
        return try Self(self, name: name.map(Repository.validName) ?? record.summary.name, topology: topology, features: record.features)
    }

    public func editingAnnotations(_ features: [SequenceFeature]) throws -> Self {
        try Self(self, name: record.summary.name, topology: record.topology,
                 features: AnnotationForms.reconcile(features, record: record))
    }

    /// Called within the promotion transaction. A previously promoted sibling may already own
    /// the import row. A restore to before that save simply recreates the row.
    fileprivate func storeSource(in db: SQLite, timestamp: String) throws {
        let checksum = Repository.digest(source.bytes)
        if let row = try db.query("SELECT filename, sha256, original_bytes FROM imports WHERE id = ?", [.text(sourceID)]).first {
            guard row.string("filename") == filename, row.string("sha256") == checksum,
                  case .blob(let bytes) = row["original_bytes"], bytes == source.bytes else {
                throw SeqDeckError.message("The retained source differs from the scratch input.")
            }
            return
        }
        try db.execute("INSERT INTO imports VALUES (?, ?, ?, ?, ?)",
                       [.text(sourceID), .text(filename), .blob(source.bytes), .text(checksum), .text(timestamp)])
    }
}

extension PastedText {
    public var takesDeclaredTopology: Bool { format != .genBank }

    public func scratchSequence(id: String, name: String?, declaredTopology: Topology) throws -> ScratchSequence {
        guard file.sequences.count == 1 else {
            throw SeqDeckError.message("A scratch tab holds one sequence; this text has \(file.sequences.count). Save it to the library or the Scratchpad instead.")
        }
        return try ScratchSequence(file: file, sourceID: UUID().uuidString, origin: .pastedText, index: 0,
                                   id: id, name: name, topology: declaredTopology)
    }

    public func unsavedRecord(id: String, name: String?, declaredTopology: Topology) throws -> DNARecord {
        try scratchSequence(id: id, name: name, declaredTopology: declaredTopology).record
    }
}

extension Repository {
    /// Promote the reviewed snapshots in one transaction. Retain the parsed annotation
    /// baseline and, when edited, one annotation version with the final features.
    public func promoteScratch(_ sequences: [ScratchSequence], folderID: String?, scratch: Bool) throws -> [DNARecord] {
        guard !scratch || folderID == nil else {
            throw SeqDeckError.message("Scratchpad records are not in a folder.")
        }
        guard Set(sequences.map { $0.record.id }).count == sequences.count else {
            throw SeqDeckError.message("The same scratch tab was selected more than once.")
        }
        return try db.transaction {
            try requireFolder(folderID)
            let timestamp = Self.now()
            var storedSources = Set<String>()
            return try sequences.map { sequence in
                if storedSources.insert(sequence.sourceID).inserted { try sequence.storeSource(in: db, timestamp: timestamp) }
                let reviewed = sequence.record
                let baseline = RecordVersionContent(name: reviewed.summary.name, originalHeader: reviewed.originalHeader, bases: reviewed.bases,
                                                    topology: reviewed.topology, metadata: reviewed.metadata,
                                                    features: sequence.originalFeatures, notes: nil)
                let declared = sequence.takesDeclaredTopology && reviewed.topology != .unknown ? reviewed.topology : nil
                let origin = ImportOrigin(source: sequence.origin, declaredTopology: declared)
                let id = UUID().uuidString
                let initial = try insertRecord(id: id, importID: sequence.sourceID, folderID: folderID, createdAt: timestamp,
                                               content: baseline, kind: .imported, operation: .imported(origin), scratch: scratch)
                if reviewed.features != baseline.features {
                    _ = try commitVersion(current: initial, content: baseline.replacing(features: reviewed.features), kind: .annotation)
                }
                return try record(id: id)
            }
        }
    }
}
