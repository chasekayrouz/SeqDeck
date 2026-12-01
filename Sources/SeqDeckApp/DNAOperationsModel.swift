import AppKit
import SeqDeckCore

/// Context-menu entries for DNA operations.
enum DNAOperationAction { case editDNA, setOrigin(Int), reverseComplement, setTopology }

/// Edit DNA, Set Origin, Reverse Complement, Set Topology, and the
/// post-commit hook every content operation shares so ⌘Z reaches it by recency.
extension AppModel {
    func performDNAOperation(_ action: DNAOperationAction) {
        switch action {
        case .editDNA: if activeDNADraft == nil { beginDNAEditing() }
        case .setOrigin(let base): promptSetOrigin(at: base)
        case .reverseComplement: reviewReverseComplement()
        case .setTopology: promptSetTopology()
        }
    }

    /// The draft of the active record, when Edit DNA is on.
    var activeDNADraft: DNADraftSession? { dnaDraft.flatMap { $0.recordID == activeID ? $0 : nil } }

    // MARK: Availability

    /// Why no DNA operation can run on the active record now, or nil.
    var dnaOperationBlocker: String? {
        guard let record = active else { return "Open a sequence first." }
        if repository == nil { return "The repository is unavailable." }
        if record.summary.deletedAt != nil { return "Records in Trash are read-only." }
        if activeIsScratch { return "A scratch tab is not saved. Save it to the Scratchpad or the library before changing its DNA." }
        if comparisonVisible { return "Close the comparison first." }
        if annotationEditor != nil { return "Finish the annotation editor first." }
        if importPresentationBlocked || importReview != nil { return "Finish the open sheet first." }
        if busy || quitBackupRunning || sheetsLocked { return "SeqDeck is busy." }
        return nil
    }
    var dnaEditingBlocker: String? {
        if activeDNADraft != nil { return nil }
        if let draft = dnaDraft { return "Finish editing DNA in ‘\(draft.recordName)’ first." }
        return dnaOperationBlocker
    }
    /// Set Origin, Reverse Complement and Set Topology act on the saved record.
    var wholeRecordOperationBlocker: String? {
        dnaOperationBlocker ?? (dnaDraft != nil ? "Save or discard the DNA draft first." : nil)
    }
    var setOriginBlocker: String? {
        wholeRecordOperationBlocker ?? (active?.topology == .circular ? nil : "Set Origin needs a circular sequence. Use Set Topology… to declare it circular first.")
    }

    // MARK: Edit DNA mode

    func toggleDNAEditing() {
        if dnaDraft != nil { confirmDNADraftExit(.leave) } else { beginDNAEditing() }
    }

    func beginDNAEditing() {
        guard dnaDraft == nil, let record = active, let repository, dnaEditingBlocker == nil, canMutate else {
            NSSound.beep(); message = dnaEditingBlocker.map { "Edit DNA is unavailable: \($0)" } ?? "Edit DNA is unavailable while SeqDeck is busy."; return
        }
        if let owner = library.workspaces.first(where: { $0 !== self && $0.dnaDraft?.recordID == record.id }) {
            owner.nativeWindow?.makeKeyAndOrderFront(nil)
            message = "This sequence already has a DNA draft in another window."
            return
        }
        pinActiveTab()
        boundaryEditing = false; digestWorkspace = false
        if motifState.visible { dismissMotifSearch() }
        // A single clicked base puts the caret before it; a longer contiguous selection stays selected.
        var range: Range<Int>?
        if let selection = sequenceSelection, selection.ranges.count == 1, let only = selection.ranges.first {
            range = only.count == 1 ? only.lowerBound..<only.lowerBound : only
        }
        let draft = DNADraftSession(record: record, selection: range)
        dnaDraft = draft
        sequenceFocusRequest += 1
        message = "Edit DNA · click between bases and type · ⌘Z undoes draft steps · nothing is saved until Review & Save"
        NotificationCenter.default.post(name: .dnaDraftUndoChanged, object: draft)
        Task {
            do {
                let version = try await repository.version(id: record.versionID)
                guard dnaDraft === draft else { return }
                draft.loaded(version.content, versionID: version.id)
            } catch {
                guard dnaDraft === draft else { return }
                endDNAEditing(); self.error = "Edit DNA could not start: \(error.localizedDescription)"
            }
        }
    }

