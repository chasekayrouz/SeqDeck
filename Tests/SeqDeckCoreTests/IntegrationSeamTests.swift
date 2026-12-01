import Foundation
import Testing
@testable import SeqDeckCore

/// Contracts between features that the app's Undo routing relies on: ⌘Z recency is
/// stamped only when an annotation action writes a version, so a commit that changes
/// nothing must leave the version and the annotation Undo history exactly as they were.
struct AnnotationRecencySeamTests {
    let dna = "ATG" + String(repeating: "GCA", count: 15) + "TAA" + String(repeating: "C", count: 46)
    var file: String {
        """
        LOCUS       pSeam \(dna.count) bp DNA circular SYN 01-JAN-2026
        FEATURES             Location/Qualifiers
             misc_feature    1..12
                             /label="plain"
             CDS             1..51
                             /label="cds"
        ORIGIN
                1 \(dna.lowercased())
        //
        """
    }

    @Test func noOpCommitsWriteNoVersionWhileUndoAndRestoreDo() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckSeam-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("p.gb")
        try Data(file.utf8).write(to: url)
        let r = try Repository(url: dir.appendingPathComponent("library.sqlite"))
        let id = try await r.importSequences(urls: [url], folderID: nil)[0]
        let original = try await r.record(id: id)
        let ids = original.features.map(\.id)

        // One real edit gives the record an Undo step to protect.
        let recolored = try AnnotationBulk.recoloring([ids[0]], color: "#3366CC", in: original.features)
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: recolored, name: "Recolor Feature")
        let edited = try await r.record(id: id)
        #expect(edited.versionID != original.versionID)
        let versions = try await r.versionIDs(recordID: id).count

        // Editor Save without changes, Default on an uncolored feature, Change Type to the same type.
        let unchanged: [(String, [SequenceFeature])] = [
            ("Edit Annotation", edited.features),
            ("Recolor Feature", try AnnotationBulk.recoloring([ids[1]], color: nil, in: edited.features)),
            ("Change Feature Type", try AnnotationBulk.retyping([ids[0]], to: "misc_feature", in: edited.features))
        ]
        for (name, features) in unchanged {
            try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: features, name: name)
            #expect(try await r.record(id: id).versionID == edited.versionID, "\(name) changed nothing, so it writes no version")
            #expect(try await r.versionIDs(recordID: id).count == versions)
            let state = try await r.annotationUndoState(recordID: id)
            #expect(state.undo == "Recolor Feature" && state.redo == nil, "\(name) leaves the real Undo step on top")
        }

        // Undo, Redo and History restore each write a new version (and so are stamped).
        try await r.undoAnnotation(recordID: id)
        let undone = try await r.record(id: id)
        #expect(undone.versionID != edited.versionID && undone.features == original.features)
        try await r.undoAnnotation(recordID: id, redo: true)
        let redone = try await r.record(id: id)
        #expect(redone.versionID != undone.versionID && redone.features == edited.features)
        try await r.restoreVersion(recordID: id, versionID: original.versionID, expectedCurrentVersionID: redone.versionID)
        let restored = try await r.record(id: id)
        #expect(restored.versionID != redone.versionID && restored.features == original.features && restored.sha256 == original.sha256)
        let cleared = try await r.annotationUndoState(recordID: id)
        #expect(cleared.undo == nil && cleared.redo == nil, "Restore clears annotation Undo")
    }
}
