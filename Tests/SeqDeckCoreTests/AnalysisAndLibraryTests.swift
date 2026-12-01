import Foundation
import Testing
@testable import SeqDeckCore

/// Reference values from Biopython 1.85 (MeltingTemp.Tm_NN with DNA_NN3, Na=50 mM,
/// dnac1=dnac2=250 nM, saltcorr=5, selfcomp for palindromes; ProtParam).
struct AnalysisOracleTests {
    @Test func meltingTemperatureMatchesBiopython() {
        let expected: [(String, Double)] = [
            ("GGAATTCCAGTACGTAGCAT", 52.351535000669), ("ATGCGCATTAGCGCAT", 52.99355993589586),
            ("AAAAAAAATTTTTTTT", 31.854201352331472), ("GCGCGCGCGCGC", 63.265422501570754),
            ("ACGTACGTAGCTAGCTAGGACCTTAGC", 61.468770152038076), ("TTACGGAT", 10.191841203506101)
        ]
        for (sequence, tm) in expected {
            let value = MeltingTemperature.celsius(Array(sequence.utf8))
            #expect(value.map { abs($0 - tm) < 0.001 } == true, "\(sequence): \(String(describing: value)) vs \(tm)")
        }
        #expect(MeltingTemperature.celsius(Array("ACGTNACGTACGT".utf8)) == nil)
        #expect(MeltingTemperature.celsius(Array("ACGTACG".utf8)) == nil)
        #expect(MeltingTemperature.celsius(Array(String(repeating: "A", count: 61).utf8)) == nil)
    }

    @Test func proteinPropertiesMatchBiopython() throws {
        // GFP is UniProtKB P42212. The albumin peptide is residues 1–24 of UniProtKB P02768.
        let gfp = "MSKGEELFTGVVPILVELDGDVNGHKFSVSGEGEGDATYGKLTLKFICTTGKLPVPWPTLVTTFSYGVQCFSRYPDHMKQHDFFKSAMPEGYVQERTIFFKDDGNYKTRAEVKFEGDTLVNRIELKGIDFKEDGNILGHKLEYNYNSHNVYIMADKQKNGIKVNFKIRHNIEDGSVQLADHYQQNTPIGDGPVLLPDNHYLSTQSALSKDPNEKRDHMVLLEFVTAAGITHGMDELYK"
        let expected: [(String, Double, Double, Int, Int)] = [
            ("MKWVTFISLLFLFSSAYSRGVFRR", 2912.4537, 11.722947, 6990, 6990),
            ("ACDEFGHIKLMNPQRSTVWY", 2395.7134, 6.784552, 6990, 6990),
            (gfp, 26885.9946, 5.670451, 21890, 22015)
        ]
        for (protein, mass, pI, reduced, cystines) in expected {
            let value = try #require(ProteinProperties(protein: protein))
            #expect(abs(value.molecularWeight - mass) < 0.01)
            #expect(abs(value.isoelectricPoint - pI) < 0.000_01, "\(value.isoelectricPoint) vs \(pI)")
            #expect(value.extinctionReduced == reduced && value.extinctionCystines == cystines)
            #expect(value.length == protein.count)
        }
        // A terminal stop is excluded; unknown residues make values unavailable.
        #expect(ProteinProperties(protein: "MKWV*")?.length == 4)
        #expect(ProteinProperties(protein: "MKXV") == nil)
        #expect(ProteinProperties(protein: "*") == nil)
        // Outside Biopython's [4.05, 12] bracket the true root is still found.
        let basic = try #require(ProteinProperties(protein: String(repeating: "R", count: 30)))
        #expect(basic.isoelectricPoint > 12.5)
        let acidic = try #require(ProteinProperties(protein: String(repeating: "D", count: 30)))
        #expect(acidic.isoelectricPoint < 4.05)
    }
}

