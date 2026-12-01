import Foundation
import Testing
@testable import SeqDeckCore

/// Review fixtures are synthetic and use only temporary repositories/export folders.
extension RepositoryTests {
    @Test func reviewManifestChecksConflictingSharedFileDescriptors() async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importSequences(urls: [file("pair.fasta", ">one\nACGT\n>two\nGGCC\n")], folderID: nil)
        let destination = exportDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination,
                                                options: .originalSources, protecting: directory)
        #expect(result.manifest.records.count == 2)
        #expect(result.manifest.records[0].files[0] == result.manifest.records[1].files[0])
        #expect(try LibraryExport.verify(destination).isEmpty)
        let manifestURL = destination.appendingPathComponent(LibraryExport.manifestName)
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var records = try #require(json["records"] as? [[String: Any]])
        var files = try #require(records[1]["files"] as? [[String: Any]])
        files[0]["sha256"] = String(repeating: "0", count: 64)
        records[1]["files"] = files
        json["records"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: manifestURL)
        #expect(!(try LibraryExport.verify(destination)).isEmpty,
                "A conflicting checksum on a shared original must not verify successfully")
    }

    @Test(arguments: ["format", "version"]) func reviewManifestRejectsUnsupportedFormatAndVersion(field: String) async throws {
        let repo = try Repository(url: databaseURL)
        let destination = exportDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        _ = try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination,
                                         options: .fasta, protecting: directory)
        let manifestURL = destination.appendingPathComponent(LibraryExport.manifestName)
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        if field == "format" { json["format"] = "unrelated format" }
        else { json["version"] = 999 }
        try JSONSerialization.data(withJSONObject: json).write(to: manifestURL)
        do {
            let problems = try LibraryExport.verify(destination)
            #expect(!problems.isEmpty, "An unsupported manifest must not be reported as valid")
        } catch { /* Rejecting an unsupported manifest is also correct. */ }
    }

    @Test(arguments: [0, 1]) func reviewCancellationBeforeManifestPublicationRollsBack(cancelAt: Int) async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importSequences(urls: [file("one.fasta", ">one\nACGT\n")], folderID: nil)
        let destination = exportDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        let task = Task {
            try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination,
                                         options: .fasta, protecting: directory) { done, total in
                // Cancel before the only record is written (0), or before the completion
                // manifests are written (1). Both points precede publication completing.
                if done == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func reviewAlreadyCancelledEmptyExportDoesNotPublish() async throws {
        let repo = try Repository(url: databaseURL)
        let destination = exportDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination,
                                                options: .fasta, protecting: directory)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test(arguments: ["traversal", "absolute", "symlink"]) func reviewManifestRejectsFilesOutsideExportDirectory(pathKind: String) async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importSequences(urls: [file("one.fasta", ">one\nACGT\n")], folderID: nil)
        let destination = exportDestination()
        let outside = destination.deletingLastPathComponent().appendingPathComponent("SeqDeckReviewOutside-\(UUID()).fasta")
        defer {
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(at: outside)
        }
        let result = try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination,
                                                options: .fasta, protecting: directory)
        let exported = destination.appendingPathComponent(try #require(result.manifest.records.first?.files.first?.path))
        try FileManager.default.moveItem(at: exported, to: outside)
        let manifestURL = destination.appendingPathComponent(LibraryExport.manifestName)
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var records = try #require(json["records"] as? [[String: Any]])
        var files = try #require(records[0]["files"] as? [[String: Any]])
        switch pathKind {
        case "traversal": files[0]["path"] = "../" + outside.lastPathComponent
        case "absolute": files[0]["path"] = outside.path
        default: try FileManager.default.createSymbolicLink(at: exported, withDestinationURL: outside)
        }
        records[0]["files"] = files
        json["records"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: manifestURL)
        do {
            let problems = try LibraryExport.verify(destination)
            #expect(!problems.isEmpty, "A manifest must not verify files outside its export directory")
        } catch { /* Rejecting an escaping path is also correct. */ }
    }

    @Test func reviewManifestTSVPreservesItsColumnsForImportedTabs() async throws {
        let repo = try Repository(url: databaseURL)
        let name = "alpha\tbeta\\tvalue"
        _ = try await repo.importSequences(urls: [file("tabs.fasta", ">\(name)\nACGT\n")], folderID: nil)
        let destination = exportDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination,
                                         options: .fasta, protecting: directory)
        let tsv = try String(contentsOf: destination.appendingPathComponent("manifest.tsv"), encoding: .utf8)
        let lines = tsv.split(separator: "\n")
        let width = try #require(lines.first).split(separator: "\t", omittingEmptySubsequences: false).count
        #expect(lines.dropFirst().allSatisfy { $0.split(separator: "\t", omittingEmptySubsequences: false).count == width },
                "A valid imported FASTA header containing a tab shifts all later TSV fields")
        #expect(result.manifest.records.first?.name == name)
        #expect(lines[1].split(separator: "\t", omittingEmptySubsequences: false)[1] == "alpha\\tbeta\\\\tvalue")
    }

    @Test func reviewMidExportCollisionPreservesExternalFileAndRollsBack() async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importSequences(urls: [file("two.fasta", ">alpha\nACGT\n>beta\nGGCC\n")], folderID: nil)
        let destination = exportDestination()
        let collision = destination.appendingPathComponent("beta.fasta")
        let externalBytes = Data("independent file: preserve me".utf8)
        defer { try? FileManager.default.removeItem(at: destination) }
        await #expect(throws: (any Error).self) {
            try await repo.exportLibrary(folderID: nil, includeSubfolders: true, to: destination,
                                         options: .fasta, protecting: directory) { done, _ in
                if done == 1 {
                    // Simulate another writer after alpha was published, without races.
                    _ = FileManager.default.createFile(atPath: collision.path, contents: externalBytes)
                }
            }
        }
        #expect(try Data(contentsOf: collision) == externalBytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path) == ["beta.fasta"])
        #expect(try await repo.records().count == 2)
    }
}

