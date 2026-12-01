import Foundation
import Testing
@testable import SeqDeckCore

/// Synthetic long-name export regression; no laboratory data.
struct GenBankLongLocusRegressionTests {
    @Test(arguments: [180, 6000]) func importedLongLocusExportsCurrentAnnotations(length: Int) async throws {
        try await roundTrip(name: "pExample_EnzymeVariant_Verified_2026", length: length, fasta: false)
    }
    @Test(arguments: ["pExample_EnzymeVariant_Verified_2026", "Long FASTA construct with spaces and \"quotes\" Ω :: name"])
    func longFASTAExportsCurrentAnnotations(name: String) async throws {
        try await roundTrip(name: name, length: 6000, fasta: true)
    }
    @Test func shortLocusKeepsExistingHeader() async throws {
        try await roundTrip(name: "pShort", length: 180, fasta: false)
    }
    private func roundTrip(name: String, length: Int, fasta: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(fasta ? "long.fasta" : "long.gb")
        let dna = String(repeating: "ATGAAA", count: length / 6)
        let text = fasta ? ">\(name)\n\(dna)\n" : """
        LOCUS       \(name) \(length) bp DNA circular
        DEFINITION  Synthetic long-name export regression.
        ACCESSION   TEST0001
        VERSION     TEST0001.1
        FEATURES             Location/Qualifiers
             gene            complement(10..40)
                             /label="imported feature"
                             /note="first"
                             /note="second"
        ORIGIN
                1 \(dna)
        //
        """
        try Data(text.utf8).write(to: file)
        let repository = try Repository(url: dir.appendingPathComponent("library.sqlite"))
        let id = try await repository.importSequences(urls: [file], folderID: nil)[0]
        let original = try await repository.record(id: id)
        let source = try await repository.originalSource(recordID: id)
        let added = try await repository.saveAnnotation(baseline: repository.annotationSnapshot(recordID: id), featureID: nil,
            edit: AnnotationEdit(type: "gene", label: "added in SeqDeck", locationText: "1..18"))
        _ = try await repository.saveAnnotation(baseline: repository.annotationSnapshot(recordID: id), featureID: added,
            edit: AnnotationEdit(type: "gene", label: "edited in SeqDeck", locationText: "complement(20..80)", qualifiers: ["note": "New annotation, preserved on export."]))
        // Distinguish the original modeled locus from the current repository label.
        if !fasta { try await repository.renameRecord(id: id, name: "Renamed display label") }
        let current = try await repository.record(id: id)
        let exported = try await repository.genbank(recordID: id)
        let parsed = try GenBank.parse(String(decoding: exported, as: UTF8.self))[0]
        #expect(parsed.name == current.summary.name)
        #expect(parsed.metadata?.locus == (fasta ? current.summary.name : name))
        if !fasta { #expect(parsed.metadata == current.metadata) }
        #expect(parsed.bases == dna)
        #expect(parsed.topology == original.topology)
        #expect(parsed.features.map(\.location) == current.features.map(\.location))
        #expect(parsed.features.map(\.label) == current.features.map(\.label))
        #expect(parsed.features.map { $0.qualifiers.map(\.value) } == current.features.map { $0.qualifiers.map(\.value) })
        #expect(parsed.features.map { $0.qualifiers.map(\.key) } == current.features.map { $0.qualifiers.map(\.key) })
        let header = String(decoding: exported, as: UTF8.self).components(separatedBy: "\n")[0]
        #expect(header.count == 78)
        #expect(header.split(whereSeparator: \.isWhitespace)[1] == (name == "pShort" ? "pShort" : Substring(GenBankNames.alias(fasta ? current.summary.name : name))))
        #expect(try await repository.record(id: id).features == current.features)
        #expect(try await repository.record(id: id).summary.name == current.summary.name)
        #expect(current.bases == original.bases && current.sha256 == original.sha256)
        #expect(try await repository.originalSource(recordID: id).bytes == source.bytes)
        let out = dir.appendingPathComponent("export.gb")
        try SafeExport.write(exported, to: out)
        let importedID = try await repository.importSequences(urls: [out], folderID: nil)[0]
        let secondExport = try await repository.genbank(recordID: importedID)
        #expect(secondExport == exported)
        #expect(try await repository.integrityCheck() == "ok")
    }
}
