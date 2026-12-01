import Foundation
import Testing
@testable import SeqDeckCore

/// Collects values reported from the repository actor.
private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[Int]] = []
    func append(_ done: Int, _ total: Int) { lock.lock(); values.append([done, total]); lock.unlock() }
    var all: [[Int]] { lock.lock(); defer { lock.unlock() }; return values }
}

extension RepositoryTests {
    @Test func originalSourcesExportIsByteExactSharedAndUniquelyNamed() async throws {
        let repo = try Repository(url: databaseURL)
        let pairSource = try file("pair.fasta", ">one\nACGT\n>two\nGGCC\n")
        let pair = try await repo.importSequences(urls: [pairSource], folderID: nil)
        // Another import with the same file name and different bytes.
        let elsewhere = directory.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let otherSource = elsewhere.appendingPathComponent("pair.fasta")
        try Data(">three\nTTTT\n".utf8).write(to: otherSource)
        let other = try await repo.importSequences(urls: [otherSource], folderID: nil)
        let plasmidSource = try file(".hidden.gb", genbankText(locus: "pUCtest", location: "3..10"))
        let plasmid = try await repo.importSequences(urls: [plasmidSource], folderID: nil)
        let before = try await repo.record(id: plasmid[0]).versionID
        let destination = exportDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        // Records imported together share one file; a repeated ID is exported once.
        let result = try await repo.exportOriginalSources(ids: pair + other + plasmid + [pair[0]], to: destination, protecting: directory)
        #expect(result.files == ["pair.fasta", "pair 2.fasta", "_hidden.gb"])
        #expect(result.recordCount == 4 && result.problems.isEmpty && result.directory == destination.standardizedFileURL)
        #expect(try listing(destination) == ["_hidden.gb", "pair 2.fasta", "pair.fasta"])
        #expect(try Data(contentsOf: destination.appendingPathComponent("pair.fasta")) == Data(contentsOf: pairSource))
        #expect(try Data(contentsOf: destination.appendingPathComponent("pair 2.fasta")) == Data(contentsOf: otherSource))
        #expect(try Data(contentsOf: destination.appendingPathComponent("_hidden.gb")) == Data(contentsOf: plasmidSource))
        // Exporting changed nothing.
        #expect(try await repo.record(id: plasmid[0]).versionID == before)
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func originalSourcesExportRefusesUnsafeDestinationsAndRollsBack() async throws {
        let repo = try Repository(url: databaseURL)
        let good = try await repo.importSequences(urls: [file("good.fasta", ">good\nACGT\n")], folderID: nil)
        let bad = try await repo.importSequences(urls: [file("bad.fasta", ">bad\nGGCC\n")], folderID: nil)
        await #expect(throws: (any Error).self) { try await repo.exportOriginalSources(ids: [], to: exportDestination(), protecting: directory) }
        let before = try listing(directory)
        for target in [directory!, directory.appendingPathComponent("Exports"), repo.backupDirectory.appendingPathComponent("x")] {
            await #expect(throws: (any Error).self) { try await repo.exportOriginalSources(ids: good, to: target, protecting: directory) }
        }
        #expect(try listing(directory) == before)
        // An occupied folder is refused and left exactly as it was.
        let occupied = exportDestination()
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: occupied) }
        try Data("keep".utf8).write(to: occupied.appendingPathComponent("good.fasta"))
        await #expect(throws: (any Error).self) { try await repo.exportOriginalSources(ids: good, to: occupied, protecting: directory) }
        #expect(try listing(occupied) == ["good.fasta"] && Data(contentsOf: occupied.appendingPathComponent("good.fasta")) == Data("keep".utf8))

        // A damaged original is reported by name; the others are still written.
        // Schema 4 guards original imports in SQL, so the damage simulates an external tool.
        let raw = try SQLite(path: databaseURL.path)
        let guardSQL = try #require(raw.query("SELECT sql FROM sqlite_master WHERE name = 'imports_no_update'").first).string("sql")
        try raw.execute("DROP TRIGGER imports_no_update")
        try raw.execute("UPDATE imports SET original_bytes = x'41414141' WHERE id = (SELECT import_id FROM records WHERE id = ?)", [.text(bad[0])])
        try raw.execute(guardSQL)
        let partial = exportDestination(), failed = exportDestination(), cancelled = exportDestination()
        defer { for url in [partial, failed, cancelled] { try? FileManager.default.removeItem(at: url) } }
        let result = try await repo.exportOriginalSources(ids: bad + good, to: partial, protecting: directory)
        #expect(result.files == ["good.fasta"] && result.recordCount == 1)
        #expect(result.problems.count == 1 && result.problems[0].hasPrefix("‘bad’: "))
        #expect(try listing(partial) == ["good.fasta"])
        // With nothing exportable the run fails and removes the folder it created.
        await #expect(throws: (any Error).self) { try await repo.exportOriginalSources(ids: bad, to: failed, protecting: directory) }
        #expect(!FileManager.default.fileExists(atPath: failed.path))
        // Cancellation removes what the run wrote.
        let task = Task { () async throws -> OriginalSourcesExportResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await repo.exportOriginalSources(ids: good, to: cancelled, protecting: directory)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: cancelled.path))
    }

    @Test func libraryExportReportsProgressPerRecord() async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importSequences(urls: [file("three.fasta", ">a\nACGT\n>b\nGGCC\n>c\nTTAA\n")], folderID: nil)
        let destination = exportDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        let reports = Reports()
        try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination, options: .fasta, protecting: directory,
                                     progress: { reports.append($0, $1) })
        #expect(reports.all == [[0, 3], [1, 3], [2, 3], [3, 3]])
    }
}

extension RegionExportTests {
    @Test func proteinTextMatchesProteinFASTA() throws {
        let source = try record(.circular, [("CDS", "join(111..120,1..8)", []), ("misc_feature", "5..20", [])])
        let fasta = String(decoding: try RegionExport.proteinFASTA(source, region: region(110, 18), frame: 0, reverse: true), as: UTF8.self)
        #expect(try RegionExport.protein(source, region: region(110, 18), frame: 0, reverse: true) == fasta.split(separator: "\n")[1])
        let cds = String(decoding: try RegionExport.proteinFASTA(feature: source.features[0], in: source), as: UTF8.self)
        let protein = try RegionExport.protein(feature: source.features[0], in: source)
        #expect(cds.split(separator: "\n")[1] == protein && !protein.hasSuffix("*"))
        // Only a CDS has a DNA-derived translation; a selection needs one complete codon.
        #expect(throws: (any Error).self) { try RegionExport.protein(feature: source.features[1], in: source) }
        #expect(throws: (any Error).self) { try RegionExport.protein(source, region: region(4, 2), frame: 0, reverse: false) }
    }
}
