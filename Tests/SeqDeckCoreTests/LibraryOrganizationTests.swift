import Foundation
import Testing
@testable import SeqDeckCore

struct BulkRenameTests {
    let records: [(id: String, name: String)] = [("a", "pUC19 copy"), ("b", "PUC19-kan"), ("c", "lambda")]

    @Test func findReplaceHonoursCaseAndLeavesOthersUnchanged() {
        let insensitive = BulkRename.preview(records, mode: .replace(find: "puc19", with: "pLib", caseSensitive: false))
        #expect(insensitive.map(\.new) == ["pLib copy", "pLib-kan", "lambda"])
        #expect(insensitive.map(\.changed) == [true, true, false])
        let sensitive = BulkRename.preview(records, mode: .replace(find: "pUC19", with: "pLib", caseSensitive: true))
        #expect(sensitive.map(\.new) == ["pLib copy", "PUC19-kan", "lambda"])
        // An empty search changes nothing.
        #expect(BulkRename.preview(records, mode: .replace(find: "", with: "x", caseSensitive: false)).allSatisfy { !$0.changed })
    }

    @Test func prefixSuffixAndSequentialNumbering() {
        #expect(BulkRename.preview(records, mode: .affix(prefix: "2026 ", suffix: " (old)")).map(\.new) == ["2026 pUC19 copy (old)", "2026 PUC19-kan (old)", "2026 lambda (old)"])
        #expect(BulkRename.preview(records, mode: .number(base: "pLib-", start: 9, digits: 3)).map(\.new) == ["pLib-009", "pLib-010", "pLib-011"])
        #expect(BulkRename.preview(records, mode: .number(base: "R", start: 998, digits: 2)).map(\.new) == ["R998", "R999", "R1000"])
        #expect(BulkRename.preview(records, mode: .number(base: "N", start: -1, digits: 2)).map(\.new) == ["N-01", "N00", "N01"])
        // Padding is capped.
        #expect(BulkRename.preview([("x", "x")], mode: .number(base: "", start: 1, digits: 50))[0].new == "00000001")
    }

    @Test func namesAreTrimmedAndInvalidNamesFlagged() {
        let trimmed = BulkRename.preview([("a", "core")], mode: .affix(prefix: "  ", suffix: "\n"))
        #expect(trimmed[0].new == "core" && !trimmed[0].changed && trimmed[0].problem == nil)
        let empty = BulkRename.preview([("a", "abc")], mode: .replace(find: "abc", with: " ", caseSensitive: true))
        #expect(empty[0].new == "" && empty[0].changed && empty[0].problem == "Empty name")
        let control = BulkRename.preview([("a", "abc")], mode: .affix(prefix: "", suffix: "\u{7}x"))
        #expect(control[0].problem == "Contains a control character")
        #expect(BulkRename.problem("Duplicate name") == nil)
    }

    @Test func placementsCoverOnlyChangedRowsAndRefuseStaleOrInvalidNames() throws {
        let rows = BulkRename.preview(records, mode: .replace(find: "puc19", with: "pLib", caseSensitive: false))
        let current = [RecordPlacement(id: "a", name: "pUC19 copy", folderID: "f", trashed: false),
                       RecordPlacement(id: "b", name: "PUC19-kan", folderID: nil, trashed: true)]
        let (before, after) = try BulkRename.placements(for: rows, current: current)
        #expect(before == current)
        #expect(after.map(\.name) == ["pLib copy", "pLib-kan"] && after.map(\.folderID) == ["f", nil] && after.map(\.trashed) == [false, true])
        // A name edited after the preview is never overwritten.
        var stale = current; stale[1].name = "edited"
        #expect(throws: (any Error).self) { try BulkRename.placements(for: rows, current: stale) }
        #expect(throws: (any Error).self) { try BulkRename.placements(for: rows, current: [current[0]]) }
        let invalid = BulkRename.preview([("a", "pUC19 copy")], mode: .replace(find: "pUC19 copy", with: "", caseSensitive: true))
        #expect(throws: (any Error).self) { try BulkRename.placements(for: invalid, current: [current[0]]) }
    }