    /// Leaves Edit DNA without saving.
    func endDNAEditing() {
        guard let draft = dnaDraft else { return }
        draft.cancelPlanning(); draft.onChange = nil
        dnaDraft = nil
        if dnaReview?.fromDraft == true { dnaReview = nil }
        NotificationCenter.default.post(name: .dnaDraftUndoChanged, object: nil)
        sequenceFocusRequest += 1
    }

    func discardDNADraftAfterConfirming() {
        guard let draft = dnaDraft, !draft.isReviewing, !draft.prompting else { return }
        guard draft.hasChanges else { endDNAEditing(); return }
        draft.prompting = true
        let alert = NSAlert()
        alert.messageText = "Discard your DNA edits to ‘\(draft.recordName)’?"
        alert.informativeText = "\(Self.changes(draft.changeCount)) will be thrown away. The saved record is not changed."
        alert.addButton(withTitle: "Discard"); alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        present(alert) { [weak self] response in
            draft.prompting = false
            guard response == .alertFirstButtonReturn, let self, self.dnaDraft === draft else { return }
            self.endDNAEditing(); self.message = "DNA draft discarded"
        }
    }

    /// Leaving Edit DNA, switching records or closing the tab with unsaved changes asks
    /// Review & Save / Discard / Cancel. Saving runs the exit after the commit.
    func confirmDNADraftExit(_ exit: DNADraftSession.Exit) {
        guard let draft = dnaDraft else { performDraftExit(exit); return }
        guard draft.hasChanges else { endDNAEditing(); performDraftExit(exit); message = "Left Edit DNA"; return }
        guard !draft.prompting, !draft.isReviewing, dnaReview == nil else { return }
        draft.prompting = true
        let alert = NSAlert()
        alert.messageText = "Save your DNA edits to ‘\(draft.recordName)’?"
        alert.informativeText = "\(Self.changes(draft.changeCount)) · \(draft.buffer.original.count.formatted()) → \(draft.lengthAfter.formatted()) bp. "
            + "Saving shows what happens to every feature before anything is stored."
        alert.addButton(withTitle: "Review & Save…"); alert.addButton(withTitle: "Discard"); alert.addButton(withTitle: "Cancel")
        alert.buttons[1].hasDestructiveAction = true
        present(alert) { [weak self] response in
            draft.prompting = false
            guard let self, self.dnaDraft === draft else { return }
            switch response {
            case .alertFirstButtonReturn:
                draft.pendingExit = exit
                DispatchQueue.main.async { [weak self, weak draft = draft] in
                    guard let self, let draft, self.dnaDraft === draft else { return }
                    self.reviewDNADraft()
                }
            case .alertSecondButtonReturn: self.endDNAEditing(); self.performDraftExit(exit); self.message = "DNA draft discarded"
            default: break
            }
        }
    }

    private func performDraftExit(_ exit: DNADraftSession.Exit) {
        switch exit {
        case .leave: break
        case .switchTo(let id): if tabs.contains(where: { $0.id == id }) { activeID = id }
        case .closeTabs(let ids): requestCloseTabs(ids)
        }
    }

    private func present(_ alert: NSAlert, _ handler: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = nativeWindow ?? NSApp.keyWindow, window.attachedSheet == nil, !(window is NSPanel) { alert.beginSheetModal(for: window, completionHandler: handler) }
        else { handler(alert.runModal()) }
    }
    static func changes(_ count: Int) -> String { "\(count) unsaved change\(count == 1 ? "" : "s")" }

