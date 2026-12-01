import Foundation
import Testing
@testable import SeqDeckCore

/// ADR 0002, Consequences: a GenBank export of DNA changed since import leaves ACCESSION and
/// VERSION blank and records the original as "derived from". Temporary repositories only.
extension RepositoryTests {
    func accessioned(_ repo: Repository, version: String = "L09137.2", dna: String = "ATGAAATTTTAAGGGCCCATTGCAGGATCC") async throws -> String {
        let text = """
            LOCUS       pDemo                     \(dna.count) bp    DNA     circular SYN 01-JAN-2026
            DEFINITION  Demo vector.
            ACCESSION   L09137 X00001
            VERSION     \(version)
            FEATURES             Location/Qualifiers
                 misc_feature    4..9
                                 /label="core"
            ORIGIN
                    1 \(dna.lowercased())
            //

            """
        return try await repo.importSequences(urls: [file("demo.gb", text)], folderID: nil)[0]
    }

    func lines(_ data: Data) -> [String] { String(decoding: data, as: UTF8.self).components(separatedBy: "\n") }

    @Test func identityResolutionKeepsOrBlanksThePublicIdentity() {
        let metadata = RecordMetadata(locus: "pDemo", definition: "Demo.", accession: "L09137 X00001", version: "L09137.2  GI:209208")
        #expect(GenBankIdentity.resolve(metadata, dnaChanged: false) == GenBankIdentity(accession: "L09137 X00001", version: "L09137.2  GI:209208", derivedFrom: nil))
        #expect(GenBankIdentity.resolve(metadata, dnaChanged: true) == GenBankIdentity(accession: "", version: "", derivedFrom: "L09137.2"))
        let accessionOnly = RecordMetadata(locus: "pDemo", definition: "", accession: "L09137 X00001", version: "")
        #expect(GenBankIdentity.resolve(accessionOnly, dnaChanged: true).derivedFrom == "L09137")
        let none = RecordMetadata(locus: "pDemo", definition: "", accession: " ", version: "")
        #expect(GenBankIdentity.resolve(none, dnaChanged: true) == GenBankIdentity(accession: "", version: "", derivedFrom: nil))
        #expect(GenBankIdentity.resolve(nil, dnaChanged: true) == GenBankIdentity(accession: "", version: "", derivedFrom: nil))
    }

    @Test func dnaOperationsBlankAccessionUntilTheDNAMatchesTheImportAgain() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await accessioned(repo)
        #expect(try await repo.dnaChangedSinceImport(recordID: id) == false)
        let original = lines(try await repo.genbank(recordID: id))
        #expect(original.contains("ACCESSION   L09137 X00001") && original.contains("VERSION     L09137.2"))
        #expect(!original.contains { $0.contains("Derived from") })

        // Topology and annotations are not DNA: the accession still describes these bases.
        let v1 = try await repo.record(id: id).versionID
        let linear = try #require(try await repo.setTopology(recordID: id, to: .linear, expectedCurrentVersionID: v1))
        #expect(try await repo.dnaChangedSinceImport(recordID: id) == false)
        #expect(lines(try await repo.genbank(recordID: id)).contains("VERSION     L09137.2"))

