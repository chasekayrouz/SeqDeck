import AppKit
import SwiftUI
import SeqDeckCore

/// The pre-commit review of one DNA operation (ADR 0002 "Review before committing"): the change
/// in one-based terms, every feature outcome, Extend choices for boundary insertions, the
/// removal of blocked features, and an origin move. Plans are computed off the main thread with
/// the same pure function the repository runs at commit; a newer request replaces an older one.
@MainActor final class DNAReviewSession: ObservableObject, Identifiable {
    enum Operation: Equatable {
        case edit(EditScript), setOrigin(Int), reverseComplement
        var core: DNAOperation {
            switch self {
            case .edit(let script): return .edit(script)
            case .setOrigin(let base): return .setOrigin(base: base)
            case .reverseComplement: return .reverseComplement
            }
        }
        /// Matches the repository's Undo title for the committed version.
        var name: String {
            switch self {
            case .edit: return "Edit DNA"
            case .setOrigin: return "Set Origin"
            case .reverseComplement: return "Reverse Complement"
            }
        }
        var commitTitle: String {
            switch self {
            case .edit: return "Save Edit"
            case .setOrigin: return "Set Origin"
            case .reverseComplement: return "Reverse Complement"
            }
        }
    }

    let id = UUID()
    let recordID: String
    let recordName: String
    /// The version the plan was computed on; the commit requires it to still be current.
    let versionID: String
    let content: RecordVersionContent
    let fromDraft: Bool
    @Published private(set) var operation: Operation
    @Published var extensions = Set<FeatureExtension>() { didSet { if extensions != oldValue { recompute() } } }
    @Published var removals = Set<String>() { didSet { if removals != oldValue { recompute() } } }
    /// Set Origin's base field (one-based text).
    @Published var originText = "" { didSet { if originText != oldValue { originChanged() } } }
    @Published private(set) var plan: EditPlan?
    /// Blocked features of the plan without removals: each must be removed before saving.
    @Published private(set) var blocked: [FeatureOutcome] = []
    @Published private(set) var computing = false
    @Published var error: String?
    @Published var committing = false
    /// Set once the commit succeeded (the sheet then closes without dropping a pending exit).
    var committed = false
    private var task: Task<Void, Never>?
    private var generation = 0

    init(operation: Operation, recordID: String, recordName: String, versionID: String, content: RecordVersionContent, fromDraft: Bool = false) {
        self.operation = operation; self.recordID = recordID; self.recordName = recordName
        self.versionID = versionID; self.content = content; self.fromDraft = fromDraft
        if case .setOrigin(let base) = operation { originText = String(base + 1) }
        recompute()
    }

    var length: Int { content.bases.utf8.count }
    var canCommit: Bool {
        guard let plan, !computing, !committing, error == nil, !plan.isNoOp else { return false }
        return blocked.allSatisfy { removals.contains($0.id) }
    }
    var unremovedBlocked: Int { blocked.filter { !removals.contains($0.id) }.count }

    private func originChanged() {
        let digits = originText.filter { !$0.isWhitespace && $0 != "," }
        guard let base = Int(digits), base >= 1, base <= length else {
            task?.cancel(); generation += 1; plan = nil; computing = false
            error = "Enter a base from 1 to \(length.formatted())."
            return
        }
        error = nil
        if operation != .setOrigin(base - 1) || (plan == nil && !computing) { operation = .setOrigin(base - 1); recompute() }
    }

    func recompute() {
        task?.cancel()
        generation += 1
        let generation = generation, operation = operation.core, content = content
        let extensions = extensions, removals = removals
        computing = true
        let work = Task.detached(priority: .userInitiated) { () -> Result<(EditPlan, [FeatureOutcome]), Error> in
            Result {
                let base = try operation.plan(on: content, options: EditOptions(extensions: extensions))
                let blockedIDs = Set(base.blocked.map(\.id))
                let removing = removals.intersection(blockedIDs)
                let plan = removing.isEmpty ? base : try operation.plan(on: content, options: EditOptions(extensions: extensions, removedFeatureIDs: removing))
                return (plan, base.blocked)
            }
        }
        task = Task { [weak self] in
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            self.computing = false
            switch result {
            case .success(let (plan, blocked)):
                self.plan = plan; self.blocked = blocked
                if case .setOrigin = self.operation {} else { self.error = nil }
            case .failure(let error): self.plan = nil; self.error = error.localizedDescription
            }
        }
    }
    func cancel() { task?.cancel(); generation += 1 }
}

