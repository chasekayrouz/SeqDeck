import Foundation

/// How a backed-up record relates to the library, by identity and content checksum.
public enum BackupRecordStatus: String, Sendable {
    /// No record with this identity is in the library (or its Trash).
    case missing
    /// The library record's current content equals the backup's.
    case identical
    /// The backup's current content appears earlier in the library record's history.
    case localIsNewer
    /// The library record's history does not contain the backup's content (for example after
    /// restoring another backup).
    case diverged
}

/// The records of a backup, read from a validated private copy. Nothing is written.
public struct BackupPreview: Sendable {
    public struct Record: Identifiable, Sendable {
        /// The record's ID in the backup. Restoring gives the copy a new one.
        public let id: String
        public let name: String
        public let length: Int
        public let topology: Topology
        public let featureCount: Int
        public let versionCount: Int
        public let notes: String?
        /// SHA-256 of the current DNA only.
        public let sha256: String
        /// The folder path in the backup ("Repository root", "Scratchpad", or labels joined by " / ").
        public let folderPath: String
        public let inTrash: Bool
        public let isScratch: Bool
        public let modifiedAt: String
        public let status: BackupRecordStatus
        /// Library records with the same DNA: live first, then Trash, each by name.
        public let duplicates: [ImportDuplicate]
    }
    public let url: URL
    /// SHA-256 of the backup file as previewed. Restoring refuses a file that changed since.
    public let fileSHA256: String
    /// The backup's schema before SeqDeck upgraded its private copy.
    public let schema: Int
    /// The backed-up library's identity; nil before schema 4, which recorded none.
    public let sourceLibraryID: String?
    /// Live records first, then Trash, each by name.
    public let records: [Record]
}

extension Repository {
    /// Lists a backup's records for selective restore. The backup goes through the same
    /// candidate pipeline as `restore(from:)`: opened read-only, frozen through the backup API
    /// into private staging, privately upgraded and fully validated. The backup is never opened
    /// for writing, and nothing is written to the library.
    public func previewBackup(at candidate: URL) throws -> BackupPreview {
        try refuseActiveRepository(candidate)
        let staging = try RepositorySnapshots.privateStaging("SeqDeckSelectiveRestore")
        defer { try? FileManager.default.removeItem(at: staging) }
        let (frozenURL, schema, sha256) = try RepositorySnapshots.frozenCandidate(candidate, in: staging, checksum: true)
        let backup = try SQLite(path: frozenURL.path, mode: .readOnly)
        // The frozen copy is fully validated, so its projection is its heads: no payload is loaded.
        let summaries = try backup.query(Self.summarySQL + " ORDER BY r.deleted_at IS NOT NULL, r.name COLLATE NOCASE, r.id").map(Self.summary)
        var heads = [(summary: RecordSummary, sha256: String, contentSHA256: String, versions: Int, notes: String?)]()
        for summary in summaries {
            let row = try backup.query("""
                SELECT r.sha256, v.content_sha256, v.number, n.notes FROM records r JOIN record_heads h ON h.record_id = r.id
                JOIN record_versions v ON v.id = h.current_version_id LEFT JOIN record_notes n ON n.record_id = r.id WHERE r.id = ?
                """, [.text(summary.id)])[0]
            heads.append((summary, row.string("sha256"), row.string("content_sha256"), row.int("number"), row.optionalString("notes")))
        }
        let (matches, statuses) = try db.readSnapshot { () -> ([String: [RecordSummary]], [BackupRecordStatus]) in
            let statuses = try heads.map { entry -> BackupRecordStatus in
                let local = try db.query("SELECT v.content_sha256, v.id = h.current_version_id AS head FROM record_versions v JOIN record_heads h ON h.record_id = v.record_id WHERE v.record_id = ?",
                                         [.text(entry.summary.id)])
                guard !local.isEmpty else { return .missing }
                if local.contains(where: { $0.int("head") == 1 && $0.string("content_sha256") == entry.contentSHA256 }) { return .identical }
                return local.contains { $0.string("content_sha256") == entry.contentSHA256 } ? .localIsNewer : .diverged
            }
            return (try recordsWithDNA(Set(heads.map(\.sha256))), statuses)
        }
        let records = zip(heads, statuses).map { entry, status -> BackupPreview.Record in
            let summary = entry.summary
            return BackupPreview.Record(id: summary.id, name: summary.name, length: summary.length, topology: summary.topology,
                                        featureCount: summary.featureCount, versionCount: entry.versions, notes: entry.notes, sha256: entry.sha256,
                                        folderPath: summary.folderPath, inTrash: summary.deletedAt != nil, isScratch: summary.isScratch,
                                        modifiedAt: summary.modifiedAt, status: status,
                                        duplicates: (matches[entry.sha256] ?? []).map {
                                            ImportDuplicate(record: $0, match: $0.topology == summary.topology ? .sameDNAAndTopology : .sameDNA)
                                        })
        }
        return BackupPreview(url: candidate, fileSHA256: sha256!, schema: schema,
                             sourceLibraryID: schema >= 4 ? try libraryIdentity(of: backup) : nil, records: records)
    }