        let edited = try #require(try await repo.commitDNAOperation(.edit(EditScript([.replace(start: 0, end: 0, bases: "GG")])), recordID: id,
                                                                    expectedCurrentVersionID: linear))
        _ = edited
        #expect(try await repo.dnaChangedSinceImport(recordID: id))
        #expect(try await repo.genBankIdentity(recordID: id) == GenBankIdentity(accession: "", version: "", derivedFrom: "L09137.2"))
        let exported = try await repo.genbank(recordID: id)
        let text = lines(exported)
        #expect(!text.contains { $0.hasPrefix("ACCESSION") || $0.hasPrefix("VERSION") })
        #expect(text.contains("            Derived from :: \"L09137.2\""))
        // Stored metadata is unchanged, and the export reimports with its name and locus.
        #expect(try await repo.record(id: id).metadata?.version == "L09137.2")
        let reread = try GenBank.parse(String(decoding: exported, as: UTF8.self))[0]
        #expect(reread.name == "pDemo" && reread.metadata?.locus == "pDemo" && reread.metadata?.accession == "" && reread.metadata?.version == "")
        #expect(reread.bases == "GG" + "ATGAAATTTTAAGGGCCCATTGCAGGATCC")
        // Library exports apply the same rule.
        #expect(try await repo.genbank(ids: [id]) == exported)

        // Undo reproduces the imported DNA, so the original identity applies again.
        try await repo.undoContent(recordID: id)
        #expect(try await repo.dnaChangedSinceImport(recordID: id) == false)
        #expect(lines(try await repo.genbank(recordID: id)).contains("ACCESSION   L09137 X00001"))
    }

    @Test func duplicatesFollowTheirSourceLineage() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await accessioned(repo)
        let v1 = try await repo.record(id: id).versionID
        _ = try await repo.commitDNAOperation(.reverseComplement, recordID: id, expectedCurrentVersionID: v1)
        // The duplicate's own first version already holds changed DNA.
        let copy = try await repo.duplicateRecord(id: id, name: "pDemo copy", folderID: nil)
        #expect(try await repo.dnaChangedSinceImport(recordID: copy))
        #expect(try await repo.genBankIdentity(recordID: copy).derivedFrom == "L09137.2")
        // A duplicate of the unchanged version keeps the accession.
        let early = try await repo.duplicateRecord(id: id, versionID: v1, name: "pDemo original", folderID: nil)
        #expect(try await repo.dnaChangedSinceImport(recordID: early) == false)
        #expect(try await repo.genBankIdentity(recordID: early).version == "L09137.2")
    }

    @Test func exchangedCopiesRetainTheOriginalGenBankAccessionLineage() async throws {
        let aURL = libraryURL("A")
        let a = try Repository(url: aURL)
        let original = "ATGAAATTTTAAGGGCCCATTGCAGGATCC"
        let id = try await accessioned(a, dna: original)
        let v1 = try await a.record(id: id).versionID
        _ = try await a.commitDNAOperation(.reverseComplement, recordID: id, expectedCurrentVersionID: v1)
        let duplicate = try await a.duplicateRecord(id: id, name: "Edited copy", folderID: nil)
        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        let backup = try await a.backup(to: directory.appendingPathComponent("lineage.sqlite"))
        let restored = try await b.restoreRecords(from: b.previewBackup(at: backup), recordIDs: [duplicate], folderID: nil)[0]
        let headBundle = try bundleURL("lineage-head")
        try await a.exportBundle(recordIDs: [id], to: headBundle, protecting: aURL.deletingLastPathComponent())
        let bundled = try await b.importBundle(b.previewBundle(at: headBundle), folderID: nil)[0]
        let fullBundle = try bundleURL("lineage-full-duplicate")
        try await a.exportBundle(recordIDs: [duplicate], history: .full, to: fullBundle, protecting: aURL.deletingLastPathComponent())
        let full = try await b.importBundle(b.previewBundle(at: fullBundle), folderID: nil)[0]

        for copy in [restored, bundled, full] {
            let actual = try await b.genBankIdentity(recordID: copy)
            #expect(actual == GenBankIdentity(accession: "", version: "", derivedFrom: "L09137.2"))
            #expect(try await b.originalSource(recordID: copy).bytes == a.originalSource(recordID: id).bytes)
            let version = try await b.record(id: copy).versionID
            _ = try await b.commitDNAOperation(.reverseComplement, recordID: copy, expectedCurrentVersionID: version)
            #expect(try await b.record(id: copy).bases == original)
            #expect(try await b.genBankIdentity(recordID: copy).version == "L09137.2")
            try await b.undoContent(recordID: copy)
            #expect(try await b.genBankIdentity(recordID: copy) == actual)
        }
        try validate(bURL)
    }

    @Test func clippedRegionsOfChangedDNASayDerivedFrom() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await accessioned(repo)
        let v1 = try await repo.record(id: id).versionID
        let unchanged = try await repo.record(id: id)
        let region = try #require(SequenceRegion(start: 2, count: 10, length: unchanged.bases.utf8.count, circular: true))
        let plain = try RegionExport.clip(unchanged, region: region, identity: try await repo.genBankIdentity(recordID: id))
        #expect(plain.record.summary.definition == "Region 3..12 of pDemo (L09137.2)" && plain.derivedFrom == nil)

        _ = try await repo.commitDNAOperation(.setOrigin(base: 5), recordID: id, expectedCurrentVersionID: v1)
        let rotated = try await repo.record(id: id)
        let clipped = try RegionExport.clip(rotated, region: region, identity: try await repo.genBankIdentity(recordID: id))
        #expect(clipped.record.summary.definition == "Region 3..12 of pDemo (derived from L09137.2)")
        let text = lines(try clipped.genbank())
        #expect(!text.contains { $0.hasPrefix("ACCESSION") || $0.hasPrefix("VERSION") })
        #expect(text.contains("            Derived from :: \"L09137.2\""))
        #expect(try GenBank.parse(text.joined(separator: "\n"))[0].name == clipped.record.summary.name)
    }

    /// A captured version keeps its own identity after the head moves; a struct that is not a
    /// stored version of its record is refused rather than described.
    @Test func capturedVersionsKeepTheirOwnIdentity() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await accessioned(repo)
        let original = try await repo.record(id: id)
        try await repo.commitDNAOperation(.edit(EditScript([.replace(start: 3, end: 4, bases: "G")])), recordID: id,
                                          expectedCurrentVersionID: original.versionID)
        let edited = try await repo.record(id: id)
        let derived = GenBankIdentity(accession: "", version: "", derivedFrom: "L09137.2")
        let accession = GenBankIdentity(accession: "L09137 X00001", version: "L09137.2", derivedFrom: nil)
        #expect(try await repo.genBankIdentity(of: edited) == derived)
        try await repo.undoContent(recordID: id)
        #expect(try await repo.record(id: id).bases == original.bases)
        #expect(try await repo.genBankIdentity(recordID: id) == accession)
        #expect(try await repo.genBankIdentity(of: edited) == derived)
        #expect(try await repo.genBankIdentity(of: original) == accession)

        func refusal(_ record: DNARecord) async -> String? {
            do { _ = try await repo.genBankIdentity(of: record); return nil } catch { return error.localizedDescription }
        }
        // The original version's ID and checksum with the edited bases would otherwise claim the accession.
        let altered = DNARecord(summary: original.summary, bases: edited.bases, originalHeader: original.originalHeader,
                                sha256: original.sha256, topology: original.topology, metadata: original.metadata, features: original.features)
        #expect(await refusal(altered) == "Missing or invalid historical version.")
        let other = try await repo.record(id: accessioned(repo))
        let s = other.summary
        let foreign = DNARecord(summary: RecordSummary(id: id, folderID: s.folderID, name: s.name, folderPath: s.folderPath, length: s.length,
                                                       sourceName: s.sourceName, importedAt: s.importedAt, deletedAt: nil,
                                                       currentVersionID: other.versionID),
                                bases: other.bases, originalHeader: other.originalHeader, sha256: other.sha256, topology: other.topology,
                                metadata: other.metadata, features: other.features)
        #expect(await refusal(foreign) == "Missing or invalid historical version.")
        #expect(try await repo.genBankIdentity(of: other) == accession)
    }

    @Test func genBankExportNamesTheVersionItEncodes() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await accessioned(repo)
        for name in ["pDemo", "pDemo renamed"] {
            if name != "pDemo" { try await repo.renameRecord(id: id, name: name) }
            let export = try await repo.genbankExport(recordID: id)
            #expect(export.name == name)
            #expect(try await repo.record(id: id).summary.name == name)
            #expect(try GenBank.parse(String(decoding: export.data, as: UTF8.self))[0].name == name)
            #expect(try await repo.genbank(recordID: id) == export.data)
        }
    }
}