/// Set Topology preserves coordinates. When a circular record becomes linear or unknown,
/// the review lists joins across the origin and requires explicit removal of origin sites.
@MainActor final class TopologyChangeSession: ObservableObject, Identifiable {
    let id = UUID()
    let recordID: String
    let recordName: String
    let versionID: String
    let content: RecordVersionContent
    @Published var target: Topology { didSet { if target != oldValue { review() } } }
    @Published var removals = Set<String>()
    @Published private(set) var result: TopologyReview?
    @Published private(set) var reasons: [String: FeatureBlockReason] = [:]
    @Published var error: String?
    @Published var committing = false
    private var task: Task<Void, Never>?

    init(recordID: String, recordName: String, versionID: String, content: RecordVersionContent) {
        self.recordID = recordID; self.recordName = recordName; self.versionID = versionID; self.content = content
        target = content.topology == .circular ? .linear : .circular
        review()
    }
    var canCommit: Bool {
        guard let result, !committing, target != content.topology else { return false }
        return result.blocked.allSatisfy { removals.contains($0.id) }
    }
    func cancel() { task?.cancel() }

    private func review() {
        cancel()
        result = nil
        let content = content, target = target
        task = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> (TopologyReview, [String: FeatureBlockReason]) in
                let plan = FeatureTransform.planTopology(record: content, to: target)
                return (TopologyChange.review(content, to: target), Dictionary(plan.blocked.map { ($0.id, $0.blockReason ?? .unverifiable) }, uniquingKeysWith: { a, _ in a }))
            }
            let (review, reasons) = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, self.target == target else { return }
            self.result = review; self.reasons = reasons
            self.removals.formIntersection(review.blocked.map(\.id))
        }
    }
}

// MARK: Sheets

struct DNAOperationSheets: ViewModifier {
    @ObservedObject var model: AppModel
    func body(content: Content) -> some View {
        content
            .sheet(item: $model.dnaReview, onDismiss: { model.dnaReviewDismissed() }) { DNAReviewSheet(model: model, session: $0) }
            .sheet(item: $model.topologyChange, onDismiss: { model.flushPendingOpens() }) { TopologyChangeSheet(model: model, session: $0) }
    }
}

