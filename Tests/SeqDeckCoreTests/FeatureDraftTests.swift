import Foundation
import Testing
@testable import SeqDeckCore

struct LocationDraftTests {
    func row(_ start: Int, _ end: Int, _ reverse: Bool = false, _ partialStart: Bool = false, _ partialEnd: Bool = false) -> LocationSegmentDraft {
        LocationSegmentDraft(start: start, end: end, reverse: reverse, partialStart: partialStart, partialEnd: partialEnd)
    }
    /// The generated text parses back to exactly the drafted traversal.
    func check(_ draft: LocationDraft, _ expected: String, length: Int = 100, topology: Topology = .linear) throws {
        let text = try draft.expression(length: length, topology: topology)
        #expect(text == expected)
        let parsed = try LocationParser.parse(text, length: length)
        let reloaded = try #require(LocationDraft(location: parsed, length: length, topology: topology))
        #expect(reloaded.segments == draft.segments, "\(text)")
    }

    @Test func generatesCanonicalTraversalExpressions() throws {
        try check(LocationDraft(segments: [row(181, 540)]), "181..540", length: 600)
        try check(LocationDraft(segments: [row(7, 7)]), "7")
        try check(LocationDraft(segments: [row(181, 540, true)]), "complement(181..540)", length: 600)
        // All-reverse: inner spans reversed so complement(join(...)) traverses 200..300 first.
        try check(LocationDraft(segments: [row(20, 30, true), row(1, 10, true)]), "complement(join(1..10,20..30))")
        try check(LocationDraft(segments: [row(1, 10), row(20, 30, true), row(40, 50)]), "join(1..10,complement(20..30),40..50)")
        try check(LocationDraft(segments: [row(20, 30, true), row(1, 10)]), "join(complement(20..30),1..10)")
        try check(LocationDraft(segments: [row(1, 10), row(20, 30)], kind: .order), "order(1..10,20..30)")
        try check(LocationDraft(segments: [row(20, 30, true), row(1, 10, true)], kind: .order), "complement(order(1..10,20..30))")
        let segments = try LocationParser.parse("complement(join(1..10,20..30))", length: 100).segments
        #expect(segments.map(\.range) == [19..<30, 0..<10] && segments.allSatisfy { $0.strand == .reverse })
    }

    @Test func partialEndsAndSingleBases() throws {
        try check(LocationDraft(segments: [row(5, 20, false, true, true)]), "<5..>20")
        try check(LocationDraft(segments: [row(5, 20, true, true, false)]), "complement(<5..20)")
        try check(LocationDraft(segments: [row(5, 5, false, true)]), "<5..5")
        try check(LocationDraft(segments: [row(30, 40, true, false, true), row(1, 10, true, true)]), "complement(join(<1..10,30..>40))")
        let segments = try LocationParser.parse("complement(join(<1..10,30..>40))", length: 100).segments
        #expect(segments.map(\.partialUpper) == [true, false] && segments.map(\.partialLower) == [false, true])
    }

