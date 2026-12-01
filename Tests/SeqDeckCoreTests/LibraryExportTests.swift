import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    func genbankText(locus: String, location: String) -> String {
        """
        LOCUS       \(locus)                 24 bp    DNA     circular
        DEFINITION  test plasmid.
        FEATURES             Location/Qualifiers
             misc_feature    \(location)
                             /label="site"
        ORIGIN
                1 acgtacgtac gtacgtacgt acgt
        //

        """
    }

    /// Outside the library folder (the database's directory), which exports refuse.
    func exportDestination() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckExportTests-\(UUID().uuidString)", isDirectory: true)
    }

    func listing(_ root: URL) throws -> [String] {
        let enumerator = FileManager.default.enumerator(atPath: root.path)!
        return (enumerator.allObjects as! [String]).sorted()
    }

    @Test func multiRecordGenBankKeepsOrderAndNamesFailures() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importSequences(urls: [file("a.fasta", ">first\nACGT\n>second\nGGCC\n")], folderID: nil)
        let parsed = try GenBank.parse(String(decoding: try await repo.genbank(ids: [ids[1], ids[0]]), as: UTF8.self))
        #expect(parsed.map(\.name) == ["second", "first"] && parsed.map(\.bases) == ["GGCC", "ACGT"])
        await #expect(throws: (any Error).self) { try await repo.genbank(ids: []) }
        let legacy = try await repo.importSequences(urls: [file("legacy.gb", genbankText(locus: "legacy", location: "3.9"))], folderID: nil)
        do { _ = try await repo.genbank(ids: ids + legacy); Issue.record("Expected a failure") }
        catch { #expect(error.localizedDescription.hasPrefix("‘legacy’: ")) }
    }

    @Test func libraryExportMirrorsFoldersWithChecksummedManifest() async throws {
        let repo = try Repository(url: databaseURL)
        let upper = try await repo.createFolder(name: "Plasmids", parentID: nil)
        let lower = try await repo.createFolder(name: "plasmids", parentID: nil) // same name on a case-insensitive volume
        let nested = try await repo.createFolder(name: "Freezer: A/1", parentID: upper)
        _ = try await repo.createFolder(name: "Empty", parentID: lower)
        let genbankSource = try file("pUC.gb", genbankText(locus: "pUCtest", location: "3..10"))
        let pairSource = try file("pair.fasta", ">pUC19\nACGTACGT\n>pUC19\nTTTTGGGG\n")
        let plasmid = try await repo.importSequences(urls: [genbankSource], folderID: upper)[0]
        let pair = try await repo.importSequences(urls: [pairSource], folderID: nested)
        let hidden = try await repo.importSequences(urls: [file("root.fasta", ">.hidden\nAC\n")], folderID: nil)[0]
        let legacy = try await repo.importSequences(urls: [file("legacy.gb", genbankText(locus: "legacy", location: "3.9"))], folderID: lower)[0]
        let gone = try await repo.importSequences(urls: [file("gone.fasta", ">gone\nGG\n")], folderID: lower)
        try await repo.setTrashed(ids: gone, trashed: true)
        let destination = exportDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination,
                                                  options: [.currentGenBank, .originalSources, .fasta], protecting: directory)
        let a = "Plasmids (\(upper.prefix(8)))", b = "plasmids (\(lower.prefix(8)))"
        let pairStems = pair.map { "pUC19 (\($0.prefix(8)))" }
        let expected = [
            "_hidden.fasta", "_hidden.gb", "manifest.json", "manifest.tsv", "root (original).fasta",
            a, "\(a)/Freezer- A-1", "\(a)/Freezer- A-1/pair (original).fasta",
            "\(a)/Freezer- A-1/\(pairStems[0]).fasta", "\(a)/Freezer- A-1/\(pairStems[0]).gb",
            "\(a)/Freezer- A-1/\(pairStems[1]).fasta", "\(a)/Freezer- A-1/\(pairStems[1]).gb",
            "\(a)/pUC (original).gb", "\(a)/pUCtest.fasta", "\(a)/pUCtest.gb",
            b, "\(b)/Empty", "\(b)/legacy (original).gb", "\(b)/legacy.fasta"
        ]
        #expect(try listing(destination) == expected.sorted())
        // Every manifest checksum matches the bytes now on disk; Trash is excluded.
        let manifest = try JSONDecoder().decode(LibraryExportManifest.self, from: Data(contentsOf: destination.appendingPathComponent("manifest.json")))
        #expect(manifest == result.manifest)
        #expect(Set(manifest.records.map(\.recordID)) == Set([plasmid, hidden, legacy] + pair))
        for file in manifest.records.flatMap(\.files) {
            let bytes = try Data(contentsOf: destination.appendingPathComponent(file.path))
            #expect(Repository.digest(bytes) == file.sha256 && bytes.count == file.bytes)
        }
        #expect(try LibraryExport.verify(destination).isEmpty)
        // Originals are byte-exact; records imported together share one copy.
        let entries = Dictionary(uniqueKeysWithValues: manifest.records.map { ($0.recordID, $0) })
        func original(_ id: String) throws -> Data {
            try Data(contentsOf: destination.appendingPathComponent(entries[id]!.files.first { $0.kind == "original" }!.path))
        }
        #expect(try original(plasmid) == Data(contentsOf: genbankSource))
        #expect(try original(pair[0]) == Data(contentsOf: pairSource))
        #expect(entries[pair[0]]!.files.last == entries[pair[1]]!.files.last)
        // Current content, identity and the problem that kept one GenBank file out.
        let record = try await repo.record(id: plasmid)
        let entry = entries[plasmid]!
        #expect(entry.versionID == record.versionID && entry.dnaSHA256 == record.sha256 && entry.topology == "circular" && entry.length == 24)
        #expect(entries[pair[0]]!.folderPath == "Plasmids / Freezer: A/1" && entries[pair[0]]!.problems.isEmpty)
        #expect(entries[legacy]!.files.map(\.kind) == ["fasta", "original"] && entries[legacy]!.problems.count == 1)
        #expect(result.problems.count == 1 && result.problems[0].hasPrefix("‘legacy’: GenBank not written"))
        let gb = try GenBank.parse(String(decoding: try original(plasmid), as: UTF8.self))
        #expect(try GenBank.parse(String(decoding: Data(contentsOf: destination.appendingPathComponent("\(a)/pUCtest.gb")), as: UTF8.self))[0].bases == gb[0].bases)
        let tsv = try String(contentsOf: destination.appendingPathComponent("manifest.tsv"), encoding: .utf8).split(separator: "\n")
        #expect(tsv.count == 1 + manifest.records.reduce(0) { $0 + max(1, $1.files.count) })
        // Exporting changed nothing.
        #expect(try await repo.record(id: plasmid).versionID == record.versionID)
        #expect(try await repo.records(trash: true).map(\.id) == gone)
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func libraryExportScopesFoldersAndTrash() async throws {
        let repo = try Repository(url: databaseURL)
        let parent = try await repo.createFolder(name: "Parent", parentID: nil)
        let child = try await repo.createFolder(name: "Child", parentID: parent)
        let trashFolder = try await repo.createFolder(name: "Trash", parentID: nil)
        let top = try await repo.importSequences(urls: [file("top.fasta", ">top\nACGT\n")], folderID: parent)
        let inner = try await repo.importSequences(urls: [file("inner.fasta", ">inner\nACGT\n")], folderID: child)
        let gone = try await repo.importSequences(urls: [file("gone.fasta", ">gone\nGG\n")], folderID: child)
        _ = try await repo.importSequences(urls: [file("named.fasta", ">named\nCC\n")], folderID: trashFolder)
        try await repo.setTrashed(ids: gone, trashed: true)
        let only = exportDestination(), nested = exportDestination(), withTrash = exportDestination()
        defer { for url in [only, nested, withTrash] { try? FileManager.default.removeItem(at: url) } }
        try await repo.exportLibrary(folderID: parent, includeSubfolders: false, to: only, options: .fasta, protecting: directory)
        #expect(try listing(only) == ["manifest.json", "manifest.tsv", "top.fasta"])
        let result = try await repo.exportLibrary(folderID: parent, includeSubfolders: true, to: nested, options: .fasta, protecting: directory)
        #expect(try listing(nested) == ["Child", "Child/inner.fasta", "manifest.json", "manifest.tsv", "top.fasta"])
        #expect(result.manifest.records.map(\.recordID) == top + inner)
        // Trash is a reserved export folder; a library folder of that name is disambiguated.
        let all = try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: withTrash, options: .fasta, includeTrash: true, protecting: directory)
        #expect(try listing(withTrash) == ["Parent", "Parent/Child", "Parent/Child/inner.fasta", "Parent/top.fasta", "Trash", "Trash/Parent", "Trash/Parent/Child",
                                           "Trash/Parent/Child/gone.fasta", "Trash (\(trashFolder.prefix(8)))", "Trash (\(trashFolder.prefix(8)))/named.fasta",
                                           "manifest.json", "manifest.tsv"].sorted())
        #expect(all.manifest.records.filter(\.trashed).map(\.recordID) == gone)
    }

    @Test func libraryExportRefusesLibraryAndOccupiedDestinations() async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importSequences(urls: [file("a.fasta", ">a\nACGT\n")], folderID: nil)
        let outside = exportDestination()
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = outside.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        let protected = outside.appendingPathComponent("Protected", isDirectory: true)
        try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: false)
        let before = try listing(directory)
        for target: URL in [directory!, directory.appendingPathComponent("Exports"), repo.backupDirectory.appendingPathComponent("x"),
                       link, link.appendingPathComponent("inside"), protected, protected.appendingPathComponent("x")] {
            await #expect(throws: (any Error).self) {
                try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: target, options: .fasta, protecting: protected)
            }
        }
        #expect(try listing(directory) == before)
        // Existing files are never overwritten; an empty folder (or one with only .DS_Store) is accepted.
        let occupied = outside.appendingPathComponent("occupied")
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: occupied.appendingPathComponent("a.fasta"))
        await #expect(throws: (any Error).self) {
            try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: occupied, options: .fasta, protecting: protected)
        }
        #expect(try listing(occupied) == ["a.fasta"])
        #expect(try Data(contentsOf: occupied.appendingPathComponent("a.fasta")) == Data("keep".utf8))
        let finderFolder = outside.appendingPathComponent("finder")
        try FileManager.default.createDirectory(at: finderFolder, withIntermediateDirectories: false)
        try Data().write(to: finderFolder.appendingPathComponent(".DS_Store"))
        try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: finderFolder, options: .fasta, protecting: protected)
        #expect(try listing(finderFolder) == [".DS_Store", "a.fasta", "manifest.json", "manifest.tsv"])
        await #expect(throws: (any Error).self) {
            try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: outside.appendingPathComponent("none"), options: [], protecting: protected)
        }
    }

    @Test func cancelledLibraryExportRemovesWhatItWrote() async throws {
        let repo = try Repository(url: databaseURL)
        let folder = try await repo.createFolder(name: "Folder", parentID: nil)
        _ = try await repo.importSequences(urls: [file("a.fasta", ">a\nACGT\n")], folderID: folder)
        let created = exportDestination(), existing = exportDestination()
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        defer { for url in [created, existing] { try? FileManager.default.removeItem(at: url) } }
        for destination in [created, existing] {
            let task = Task { () async throws -> LibraryExportResult in
                withUnsafeCurrentTask { $0?.cancel() }
                return try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination, options: .fasta, protecting: directory)
            }
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        #expect(!FileManager.default.fileExists(atPath: created.path))
        #expect(try listing(existing).isEmpty)
    }

    @Test func exportNamesAreSafeAndUnique() {
        #expect(LibraryExport.safeName(" a/b:c ") == "a-b-c" && LibraryExport.safeName("..x") == "_.x" && LibraryExport.safeName("   ") == "Untitled")
        #expect(LibraryExport.safeName(String(repeating: "é", count: 200)).utf8.count <= 150)
        var used = Set<String>()
        let names = LibraryExport.disambiguate([("11111111-a", "Alpha"), ("22222222-b", "alpha"), ("33333333-c", "Beta")], used: &used)
        #expect(names == ["11111111-a": "Alpha (11111111)", "22222222-b": "alpha (22222222)", "33333333-c": "Beta"])
        #expect(LibraryExport.unique("Beta", "", used: &used) == "Beta 2" && LibraryExport.unique("x", ".gb", used: &used) == "x.gb")
    }
}
