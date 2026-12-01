import Foundation
import Testing
@testable import SeqDeckCore

/// Regression tests for CDS consequences, export destination aliases and manifest verification.
extension AlignmentTranslationTests {
    /// Documented as unknown: an insertion at an internal exon boundary is not silently
    /// dropped, while one beside the CDS's own first base stays outside it.
    @Test func insertionsAtExonBoundariesAreUnknown() throws {
        // Exon 1 ATGAA (10–14), intron 15–26 (GTAAGTCCTTAG), exon 2 from 27.
        let reference = left + "ATGAA" + "GTAAGTCCTTAG" + "ACGTCTGGGCTGGCAGGACTCTTAA" + right
        let location = "join(11..15,28..52)"
        for bond in [15, 27] {
            let effect = try only(insert("CCC", at: bond, into: reference), reference: reference, location: location)
            #expect(effect.kind == .unknown && effect.notation == "p.?" && effect.note?.contains("boundary") == true, "bond \(bond)")
        }
        #expect(try analyze(insert("TTT", at: 10, into: reference), reference: reference, location: location).consequences.isEmpty)
        #expect(try analyze(insert("CCC", at: 20, into: reference), reference: reference, location: location).consequences.isEmpty)
        // Inside an exon the in-frame insertion is still named.
        #expect(try only(insert("GCA", at: 31, into: reference), reference: reference, location: location).notation == "p.Arg3_Leu4insAla")
    }
}

extension RepositoryTests {
    /// The library folder named by another spelling of the same directory: other letter case
    /// on a case-insensitive volume, or the Data-volume firmlink path.
    @Test func exportsRefuseLibraryFolderAliasesThatDifferAsText() async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importSequences(urls: [file(">one\nACGT\n")], folderID: nil)
        let before = try Data(contentsOf: databaseURL)
        var aliases = [URL]()
        let upper = URL(fileURLWithPath: directory.path.uppercased())
        if FileManager.default.fileExists(atPath: upper.path) { aliases.append(upper) } // case-insensitive volume
        for prefix in ["/System/Volumes/Data", "/System/Volumes/Data/private"] {
            let data = URL(fileURLWithPath: prefix + directory.resolvingSymlinksInPath().path)
            if FileManager.default.fileExists(atPath: data.path) { aliases.append(data) }
        }
        try #require(!aliases.isEmpty, "No alias of the temporary folder exists on this volume")
        // Resolution canonicalizes letter case and firmlinks of existing folders.
        for alias in aliases {
            for name in ["repository.sqlite", "export.gb"] {
                #expect(throws: (any Error).self, "\(alias.path)/\(name)") {
                    try SafeExport.write(Data("not a database".utf8), to: alias.appendingPathComponent(name), protecting: directory)
                }
            }
            for folder in [alias, alias.appendingPathComponent("Export")] {
                await #expect(throws: (any Error).self, "\(folder.path)") {
                    try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: folder, options: .fasta, protecting: directory)
                }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("export.gb").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Export").path))
        #expect(try Data(contentsOf: databaseURL) == before)
        #expect(try await repo.records().count == 1)
        // An ordinary outside folder is still accepted.
        let outside = exportDestination()
        defer { try? FileManager.default.removeItem(at: outside) }
        _ = try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: outside, options: .fasta, protecting: directory)
    }

    /// A manifest rewritten after the export (records dropped, a file re-described) must not
    /// verify as the export SeqDeck wrote.
    @Test func verifyingAgainstTheWrittenManifestRejectsARewrittenManifest() async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importSequences(urls: [file(">one\nACGT\n>two\nGGCC\n")], folderID: nil)
        let destination = exportDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination, options: .fasta, protecting: directory)
        #expect(try LibraryExport.verify(destination, expecting: result.manifest).isEmpty)

        // Drop the second record and change its file: the files still listed are intact.
        let manifestURL = destination.appendingPathComponent(LibraryExport.manifestName)
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var records = try #require(json["records"] as? [[String: Any]])
        let dropped = try #require((records[1]["files"] as? [[String: Any]])?.first?["path"] as? String)
        records.removeLast()
        json["records"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: manifestURL)
        try Data(">tampered\nTTTT\n".utf8).write(to: destination.appendingPathComponent(dropped))
        #expect(try LibraryExport.verify(destination).isEmpty, "Without the written manifest only listed files can be checked")
        let problems = try LibraryExport.verify(destination, expecting: result.manifest)
        #expect(problems.count == 1)
        #expect(problems.first?.contains(LibraryExport.manifestName) == true)
    }
}
