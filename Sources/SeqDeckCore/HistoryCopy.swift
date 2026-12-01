import Foundation

/// Copies record histories from another SeqDeck database (a frozen `.seqdeck` bundle or a
/// frozen, upgraded backup) into this library as NEW records. Every identity is new: records,
/// versions, features (one consistent map per record across its whole history), original
/// imports and links. Every reference inside the copied rows is remapped to match, including
/// the operation records (paste sources and carried features, accepted-change reference
/// versions, undo and redo steps, removed and extended features) and `restore` origins.
/// Content is unchanged apart from feature IDs, so content checksums are recomputed.
enum HistoryCopy {
    enum Kind {
        /// Version 1 becomes a `bundle_import` copy of the first copied version, with its link.
        case bundle
        /// Version 1 keeps its kind and operation; the record gains a `backup_restore` link.
        case backup
    }

    struct Record {
        let id: String
        let importID: String
        /// The versions to copy, in order; the first becomes version 1.
        let versionIDs: [String]
    }

    struct Source {
        let db: SQLite
        let kind: Kind
        /// The source library's identity, when known (bundles, schema 4 backups).
        let libraryID: String?
        let fileSHA256: String
        let records: [Record]
    }

    /// Old → new identities for one copy. Records and versions are assigned up front; feature
    /// IDs are assigned on first sight per source record, so every version agrees.
    final class Identities {
        private(set) var records = [String: String](), versions = [String: String]()
        private var features = [String: [String: String]]()
        /// Copied version → its source record.
        private(set) var owners = [String: String]()

        init(_ records: [Record]) {
            for record in records {
                self.records[record.id] = UUID().uuidString
                for version in record.versionIDs { versions[version] = UUID().uuidString; owners[version] = record.id }
            }
        }

        func version(_ id: String) throws -> String {
            guard let new = versions[id] else {
                throw SeqDeckError.message("A copied history refers to a version it does not contain. Nothing was changed.")
            }
            return new
        }

        func feature(_ id: String, of record: String) -> String {
            if let new = features[record]?[id] { return new }
            let new = UUID().uuidString
            features[record, default: [:]][id] = new
            return new
        }

        func content(_ content: RecordVersionContent, of record: String) -> RecordVersionContent {
            content.replacing(features: content.features.map { $0.replacing(id: feature($0.id, of: record)) })
        }

        /// The operation record with every reference remapped. A paste whose source version is
        /// copied too points at the copy (with its new checksum); any other paste source stays as
        /// it was and is named as foreign, from `library`.
        func operation(_ operation: VersionOperation, of record: String, library: String?, checksums: [String: String]) throws -> VersionOperation {
            let feature = { (id: String) in self.feature(id, of: record) }
            switch operation {
            case .imported: return operation
            case .duplicate(let copy): return .duplicate(copy.mappingFeatures(feature))
            case .bundleImport(let copy): return .bundleImport(copy.mappingFeatures(feature))
            case .setTopology(let change):
                return .setTopology(TopologyOperation(from: change.from, to: change.to, removedFeatureIDs: change.removedFeatureIDs.map(feature)))
            case .undo(let step): return .undo(try step.mapping(version))
            case .redo(let step): return .redo(try step.mapping(version))
            case .dnaChange(let change):
                let options = EditOptions(extensions: Set(change.options.extensions.map { FeatureExtension(step: $0.step, featureID: feature($0.featureID)) }),
                                          removedFeatureIDs: Set(change.options.removedFeatureIDs.map(feature)))
                var paste = change.paste
                if let original = change.paste {
                    if original.sourceLibraryID == nil, let owner = owners[original.sourceVersionID], owner == original.sourceRecordID,
                       let checksum = checksums[original.sourceVersionID] {
                        paste = PasteRecord(sourceLibraryID: nil, sourceRecordID: records[owner]!, sourceVersionID: try version(original.sourceVersionID),
                                            sourceContentSHA256: checksum, sourceStart: original.sourceStart, sourceCount: original.sourceCount,
                                            options: original.options, insertionBond: original.insertionBond, targetStart: original.targetStart,
                                            targetCount: original.targetCount,
                                            carried: original.carried.map { .init(feature: feature($0.feature), source: self.feature($0.source, of: owner)) })
                    } else {
                        guard let library = original.sourceLibraryID ?? library else {
                            throw SeqDeckError.message("A pasted region's source cannot be identified. Nothing was changed.")
                        }
                        paste = original.foreign(library: library, carried: original.carried.map { .init(feature: feature($0.feature), source: $0.source) })
                    }
                }
                // The reference is the predecessor version; its record identity follows the copy too.
                let accepted = try change.accepted.map { provenance -> AcceptedChangesProvenance in
                    let r = provenance.reference
                    return AcceptedChangesProvenance(reference: .init(id: records[r.id] ?? r.id, versionID: try r.versionID.map { try version($0) }, name: r.name,
                                                                      sha256: r.sha256, length: r.length, topology: r.topology),
                                                     method: provenance.method, changes: provenance.changes, excludedReads: provenance.excludedReads)
                }
                return .dnaChange(DNAChangeRecord(kind: change.kind, script: change.script, options: options,
                                                  removed: change.removed.map { RemovedFeature(id: feature($0.id), blocked: $0.blocked) },
                                                  paste: paste, accepted: accepted))
            }
        }
    }
}