struct ORFFinderTests {
    /// Brute force: every start that is the first start after the preceding in-frame
    /// stop, whose stop follows within one circle.
    func reference(_ dna: [UInt8], circular: Bool, minimum: Int, table: Int) -> Set<String> {
        let n = dna.count
        var result = Set<String>()
        let starts: Set<String> = table == 11 ? ["ATG", "GTG", "TTG"] : ["ATG"]
        for reverse in [false, true] {
            let s = reverse ? DNAAlphabet.reverseComplement(dna) : dna
            func codon(_ p: Int) -> [UInt8]? {
                if !circular && (p < 0 || p + 3 > n) { return nil }
                return [s[((p % n) + n) % n], s[((p + 1) % n + n) % n], s[((p + 2) % n + n) % n]]
            }
            for p in 0..<n {
                guard let c = codon(p), starts.contains(String(decoding: c, as: UTF8.self)) else { continue }
                // First start after the previous stop?
                var q = p - 3, first = true, steps = 0
                while let back = codon(q), steps < 3 * n {
                    if Translation.aminoAcid(back) == "*" { break }
                    if starts.contains(String(decoding: back, as: UTF8.self)) { first = false; break }
                    q -= 3; steps += 1
                }
                if circular && steps >= 3 * n { continue }
                guard first else { continue }
                var r = p, protein = 0, stop: Int?
                while let c = codon(r), r - p < n {
                    if Translation.aminoAcid(c) == "*" { stop = r; break }
                    protein += 1; r += 3
                }
                guard let stop, stop + 3 - p <= n, protein >= minimum else { continue }
                let count = stop + 3 - p
                let start = reverse ? ((n - p - count) % n + n) % n : p
                result.insert("\(reverse)|\(start)|\(count)")
            }
        }
        return result
    }

    @Test func matchesBruteForceOnRandomSequences() throws {
        var generator = SystemRandomNumberGenerator()
        for trial in 0..<120 {
            let n = Int.random(in: 30...420, using: &generator)
            // Few stops so long ORFs and origin crossings occur often.
            let alphabet: [UInt8] = trial % 2 == 0 ? Array("ACGT".utf8) : Array("ACGTGGCCAT".utf8)
            let dna = (0..<n).map { _ in alphabet.randomElement(using: &generator)! }
            for circular in [false, true] {
                for table in [1, 11] {
                    let found = try ORFFinder.find(dna, circular: circular, minimumCodons: 8, table: table)
                    let keys = Set(found.map { "\($0.reverse)|\($0.start)|\($0.count)" })
                    #expect(keys == reference(dna, circular: circular, minimum: 8, table: table), "n=\(n) circular=\(circular) table=\(table) \(String(decoding: dna, as: UTF8.self))")
                    #expect(found.count == keys.count)
                }
            }
        }
    }

    @Test func circularOriginAndLocations() throws {
        // ATG near the end, stop after the origin.
        let body = String(repeating: "GCA", count: 20) // no stops, no starts
        let dna = Array(("AAA" + body + "TAAC" + "CCC" + "ATG" + "GCC").utf8)
        let n = dna.count
        let orfs = try ORFFinder.find(dna, circular: true, minimumCodons: 10, table: 1)
        let orf = try #require(orfs.first { !$0.reverse && $0.start == n - 6 })
        #expect(orf.protein.hasPrefix("MA"))
        #expect(try orf.location(length: n, topology: .circular) == "join(\(n - 5)..\(n),1..\(orf.count - 6))")
        #expect(try ORFFinder.find(dna, circular: false, minimumCodons: 10, table: 1).allSatisfy { $0.start + $0.count <= n })
        // Reverse strand: complement of a forward ORF.
        let forward = Array(("CC" + "ATG" + String(repeating: "GCT", count: 12) + "TAA" + "GG").utf8)
        let reversed = DNAAlphabet.reverseComplement(forward)
        let hit = try #require(try ORFFinder.find(reversed, circular: false, minimumCodons: 10, table: 1).first)
        #expect(hit.reverse && hit.start == 2 && hit.count == 42)
        #expect(try hit.location(length: reversed.count, topology: .linear) == "complement(3..44)")
        #expect(hit.protein == "M" + String(repeating: "A", count: 12))
        // GTG starts only with table 11; no stop on a circle means no complete ORF.
        let gtg = Array(("GTG" + String(repeating: "GCT", count: 12) + "TAG").utf8)
        #expect(try ORFFinder.find(gtg, circular: false, minimumCodons: 10, table: 1).isEmpty)
        #expect(try ORFFinder.find(gtg, circular: false, minimumCodons: 10, table: 11).count == 1)
        #expect(try ORFFinder.find(Array(String(repeating: "ATGGCA", count: 20).utf8), circular: true, minimumCodons: 5).isEmpty)
    }
}