struct Phase4RegionReviewTests {
    @Test func clippingRetainsTraversalAndWholeSourceCodons() throws {
        let helper = RegionExportTests()
        let expressions = ["1..120", "<1..>120", "11..100", "join(1..12,23..50,75..120)",
                           "join(99..120,1..37)", "join(75..100,11..35)",
                           "join(complement(7..40),61..100)", "join(3..30,20..50)"]
        var checked = 0
        for expression in expressions {
            for location in [expression, "complement(\(expression))"] {
                for frame in ["1", "2", "3"] {
                    let original = try helper.record(.circular, [("CDS", location, [("codon_start", frame)])])
                    let before = try #require(Translation.evaluate(original.features[0], bases: original.bases))
                    let positions = original.features[0].location.segments.flatMap { segment in
                        segment.strand == .forward ? Array(segment.range) : Array(segment.range.reversed())
                    }
                    for start in stride(from: 0, to: 120, by: 13) {
                        for count in [1, 7, 31, 67, 120] {
                            let region = helper.region(start, count)
                            let clipped = try RegionExport.clip(original, region: region)
                            guard let feature = clipped.record.features.first else { continue }
                            let expected = positions.filter { ($0 - start + 120) % 120 < count }
                            let actual = feature.location.segments.flatMap { segment in
                                (segment.strand == .forward ? Array(segment.range) : Array(segment.range.reversed()))
                                    .map { ($0 + start) % 120 }
                            }
                            #expect(actual == expected, "Traversal changed for \(location), region \(start)/\(count)")
                            let after = try #require(Translation.evaluate(feature, bases: clipped.record.bases))
                            let expectedCodons = before.codons.filter { $0.positions.allSatisfy { ($0 - start + 120) % 120 < count } }
                            let actualCodons = after.codons.map {
                                TranslatedCodon(positions: $0.positions.map { ($0 + start) % 120 }, aminoAcid: $0.aminoAcid)
                            }
                            #expect(actualCodons == expectedCodons, "Codons changed for \(location), frame \(frame), region \(start)/\(count)")
                            checked += 1
                        }
                    }
                }
            }
        }
        print("REVIEW clipped CDS cases checked: \(checked)")
        #expect(checked > 500)
    }
}