    @Test func bulkRenameIsOneAtomicUndoableChange() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckBulkRename-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fasta = dir.appendingPathComponent("a.fasta")
        try Data(">same\nACGTACGTAC\n>same\nGGGGCCCCAA\n>other\nTTTTAAAACC\n".utf8).write(to: fasta)
        let r = try Repository(url: dir.appendingPathComponent("library.sqlite"))
        let ids = try await r.importSequences(urls: [fasta], folderID: nil)
        let names = try await r.recordPlacements(ids: ids).map { (id: $0.id, name: $0.name) }
        let rows = BulkRename.preview(names, mode: .number(base: "clone ", start: 1, digits: 2))
        let (before, after) = try BulkRename.placements(for: rows, current: try await r.recordPlacements(ids: ids))
        try await r.applyPlacements(after, expecting: before)
        #expect(try await r.recordPlacements(ids: ids).map(\.name) == ["clone 01", "clone 02", "clone 03"])
        #expect(try await r.record(id: ids[1]).bases == "GGGGCCCCAA")
        // Undo restores the duplicate names; a second Undo is refused and changes nothing.
        try await r.applyPlacements(before, expecting: after)
        #expect(try await r.recordPlacements(ids: ids).map(\.name) == ["same", "same", "other"])
        await #expect(throws: (any Error).self) { try await r.applyPlacements(before, expecting: after) }
        #expect(try await r.recordPlacements(ids: ids) == before)
    }
}

struct LibraryFilterTests {
    @Test func filtersMapOntoTheQuery() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        var query = LibraryQuery(folderID: "f", text: "x")
        #expect(!LibraryFilters().isActive)
        LibraryFilters().apply(to: &query, now: now, calendar: calendar)
        #expect(query == LibraryQuery(folderID: "f", text: "x"))
        let filters = LibraryFilters(topology: .circular, minimumLength: 1_000, maximumLength: 5_000, featureType: "CDS", modified: .today)
        filters.apply(to: &query, now: now, calendar: calendar)
        #expect(query.topology == .circular && query.minimumLength == 1_000 && query.maximumLength == 5_000 && query.featureType == "CDS")
        #expect(query.modifiedSince == calendar.startOfDay(for: now) && query.folderID == "f" && query.text == "x")
        LibraryFilters(modified: .week).apply(to: &query, now: now, calendar: calendar)
        #expect(query.modifiedSince == now.addingTimeInterval(-7 * 86_400) && query.topology == nil && query.featureType == nil)
        #expect(filters.isActive && filters.summary.count == 4 && !filters.lengthConflict)
        #expect(LibraryFilters(minimumLength: 10, maximumLength: 5).lengthConflict)
        #expect(LibraryFilters(topology: .unknown).summary == ["Unknown topology"])
    }

    @Test func favoritesLocationSurvivesWorkspaceRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckFavorites-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Repository(url: dir.appendingPathComponent("library.sqlite"))
        #expect(try await r.recoverWorkspace(WorkspaceState(location: "favorites")).state.location == "favorites")
        #expect(try await r.recoverWorkspace(WorkspaceState(location: "missing-folder")).state.location == "all")
        // Favorites list through `ids`; stale IDs are ignored.
        let fasta = dir.appendingPathComponent("a.fasta")
        try Data(">one\nACGT\n>two\nGGCC\n".utf8).write(to: fasta)
        let ids = try await r.importSequences(urls: [fasta], folderID: nil)
        #expect(try await r.records(matching: LibraryQuery(ids: [ids[1], UUID().uuidString])).map(\.id) == [ids[1]])
    }
}

struct LibraryUndoJournalTests {
    func change(_ name: String) -> LibraryChange {
        LibraryChange(name: name, before: [RecordPlacement(id: name, name: "old", folderID: nil, trashed: false)],
                      after: [RecordPlacement(id: name, name: "new", folderID: nil, trashed: false)])
    }

