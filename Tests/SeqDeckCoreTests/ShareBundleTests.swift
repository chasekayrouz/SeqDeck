import Foundation
import Testing
@testable import SeqDeckCore

extension Repository {
    /// Test-only failure injection on the actor's own connection.
    func executeForTesting(_ sql: String) throws { try db.execute(sql) }
}

/// `.seqdeck` share bundles and selective restore from backups: every copy gets new identities,
/// never merges, keeps original imports byte-exact and passes the repository's validators.
/// Temporary repositories and bundle files only.
extension RepositoryTests {
    struct RichLibrary {
        let repo: Repository
        let url: URL
        let folder: String
        let plasmid: String, source: String, duplicate: String, scratch: String, trashed: String
    }

    /// A library in its own folder, so bundles can be written beside it but outside it.
    func libraryURL(_ name: String) -> URL { directory.appendingPathComponent(name).appendingPathComponent("library.sqlite") }

    func bundleURL(_ name: String) throws -> URL {
        let folder = directory.appendingPathComponent("Bundles")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(name + ".seqdeck")
    }

    func validate(_ url: URL) throws { try RepositorySnapshots.validate(SQLite(path: url.path)) }

    /// Every identity a library stores, from every table that assigns one.
    func identities(_ url: URL) throws -> Set<String> {
        Set(try SQLite(path: url.path).query("""
            SELECT id FROM records UNION SELECT id FROM record_versions UNION SELECT feature_id FROM version_features
            UNION SELECT id FROM imports UNION SELECT id FROM record_links UNION SELECT id FROM folders
            """).map { $0.string("id") })
    }

    func tableCounts(_ url: URL) throws -> [String: Int] {
        let db = try SQLite(path: url.path)
        var counts = [String: Int]()
        for table in try db.query("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").map({ $0.string("name") }) {
            counts[table] = try db.query("SELECT count(*) AS n FROM \(table)")[0].int("n")
        }
        return counts
    }