    @Test func originCrossingRowsOnCircularRecordsOnly() throws {
        try check(LocationDraft(segments: [row(90, 10)]), "join(90..100,1..10)", topology: .circular)
        try check(LocationDraft(segments: [row(90, 10, true)]), "complement(join(90..100,1..10))", topology: .circular)
        try check(LocationDraft(segments: [row(90, 10, false, true, true)]), "join(<90..100,1..>10)", topology: .circular)
        try check(LocationDraft(segments: [row(90, 10, true, false, true), row(40, 50, true)]), "complement(join(40..50,90..100,1..>10))", topology: .circular)
        // Matches the established simple-location spelling for a reverse origin span.
        #expect(try LocationDraft(segments: [row(5800, 90, true)]).expression(length: 6000, topology: .circular)
                == AnnotationForms.location(start: 5800, end: 90, reverse: true, length: 6000, topology: .circular))
        // A lone crossing row is one contiguous span even when order() is chosen.
        #expect(try LocationDraft(segments: [row(90, 10)], kind: .order).expression(length: 100, topology: .circular) == "join(90..100,1..10)")
        #expect(throws: (any Error).self) { try LocationDraft(segments: [row(90, 10)]).expression(length: 100, topology: .linear) }
        #expect(throws: (any Error).self) { try LocationDraft(segments: [row(90, 10)]).expression(length: 100, topology: .unknown) }
        #expect(throws: (any Error).self) { try LocationDraft(segments: [row(90, 10), row(30, 40)], kind: .order).expression(length: 100, topology: .circular) }
    }

    @Test func rejectsInvalidDrafts() {
        #expect(throws: (any Error).self) { try LocationDraft(segments: []).expression(length: 100, topology: .linear) }
        #expect(throws: (any Error).self) { try LocationDraft(segments: [row(0, 10)]).expression(length: 100, topology: .linear) }
        #expect(throws: (any Error).self) { try LocationDraft(segments: [row(1, 101)]).expression(length: 100, topology: .linear) }
    }

    @Test func storedExpressionsRoundTripTheirTraversal() throws {
        let circular = [
            "181..540", "complement(join(1..3,40..48))", "join(complement(50..60),complement(1..3))", "join(590..600,1..10)",
            "complement(join(<590..600,1..>10))", "order(1..10,20..30)", "complement(order(1..10,20..30))", "join(join(1..5,7..9),12..20)",
            "join(1..10,complement(20..30),40..50)", "<1..>12", "7", "join(1..600,1..50)", "join(50..600,1..50)"
        ]
        for text in circular {
            let location = try LocationParser.parse(text, length: 600)
            let draft = try #require(LocationDraft(location: location, length: 600, topology: .circular), "\(text)")
            let regenerated = try draft.expression(length: 600, topology: .circular)
            #expect(try LocationParser.parse(regenerated, length: 600).segments == location.segments, "\(text) → \(regenerated)")
        }
        // A wrap is one row; a full first pass that restarts at 1 is not a crossing.
        #expect(LocationDraft(location: try LocationParser.parse("join(590..600,1..10)", length: 600), length: 600, topology: .circular)?.segments == [row(590, 10)])
        #expect(LocationDraft(location: try LocationParser.parse("join(1..600,1..50)", length: 600), length: 600, topology: .circular)?.segments.count == 2)
        #expect(LocationDraft(location: try LocationParser.parse("join(590..600,1..10)", length: 600), length: 600, topology: .linear)?.segments.count == 2)
    }

    @Test func unresolvedBetweenAndMixedLocationsStayReadOnly() throws {
        for text in ["join(1..5,AB123.1:1..10)", "5^6", "join(1..5,8^9)", "order(join(1..2,4..5),8..9)", "join(order(1..2,4..5),8..9)", "3.9"] {
            let location = try LocationParser.parse(text, length: 100)
            #expect(LocationDraft(location: location, length: 100, topology: .linear) == nil, "\(text)")
            #expect(LocationDraft.readOnlyReason(location) != nil)
        }
    }
}

struct QualifierDraftTests {
    @Test func untouchedRowsKeepExactRawTextAndOrder() throws {
        let original = [FeatureQualifier(key: "note", value: "two  spaces", raw: "/note=\"two  spaces\"   "),
                         FeatureQualifier(key: "pseudo", value: nil, raw: "/pseudo"),
                         FeatureQualifier(key: "note", value: "second", raw: "/note=\"second\"")]
        var drafts = [QualifierDraft](qualifiers: original)
        #expect(try drafts.qualifiers() == original)
        // Reordering keeps raw text; editing rebuilds only that row.
        drafts.swapAt(0, 2)
        #expect(try drafts.qualifiers() == [original[2], original[1], original[0]])
        drafts[0].value = "edited \"quoted\"\nline"
        let built = try drafts.qualifiers()
        #expect(built[0] == FeatureQualifier(key: "note", value: "edited \"quoted\" line", raw: "/note=\"edited \"\"quoted\"\" line\""))
        #expect(built[2] == original[0])
        // Reverting a value restores the original raw spelling.
        drafts[0].value = "second"
        #expect(try drafts.qualifiers()[0] == original[2])
        // Flags, repeated keys and invalid input.
        drafts.append(QualifierDraft(key: "note", value: "third"))
        drafts.append(QualifierDraft(key: "ribosomal_slippage", value: nil))
        #expect(try drafts.qualifiers().suffix(2).map(\.raw) == ["/note=\"third\"", "/ribosomal_slippage"])
        drafts.append(QualifierDraft(key: "bad key", value: "x"))
        #expect(throws: (any Error).self) { try drafts.qualifiers() }
        #expect(throws: (any Error).self) { try [QualifierDraft(key: "note", value: "a\u{7}b")].qualifiers() }
    }

