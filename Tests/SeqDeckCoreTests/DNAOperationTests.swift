import Foundation
import Testing
@testable import SeqDeckCore

/// Repository commits of ADR 0002 DNA operations: one version each, replayed by validation,
/// undone by snapshot, and atomic on failure. Temporary repositories only.
extension RepositoryTests {
    func content(_ repo: Repository, _ id: String) async throws -> RecordVersionContent {
        try await repo.version(id: repo.record(id: id).versionID).content
    }

    func annotated(_ repo: Repository, _ fasta: String, topology: Topology? = nil, _ locations: [String]) async throws -> String {
        let id = try await repo.importSequences(urls: [file(fasta)], folderID: nil, declaredTopology: topology)[0]
        let length = try await repo.record(id: id).bases.utf8.count
        _ = try await repo.commitAnnotations(baseline: repo.annotationSnapshot(recordID: id), features: try locations.enumerated().map {
            try AnnotationForms.newFeature(type: "misc_feature", label: "Feature \($0.offset)", location: $0.element, length: length)
        }, name: "Add")
        return id
    }

    @Test func mixedUndoAndRedoAlwaysRestoreMatchingDNAAndFeatureCoordinates() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Mixed undo\nACGTTGCA\n")], folderID: nil)[0]
        let original = try await repo.annotationSnapshot(recordID: id)
        let feature = try await repo.saveAnnotation(baseline: original, featureID: nil,
                                                    edit: AnnotationEdit(type: "gene", label: "Before DNA edit", locationText: "3..5"))
        let annotated = try await repo.annotationSnapshot(recordID: id)
        let script = EditScript([.replace(start: 0, end: 0, bases: "TT")])
        _ = try await repo.commitDNAOperation(.edit(script), recordID: id, expectedCurrentVersionID: annotated.record.versionID)
        let shifted = try await repo.annotationSnapshot(recordID: id)
        #expect(shifted.record.bases == "TTACGTTGCA" && shifted.record.features.map(\.rawLocation) == ["5..7"])
        await #expect(throws: (any Error).self) { try await repo.deleteAnnotation(baseline: annotated, featureID: feature) }
        _ = try await repo.saveAnnotation(baseline: shifted, featureID: feature,
                                          edit: AnnotationEdit(type: "gene", label: "After DNA edit", locationText: "6..8"))
        let final = try await repo.annotationSnapshot(recordID: id)
        #expect(final.record.features.map(\.rawLocation) == ["6..8"])

