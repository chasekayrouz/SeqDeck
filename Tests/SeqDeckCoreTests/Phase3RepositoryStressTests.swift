import Foundation
import Testing
@testable import SeqDeckCore

extension Repository {
    /// Includes complete stacks, revision and epoch so rollback assertions catch partial
    /// session updates as well as changed heads. Only used with synthetic repositories.
    func phase3SessionState(_ id: String) throws -> [String] {
        let history = contentHistories[id] ?? ContentHistory()
        var state = [annotationEpoch.uuidString, String(annotationRevisions[id, default: 0]), history.headVersionID ?? "nil"]
        for stack in [history.undo, history.redo] {
            state.append("stack")
            for step in stack { state += [step.name, step.before, step.after] }
        }
        return state
    }
}

struct Phase3AnnotationStressTests {
    @Test func seededEditsUndoRedoAndFailuresPreserveDNAAndExactHistory() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository, dna = "ATG" + String(repeating: "GCA", count: 30) + "TAA"
        let id = try await fixture.add("annotations", dna: dna, topology: "circular")
        let originalSource = try await r.originalSource(recordID: id).bytes
        var rng = Phase3Random(state: 0xC01117)
        var undo: [([SequenceFeature], [SequenceFeature])] = [], redo: [([SequenceFeature], [SequenceFeature])] = []
        var expected: [SequenceFeature] = []
        for step in 0..<65 {
            let action = rng.int(0...6)
            if action == 5, let transition = undo.popLast() {
                try await r.undoAnnotation(recordID: id)
                expected = transition.0; redo.append(transition)
            } else if action == 6, let transition = redo.popLast() {
                try await r.undoAnnotation(recordID: id, redo: true)
                expected = transition.1; undo.append(transition)
            } else {
                let baseline = try await r.annotationSnapshot(recordID: id)
                var proposed = expected
                if proposed.isEmpty || action == 0 || action >= 5 {
                    let start = rng.int(1...90)
                    proposed.append(try AnnotationForms.newFeature(type: "misc_feature", label: "new \(step)", location: "\(start)..\(start + 5)", length: dna.count))
                } else {
                    let index = rng.int(0...(proposed.count - 1)), feature = proposed[index]
                    switch action {
                    case 1: proposed = try AnnotationBulk.deleting([feature.id], from: proposed)
                    case 2: proposed = try AnnotationBulk.retyping([feature.id], to: feature.type == "gene" ? "promoter" : "gene", in: proposed)
                    case 3: proposed = try AnnotationBulk.recoloring([feature.id], color: step % 2 == 0 ? "#123456" : "#ABCDEF", in: proposed)
                    default:
                        let location = try LocationDraft(segments: [.init(start: rng.int(1...dna.count), end: rng.int(1...dna.count), reverse: rng.bool())]).expression(length: dna.count, topology: .circular)
                        proposed[index] = try feature.edited(type: feature.type, label: feature.label, location: location, qualifiers: feature.qualifiers, length: dna.count)
                    }
                }
                let before = expected
                try await r.commitAnnotations(baseline: baseline, features: proposed, name: "Step \(step)")
                expected = try await r.record(id: id).features
                #expect(expected.map(\.id) == proposed.map(\.id))
                #expect(expected.map(\.location) == proposed.map(\.location))
                #expect(expected.map(\.type) == proposed.map(\.type))
                #expect(expected.map(\.qualifiers) == proposed.map(\.qualifiers))
                if expected != before {
                    undo.append((before, expected)); redo = []
                    await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: baseline, features: [], name: "Stale") }
                }
            }
            let current = try await r.record(id: id)
            #expect(current.features == expected && current.bases == dna, "seed=0xC01117 step=\(step)")
            #expect(current.features.map(\.ordinal) == Array(0..<expected.count))
            if step % 10 == 0 {
                let baseline = try await r.annotationSnapshot(recordID: id), versions = try await r.versionIDs(recordID: id)
                let session = try await r.phase3SessionState(id)
                let invalid = try AnnotationForms.newFeature(type: "bad/type", label: "invalid", location: "1..3", length: dna.count)
                await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: baseline, features: expected + [invalid], name: "Refused") }
                #expect(try await r.versionIDs(recordID: id) == versions)
                #expect(try await r.phase3SessionState(id) == session)
                #expect(try await r.record(id: id).features == expected)
            }
        }
        while let transition = undo.popLast() {
            try await r.undoAnnotation(recordID: id)
            #expect(try await r.record(id: id).features == transition.0)
        }
        for versionID in try await r.versionIDs(recordID: id) {
            let version = try await r.version(id: versionID)
            #expect(version.content.bases == dna && version.content.topology == .circular)
        }
        #expect(try await r.originalSource(recordID: id).bytes == originalSource)
        #expect(try await r.integrityCheck() == "ok")
    }

    @Test func SQLWriteAndCommitFailuresRollBackDatabaseAndSessionStacks() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository, id = try await fixture.add("rollback", dna: "ATGGCTGCTTAA")
        let feature = try AnnotationForms.newFeature(type: "CDS", label: "coding", location: "1..12", length: 12)
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: [feature], name: "Add")
        try await r.undoAnnotation(recordID: id)
        // Both a pre-publish ABORT and a deferred foreign-key failure at COMMIT.
        for deferred in [false, true] {
            let baseline = try await r.annotationSnapshot(recordID: id), versions = try await r.versionIDs(recordID: id)
            let session = try await r.phase3SessionState(id)
            if deferred { try await r.installDeferredVersionCommitFailure() } else { try await r.installVersionPublishFailure() }
            await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: baseline, features: [feature], name: "Fail") }
            #expect(try await r.versionIDs(recordID: id) == versions)
            #expect(try await r.record(id: id).features == baseline.record.features)
            #expect(try await r.phase3SessionState(id) == session)
            await #expect(throws: (any Error).self) { try await r.undoAnnotation(recordID: id, redo: true) }
            #expect(try await r.phase3SessionState(id) == session)
            #expect(try await r.versionIDs(recordID: id) == versions)
            if deferred { try await r.removeDeferredVersionCommitFailure() } else { try await r.removeVersionPublishFailure() }
        }
        try await r.undoAnnotation(recordID: id, redo: true)
        #expect(try await r.record(id: id).features.first?.values("translation") == ["MAA"])
        #expect(try await r.integrityCheck() == "ok")
        try RepositorySnapshots.validate(SQLite(path: fixture.directory.appendingPathComponent("library.sqlite").path))
    }

    @Test func untouchedImportedFeaturesDoNotBlockUnrelatedCommits() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository
        // Imported colors need not satisfy the new editor's #RRGGBB entry rule.
        let id = try await fixture.add("legacy", dna: "ACGTACGTACGT", features: "     misc_feature    order(1..3,7..9)\n                     /ApEinfo_fwdcolor=\"red\"")
        let baseline = try await r.annotationSnapshot(recordID: id)
        let added = try AnnotationForms.newFeature(type: "gene", label: "added", location: "1..3", length: 12)
        try await r.commitAnnotations(baseline: baseline, features: baseline.record.features + [added], name: "Add unrelated")
        #expect(try await r.record(id: id).features[0] == baseline.record.features[0])
        try await r.undoAnnotation(recordID: id)
        #expect(try await r.record(id: id).features == baseline.record.features)
        let renamed = baseline.record.features[0].replacing(label: "renamed only")
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: [renamed], name: "Label only")
        let saved = try await r.record(id: id).features[0]
        #expect(saved.label == "renamed only" && saved.qualifiers == renamed.qualifiers && saved.location == renamed.location)
        let recolored = saved.replacing(qualifiers: [try AnnotationForms.makeQualifier("ApEinfo_fwdcolor", "also not hex")])
        let current = try await r.annotationSnapshot(recordID: id)
        await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: current, features: [recolored], name: "Invalid new color") }
    }

    @Test func externalWriterMakesBaselineStaleWithoutOverwriting() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository, id = try await fixture.add("external", dna: "ACGTACGTACGT")
        let baseline = try await r.annotationSnapshot(recordID: id)
        let other = try Repository.legacyWriter(at: fixture.directory.appendingPathComponent("library.sqlite"))
        try await other.renameRecord(id: id, name: "external edit")
        let versions = try await r.versionIDs(recordID: id)
        await #expect(throws: (any Error).self) { try await r.commitAnnotations(baseline: baseline, features: [], name: "Stale") }
        #expect(try await r.versionIDs(recordID: id) == versions)
        #expect(try await r.record(id: id).summary.name == "external edit")
    }

    @Test func wholeListEditsPreserveUntouchedLocationExpressions() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository, id = try await fixture.add("locations", dna: String(repeating: "ACGT", count: 10))
        let expressions = [" complement( join( <1..3, 9..>12 ) ) ", "order(1..3,7..9)", "7^8", "join(1..3,AB123.1:9..20)", "3.9", "join(order(1..3,7..9),12)"]
        let features = try expressions.enumerated().map {
            try AnnotationForms.newFeature(type: "misc_feature", label: "location \($0.offset)", location: $0.element, length: 40)
        }
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: features, name: "Add locations")
        let baseline = try await r.annotationSnapshot(recordID: id)
        let recolored = try AnnotationBulk.recoloring(Set(features.map(\.id)), color: "#123456", in: baseline.record.features)
        try await r.commitAnnotations(baseline: baseline, features: recolored, name: "Colors only")
        let saved = try await r.record(id: id)
        #expect(saved.features.map(\.rawLocation) == expressions)
        #expect(saved.features.map(\.location) == features.map(\.location))
        try await r.undoAnnotation(recordID: id)
        #expect(try await r.record(id: id).features == baseline.record.features)
    }
}