    /// Called from `activeID`'s observer: switching away from a record whose draft has changes is
    /// reverted and asks first. A draft without changes simply ends. True when reverted.
    func holdDNADraftSwitch(from old: String?) -> Bool {
        guard let draft = dnaDraft, draft.recordID == old, activeID != old else { return false }
        guard draft.hasChanges, tabs.contains(where: { $0.id == old }) else { discardDNADraft(for: draft.recordID); return false }
        let target = activeID
        activeID = old
        DispatchQueue.main.async { [weak self] in self?.confirmDNADraftExit(target.map { .switchTo($0) } ?? .leave) }
        return true
    }

    /// The tab bar, ⌘W and Close Tab: a draft with changes asks first.
    func requestClose(_ id: String) {
        requestCloseTabs([id])
    }

    func requestCloseTabs(_ ids: [String]) {
        guard !busy else { return }
        let open = ids.filter { id in tabs.contains { $0.id == id } }
        if let draft = dnaDraft, open.contains(draft.recordID), draft.hasChanges {
            confirmDNADraftExit(.closeTabs(open))
        } else if let id = open.first(where: { recordNotesDrafts[$0]?.dirty == true }),
                  let notes = recordNotesDrafts[id] {
            guard !notes.saving else { message = "Wait for the notes to finish saving before closing the tab."; return }
            let alert = NSAlert()
            alert.messageText = "Close this tab with unsaved notes?"
            alert.informativeText = "You can keep editing the notes in the inspector."
            alert.addButton(withTitle: "Keep Editing")
            alert.addButton(withTitle: "Discard Notes")
            alert.buttons[1].hasDestructiveAction = true
            present(alert) { [weak self, weak notes] response in
                guard let self, let notes, !notes.saving, let record = self.tabs.first(where: { $0.id == id }) else { return }
                if response == .alertSecondButtonReturn {
                    notes.revert(to: record)
                    self.recordNotesDrafts[id] = nil
                    DispatchQueue.main.async { [weak self] in self?.requestCloseTabs(open) }
                } else {
                    self.activeID = id
                    self.inspectorVisible = true
                }
            }
        } else {
            closeTabsAskingAboutScratch(open)
        }
    }
    /// Per-tab cleanup: closing a record's tab ends its draft. User closes ask first
    /// (`requestClose`); any other close (for example an Undo that returns the record to Trash)
    /// says that unsaved edits were discarded.
    func discardDNADraft(for id: String) {
        guard let draft = dnaDraft, draft.recordID == id else { return }
        if draft.hasChanges { error = "The unsaved DNA edits to ‘\(draft.recordName)’ were discarded because its tab closed. The saved record is unchanged." }
        endDNAEditing()
    }

    /// Trash would strand a draft that can no longer be saved, so it is refused instead.
    func dnaDraftBlocksTrash(_ ids: [String]) -> Bool {
        guard let draft = dnaDraft, draft.hasChanges, ids.contains(draft.recordID) else { return false }
        error = "‘\(draft.recordName)’ has unsaved DNA edits. Save or discard them (Workspace ▸ Edit DNA) before moving it to Trash."
        return true
    }

