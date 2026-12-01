import SwiftUI
import SeqDeckCore

enum EnzymeSort: String, CaseIterable, Identifiable { case name = "Name", cuts = "Cut count", position = "First cut"; var id: String { rawValue } }
enum EnzymeEnds: String, CaseIterable, Identifiable { case any = "Any ends", blunt = "Blunt", five = "5′ overhang", three = "3′ overhang"; var id: String { rawValue } }
enum SiteLength: String, CaseIterable, Identifiable { case any = "Any length", four = "4 bp", five = "5 bp", six = "6 bp", sevenPlus = "7+ bp"; var id: String { rawValue } }

struct DigestsPanel: View {
    @ObservedObject var model: AppModel
    @State private var query = ""
    @State private var countChoice = "All"
    @State private var sort: EnzymeSort = .name
    @State private var ends: EnzymeEnds = .any
    @State private var siteLength: SiteLength = .any
    @State private var typeIISOnly = false
    @State private var hideIsoschizomers = false
    @State private var selectedOnly = false
    private var activeFilterCount: Int {
        [ends != .any, siteLength != .any, typeIISOnly, hideIsoschizomers].filter { $0 }.count
    }
    private var enzymes: [RestrictionEnzyme] {
        let results = model.activeRestrictionResults, selected = model.selectedEnzymes
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let exact = Int(trimmed)
        // Text that is entirely IUPAC letters also matches recognition sequences ("GAATTC").
        let motif = trimmed.uppercased()
        let isMotif = motif.count >= 3 && motif.allSatisfy { "ACGTRYSWKMBDHVN".contains($0) }
        let prototypes = RestrictionCatalog.prototypeNames
        let filtered = RestrictionCatalog.enzymes.filter { enzyme in
            let sites = results[enzyme.name] ?? []
            let count = sites.count
            if selectedOnly && !selected.contains(enzyme.name) { return false }
            switch countChoice {
            case "0": if count != 0 { return false }
            case "1": if count != 1 { return false }
            case "2": if count != 2 { return false }
            case "3+": if count < 3 { return false }
            default: break
            }
            if !trimmed.isEmpty {
                let matches = exact.map { count == $0 } ?? (enzyme.name.localizedCaseInsensitiveContains(trimmed) || (isMotif && enzyme.recognition.contains(motif)))
                if !matches { return false }
            }
            switch ends {
            case .any: break
            case .blunt: if enzyme.overhang != .blunt { return false }
            case .five: if case .fivePrime = enzyme.overhang {} else { return false }
            case .three: if case .threePrime = enzyme.overhang {} else { return false }
            }
            switch siteLength {
            case .any: break
            case .four: if enzyme.specifiedLength != 4 { return false }
            case .five: if enzyme.specifiedLength != 5 { return false }
            case .six: if enzyme.specifiedLength != 6 { return false }
            case .sevenPlus: if enzyme.specifiedLength < 7 { return false }
            }
            if typeIISOnly && !enzyme.cutsOutsideRecognition { return false }
            if hideIsoschizomers && !prototypes.contains(enzyme.name) && !selected.contains(enzyme.name) { return false }
            return model.digestRegionFilter.includes(sites, ranges: model.sequenceSelection?.ranges)
        }
        switch sort {
        case .name: return filtered
        case .cuts: return filtered.sorted { ((results[$0.name]?.count ?? 0), $0.name) < ((results[$1.name]?.count ?? 0), $1.name) }
        case .position: return filtered.sorted { ((results[$0.name]?.first?.topCut ?? Int.max), $0.name) < ((results[$1.name]?.first?.topCut ?? Int.max), $1.name) }
        }
    }
    var body: some View {
        let visible = enzymes
        VStack(spacing: 0) {
            HStack {
                Text("DIGESTS").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Text("\(model.selectedEnzymes.count) selected · \(visible.count) shown").font(.caption2).foregroundStyle(.secondary)
            }.padding(.horizontal, 12).frame(height: 32)
            TextField("Enzyme, site (GAATTC) or cut count", text: $query).textFieldStyle(.roundedBorder).controlSize(.small).padding(.horizontal, 10)
            HStack(spacing: 6) {
                Text("Cuts").font(.caption2).foregroundStyle(.secondary)
                Picker("Cuts", selection: $countChoice) {
                    ForEach(["All", "0", "1", "2", "3+"], id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().controlSize(.mini)
            }.padding(.horizontal, 10).padding(.top, 8)
            HStack(spacing: 6) {
                Menu {
                    Picker("Site length", selection: $siteLength) { ForEach(SiteLength.allCases) { Text($0.rawValue).tag($0) } }
                    Picker("Ends", selection: $ends) { ForEach(EnzymeEnds.allCases) { Text($0.rawValue).tag($0) } }
                    Toggle("Type IIS only (cuts outside site)", isOn: $typeIISOnly)
                    Toggle("Hide isoschizomers", isOn: $hideIsoschizomers)
                    Divider()
                    Button("Reset Filters") { siteLength = .any; ends = .any; typeIISOnly = false; hideIsoschizomers = false }
                } label: { Label(activeFilterCount == 0 ? "Filters" : "Filters (\(activeFilterCount))", systemImage: "line.3.horizontal.decrease.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
                Menu {
                    Picker("Sort", selection: $sort) { ForEach(EnzymeSort.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.inline)
                } label: { Label(sort.rawValue, systemImage: "arrow.up.arrow.down") }
                    .menuStyle(.borderlessButton).fixedSize()
                Spacer(minLength: 0)
                Toggle("Selected", isOn: $selectedOnly).toggleStyle(.button).controlSize(.small).help("Show selected enzymes only")
            }.font(.caption).padding(.horizontal, 10).padding(.top, 8)
            if model.sequenceSelection != nil {
                Picker("Region", selection: $model.digestRegionFilter) {
                    ForEach(CutRegionFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.controlSize(.small).padding(.horizontal, 9).padding(.top, 6)
            }
            HStack(spacing: 6) {
                Menu("Sets") {
                    ForEach(EnzymeSet.allCases, id: \.self) { set in
                        Button(set.rawValue) { model.selectedEnzymes = set.names(results: model.activeRestrictionResults); model.showCuts = true }
                    }
                }.menuStyle(.borderlessButton).fixedSize().help("Replace the selection with a built-in set")
                Spacer(minLength: 0)
                Button("Select Shown") { model.selectedEnzymes.formUnion(visible.filter { !(model.activeRestrictionResults[$0.name] ?? []).isEmpty }.map(\.name)); model.showCuts = true }
                    .disabled(visible.isEmpty).help("Add every shown enzyme that cuts this sequence")
                Button("Clear All") { model.selectedEnzymes = [] }.disabled(model.selectedEnzymes.isEmpty)
            }.controlSize(.small).padding(.horizontal, 10).padding(.vertical, 8)
            Divider()
            if model.activeRestrictionResults.isEmpty {
                ProgressView("Analyzing sites…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(visible) { enzyme in enzymeRow(enzyme) }
                    }
                }
            }
            Divider()
            Button("Run Digest") { model.runDigest() }
                .buttonStyle(.borderedProminent).controlSize(.regular)
                .disabled(model.selectedEnzymes.isEmpty || model.activeRestrictionResults.isEmpty)
                .padding(10).frame(maxWidth: .infinity)
        }.background(Color(nsColor: .controlBackgroundColor))
    }
    @ViewBuilder private func enzymeRow(_ enzyme: RestrictionEnzyme) -> some View {
        let sites = model.activeRestrictionResults[enzyme.name] ?? []
        let chosen = model.selectedEnzymes.contains(enzyme.name)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    if chosen { model.selectedEnzymes.remove(enzyme.name) } else { model.selectedEnzymes.insert(enzyme.name); model.showCuts = true }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: chosen ? "checkmark.circle.fill" : "circle").foregroundStyle(chosen ? Color.accentColor : Color.secondary)
                        Text(enzyme.name).font(.system(size: 12, weight: sites.count == 1 ? .bold : .medium))
                        Spacer(minLength: 2)
                        Text(enzyme.recognition).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                        Text("\(sites.count)").font(.system(size: 11, design: .monospaced)).frame(minWidth: 22, alignment: .trailing)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if chosen && sites.count > 1 {
                    Button { step(enzyme, sites: sites, by: -1) } label: { Image(systemName: "chevron.left") }.buttonStyle(.borderless).help("Previous \(enzyme.name) site")
                    Button { step(enzyme, sites: sites, by: 1) } label: { Image(systemName: "chevron.right") }.buttonStyle(.borderless).help("Next \(enzyme.name) site")
                }
            }.padding(.horizontal, 10).frame(height: 29)
            if chosen && !sites.isEmpty {
                LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sites) { site in
                    Button { choose(site) } label: {
                        HStack {
                            Text("\(site.cutLabel(length: model.active?.summary.length ?? 0, topology: model.active?.topology ?? .linear)) · \(site.strand == .forward ? "+" : "−")")
                            Spacer()
                            Image(systemName: "arrow.up.left")
                        }.font(.system(size: 11, design: .monospaced)).foregroundStyle(site.id == model.selectedSite?.id ? Color.orange : Color.secondary)
                            .padding(.leading, 34).padding(.trailing, 10).frame(height: 22).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                }
            }
        }
    }
    private func choose(_ site: RestrictionSite) {
        model.selectedSite = site
        if let length = model.active?.summary.length, length > 0 {
            let base = min(length - 1, site.topCut)
            model.selectedBases = base..<(base + 1)
        }
    }
    private func step(_ enzyme: RestrictionEnzyme, sites: [RestrictionSite], by offset: Int) {
        let current = sites.firstIndex { $0.id == model.selectedSite?.id }
        guard let next = MotifResults.cycle(current, by: offset, count: sites.count) else { return }
        choose(sites[next])
    }
}

struct DigestWorkspaceView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { model.digestWorkspace = false } label: { Label("Back to Map", systemImage: "chevron.left") }.controlSize(.small)
                Spacer()
                Picker("Result", selection: Binding(get: { model.gelVisible }, set: { model.gelVisible = $0; if $0 { model.seedGelLanes() } })) {
                    Text("Fragments").tag(false); Text("Virtual Gel").tag(true)
                }.pickerStyle(.segmented).frame(width: 220).controlSize(.small)
                Spacer()
            }.padding(.horizontal, 12).frame(height: 39)
            Divider()
            if let result = model.digestResult {
                if model.gelVisible { VirtualGelWorkspace(model: model) }
                else { fragments(result) }
            }
        }
    }
    private func fragments(_ result: DigestResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Virtual digest · \(result.enzymes.map(\.name).joined(separator: " + "))").font(.headline)
            Text("\(result.cuts.count) recognition events · \(Set(result.cuts.map(\.topCut)).count) distinct cut bonds · \(result.fragments.count) fragments")
                .font(.caption).foregroundStyle(.secondary)
            GeometryReader { geo in
                Canvas { context, size in
                    let width = max(1, size.width - 20)
                    for fragment in result.fragments {
                        let spans: [Range<Int>]
                        if fragment.length == result.length { spans = [0..<result.length] }
                        else if fragment.wrapsOrigin { spans = [fragment.start..<result.length, 0..<fragment.end] }
                        else { spans = [fragment.start..<fragment.end] }
                        for span in spans where !span.isEmpty {
                            let x = 10 + width * Double(span.lowerBound) / Double(result.length)
                            let w = width * Double(span.count) / Double(result.length)
                            let rect = CGRect(x: x, y: 9, width: max(2, w), height: 20)
                            context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(.teal.opacity(0.5)))
                        }
                    }
                }
            }.frame(height: 39)
            HStack {
                Text("Fragment").frame(width: 70, alignment: .leading)
                Text("Size").frame(width: 90, alignment: .trailing)
                Text("Coordinates").frame(maxWidth: .infinity, alignment: .leading)
                Text("Ends").frame(width: 230, alignment: .leading)
            }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(result.fragments) { fragment in
                        Button { model.selectFragment(fragment) } label: {
                            HStack {
                                Text("\(fragment.id + 1)").frame(width: 70, alignment: .leading)
                                Text("\(fragment.length.formatted()) bp").frame(width: 90, alignment: .trailing)
                                Text("\(fragment.start + 1) → \(fragment.end == 0 ? result.length : fragment.end)\(fragment.wrapsOrigin ? " · wraps" : "")")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text("\(endText(fragment.left, result: result)) | \(endText(fragment.right, result: result))")
                                    .frame(width: 230, alignment: .leading).lineLimit(1)
                            }.font(.system(size: 11, design: .monospaced)).padding(.vertical, 5)
                                .help("Left: \(fragment.leftEnd)\(endSequence(fragment.left, result: result).map { " 5′-\($0)-3′" } ?? ""); right: \(fragment.rightEnd)\(endSequence(fragment.right, result: result).map { " 5′-\($0)-3′" } ?? "")")
                        }.buttonStyle(.plain)
                        Divider()
                    }
                }
            }
            Spacer(minLength: 0)
        }.padding(17)
    }
    /// The single-stranded end left by one cut bond, or nil for native, blunt or mixed ends.
    private func endSequence(_ sites: [RestrictionSite], result: DigestResult) -> String? {
        guard let first = sites.first, sites.allSatisfy({ $0.bottomCut == first.bottomCut }) else { return nil }
        let overhang = first.overhangSequence(model.sequenceBytes, topology: result.topology)
        return overhang.isEmpty ? nil : overhang
    }
    private func endText(_ sites: [RestrictionSite], result: DigestResult) -> String {
        guard !sites.isEmpty else { return "native" }
        let names = Array(Set(sites.map(\.enzyme.name))).sorted().joined(separator: ",")
        if sites.contains(where: { $0.bottomCut != sites[0].bottomCut }) { return names + " mixed" }
        return names + (endSequence(sites, result: result).map { " \($0)" } ?? " blunt")
    }
}