    /// Every content-changing kind: notes, DNA edit, set origin, reverse complement, undo, redo,
    /// restore, same-record and cross-record paste, set topology, accepted change, rename and
    /// annotation; plus a duplicate, a Scratchpad record with a declared topology, and Trash.
    func richLibrary(_ name: String) async throws -> RichLibrary {
        let url = libraryURL(name)
        let repo = try Repository(url: url)
        let folder = try await repo.createFolder(name: "Shared", parentID: nil)
        let source = try await annotated(repo, ">Source\nAAAAACCCCCGGGGGTTTTTACGTACGT\n", ["6..10", "1..4", "12..18"])
        let plasmid = try await annotated(repo, ">Plasmid\nACGTACGTAAGGCCTTACGTACGTAAGGCCTTACGTACGT\n", topology: .circular, ["3..8", "12..20", "25..30"])
        func head() async throws -> String { try await repo.record(id: plasmid).versionID }
        let annotatedHead = try await head()
        let notes = try #require(try await repo.setNotes(recordID: plasmid, notes: "Plasmid notes\nsecond line", expectedCurrentVersionID: annotatedHead))
        _ = try #require(try await repo.commitDNAOperation(.edit(EditScript([.replace(start: 10, end: 10, bases: "TTT")])), recordID: plasmid,
                                                          expectedCurrentVersionID: notes))
        _ = try #require(try await repo.commitDNAOperation(.setOrigin(base: 5), recordID: plasmid, expectedCurrentVersionID: try await head()))
        _ = try #require(try await repo.commitDNAOperation(.reverseComplement, recordID: plasmid, expectedCurrentVersionID: try await head()))
        try await repo.undoContent(recordID: plasmid)
        try await repo.redoContent(recordID: plasmid)
        try await repo.restoreVersion(recordID: plasmid, versionID: notes, expectedCurrentVersionID: try await head())
        let ownRegion = try #require(SequenceRegion(start: 2, count: 8, length: 40, circular: true))
        _ = try #require(try await repo.commitPaste(recordID: plasmid, expectedCurrentVersionID: try await head(), sourceVersionID: annotatedHead,
                                                    region: ownRegion, at: .insertion(bond: 3)))
        let sourceHead = try await repo.record(id: source).versionID
        let sourceRegion = try #require(SequenceRegion(start: 3, count: 12, length: 28, circular: false))
        _ = try #require(try await repo.commitPaste(recordID: plasmid, expectedCurrentVersionID: try await head(), sourceVersionID: sourceHead,
                                                    region: sourceRegion, at: .insertion(bond: 0), options: PasteOptions(reverseComplement: true)))
        _ = try #require(try await repo.setTopology(recordID: plasmid, to: .linear, expectedCurrentVersionID: try await head()))
        // One read with a single substitution, accepted through the review → stage → commit path.
        let current = try await repo.version(id: try await head()).content
        var readBases = Array(current.bases)
        readBases[1] = readBases[1] == "A" ? "C" : "A"
        let reference = ComparisonInput(record: try await repo.record(id: plasmid))
        let review = try ChangeReview(comparisons: [try ComparisonEngine.compare(reference: reference, query: ComparisonInput(name: "read 1", bases: String(readBases)),
                                                                                  intent: .whole)])
        let staged = try review.stage(ChangeSelection(accepted: Set(review.unconflictedEligible)), against: current)
        _ = try await repo.commitAcceptedChanges(staged, recordID: plasmid, expectedCurrentVersionID: try await head())
        try await repo.renameRecord(id: plasmid, name: "Plasmid v2")
        let snapshot = try await repo.annotationSnapshot(recordID: plasmid)
        _ = try await repo.commitAnnotations(baseline: snapshot, features: snapshot.record.features + [
            try AnnotationForms.newFeature(type: "gene", label: "Late gene", location: "2..5", length: snapshot.record.bases.utf8.count)
        ], name: "Add")
        let duplicate = try await repo.duplicateRecord(id: source, name: "Source copy", folderID: folder)
        let scratch = try await repo.createRecords(pastedText: "acgt tgca\n", name: "Scratch", declaredTopology: .circular, folderID: nil, scratch: true)[0]
        let trashed = try await repo.importFASTA(urls: [file(">Trashed\nTTTT\n")], folderID: nil)[0]
        try await repo.setTrashed(ids: [trashed], trashed: true)
        let kinds = try await repo.versionIDs(recordID: plasmid).asyncMap { try await repo.version(id: $0).kind }
        #expect(Set(kinds) == [.imported, .annotation, .notes, .dnaEdit, .setOrigin, .reverseComplement, .undo, .redo, .restore, .paste,
                               .setTopology, .acceptChanges, .rename])
        try validate(url)
        return RichLibrary(repo: repo, url: url, folder: folder, plasmid: plasmid, source: source, duplicate: duplicate, scratch: scratch, trashed: trashed)
    }

    /// The copy reproduces the source history version for version (all of it, or the head),
    /// up to identities: one consistent, injective feature map; new version IDs; the original
    /// numbers, timestamps and kinds, except that version 1 is a `bundle_import` from a bundle.
    @discardableResult
    func expectCopy(of sourceID: String, in source: Repository, as copyID: String, in copy: Repository, full: Bool,
                    bundle: Bool) async throws -> [String: String] {
        let sourceVersions = try await source.versionIDs(recordID: sourceID)
        let copied = full ? sourceVersions : [sourceVersions.last!]
        let copyVersions = try await copy.versionIDs(recordID: copyID)
        #expect(copyVersions.count == copied.count && Set(copyVersions).isDisjoint(with: sourceVersions))
        var features = [String: String]()
        for (index, (original, copiedID)) in zip(copied, copyVersions).enumerated() {
            let a = try await source.version(id: original), b = try await copy.version(id: copiedID)
            #expect(b.number == index + 1 && b.recordID == copyID && b.createdAt == a.createdAt)
            #expect(b.kind == (index == 0 && bundle ? .bundleImport : a.kind))
            #expect(b.content.features.count == a.content.features.count)
            for (fa, fb) in zip(a.content.features, b.content.features) {
                #expect(fa.id != fb.id && (features[fb.id] ?? fa.id) == fa.id)
                features[fb.id] = fa.id
            }
            #expect(b.content == a.content.replacing(features: zip(a.content.features, b.content.features).map { $0.replacing(id: $1.id) }))
        }
        #expect(Set(features.values).count == features.count)
        let originalImport = try await source.originalSource(recordID: sourceID), copiedImport = try await copy.originalSource(recordID: copyID)
        #expect(copiedImport.bytes == originalImport.bytes && copiedImport.filename == originalImport.filename)
        #expect(try await copy.sequenceRecord(id: copyID).importID != source.sequenceRecord(id: sourceID).importID)
        return features
    }

    // MARK: Round trips

    @Test func headBundleCanCopyAHistoryRestoreWithoutItsOriginVersion() async throws {
        let aURL = libraryURL("A")
        let a = try Repository(url: aURL)
        let id = try await annotated(a, ">Synthetic\nACGTACGT\n", ["3..5"])
        let version = try await a.record(id: id).versionID
        let edited = try #require(try await a.commitDNAOperation(.reverseComplement, recordID: id, expectedCurrentVersionID: version))
        let restored = try await a.restoreVersion(recordID: id, versionID: version, expectedCurrentVersionID: edited)
        let bundle = try bundleURL("restored-head")
        try await a.exportBundle(recordIDs: [id], to: bundle, protecting: aURL.deletingLastPathComponent())

        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        let preview = try await b.previewBundle(at: bundle)
        let copy = try await b.importBundle(preview, folderID: nil)[0]
        try await expectCopy(of: id, in: a, as: copy, in: b, full: false, bundle: true)
        let imported = try await b.version(id: b.record(id: copy).versionID)
        #expect(imported.kind == .bundleImport && imported.originVersionID == nil)
        #expect(try await b.recordLinks(recordID: copy).first?.sourceVersionID == restored)
        try validate(bURL)
    }

    @Test func previewsRefuseCandidatesWithUnchecksummedWALContent() async throws {
        let aURL = libraryURL("A")
        let a = try Repository(url: aURL)
        let id = try await a.importFASTA(urls: [file(">Original\nACGT\n")], folderID: nil)[0]
        let backup = try await a.backup(to: directory.appendingPathComponent("wal-backup.sqlite"))
        let bundle = try bundleURL("wal-bundle")
        try await a.exportBundle(recordIDs: [id], to: bundle, protecting: aURL.deletingLastPathComponent())
        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        let before = try tableCounts(bURL)

        for url in [backup, bundle] {
            let writer = try SQLite(path: url.path, mode: .snapshot)
            try writer.execute("PRAGMA journal_mode = WAL")
            try writer.execute("PRAGMA wal_autocheckpoint = 0")
            // Initialize the WAL before another connection opens the file read-only.
            let schema = url == backup ? Repository.schemaVersion : ShareBundle.format
            try writer.execute("PRAGMA user_version = \(schema)")
            let hash = try RepositorySnapshots.fileSHA256(url)
            if url == backup {
                let preview = try? await b.previewBackup(at: url)
                let backupWriter = try Repository.legacyWriter(at: url)
                try await backupWriter.renameRecord(id: id, name: "Changed in WAL")
                #expect(try RepositorySnapshots.fileSHA256(url) == hash)
                #expect(preview == nil)
                if let preview {
                    await #expect(throws: (any Error).self) {
                        try await b.restoreRecords(from: preview, recordIDs: [id], folderID: nil)
                    }
                }
            } else {
                let preview = try? await b.previewBundle(at: url)
                try writer.execute("UPDATE bundle_info SET value = 'WAL change' WHERE key = 'producer'")
                #expect(try RepositorySnapshots.fileSHA256(url) == hash)
                #expect(preview == nil)
                if let preview {
                    #expect(try await b.previewBundle(at: url).producer != preview.producer)
                    await #expect(throws: (any Error).self) { try await b.importBundle(preview, folderID: nil) }
                }
            }
        }
        #expect(try tableCounts(bURL) == before)
    }

    @Test func headBundleRoundTripCreatesNewIdentitiesAndKeepsOriginalImports() async throws {
        let a = try await richLibrary("A")
        let bundle = try bundleURL("head")
        let ids = [a.plasmid, a.source, a.duplicate, a.scratch]
        let result = try await a.repo.exportBundle(recordIDs: ids + [a.plasmid], to: bundle, protecting: a.url.deletingLastPathComponent())
        let published = try RepositorySnapshots.fileSHA256(bundle)
        #expect(result.recordCount == 4 && result.versionCount == 4 && result.sha256 == published)
        let raw = try SQLite(path: bundle.path, mode: .readOnly)
        #expect(try raw.query("PRAGMA application_id")[0].int("application_id") == 0x53444B42)
        #expect(try raw.query("PRAGMA user_version")[0].int("user_version") == 2)
        #expect(try raw.query("PRAGMA journal_mode")[0].string("journal_mode") == "delete")
        // The original imports of all four records: the duplicate shares its source's.
        #expect(try raw.query("SELECT count(*) AS n FROM imports")[0].int("n") == 3)
        #expect(try raw.query("SELECT count(*) AS n FROM version_operations")[0].int("n") == 0)
        #expect(!FileManager.default.fileExists(atPath: bundle.path + "-journal") && !FileManager.default.fileExists(atPath: bundle.path + "-wal"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: bundle.deletingLastPathComponent().path)
        #expect(leftovers == [bundle.lastPathComponent])

        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        let preview = try await b.previewBundle(at: bundle)
        #expect(preview.history == .head && preview.records.map(\.id) == ids && preview.versionCount == 4)
        let sourceLibrary = try await a.repo.libraryIdentity()
        #expect(preview.sourceLibraryID == sourceLibrary && !preview.isFromThisLibrary)
        let plasmid = try await a.repo.record(id: a.plasmid)
        let previewed = preview.records[0]
        #expect(previewed.name == "Plasmid v2" && previewed.length == plasmid.bases.utf8.count && previewed.topology == .linear)
        #expect(previewed.featureCount == plasmid.features.count && previewed.notes == "Plasmid notes\nsecond line" && previewed.sha256 == plasmid.sha256)
        #expect(previewed.duplicates.isEmpty && previewed.relatedRecordIDs.isEmpty && previewed.sourceFilename == "input.fasta")
        #expect(preview.records[2].folderPath == ["Shared"] && preview.records[3].isScratch && !preview.records[0].isScratch)
        let folder = try await b.createFolder(name: "Imported", parentID: nil)
        let copies = try await b.importBundle(preview, folderID: folder)
        #expect(copies.count == 4 && Set(copies).isDisjoint(with: ids))
        #expect(try identities(bURL).isDisjoint(with: identities(a.url)))
        let library = try await a.repo.libraryIdentity()
        for (sourceID, copyID) in zip(ids, copies) {
            let features = try await expectCopy(of: sourceID, in: a.repo, as: copyID, in: b, full: false, bundle: true)
            let head = try await a.repo.version(id: a.repo.record(id: sourceID).versionID)
            let version1 = try await b.version(id: b.record(id: copyID).versionID)
            #expect(try await b.versionOperation(versionID: version1.id) == .bundleImport(SourceCopy(
                sourceLibraryID: library, sourceRecordID: sourceID, sourceVersionID: head.id, sourceContentSHA256: head.contentSHA256,
                sourceName: head.content.name, featureIDs: features)))
            let links = try await b.recordLinks(recordID: copyID)
            #expect(links.count == 1 && links[0].kind == .bundleImport && links[0].versionID == version1.id && links[0].sourceLibraryID == library)
            #expect(links[0].sourceRecordID == sourceID && links[0].sourceVersionID == head.id && links[0].sourceFileSHA256 == preview.fileSHA256)
            #expect(try await b.record(id: copyID).summary.folderID == folder)
        }
        // The duplicate and its source keep sharing one (new) original import.
        #expect(try await b.sequenceRecord(id: copies[1]).importID == b.sequenceRecord(id: copies[2]).importID)
        try validate(bURL)
        #expect(try await b.integrityCheck() == "ok")
        // Into the Scratchpad, skipping two records.
        let scratch = try await b.importBundle(preview, folderID: nil, skipping: [a.source, a.duplicate], scratch: true)
        #expect(scratch.count == 2)
        #expect(try await b.records(matching: LibraryQuery(scratchpad: .only)).filter { scratch.contains($0.id) }.count == 2)
        await #expect(throws: (any Error).self) { try await b.importBundle(preview, folderID: folder, scratch: true) }
        await #expect(throws: (any Error).self) { try await b.importBundle(preview, folderID: nil, skipping: [UUID().uuidString]) }
        #expect(try await b.importBundle(preview, folderID: nil, skipping: Set(ids)).isEmpty)
        try validate(bURL)
    }

    @Test func fullHistoryBundleRemapsEveryReferenceAndNeverMerges() async throws {
        let a = try await richLibrary("A")
        let bundle = try bundleURL("full")
        let ids = [a.plasmid, a.source, a.duplicate, a.scratch]
        try await a.repo.exportBundle(recordIDs: ids, history: .full, to: bundle, protecting: a.url.deletingLastPathComponent())
        let raw = try SQLite(path: bundle.path, mode: .readOnly)
        // Every operation record and link travels verbatim: the cross-record paste source is in the bundle.
        let library = try SQLite(path: a.url.path)
        for row in try raw.query("SELECT version_id, operation_json, sha256 FROM version_operations") {
            #expect(try library.query("SELECT operation_json, sha256 FROM version_operations WHERE version_id = ?", [.text(row.string("version_id"))])
                .first.map { $0.string("operation_json") == row.string("operation_json") && $0.string("sha256") == row.string("sha256") } == true)
        }
        #expect(try raw.query("SELECT count(*) AS n FROM record_links")[0].int("n") == 1)

        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        let preview = try await b.previewBundle(at: bundle)
        let plasmidVersions = try await a.repo.versionIDs(recordID: a.plasmid).count
        #expect(preview.history == .full && preview.records.map(\.versionCount) == [plasmidVersions, 2, 1, 1])
        #expect(preview.records.allSatisfy { $0.externalPasteSources == 0 } && preview.warnings.isEmpty)
        let copies = try await b.importBundle(preview, folderID: nil)
        let sourceIDs = try identities(a.url)
        #expect(try identities(bURL).isDisjoint(with: sourceIDs))
        var maps = [String: [String: String]]()
        for (sourceID, copyID) in zip(ids, copies) {
            maps[sourceID] = try await expectCopy(of: sourceID, in: a.repo, as: copyID, in: b, full: true, bundle: true)
        }
        // Operation records name only the copies, apart from version 1's record of its source.
        let db = try SQLite(path: bURL.path)
        for row in try db.query("SELECT o.operation_json, v.kind FROM version_operations o JOIN record_versions v ON v.id = o.version_id WHERE v.kind != 'bundle_import'") {
            let json = row.string("operation_json")
            #expect(!sourceIDs.contains { json.contains($0) }, "\(row.string("kind")) still names a source identity")
        }
        // The cross-record paste now points at the copy of its source, with that copy's checksum.
        var pastes = [PasteRecord]()
        for id in try await b.versionIDs(recordID: copies[0]) {
            if case .dnaChange(let change)? = try await b.versionOperation(versionID: id), let paste = change.paste { pastes.append(paste) }
        }
        #expect(pastes.count == 2 && pastes.allSatisfy { $0.sourceLibraryID == nil })
        let crossCopy = try #require(pastes.first { $0.sourceRecordID == copies[1] })
        let sourceCopyVersion = try await b.version(id: crossCopy.sourceVersionID)
        #expect(sourceCopyVersion.recordID == copies[1] && sourceCopyVersion.contentSHA256 == crossCopy.sourceContentSHA256)
        #expect(crossCopy.carried.allSatisfy { maps[a.source]?[$0.source] != nil && maps[a.plasmid]?[$0.feature] != nil })
        #expect(pastes.contains { $0.sourceRecordID == copies[0] })
        // The duplicate's version 1 becomes a bundle copy of the duplicate version, its link replaced.
        #expect(try await b.recordLinks(recordID: copies[2]).map(\.kind) == [.bundleImport])
        // Notes, scratch-free placement and the projection follow the head.
        #expect(try await b.record(id: copies[0]).notes == "Plasmid notes\nsecond line")
        #expect(try await b.records(matching: LibraryQuery(text: "second line", allText: true)).map(\.id) == [copies[0]])
        try validate(bURL)
        #expect(try await b.integrityCheck() == "ok")

        // A second import of the same bundle is a second, independent copy; nothing merges.
        let before = try identities(bURL)
        let again = try await b.importBundle(try await b.previewBundle(at: bundle), folderID: nil)
        #expect(Set(again).isDisjoint(with: copies))
        #expect(try identities(bURL).subtracting(before).count == before.count)
        for (sourceID, copyID) in zip(ids, again) { try await expectCopy(of: sourceID, in: a.repo, as: copyID, in: b, full: true, bundle: true) }
        #expect(try await b.recordLinks(recordID: again[0])[0].sourceRecordID == a.plasmid)
        let related = try await b.previewBundle(at: bundle)
        #expect(Set(related.records[0].relatedRecordIDs) == [copies[0], again[0]] && related.records[0].duplicates.count == 2)
        #expect(related.warnings.contains { $0.contains("imported here before") })
        try validate(bURL)

        // Importing back into the source library also creates copies beside the originals.
        let home = try await a.repo.previewBundle(at: bundle)
        #expect(home.isFromThisLibrary && home.records[0].relatedRecordIDs == [a.plasmid] && home.records[0].isExactDuplicate)
        let returned = try await a.repo.importBundle(home, folderID: a.folder)
        #expect(Set(returned).isDisjoint(with: ids))
        try validate(a.url)
        #expect(try await a.repo.integrityCheck() == "ok")
    }

    @Test func fullHistoryPasteFromARecordOutsideTheBundleIsNamedForeign() async throws {
        let a = try await richLibrary("A")
        let bundle = try bundleURL("plasmid-only")
        try await a.repo.exportBundle(recordIDs: [a.plasmid], history: .full, to: bundle, protecting: a.url.deletingLastPathComponent())
        let library = try await a.repo.libraryIdentity()
        let sourceHead = try await a.repo.record(id: a.source).versionID
        // In the bundle the cross-record paste names this library; the same-record paste is unchanged.
        let raw = try SQLite(path: bundle.path, mode: .readOnly)
        var foreign = 0
        for row in try raw.query("SELECT o.version_id, o.operation_json FROM version_operations o JOIN record_versions v ON v.id = o.version_id WHERE v.kind = 'paste'") {
            guard case .dnaChange(let change) = try VersionOperation.decode(row.string("operation_json"), kind: .paste), let paste = change.paste else { continue }
            if paste.sourceVersionID == sourceHead {
                #expect(paste.sourceLibraryID == library); foreign += 1
                #expect(row.string("operation_json").contains("\"sourceLibraryID\":\"\(library)\""))
            } else { #expect(paste.sourceLibraryID == nil) }
        }
        #expect(foreign == 1)

        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        let preview = try await b.previewBundle(at: bundle)
        #expect(preview.records[0].externalPasteSources == 1 && preview.warnings.contains { $0.contains("not in this bundle") })
        let copy = try #require(try await b.importBundle(preview, folderID: nil).first)
        try await expectCopy(of: a.plasmid, in: a.repo, as: copy, in: b, full: true, bundle: true)
        var foreignVersion: String?
        for id in try await b.versionIDs(recordID: copy) {
            if case .dnaChange(let change)? = try await b.versionOperation(versionID: id), let paste = change.paste, paste.sourceLibraryID != nil {
                #expect(paste.sourceLibraryID == library && paste.sourceRecordID == a.source && paste.sourceVersionID == sourceHead)
                foreignVersion = id
            }
        }
        let foreignID = try #require(foreignVersion)
        try validate(bURL)
        // A second hop (A → B → C): B's copy, with its own bundle_import version 1 and link, is
        // shared again. C's copy names B as its source; the paste stays foreign, from A.
        let hop = try bundleURL("second-hop")
        try await b.exportBundle(recordIDs: [copy], history: .full, to: hop, protecting: bURL.deletingLastPathComponent())
        let cURL = libraryURL("C")
        let c = try Repository(url: cURL)
        let hopPreview = try await c.previewBundle(at: hop)
        let bLibrary = try await b.libraryIdentity()
        #expect(hopPreview.sourceLibraryID == bLibrary && hopPreview.records[0].externalPasteSources == 1)
        let second = try #require(try await c.importBundle(hopPreview, folderID: nil).first)
        try await expectCopy(of: copy, in: b, as: second, in: c, full: true, bundle: true)
        let hopLinks = try await c.recordLinks(recordID: second)
        #expect(hopLinks.count == 1 && hopLinks[0].sourceLibraryID == bLibrary && hopLinks[0].sourceRecordID == copy)
        var stillForeign = 0
        for id in try await c.versionIDs(recordID: second) {
            if case .dnaChange(let change)? = try await c.versionOperation(versionID: id), let paste = change.paste, paste.sourceLibraryID != nil {
                #expect(paste.sourceLibraryID == library && paste.sourceRecordID == a.source); stillForeign += 1
            }
        }
        #expect(stillForeign == 1)
        try validate(cURL)
        #expect(try await c.integrityCheck() == "ok")
        // Only an explicitly foreign source may be absent: without the marker the copy is refused.
        let damaged = try await b.backup(to: directory.appendingPathComponent("foreign-damage.sqlite"))
        let db = try SQLite(path: damaged.path, mode: .snapshot)
        try setOperation(db, foreignID, operationJSON(db, foreignID).replacingOccurrences(of: "\"sourceLibraryID\":\"\(library)\",", with: ""))
        #expect(try !operationJSON(db, foreignID).contains("sourceLibraryID"))
        #expect(throws: (any Error).self) { try RepositorySnapshots.validate(db) }
        // A foreign source is still checked when present: importing back into the source library.
        let returned = try #require(try await a.repo.importBundle(a.repo.previewBundle(at: bundle), folderID: nil).first)
        try validate(a.url)
        let backup = try await a.repo.backup(to: directory.appendingPathComponent("foreign-present.sqlite"))
        let home = try SQLite(path: backup.path, mode: .snapshot)
        let returnedForeign = try #require(try home.query("""
            SELECT o.version_id FROM version_operations o JOIN record_versions v ON v.id = o.version_id
            WHERE v.record_id = ? AND v.kind = 'paste' AND o.operation_json LIKE '%sourceLibraryID%'
            """, [.text(returned)]).first).string("version_id")
        let returnedJSON = try operationJSON(home, returnedForeign)
        #expect(returnedJSON.contains("\"sourceStart\":3"))
        try setOperation(home, returnedForeign, returnedJSON.replacingOccurrences(of: "\"sourceStart\":3", with: "\"sourceStart\":4"))
        #expect(throws: (any Error).self) { try RepositorySnapshots.validate(home) }
    }

    // MARK: Preview and refusals

    @Test func bundlePreviewWritesNothing() async throws {
        let a = try await richLibrary("A")
        let bundle = try bundleURL("preview")
        try await a.repo.exportBundle(recordIDs: [a.plasmid, a.source], history: .full, to: bundle, protecting: a.url.deletingLastPathComponent())
        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        _ = try await b.importSequences(urls: [file(">Same DNA\nAAAAACCCCCGGGGGTTTTTACGTACGT\n")], folderID: nil, declaredTopology: .linear)
        let bundleSHA = try RepositorySnapshots.fileSHA256(bundle)
        let counts = try tableCounts(bURL), schema = try storedSchema(SQLite(path: bURL.path))
        let files = try FileManager.default.contentsOfDirectory(atPath: bURL.deletingLastPathComponent().path).sorted()
        let preview = try await b.previewBundle(at: bundle)
        #expect(preview.records[1].duplicates.map(\.record.name) == ["Same DNA"] && preview.records[1].duplicates[0].match == .sameDNA)
        #expect(!preview.records[1].isExactDuplicate && preview.warnings.contains { $0.contains("same DNA") })
        #expect(try tableCounts(bURL) == counts && storedSchema(SQLite(path: bURL.path)) == schema)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bURL.deletingLastPathComponent().path).sorted() == files)
        #expect(try RepositorySnapshots.fileSHA256(bundle) == bundleSHA)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.deletingLastPathComponent().path) == [bundle.lastPathComponent])
    }

    @Test func damagedTamperedAndForeignFilesAreRefusedAsBundles() async throws {
        let a = try await richLibrary("A")
        let good = try bundleURL("good")
        try await a.repo.exportBundle(recordIDs: [a.plasmid, a.source], history: .full, to: good, protecting: a.url.deletingLastPathComponent())
        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        _ = try await b.previewBundle(at: good)
        let raw = try SQLite(path: good.path, mode: .readOnly)
        let plasmidVersions = try raw.query("SELECT id FROM record_versions WHERE record_id = ? ORDER BY number", [.text(a.plasmid)]).map { $0.string("id") }
        let paste = try #require(try raw.query("SELECT o.version_id FROM version_operations o JOIN record_versions v ON v.id = o.version_id WHERE v.kind = 'paste' AND o.operation_json LIKE ?",
                                               [.text("%\(a.source)%")]).first).string("version_id")
        let pasteJSON = try operationJSON(raw, paste)
        #expect(pasteJSON.contains("\"sourceStart\":3"))
        let tamperedPaste = pasteJSON.replacingOccurrences(of: "\"sourceStart\":3", with: "\"sourceStart\":2")
        let orphan = Data("x".utf8)
        func run(_ sql: String, _ values: [SQLValue] = []) -> (SQLite) throws -> Void { { try $0.execute(sql, values) } }
        let damages: [(String, [(SQLite) throws -> Void])] = [
            ("import bytes", [run("UPDATE imports SET original_bytes = X'00'")]),
            ("version content", [run("UPDATE record_versions SET name = 'Tampered' WHERE id = ?", [.text(plasmidVersions[3])])]),
            ("replay", [run("UPDATE version_operations SET operation_json = ?, sha256 = ? WHERE version_id = ?",
                            [.text(tamperedPaste), .text(Repository.digest(Data(tamperedPaste.utf8))), .text(paste)])]),
            ("operation checksum", [run("UPDATE version_operations SET sha256 = ? WHERE version_id = ?", [.text(String(repeating: "0", count: 64)), .text(paste)])]),
            ("history mode", [run("UPDATE bundle_info SET value = 'head' WHERE key = 'history'")]),
            ("missing info", [run("DELETE FROM bundle_info WHERE key = 'producer'")]),
            ("extra info", [run("INSERT INTO bundle_info VALUES ('extra', 'value')")]),
            ("repository schema", [run("UPDATE bundle_info SET value = '5' WHERE key = 'repository_schema'")]),
            ("orphan import", [run("INSERT INTO imports VALUES (?, 'orphan', ?, ?, '2026-01-01T00:00:00Z')",
                                   [.text(UUID().uuidString), .blob(orphan), .text(Repository.digest(orphan))])]),
            ("head", [run("UPDATE bundle_records SET head_version_id = ? WHERE id = ?", [.text(plasmidVersions[0]), .text(a.plasmid)])]),
            ("missing version", [run("PRAGMA foreign_keys = OFF"), run("DELETE FROM version_features WHERE version_id = ?", [.text(plasmidVersions[2])]),
                                 run("DELETE FROM version_operations WHERE version_id = ?", [.text(plasmidVersions[2])]),
                                 run("DELETE FROM record_versions WHERE id = ?", [.text(plasmidVersions[2])])]),
            ("folder reference", [run("PRAGMA foreign_keys = OFF"), run("UPDATE bundle_records SET folder_id = 'missing'")]),
            ("extra index", [run("CREATE INDEX extra ON bundle_records(created_at)")]),
            ("extra trigger", [run("CREATE TRIGGER extra BEFORE DELETE ON imports BEGIN SELECT 1; END")]),
            ("application ID", [run("PRAGMA application_id = 0")]),
            ("repository application ID", [run("PRAGMA application_id = \(RepositorySchema.applicationID)")]),
            ("format", [run("PRAGMA user_version = 0")]),
        ]
        for (index, (name, statements)) in damages.enumerated() {
            let url = try bundleURL("damage-\(index)")
            try FileManager.default.copyItem(at: good, to: url)
            do {
                let db = try SQLite(path: url.path, mode: .snapshot)
                for statement in statements { try statement(db) }
            }
            await #expect(throws: (any Error).self, "\(name) was accepted") { try await b.previewBundle(at: url) }
        }
        // A newer format is refused as newer, not as damage.
        let newer = try bundleURL("newer")
        try FileManager.default.copyItem(at: good, to: newer)
        try SQLite(path: newer.path, mode: .snapshot).execute("PRAGMA user_version = \(ShareBundle.format + 1)")
        do { _ = try await b.previewBundle(at: newer); Issue.record("A newer bundle was accepted") }
        catch { #expect(error.localizedDescription.contains("newer SeqDeck")) }
        // A library, a released v3 backup, an empty file and garbage are not bundles.
        let backup = try await a.repo.backup(to: directory.appendingPathComponent("library-backup.sqlite"))
        let v3 = directory.appendingPathComponent("released-v3.sqlite")
        try releasedV3(at: v3)
        let posing = directory.appendingPathComponent("posing-library.seqdeck")
        try FileManager.default.copyItem(at: backup, to: posing)
        try SQLite(path: posing.path, mode: .snapshot).execute("PRAGMA application_id = \(ShareBundle.applicationID)")
        let empty = directory.appendingPathComponent("empty.seqdeck"), garbage = directory.appendingPathComponent("garbage.seqdeck")
        try Data().write(to: empty)
        try Data(repeating: 0x5A, count: 8192).write(to: garbage)
        for (url, library) in [(backup, true), (a.url, true), (v3, true), (posing, true), (empty, false), (garbage, false)] {
            do { _ = try await b.previewBundle(at: url); Issue.record("\(url.lastPathComponent) was accepted as a bundle") }
            catch { #expect(error.localizedDescription.contains("library or backup") == library, "\(error.localizedDescription)") }
        }
        // A bundle that changed after its preview is not imported.
        let changed = try bundleURL("changed")
        try FileManager.default.copyItem(at: good, to: changed)
        let preview = try await b.previewBundle(at: changed)
        try SQLite(path: changed.path, mode: .snapshot).execute("UPDATE bundle_info SET value = 'Another producer' WHERE key = 'producer'")
        _ = try await b.previewBundle(at: changed)
        let counts = try tableCounts(bURL)
        do { _ = try await b.importBundle(preview, folderID: nil); Issue.record("A changed bundle was imported") }
        catch { #expect(error.localizedDescription.contains("changed since it was previewed")) }
        #expect(try tableCounts(bURL) == counts)
    }

    @Test func bundlesAreRefusedAsRepositoriesAndBackups() async throws {
        let a = try await richLibrary("A")
        let bundle = try bundleURL("not-a-library")
        try await a.repo.exportBundle(recordIDs: [a.plasmid], to: bundle, protecting: a.url.deletingLastPathComponent())
        let checksum = try RepositorySnapshots.fileSHA256(bundle)
        do { _ = try Repository(url: bundle); Issue.record("A bundle opened as a repository") }
        catch { #expect(error.localizedDescription.contains("share bundle")) }
        let counts = try tableCounts(a.url)
        await #expect(throws: (any Error).self) { try await a.repo.restore(from: bundle) }
        await #expect(throws: (any Error).self) { try await a.repo.previewBackup(at: bundle) }
        #expect(try RepositorySnapshots.fileSHA256(bundle) == checksum && !FileManager.default.fileExists(atPath: bundle.path + "-wal"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.deletingLastPathComponent().path) == [bundle.lastPathComponent])
        #expect(try tableCounts(a.url) == counts)
        // A file posing as a bundle with a repository's application ID but bundle DDL is refused too.
        let posing = try bundleURL("posing")
        try FileManager.default.copyItem(at: bundle, to: posing)
        try SQLite(path: posing.path, mode: .snapshot).execute("PRAGMA application_id = \(RepositorySchema.applicationID)")
        await #expect(throws: (any Error).self) { try await a.repo.previewBundle(at: posing) }
        await #expect(throws: (any Error).self) { try await a.repo.previewBackup(at: posing) }
        for applicationID in [RepositorySchema.applicationID, 0] {
            try SQLite(path: posing.path, mode: .snapshot).execute("PRAGMA application_id = \(applicationID)")
            let contents = try Data(contentsOf: posing)
            let backups = posing.deletingLastPathComponent().appendingPathComponent("must-not-create-\(applicationID)")
            #expect(throws: (any Error).self) { try Repository(url: posing, backupDirectory: backups) }
            #expect(try Data(contentsOf: posing) == contents)
            #expect(!FileManager.default.fileExists(atPath: backups.path))
        }
    }

    @Test func bundleExportRefusesProtectedDestinationsExistingFilesAndTrash() async throws {
        let a = try await richLibrary("A")
        let libraryFolder = a.url.deletingLastPathComponent()
        let protected = directory.appendingPathComponent("Protected")
        try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: true)
        let existing = try bundleURL("existing")
        try Data("keep".utf8).write(to: existing)
        for (ids, destination) in [([a.plasmid], libraryFolder.appendingPathComponent("inside.seqdeck")),
                                   ([a.plasmid], libraryFolder.appendingPathComponent("Backups/inside.seqdeck")),
                                   ([a.plasmid], protected.appendingPathComponent("inside.seqdeck")),
                                   ([a.plasmid], existing),
                                   ([a.plasmid, a.trashed], try bundleURL("trash")),
                                   ([a.plasmid, UUID().uuidString], try bundleURL("missing")),
                                   ([], try bundleURL("empty"))] {
            await #expect(throws: (any Error).self) { try await a.repo.exportBundle(recordIDs: ids, to: destination, protecting: protected) }
            #expect(!FileManager.default.fileExists(atPath: destination.path) || destination == existing)
        }
        #expect(try Data(contentsOf: existing) == Data("keep".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: existing.deletingLastPathComponent().path) == [existing.lastPathComponent])
        #expect(try FileManager.default.contentsOfDirectory(atPath: libraryFolder.path).allSatisfy { !$0.hasPrefix(".seqdeck-bundle") })
        try validate(a.url)
    }

    // MARK: Atomicity

    @Test func failedBundleImportRollsBackEverything() async throws {
        let a = try await richLibrary("A")
        let bundle = try bundleURL("rollback")
        try await a.repo.exportBundle(recordIDs: [a.plasmid, a.source, a.duplicate], history: .full, to: bundle, protecting: a.url.deletingLastPathComponent())
        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        let preview = try await b.previewBundle(at: bundle)
        let counts = try tableCounts(bURL)
        // The second record's link fails after the first record is completely inserted.
        try await b.executeForTesting("""
            CREATE TEMP TRIGGER fail_bundle_import BEFORE INSERT ON record_links WHEN (SELECT count(*) FROM record_links) >= 1
            BEGIN SELECT RAISE(ABORT, 'Synthetic import failure'); END
            """)
        await #expect(throws: (any Error).self) { try await b.importBundle(preview, folderID: nil) }
        #expect(try tableCounts(bURL) == counts)
        try await b.executeForTesting("DROP TRIGGER fail_bundle_import")
        // A failure in the final validation also rolls back: a record whose projection is tampered.
        try await b.executeForTesting("""
            CREATE TEMP TRIGGER fail_bundle_projection AFTER INSERT ON record_heads
            BEGIN UPDATE records SET name = 'Tampered projection' WHERE id = NEW.record_id; END
            """)
        await #expect(throws: (any Error).self) { try await b.importBundle(preview, folderID: nil) }
        #expect(try tableCounts(bURL) == counts)
        try await b.executeForTesting("DROP TRIGGER fail_bundle_projection")
        await #expect(throws: (any Error).self) { try await b.importBundle(preview, folderID: UUID().uuidString) }
        #expect(try tableCounts(bURL) == counts)
        #expect(try await b.importBundle(preview, folderID: nil).count == 3)
        try validate(bURL)
        #expect(try await b.integrityCheck() == "ok")
    }

    // MARK: Selective restore

    @Test func selectiveRestoreFromReleasedBackupsCreatesLinkedCopies() async throws {
        for schema in [1, 2, 3] {
            let backup = directory.appendingPathComponent("released-v\(schema)-backup.sqlite")
            try released(schema, at: backup)
            let bytes = try Data(contentsOf: backup)
            let url = libraryURL("selective-v\(schema)")
            let repo = try Repository(url: url)
            let preview = try await repo.previewBackup(at: backup)
            #expect(preview.schema == schema && preview.sourceLibraryID == nil && preview.fileSHA256 == Repository.digest(bytes))
            #expect(!preview.records.isEmpty && preview.records.allSatisfy { $0.status == .missing })
            let chosen = preview.records.map(\.id)
            let folder = try await repo.createFolder(name: "Restored", parentID: nil)
            let restored = try await repo.restoreRecords(from: preview, recordIDs: chosen, folderID: folder)
            #expect(restored.count == chosen.count && Set(restored).isDisjoint(with: chosen))
            // The backup's history is reproduced from its private upgrade: compare with a direct upgrade.
            let upgraded = directory.appendingPathComponent("upgraded-v\(schema).sqlite")
            try FileManager.default.copyItem(at: backup, to: upgraded)
            let reference = try Repository(url: upgraded, upgrade: .approved(from: schema))
            for (sourceID, copyID) in zip(chosen, restored) {
                let copy = try await repo.record(id: copyID)
                let original = try await reference.record(id: sourceID)
                #expect(copy.bases == original.bases && copy.summary.name == original.summary.name && copy.summary.deletedAt == nil)
                #expect(copy.summary.folderID == folder && copy.features.count == original.features.count)
                #expect(try await repo.versionIDs(recordID: copyID).count == reference.versionIDs(recordID: sourceID).count)
                #expect(try await repo.originalSource(recordID: copyID).bytes == reference.originalSource(recordID: sourceID).bytes)
                let links = try await repo.recordLinks(recordID: copyID)
                #expect(links.map(\.kind) == [.backupRestore] && links[0].sourceRecordID == sourceID && links[0].sourceLibraryID == nil)
                let first = try await repo.versionIDs(recordID: copyID)[0]
                #expect(links[0].sourceFileSHA256 == preview.fileSHA256 && links[0].versionID == first)
            }
            #expect(try Data(contentsOf: backup) == bytes)
            #expect(!FileManager.default.fileExists(atPath: backup.path + "-wal"))
            try validate(url)
            #expect(try await repo.integrityCheck() == "ok")
        }
    }

    @Test func selectiveRestoreFromAV4BackupKeepsHistoryLinksAndPasteSources() async throws {
        let a = try await richLibrary("A")
        let backup = try await a.repo.backup(to: directory.appendingPathComponent("v4-backup.sqlite"))
        let bytes = try Data(contentsOf: backup)
        // Change the library after the backup: one record moves on, one is trashed.
        _ = try await a.repo.setNotes(recordID: a.source, notes: "Changed after backup", expectedCurrentVersionID: a.repo.record(id: a.source).versionID)
        try await a.repo.setTrashed(ids: [a.duplicate], trashed: true)
        let beforePreview = try tableCounts(a.url)
        let preview = try await a.repo.previewBackup(at: backup)
        #expect(try tableCounts(a.url) == beforePreview && Data(contentsOf: backup) == bytes)
        let library = try await a.repo.libraryIdentity()
        #expect(preview.schema == 4 && preview.sourceLibraryID == library && preview.records.count == 5)
        func status(_ id: String) -> BackupRecordStatus? { preview.records.first { $0.id == id }?.status }
        #expect(status(a.plasmid) == .identical && status(a.source) == .localIsNewer && status(a.duplicate) == .identical)
        #expect(preview.records.first { $0.id == a.trashed }?.inTrash == true && preview.records.first { $0.id == a.scratch }?.isScratch == true)
        #expect(preview.records.first { $0.id == a.plasmid }?.duplicates.map(\.record.id) == [a.plasmid])
        let counts = try tableCounts(a.url)
        let chosen = [a.plasmid, a.duplicate, a.trashed]
        let restored = try await a.repo.restoreRecords(from: preview, recordIDs: chosen, folderID: nil)
        for (sourceID, copyID) in zip(chosen, restored) {
            try await expectCopy(of: sourceID, in: a.repo, as: copyID, in: a.repo, full: true, bundle: false)
            #expect(try await a.repo.record(id: copyID).summary.deletedAt == nil)
            let links = try await a.repo.recordLinks(recordID: copyID)
            let restoreLink = try #require(links.first { $0.kind == .backupRestore })
            #expect(restoreLink.sourceLibraryID == library && restoreLink.sourceRecordID == sourceID && restoreLink.sourceFileSHA256 == Repository.digest(bytes))
        }
        // The duplicate keeps the duplicate link its version 1 needs, beside the restore link.
        let duplicateLinks = try await a.repo.recordLinks(recordID: restored[1]).map(\.kind)
        #expect(Set(duplicateLinks) == [.duplicate, .backupRestore])
        // The paste from a record not restored names the backup's library; its source is present here, so it is checked.
        var foreign = 0
        for id in try await a.repo.versionIDs(recordID: restored[0]) {
            if case .dnaChange(let change)? = try await a.repo.versionOperation(versionID: id), let paste = change.paste {
                if paste.sourceRecordID == a.source { #expect(paste.sourceLibraryID == library); foreign += 1 }
                else { #expect(paste.sourceLibraryID == nil && paste.sourceRecordID == restored[0]) }
            }
        }
        #expect(foreign == 1)
        #expect(try tableCounts(a.url)["records"] == counts["records"]! + 3)
        #expect(try Data(contentsOf: backup) == bytes)
        try validate(a.url)
        #expect(try await a.repo.integrityCheck() == "ok")
        // Into another library: the source is absent there and the copy still validates.
        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        let elsewhere = try await b.restoreRecords(from: b.previewBackup(at: backup), recordIDs: [a.plasmid], folderID: nil)
        try await expectCopy(of: a.plasmid, in: a.repo, as: elsewhere[0], in: b, full: true, bundle: false)
        try validate(bURL)
        // A restored copy restored again from a later backup keeps one restore link, this one's.
        let later = try await a.repo.backup(to: directory.appendingPathComponent("v4-later.sqlite"))
        let again = try await b.restoreRecords(from: b.previewBackup(at: later), recordIDs: [restored[0]], folderID: nil)
        let links = try await b.recordLinks(recordID: again[0])
        #expect(links.map(\.kind) == [.backupRestore] && links[0].sourceRecordID == restored[0])
        try validate(bURL)
        #expect(try await b.integrityCheck() == "ok")
    }

    @Test func failedSelectiveRestoreRollsBackAndRefusesInvalidSelections() async throws {
        let a = try await richLibrary("A")
        let backup = try await a.repo.backup(to: directory.appendingPathComponent("rollback-backup.sqlite"))
        let preview = try await a.repo.previewBackup(at: backup)
        let counts = try tableCounts(a.url)
        try await a.repo.executeForTesting("""
            CREATE TEMP TRIGGER fail_restore BEFORE INSERT ON record_links WHEN NEW.kind = 'backup_restore' AND NEW.source_record_id = '\(a.source)'
            BEGIN SELECT RAISE(ABORT, 'Synthetic restore failure'); END
            """)
        await #expect(throws: (any Error).self) { try await a.repo.restoreRecords(from: preview, recordIDs: [a.plasmid, a.source], folderID: nil) }
        #expect(try tableCounts(a.url) == counts)
        try await a.repo.executeForTesting("DROP TRIGGER fail_restore")
        for selection in [[], [a.plasmid, a.plasmid], [UUID().uuidString]] {
            await #expect(throws: (any Error).self) { try await a.repo.restoreRecords(from: preview, recordIDs: selection, folderID: nil) }
        }
        await #expect(throws: (any Error).self) { try await a.repo.restoreRecords(from: preview, recordIDs: [a.plasmid], folderID: UUID().uuidString) }
        await #expect(throws: (any Error).self) { try await a.repo.previewBackup(at: a.url) }
        // A backup that changed after its preview is not restored.
        let changed = directory.appendingPathComponent("changed-backup.sqlite")
        try FileManager.default.copyItem(at: backup, to: changed)
        let changedPreview = try await a.repo.previewBackup(at: changed)
        try SQLite(path: changed.path, mode: .snapshot).execute("UPDATE folders SET name = 'Renamed folder'")
        do { _ = try await a.repo.restoreRecords(from: changedPreview, recordIDs: [a.plasmid], folderID: nil); Issue.record("A changed backup was restored") }
        catch { #expect(error.localizedDescription.contains("changed since it was previewed")) }
        #expect(try tableCounts(a.url) == counts)
        try validate(a.url)
    }
}