    /// Review & Save: checks the baseline, then plans the draft off the main thread in the review sheet.
    func reviewDNADraft() {
        guard let draft = dnaDraft, let repository else { return }
        guard draft.hasChanges else { message = "There are no DNA changes to save."; return }
        guard !draft.isReviewing else { return }
        guard canMutate, dnaReview == nil, !importPresentationBlocked else {
            draft.pendingExit = nil
            message = "Finish the open task, then review your DNA edits."
            return
        }
        draft.isReviewing = true
        Task {
            do {
                let current = try await repository.record(id: draft.recordID)
                guard current.summary.deletedAt == nil else {
                    throw SeqDeckError.message("‘\(draft.recordName)’ is in Trash, so its DNA cannot be saved. Nothing was saved; your draft is kept.")
                }
                var content = draft.baselineContent
                if current.versionID != draft.baselineVersionID || content == nil {
                    // Only a change that leaves DNA, topology and annotations identical (a rename,
                    // notes) lets the draft continue: its script and review are then unaffected.
                    guard current.sha256 == draft.baselineSHA256, current.topology == draft.topology, current.features == draft.baselineFeatures else {
                        throw SeqDeckError.message("‘\(draft.recordName)’ changed since you started editing its DNA: its DNA, topology or annotations were saved elsewhere. "
                            + "Nothing was saved. Your draft is kept so you can copy from it; discard it to edit the current version.")
                    }
                    let version = try await repository.version(id: current.versionID)
                    guard dnaDraft === draft else { return }
                    draft.rebase(to: version.content, versionID: version.id); content = version.content
                }
                guard dnaDraft === draft else { return }
                guard let content, canMutate, !importPresentationBlocked, dnaReview == nil else {
                    throw SeqDeckError.message("Finish the open task, then review your DNA edits.")
                }
                dnaReview = DNAReviewSession(operation: .edit(draft.buffer.script), recordID: draft.recordID, recordName: draft.recordName,
                                             versionID: draft.baselineVersionID, content: content, fromDraft: true)
            } catch {
                guard dnaDraft === draft else { return }
                draft.isReviewing = false
                draft.pendingExit = nil
                self.error = error.localizedDescription
            }
        }
    }

    // MARK: Set Origin, Reverse Complement, Set Topology

    /// Set Origin… for the active circular record; the base defaults to the selection's start.
    func promptSetOrigin(at base: Int? = nil) {
        guard setOriginBlocker == nil, let record = active else { NSSound.beep(); message = setOriginBlocker.map { "Set Origin is unavailable: \($0)" } ?? ""; return }
        let start = base ?? sequenceSelection?.region?.start ?? sequenceSelection?.ranges.first?.lowerBound ?? 0
        openReview(.setOrigin(min(max(0, start), record.summary.length - 1)))
    }
    func reviewReverseComplement() {
        guard wholeRecordOperationBlocker == nil else { NSSound.beep(); message = wholeRecordOperationBlocker.map { "Reverse Complement is unavailable: \($0)" } ?? ""; return }
        openReview(.reverseComplement)
    }
    private func openReview(_ operation: DNAReviewSession.Operation) {
        guard let record = active, let repository, dnaReview == nil else { return }
        pinActiveTab()
        Task {
            do {
                let version = try await repository.version(id: record.versionID)
                guard active?.versionID == record.versionID, wholeRecordOperationBlocker == nil, dnaReview == nil else { return }
                dnaReview = DNAReviewSession(operation: operation, recordID: record.id, recordName: record.summary.name, versionID: version.id, content: version.content)
            } catch { self.error = error.localizedDescription }
        }
    }

    func promptSetTopology() {
        guard wholeRecordOperationBlocker == nil, let record = active, let repository, topologyChange == nil else {
            NSSound.beep(); message = wholeRecordOperationBlocker.map { "Set Topology is unavailable: \($0)" } ?? ""; return
        }
        pinActiveTab()
        Task {
            do {
                let version = try await repository.version(id: record.versionID)
                guard active?.versionID == record.versionID, wholeRecordOperationBlocker == nil, topologyChange == nil else { return }
                topologyChange = TopologyChangeSession(recordID: record.id, recordName: record.summary.name, versionID: version.id, content: version.content)
            } catch { self.error = error.localizedDescription }
        }
    }

    // MARK: Commit