    @Test func undoFollowsTheMostRecentActionAcrossHistories() {
        var journal = LibraryUndoJournal()
        #expect(journal.target(redo: false, activeRecordID: "r", annotationAvailable: false) == nil)
        journal.noteAnnotation(recordID: "r", .new)   // A0
        journal.record(change("L"))                     // L
        journal.noteAnnotation(recordID: "r", .new)   // A1
        #expect(journal.target(redo: false, activeRecordID: "r", annotationAvailable: true) == .annotation)
        journal.noteAnnotation(recordID: "r", .undo)  // undo A1
        // A0 is older than L, so L is next even though annotation Undo remains.
        #expect(journal.target(redo: false, activeRecordID: "r", annotationAvailable: true) == .library(change("L")))
        journal.complete(change("L"), redo: false)
        #expect(journal.target(redo: false, activeRecordID: "r", annotationAvailable: true) == .annotation)
        // Another record's annotations never compete.
        #expect(journal.target(redo: false, activeRecordID: "other", annotationAvailable: true) == .annotation)
        #expect(journal.target(redo: false, activeRecordID: "other", annotationAvailable: false) == nil)
        // Redo replays the most recently undone first: L, then A1.
        #expect(journal.target(redo: true, activeRecordID: "r", annotationAvailable: true) == .library(change("L")))
        journal.complete(change("L"), redo: true)
        #expect(journal.target(redo: true, activeRecordID: "r", annotationAvailable: true) == .annotation)
        journal.noteAnnotation(recordID: "r", .redo)
        #expect(journal.target(redo: false, activeRecordID: "r", annotationAvailable: true) == .annotation)
        #expect(journal.undoEntries.map(\.change.name) == ["L"] && journal.redoEntries.isEmpty)
    }

    @Test func newActionsEndRedo() {
        var journal = LibraryUndoJournal()
        journal.record(change("L1"))
        journal.complete(change("L1"), redo: false)
        journal.noteAnnotation(recordID: "r", .new)
        #expect(journal.redoEntries.isEmpty, "A new annotation action ends library Redo")
        journal.noteAnnotation(recordID: "r", .undo)
        #expect(journal.target(redo: true, activeRecordID: "r", annotationAvailable: true) == .annotation)
        journal.record(change("L2"))
        #expect(journal.target(redo: true, activeRecordID: "r", annotationAvailable: true) == nil, "A new library action hides older annotation Redo")
        // An annotation entry this session did not stamp is older than any library change.
        #expect(journal.target(redo: false, activeRecordID: "unstamped", annotationAvailable: true) == .library(change("L2")))
        #expect(journal.target(redo: true, activeRecordID: "unstamped", annotationAvailable: true) == .annotation)
    }

    @Test func refusalsDropOnlyTheirEntryAndTheJournalIsBounded() {
        var journal = LibraryUndoJournal()
        journal.record(change("A")); journal.record(change("B"))
        journal.drop(change("A"), redo: false)
        #expect(journal.undoEntries.map(\.change.name) == ["A", "B"], "Only the top entry can be dropped")
        journal.drop(change("B"), redo: false)
        #expect(journal.undoEntries.map(\.change.name) == ["A"])
        journal.complete(change("B"), redo: false)
        #expect(journal.redoEntries.isEmpty, "A stale completion changes nothing")
        for index in 0..<(LibraryUndoJournal.limit + 5) { journal.record(change("\(index)")) }
        #expect(journal.undoEntries.count == LibraryUndoJournal.limit && journal.undoEntries.first?.change.name == "5")
        journal.removeAll()
        #expect(journal == LibraryUndoJournal())
    }

    @Test func changeTitles() {
        #expect(LibraryChange.renameTitle(1) == "Rename" && LibraryChange.renameTitle(5) == "Rename 5 Sequences")
        #expect(LibraryChange.moveTitle(2) == "Move 2 Sequences" && LibraryChange.moveTitle(1) == "Move Sequence")
    }
}