struct LibraryOperationTests {
    func repository(_ files: [(String, String)]) throws -> (Repository, [String], URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckLibrary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls = [URL]()
        for (name, text) in files {
            let url = dir.appendingPathComponent(name)
            try Data(text.utf8).write(to: url); urls.append(url)
        }
        return (try Repository(url: dir.appendingPathComponent("library.sqlite")), urls.map(\.path), dir)
    }
    func genbank(_ name: String, _ dna: String, topology: String = "circular", features: String = "", definition: String = "Test.") -> String {
        """
        LOCUS       \(name) \(dna.count) bp DNA \(topology) SYN 01-JAN-2026
        DEFINITION  \(definition)
        ACCESSION   \(name)
        VERSION     \(name).1
        FEATURES             Location/Qualifiers
        \(features)
        ORIGIN
                1 \(dna.lowercased())
        //
        """
    }

    @Test func placementsUndoMoveRenameTrashAndRefuseStaleState() async throws {
        let (r, paths, dir) = try repository([("a.fasta", ">one\nACGTACGTAC\n>two\nGGGGCCCCAA\n")])
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = try await r.importSequences(urls: paths.map { URL(fileURLWithPath: $0) }, folderID: nil)
        let folder = try await r.createFolder(name: "Box", parentID: nil)
        let before = try await r.recordPlacements(ids: ids)
        var after = before
        after[0].folderID = folder; after[0].name = "renamed"; after[1].trashed = true
        let versions = try await r.versionIDs(recordID: ids[0]).count
        try await r.applyPlacements(after, expecting: before)
        #expect(try await r.recordPlacements(ids: ids) == after)
        #expect(try await r.versionIDs(recordID: ids[0]).count == versions + 1)
        #expect(try await r.record(id: ids[0]).bases == "ACGTACGTAC")
        // Undo restores every record together.
        try await r.applyPlacements(before, expecting: after)
        #expect(try await r.recordPlacements(ids: ids) == before)
        // A stale undo (state changed since) changes nothing.
        try await r.renameRecord(id: ids[0], name: "edited elsewhere")
        await #expect(throws: (any Error).self) { try await r.applyPlacements(after, expecting: before) }
        #expect(try await r.recordPlacements(ids: ids)[1].trashed == false)
        // A missing destination rolls back the whole change.
        let current = try await r.recordPlacements(ids: ids)
        var invalid = current
        invalid[1].trashed = true; invalid[0].folderID = UUID().uuidString
        await #expect(throws: (any Error).self) { try await r.applyPlacements(invalid, expecting: current) }
        #expect(try await r.recordPlacements(ids: ids) == current)
        // Folder rename/move undo, refusing cycles.
        let inner = try await r.createFolder(name: "Inner", parentID: folder)
        let outer = try await r.folderPlacement(id: folder)
        var moved = outer; moved.parentID = inner
        await #expect(throws: (any Error).self) { try await r.applyPlacements([], expecting: [], folder: moved, expectingFolder: outer) }
        var renamed = outer; renamed.name = "Shelf"
        try await r.applyPlacements([], expecting: [], folder: renamed, expectingFolder: outer)
        #expect(try await r.folderPlacement(id: folder).name == "Shelf")
        #expect(try await r.integrityCheck() == "ok")
    }