    func commitDNAReview(_ session: DNAReviewSession) async {
        guard dnaReview === session, let plan = session.plan, session.canCommit, canMutate, let repository else { NSSound.beep(); return }
        let operation = session.operation
        session.committing = true; session.error = nil
        busy = true
        do {
            _ = try await repository.commitDNAOperation(operation.core, recordID: session.recordID,
                                                        expectedCurrentVersionID: session.versionID, options: plan.options)
        } catch {
            busy = false
            session.committing = false
            session.error = error.localizedDescription + (session.fromDraft ? " Your draft is kept." : "")
            return
        }
        // Draft coordinates are the new coordinates; other operations map a region exactly.
        var selecting: SequenceSelection?
        var exit: DNADraftSession.Exit?
        let length = plan.lengthAfter, circular = plan.topology == .circular
        if session.fromDraft, let draft = dnaDraft, draft.recordID == session.recordID {
            let range = draft.buffer.selection
            if !range.isEmpty, let region = SequenceRegion(start: range.lowerBound, count: range.count, length: length, circular: false) {
                selecting = SequenceSelection(region: region)
            }
            exit = draft.pendingExit
            endDNAEditing()
        } else if let selection = inspectionStates[session.recordID]?.coordinates.selected, let region = selection.region, selection.source != .motif {
            if case .feature = selection.source {} else {
                let n = region.length, start: Int
                switch operation {
                case .setOrigin(let origin): start = (region.start - origin + n) % n
                case .reverseComplement: start = ((n - region.start - region.count) % n + n) % n
                case .edit: start = -1
                }
                if start >= 0, let mapped = SequenceRegion(start: start, count: region.count, length: n, circular: circular) { selecting = SequenceSelection(region: mapped) }
            }
        }
        session.committed = true
        dnaReview = nil
        await noteContentOperation(recordID: session.recordID, name: operation.name, selecting: selecting)
        busy = false
        if let exit { performDraftExit(exit) }
        flushPendingOpens()
    }

    /// The review sheet closed without saving: a pending exit (switch, close) is dropped.
    func dnaReviewDismissed() {
        if let draft = dnaDraft { draft.isReviewing = false; draft.pendingExit = nil; sequenceFocusRequest += 1 }
        flushPendingOpens()
    }

    func finishNoOpDNAReview(_ session: DNAReviewSession) {
        guard dnaReview === session, session.fromDraft, session.plan?.isNoOp == true, !session.computing else { return }
        let exit = dnaDraft?.pendingExit
        endDNAEditing()
        if let exit { performDraftExit(exit) }
    }

    func commitTopologyChange(_ session: TopologyChangeSession) async {
        guard topologyChange === session, session.canCommit, let review = session.result, canMutate, let repository else { NSSound.beep(); return }
        let target = session.target
        session.committing = true; session.error = nil
        busy = true
        do {
            _ = try await repository.setTopology(recordID: session.recordID, to: target, expectedCurrentVersionID: session.versionID,
                                                 removing: session.removals.intersection(review.blocked.map(\.id)))
        } catch {
            busy = false; session.committing = false; session.error = error.localizedDescription; return
        }
        topologyChange = nil
        await noteContentOperation(recordID: session.recordID, name: "Set Topology (\(target.rawValue))")
        busy = false
        flushPendingOpens()
    }

    // MARK: Shared post-commit hook