    @Test func firstOccurrenceAndDisplayColorHelpers() throws {
        var drafts = [QualifierDraft](qualifiers: [try AnnotationForms.makeQualifier("note", "a"), try AnnotationForms.makeQualifier("ApEinfo_fwdcolor", "#111111"),
                                                   try AnnotationForms.makeQualifier("ApEinfo_revcolor", "#111111"), try AnnotationForms.makeQualifier("note", "b")])
        drafts.setFirst("note", "A")
        #expect(drafts.map(\.value) == ["A", "#111111", "#111111", "b"])
        drafts.setFirst("label", "name")
        #expect(drafts.last?.key == "label" && drafts.first("label") == "name")
        drafts.setFirst("label", nil)
        #expect(drafts.first("label") == nil)
        // A reverse color that exists mirrors the new forward color; Default removes both.
        drafts.setDisplayColor("#ABCDEF")
        #expect(drafts.first("ApEinfo_fwdcolor") == "#ABCDEF" && drafts.first("ApEinfo_revcolor") == "#ABCDEF")
        drafts.setDisplayColor(nil)
        #expect(!drafts.contains { $0.key.hasPrefix("ApEinfo") } && drafts.count == 2)
        drafts.setDisplayColor("#123456")
        #expect(drafts.first("ApEinfo_fwdcolor") == "#123456" && drafts.first("ApEinfo_revcolor") == nil)
        #expect(AnnotationForms.isDisplayColor("#a1B2c3") && !AnnotationForms.isDisplayColor("#12345") && !AnnotationForms.isDisplayColor("#+12345"))
    }
}

struct AnnotationBulkTests {
    func repository(_ text: String) throws -> (Repository, URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckBulk-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("p.gb")
        try Data(text.utf8).write(to: url)
        return (try Repository(url: dir.appendingPathComponent("library.sqlite")), url, dir)
    }
    let dna = "ATG" + String(repeating: "GCA", count: 15) + "TAA" + String(repeating: "C", count: 46)
    var file: String {
        """
        LOCUS       pBulk \(dna.count) bp DNA circular SYN 01-JAN-2026
        DEFINITION  Test.
        ACCESSION   pBulk
        VERSION     pBulk.1
        FEATURES             Location/Qualifiers
             misc_feature    1..12
                             /label="a"
                             /ApEinfo_fwdcolor="#ff0000"
                             /ApEinfo_revcolor="#ff0000"
             misc_feature    complement(20..30)
             CDS             1..51
                             /label="cds"
                             /translation="MWRONG"
             CDS             complement(join(1..3,40..48))
                             /label="exception"
                             /ribosomal_slippage
        ORIGIN
                1 \(dna.lowercased())
        //
        """
    }

    @Test func bulkOperationsAreOneVersionAndOneUndoStep() async throws {
        let (r, url, dir) = try repository(file)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try await r.importSequences(urls: [url], folderID: nil)[0]
        let original = try await r.record(id: id)
        let ids = original.features.map(\.id)
        let versions = try await r.versionIDs(recordID: id).count

        let recolored = try AnnotationBulk.recoloring([ids[0], ids[1]], color: "#3366CC", in: original.features)
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: recolored, name: "Recolor 2 Features")
        var current = try await r.record(id: id)
        #expect(try await r.versionIDs(recordID: id).count == versions + 1)
        #expect(try await r.annotationUndoState(recordID: id).undo == "Recolor 2 Features")
        #expect(current.features[0].values("ApEinfo_fwdcolor") == ["#3366CC"] && current.features[0].values("ApEinfo_revcolor") == ["#3366CC"])
        #expect(current.features[1].values("ApEinfo_fwdcolor") == ["#3366CC"] && current.features[1].values("ApEinfo_revcolor").isEmpty)
        #expect(current.features[2] == original.features[2] && current.features[0].qualifiers[0] == original.features[0].qualifiers[0])