    @Test func structuredQueriesSubfoldersTextAndFilters() async throws {
        let features = """
             CDS             1..12
                             /label="tagged"
                             /note="Contains the Kozak/rare phrase"
        """
        let (r, paths, dir) = try repository([("p.gb", genbank("pOne", "ATGAAAGGGTAA" + String(repeating: "C", count: 40), features: features, definition: "Unique definition words.")),
                                              ("q.fasta", ">linear thing\n" + String(repeating: "ACGT", count: 50) + "\n")])
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = try await r.createFolder(name: "Parent", parentID: nil)
        let child = try await r.createFolder(name: "Child", parentID: parent)
        let plasmid = try await r.importSequences(urls: [URL(fileURLWithPath: paths[0])], folderID: child)[0]
        let linear = try await r.importSequences(urls: [URL(fileURLWithPath: paths[1])], folderID: parent)[0]
        #expect(try await r.records(matching: LibraryQuery(folderID: parent)).map(\.id) == [linear])
        #expect(Set(try await r.records(matching: LibraryQuery(folderID: parent, includeSubfolders: true)).map(\.id)) == [linear, plasmid])
        #expect(try await r.records(matching: LibraryQuery(text: "rare phrase")).isEmpty)
        #expect(try await r.records(matching: LibraryQuery(text: "rare phrase", allText: true)).map(\.id) == [plasmid])
        #expect(try await r.records(matching: LibraryQuery(text: "kozak/rare", allText: true)).map(\.id) == [plasmid])
        #expect(try await r.records(matching: LibraryQuery(text: "definition words", allText: true)).map(\.id) == [plasmid])
        #expect(try await r.records(matching: LibraryQuery(topology: .circular)).map(\.id) == [plasmid])
        #expect(try await r.records(matching: LibraryQuery(minimumLength: 100)).map(\.id) == [linear])
        #expect(try await r.records(matching: LibraryQuery(featureType: "CDS")).map(\.id) == [plasmid])
        #expect(try await r.records(matching: LibraryQuery(ids: [linear])).map(\.id) == [linear])
        #expect(try await r.records(matching: LibraryQuery(modifiedSince: Date().addingTimeInterval(3600))).isEmpty)
        #expect(try await r.featureTypes() == ["CDS"])
    }

    @Test func librarySequenceSearchAcrossStrandsAndOrigin() async throws {
        let body = "GATTACA" + String(repeating: "C", count: 30) + "TTTT"
        let (r, paths, dir) = try repository([("a.gb", genbank("pWrap", "CCAGG" + body + "AACC")), ("b.fasta", ">lin\n" + String(repeating: "A", count: 20) + "TGTAATC" + "\n")])
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = try await r.importSequences(urls: paths.map { URL(fileURLWithPath: $0) }, folderID: nil)
        // GATTACA forward in the plasmid; its reverse complement TGTAATC in the FASTA.
        let both = try await r.searchLibrarySequence(Array("GATTACA".utf8), options: PatternOptions(), in: LibraryQuery())
        #expect(Set(both.map(\.id)) == Set(ids))
        // AACCCCAGG spans the plasmid origin.
        let wrap = try await r.searchLibrarySequence(Array("AACCCCAGG".utf8), options: PatternOptions(), in: LibraryQuery())
        #expect(wrap.map(\.id) == [ids[0]])
        let iupac = try await r.searchLibrarySequence(Array("GATTRCA".utf8), options: PatternOptions(iupac: true), in: LibraryQuery())
        #expect(Set(iupac.map(\.id)) == Set(ids))
        #expect(try await r.searchLibrarySequence(Array("GATTACA".utf8), options: PatternOptions(strands: .forward), in: LibraryQuery()).map(\.id) == [ids[0]])
    }