struct DNAReviewSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: DNAReviewSession
    @State private var showMoved = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 14).disabled(session.committing)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let plan = session.plan { details(plan) }
                    else if session.computing { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Working out what happens to every feature…").foregroundStyle(.secondary) } }
                }
                .padding(.horizontal, 22).padding(.vertical, 16).frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(session.committing)
            Divider()
            footer.padding(.horizontal, 22).padding(.vertical, 14)
        }
        .frame(width: 640).frame(minHeight: 360, idealHeight: 560, maxHeight: 760)
        .interactiveDismissDisabled(session.committing)
        .onDisappear { session.cancel() }
    }

    private var title: String {
        switch session.operation {
        case .edit: return "Review DNA Edit"
        case .setOrigin: return "Set Origin"
        case .reverseComplement: return "Reverse Complement"
        }
    }

    @ViewBuilder private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.title3.weight(.semibold))
                Text("‘\(session.recordName)’").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                if session.computing { ProgressView().controlSize(.small) }
            }
            switch session.operation {
            case .edit(let script):
                let summary = DNAChangeSummary(script.steps, lengthBefore: session.length)
                Text([summary.totals, summary.lengthChange].compactMap { $0 }.joined(separator: " · ")).font(.callout.weight(.medium))
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(summary.lines.prefix(8).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                    if summary.lines.count > 8 { Text("and \(summary.lines.count - 8) more changes").font(.caption).foregroundStyle(.secondary) }
                    if summary.lines.count > 1 { Text("Each position is as it was when you made that change.").font(.caption).foregroundStyle(.tertiary) }
                }
            case .setOrigin:
                HStack(spacing: 8) {
                    Text("New base 1:")
                    TextField("Base", text: $session.originText).frame(width: 110).textFieldStyle(.roundedBorder)
                        .onSubmit { if session.canCommit { commit() } }
                    Text("of \(session.length.formatted()) bp · circular").foregroundStyle(.secondary)
                }
                Text("The sequence is rotated so this base becomes base 1. Its length does not change; features are moved, and those across the new origin become joins.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .reverseComplement:
                Text("The whole sequence is replaced by its reverse complement (\(session.length.formatted()) bp, length unchanged). Every feature moves to the other strand; translations are kept.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func details(_ plan: EditPlan) -> some View {
        if plan.isNoOp {
            Label("Nothing would change, so there is nothing to save.", systemImage: "equal.circle").foregroundStyle(.secondary)
        }
        if let origin = plan.origin, origin.sideEffect, case .edit = session.operation {
            notice("arrow.triangle.2.circlepath", .orange,
                   "This edit changes the length across the origin, so the origin moves: base 1 is now " +
                   (origin.oldBase.map { "old base \(($0 + 1).formatted())" } ?? "the first new base") +
                   ". Set Origin… can move it back after saving.")
        }
        if !plan.insertionChoices.isEmpty { extendChoices(plan) }
        let outcomes = plan.outcomes
        let blockedIDs = Set(session.blocked.map(\.id))
        if !session.blocked.isEmpty { blockedGroup() }
        group("Removed", "trash", .red, outcomes.filter { $0.status == .removed && !blockedIDs.contains($0.id) },
              note: "All of their bases are deleted or replaced. The previous version keeps them, and ⌘Z restores them exactly.")
        group("Trimmed (now partial)", "scissors", .orange, outcomes.filter { $0.category == .trimmed },
              note: "An end lost bases, so it is marked partial (< or >); a CDS keeps its reading frame through /codon_start.")
        group("Grown", "arrow.left.and.right", .green, outcomes.filter { $0.category == .grown })
        group("Translation superseded", "text.badge.xmark", .purple, outcomes.filter { $0.effects.contains(.translationSuperseded) || $0.effects.contains(.translationDerived) },
              note: "The old /translation is kept as a note; a new one is derived from the DNA where possible.")
        group("Merged at origin", "arrow.triangle.merge", .blue, outcomes.filter { $0.effects.contains(.mergedAtOrigin) })
        group("Split at origin", "arrow.triangle.branch", .blue, outcomes.filter { $0.category == .splitAtOrigin && !$0.effects.contains(.mergedAtOrigin) })
        group("Bases changed", "pencil", .teal, outcomes.filter { $0.category == .basesChanged && !$0.effects.contains(.translationSuperseded) && !$0.effects.contains(.translationDerived) })
        group("Site flanks changed", "chevron.down", .pink, outcomes.filter { $0.category == .flankChanged })
        let moved = outcomes.filter { $0.category == .shiftedOnly && !$0.effects.contains(.mergedAtOrigin) }
        if !moved.isEmpty {
            DisclosureGroup(isExpanded: $showMoved) {
                VStack(alignment: .leading, spacing: 6) { ForEach(moved) { row($0) } }.padding(.top, 6)
            } label: {
                Label("\(moved.count) feature\(moved.count == 1 ? "" : "s") " + (session.operation == .reverseComplement ? "moved to the other strand" : "moved") +
                      " (coordinates only; translations kept)", systemImage: "arrow.right")
                    .font(.headline)
            }
        }
        let unchanged = outcomes.filter { $0.status == .unchanged && $0.category == .unchanged }.count
        if unchanged > 0 { Text("\(unchanged) feature\(unchanged == 1 ? "" : "s") unchanged.").font(.callout).foregroundStyle(.secondary) }
    }

    private func notice(_ image: String, _ color: Color, _ text: String) -> some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: image).foregroundStyle(color) }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(color.opacity(0.09)))
    }

    private func extendChoices(_ plan: EditPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Insertions at feature edges", systemImage: "plus.square.dashed").font(.headline)
            Text("Bases inserted exactly at a feature's end are not part of it unless you choose Extend.").font(.callout).foregroundStyle(.secondary)
            ForEach(plan.insertionChoices, id: \.step) { choice in
                let count = insertedCount(plan, step: choice.step)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(count.formatted()) bp " + (choice.bond == 0 ? "before base 1" : "after base \(choice.bond.formatted())") +
                         (plan.script.steps.count > 1 ? " (change \(choice.step + 1))" : ""))
                        .font(.callout.weight(.medium))
                    ForEach(choice.featureIDs, id: \.self) { id in
                        if let feature = plan.record.features.first(where: { $0.id == id }) {
                            Toggle("Extend \(feature.type) ‘\(feature.displayLabel)’ to include them", isOn: Binding(
                                get: { session.extensions.contains(FeatureExtension(step: choice.step, featureID: id)) },
                                set: { on in
                                    let item = FeatureExtension(step: choice.step, featureID: id)
                                    if on { session.extensions.insert(item) } else { session.extensions.remove(item) }
                                })).toggleStyle(.checkbox)
                        }
                    }
                }.padding(.leading, 6)
            }
        }
    }
    private func insertedCount(_ plan: EditPlan, step: Int) -> Int {
        guard plan.script.steps.indices.contains(step), case let .replace(_, _, bases) = plan.script.steps[step] else { return 0 }
        return bases.utf8.count
    }

    private func blockedGroup() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Blocked · remove to continue", systemImage: "exclamationmark.octagon.fill").font(.headline).foregroundStyle(.red)
                Spacer()
                if session.blocked.count > 1 {
                    Button(session.unremovedBlocked == 0 ? "Keep All" : "Remove All Blocked") {
                        if session.unremovedBlocked == 0 { session.removals.subtract(session.blocked.map(\.id)) }
                        else { session.removals.formUnion(session.blocked.map(\.id)) }
                    }.controlSize(.small)
                }
            }
            Text("SeqDeck cannot move these without guessing. Remove each one from this version (⌘Z restores it), or cancel.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(session.blocked) { outcome in
                HStack(alignment: .top, spacing: 10) {
                    Toggle("Remove", isOn: Binding(get: { session.removals.contains(outcome.id) },
                                                   set: { on in if on { session.removals.insert(outcome.id) } else { session.removals.remove(outcome.id) } }))
                        .toggleStyle(.checkbox).labelsHidden()
                        .accessibilityLabel("Remove \(outcome.before.displayLabel)")
                    VStack(alignment: .leading, spacing: 2) {
                        featureTitle(outcome.before)
                        Text(outcome.before.rawLocation).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2)
                        Text((outcome.blockReason ?? .unverifiable).message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(10).background(RoundedRectangle(cornerRadius: 7).fill(Color.red.opacity(0.06)))
    }

    @ViewBuilder private func group(_ title: String, _ image: String, _ color: Color, _ items: [FeatureOutcome], note: String? = nil) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label("\(title) · \(items.count)", systemImage: image).font(.headline).foregroundStyle(color)
                if let note { Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                ForEach(items) { row($0) }
            }
        }
    }

    private func featureTitle(_ feature: SequenceFeature) -> some View {
        (Text(feature.displayLabel).fontWeight(.medium) + Text("  \(feature.type)").foregroundStyle(.secondary)).lineLimit(1)
    }

    private func row(_ outcome: FeatureOutcome) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            featureTitle(outcome.before)
            Group {
                if let after = outcome.after, after.rawLocation != outcome.before.rawLocation {
                    Text(outcome.before.rawLocation + "  →  " + after.rawLocation)
                } else if outcome.removedByUser {
                    Text(outcome.before.rawLocation + "  ·  removed by you")
                } else {
                    Text(outcome.before.rawLocation)
                }
            }.font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
            if let cds = outcome.cds, let text = Self.describe(cds) { Text(text).font(.caption).foregroundStyle(.secondary) }
        }.padding(.leading, 6)
    }

    static func describe(_ cds: CDSConsequence) -> String? {
        var parts = [String]()
        if cds.frameShift != 0 { parts.append("frameshift \(cds.frameShift > 0 ? "+" : "−")\(abs(cds.frameShift))") }
        if cds.initiationChanged { parts.append("start codon changed") }
        if cds.prematureStop { parts.append("premature stop") }
        if cds.lostStop { parts.append("stop codon lost") }
        if let before = cds.proteinLengthBefore, let after = cds.proteinLengthAfter, before != after { parts.append("protein \(before.formatted()) → \(after.formatted()) aa") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let error = session.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            } else if session.unremovedBlocked > 0 {
                Text("Remove \(session.unremovedBlocked == 1 ? "the blocked feature" : "all \(session.unremovedBlocked) blocked features") to save, or cancel.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if session.fromDraft {
                Text("Saves one version; ⌘Z appends an undo version.").font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Creates one version; ⌘Z appends an undo version.").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { session.cancel(); dismiss() }.keyboardShortcut(.cancelAction).disabled(session.committing)
            if session.fromDraft, session.plan?.isNoOp == true, !session.computing {
                // The draft's steps cancel out: there is nothing to save, only the mode to leave.
                Button("Leave Edit DNA") { model.finishNoOpDNAReview(session) }.keyboardShortcut(.defaultAction)
            } else {
                Button(session.operation.commitTitle) { commit() }
                    .keyboardShortcut(.defaultAction).disabled(!session.canCommit || !model.canMutate)
            }
        }
    }
    private func commit() { Task { await model.commitDNAReview(session) } }
}

