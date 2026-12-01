import SwiftUI
import AppKit
import SeqDeckCore

struct ComparisonWorkspace: View {
    @ObservedObject var session: ComparisonSession
    let scope: ChangeScope?
    /// A full restore or an approved quit removes the comparison, so no input sheet opens.
    let locked: Bool
    @AppStorage(DisplayPreference.threeLetter) private var threeLetter = false
    @State private var libraryPicker = false
    @State private var pasteSheet = false
    @State private var dropTargeted = false
    private var multiple: Bool { session.showsMultipleAlignment }
    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Text(session.intent == .partial ? "Partial read: reference outside the placement is uncovered, not deleted. No quality trimming." : "Whole sequence: compare the entire expected molecule; missing reference bases are deletions.")
                .font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.bottom, 7)
            if let problem = session.problem {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(problem).lineLimit(2).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button { session.problem = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Dismiss")
                }.font(.system(size: 11)).padding(.horizontal, 10).padding(.vertical, 5).background(Color.orange.opacity(0.1))
            }
            if let current = session.changedReference { staleBanner(current) }
            Divider()
            if !session.queries.isEmpty {
                ComparisonOverview(session: session).frame(height: CGFloat(min(4, session.queries.count) * 30 + 28))
                Divider()
            }
            if multiple, let alignment = session.alignment {
                if let result = session.selected { summary(result) ; Divider() }
                adaptive(wide: session.showsChanges) { multipleAlignment(alignment) } side: { sidePanel(session.selected) }
            } else if multiple {
                VStack(spacing: 8) { ProgressView().controlSize(.small); Text("Merging placed queries on the reference…").font(.caption).foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let result = session.selected {
                summary(result)
                if let warning = result.warning { Text(warning).font(.system(size:11)).foregroundStyle(.orange).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,10).padding(.bottom,5) }
                Divider()
                if result.placed {
                    adaptive(wide: session.showsChanges) { canvas(result) } side: { sidePanel(result) }
                } else {
                    // The Changes list stays reachable while an unplaced query is selected.
                    adaptive(wide: session.showsChanges) {
                        VStack(spacing:12) {
                            Text("Query not placed").font(.headline)
                            Text("\(result.query.bases.count) / \(result.query.bases.count) query bases unaligned · 0 / \(result.reference.bases.count) reference bases compared").font(.caption)
                            Button("Copy Original Query") {
                                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(result.query.bases, forType:.string)
                            }
                        }.frame(maxWidth:.infinity,maxHeight:.infinity)
                    } side: { sidePanel(result) }
                }
            } else if let query = session.queries.first(where: { $0.id == session.selectedID }) ?? session.queries.first(where: \.active) {
                VStack(spacing: 10) {
                    if query.active { ProgressView().controlSize(.small) }
                    Text(query.input.name).font(.headline)
                    Text(query.statusText).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).padding()
            } else {
                emptyState
            }
            Divider()
            HStack {
                Text(session.status).lineLimit(1)
                Spacer()
                Text("Not saved · no verification status")
            }.font(.system(size:10)).foregroundStyle(.secondary).padding(.horizontal,10).frame(height:24)
        }
        .background(Color(nsColor:.textBackgroundColor))
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2).background(Color.accentColor.opacity(0.06))
                    .overlay(Text("Add as queries · nothing is imported").font(.headline).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8)))
                    .padding(4).allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .utf8PlainText], isTargeted: $dropTargeted) { session.handleDrop($0) }
        .sheet(isPresented: $libraryPicker) { ComparisonLibraryPicker(session: session) }
        .sheet(isPresented: $pasteSheet) { ComparisonPasteSheet(session: session) }
    }
    private var full: Bool { session.queries.count >= ComparisonInput.maximumQueries }
    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker("Intent", selection: $session.intent) {
                ForEach(ComparisonIntent.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.frame(width: 230).disabled(session.running)
            Menu {
                addItems
            } label: { Label("Add Queries", systemImage: "plus") }
                .fixedSize().disabled(full).help(full ? "A session compares at most \(ComparisonInput.maximumQueries) queries" : "Add files, library records or pasted DNA")
            if !session.queries.isEmpty { Button("Compare Again") { session.rerun() }.disabled(session.running) }
            if session.running { ProgressView().controlSize(.small); Button("Cancel") { session.cancel(); session.changes.update() } }
            Spacer(minLength: 0)
            if session.placedResults.count >= 2 {
                Picker("View", selection: $session.mode) {
                    ForEach(ComparisonMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("Pairwise: one query against the reference. Multiple: every placed query stacked on reference columns.")
            }
            if session.hasCDS {
                Toggle("Amino Acids", isOn: $session.translationsVisible).toggleStyle(.button)
                    .help("Show aligned amino acids for annotated CDS under the reference and query rows")
            }
            if multiple { Toggle("Dots", isOn: $session.dots).toggleStyle(.button).help("Show bases that agree with the reference as dots") }
        }.controlSize(.small).padding(10)
    }
    @ViewBuilder private var addItems: some View {
        Button("Add Files…") { session.chooseFiles() }
        Button("Add from Library…") { libraryPicker = true }.disabled(session.repository == nil || locked)
        Button("Paste Sequence…") { pasteSheet = true }.disabled(locked)
        if !session.queries.isEmpty { Divider(); Button("Remove All Queries") { session.removeAll() } }
    }
    private var emptyState: some View {
        VStack(spacing:10) {
            Image(systemName:"text.alignleft").font(.system(size:30)).foregroundStyle(.secondary)
            Text("Compare sequencing results to \(session.reference.summary.name)").font(.headline)
            HStack(spacing: 8) {
                Button("Add Files…") { session.chooseFiles() }
                Button("Add from Library…") { libraryPicker = true }.disabled(session.repository == nil || locked)
                Button("Paste Sequence…") { pasteSheet = true }.disabled(locked)
            }.controlSize(.regular)
            Text("Or drop FASTA/GenBank files or library records here · independent queries · read-only").font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,maxHeight:.infinity).contextMenu { addItems }
    }
    /// Side-by-side when wide, stacked when narrow. Stacked, the (scrolling) side panel gives
    /// up height first when space is short, so the alignment keeps at least two rows; the
    /// Changes list (`wide`) may take more of it.
    private func adaptive<Main: View, Side: View>(wide: Bool = false, @ViewBuilder _ main: @escaping () -> Main, @ViewBuilder side: @escaping () -> Side) -> some View {
        GeometryReader { geometry in
            if geometry.size.width >= 850 {
                HStack(spacing:0) { main(); Divider(); side().frame(width:wide ? 340 : 270) }
            } else {
                VStack(spacing:0) { main(); Divider(); side().frame(height: min(wide ? 260 : 150, max(100, (geometry.size.height * (wide ? 0.45 : 0.38)).rounded()))) }
            }
        }
    }
    /// The selected query's differences, or the Changes list aggregated from every read.
    private func sidePanel(_ result: SequenceComparison?) -> some View {
        VStack(spacing: 0) {
            Picker("Side panel", selection: $session.showsChanges) {
                Text("Differences").tag(false)
                Text("Changes").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small).padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 2)
            .help("Differences: the selected query’s discrepancy events. Changes: every read’s discrepancies aggregated into reference changes you can accept.")
            if session.showsChanges {
                ChangesPanel(changes: session.changes, scope: scope, hasCDS: session.hasCDS, stale: session.changedReference != nil)
            } else if let result {
                differences(result)
            } else {
                Spacer()
            }
        }
    }
    /// The record's DNA changed since this comparison ran (for example Undo of accepted changes).
    private func staleBanner(_ current: DNARecord) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.orange)
            Text("\(current.summary.name) changed since this comparison ran (now \(current.summary.length.formatted()) bp). These results describe its earlier DNA.")
                .lineLimit(2)
            Spacer(minLength: 4)
            Button("Re-run Against Current Version") { session.changes.applied = nil; session.rerunAgainstChangedReference() }
                .controlSize(.small).disabled(session.running)
        }.font(.system(size: 11)).padding(.horizontal, 10).padding(.vertical, 5).background(Color.orange.opacity(0.1))
    }
    private func summary(_ result: SequenceComparison) -> some View {
        VStack(alignment:.leading,spacing:5) {
            HStack {
                Text(result.query.name).fontWeight(.semibold).lineLimit(1)
                Text(result.orientation.rawValue).foregroundStyle(.secondary)
                Spacer()
                Text(result.completeExactAgreement ? "Whole sequence agrees exactly" : "\(result.differences.count) discrepancy event\(result.differences.count == 1 ? "" : "s")")
                    .foregroundStyle(result.completeExactAgreement ? .green : .primary)
            }.font(.system(size:12))
            Text(result.query.source + " · DNA SHA-256 " + result.query.sha256.prefix(12)).font(.system(size:10)).foregroundStyle(.secondary).textSelection(.enabled)
            HStack(spacing:15) {
                Text("Compared: \(result.coveredBases)/\(result.reference.bases.count) ref bases")
                Text("Exact: \(result.exactBases)/\(result.columns.count) columns (\(result.columns.isEmpty ? 0 : Double(result.exactBases)*100/Double(result.columns.count), specifier:"%.1f")%)")
                Text("Unaligned query: \(result.unalignedQueryBases)/\(result.query.bases.count)")
            }.font(.system(size:11)).help("Coverage includes reference deletions. Exact identity = equal A/C/G/T pairs divided by all alignment columns, including gaps and ambiguity. Each query is independent.")
        }.padding(10)
    }
    private func canvas(_ result: SequenceComparison) -> some View {
        let translation = session.translationsVisible ? session.selectedTranslation : nil
        return VStack(spacing:0) {
            HStack(spacing:8) {
                Menu("Copy Selection") {
                    Button("Reference DNA (gaps omitted)") { session.copy(query:false) }
                    Button("Query DNA (as aligned, gaps omitted)") { session.copy(query:true) }
                    Button("Query DNA (original strand, gaps omitted)") { session.copy(query:true,original:true) }
                }.disabled(session.selection == nil).controlSize(.small).frame(width:145)
                Text("Drag Ref or Query bases · ⌘C copies that row").font(.system(size:10)).foregroundStyle(.secondary)
                Spacer(minLength:0)
            }.padding(.horizontal,10).frame(height:28)
            ComparisonCanvas(result:result,features:session.reference.features,translation:translation,threeLetter:threeLetter,selection:session.selection,
                focus:session.focusColumn,navigationToken:session.navigationToken,onSelection:{ session.selectColumns($0) })
                .id("\(result.analysisID)-\(session.annotationVersion)-\(translation != nil)")
            if let selection = session.selection {
                Text(comparisonCoordinates(result, range:selection)).font(.system(size:10,design:.monospaced)).lineLimit(2)
                    .frame(maxWidth:.infinity,alignment:.leading).padding(6)
            }
        }
    }
    private func multipleAlignment(_ alignment: MultipleAlignment) -> some View {
        let selectedRow = session.selectedID.flatMap { session.alignmentRow($0) }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("\(alignment.rows.count - 1) placed queries on \(alignment.columns.count.formatted()) columns · reference-centred; queries are not aligned to each other")
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Button("Show in Sequence") {
                    if let selection = session.msaSelection { session.selectAlignmentColumns(selection, row: nil, reveal: true) }
                }.controlSize(.small).disabled(session.msaSelection == nil).help("Select these reference bases in the sequence (double-click or Return)")
            }.padding(.horizontal, 10).frame(height: 28)
            MultipleAlignmentCanvas(alignment: alignment, translations: alignment.comparisons.map { session.translation(for: $0.id) },
                                    showTranslations: session.translationsVisible, threeLetter: threeLetter, dots: session.dots,
                                    annotationVersion: session.annotationVersion, selectedRow: selectedRow, selection: session.msaSelection,
                                    target: session.msaTarget, navigationToken: session.navigationToken,
                                    onSelect: { session.selectAlignmentColumns($0, row: $1, reveal: $2) },
                                    onSelectRow: { row in session.select(alignment.rows[row].id) })
            Text(msaReadout(alignment)).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).frame(height: 22).textSelection(.enabled)
        }
    }
    /// One-based reference coordinates and per-column agreement for the selected columns.
    private func msaReadout(_ alignment: MultipleAlignment) -> String {
        guard let range = session.msaSelection?.clamped(to: alignment.columns.indices), let first = range.first else {
            return "Click a column to select its reference base in the sequence · drag to select a range · gaps “-” are deletions or padding, blank rules are uncovered"
        }
        let n = alignment.reference.bases.utf8.count, columns = alignment.columns[range]
        let positions = columns.compactMap(\.referencePosition)
        let where_: String
        if let a = positions.first, let b = positions.last { where_ = a == b ? "Ref \(a + 1)" : "Ref \(a + 1)–\(b + 1) (\(positions.count) bp)" }
        else {
            let bond = alignment.columns[first].referenceBoundary
            where_ = "Insertion at " + (bond == 0 ? (alignment.reference.topology == .circular ? "\(n)|1" : "before 1") : bond == n ? "after \(n)" : "\(bond)|\(bond + 1)")
        }
        guard range.count == 1 else { return where_ + " · \(range.count) columns" }
        let c = alignment.columns[first]
        var parts = [where_, "\(c.depth) covering"]
        if c.isInsertion { parts.append("\(c.insertions) inserted") }
        else { parts.append("\(c.exact) exact"); if c.substitutions > 0 { parts.append("\(c.substitutions) substituted") }; if c.deletions > 0 { parts.append("\(c.deletions) deleted") } }
        if c.ambiguous > 0 { parts.append("\(c.ambiguous) ambiguous") }
        parts.append("consensus " + (c.consensus.map { String(UnicodeScalar($0)) } ?? (c.depth == 0 ? "—" : "tied")))
        return parts.joined(separator: " · ")
    }
    private func differences(_ result: SequenceComparison) -> some View {
        let translation = session.selectedTranslation, visible = session.visibleDifferences
        return VStack(spacing:0) {
            HStack(spacing: 6) {
                Text("Differences").fontWeight(.semibold)
                Spacer()
                Menu {
                    Button("Copy Differences as TSV") { session.copyDifferences(all: false) }
                    Button("Copy All Queries’ Differences as TSV") { session.copyDifferences(all: true) }.disabled(session.results.count < 2)
                } label: { Image(systemName: "doc.on.doc") }.menuStyle(.borderlessButton).fixedSize().help("Copy tab-separated differences with protein effects")
                Button { session.step(-1) } label: { Image(systemName:"chevron.up") }.help("Previous difference")
                Button { session.step(1) } label: { Image(systemName:"chevron.down") }.help("Next difference")
            }.font(.system(size:11)).controlSize(.small).padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 4).disabled(result.differences.isEmpty)
            if session.hasCDS {
                HStack {
                    Toggle("Coding changes only", isOn: $session.codingOnly).toggleStyle(.checkbox)
                    Spacer()
                    if translation == nil && result.placed { ProgressView().controlSize(.mini) }
                }.font(.system(size: 11)).padding(.horizontal, 8).padding(.bottom, 4)
            }
            if result.differences.isEmpty { Text("No differences in the compared interval").font(.caption).foregroundStyle(.secondary).padding(8) }
            else if visible.isEmpty { Text("No differences in annotated CDS").font(.caption).foregroundStyle(.secondary).padding(8) }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:1) {
                    ForEach(visible, id: \.self) { index in
                        let difference = result.differences[index]
                        Button { session.navigate(index) } label: {
                            VStack(alignment:.leading,spacing:3) {
                                HStack {
                                    Circle().fill(differenceColor(difference.kind)).frame(width:6,height:6)
                                    Text(difference.kind.rawValue).fontWeight(.medium)
                                    Spacer()
                                    Text("\(difference.affectedBases) bp")
                                }
                                Text(comparisonCoordinates(result,range:difference.columns)).font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary)
                                if session.hasCDS, let translation { proteinEffect(translation.consequences(for: difference.id)) }
                            }.font(.system(size:11)).padding(8).contentShape(Rectangle())
                                .background(session.differenceIndex == index ? Color.accentColor.opacity(0.15) : .clear)
                        }.buttonStyle(.plain)
                    }
                }
            }
            if session.hasCDS {
                Text("Protein effects are predicted from this alignment and the current CDS annotations; analysis, not verification.")
                    .font(.system(size: 9)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true).padding(8)
            }
        }
        .contextMenu {
            Button("Copy Differences as TSV") { session.copyDifferences(all: false) }
            Button("Copy All Queries’ Differences as TSV") { session.copyDifferences(all: true) }.disabled(session.results.count < 2)
        }
    }
    /// HGVS-like protein effect per overlapping CDS; unknown and unassessed effects keep their reason.
    @ViewBuilder private func proteinEffect(_ effects: [ProteinConsequence]) -> some View {
        if effects.isEmpty {
            Text("Protein effect: none (outside CDS)").font(.system(size: 10)).foregroundStyle(.tertiary)
        } else {
            ForEach(Array(effects.enumerated()), id: \.offset) { _, effect in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text("Protein effect").foregroundStyle(.secondary)
                        Text(effect.kind == .unsupported ? "unsupported" : effect.notation).font(.system(size: 10, design: .monospaced)).fontWeight(.medium)
                            .foregroundStyle(proteinEffectColor(effect.kind))
                        Text("· " + (effect.kind == .unknown ? "unknown" : effect.kind.rawValue.lowercased())).foregroundStyle(.secondary)
                    }
                    Text(effect.featureLabel + (effect.note.map { " · " + $0 } ?? "")).foregroundStyle(.tertiary).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }.font(.system(size: 10)).help(effect.note ?? "\(effect.featureLabel): \(effect.referenceCodon ?? "")→\(effect.queryCodon ?? "")")
            }
        }
    }
}