struct Phase4MultipleAlignmentReviewTests {
    @Test func partialCircularCoverageAndInternalInsertionPadding() throws {
        let dna = Array(RegionExportTests.dna.utf8), n = dna.count
        let reference = ComparisonInput(id: "review-reference", name: "reference",
                                        bases: String(decoding: dna, as: UTF8.self), topology: .circular)
        var comparisons = [SequenceComparison]()
        for start in [0, 17, 53, 112] {
            for count in [45, 95, 120] {
                var read = (0..<count).map { dna[(start + $0) % n] }
                read.insert(contentsOf: Array("GGC".utf8), at: count / 2)
                let comparison = try ComparisonEngine.compare(reference: reference,
                    query: ComparisonInput(name: "\(start)/\(count)", bases: String(decoding: read, as: UTF8.self)), intent: .partial)
                #expect(comparison.placed)
                comparisons.append(comparison)
            }
        }
        let msa = try MultipleAlignment(merging: comparisons)
        for (comparison, row) in zip(comparisons, msa.rows.dropFirst()) {
            let covered = Set(comparison.columns.compactMap(\.referencePosition))
            for position in dna.indices {
                #expect((row.bases[msa.referenceColumns[position]] != MultipleAlignment.outside) == covered.contains(position),
                        "Covered and uncovered reference cells changed for \(comparison.query.name), base \(position)")
            }
            let referencePositions = comparison.columns.compactMap(\.referencePosition)
            for (left, right) in zip(referencePositions, referencePositions.dropFirst()) {
                #expect((left + 1) % n == right)
                #expect(msa.insertionColumns(bond: right).allSatisfy { row.bases[$0] != MultipleAlignment.outside },
                        "Insertion padding became uncovered inside \(comparison.query.name), bond \(right)")
            }
            #expect(row.positions.filter { $0 >= 0 }.count == comparison.query.bases.count)
        }
    }
}

struct Phase4ProteinReviewTests {
    @Test func substitutionsAcrossCircularReverseAndOffsetCDSs() throws {
        let coding = "ATGAAACGTCTGGGCTGGCAGGACTCTTAA"
        let mutations: [(position: Int, base: UInt8, effect: String, codon: String)] = [
            (3, UInt8(ascii: "C"), "p.Lys2Gln", "CAA"),
            (6, UInt8(ascii: "G"), "p.Arg3Gly", "GGT"),
            (16, UInt8(ascii: "A"), "p.Trp6*", "TAG")
        ]
        for reverseCDS in [false, true] {
            let unrotated = Array(("TCAGGCTACC" + (reverseCDS ? ComparisonEngine.reverseComplement(coding) : coding)
                + "GTCCATGGAATTCGCATCGATACGT").utf8)
            let n = unrotated.count, rotation = 25
            let referenceDNA = Array(unrotated[rotation...] + unrotated[..<rotation])
            let reference = ComparisonInput(id: "circular-protein", name: "reference",
                bases: String(decoding: referenceDNA, as: UTF8.self), topology: .circular)
            for frame in 1...3 {
                let low = reverseCDS ? 10 : 10 - (frame - 1)
                let high = reverseCDS ? 40 + (frame - 1) : 40
                let location = try AnnotationForms.location(start: (low - rotation + n) % n + 1,
                    end: (high - 1 - rotation + n) % n + 1, reverse: reverseCDS, length: n, topology: .circular)
                let feature = try AnnotationForms.newFeature(type: "CDS", label: "review", location: location,
                    qualifiers: [AnnotationForms.qualifier("codon_start", String(frame))], length: n)
                for mutation in mutations {
                    var query = referenceDNA
                    let oldPosition = reverseCDS ? 39 - mutation.position : 10 + mutation.position
                    query[(oldPosition - rotation + n) % n] = reverseCDS ? DNAAlphabet.complement(mutation.base) : mutation.base
                    let rotated = String(decoding: query[13...] + query[..<13], as: UTF8.self)
                    for reverseQuery in [false, true] {
                        let comparison = try ComparisonEngine.compare(reference: reference,
                            query: ComparisonInput(name: "query", bases: reverseQuery ? ComparisonEngine.reverseComplement(rotated) : rotated), intent: .whole)
                        #expect(comparison.differences.count == 1)
                        let result = try AlignmentConsequences.analyze(comparison, features: [feature])
                        #expect(result.consequences.map(\.notation) == [mutation.effect],
                                "CDS reverse \(reverseCDS), frame \(frame), query reverse \(reverseQuery)")
                        #expect(result.consequences.first?.queryCodon == mutation.codon)
                    }
                }
            }
        }
    }
}