struct TopologyChangeSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: TopologyChangeSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Set Topology").font(.title3.weight(.semibold))
                Text("‘\(session.recordName)’").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            HStack(spacing: 10) {
                Text("Topology:")
                Picker("Topology", selection: $session.target) {
                    Text("Circular").tag(Topology.circular)
                    Text("Linear").tag(Topology.linear)
                    Text("Unknown").tag(Topology.unknown)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(session.committing)
                Text("now \(session.content.topology.rawValue)").foregroundStyle(.secondary)
            }
            Text("Coordinates and DNA never change. Circular records can show a plasmid map, wrap restriction analysis and selections across the origin, and use Set Origin.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if session.target == session.content.topology {
                        Label("This is already the record's topology.", systemImage: "equal.circle").foregroundStyle(.secondary)
                    } else if let review = session.result {
                        if review.blocked.isEmpty && review.originJoins.isEmpty {
                            Label("No feature is affected.", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                        }
                        if !review.blocked.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Label("Blocked · remove to continue", systemImage: "exclamationmark.octagon.fill").font(.headline).foregroundStyle(.red)
                                Text("A between-base site at the origin (n^1) is only valid on circular DNA. Remove these features from the new version (⌘Z restores them), or cancel.")
                                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                ForEach(review.blocked, id: \.id) { feature in
                                    Toggle(isOn: Binding(get: { session.removals.contains(feature.id) },
                                                         set: { on in if on { session.removals.insert(feature.id) } else { session.removals.remove(feature.id) } })) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text("Remove \(feature.type) ‘\(feature.displayLabel)’").fontWeight(.medium)
                                            Text(feature.rawLocation).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                            Text((session.reasons[feature.id] ?? .originSiteNeedsCircular).message).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.toggleStyle(.checkbox)
                                }
                            }.padding(10).background(RoundedRectangle(cornerRadius: 7).fill(Color.red.opacity(0.06)))
                        }
                        if !review.originJoins.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("Joins across the origin · \(review.originJoins.count)", systemImage: "arrow.triangle.branch").font(.headline).foregroundStyle(.orange)
                                Text("They stay valid joins of the sequence's two ends; on a linear molecule they no longer describe one continuous stretch.")
                                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                ForEach(review.originJoins, id: \.id) { feature in
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("\(feature.displayLabel)  ").fontWeight(.medium) + Text(feature.type).foregroundStyle(.secondary)
                                        Text(feature.rawLocation).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                    }.padding(.leading, 6)
                                }
                            }
                        }
                    } else {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking features…").foregroundStyle(.secondary) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(minHeight: 120, maxHeight: 360).disabled(session.committing)
            HStack {
                if let error = session.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout).lineLimit(3)
                } else { Text("Creates one version; ⌘Z appends an undo version.").font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(session.committing)
                Button("Set Topology") { Task { await model.commitTopologyChange(session) } }
                    .keyboardShortcut(.defaultAction).disabled(!session.canCommit || !model.canMutate)
            }
        }
        .padding(22).frame(width: 580)
        .interactiveDismissDisabled(session.committing)
        .onDisappear { session.cancel() }
    }
}