        for expected in [shifted, annotated, original] {
            try await repo.undoContent(recordID: id)
            let current = try await repo.record(id: id)
            #expect(current.bases == expected.record.bases && current.features == expected.record.features)
            #expect(try await repo.version(id: current.versionID).kind == .undo)
        }
        for expected in [annotated, shifted, final] {
            try await repo.redoContent(recordID: id)
            let current = try await repo.record(id: id)
            #expect(current.bases == expected.record.bases && current.features == expected.record.features)
            #expect(try await repo.version(id: current.versionID).kind == .redo)
        }
        let restored = try await repo.restoreVersion(recordID: id, versionID: annotated.record.versionID,
                                                      expectedCurrentVersionID: repo.record(id: id).versionID)
        await #expect(throws: (any Error).self) { try await repo.undoContent(recordID: id) }
        await #expect(throws: (any Error).self) { try await repo.deleteAnnotation(baseline: annotated, featureID: feature) }
        #expect(try await repo.record(id: id).versionID == restored)
        #expect(try await repo.versionIDs(recordID: id).count == 11)
        try validateLibrary()
    }

    @Test func dnaUndoRequiresItsStoredTransitionEvenWithIntactContentChecksums() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await annotated(repo, ">Undo evidence\nACGTACGT\n", ["3..5"])
        let head = try await repo.record(id: id).versionID
        _ = try await repo.commitDNAOperation(.edit(EditScript([.replace(start: 0, end: 0, bases: "TT")])),
                                              recordID: id, expectedCurrentVersionID: head)
        try await repo.undoContent(recordID: id)
        let undo = try await repo.record(id: id).versionID
        let backup = try await repo.backup()
        let db = try SQLite(path: backup.path, mode: .snapshot)
        try guarded(db, "version_operations_no_delete") {
            try db.execute("DELETE FROM version_operations WHERE version_id = ?", [.text(undo)])
        }
        #expect(throws: (any Error).self) { try RepositorySnapshots.validate(db) }
        await #expect(throws: (any Error).self) { try await repo.previewBackup(at: backup) }
        #expect(try await repo.record(id: id).versionID == undo)
    }

    @Test func setOriginAndReverseComplementCommitOneVersionAndUndoExactly() async throws {
        let repo = try Repository(url: databaseURL)
        let source = genbank()
        let id = try await repo.importSequences(urls: [source], folderID: nil)[0]
        let original = try await content(repo, id), v1 = try await repo.record(id: id).versionID
        let rotation = try DNAOperation.setOrigin(base: 99).plan(on: original)
        #expect(rotation.blocked.isEmpty && !rotation.isNoOp)
        let rotatedID = try #require(try await repo.commitDNAOperation(.setOrigin(base: 99), recordID: id, expectedCurrentVersionID: v1))
        let rotated = try await repo.version(id: rotatedID)
        #expect(rotated.kind == .setOrigin && rotated.number == 2 && rotated.predecessorID == v1)
        #expect(rotated.content.bases == String(original.bases.dropFirst(99) + original.bases.prefix(99)))
        #expect(rotated.content == (try rotation.apply()))
        // A CDS that only moves keeps its /translation (ADR 0002 decision 8).
        let cds = try #require(rotated.content.features.first { $0.label == "kanR · synthetic" })
        #expect(cds.values("translation") == ["MKF"] && cds.rawLocation == "82..93")
        guard case .dnaChange(let record)? = try await repo.versionOperation(versionID: rotatedID) else { Issue.record("missing record"); return }
        // A purely remote annotation has no local base to carry, so the engine removes it (and lists it).
        let remote = original.features.filter { $0.rawLocation == "J00194.1:1..9" }.map { RemovedFeature(id: $0.id, blocked: nil) }
        #expect(record.kind == .setOrigin && record.script == EditScript([.rotate(origin: 99)]) && record.removed == remote && remote.count == 1)
        #expect(try await repo.contentUndoState(recordID: id).undo == "Set Origin")
        // Base 1 is already the origin: nothing is appended. Stale and invalid requests change nothing.
        #expect(try await repo.commitDNAOperation(.setOrigin(base: 0), recordID: id, expectedCurrentVersionID: rotatedID) == nil)
        await #expect(throws: (any Error).self) { try await repo.commitDNAOperation(.reverseComplement, recordID: id, expectedCurrentVersionID: v1) }
        await #expect(throws: (any Error).self) { try await repo.commitDNAOperation(.setOrigin(base: 180), recordID: id, expectedCurrentVersionID: rotatedID) }
        let reversedID = try #require(try await repo.commitDNAOperation(.reverseComplement, recordID: id, expectedCurrentVersionID: rotatedID))
        let reversed = try await repo.version(id: reversedID)
        #expect(reversed.kind == .reverseComplement)
        #expect(Array(reversed.content.bases.utf8) == DNAAlphabet.reverseComplement(Array(rotated.content.bases.utf8)))
        #expect(reversed.content == (try DNAOperation.reverseComplement.plan(on: rotated.content).apply()))
        try validateLibrary()
        // Undo appends versions reproducing each earlier snapshot exactly, UUIDs and spellings included.
        try await repo.undoContent(recordID: id)
        #expect(try await content(repo, id) == rotated.content)
        try await repo.undoContent(recordID: id)
        #expect(try await content(repo, id) == original)
        #expect(try await repo.record(id: id).bases == original.bases)
        try await repo.redoContent(recordID: id)
        #expect(try await content(repo, id) == rotated.content)
        let kinds = try await repo.versionIDs(recordID: id).asyncMap { try await repo.version(id: $0).kind }
        #expect(kinds == [.imported, .setOrigin, .reverseComplement, .undo, .undo, .redo])
        #expect(try await repo.originalSource(recordID: id).bytes == Data(contentsOf: source))
        // Set Origin needs circular DNA.
        let linear = try await repo.importFASTA(urls: [file(">linear\nACGTACGT\n")], folderID: nil)[0]
        await #expect(throws: (any Error).self) {
            try await repo.commitDNAOperation(.setOrigin(base: 2), recordID: linear, expectedCurrentVersionID: repo.record(id: linear).versionID)
        }
        #expect(try await repo.versionIDs(recordID: linear).count == 1)
        await repo.closeForRelaunch()
        let reopened = try Repository(url: databaseURL)
        try validateLibrary()
        #expect(try await reopened.integrityCheck() == "ok")
    }

    @Test func dnaEditCommitUndoRoundTripPreservesTheOriginalImport() async throws {
        let repo = try Repository(url: databaseURL)
        let source = genbank()
        let id = try await repo.importSequences(urls: [source], folderID: nil)[0]
        let bytes = try await repo.originalSource(recordID: id).bytes
        let original = try await content(repo, id), v1 = try await repo.record(id: id).versionID
        let script = EditScript([.replace(start: 100, end: 100, bases: "GGG"), .replace(start: 143, end: 153, bases: ""),
                                 .replace(start: 120, end: 121, bases: "A")])
        let plan = try DNAOperation.edit(script).plan(on: original)
        #expect(plan.blocked.isEmpty && plan.lengthAfter == 173)
        let editID = try #require(try await repo.commitDNAOperation(.edit(script), recordID: id, expectedCurrentVersionID: v1))
        let edited = try await repo.version(id: editID)
        let planned = try plan.apply()
        #expect(edited.kind == .dnaEdit && edited.content == planned)
        let replayed = try script.apply(to: original.bases, topology: .circular)
        #expect(edited.content.bases == replayed)
        #expect(edited.content.name == original.name && edited.content.metadata == original.metadata && edited.content.originalHeader == original.originalHeader)
        #expect(try await repo.record(id: id).summary.length == 173)
        #expect(try await repo.contentUndoState(recordID: id).undo == "Edit DNA")
        // The current-projection search and diff see the new DNA.
        let diff = VersionDiff.compare(original, edited.content)
        #expect(diff.dnaChanged && diff.length?.old == 180 && diff.length?.new == 173)
        try await repo.undoContent(recordID: id)
        let undone = try await repo.version(id: repo.record(id: id).versionID)
        #expect(undone.kind == .undo && undone.content == original)
        #expect(try await repo.versionOperation(versionID: undone.id) == .undo(ContentStep(reproduces: v1, before: v1, after: editID)))
        try await repo.redoContent(recordID: id)
        #expect(try await content(repo, id) == edited.content)
        #expect(try await repo.originalSource(recordID: id).bytes == bytes)
        #expect(try await repo.originalSource(recordID: id).bytes == Data(contentsOf: source))
        // An empty draft is a no-op; an invalid primitive is refused before anything is written.
        let head = try await repo.record(id: id).versionID
        #expect(try await repo.commitDNAOperation(.edit(EditScript()), recordID: id, expectedCurrentVersionID: head) == nil)
        #expect(try await repo.commitDNAOperation(.edit(EditScript([.replace(start: 0, end: 1, bases: String(edited.content.bases.prefix(1)))])),
                                                  recordID: id, expectedCurrentVersionID: head) == nil)
        await #expect(throws: (any Error).self) {
            try await repo.commitDNAOperation(.edit(EditScript([.replace(start: 0, end: 2, bases: "XY")])), recordID: id, expectedCurrentVersionID: head)
        }
        #expect(try await repo.versionIDs(recordID: id).count == 4)
        await repo.closeForRelaunch()
        let reopened = try Repository(url: databaseURL)
        try validateLibrary()
        #expect(try await reopened.integrityCheck() == "ok")
    }

    @Test func blockedFeaturesMustBeRemovedExplicitlyAndUndoRestoresThem() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await annotated(repo, ">Blocked\n" + String(repeating: "ACGTACGTAC", count: 6) + "\n", ["(25.27)..40", "41..50", "55..58"])
        let before = try await repo.record(id: id)
        let (uncertain, deleted, plain) = (before.features[0], before.features[1], before.features[2])
        let script = EditScript([.replace(start: 40, end: 50, bases: ""), .replace(start: 10, end: 10, bases: "GG")])
        do {
            _ = try await repo.commitDNAOperation(.edit(script), recordID: id, expectedCurrentVersionID: before.versionID)
            Issue.record("An uninterpretable location must block the edit")
        } catch let error as BlockedFeaturesError {
            #expect(error.features.map(\.id) == [uncertain.id] && error.reasons == [.unresolvedLocation])
        }
        // Only blocked features may be removed with the edit.
        await #expect(throws: (any Error).self) {
            try await repo.commitDNAOperation(.edit(script), recordID: id, expectedCurrentVersionID: before.versionID,
                                              options: EditOptions(removedFeatureIDs: [uncertain.id, plain.id]))
        }
        #expect(try await repo.versionIDs(recordID: id).count == 2)
        let editID = try #require(try await repo.commitDNAOperation(.edit(script), recordID: id, expectedCurrentVersionID: before.versionID,
                                                                    options: EditOptions(removedFeatureIDs: [uncertain.id])))
        let edited = try await repo.version(id: editID)
        #expect(edited.content.features.map(\.id) == [plain.id] && edited.content.features[0].rawLocation == "47..50")
        #expect(edited.content.features[0].ordinal == 0 && edited.content.features[0].provenance.hasSuffix("; edited in SeqDeck"))
        guard case .dnaChange(let record)? = try await repo.versionOperation(versionID: editID) else { Issue.record("missing record"); return }
        #expect(record.removed == [RemovedFeature(id: uncertain.id, blocked: .unresolvedLocation), RemovedFeature(id: deleted.id, blocked: nil)])
        #expect(record.options == EditOptions(removedFeatureIDs: [uncertain.id]))
        try await repo.undoContent(recordID: id)
        let restored = try await repo.record(id: id)
        #expect(restored.features == before.features && restored.features[0].rawLocation == "(25.27)..40" && restored.bases == before.bases)
        try validateLibrary()
    }

    @Test func extendChoicesAreExplicitAndRecorded() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await annotated(repo, ">Extend\nAAAAAAAAAACCCCCCCCCC\n", ["1..10", "11..20"])
        let before = try await repo.record(id: id)
        let script = EditScript([.replace(start: 10, end: 10, bases: "GGG")])
        let plan = try DNAOperation.edit(script).plan(on: await content(repo, id))
        #expect(plan.insertionChoices == [InsertionChoice(step: 0, bond: 10, featureIDs: before.features.map(\.id))])
        // Default: an insertion at a boundary extends nothing (ADR 0002 decision 3).
        let plainID = try #require(try await repo.commitDNAOperation(.edit(script), recordID: id, expectedCurrentVersionID: before.versionID))
        #expect(try await repo.version(id: plainID).content.features.map(\.rawLocation) == ["1..10", "14..23"])
        try await repo.undoContent(recordID: id)
        let choice = FeatureExtension(step: 0, featureID: before.features[0].id)
        let extendedID = try #require(try await repo.commitDNAOperation(.edit(script), recordID: id, expectedCurrentVersionID: repo.record(id: id).versionID,
                                                                        options: EditOptions(extensions: [choice])))
        #expect(try await repo.version(id: extendedID).content.features.map(\.rawLocation) == ["1..13", "14..23"])
        guard case .dnaChange(let record)? = try await repo.versionOperation(versionID: extendedID) else { Issue.record("missing record"); return }
        #expect(record.options.extensions == [choice])
        // A choice that matches no offered insertion is not recorded.
        let stale = FeatureExtension(step: 3, featureID: before.features[1].id)
        try await repo.undoContent(recordID: id)
        let ignoredID = try #require(try await repo.commitDNAOperation(.edit(script), recordID: id, expectedCurrentVersionID: repo.record(id: id).versionID,
                                                                       options: EditOptions(extensions: [stale])))
        guard case .dnaChange(let ignored)? = try await repo.versionOperation(versionID: ignoredID) else { Issue.record("missing record"); return }
        #expect(ignored.options.extensions.isEmpty)
        try validateLibrary()
    }

    @Test func pasteCarriesContainedFeaturesWithNewIdentitiesAndReplays() async throws {
        let repo = try Repository(url: databaseURL)
        let sourceID = try await annotated(repo, ">Source\nAAAAACCCCCGGGGGTTTTT\n", ["6..10", "1..4", "12..18"])
        let source = try await repo.record(id: sourceID)
        let targetID = try await annotated(repo, ">Target\nACGTACGTAC\n", ["1..4"])
        let target = try await repo.record(id: targetID)
        let region = try #require(SequenceRegion(start: 3, count: 12, length: 20, circular: false))
        let pasteID = try #require(try await repo.commitPaste(recordID: targetID, expectedCurrentVersionID: target.versionID, sourceVersionID: source.versionID,
                                                              region: region, at: .insertion(bond: 5)))
        let pasted = try await repo.version(id: pasteID)
        #expect(pasted.kind == .paste && pasted.content.bases == "ACGTA" + "AACCCCCGGGGG" + "CGTAC")
        #expect(pasted.content.features.count == 2 && pasted.content.features[0] == target.features[0])
        let carried = pasted.content.features[1]
        #expect(carried.rawLocation == "8..12" && carried.id != source.features[0].id && UUID(uuidString: carried.id) != nil)
        #expect(carried.provenance == "Pasted in SeqDeck from record \(sourceID), version \(source.versionID), feature \(source.features[0].id)")
        guard case .dnaChange(let record)? = try await repo.versionOperation(versionID: pasteID), let paste = record.paste else { Issue.record("missing record"); return }
        #expect(paste.carried == [PasteRecord.CarriedID(feature: carried.id, source: source.features[0].id)])
        let sourceVersion = try await repo.version(id: source.versionID)
        #expect(paste.sourceVersionID == source.versionID && paste.sourceContentSHA256 == sourceVersion.contentSHA256)
        #expect(paste.insertionBond == 5 && paste.targetStart == nil && record.script == EditScript([.replace(start: 5, end: 5, bases: "AACCCCCGGGGG")]))
        #expect(try await repo.versionIDs(recordID: sourceID).count == 2)
        // The preview's identities can be committed; a mismatched list is refused.
        try await repo.undoContent(recordID: targetID)
        let head = try await repo.record(id: targetID).versionID
        let replaced = try #require(SequenceRegion(start: 2, count: 4, length: 10, circular: false))
        let targetContent = try await content(repo, targetID)
        let preview = try FeatureTransform.planPaste(from: PasteSource(recordID: sourceID, versionID: source.versionID, content: sourceVersion.content, region: region),
                                                     into: targetContent, at: .replacement(replaced),
                                                     options: PasteOptions(reverseComplement: true))
        await #expect(throws: (any Error).self) {
            try await repo.commitPaste(recordID: targetID, expectedCurrentVersionID: head, sourceVersionID: source.versionID, region: region,
                                       at: .replacement(replaced),
                                       options: PasteOptions(reverseComplement: true), featureIDs: [UUID().uuidString, UUID().uuidString])
        }
        let reverseID = try #require(try await repo.commitPaste(recordID: targetID, expectedCurrentVersionID: head, sourceVersionID: source.versionID, region: region,
                                                                at: .replacement(replaced),
                                                                options: PasteOptions(reverseComplement: true), featureIDs: preview.carried.map(\.feature.id)))
        let reverse = try await repo.version(id: reverseID)
        #expect(reverse.content == (try preview.apply()))
        #expect(reverse.content.bases == "AC" + "CCCCCGGGGGTT" + "GTAC" && reverse.content.features.last?.rawLocation.hasPrefix("complement(") == true)
        try validateLibrary()
        // A mismatched map, source region or target placement is refused even with consistent checksums.
        let json = try operationJSON(SQLite(path: databaseURL.path), reverseID)
        let carriedID = try #require(preview.carried.first).feature.id
        let damages = [json.replacingOccurrences(of: carriedID, with: UUID().uuidString),
                       json.replacingOccurrences(of: "\"sourceStart\":3", with: "\"sourceStart\":4"),
                       json.replacingOccurrences(of: "\"targetStart\":2", with: "\"targetStart\":1"),
                       json.replacingOccurrences(of: "\"reverseComplement\":true", with: "\"reverseComplement\":false"),
                       json.replacingOccurrences(of: paste.sourceContentSHA256, with: String(repeating: "0", count: 64))]
        for (index, damaged) in damages.enumerated() {
            #expect(damaged != json)
            let backup = try await repo.backup(to: directory.appendingPathComponent("paste-damage-\(index).sqlite"))
            let db = try SQLite(path: backup.path, mode: .snapshot)
            try setOperation(db, reverseID, damaged)
            #expect(throws: (any Error).self) { try RepositorySnapshots.validate(db) }
        }
        try await repo.undoContent(recordID: targetID)
        let targetOriginal = try await repo.version(id: target.versionID).content
        #expect(try await content(repo, targetID) == targetOriginal)
        try validateLibrary()
    }

    /// 132 bp with AAAA at 32..35 and GGGG at 68..71 (one-based), and no other run of three.
    static let acceptReference = "CTGAAGGTTATCGTACTAACCGGCATGTAACAAAAGCGGTACGCGGCTGTCTCGAACCAACAGTGGCGGGGACTGTGCTTGATAACGTCATGGCGGATTACCGTGGCTCTCGTAGCTATGGAAGCAATTCCT"

    /// The reference lacking one A of AAAA, with one more G in GGGG and `base` at zero-based 103 (a T).
    func acceptRead(_ base: Character) -> String {
        var bases = Array(Self.acceptReference)
        bases[103] = base; bases.insert("G", at: 69); bases.remove(at: 33)
        return String(bases)
    }

    /// Whole-sequence comparisons of `reads` against the record's current version.
    func acceptReview(_ repo: Repository, _ id: String, _ reads: [String]) async throws -> ChangeReview {
        let reference = ComparisonInput(record: try await repo.record(id: id))
        return try ChangeReview(comparisons: reads.enumerated().map {
            try ComparisonEngine.compare(reference: reference, query: ComparisonInput(name: "read \($0.offset + 1)", bases: $0.element), intent: .whole)
        })
    }

    @Test func acceptedChangesFromReadsCommitOneVersionReplayAndUndoExactly() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await annotated(repo, ">Reference\n\(Self.acceptReference)\n", ["32..35", "complement(68..71)", "90..110", "1..132"])
        let bytes = try await repo.originalSource(recordID: id).bytes
        let head = try await repo.record(id: id).versionID
        let original = try await content(repo, id)
        // Two reads agree on the indels but disagree at base 104 (T→C, T→A); a third is the first, reversed.
        let reads = [acceptRead("C"), acceptRead("A"), ComparisonEngine.reverseComplement(acceptRead("C"))]
        let review = try await acceptReview(repo, id, reads)
        #expect(review.reads.allSatisfy(\.isCounted) && review.reads[2].orientation == .reverse)
        #expect(review.proposals.map(\.edit) == [.replace(start: 31, end: 32, bases: ""), .replace(start: 67, end: 67, bases: "G"),
                                                 .replace(start: 103, end: 104, bases: "A"), .replace(start: 103, end: 104, bases: "C")])
        #expect(review.proposals.map(\.summary) == ["Deletion of 1 bp at 32 · 3 of 3 reads", "Insertion of G after 67 · 3 of 3 reads",
                                                    "T→A at 104 · 1 of 3 reads, 2 differ", "T→C at 104 · 2 of 3 reads, 1 differs"])
        #expect(review.conflicts.map(\.alternatives) == [[2, 3]] && review.unconflictedEligible == [0, 1])
        // Nothing in a conflict is staged without an explicit choice.
        #expect(throws: ChangeStagingError.unresolvedConflict(0)) { try review.stage(ChangeSelection(accepted: [0, 1, 3]), against: original) }
        var selection = ChangeSelection(accepted: Set(review.unconflictedEligible))
        selection.choose(3, in: 0)
        let staged = try review.stage(selection, against: original)
        // The deletion and insertion are applied inside the runs, off the features spanning exactly AAAA and GGGG.
        #expect(staged.script == EditScript([.replace(start: 103, end: 104, bases: "C"), .replace(start: 68, end: 68, bases: "G"),
                                             .replace(start: 32, end: 33, bases: "")]))
        #expect(staged.changes.map(\.isRepositioned) == [true, true, false] && staged.changes.map(\.step) == [2, 1, 0])
        let plan = try staged.plan(record: original)
        #expect(plan.insertionChoices.isEmpty && plan.blocked.isEmpty && plan.bases == reads[0])
        #expect(try plan.apply().features.map(\.rawLocation) == ["32..34", "complement(67..71)", "90..110", "1..132"])

        let acceptedID = try await repo.commitAcceptedChanges(staged, recordID: id, expectedCurrentVersionID: head)
        let accepted = try await repo.version(id: acceptedID)
        #expect(try accepted.kind == .acceptChanges && accepted.predecessorID == head && accepted.content == plan.apply())
        #expect(accepted.content.bases == reads[0] && accepted.content.name == original.name && accepted.content.metadata == original.metadata)
        #expect(try await repo.versionIDs(recordID: id).count == 3)
        #expect(try await repo.contentUndoState(recordID: id).undo == "Accept 3 Changes" && staged.actionName == "Accept 3 Changes")
        guard case .dnaChange(let record)? = try await repo.versionOperation(versionID: acceptedID), let evidence = record.accepted else {
            Issue.record("missing record"); return
        }
        // One canonical provenance model from staging to storage, bound to the predecessor.
        #expect(evidence == staged.provenance.accepted(on: head) && evidence.reference.versionID == head && record.script == staged.script)
        #expect(evidence.reference.id == id && evidence.reference.sha256 == Repository.digest(Data(Self.acceptReference.utf8)))
        #expect(evidence.changes.map(\.canonicalStart) == [31, 67, 103] && evidence.changes.map(\.start) == [32, 68, 103])
        #expect(evidence.changes.map(\.support) == [3, 3, 2] && evidence.changes[2].differing == 1 && evidence.changes[2].coverage == 3)
        #expect(evidence.changes[0].reads.map(\.orientation) == ["forward", "forward", "reverse"] && evidence.method == .current)
        let json = try operationJSON(SQLite(path: databaseURL.path), acceptedID)
        #expect(json.hasPrefix(#"{"accepted":{"#) && json.contains(#""format":1"#) && json.contains(#""kind":"accept_changes""#))
        try validateLibrary()

        // The automatic rerun: everything accepted is resolved; only the alternative not chosen remains.
        let rerun = try review.rerun(against: ComparisonInput(record: try await repo.record(id: id)))
        #expect(rerun.comparisons[0].differences.isEmpty && rerun.comparisons[2].differences.isEmpty)
        #expect(rerun.proposals.map(\.edit) == [.replace(start: 103, end: 104, bases: "A")])
        #expect(rerun.proposals.first?.summary == "C→A at 104 · 1 of 3 reads, 2 oppose")

        // Undo restores the original snapshot exactly; the import bytes never change.
        try await repo.undoContent(recordID: id)
        #expect(try await content(repo, id) == original)
        let restored = try await repo.record(id: id)
        #expect(restored.bases == Self.acceptReference && restored.features == original.features)
        let kinds = try await repo.versionIDs(recordID: id).asyncMap { try await repo.version(id: $0).kind }
        #expect(kinds == [.imported, .annotation, .acceptChanges, .undo])
        #expect(try await repo.originalSource(recordID: id).bytes == bytes)
        try await repo.redoContent(recordID: id)
        #expect(try await content(repo, id) == accepted.content)
        try validateLibrary()
        #expect(try await repo.integrityCheck() == "ok")
        await repo.closeForRelaunch()
        _ = try Repository(url: databaseURL)
    }

    @Test func acceptedChangesAreCheckedAtCommitAndInHistory() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await annotated(repo, ">Reference\n\(Self.acceptReference)\n", ["32..35", "(25.27)..40", "62", "1..132"])
        let head = try await repo.record(id: id).versionID
        let original = try await content(repo, id)
        let uncertain = original.features[1].id, single = original.features[2].id
        // One read: deletes an A of AAAA, and inserts A beside the single A at base 62 (one-based).
        var bases = Array(Self.acceptReference)
        bases.insert("A", at: 62); bases.remove(at: 33)
        let review = try await acceptReview(repo, id, [String(bases)])
        let selection = ChangeSelection(accepted: Set(review.unconflictedEligible))
        #expect(review.proposals.map(\.edit) == [.replace(start: 31, end: 32, bases: ""), .replace(start: 61, end: 61, bases: "A")])
        // Staged without the record, the deletion would trim the feature spanning AAAA: the commit refuses it.
        let unplaced = try review.stage(selection)
        await #expect(throws: ChangeStagingError.placementMismatch) {
            try await repo.commitAcceptedChanges(unplaced, recordID: id, expectedCurrentVersionID: head, options: EditOptions(removedFeatureIDs: [uncertain]))
        }
        let staged = try review.stage(selection, against: original)
        // The single-base feature only has edge placements for the inserted A: it keeps its Extend choice.
        let plan = try staged.plan(record: original)
        #expect(plan.insertionChoices == [InsertionChoice(step: 0, bond: 61, featureIDs: [single])])
        // The uninterpretable location blocks until removed, and only blocked features may be removed.
        do {
            _ = try await repo.commitAcceptedChanges(staged, recordID: id, expectedCurrentVersionID: head)
            Issue.record("An uninterpretable location must block accepted changes")
        } catch let error as BlockedFeaturesError {
            #expect(error.features.map(\.id) == [uncertain])
        }
        await #expect(throws: (any Error).self) {
            try await repo.commitAcceptedChanges(staged, recordID: id, expectedCurrentVersionID: head, options: EditOptions(removedFeatureIDs: [uncertain, single]))
        }
        // Forged evidence is refused before anything is written.
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let provenance = String(decoding: try encoder.encode(staged.provenance), as: UTF8.self)
        for (old, new) in [(#""support":1"#, #""support":2"#), (#""replacement":"A""#, #""replacement":"N""#), (#""orientation":"forward""#, #""orientation":"up""#)] {
            let forged = try JSONDecoder().decode(AcceptedChangesProvenance.self, from: Data(provenance.replacingOccurrences(of: old, with: new).utf8))
            #expect(forged != staged.provenance)
            await #expect(throws: (any Error).self) {
                try await repo.commitAcceptedChanges(StagedChangeSet(changes: staged.changes, script: staged.script, provenance: forged), recordID: id,
                                                     expectedCurrentVersionID: head, options: EditOptions(removedFeatureIDs: [uncertain]))
            }
        }
        #expect(try await repo.versionIDs(recordID: id).count == 2)
        let extend = FeatureExtension(step: 0, featureID: single)
        let acceptedID = try await repo.commitAcceptedChanges(staged, recordID: id, expectedCurrentVersionID: head,
                                                              options: EditOptions(extensions: [extend], removedFeatureIDs: [uncertain]))
        let accepted = try await repo.version(id: acceptedID)
        #expect(accepted.content.bases == String(bases) && accepted.content.features.map(\.rawLocation) == ["32..34", "61..62", "1..132"])
        guard case .dnaChange(let record)? = try await repo.versionOperation(versionID: acceptedID) else { Issue.record("missing record"); return }
        #expect(record.options == EditOptions(extensions: [extend], removedFeatureIDs: [uncertain]))
        #expect(record.removed == [RemovedFeature(id: uncertain, blocked: .unresolvedLocation)])
        // Stale baselines, and staged changes for other DNA, are refused.
        await #expect(throws: (any Error).self) { try await repo.commitAcceptedChanges(staged, recordID: id, expectedCurrentVersionID: head) }
        await #expect(throws: ChangeStagingError.referenceMismatch) {
            try await repo.commitAcceptedChanges(staged, recordID: id, expectedCurrentVersionID: acceptedID, options: EditOptions(removedFeatureIDs: [uncertain]))
        }
        #expect(try await repo.versionIDs(recordID: id).count == 3)
        try validateLibrary()

        // History validation refuses a record that no longer describes the change, each with a valid checksum.
        let json = try operationJSON(SQLite(path: databaseURL.path), acceptedID)
        func once(_ old: String, _ new: String) -> String {
            guard let range = json.range(of: old) else { Issue.record("\(old) not found"); return json }
            return json.replacingCharacters(in: range, with: new)
        }
        let damages = [json.replacingOccurrences(of: head, with: UUID().uuidString),
                       once(#""reference":{"id":"\#(id)""#, #""reference":{"id":"\#(UUID().uuidString)""#),
                       once(#""canonicalStart":31"#, #""canonicalStart":30"#),
                       once(#""canonicalReplacement":"A""#, #""canonicalReplacement":"C""#),
                       once(#""windowEnd":35"#, #""windowEnd":32"#),
                       once(#""coverage":1"#, #""coverage":2"#),
                       once(#""step":1"#, #""step":0"#),
                       once(#""sha256":""#, #""sha256":"0"#),
                       once(#""referenceBases":"A""#, #""referenceBases":"C""#),
                       once(#""kind":"deletion""#, #""kind":"replacement""#)]
        for (index, damaged) in damages.enumerated() {
            #expect(damaged != json, "damage \(index)")
            let backup = try await repo.backup(to: directory.appendingPathComponent("accept-damage-\(index).sqlite"))
            let db = try SQLite(path: backup.path, mode: .snapshot)
            try setOperation(db, acceptedID, damaged)
            #expect(throws: (any Error).self, "damage \(index)") { try RepositorySnapshots.validate(db) }
        }
        try await repo.undoContent(recordID: id)
        #expect(try await content(repo, id) == original)
        try validateLibrary()
    }

    @Test func acceptedChangesCannotBeCommittedToAnIdenticalButDifferentRecord() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Reference\n\(Self.acceptReference)\n")], folderID: nil)[0]
        let duplicate = try await repo.duplicateRecord(id: id, name: "Identical DNA", folderID: nil)
        let head = try await repo.record(id: duplicate).versionID
        var bases = Array(Self.acceptReference)
        bases[1] = bases[1] == "A" ? "C" : "A"
        let review = try await acceptReview(repo, id, [String(bases)])
        let reference = try await content(repo, id)
        let staged = try review.stage(ChangeSelection(accepted: Set(review.unconflictedEligible)), against: reference)
        #expect(!staged.changes.isEmpty)
        await #expect(throws: (any Error).self) {
            try await repo.commitAcceptedChanges(staged, recordID: duplicate, expectedCurrentVersionID: head)
        }
        #expect(try await repo.versionIDs(recordID: duplicate) == [head])
        #expect(try await repo.contentUndoState(recordID: duplicate).undo == nil)
    }

    @Test func failedDNAPublishRollsBackTheVersionProjectionAndUndo() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await annotated(repo, ">Atomic DNA\nACGTACGTACGTACGT\n", ["3..8"])
        let saved = try await repo.record(id: id)
        let versions = try await repo.versionIDs(recordID: id)
        let undo = try await repo.contentUndoState(recordID: id)
        try await repo.installVersionPublishFailure()
        await #expect(throws: (any Error).self) {
            try await repo.commitDNAOperation(.edit(EditScript([.replace(start: 0, end: 4, bases: "")])), recordID: id, expectedCurrentVersionID: saved.versionID)
        }
        await #expect(throws: (any Error).self) { try await repo.commitDNAOperation(.reverseComplement, recordID: id, expectedCurrentVersionID: saved.versionID) }
        let after = try await repo.record(id: id)
        #expect(after.bases == saved.bases && after.features == saved.features && after.versionID == saved.versionID && after.summary.length == 16)
        #expect(try await repo.versionIDs(recordID: id) == versions)
        #expect(try await repo.contentUndoState(recordID: id).undo == undo.undo)
        let db = try SQLite(path: databaseURL.path)
        #expect(try db.query("SELECT count(*) AS n FROM version_operations")[0].int("n") == 0)
        try await repo.removeVersionPublishFailure()
        let committed = try #require(try await repo.commitDNAOperation(.reverseComplement, recordID: id, expectedCurrentVersionID: saved.versionID))
        #expect(try await repo.record(id: id).versionID == committed)
        // Trashed records refuse DNA operations.
        try await repo.setTrashed(ids: [id], trashed: true)
        await #expect(throws: (any Error).self) { try await repo.commitDNAOperation(.reverseComplement, recordID: id, expectedCurrentVersionID: committed) }
        try validateLibrary()
        #expect(try await repo.integrityCheck() == "ok")
    }
}