extension Repository {
    /// Caller holds BEGIN IMMEDIATE. Inserts every source record as a new record (see
    /// `HistoryCopy`), then validates each copied history exactly as opening the library will,
    /// so a copy that validation would refuse is never committed. Returns the new record IDs
    /// in source order.
    func copyHistories(_ source: HistoryCopy.Source, folderID: String?, scratch: Bool,
                       folderByRecord: [String: String] = [:]) throws -> [String] {
        let ids = HistoryCopy.Identities(source.records)
        // Pass 1: the new content checksum of every copied version, which paste sources need
        // before their records are inserted. One version is held at a time.
        var checksums = [String: String]()
        for record in source.records {
            for versionID in record.versionIDs {
                let version = try VersionStorage.load(source.db, versionID: versionID)
                guard version.recordID == record.id else { throw SeqDeckError.message("A copied version belongs to another record. Nothing was changed.") }
                checksums[versionID] = try VersionStorage.checksum(ids.content(version.content, of: record.id))
            }
        }
        // Pass 2: insert. Original import bytes are copied byte for byte under new identities.
        var imports = [String: String](), created = [String]()
        let timestamp = Self.now()
        for record in source.records {
            guard let newID = ids.records[record.id], let first = record.versionIDs.first, let last = record.versionIDs.last else {
                throw SeqDeckError.message("A copied record has no versions. Nothing was changed.")
            }
            if imports[record.importID] == nil {
                guard let row = try source.db.query("SELECT * FROM imports WHERE id = ?", [.text(record.importID)]).first,
                      case .blob(let bytes) = row["original_bytes"], Self.digest(bytes) == row.string("sha256") else {
                    throw SeqDeckError.message("An original import failed its checksum. Nothing was changed.")
                }
                let importID = UUID().uuidString
                try db.execute("INSERT INTO imports VALUES (?, ?, ?, ?, ?)", [.text(importID), .text(row.string("filename")), .blob(bytes),
                                                                               .text(row.string("sha256")), .text(row.string("imported_at"))])
                imports[record.importID] = importID
            }
            let headVersion = try VersionStorage.load(source.db, versionID: last)
            let head = ids.content(headVersion.content, of: record.id)
            let destination = folderByRecord[record.id] ?? folderID
            try db.execute("""
                INSERT INTO records(id, folder_id, import_id, name, original_header, bases, length, sha256, created_at, topology)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(newID), destination.map(SQLValue.text) ?? .null, .text(imports[record.importID]!), .text(head.name), .text(head.originalHeader),
                      .text(head.bases), .integer(head.bases.utf8.count), .text(Self.digest(Data(head.bases.utf8))), .text(timestamp),
                      .text(head.topology.rawValue)])
            try insertProjection(recordID: newID, content: head)
            var predecessor: String?, firstChecksum = ""
            for (index, versionID) in record.versionIDs.enumerated() {
                let version = versionID == last ? headVersion : try VersionStorage.load(source.db, versionID: versionID)
                let content = versionID == last ? head : ids.content(version.content, of: record.id)
                var kind = version.kind
                var operation = try VersionOperations.load(source.db, versionID: versionID, kind: version.kind).map {
                    try ids.operation($0, of: record.id, library: source.libraryID, checksums: checksums)
                }
                if index == 0 {
                    firstChecksum = version.contentSHA256
                    if source.kind == .bundle {
                        // The copy's checksum after mapping feature IDs back proves it equals the source version.
                        kind = .bundleImport
                        operation = .bundleImport(SourceCopy(sourceLibraryID: source.libraryID, sourceRecordID: record.id, sourceVersionID: versionID,
                                                             sourceContentSHA256: version.contentSHA256, sourceName: version.content.name,
                                                             featureIDs: Dictionary(uniqueKeysWithValues: version.content.features.map {
                                                                 (ids.feature($0.id, of: record.id), $0.id)
                                                             })))
                    }
                }
                // A head-only copy of a restore starts a new history; its bundle link names the source head.
                let origin = try kind == .restore ? version.originVersionID.map(ids.version) : nil
                let inserted = try VersionStorage.insert(db, id: try ids.version(versionID), recordID: newID, number: index + 1, predecessorID: predecessor,
                                                         originVersionID: origin, kind: kind,
                                                         createdAt: version.createdAt, content: content, operation: operation)
                guard inserted.contentSHA256 == checksums[versionID] else {
                    throw SeqDeckError.message("A copied version did not reproduce its content. Nothing was changed.")
                }
                predecessor = inserted.id
            }
            try db.execute("INSERT INTO record_heads VALUES (?, ?)", [.text(newID), .text(predecessor!)])
            // A restored copy keeps the links its version 1 needs (a duplicate or bundle copy);
            // an earlier `backup_restore` link gives way to this restore's.
            if source.kind == .backup {
                for link in try source.db.query("SELECT * FROM record_links WHERE record_id = ? AND kind != 'backup_restore' ORDER BY rowid", [.text(record.id)]) {
                    try db.execute("INSERT INTO record_links VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                                   [.text(UUID().uuidString), .text(newID), .text(try ids.version(link.string("version_id"))), .text(link.string("kind")),
                                    link["source_library_id"] ?? .null, .text(link.string("source_record_id")), .text(link.string("source_version_id")),
                                    .text(link.string("source_content_sha256")), link["source_file_sha256"] ?? .null, .text(link.string("created_at"))])
                }
            }
            let kind: RecordLink.Kind = source.kind == .bundle ? .bundleImport : .backupRestore
            try db.execute("INSERT INTO record_links VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                           [.text(UUID().uuidString), .text(newID), .text(try ids.version(first)), .text(kind.rawValue),
                            source.libraryID.map(SQLValue.text) ?? .null, .text(record.id), .text(first), .text(firstChecksum),
                            .text(source.fileSHA256), .text(timestamp)])
            if scratch { try db.execute("INSERT INTO scratch_records VALUES (?, ?)", [.text(newID), .text(timestamp)]) }
            created.append(newID)
        }
        for id in created { try VersionStorage.validateHistory(db, recordID: id) }
        try VersionOperations.validateLibrary(db)
        return created
    }
}

extension SequenceFeature {
    func replacing(id: String) -> SequenceFeature {
        SequenceFeature(id: id, ordinal: ordinal, type: type, label: label, rawLocation: rawLocation, location: location,
                        qualifiers: qualifiers, provenance: provenance)
    }
}

extension SourceCopy {
    /// The same source with the copy's feature IDs (the map's keys) renamed.
    func mappingFeatures(_ feature: (String) -> String) -> SourceCopy {
        SourceCopy(sourceLibraryID: sourceLibraryID, sourceRecordID: sourceRecordID, sourceVersionID: sourceVersionID,
                   sourceContentSHA256: sourceContentSHA256, sourceName: sourceName,
                   featureIDs: Dictionary(uniqueKeysWithValues: featureIDs.map { (feature($0.key), $0.value) }))
    }
}

extension ContentStep {
    func mapping(_ version: (String) throws -> String) throws -> ContentStep {
        ContentStep(reproduces: try version(reproduces), before: try version(before), after: try version(after))
    }
}

extension PasteRecord {
    /// This paste with its source named as foreign, from `library`; the source IDs are unchanged.
    func foreign(library: String, carried: [CarriedID]? = nil) -> PasteRecord {
        PasteRecord(sourceLibraryID: library, sourceRecordID: sourceRecordID, sourceVersionID: sourceVersionID,
                    sourceContentSHA256: sourceContentSHA256, sourceStart: sourceStart, sourceCount: sourceCount, options: options,
                    insertionBond: insertionBond, targetStart: targetStart, targetCount: targetCount, carried: carried ?? self.carried)
    }
}

extension DNAChangeRecord {
    func replacing(paste: PasteRecord) -> DNAChangeRecord {
        DNAChangeRecord(kind: kind, script: script, options: options, removed: removed, paste: paste, accepted: accepted)
    }
}
