import SwiftUI
import SeqDeckCore

// The pre-commit review of staged comparison changes (ADR 0002): the DNA
// changes, every feature outcome the commit will apply, blocked features to remove, Extend choices and
// superseded translations. Accepting writes ONE `accept_changes` version.

struct AcceptChangesSheet: View {
    @ObservedObject var review: AcceptChangesReview
    @State private var movedExpanded = false

    private var plan: EditPlan { review.plan }
    private var staged: StagedChangeSet { review.staged }
    private var count: Int { staged.changes.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    dnaSection
                    if !review.blocking.isEmpty { blockedSection }
                    if !plan.insertionChoices.isEmpty { extendSection }
                    featuresSection
                    if !translations.isEmpty { translationsSection }
                    if review.unresolvedConflicts > 0 {
                        Label("\(review.unresolvedConflicts.formatted()) conflict\(review.unresolvedConflicts == 1 ? " is" : "s are") left unresolved: nothing there changes.",
                              systemImage: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer.padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 640)
        .frame(minHeight: 440, idealHeight: 600, maxHeight: 800)
        .interactiveDismissDisabled(review.committing)
        .onDisappear { review.cancelPlanning() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Apply \(count.formatted()) Accepted Change\(count == 1 ? "" : "s")").font(.title3.weight(.semibold))
            Text("\(review.recordName) · version \(review.versionNumber) · \(lengthText) · \(plan.topology.rawValue)")
                .font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
    private var lengthText: String {
        plan.lengthBefore == plan.lengthAfter ? "\(plan.lengthBefore.formatted()) bp, length unchanged"
            : "\(plan.lengthBefore.formatted()) bp → \(plan.lengthAfter.formatted()) bp"
    }

    // MARK: Sections

    private func section<Content: View>(_ title: String, _ detail: String? = nil, tint: Color = .primary, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(tint == .primary ? Color.secondary : tint)
            if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            content()
        }
    }

    private var dnaSection: some View {
        section("DNA changes", "Applied together, right to left, so each keeps the reference coordinates shown.") {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(staged.changes) { change in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(change.summary).font(.system(size: 12)).textSelection(.enabled)
                        if change.isRepositioned {
                            Text("Placed at an equivalent position in its repeat so it does not land on a feature’s edge; the DNA is the same.")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var blockedSection: some View {
        section("Features that cannot follow these changes", "Remove them with this change, or cancel. SeqDeck does not guess a location.", tint: .red) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(review.blocking) { outcome in
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(isOn: Binding(get: { review.isRemoved(outcome.id) }, set: { review.setRemoved(outcome.id, $0) })) {
                            Text("Remove ‘\(outcome.before.displayLabel)’ (\(outcome.before.type) \(outcome.before.rawLocation))").font(.system(size: 12))
                        }.toggleStyle(.checkbox).disabled(review.committing)
                        Text(outcome.blockReason?.message ?? FeatureBlockReason.unverifiable.message)
                            .font(.system(size: 10)).foregroundStyle(.secondary).padding(.leading, 20).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var extendSection: some View {
        section("Insertions at a feature’s edge", "Bases inserted at a boundary stay outside the feature unless you extend it over them.") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(plan.insertionChoices.enumerated()), id: \.offset) { _, choice in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(staged.changes.first { $0.step == choice.step }?.summary ?? "Insertion").font(.system(size: 11, weight: .medium))
                        ForEach(choice.featureIDs, id: \.self) { id in
                            let feature = review.content.features.first { $0.id == id }
                            let option = FeatureExtension(step: choice.step, featureID: id)
                            Toggle(isOn: Binding(get: { review.isExtended(option) }, set: { review.setExtended(option, $0) })) {
                                Text("Extend ‘\(feature?.displayLabel ?? id)’ (\(feature?.type ?? "feature") \(feature?.rawLocation ?? "")) over the inserted bases")
                                    .font(.system(size: 12))
                            }.toggleStyle(.checkbox).disabled(review.committing)
                        }
                    }
                }
            }
        }
    }

    private var changedOutcomes: [FeatureOutcome] {
        plan.outcomes.filter { $0.status != .blocked && !$0.removedByUser && $0.category != .unchanged && $0.category != .shiftedOnly }
            .sorted { $0.category < $1.category }
    }
    private var moved: [FeatureOutcome] { plan.outcomes.filter { $0.category == .shiftedOnly } }
    private var unchanged: Int { plan.outcomes.filter { $0.category == .unchanged }.count }
    private var translations: [FeatureOutcome] { plan.outcomes.filter { !$0.effects.isDisjoint(with: [.translationSuperseded, .translationDerived]) } }

    private var featuresSection: some View {
        section("Features") {
            VStack(alignment: .leading, spacing: 8) {
                if plan.outcomes.isEmpty { Text("This record has no features.").font(.system(size: 12)).foregroundStyle(.secondary) }
                ForEach(changedOutcomes) { outcome in FeatureOutcomeRow(outcome: outcome) }
                if !moved.isEmpty {
                    DisclosureGroup(isExpanded: $movedExpanded) {
                        VStack(alignment: .leading, spacing: 6) { ForEach(moved) { FeatureOutcomeRow(outcome: $0) } }.padding(.top, 4)
                    } label: {
                        Text("\(moved.count.formatted()) feature\(moved.count == 1 ? " moves" : "s move") with the DNA, otherwise unchanged").font(.system(size: 12))
                    }
                }
                if unchanged > 0 {
                    Text("\(unchanged.formatted()) feature\(unchanged == 1 ? " is" : "s are") unchanged").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var translationsSection: some View {
        section("Translations", "A /translation that no longer matches its DNA is kept as a note and a new one is derived from the stored DNA.") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(translations) { outcome in
                    Text("‘\(outcome.before.displayLabel)’: " + (outcome.effects.contains(.translationSuperseded)
                        ? "previous /translation superseded and kept as a note" : "/translation derived from the new DNA"))
                        .font(.system(size: 12))
                }
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = review.error ?? review.planError {
                Label(error, systemImage: "exclamationmark.octagon.fill").font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Text("Accepting writes these changes to the stored DNA as one new version that records the \(review.readCount.formatted()) supporting read\(review.readCount == 1 ? "" : "s"). Undo with ⌘Z (Undo \(staged.actionName)) or restore an earlier version from Record History. This is analysis-driven editing, not verification.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if review.planning || review.committing {
                    ProgressView().controlSize(.small)
                    Text(review.committing ? "Writing the new version…" : "Updating the review…").font(.system(size: 11)).foregroundStyle(.secondary)
                } else if review.unremovedBlocked > 0 {
                    Text("Remove \(review.unremovedBlocked == 1 ? "the blocked feature" : "the \(review.unremovedBlocked) blocked features") or cancel.")
                        .font(.system(size: 11)).foregroundStyle(.red)
                }
                Spacer()
                Button("Cancel") { review.cancel() }.keyboardShortcut(.cancelAction).disabled(review.committing)
                Button(staged.actionName) { review.commit() }.keyboardShortcut(.defaultAction).disabled(!review.canCommit)
            }
        }
    }
}

/// One feature's outcome: what happens to it, its location before and after, and CDS consequences.
struct FeatureOutcomeRow: View {
    let outcome: FeatureOutcome
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Self.title(outcome)).font(.system(size: 10, weight: .semibold)).foregroundStyle(Self.color(outcome))
                Text("‘\(outcome.before.displayLabel)’ · \(outcome.before.type)").font(.system(size: 12)).lineLimit(1)
            }
            Text(location).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
            let notes = Self.notes(outcome)
            if !notes.isEmpty { Text(notes.joined(separator: " · ")).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }
    private var location: String {
        guard let after = outcome.after else { return outcome.before.rawLocation + " → removed" }
        return after.rawLocation == outcome.before.rawLocation ? outcome.before.rawLocation : "\(outcome.before.rawLocation) → \(after.rawLocation)"
    }
    static func title(_ outcome: FeatureOutcome) -> String {
        switch outcome.category {
        case .blocked: return "BLOCKED"
        case .removed: return outcome.removedByUser ? "REMOVED BY YOU" : "REMOVED"
        case .trimmed: return "TRIMMED"
        case .grown: return "GROWN"
        case .basesChanged: return "BASES CHANGED"
        case .splitAtOrigin: return "SPLIT AT ORIGIN"
        case .flankChanged: return "SITE CHANGED"
        case .shiftedOnly: return "MOVED"
        case .unchanged: return "UNCHANGED"
        }
    }
    static func color(_ outcome: FeatureOutcome) -> Color {
        switch outcome.category {
        case .blocked, .removed: return .red
        case .trimmed, .splitAtOrigin, .flankChanged: return .orange
        case .grown, .basesChanged: return .accentColor
        case .shiftedOnly, .unchanged: return .secondary
        }
    }
    /// Effects and CDS consequences in words.
    static func notes(_ outcome: FeatureOutcome) -> [String] {
        if outcome.status == .removed && !outcome.removedByUser { return ["every base is deleted or replaced"] }
        var notes = [String]()
        let effects = outcome.effects
        if effects.contains(.trimmed) { notes.append("trimmed end now partial") }
        if effects.contains(.grown) { notes.append("grows over inserted bases") }
        if effects.contains(.extended) { notes.append("extended over inserted bases (your choice)") }
        if effects.contains(.basesRemoved) { notes.append("loses bases inside") }
        if effects.contains(.partsRemoved) { notes.append("loses whole parts") }
        if effects.contains(.basesSubstituted) { notes.append("bases substituted inside") }
        if effects.contains(.splitAtOrigin) { notes.append("split at the origin") }
        if effects.contains(.mergedAtOrigin) { notes.append("joined across the origin") }
        if effects.contains(.flankChanged) { notes.append("a site’s flanking bases change") }
        if effects.contains(.codonStartAdjusted) { notes.append("/codon_start adjusted to keep the frame") }
        if effects.contains(.coordinateQualifiersMoved) { notes.append("coordinate qualifiers move with it") }
        if effects.contains(.originJoinNowEnds) { notes.append("origin join now reads as the two ends") }
        if let cds = outcome.cds {
            if cds.frameShift != 0 { notes.append("frameshift (\(cds.frameShift > 0 ? "+" : "−")\(abs(cds.frameShift)))") }
            if cds.initiationChanged { notes.append("start codon changed") }
            if cds.prematureStop { notes.append("premature stop codon") }
            if cds.lostStop { notes.append("stop codon lost") }
            if let before = cds.proteinLengthBefore, let after = cds.proteinLengthAfter, before != after {
                notes.append("protein \(before.formatted()) → \(after.formatted()) aa")
            }
        }
        return notes
    }
}
