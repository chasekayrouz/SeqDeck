import Foundation
import Testing
@testable import SeqDeckCore

struct EndpointDragTests {
    func region(_ start: Int, _ count: Int, _ length: Int, circular: Bool) -> SequenceRegion {
        SequenceRegion(start: start, count: count, length: length, circular: circular)!
    }

    @Test func linearHandlesClampAndSwapRolesWhenCrossing() {
        // Selection 11–20 (zero-based 10..<20) on a 100 bp linear molecule.
        var end = EndpointDrag(region: region(10, 10, 100, circular: false), moving: .end, circular: false, allowsCrossing: true)
        #expect(end.anchor == 10 && end.movingBase == 19 && end.movingEnd == .end)
        #expect(end.move(to: 29) == region(10, 20, 100, circular: false))
        #expect(end.move(to: 500) == region(10, 90, 100, circular: false)) // clamps to the last base
        // Passing the fixed start: the moving end becomes the start; 6–11.
        #expect(end.move(to: 5) == region(5, 6, 100, circular: false))
        #expect(end.movingEnd == .start)
        #expect(end.move(to: -40) == region(0, 11, 100, circular: false)) // clamps to base 1
        var start = EndpointDrag(region: region(10, 10, 100, circular: false), moving: .start, circular: false, allowsCrossing: true)
        #expect(start.anchor == 19 && start.movingBase == 10 && start.movingEnd == .start)
        #expect(start.move(to: 15) == region(15, 5, 100, circular: false))
        #expect(start.move(to: 30) == region(19, 12, 100, circular: false))
        // Never crosses the origin on linear DNA, even for a far jump.
        #expect(start.move(to: 99) == region(19, 81, 100, circular: false))
    }

    @Test func circularHandlesFollowTheDragAcrossTheOrigin() {
        // End handle of 91–100 on a 100 bp circle moves forward across the origin to base 5.
        var end = EndpointDrag(region: region(90, 10, 100, circular: true), moving: .end, circular: true, allowsCrossing: true)
        #expect(end.move(to: 0) == region(90, 11, 100, circular: true))
        let wrapped = end.move(to: 4)
        #expect(wrapped == region(90, 15, 100, circular: true))
        #expect(wrapped.ranges == [90..<100, 0..<5])
        // Continuing round keeps growing instead of flipping to the shorter arc.
        for base in stride(from: 10, through: 80, by: 10) { end.move(to: base) }
        #expect(end.region == region(90, 91, 100, circular: true))
        // The whole molecule is the limit.
        for base in [85, 88, 89, 92] { end.move(to: base) }
        #expect(end.region.count == 100)
        // Start handle of 11–20 moves backward across the origin to 96.
        var start = EndpointDrag(region: region(10, 10, 100, circular: true), moving: .start, circular: true, allowsCrossing: true)
        start.move(to: 2)
        #expect(start.move(to: 95) == region(95, 25, 100, circular: true))
        #expect(start.region.ranges == [95..<100, 0..<20])
    }

    @Test func featureBoundariesNeverCrossTheirFixedEnd() {
        var end = EndpointDrag(region: region(10, 10, 100, circular: false), moving: .end, circular: false, allowsCrossing: false)
        #expect(end.move(to: 3) == region(10, 1, 100, circular: false))
        #expect(end.movingEnd == .end)
        #expect(end.move(to: 12) == region(10, 3, 100, circular: false))
        var start = EndpointDrag(region: region(10, 10, 100, circular: true), moving: .start, circular: true, allowsCrossing: false)
        #expect(start.move(to: 25) == region(19, 1, 100, circular: true))
        #expect(start.move(to: 15) == region(15, 5, 100, circular: true))
        // On a circle the start may still travel backward across the origin.
        start.move(to: 5); start.move(to: 0)
        #expect(start.move(to: 97) == region(97, 23, 100, circular: true))
    }
}

struct FeatureResizeTests {
    func feature(_ raw: String, length: Int = 100, qualifiers: [FeatureQualifier] = []) throws -> SequenceFeature {
        SequenceFeature(id: UUID().uuidString, ordinal: 0, type: "misc_feature", label: "f", rawLocation: raw,
                        location: try LocationParser.parse(raw, length: length), qualifiers: qualifiers, provenance: "test")
    }