    @Test func versionSummariesAndDiff() async throws {
        let features = """
             misc_feature    1..12
                             /label="first"
                             /note="old note"
        """
        let (r, paths, dir) = try repository([("p.gb", genbank("pHist", String(repeating: "ACGT", count: 10), features: features))])
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try await r.importSequences(urls: [URL(fileURLWithPath: paths[0])], folderID: nil)[0]
        let original = try await r.record(id: id)
        let baseline = try await r.annotationSnapshot(recordID: id)
        var features2 = original.features
        features2[0] = features2[0].replacing(qualifiers: [try AnnotationForms.makeQualifier("label", "first"), try AnnotationForms.makeQualifier("note", "new note")])
        features2.append(try AnnotationForms.newFeature(type: "primer_bind", label: "added", location: "complement(20..30)", length: 40))
        try await r.commitAnnotations(baseline: baseline, features: features2, name: "Bulk Edit")
        try await r.renameRecord(id: id, name: "pHist2")
        let summaries = try await r.versionSummaries(recordID: id)
        #expect(summaries.map(\.kind) == [.imported, .annotation, .rename])
        #expect(summaries.map(\.featureCount) == [1, 2, 2])
        let first = try await r.version(id: summaries[0].id), last = try await r.version(id: summaries[2].id)
        let diff = VersionDiff.compare(first.content, last.content)
        #expect(diff.name?.new == "pHist2" && !diff.dnaChanged)
        #expect(diff.features.map(\.kind) == [.changed, .added])
        #expect(diff.features[0].details == ["/note old note → new note"])
        #expect(VersionDiff.compare(last.content, last.content).isEmpty)
        // Restore as a new version.
        _ = try await r.restoreVersion(recordID: id, versionID: summaries[0].id, expectedCurrentVersionID: summaries[2].id)
        #expect(try await r.versionSummaries(recordID: id).last?.kind == .restore)
        #expect(try await r.record(id: id).features == original.features)
    }

