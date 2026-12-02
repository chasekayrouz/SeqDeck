import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    @Test func fastaAndOriginalExportsAreLossless() async throws {
        let repo = try Repository(url: databaseURL)
        let bytes = Data(">alpha description\r\nacgtrysw\r\n>beta\r\nNNNN\r\n".utf8)
        let source = directory.appendingPathComponent("original.fasta")
        try bytes.write(to: source)
        let ids = try await repo.importFASTA(urls: [source], folderID: nil)
        #expect(String(decoding: try await repo.fasta(ids: [ids[0]]), as: UTF8.self) == ">alpha description\nACGTRYSW\n")
        #expect(String(decoding: try await repo.fasta(ids: ids), as: UTF8.self) == ">alpha description\nACGTRYSW\n>beta\nNNNN\n")
        let original = try await repo.originalSource(recordID: ids[1])
        #expect(original.filename == "original.fasta")
        #expect(original.bytes == bytes)
        try await repo.renameRecord(id: ids[1], name: "renamed")
        #expect(try await repo.originalSource(recordID: ids[1]).bytes == bytes)
    }

    @Test func unopenedRecoveryValidatesAndPreservesDamagedFiles() async throws {
        let original = try Repository(url: databaseURL)
        let id = try await original.importFASTA(urls: [file(">safe\nACGT\n")], folderID: nil)[0]
        let backup = try await original.backup()
        let damaged = directory.appendingPathComponent("damaged.sqlite")
        try Data("not SQLite but valuable evidence".utf8).write(to: damaged)
        #expect(throws: (any Error).self) { _ = try Repository(url: damaged) }
        let invalid = try file("invalid.sqlite", "not a backup")
        #expect(throws: (any Error).self) { _ = try Repository.recoverUnopened(at: damaged, from: invalid) }
        let newer = directory.appendingPathComponent("newer-recovery.sqlite")
        try FileManager.default.copyItem(at: backup, to: newer)
        try SQLite(path: newer.path, mode: .snapshot).execute("PRAGMA user_version = 99")
        #expect(throws: (any Error).self) { _ = try Repository.recoverUnopened(at: damaged, from: newer) }
        #expect(try Data(contentsOf: damaged) == Data("not SQLite but valuable evidence".utf8))
        let (reopened, evidence) = try Repository.recoverUnopened(at: damaged, from: backup)
        #expect(try await reopened.record(id: id).bases == "ACGT")
        #expect(evidence != nil)
        #expect(try Data(contentsOf: evidence!.appendingPathComponent("damaged.sqlite")) == Data("not SQLite but valuable evidence".utf8))
    }

    @Test func unopenedRecoveryFailureKeepsCurrentBytes() async throws {
        let source = try Repository(url: databaseURL)
        _ = try await source.importFASTA(urls: [file(">a\nAAAA\n")], folderID: nil)
        let backup = try await source.backup(to: directory.appendingPathComponent("valid.sqlite"))
        let damaged = directory.appendingPathComponent("broken.sqlite")
        let bytes = Data("damaged contents".utf8)
        try bytes.write(to: damaged)
        try Data("block backup directory".utf8).write(to: directory.appendingPathComponent("Backups"))
        #expect(throws: (any Error).self) { _ = try Repository.recoverUnopened(at: damaged, from: backup) }
        #expect(try Data(contentsOf: damaged) == bytes)
    }

    @Test func syntheticTwentyFiveThousandRecordDurability() async throws {
        let started = Date()
        let repo = try Repository(url: databaseURL)
        let parent = try await repo.createFolder(name: "Library", parentID: nil)
        let nested = try await repo.createFolder(name: "Freezer", parentID: parent)
        var input = String()
        input.reserveCapacity(5_000_000)
        for index in 0..<25_000 {
            input += ">plasmid-\(index) variant\n"
            input += String(repeating: index.isMultiple(of: 3) ? "ACGTRYSWKMBDHVN" : "ACGT", count: 5 + index % 13) + "\n"
        }
        let source = try file("synthetic.fasta", input)
        let ids = try await repo.importFASTA(urls: [source], folderID: nested)
        let imported = Date()
        #expect(ids.count == 25_000)
        await repo.closeForRelaunch()
        let reopened = try Repository(url: databaseURL)
        let opened = Date()
        #expect(try await reopened.records(search: "plasmid-24999").count == 1)
        let searched = Date()
        #expect(try await reopened.records(folderID: nested).count == 25_000)
        let navigated = Date()
        try await reopened.moveRecords(ids: Array(ids.prefix(1000)), toFolderID: parent)
        let moved = Date()
        #expect(try await reopened.records(folderID: parent).count == 1000)
        let backup = try await reopened.backup()
        let backedUp = Date()
        let fasta = try await reopened.fasta(ids: Array(ids.prefix(2000)))
        let exported = Date()
        #expect(String(decoding: fasta, as: UTF8.self).components(separatedBy: "\n>").count == 2000)
        _ = try await reopened.restore(from: backup)
        let restored = Date()
        #expect(try await reopened.records(folderID: nested).count == 24_000)
        #expect(try await reopened.record(id: ids[0]).bases == String(repeating: "ACGTRYSWKMBDHVN", count: 5))
        print("25k synthetic timings seconds: import=\(imported.timeIntervalSince(started)), open=\(opened.timeIntervalSince(imported)), search=\(searched.timeIntervalSince(opened)), folder=\(navigated.timeIntervalSince(searched)), move=\(moved.timeIntervalSince(navigated)), backup=\(backedUp.timeIntervalSince(moved)), FASTA 2k=\(exported.timeIntervalSince(backedUp)), restore=\(restored.timeIntervalSince(exported))")
    }
}