// MARK: Workspace chrome

/// The toolbar toggle beside Edit Feature Boundaries.
struct DNAEditToggle: View {
    @ObservedObject var model: AppModel
    let compact: Bool
    var body: some View {
        let blocker = model.dnaEditingBlocker
        Toggle(isOn: Binding(get: { model.activeDNADraft != nil }, set: { _ in model.toggleDNAEditing() })) {
            if compact { Image(systemName: "character.cursor.ibeam") } else { Label("Edit DNA", systemImage: "character.cursor.ibeam") }
        }
        .toggleStyle(.button).controlSize(.small)
        .disabled(blocker != nil || !model.canMutate)
        .help(blocker.map { "Edit DNA is unavailable: \($0)" } ?? "Edit DNA (⌃⌘E): type, delete and paste bases in a draft, then review and save it as one version")
    }
}

/// Shown in place of the view toolbar while Edit DNA is on.
struct DNADraftBanner: View {
    @ObservedObject var model: AppModel
    @ObservedObject var draft: DNADraftSession
    var body: some View {
        ViewThatFits(in: .horizontal) { content(compact: false); content(compact: true) }
            .padding(.horizontal, 10).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.accentColor.opacity(0.10))
    }
    private func content(compact: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "character.cursor.ibeam").foregroundStyle(Color.accentColor)
            Text("Editing DNA").font(.system(size: 12, weight: .semibold))
            Text("·").foregroundStyle(.secondary)
            Text(draft.changeCount == 0 ? "No changes" : "\(draft.changeCount) unsaved change\(draft.changeCount == 1 ? "" : "s")")
                .font(.system(size: 12)).monospacedDigit()
            if draft.lengthAfter != draft.buffer.original.count {
                Text("\(draft.buffer.original.count.formatted()) → \(draft.lengthAfter.formatted()) bp").font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
            }
            if !compact {
                Text(draft.position).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    .padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(Color.primary.opacity(0.06)))
            }
            if let notice = draft.notice {
                Text(notice).font(.system(size: 11, weight: .medium)).foregroundStyle(.orange).lineLimit(1).truncationMode(.tail).help(notice)
            } else if !compact, let status = featureStatus {
                Text(status.text).font(.system(size: 11)).foregroundStyle(status.warn ? .orange : .secondary).lineLimit(1).help(status.text)
            }
            Spacer(minLength: 6)
            Button("Discard") { model.discardDNADraftAfterConfirming() }.controlSize(.small).disabled(!draft.hasChanges || draft.isReviewing || !model.canMutate)
                .help("Throw away the draft and leave Edit DNA")
            Button("Review & Save…") { model.reviewDNADraft() }.controlSize(.small).keyboardShortcut("s").disabled(!draft.hasChanges || draft.isReviewing || !model.canMutate)
                .help("Review what happens to every feature, then save the draft as one version (⌘S)")
            Button("Done") { model.toggleDNAEditing() }.controlSize(.small).disabled(draft.isReviewing || !model.canMutate)
                .help("Leave Edit DNA (⌃⌘E); unsaved changes ask first")
        }
    }
    private var featureStatus: (text: String, warn: Bool)? {
        if let error = draft.planError { return ("Features: \(error)", true) }
        if draft.planning || !draft.liveIsCurrent { return ("Features follow your edits; updating…", false) }
        guard let live = draft.live, draft.hasChanges else { return ("Click between bases, then type", false) }
        var parts = [String]()
        if live.blocked > 0 { parts.append("\(live.blocked) blocked") }
        if live.removed > 0 { parts.append("\(live.removed) removed") }
        if live.trimmed > 0 { parts.append("\(live.trimmed) trimmed") }
        if live.grown > 0 { parts.append("\(live.grown) grown") }
        if live.superseded > 0 { parts.append("\(live.superseded) translation\(live.superseded == 1 ? "" : "s") superseded") }
        if live.originMoved { parts.append("origin moves") }
        return parts.isEmpty ? ("Features: moved only", false) : ("Features: " + parts.joined(separator: " · "), live.blocked > 0)
    }
}

/// The sequence area while Edit DNA is on.
struct DNADraftWorkspace: View {
    @ObservedObject var model: AppModel
    let draft: DNADraftSession
    let options: SequenceDisplayOptions
    var hidden: Set<String> = []
    var body: some View {
        DNADraftCanvas(session: draft, options: options, hidden: hidden, focusRequest: model.sequenceFocusRequest)
            .id(draft.recordID)
    }
}