        let reset = try AnnotationBulk.recoloring([ids[0]], color: nil, in: current.features)
        #expect(!reset[0].qualifiers.contains { $0.key.hasPrefix("ApEinfo") })
        #expect(throws: (any Error).self) { try AnnotationBulk.recoloring([ids[0]], color: "blue", in: current.features) }

        let deleted = try AnnotationBulk.deleting([ids[0], ids[2]], from: current.features)
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: deleted, name: "Delete 2 Features")
        #expect(try await r.record(id: id).features.map(\.id) == [ids[1], ids[3]])
        #expect(try await r.annotationUndoState(recordID: id).undo == "Delete 2 Features")
        try await r.undoAnnotation(recordID: id)
        current = try await r.record(id: id)
        #expect(current.features.map(\.id) == ids)

        // Retyping: a type-named feature takes the new name; a CDS supersedes its translation.
        let retyped = try AnnotationBulk.retyping([ids[1], ids[2]], to: "promoter", in: current.features)
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: retyped, name: "Change Type of 2 Features")
        current = try await r.record(id: id)
        #expect(current.features[1].type == "promoter" && current.features[1].label == "promoter")
        #expect(current.features[2].type == "promoter" && current.features[2].label == "cds" && current.features[2].values("translation").isEmpty)
        #expect(current.features[2].values("note").contains { $0.contains("MWRONG") })
        #expect(try await r.annotationUndoState(recordID: id).undo == "Change Type of 2 Features")

        // A translation-exception CDS refuses retyping: nothing changes, no version, history intact.
        let before = try await r.versionIDs(recordID: id).count
        let refused = try AnnotationBulk.retyping([ids[0], ids[3]], to: "misc_feature", in: current.features)
        let snapshot = try await r.annotationSnapshot(recordID: id)
        await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: snapshot, features: refused, name: "Change Type of 2 Features") }
        #expect(try await r.record(id: id).features == current.features)
        #expect(try await r.versionIDs(recordID: id).count == before)
        #expect(try await r.annotationUndoState(recordID: id).undo == "Change Type of 2 Features")
        // Stale or missing identities change nothing.
        #expect(throws: (any Error).self) { try AnnotationBulk.deleting(["missing"], from: current.features) }
        #expect(throws: (any Error).self) { try AnnotationBulk.retyping([], to: "gene", in: current.features) }
        #expect(try await r.integrityCheck() == "ok")
    }

    @Test func explicitTranslationRefreshSupersedesOnce() async throws {
        let (r, url, dir) = try repository(file)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try await r.importSequences(urls: [url], folderID: nil)[0]
        let record = try await r.record(id: id)
        let cds = record.features[2]
        let refreshed = try AnnotationForms.refreshingTranslation(cds, old: cds, record: record)
        #expect(refreshed.values("translation") == ["M" + String(repeating: "A", count: 15)])
        #expect(refreshed.values("note") == ["SeqDeck previous /translation (superseded annotation): MWRONG"])
        // Refreshing an agreeing translation is a no-op.
        #expect(try AnnotationForms.refreshingTranslation(refreshed, old: refreshed, record: record) == refreshed)
        var features = record.features
        features[2] = refreshed
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: features, name: "Edit Annotation")
        let saved = try await r.record(id: id).features[2]
        #expect(saved.values("note").count == 1 && saved.values("translation") == refreshed.values("translation"))
        // With changed biology, reconcile owns the refresh; the helper leaves it alone.
        let moved = cds.replacing(qualifiers: cds.qualifiers + [try AnnotationForms.makeQualifier("codon_start", "2")])
        #expect(try AnnotationForms.refreshingTranslation(moved, old: cds, record: record) == moved)
        // Translation-exception CDSs cannot be derived reliably.
        #expect(throws: (any Error).self) { try AnnotationForms.refreshingTranslation(record.features[3], old: record.features[3], record: record) }
    }
}