    /// Call once on the main actor immediately after the repository commits a
    /// content operation on `recordID` (Edit DNA, Set Origin, Reverse Complement, Set Topology,
    /// paste with features, accepted changes, notes…), before clearing `busy`.
    ///
    /// It reloads the record's tab and, when the DNA or topology changed, refreshes everything
    /// keyed by the old DNA: restriction sites, ORFs, composition, GC, Find in Sequence (results
    /// are discarded and an open search runs again) and digests. Comparisons are marked stale.
    /// It stamps the Undo journal, so ⌘Z reaches this operation by recency
    /// against library changes and annotation edits ("Undo <repository name>"), and refreshes the
    /// Edit menu. `selecting` is a selection in the new coordinates; without it a selected feature
    /// is reselected by ID where it survives, and any other selection is cleared when the DNA
    /// changed. `keepingComparison` leaves the record's comparison session alone, for a caller that
    /// re-runs it against the new version itself (accepted changes). An exact no-op (no new
    /// version) is not stamped. Returns the reloaded record.
    @discardableResult func noteContentOperation(recordID: String, name: String, selecting: SequenceSelection? = nil,
                                                 keepingComparison: Bool = false) async -> DNARecord? {
        guard let repository else { return nil }
        let shown = tabs.first { $0.id == recordID }
        let record: DNARecord
        do { record = try await repository.record(id: recordID) } catch {
            library.didCommit(from: self, ids: [recordID])
            libraryUndo.noteAnnotation(recordID: recordID, .new); self.error = error.localizedDescription; return nil
        }
        if record.versionID != shown?.versionID { libraryUndo.noteAnnotation(recordID: recordID, .new) }
        if previewID == recordID { previewID = nil }
        if let index = tabs.firstIndex(where: { $0.id == recordID }) { tabs[index] = record }
        canvasGeneration += 1
        clearImageExport(recordID: recordID)
        let comparisonCleared = keepingComparison ? false : rebindComparison(record)
        if comparisonCleared || comparisons[recordID] == nil { inspectionStates[recordID]?.comparisonVisible = false }
        let dnaChanged = shown.map { refreshAfterDNAChange(from: $0, to: record, selecting: selecting) } ?? true
        library.didCommit(from: self, ids: [recordID], rescan: dnaChanged)
        await refresh(rescanSequence: dnaChanged)
        await refreshAnnotationUndo()
        if record.versionID == shown?.versionID { message = "\(name): nothing changed"; return record }
        let comparisonStale = comparisons[recordID]?.changedReference != nil
        message = "\(name) saved" + (comparisonStale ? " · Re-run the comparison against the saved DNA" : "") + " · ⌘Z undoes it"
        return record
    }

    /// Refreshes per-tab state after `old` became `new` (a DNA operation, or its Undo or Redo).
    /// Returns whether the DNA or topology changed.
    @discardableResult func refreshAfterDNAChange(from old: DNARecord, to new: DNARecord, selecting: SequenceSelection? = nil, shareSelection: Bool = true) -> Bool {
        let id = new.id, length = new.summary.length, circular = new.topology == .circular
        let dnaChanged = old.sha256 != new.sha256 || old.topology != new.topology
        var state = inspectionStates[id] ?? RecordInspectionState()
        if dnaChanged {
            analyze(new)
            compositionTasks[id]?.cancel(); compositionTasks[id] = nil; compositionTracks[id] = nil
            nucleotideCache[id] = nil; gcPrefixes[id] = nil
            discardORFs(id)
            state.digestResult = nil; state.digestWorkspace = false; state.selectedSite = nil; state.selectedFragment = nil
            state.lastRegion = nil
            motifTasks[id]?.cancel(); motifTasks[id] = nil
            state.motif.results = nil; state.motif.current = nil; state.motif.running = false; state.motif.generation = UUID()
            state.motif.withinSelection = nil; state.motif.replacedSelection = nil; state.motif.featureMatches = []; state.motif.position = nil
            state.motif.message = "The sequence changed; Find runs again"
            // Gel lanes are digests of the old DNA; the ladder choice is kept on the model.
            state.gel = GelSession()
            clearImageExport(recordID: id)
            if imageExportRecordID == id { cancelImageExport() }
        }
        if let selecting {
            state.coordinates.select(selecting, length: length)
        } else if case .feature(let featureID)? = state.coordinates.selected?.source {
            if let feature = new.features.first(where: { $0.id == featureID }) {
                state.coordinates.select(SequenceSelection(feature: feature, length: length, circular: circular), length: length)
            } else { state.coordinates.clear() }
        } else if old.sha256 != new.sha256 || (dnaChanged && state.coordinates.selected?.source == .motif) || (!circular && (state.coordinates.selected?.ranges.count ?? 0) > 1) {
            // New bases invalidate coordinates; a topology change keeps them unless a range crossed the origin.
            state.coordinates.clear()
        }
        storeInspection(state, for: id, shareSelection: shareSelection)
        if dnaChanged, state.motif.visible, !state.motif.query.isEmpty, activeID == id { setMotifQuery(state.motif.query, force: true) }
        return dnaChanged
    }
}