    @Test func commitAnnotationsIsOneVersionAndOneUndoStepAndRollsBack() async throws {
        let features = """
             misc_feature    1..12
                             /label="a"
             misc_feature    20..30
                             /label="b"
             CDS             complement(join(1..3,40..48))
                             /label="exception"
                             /ribosomal_slippage
        """
        let (r, paths, dir) = try repository([("p.gb", genbank("pBulk", "ATG" + String(repeating: "GCA", count: 15), features: features))])
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try await r.importSequences(urls: [URL(fileURLWithPath: paths[0])], folderID: nil)[0]
        let original = try await r.record(id: id)
        let versions = try await r.versionIDs(recordID: id).count
        // Recolor two features and delete nothing: one version, one undo step.
        let recolored = original.features.prefix(2).map { $0.replacing(qualifiers: $0.qualifiers + [try! AnnotationForms.makeQualifier("ApEinfo_fwdcolor", "#112233")]) } + [original.features[2]]
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: recolored, name: "Recolor 2 Features")
        #expect(try await r.versionIDs(recordID: id).count == versions + 1)
        #expect(try await r.annotationUndoState(recordID: id).undo == "Recolor 2 Features")
        #expect(try await r.record(id: id).features[0].provenance.hasSuffix("; edited in SeqDeck"))
        try await r.undoAnnotation(recordID: id)
        #expect(try await r.record(id: id).features == original.features)
        // An invalid change (retyping a translation-exception CDS) saves nothing.
        let retyped = original.features.map { $0.replacing(type: "misc_feature") }
        let snapshot = try await r.annotationSnapshot(recordID: id)
        await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: snapshot, features: retyped, name: "Retype") }
        #expect(try await r.record(id: id).features == original.features)
        #expect(try await r.annotationUndoState(recordID: id).redo == "Recolor 2 Features")
        // Bad color, mismatched location text and duplicated identity are rejected.
        let bad = [original.features[0].replacing(qualifiers: [try AnnotationForms.makeQualifier("ApEinfo_revcolor", "red")])]
        await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: snapshot, features: bad, name: "Bad") }
        await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: snapshot, features: [original.features[0].replacing(rawLocation: "1..13")], name: "Bad") }
        await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: snapshot, features: [original.features[0], original.features[0]], name: "Bad") }
        // Deleting two features together, then a stale baseline is refused.
        try await r.commitAnnotations(baseline: snapshot, features: [original.features[2]], name: "Delete 2 Features")
        #expect(try await r.record(id: id).features.map(\.id) == [original.features[2].id])
        #expect(try await r.record(id: id).features[0].ordinal == 0)
        await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: snapshot, features: [], name: "Stale") }
        // A new CDS derives its translation.
        let cds = try AnnotationForms.newFeature(type: "CDS", label: "orf", location: "1..48", qualifiers: [try AnnotationForms.makeQualifier("transl_table", "11")], length: 48)
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: try await r.record(id: id).features + [cds], name: "Annotate ORF")
        #expect(try await r.record(id: id).features.last?.values("translation") == ["M" + String(repeating: "A", count: 15)])
        #expect(try await r.integrityCheck() == "ok")
    }

    @Test func annotateFromLibraryFindsExactCopiesOnBothStrandsAndOrigin() async throws {
        let marker = "GACTGATCGGATCCTAGCAAGT" // 22 bp, not palindromic
        let sourceFeatures = """
             misc_feature    11..32
                             /label="marker"
                             /ApEinfo_fwdcolor="#ff0000"
             misc_feature    1..5
                             /label="too short"
             gene            <40..60
                             /label="partial"
        """
        let source = String(repeating: "A", count: 10) + marker + String(repeating: "T", count: 28)
        // Target: one forward copy across the origin and one reverse-complement copy.
        let rc = String(decoding: DNAAlphabet.reverseComplement(Array(marker.utf8)), as: UTF8.self)
        let tail = String(marker.prefix(9)), head = String(marker.dropFirst(9))
        let target = head + String(repeating: "C", count: 20) + rc + String(repeating: "C", count: 20) + tail
        let existing = """
             misc_feature    complement(\(head.count + 21)..\(head.count + 20 + rc.count))
                             /label="marker"
        """
        let (r, paths, dir) = try repository([("s.gb", genbank("pSource", source, topology: "linear", features: sourceFeatures)), ("t.gb", genbank("pTarget", target, features: "")),
                                              ("u.gb", genbank("pTarget2", target, features: existing))])
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = try await r.importSequences(urls: paths.map { URL(fileURLWithPath: $0) }, folderID: nil)
        let catalog = try await r.libraryFeatureCatalog(excluding: ids[1])
        #expect(catalog.map(\.feature.label).filter { $0 == "marker" }.count == 2) // source and pTarget2
        #expect(!catalog.contains { $0.feature.label == "too short" || $0.feature.label == "partial" })
        let record = try await r.record(id: ids[1])
        let proposals = try LibraryAnnotation.proposals(for: record, catalog: catalog)
        #expect(proposals.count == 2)
        let n = target.count
        let wrap = try #require(proposals.first { !$0.reverse })
        #expect(wrap.feature.rawLocation == "join(\(n - tail.count + 1)..\(n),1..\(head.count))")
        #expect(wrap.sourceCount == 2 && wrap.feature.values("ApEinfo_fwdcolor") == ["#ff0000"])
        #expect(wrap.feature.provenance.contains("pSource"))
        let reverse = try #require(proposals.first { $0.reverse })
        #expect(reverse.feature.rawLocation == "complement(\(head.count + 21)..\(head.count + 20 + rc.count))")
        // The second target already carries the reverse copy, so only the origin copy is proposed.
        let second = try LibraryAnnotation.proposals(for: try await r.record(id: ids[2]), catalog: try await r.libraryFeatureCatalog(excluding: ids[2]))
        #expect(second.map(\.reverse) == [false])
        // Proposals commit as one version.
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: ids[1]), features: record.features + proposals.map(\.feature), name: "Annotate from Library")
        #expect(try await r.record(id: ids[1]).features.count == 2)
    }

    @Test func annotateFromLibraryNeverCopiesSourcePositionsOrValuesACommitRefuses() async throws {
        let cds = "ATG" + String(repeating: "GCT", count: 4) + "TGA", marker = "GACTGATCGGATCCTAGCAAGT", tag = "TTGACAGCTAGCTCAGTCCTAGG"
        let sourceFeatures = """
             CDS             11..28
                             /label="selenoprotein"
                             /transl_except=(pos:20..22,aa:Sec)
             misc_feature    34..55
                             /label="marker"
             misc_feature    61..83
                             /label="ApE colored"
                             /ApEinfo_fwdcolor=cyan
        """
        let source = String(repeating: "A", count: 10) + cds + String(repeating: "C", count: 5) + marker + String(repeating: "G", count: 5) + tag + String(repeating: "A", count: 10)
        let target = String(repeating: "T", count: 7) + cds + "TTT" + marker + "TTT" + tag + String(repeating: "T", count: 7)
        let (r, paths, dir) = try repository([("s.gb", genbank("pSource", source, topology: "linear", features: sourceFeatures)), ("t.gb", genbank("pTarget", target, topology: "linear"))])
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = try await r.importSequences(urls: paths.map { URL(fileURLWithPath: $0) }, folderID: nil)
        let catalog = try await r.libraryFeatureCatalog(excluding: ids[1])
        // /transl_except=(pos:20..22…) names source bases; a copy at 8..25 would point elsewhere.
        #expect(!catalog.contains { $0.feature.label == "selenoprotein" })
        let record = try await r.record(id: ids[1])
        let proposals = try LibraryAnnotation.proposals(for: record, catalog: catalog)
        // An ApE color name is kept on its own record but would be refused on a new feature,
        // so it is not proposed and cannot fail the other proposals when they are added.
        #expect(proposals.map(\.feature.label) == ["marker"])
        #expect(proposals.first?.feature.rawLocation == "29..50")
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: ids[1]), features: record.features + proposals.map(\.feature), name: "Annotate from Library")
        #expect(try await r.record(id: ids[1]).features.map(\.label) == ["marker"])
    }

    @Test func importedValuesTheEditorWouldNotWriteBlockOnlyTheirOwnEdits() async throws {
        let features = """
             misc_feature    1..12
                             /label=T7
                             /ApEinfo_fwdcolor=cyan
                             /ApEinfo_revcolor=green
             misc_feature    20..30
                             /label="b"
        """
        let (r, paths, dir) = try repository([("p.gb", genbank("pApE", String(repeating: "ACGT", count: 12), features: features))])
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try await r.importSequences(urls: [URL(fileURLWithPath: paths[0])], folderID: nil)[0]
        let original = try await r.record(id: id)
        let colors = { (feature: SequenceFeature) in feature.qualifiers.filter { $0.key.hasPrefix("ApEinfo") } }
        #expect(colors(original.features[0]).map(\.value) == ["cyan", "green"])
        // Deleting another feature keeps the colored one exactly as stored.
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: [original.features[0]], name: "Delete Feature")
        #expect(try await r.record(id: id).features == [original.features[0]])
        // Renaming it keeps its imported color names untouched.
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: [original.features[0].replacing(label: "T7 promoter")], name: "Edit Annotation")
        let stored = try await r.record(id: id).features[0]
        #expect(stored.label == "T7 promoter" && colors(stored) == colors(original.features[0]))
        // Editing a color to another name, or a new feature carrying one, is still refused.
        var drafts = [QualifierDraft](qualifiers: stored.qualifiers)
        drafts.setFirst("ApEinfo_fwdcolor", "magenta")
        let snapshot = try await r.annotationSnapshot(recordID: id)
        await #expect(throws: (any Error).self) {
            try await r.commitAnnotations(baseline: snapshot, features: [stored.replacing(qualifiers: try drafts.qualifiers())], name: "Recolor")
        }
        let copy = try AnnotationForms.newFeature(type: "misc_feature", label: "copy", location: "1..12", qualifiers: stored.qualifiers, length: 48)
        await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: snapshot, features: [stored, copy], name: "Copy") }
        #expect(try await r.record(id: id).features == [stored])
        #expect(try await r.integrityCheck() == "ok")
    }

    @Test func placementsRefuseRepeatedExpectations() async throws {
        let (r, paths, dir) = try repository([("a.fasta", ">one\nACGTACGTAC\n>two\nGGGGCCCCAA\n")])
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = try await r.importSequences(urls: paths.map { URL(fileURLWithPath: $0) }, folderID: nil)
        let folder = try await r.createFolder(name: "Box", parentID: nil)
        let before = try await r.recordPlacements(ids: ids)
        var after = before
        after[1].folderID = folder
        // Each record pairs with exactly one expectation; a repeated one is refused outright.
        await #expect(throws: (any Error).self) { try await r.applyPlacements(after, expecting: before + [before[0]]) }
        #expect(try await r.recordPlacements(ids: ids) == before)
    }
}