    /// Restores the backup records `recordIDs` into this library as NEW, live records in
    /// `folderID`, each with its complete history under new identities (see `HistoryCopy`) and a
    /// `backup_restore` link naming the backup's record, version 1 and file. Version 1 keeps its
    /// kind; a duplicate or bundle copy keeps the link its version 1 needs. The current library
    /// is never replaced and the backup never opened in place: it is frozen, upgraded and
    /// validated again, and must be byte-identical to the preview. One transaction; every
    /// restored history passes the repository's validators before COMMIT, and any failure rolls
    /// back everything. Returns the new record IDs in the order of `recordIDs`.
    @discardableResult
    public func restoreRecords(from preview: BackupPreview, recordIDs: [String], folderID: String?) throws -> [String] {
        guard !recordIDs.isEmpty else { throw SeqDeckError.message("Select at least one record to restore.") }
        guard Set(recordIDs).count == recordIDs.count, Set(recordIDs).isSubset(of: preview.records.map(\.id)) else {
            throw SeqDeckError.message("The restore selection does not match the preview. Nothing was restored.")
        }
        try refuseActiveRepository(preview.url)
        let staging = try RepositorySnapshots.privateStaging("SeqDeckSelectiveRestore")
        defer { try? FileManager.default.removeItem(at: staging) }
        let (frozenURL, schema, sha256) = try RepositorySnapshots.frozenCandidate(preview.url, in: staging, checksum: true)
        guard sha256 == preview.fileSHA256 else {
            throw SeqDeckError.message("The backup changed since it was previewed. Preview it again; nothing was restored.")
        }
        let backup = try SQLite(path: frozenURL.path, mode: .readOnly)
        let records = try recordIDs.map { id -> HistoryCopy.Record in
            guard let row = try backup.query("SELECT import_id FROM records WHERE id = ?", [.text(id)]).first else {
                throw SeqDeckError.message("The backup changed since it was previewed. Preview it again; nothing was restored.")
            }
            return HistoryCopy.Record(id: id, importID: row.string("import_id"),
                                      versionIDs: try backup.query("SELECT id FROM record_versions WHERE record_id = ? ORDER BY number", [.text(id)]).map { $0.string("id") })
        }
        // Before schema 4 a backup has no identity; its private upgrade invents one, which is not recorded.
        let source = HistoryCopy.Source(db: backup, kind: .backup, libraryID: schema >= 4 ? try libraryIdentity(of: backup) : nil,
                                        fileSHA256: sha256!, records: records)
        return try db.transaction {
            try requireFolder(folderID)
            return try copyHistories(source, folderID: folderID, scratch: false)
        }
    }

    private func refuseActiveRepository(_ candidate: URL) throws {
        guard candidate.standardizedFileURL.resolvingSymlinksInPath() != databaseURL.resolvingSymlinksInPath() else {
            throw SeqDeckError.message("Choose a backup file, not the active repository.")
        }
    }

    private func libraryIdentity(of db: SQLite) throws -> String {
        guard let id = try db.query("SELECT id FROM library_identity WHERE singleton = 1").first?.string("id") else {
            throw SeqDeckError.message("The backup's library identity is missing.")
        }
        return id
    }
}