    @Test func resizableShapesMapToRegionsAndBack() throws {
        let span = try #require(AnnotationForms.resizableRegion(try feature("11..20"), length: 100, topology: .linear))
        #expect(span.region.start == 10 && span.region.count == 10 && !span.reverse)
        let reverse = try #require(AnnotationForms.resizableRegion(try feature("complement(join(91..100,1..5))"), length: 100, topology: .circular))
        #expect(reverse.region.ranges == [90..<100, 0..<5] && reverse.reverse)
        // The origin-spanning join is only simple on explicitly circular DNA.
        #expect(AnnotationForms.resizableRegion(try feature("join(91..100,1..5)"), length: 100, topology: .linear) == nil)

        let original = try feature("complement(11..20)")
        let grown = try AnnotationForms.resizing(original, start: 11, end: 30, length: 100, topology: .linear)
        #expect(grown.rawLocation == "complement(11..30)" && grown.id == original.id)
        let crossing = try AnnotationForms.resizing(original, start: 95, end: 20, length: 100, topology: .circular)
        #expect(crossing.rawLocation == "complement(join(95..100,1..20))")
        #expect(crossing.location.segments.allSatisfy { $0.strand == .reverse })
        // Unchanged coordinates keep the stored spelling exactly.
        let spelled = try feature("11 .. 20")
        #expect(try AnnotationForms.resizing(spelled, start: 11, end: 20, length: 100, topology: .linear) == spelled)
        #expect(throws: (any Error).self) { try AnnotationForms.resizing(original, start: 20, end: 11, length: 100, topology: .linear) }
        #expect(throws: (any Error).self) { try AnnotationForms.resizing(original, start: 0, end: 11, length: 100, topology: .linear) }
    }

    @Test func complexPartialUnresolvedAndExceptionLocationsAreNotDraggable() throws {
        for raw in ["join(1..5,11..20)", "order(1..5,11..20)", "<11..20", "11..>20", "10^11", "J00194.1:100..202"] {
            let blocked = try feature(raw)
            #expect(AnnotationForms.resizeBlocker(blocked, length: 100, topology: .circular) != nil, "\(raw)")
            #expect(AnnotationForms.resizableRegion(blocked, length: 100, topology: .circular) == nil)
            #expect(throws: (any Error).self) { try AnnotationForms.resizing(blocked, start: 1, end: 30, length: 100, topology: .circular) }
        }
        #expect(AnnotationForms.resizeBlocker(try feature("<11..20"), length: 100, topology: .linear)?.contains("Partial") == true)
        #expect(AnnotationForms.resizeBlocker(try feature("10^11"), length: 100, topology: .linear)?.contains("between-base") == true)
        let exception = try feature("11..40", qualifiers: [FeatureQualifier(key: "ribosomal_slippage", value: nil, raw: "/ribosomal_slippage")])
        #expect(AnnotationForms.resizeBlocker(exception, length: 100, topology: .linear)?.contains("exception") == true)
    }

    @Test func resizingCommitsOneVersionAndSupersedesTheTranslation() async throws {
        let features = """
             CDS             4..15
                             /label="orf"
                             /translation="MAAA"
             misc_feature    20..30
                             /label="other"
        """
        let suite = LibraryOperationTests()
        let (r, paths, dir) = try suite.repository([("p.gb", suite.genbank("pDrag", "CCCATGGCAGCAGCATAAGGG" + String(repeating: "T", count: 19), features: features))])
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try await r.importSequences(urls: [URL(fileURLWithPath: paths[0])], folderID: nil)[0]
        let original = try await r.record(id: id)
        let versions = try await r.versionIDs(recordID: id).count
        let cds = original.features[0]
        let resized = try AnnotationForms.resizing(cds, start: 4, end: 18, length: original.bases.count, topology: original.topology)
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: [resized, original.features[1]], name: "Resize orf")
        let saved = try await r.record(id: id)
        #expect(saved.features[0].rawLocation == "4..18" && saved.features[1] == original.features[1])
        // 4..18 now includes the TAA stop; the derived protein omits it.
        #expect(saved.features[0].values("translation") == ["MAAA"])
        #expect(saved.features[0].values("note").contains { $0.contains("superseded") && $0.contains("MAAA") })
        #expect(try await r.versionIDs(recordID: id).count == versions + 1)
        #expect(try await r.annotationUndoState(recordID: id).undo == "Resize orf")
        try await r.undoAnnotation(recordID: id)
        #expect(try await r.record(id: id).features == original.features)
    }
}
