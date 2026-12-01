import SwiftUI
import AppKit
import SeqDeckCore

// Review, accept and reject proposed edits to the reference in the Changes panel.

/// Aggregated proposals in position order, each conflict listed together, with Accept and Reject per row,
/// keyboard access (↑↓ move, A accept, R or ⌫ reject, Space toggle, U undo reject, ↩ show in sequence) and
/// Apply Accepted Changes….
struct ChangesPanel: View {
    @ObservedObject var changes: ComparisonChanges
    let scope: ChangeScope?
    let hasCDS: Bool
    let stale: Bool
    @FocusState private var listFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let applied = changes.applied { appliedBanner(applied); Divider() }
            if let notice = changes.notice { noticeBanner(notice); Divider() }
            content.frame(maxHeight: .infinity)
            Divider()
            footer
        }
        .sheet(item: $changes.applyReview) { AcceptChangesSheet(review: $0) }
        .onAppear { changes.update(); listFocused = true }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch changes.status {
        case .ready:
            if let index = changes.index { list(index) }
        case .idle, .aggregating:
            let reads = { if case .aggregating(let count) = changes.status { return count }; return 0 }()
            placeholder(nil, reads > 0 ? "Aggregating \(reads.formatted()) read\(reads == 1 ? "" : "s")…" : "Preparing changes…",
                        "Each read’s discrepancies become proposed changes to the reference.", progress: true) {
                Button("Cancel") { changes.cancelAggregation() }.disabled(reads == 0)
            }
        case .waiting(let count):
            placeholder(nil, "Waiting for \(count.formatted()) quer\(count == 1 ? "y" : "ies") to finish aligning",
                        "Changes are aggregated once every read is compared.", progress: true) { EmptyView() }
        case .noResults:
            placeholder("text.badge.plus", "No compared reads", "Add sequencing reads to review the changes they suggest.") { EmptyView() }
        case .cancelled:
            placeholder("pause.circle", "Aggregation cancelled", "The comparison results are unchanged.") {
                Button("Aggregate Again") { changes.retry() }
            }
        case .failed(let message):
            placeholder("exclamationmark.triangle", "Changes unavailable", message) { Button("Try Again") { changes.retry() } }
        }
    }

    private func placeholder<Actions: View>(_ symbol: String?, _ title: String, _ detail: String, progress: Bool = false,
                                            @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 8) {
            if progress { ProgressView().controlSize(.small) }
            else if let symbol { Image(systemName: symbol).font(.system(size: 22)).foregroundStyle(.secondary) }
            Text(title).font(.system(size: 12, weight: .semibold)).multilineTextAlignment(.center)
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled)
            actions().controlSize(.small)
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func list(_ index: ChangeReviewIndex) -> some View {
        VStack(spacing: 0) {
            readsLine(index)
            if index.proposals.isEmpty {
                placeholder("checkmark.seal", "No changes",
                            "Every counted read agrees with the reference wherever it is compared.") { EmptyView() }
            } else {
                ScrollViewReader { proxy in
                    List(selection: $changes.focus) {
                        ForEach(changes.rows) { row in
                            switch row.content {
                            case .conflict(let conflict):
                                ConflictHeaderRow(conflict: index.review.conflicts[conflict], resolved: row.state == .chosen).selectionDisabled()
                            case .change(let id):
                                changeRow(index, id: id, state: row.state, inConflict: row.inConflict)
                            }
                        }
                        let rejected = changes.rejectedRows
                        if !rejected.isEmpty {
                            Section(isExpanded: $changes.rejectedExpanded) {
                                ForEach(rejected, id: \.self) { id in changeRow(index, id: id, state: .rejected, inConflict: false) }
                            } header: {
                                Text("Rejected (\(rejected.count.formatted()))").font(.system(size: 11, weight: .semibold))
                            }
                        }
                    }
                    .listStyle(.plain)
                    .focused($listFocused)
                    .onKeyPress(characters: CharacterSet(charactersIn: "aArRuU"), phases: .down) { press in
                        guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
                        switch press.characters.lowercased() {
                        case "a": guard let id = changes.focus else { changes.move(1); return .handled }; changes.acceptAndAdvance(id)
                        case "r": guard let id = changes.focus else { return .ignored }; rejectOrRestore(id)
                        default: changes.undoLastReject()
                        }
                        return .handled
                    }
                    .onKeyPress(.space) {
                        guard let id = changes.focus, index.proposals.indices.contains(id) else { return .ignored }
                        if changes.state(id) == .rejected { changes.undoReject(id) } else { changes.toggleAccept(id) }
                        return .handled
                    }
                    .onDeleteCommand { if let id = changes.focus { rejectOrRestore(id) } }
                    .contextMenu(forSelectionType: Int.self) { ids in
                        if let id = ids.first, index.proposals.indices.contains(id) { contextMenu(index, id: id) }
                    } primaryAction: { ids in
                        if let id = ids.first, index.proposals.indices.contains(id) { changes.showInSequence(id) }
                    }
                    // Keyboard decisions move the focus; keep it in view (minimal scrolling).
                    .onChange(of: changes.focus) { _, id in if let id { proxy.scrollTo(id) } }
                }
                Text("A accept · R reject · Space toggle · U undo reject · ↩ show in sequence")
                    .font(.system(size: 9)).foregroundStyle(.tertiary).frame(maxWidth: .infinity).padding(.vertical, 3)
            }
        }
    }

    private func rejectOrRestore(_ id: Int) {
        if changes.state(id) == .rejected { changes.undoReject(id) } else { changes.reject(id) }
    }

    private func changeRow(_ index: ChangeReviewIndex, id: Int, state: ChangeRowState, inConflict: Bool) -> some View {
        ChangeRowView(proposal: index.proposals[id], state: state, effects: hasCDS ? changes.effects?[id] : [], effectsPending: hasCDS && changes.effects == nil,
                      inConflict: inConflict,
                      accept: { changes.focus = id; changes.toggleAccept(id) },
                      reject: { changes.focus = id; changes.reject(id) },
                      undoReject: { changes.undoReject(id) })
            .equatable()
    }

    @ViewBuilder private func contextMenu(_ index: ChangeReviewIndex, id: Int) -> some View {
        let state = changes.state(id), proposal = index.proposals[id]
        if state == .rejected {
            Button("Undo Reject") { changes.undoReject(id) }
        } else {
            Button(state.isAccepted ? "Withdraw Acceptance" : proposal.conflict != nil ? "Choose This Alternative" : "Accept") { changes.toggleAccept(id) }
                .disabled(!proposal.isEligible)
            Button("Reject") { changes.reject(id) }
        }
        Divider()
        Button("Show in Sequence") { changes.showInSequence(id) }
        Button("Copy Change") {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(proposal.summary, forType: .string)
        }
    }

    private func readsLine(_ index: ChangeReviewIndex) -> some View {
        let review = index.review, counted = review.reads.filter(\.isCounted).count, excluded = review.excludedReads
        return HStack(spacing: 6) {
            Text("\(review.proposals.count.formatted()) change\(review.proposals.count == 1 ? "" : "s") from \(counted.formatted()) read\(counted == 1 ? "" : "s")")
                .fontWeight(.medium)
            if !excluded.isEmpty {
                Text("· \(excluded.count.formatted()) not counted").foregroundStyle(.orange)
                    .help(excluded.map { "\($0.name): \($0.exclusion?.explanation ?? "")" }.joined(separator: "\n"))
            }
            Spacer(minLength: 4)
            Menu {
                Toggle("Show Changes That Cannot Be Accepted", isOn: $changes.showIneligible)
                Divider()
                Button("Accept All Uncontested") { changes.acceptAllUncontested() }.disabled(changes.uncontestedPending == 0)
                Button(scope?.isFeature == true ? "Accept Uncontested in Selected Feature" : "Accept Uncontested in Selection") {
                    if let scope { changes.acceptAllUncontested(within: scope) }
                }.disabled(scope == nil || stale || changes.uncontestedPending == 0)
                Button("Withdraw All Acceptances") { changes.clearAccepted() }.disabled(changes.counts.accepted == 0)
                Button("Restore Rejected Changes") { changes.restoreAllRejected() }.disabled(changes.rejectedRows.isEmpty)
            } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
                .menuStyle(.borderlessButton).fixedSize().help("Filter and bulk actions")
        }.font(.system(size: 11)).padding(.horizontal, 10).padding(.vertical, 6)
    }

    // MARK: Banners and footer

    private func appliedBanner(_ applied: AppliedChanges) -> some View {
        let count = applied.items.count
        let title = "Accepted \(count.formatted()) change\(count == 1 ? "" : "s")" + (applied.versionNumber.map { " as version \($0)" } ?? "")
        let detail: String = {
            guard applied.evaluated else { return "Re-running the comparison against the new version…" }
            if applied.resolvedCount == count { return "Re-run: \(count == 1 ? "it is" : "all are") resolved — the supporting reads now agree there." }
            return "Re-run: \(applied.resolvedCount.formatted()) of \(count.formatted()) resolved; supporting reads still differ at the others."
        }()
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: applied.evaluated && applied.resolvedCount < count ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(applied.evaluated && applied.resolvedCount < count ? .orange : .green)
                Text(title).fontWeight(.semibold)
                Spacer(minLength: 4)
                Button { changes.applied = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Dismiss")
            }
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("Accepted changes") {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(applied.items) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: item.remaining == nil ? "circle.dotted" : item.resolved ? "checkmark" : "exclamationmark.triangle")
                                .foregroundStyle(item.remaining == nil ? Color.secondary : item.resolved ? Color.green : Color.orange)
                            Text(item.summary).textSelection(.enabled)
                        }.help(item.remaining.map { $0 == 0 ? "Resolved" : "\($0) supporting read\($0 == 1 ? "" : "s") still differ here" } ?? "Waiting for the re-run")
                    }
                    Text("Undo with ⌘Z, or see Record History.").foregroundStyle(.tertiary)
                }.padding(.top, 2)
            }
        }.font(.system(size: 11)).padding(8).background(Color.green.opacity(0.07))
    }

    private func noticeBanner(_ notice: ComparisonChanges.Notice) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(notice.message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Spacer(minLength: 4)
                Button { changes.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Dismiss")
            }
            if notice.offersRerun { Button("Re-run Against Current Version") { changes.rerunAgainstCurrent() }.controlSize(.small) }
        }.font(.system(size: 11)).padding(8).background(Color.orange.opacity(0.1))
    }

    private var footer: some View {
        let ready = changes.status == .ready, uncontested = changes.uncontestedPending
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(ready ? changes.counts.summary : " ").foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 4)
                if changes.lastRejected != nil { Button("Undo Reject") { changes.undoLastReject() }.buttonStyle(.link).help("Restore the last rejected change (U)") }
            }.font(.system(size: 11))
            HStack(spacing: 8) {
                Button("Accept All Uncontested") { changes.acceptAllUncontested() }
                    .disabled(!ready || uncontested == 0)
                    .help(uncontested == 0 ? "No undecided change without alternatives" :
                            "Accept the \(uncontested.formatted()) undecided change\(uncontested == 1 ? "" : "s") that can be accepted and have no alternative. Conflicts still need a choice.")
                Spacer(minLength: 4)
                if changes.preparing { ProgressView().controlSize(.mini) }
                Button("Apply Accepted Changes…") { changes.prepareApply() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ready || !changes.canApply)
                    .help(applyHelp)
            }.controlSize(.small)
        }.padding(.horizontal, 10).padding(.vertical, 8)
    }

    private var applyHelp: String {
        if let reason = changes.readOnlyReason { return reason }
        if stale { return "The reference changed since this comparison ran. Re-run it first." }
        if changes.preparing { return "Preparing the review…" }
        if changes.counts.accepted == 0 { return "Accept at least one change first." }
        return "Review the DNA and feature changes, then write them as one new version of the reference."
    }
}

