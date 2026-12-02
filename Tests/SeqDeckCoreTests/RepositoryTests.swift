import Foundation

import Testing
import CSQLite
@testable import SeqDeckCore

@Suite final class RepositoryTests {
    var directory: URL!
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
    var databaseURL: URL { directory.appendingPathComponent("repository.sqlite") }
    func file(_ name: String, _ contents: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    func file(_ contents: String) throws -> URL { try file("input.fasta", contents) }

    @Test func testDNAValidationAndNormalization() throws {
        let records = try FASTA.parse(">alpha description\r\nacgt rysw\r\nKMBDHVN\r\n>beta\r\nAAA\r\n")
        #expect(records.count == 2)
        #expect(records[0].name == "alpha description")
        #expect(records[0].bases == "ACGTRYSWKMBDHVN")
        for invalid in ["", "ACGT", ">\nACGT", ">empty", ">a\nACGU", ">a\nAC-GT", ">a\nAC1GT", ">a\nACGT\n>b", ">a\nAC💥GT", ">a\nAſGT"] {
            #expect(throws: (any Error).self) { try FASTA.parse(invalid) }
        }
    }

    @Test func testPersistentImportSearchOpenTrashRestoreWorkflow() async throws {
        let repo = try Repository(url: databaseURL)
        let parent = try await repo.createFolder(name: "Plasmids", parentID: nil)
        let folder = try await repo.createFolder(name: "Freezer A", parentID: parent)
        let source = try file(">pAlpha full header\nacgtn\n>pBeta\nCCGG\n")
        let ids = try await repo.importFASTA(urls: [source], folderID: folder)
        #expect(ids.count == 2)
        await repo.closeForRelaunch()
        let reopened = try Repository(url: databaseURL)
        let folders = try await reopened.folders()
        #expect(folders.first { $0.id == folder }?.parentID == parent)
        let records = try await reopened.records(folderID: folder)
        #expect(Set(records.map(\.id)) == Set(ids))
        let record = try await reopened.record(id: ids[0])
        #expect(record.bases == "ACGTN")
        #expect(record.summary.length == 5)
        #expect(record.gcPercent == 40)
        #expect(record.originalHeader == "pAlpha full header")
        let search = try await reopened.records(search: "ALPHA")
        #expect(search.count == 1)
        let folderSearch = try await reopened.records(search: "freezer")
        #expect(folderSearch.count == 2)
        let sourceSearch = try await reopened.records(search: "input.fasta")
        #expect(sourceSearch.count == 2)
        try await reopened.setTrashed(ids: ids, trashed: true)
        let live = try await reopened.records()
        let trash = try await reopened.records(trash: true)
        #expect(live.isEmpty)
        #expect(trash.count == 2)
        try await reopened.setTrashed(ids: ids, trashed: false)
        let restored = try await reopened.record(id: ids[0])
        #expect(restored.bases == record.bases)
        #expect(restored.sha256 == record.sha256)
        #expect(restored.summary.folderID == folder)
        #expect(restored.summary.deletedAt == nil)
        let integrity = try await reopened.integrityCheck()
        #expect(integrity == "ok")
    }

    @Test func testEntireImportRollsBackAndSourcesAreRetained() async throws {
        let repo = try Repository(url: databaseURL)
        let good = try file("good.fasta", ">good\nACGT\n")
        let bad = try file("bad.fasta", ">bad\nACUT\n")
        do { _ = try await repo.importFASTA(urls: [good, bad], folderID: nil); Issue.record("Invalid file was accepted") }
        catch {}
        let empty = try await repo.records()
        #expect(empty.isEmpty)
        do { _ = try await repo.importFASTA(urls: [good], folderID: "missing"); Issue.record("Broken foreign key accepted") }
        catch {}
        let db = try SQLite(path: databaseURL.path)
        #expect(try db.query("SELECT count(*) AS n FROM imports").first?.int("n") == 0)
        _ = try await repo.importFASTA(urls: [good], folderID: nil)
        let bytes = try db.query("SELECT original_bytes FROM imports").first?["original_bytes"]
        if case .blob(let stored) = bytes { #expect(stored == (try Data(contentsOf: good))) }
        else { Issue.record("Source bytes missing") }
    }

    @Test func testBulkMutationRollsBackAndDuplicateNamesStayDistinct() async throws {
        let repo = try Repository(url: databaseURL)
        let url = try file(">same\nACGT\n>same\nTTTT\n")
        let ids = try await repo.importFASTA(urls: [url], folderID: nil)
        #expect(ids[0] != ids[1])
        do { try await repo.setTrashed(ids: ids + ["missing"], trashed: true); Issue.record("Missing ID accepted") }
        catch {}
        let records = try await repo.records()
        #expect(records.count == 2)
        let injection = try await repo.records(search: "%' OR 1=1 --")
        #expect(injection.isEmpty)
    }

    @Test func testFutureSchemaIsRejectedWithoutReset() async throws {
        let db = try SQLite(path: databaseURL.path)
        try db.execute("PRAGMA user_version = 999")
        try db.execute("CREATE TABLE sentinel (value TEXT)")
        try db.execute("INSERT INTO sentinel VALUES ('preserved')")
        db.close()
        #expect(throws: (any Error).self) { try Repository(url: self.databaseURL) }
        let reader = try SQLite(path: databaseURL.path, mode: .readOnly)
        #expect(try reader.query("SELECT value FROM sentinel").first?.string("value") == "preserved")
        #expect(try reader.query("PRAGMA user_version").first?.int("user_version") == 999)
    }

    @Test func testCorruptedPayloadIsDetectedAndNeverOverwritten() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importFASTA(urls: [file(">test\nACGT\n")], folderID: nil)
        let db = try SQLite(path: databaseURL.path)
        try db.execute("UPDATE records SET bases = 'AAAA' WHERE id = ?", [.text(ids[0])])
        do { _ = try await repo.record(id: ids[0]); Issue.record("Checksum mismatch was missed") }
        catch { #expect(error.localizedDescription.contains("Integrity check")) }
        #expect(try db.query("SELECT bases FROM records").first?.string("bases") == "AAAA")
    }

    @Test func testTenThousandRecordsRemainSearchable() async throws {
        let repo = try Repository(url: databaseURL)
        let library = try await repo.createFolder(name: "Library", parentID: nil)
        let freezer = try await repo.createFolder(name: "Freezer A", parentID: library)
        let shelf = try await repo.createFolder(name: "Shelf 4", parentID: freezer)
        let input = (0..<10_000).map { ">plasmid-\($0)\nACGTACGT\n" }.joined()
        let ids = try await repo.importFASTA(urls: [file(input)], folderID: shelf)
        #expect(ids.count == 10_000)
        let start = Date()
        let found = try await repo.records(search: "plasmid-9999")
        #expect(found.count == 1)
        print("10,000-record substring search: \(Date().timeIntervalSince(start)) seconds")
        let all = try await repo.records()
        #expect(all.count == 10_000)
        for query in ["plasmid-9999", "Library / Freezer A", "not-present-anywhere"] {
            var durations: [Double] = []
            var count = 0
            for _ in 0..<7 {
                let started = Date()
                count = try await repo.records(search: query).count
                durations.append(Date().timeIntervalSince(started) * 1000)
            }
            print("Global search [\(query)], \(count) hits: median \(durations.sorted()[3]) ms, max \(durations.max()!) ms")
        }
    }
}

extension Repository {
    /// Simulate a pre-locking external writer on a disposable, already initialized
    /// library. The public initializer must refuse a second live connection.
    static func legacyWriter(at url: URL) throws -> Repository {
        try Repository(connection: SQLite(path: url.path, mode: .session), url: url,
                       backupDirectory: url.deletingLastPathComponent().appendingPathComponent("Backups"))
    }

    func closeForRelaunch() { db.close() }
}