struct Phase3PlacementStressTests {
    @Test func failedPlacementCommitKeepsAnnotationAndLibraryHistories() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository, id = try await fixture.add("placement", dna: "ACGTACGTACGT")
        let feature = try AnnotationForms.newFeature(type: "misc_feature", label: "feature", location: "1..12", length: 12)
        try await r.commitAnnotations(baseline: r.annotationSnapshot(recordID: id), features: [feature], name: "Add")
        let before = try await r.recordPlacements(ids: [id])
        var after = before; after[0].name = "new name"; after[0].trashed = true
        let session = try await r.phase3SessionState(id), versions = try await r.versionIDs(recordID: id)
        try await r.installDeferredVersionCommitFailure()
        await #expect(throws: (any Error).self) { try await r.applyPlacements(after, expecting: before) }
        #expect(try await r.phase3SessionState(id) == session)
        #expect(try await r.versionIDs(recordID: id) == versions)
        #expect(try await r.recordPlacements(ids: [id]) == before)
        try await r.removeDeferredVersionCommitFailure()
        try await r.undoAnnotation(recordID: id)
        #expect(try await r.record(id: id).features.isEmpty)
        #expect(try await r.integrityCheck() == "ok")
    }

    @Test func seededRenameMoveTrashJournalAndAtomicRefusals() async throws {
        let fixture = try Phase3Repository(); defer { fixture.remove() }
        let r = fixture.repository
        var ids: [String] = []
        for i in 0..<4 { ids.append(try await fixture.add("record\(i)", dna: "ACGTACGTACGT")) }
        let a = try await r.createFolder(name: "duplicate", parentID: nil)
        let b = try await r.createFolder(name: "duplicate", parentID: a)
        let folders: [String?] = [nil, a, b]
        var rng = Phase3Random(state: 0xF01DE2), journal = LibraryUndoJournal()
        var expected = try await r.recordPlacements(ids: ids)
        for step in 0..<75 {
            let action = rng.int(0...4)
            if action >= 3, case .library(let change) = journal.target(redo: action == 4, activeRecordID: nil, annotationAvailable: false) {
                let redo = action == 4
                try await r.applyPlacements(redo ? change.after : change.before, expecting: redo ? change.before : change.after)
                journal.complete(change, redo: redo)
                expected = redo ? change.after : change.before
            } else {
                var targets = expected
                let index = rng.int(0...3)
                switch action {
                case 0: targets[index].name = "duplicate \(rng.int(0...2))"
                case 1: targets[index].folderID = folders[rng.int(0...2)]
                default: targets[index].trashed.toggle()
                }
                try await r.applyPlacements(targets, expecting: expected)
                journal.record(LibraryChange(name: "step \(step)", before: expected, after: targets))
                expected = targets
            }
            #expect(try await r.recordPlacements(ids: ids) == expected, "seed=0xF01DE2 step=\(step)")
        }
        let before = try await r.recordPlacements(ids: ids.sorted())
        var invalid = before
        invalid[0].name = "must roll back"; invalid[0].trashed.toggle(); invalid[3].folderID = UUID().uuidString
        let versions = try await r.versionIDs(recordID: before[0].id)
        let originalFolder = try await r.folderPlacement(id: a)
        var renamedFolder = originalFolder; renamedFolder.name = "must roll back too"
        let savedJournal = journal
        await #expect(throws: (any Error).self) { try await r.applyPlacements(invalid, expecting: before, folder: renamedFolder, expectingFolder: originalFolder) }
        #expect(try await r.recordPlacements(ids: ids.sorted()) == before)
        #expect(try await r.folderPlacement(id: a) == originalFolder)
        #expect(try await r.versionIDs(recordID: before[0].id) == versions)
        #expect(journal == savedJournal)
        var cycle = originalFolder; cycle.parentID = b
        await #expect(throws: (any Error).self) { try await r.applyPlacements([], expecting: [], folder: cycle, expectingFolder: originalFolder) }
        cycle.parentID = a
        await #expect(throws: (any Error).self) { try await r.applyPlacements([], expecting: [], folder: cycle, expectingFolder: originalFolder) }
        try await r.renameRecord(id: before[0].id, name: "changed elsewhere")
        await #expect(throws: (any Error).self) { try await r.applyPlacements(before, expecting: before) }
        if let entry = journal.undoEntries.last { journal.drop(entry.change, redo: false) }
        #expect(journal.undoEntries.count == savedJournal.undoEntries.count - 1)
        for id in ids {
            for versionID in try await r.versionIDs(recordID: id) {
                #expect(try await r.version(id: versionID).content.bases == "ACGTACGTACGT")
            }
        }
        #expect(try await r.integrityCheck() == "ok")
    }
}
