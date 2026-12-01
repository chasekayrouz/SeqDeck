import AppKit
import Testing
@testable import SeqDeckApp
@testable import SeqDeckCore

/// Copy with Features and Paste with Features… through the model, in temporary libraries and
/// private pasteboards. No windows, app launch, general pasteboard or daily preferences.
@MainActor struct PasteWithFeaturesTests {
    struct TimedOut: Error {}

    init() { _ = NSApplication.shared }

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TimedOut()
    }

    func pasteboard() -> NSPasteboard { NSPasteboard(name: NSPasteboard.Name("SeqDeckTests-" + UUID().uuidString)) }

    func genbank(_ name: String, _ dna: String, topology: String, features: [(String, String, String)]) -> String {
        let lines = features.map { key, location, label in
            "     " + key.padding(toLength: 16, withPad: " ", startingAt: 0) + location + "\n" + String(repeating: " ", count: 21) + "/label=\"\(label)\""
        }.joined(separator: "\n")
        return """
        LOCUS       \(name) \(dna.count) bp DNA \(topology) SYN 01-JAN-2026
        DEFINITION  \(name).
        FEATURES             Location/Qualifiers
        \(lines)
        ORIGIN
                1 \(dna.lowercased())
        //

        """
    }

    /// A model over a temporary library holding the given GenBank records, by name.
    func library(_ files: [(String, String)]) async throws -> (AppModel, [String: String], URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckPaste-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let model = AppModel(databaseURL: dir.appendingPathComponent("library/repository.sqlite"))
        await model.start()
        var urls = [URL]()
        for (name, text) in files {
            let url = dir.appendingPathComponent(name + ".gb")
            try Data(text.utf8).write(to: url); urls.append(url)
        }
        await model.importURLs(urls, destination: nil)
        #expect(model.error == nil)
        let records = try await #require(model.repository).records()
        return (model, Dictionary(uniqueKeysWithValues: records.map { ($0.name, $0.id) }), dir)
    }

    func select(_ model: AppModel, start: Int, count: Int) throws {
        let record = try #require(model.active)
        model.chooseSequence(SequenceSelection(region: try #require(SequenceRegion(start: start, count: count, length: record.summary.length,
                                                                                    circular: record.topology == .circular))))
    }

    func readyPreview(_ session: FeaturePasteSession) async throws -> FeaturePastePreview {
        try await eventually { !session.loading && !session.computing && (session.preview != nil || session.failure != nil) }
        #expect(session.failure == nil)
        return try #require(session.preview)
    }

    @Test func referenceRoundTripsAndOtherClipboardsArePlainText() throws {
        let board = pasteboard()
        defer { board.releaseGlobally() }
        #expect(FeatureClipboard.read(board) == .empty)
        let reference = FeatureCopyReference(recordID: UUID().uuidString, versionID: UUID().uuidString, recordName: "contig7",
                                             start: 8, count: 4, length: 10, circular: true, bases: "ACGT")
        try FeatureClipboard.write(reference, to: board)
        #expect(FeatureClipboard.read(board) == .reference(reference))
        #expect(board.string(forType: .string) == "ACGT", "other apps receive plain DNA")
        // A clipboard tool that rewrote only the text invalidates the reference.
        board.setString("TTTT", forType: .string)
        #expect(FeatureClipboard.read(board) == .text("TTTT"))
        // Unknown formats and malformed references fall back to the text.
        var newer = reference; newer.format = 2
        try FeatureClipboard.write(newer, to: board)
        #expect(FeatureClipboard.read(board) == .text("ACGT"))
        board.clearContents()
        board.declareTypes([.string, FeatureCopyReference.pasteboardType], owner: nil)
        board.setString("acgt", forType: .string); board.setData(Data("{".utf8), forType: FeatureCopyReference.pasteboardType)
        #expect(FeatureClipboard.read(board) == .text("acgt"))
    }

    /// The user's case: an excerpt of a contig replaces a plasmid insert, carrying the
    /// contained feature with a new ID, as one undoable `paste` version.
    @Test func excerptReplacesPlasmidInsertAndUndoes() async throws {
        let contigDNA = ImageExportRenderTests.randomDNA(60, seed: 3), plasmidDNA = ImageExportRenderTests.randomDNA(50, seed: 4)
        let (model, ids, dir) = try await library([
            ("contig7", genbank("contig7", contigDNA, topology: "linear", features: [("source", "1..60", "contig7"), ("misc_feature", "21..30", "inner"),
                                                                                    ("misc_feature", "15..25", "edge")])),
            ("pVec", genbank("pVec", plasmidDNA, topology: "circular", features: [("misc_feature", "11..20", "insert"), ("misc_feature", "5..30", "cassette"),
                                                                                ("misc_feature", "35..45", "tail")]))
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let repository = try #require(model.repository)
        let contig = try #require(ids["contig7"]), pVec = try #require(ids["pVec"])
        let board = pasteboard()
        defer { board.releaseGlobally() }

        await model.open(contig)
        try select(model, start: 19, count: 21) // 20..40
        let copiedVersion = try #require(model.active?.versionID)
        model.copyWithFeatures(to: board, explicit: true)
        let excerpt = String(Array(contigDNA)[19..<40])
        #expect(board.string(forType: .string) == excerpt)
        guard case .reference(let reference) = FeatureClipboard.read(board) else { Issue.record("no reference"); return }
        #expect(reference.recordID == contig && reference.versionID == copiedVersion && reference.start == 19 && reference.count == 21)

        await model.open(pVec)
        let original = try #require(model.active)
        model.chooseFeature(try #require(original.features.first { $0.displayLabel == "insert" }).id) // 11..20
        model.pasteWithFeatures(from: board, explicit: true)
        let session = try #require(model.featurePaste)
        #expect(session.choices.placement == .replaceSelection && session.selectionLabel == "insert")
        var preview = try await readyPreview(session)
        #expect(preview.target == .replacement(SequenceRegion(start: 10, count: 10, length: 50, circular: true)!))
        #expect(preview.carried.map(\.feature.rawLocation) == ["12..21"])
        #expect(preview.carried.allSatisfy { $0.feature.provenance.contains("from record \(contig), version \(copiedVersion)") })
        #expect(preview.notCarried.map(\.reason) == [.sourceFeature, .partlyOutside])
        #expect(preview.clippedCount == 1 && preview.sourceFeatureCount == 1)
        let byLabel = Dictionary(uniqueKeysWithValues: preview.edit.outcomes.map { ($0.before.displayLabel, $0) })
        #expect(byLabel["insert"]?.category == .removed)
        #expect(byLabel["cassette"]?.after?.rawLocation == "5..41")
        #expect(byLabel["tail"]?.after?.rawLocation == "46..56" && byLabel["tail"]?.category == .shiftedOnly)
        #expect(preview.edit.lengthAfter == 61 && preview.canCommit)

        // Opt-in clipped features replan; turning it off again restores the default.
        session.choices.options.includeClipped = true
        preview = try await readyPreview(session)
        #expect(preview.carried.map(\.feature.displayLabel) == ["inner", "edge"] && preview.carried[1].clipped)
        session.choices.options.includeClipped = false
        preview = try await readyPreview(session)
        #expect(preview.carried.count == 1)

        let carriedID = try #require(preview.carried.first?.feature.id)
        await model.commitFeaturePaste(session)
        #expect(model.featurePaste == nil && model.error == nil && session.commitError == nil)
        let pasted = try #require(model.active)
        let expected = String(Array(plasmidDNA)[0..<10]) + excerpt + String(Array(plasmidDNA)[20...])
        #expect(pasted.bases == expected)
        #expect(pasted.features.map(\.displayLabel) == ["cassette", "tail", "inner"])
        #expect(pasted.features.last?.id == carriedID, "the preview's new ID is the committed one")
        #expect(try await repository.version(id: pasted.versionID).kind == .paste)
        #expect(model.sequenceSelection?.region == SequenceRegion(start: 10, count: 21, length: 61, circular: true), "the pasted bases are selected")
        #expect(model.undoTarget(redo: false) == .annotation)
        #expect(model.undoMenuTitle(redo: false) == "Undo Paste with Features")

        await model.undoAnnotation()
        let undone = try #require(model.active)
        #expect(undone.bases == original.bases && undone.features == original.features)
        #expect(model.sequenceSelection == nil, "coordinates of the pasted DNA no longer apply")
        #expect(model.undoMenuTitle(redo: true) == "Redo Paste with Features")
    }

    /// A copy taken before its record changed pastes from the captured version and says so.
    @Test func pasteUsesTheCopiedVersionAfterTheSourceChanges() async throws {
        let (model, ids, dir) = try await library([
            ("donor", genbank("donor", ImageExportRenderTests.randomDNA(40, seed: 8), topology: "circular", features: [("misc_feature", "join(37..40,1..2)", "acrossOrigin")])),
            ("target", genbank("target", ImageExportRenderTests.randomDNA(30, seed: 9), topology: "linear", features: []))
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let repository = try #require(model.repository)
        let donor = try #require(ids["donor"]), target = try #require(ids["target"])
        let board = pasteboard()
        defer { board.releaseGlobally() }
        await model.open(donor)
        try select(model, start: 34, count: 8) // 35..2, across the origin
        let copied = try #require(model.active?.versionID)
        model.copyWithFeatures(to: board, explicit: true)
        await model.renameRecord(id: donor, name: "donor v2")
        #expect(try await repository.record(id: donor).versionID != copied)

        await model.open(target)
        model.pasteWithFeatures(from: board, explicit: true)
        let session = try #require(model.featurePaste)
        #expect(session.choices.placement == .insert && session.choices.bond == 30, "no selection appends")
        let preview = try await readyPreview(session)
        #expect(session.sourceNotice?.contains("has changed since you copied") == true)
        #expect(preview.carried.map(\.feature.rawLocation) == ["33..38"], "the origin junction merges in the pasted copy")
        await model.commitFeaturePaste(session)
        let version = try #require(model.active?.versionID)
        guard case .dnaChange(let record)? = try await repository.versionOperation(versionID: version) else { Issue.record("no DNA operation"); return }
        #expect(record.paste?.sourceVersionID == copied && record.paste?.sourceStart == 34 && record.paste?.sourceCount == 8)
    }

    /// Clipboard text without a reference pastes plain bases through the Edit DNA commit;
    /// a feature that cannot follow blocks Paste until it is removed.
    @Test func plainTextPastesBasesAndBlockedFeaturesMustBeRemoved() async throws {
        let dna = ImageExportRenderTests.randomDNA(30, seed: 12)
        let (model, ids, dir) = try await library([
            ("plain", genbank("plain", dna, topology: "linear", features: [("misc_feature", "one-of(2,4)..9", "uncertain"), ("misc_feature", "12..20", "kept")]))
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let repository = try #require(model.repository)
        let board = pasteboard()
        defer { board.releaseGlobally() }
        board.clearContents(); board.setString("gg gg\n10 cc", forType: .string)
        await model.open(try #require(ids["plain"]))
        let original = try #require(model.active)
        try select(model, start: 0, count: 1)
        model.pasteWithFeatures(from: board, explicit: true)
        let session = try #require(model.featurePaste)
        #expect(session.isPlainText && session.choices.placement == .insert && session.choices.bond == 0)
        var preview = try await readyPreview(session)
        #expect(session.sourceDetail.contains("6 bp without features"))
        #expect(preview.blocked.map(\.before.displayLabel) == ["uncertain"])
        #expect(!preview.canCommit && session.committablePreview == nil)
        let blocked = try #require(preview.blocked.first?.id)
        session.choices.removals.insert(blocked)
        preview = try await readyPreview(session)
        #expect(preview.canCommit && preview.applied.removedFeatureIDs == [blocked])
        // A typed position applies only once it is valid; Paste waits for its plan.
        session.choices.placement = .insert
        session.bondText = "31"
        #expect(session.parsedBond == nil && session.committablePreview == nil)
        session.setBond(0)
        preview = try await readyPreview(session)
        await model.commitFeaturePaste(session)
        let pasted = try #require(model.active)
        #expect(pasted.bases == "GGGGCC" + dna)
        #expect(pasted.features.map(\.displayLabel) == ["kept"] && pasted.features[0].rawLocation == "18..26")
        #expect(try await repository.version(id: pasted.versionID).kind == .dnaEdit)
        #expect(model.undoMenuTitle(redo: false) == "Undo Edit DNA")
        await model.undoAnnotation()
        #expect(model.active?.features == original.features && model.active?.bases == original.bases)
    }

    @Test func blockersExplainUnavailableCopyAndPaste() async throws {
        let (model, ids, dir) = try await library([("one", genbank("one", ImageExportRenderTests.randomDNA(20, seed: 5), topology: "linear", features: []))])
        defer { try? FileManager.default.removeItem(at: dir) }
        let board = pasteboard()
        defer { board.releaseGlobally() }
        for tab in model.tabs { model.close(tab.id) } // import opens the record
        #expect(model.featurePasteBlocker == "Open the sequence to paste into.")
        await model.open(try #require(ids["one"]))
        #expect(model.featureCopyBlocker == "Select bases or a feature first.")
        model.chooseSequence(try #require(SequenceSelection(positions: [1, 2, 5, 6], reverse: false, length: 20, circular: false, source: .manual)))
        #expect(model.featureCopyBlocker == "The selection has several pieces. Select one continuous region.")
        model.copyWithFeatures(to: board, explicit: true)
        #expect(FeatureClipboard.read(board) == .empty && model.message.contains("several pieces"))
        #expect(model.featurePasteBlocker == nil)
        model.pasteWithFeatures(from: board, explicit: true)
        #expect(model.featurePaste == nil && model.message.contains("holds no DNA"))
        board.clearContents(); board.setString(" \n ", forType: .string)
        #expect(FeatureClipboard.read(board) == .empty)
        board.clearContents(); board.setString("Hello", forType: .string)
        model.pasteWithFeatures(from: board, explicit: true)
        #expect(model.featurePaste == nil && model.message.hasPrefix("Not DNA"), "short non-DNA text is explained without a sheet")
        model.comparisonVisible = true
        #expect(model.featurePasteBlocker?.contains("comparison") == true && model.featureCopyBlocker?.contains("comparison") == true)
        model.comparisonVisible = false
        await model.changeTrash(ids: [try #require(ids["one"])], restore: false)
        await model.open(try #require(ids["one"]))
        #expect(model.active == nil || model.featurePasteBlocker?.contains("Trash") == true)
    }
}