func differenceColor(_ kind: DifferenceKind) -> Color {
    switch kind { case .substitution:return .red; case .insertion:return .blue; case .deletion:return .purple; case .ambiguous:return .orange }
}
func comparisonCoordinates(_ result: SequenceComparison, range: Range<Int>) -> String {
    let columns = result.columns[range.clamped(to:result.columns.indices)]
    let r = columns.compactMap(\.referencePosition), q = columns.compactMap(\.queryPosition)
    func span(_ p:[Int]) -> String { guard let a=p.first,let b=p.last else {return "—"}; return a == b ? "\(a+1)" : "\(a+1)→\(b+1)" }
    let boundary=columns.first?.referenceBoundary ?? 0
    let bond: String
    if boundary == 0 { bond=result.reference.topology == .circular ? "\(result.reference.bases.count)|1" : "before 1" }
    else if boundary == result.reference.bases.count { bond="after \(boundary)" }
    else { bond="\(boundary)|\(boundary+1)" }
    let reference = r.isEmpty ? bond : span(r)
    return "Ref \(reference) · Query \(span(q))"
}

struct ComparisonOverview: View {
    @ObservedObject var session: ComparisonSession
    var body: some View {
        VStack(spacing:0) {
            HStack { Text("REFERENCE  1"); Spacer(); Text("\(session.reference.bases.count) bp · \(session.reference.topology.rawValue) · \(session.queries.count)/\(ComparisonInput.maximumQueries) queries") }
                .font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary).padding(.horizontal,10).frame(height:24)
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(session.queries) { query in
                        HStack(spacing:8) {
                            Button { session.select(query.id) } label: {
                                Text(query.input.name).font(.system(size:11,weight:session.selectedID == query.id ? .semibold : .regular)).lineLimit(1).frame(width:140,alignment:.leading)
                            }.buttonStyle(.plain).help(query.input.source)
                            if let result = query.result, result.placed { track(result) }
                            else { status(query) }
                            Text(query.result.map { $0.placed ? ($0.orientation == .forward ? "→" : "←") : "—" } ?? "").frame(width:15)
                            if query.state == .cancelled || { if case .failed = query.state { return true }; return false }() {
                                Button { session.retry(query.id) } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("Retry this query")
                            }
                            Button { session.remove(query.id) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                                .buttonStyle(.borderless).help("Remove this query")
                        }.padding(.horizontal,10).frame(height:30)
                            .background(session.selectedID == query.id ? Color.accentColor.opacity(0.07) : .clear)
                            .contextMenu {
                                Button("Retry") { session.retry(query.id) }.disabled(query.active)
                                Button("Remove") { session.remove(query.id) }
                                Button("Copy Original Query") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(query.input.bases, forType: .string) }
                            }
                    }
                }
            }
        }
    }
    @ViewBuilder private func status(_ query: ComparisonQuery) -> some View {
        HStack(spacing: 6) {
            if query.state == .aligning { ProgressView().controlSize(.mini) }
            Text(query.statusText + (query.state == .done ? " · no qualifying placement" : ""))
                .foregroundStyle({ if case .failed = query.state { return Color.red }; return Color.secondary }())
                .lineLimit(1).help(query.statusText)
            Spacer(minLength: 0)
        }.font(.system(size: 11)).frame(maxWidth: .infinity)
    }
    private func track(_ result: SequenceComparison) -> some View {
        GeometryReader { geometry in
            ComparisonTrack(result: result).equatable().contentShape(Rectangle()).onTapGesture { point in
                session.select(result.id)
                session.focus(referencePosition:min(result.reference.bases.count-1,Int(point.x/max(1,geometry.size.width)*CGFloat(result.reference.bases.count))))
            }
        }
    }
}

/// One query's placement across the reference: a mark per alignment column. Equal results
/// skip redrawing, so selection and status changes in the session do not repaint every column.
struct ComparisonTrack: View, Equatable {
    let result: SequenceComparison
    static func == (a: Self, b: Self) -> Bool { a.result.analysisID == b.result.analysisID }
    var body: some View {
        Canvas { context,size in
            let n=CGFloat(result.reference.bases.count), w=size.width
            context.fill(Path(CGRect(x:0,y:9,width:w,height:8)),with:.color(.secondary.opacity(0.12)))
            for column in result.columns {
                let x=CGFloat(column.referencePosition ?? column.referenceBoundary)/n*w
                let color=column.kind.map(differenceColor) ?? Color.accentColor.opacity(0.65)
                context.fill(Path(CGRect(x:x,y:column.kind == nil ? 9:5,width:max(column.kind == nil ? 1:2,w/n),height:column.kind == nil ? 8:16)),with:.color(color))
            }
        }
    }
}