/// One proposal row. Equatable on its displayed values, so unchanged rows are not rebuilt.
struct ChangeRowView: View, Equatable {
    let proposal: ChangeProposal
    let state: ChangeRowState
    let effects: [ProteinConsequence]?
    let effectsPending: Bool
    let inConflict: Bool
    let accept: () -> Void
    let reject: () -> Void
    let undoReject: () -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.proposal.id == b.proposal.id && a.proposal.summary == b.proposal.summary && a.state == b.state && a.effects == b.effects
            && a.effectsPending == b.effectsPending && a.inConflict == b.inConflict
    }

    private var kindName: String {
        switch proposal.kind {
        case .substitution: return "Substitution"
        case .insertion: return "Insertion"
        case .deletion: return "Deletion"
        case .replacement: return "Replacement"
        }
    }
    private var kindColor: Color {
        switch proposal.kind {
        case .substitution: return differenceColor(.substitution)
        case .insertion: return differenceColor(.insertion)
        case .deletion: return differenceColor(.deletion)
        case .replacement: return .teal
        }
    }
    private var dimmed: Bool { state == .ineligible || state == .notChosen || state == .rejected }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            marker.frame(width: 12)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(proposal.title).font(.system(size: 12, weight: .medium)).lineLimit(2).strikethrough(state == .rejected)
                    if state.isAccepted {
                        Text(state == .chosen ? "Chosen" : "Accepted").font(.system(size: 9, weight: .semibold)).foregroundStyle(.green)
                            .padding(.horizontal, 4).padding(.vertical, 1).background(Color.green.opacity(0.12), in: Capsule())
                    }
                }
                Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
                if let effects, !effects.isEmpty {
                    ForEach(Array(effects.prefix(3).enumerated()), id: \.offset) { _, effect in
                        HStack(spacing: 4) {
                            Text(effect.kind == .unsupported ? "not assessed" : effect.notation).font(.system(size: 10, design: .monospaced)).fontWeight(.medium)
                                .foregroundStyle(proteinEffectColor(effect.kind))
                            Text("· \(effect.kind == .unknown ? "unknown" : effect.kind.rawValue.lowercased()) · \(effect.featureLabel)")
                                .foregroundStyle(.secondary).lineLimit(1)
                        }.font(.system(size: 10)).help(effect.note ?? "\(effect.featureLabel): \(effect.referenceCodon ?? "")→\(effect.queryCodon ?? "")")
                    }
                    if effects.count > 3 { Text("+\(effects.count - 3) more protein effects").font(.system(size: 10)).foregroundStyle(.tertiary) }
                } else if effectsPending {
                    Text("Protein effect…").font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                ForEach(proposal.ineligibility, id: \.self) { reason in
                    Label(reasonTitle(reason), systemImage: "nosign").font(.system(size: 10)).foregroundStyle(.secondary).help(reason.explanation)
                }
                if proposal.placementSearchLimited {
                    Label("A supporting read’s placement search was limited", systemImage: "exclamationmark.triangle").font(.system(size: 10))
                        .foregroundStyle(.orange).help("Its placement may not be the only good one; check it before accepting.")
                }
            }.opacity(dimmed ? 0.6 : 1)
            Spacer(minLength: 2)
            buttons
        }
        .padding(.vertical, 4)
        .padding(.leading, inConflict ? 10 : 0)
        .overlay(alignment: .leading) { if inConflict { Rectangle().fill(Color.orange.opacity(0.55)).frame(width: 2).padding(.vertical, 2) } }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(proposal.title), \(proposal.evidence), \(accessibilityState)")
    }

    private var detail: String {
        var parts = [proposal.evidence, kindName]
        if !proposal.notCovering.isEmpty { parts.append("\(proposal.notCovering.count.formatted()) not covering") }
        return parts.joined(separator: " · ")
    }
    private var accessibilityState: String {
        switch state {
        case .pending: return "undecided"
        case .accepted: return "accepted"
        case .unresolved: return "conflict, choose an alternative"
        case .chosen: return "chosen alternative"
        case .notChosen: return "alternative not chosen"
        case .ineligible: return "cannot be accepted"
        case .rejected: return "rejected"
        }
    }
    private func reasonTitle(_ reason: ChangeProposal.Ineligibility) -> String {
        switch reason {
        case .ambiguousBase: return "Ambiguous base"
        case .ambiguousPlacement: return "Ambiguous placement"
        case .crossesOrigin: return "Crosses the origin"
        case .insufficientCoverage: return "Insufficient coverage"
        }
    }

    @ViewBuilder private var marker: some View {
        switch state {
        case .accepted, .chosen: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.system(size: 10))
        case .ineligible: Image(systemName: "nosign").foregroundStyle(.secondary).font(.system(size: 9))
        case .rejected: Image(systemName: "xmark").foregroundStyle(.secondary).font(.system(size: 9))
        default: Circle().fill(kindColor).frame(width: 7, height: 7)
        }
    }

    @ViewBuilder private var buttons: some View {
        if state == .rejected {
            Button("Undo Reject", action: undoReject).buttonStyle(.link).font(.system(size: 11)).help("Restore this change to the review")
        } else {
            HStack(spacing: 2) {
                Button(action: accept) {
                    Image(systemName: state.isAccepted ? "checkmark.circle.fill" : inConflict ? "circle" : "checkmark.circle")
                        .foregroundStyle(state.isAccepted ? Color.green : Color.secondary)
                }
                .disabled(state == .ineligible)
                .help(state == .ineligible ? proposal.ineligibility.map(\.explanation).joined(separator: " ")
                      : state.isAccepted ? "Withdraw (Space)" : inConflict ? "Choose this alternative (A)" : "Accept (A)")
                .accessibilityLabel(state.isAccepted ? "Withdraw acceptance" : inConflict ? "Choose this alternative" : "Accept")
                Button(action: reject) { Image(systemName: "xmark.circle").foregroundStyle(.secondary) }
                    .help("Reject (R): hide it from this review")
                    .accessibilityLabel("Reject")
            }.buttonStyle(.borderless).font(.system(size: 15))
        }
    }
}

/// The header of a conflict: its alternatives follow, and nothing there is accepted until one is chosen.
struct ConflictHeaderRow: View {
    let conflict: ChangeConflict
    let resolved: Bool
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: resolved ? "checkmark.diamond" : "exclamationmark.triangle.fill").foregroundStyle(resolved ? .green : .orange)
            Text("Conflict · \(conflict.summary)").lineLimit(1)
            Spacer(minLength: 4)
            Text(resolved ? "Chosen" : "Choose one").foregroundStyle(.secondary)
        }
        .font(.system(size: 11, weight: .semibold)).padding(.top, 6).padding(.bottom, 1)
        .help("No read shows these alternatives together. Nothing here is accepted until you choose one.")
        .accessibilityElement(children: .combine)
    }
}

func proteinEffectColor(_ kind: ProteinConsequenceKind) -> Color {
    switch kind {
    case .synonymous: return .secondary
    case .unknown, .unsupported: return .orange
    default: return .red
    }
}
