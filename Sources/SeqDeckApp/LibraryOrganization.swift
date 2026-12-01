import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SeqDeckCore

/// What the library search field matches.
enum LibrarySearchScope: String, CaseIterable, Identifiable {
    case names = "Names & Features", allText = "All Text", sequence = "DNA Sequence"
    var id: String { rawValue }
}

/// The library search field read as a DNA query.
enum SequenceSearchInput: Equatable {
    case inactive, tooShort(Int), invalid(String), ready([UInt8])
}

extension AppModel {
    static let minimumLibraryMotif = 6

    // MARK: Query
    /// The current location, scope and filters as one repository query. Global search
    /// (⌘K) covers every live record; the DNA scope adds no text clause.
    var libraryQuery: LibraryQuery {
        var query = LibraryQuery()
        if !globalSearch {
            switch location {
            case "all": break
            case "root": query.rootOnly = true
            case "trash": query.trash = true
            case "favorites": query.ids = favorites
            case Self.scratchpadLocation: query.scratchpad = .only
            default: query.folderID = location; query.includeSubfolders = includeSubfolders
            }
        }
        if searchScope != .sequence { query.text = search; query.allText = searchScope == .allText }
        libraryFilters.apply(to: &query)
        return query
    }

    /// Everything that changes the listing; ContentView debounces refreshes on it.
    var libraryRefreshKey: String {
        "\(location)|\(search)|\(globalSearch)|\(searchScope.rawValue)|\(sequenceSearchIUPAC)|\(sequenceSearchStrands.rawValue)|\(includeSubfolders)|\(libraryFilters)"
    }

    var sequenceSearchInput: SequenceSearchInput {
        guard searchScope == .sequence else { return .inactive }
        var text = search
        // A pasted FASTA record searches its sequence, not its header line (as Find does).
        if text.hasPrefix(">") { text = text.firstIndex(of: "\n").map { String(text[text.index(after: $0)...]) } ?? "" }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return search.isEmpty ? .inactive : .tooShort(0) }
        do {
            let pattern = try DNAAlphabet.normalizeMotif(text)
            return pattern.count < Self.minimumLibraryMotif ? .tooShort(pattern.count) : .ready(pattern)
        } catch { return .invalid(error.localizedDescription) }
    }

    var sequenceSearchOptions: PatternOptions { PatternOptions(iupac: sequenceSearchIUPAC, strands: sequenceSearchStrands) }

    var searchPlaceholder: String {
        switch searchScope {
        case .names: return globalSearch ? "Search all sequences (⌘K)" : "Search this location (⇧⌘F)"
        case .allText: return globalSearch ? "Search all text in all sequences" : "Search all text in this location"
        case .sequence: return globalSearch ? "Search DNA in all sequences" : "Search DNA in this location"
        }
    }

    func showListing(_ records: [RecordSummary]) {
        sequenceSearchRunning = false
        sequenceSearchFailure = nil
        if !sequenceMatches.isEmpty { sequenceMatches = [:] }
        self.records = sortSummaries(records)
        selection.formIntersection(Set(records.map(\.id)))
    }

    /// DNA scope: one cancellable scan of the listed records' stored DNA. The current
    /// list stays until results arrive; a newer refresh cancels this one.
    func startSequenceSearch(_ pattern: [UInt8], in query: LibraryQuery) {
        guard let repository else { return }
        let options = sequenceSearchOptions, token = UUID(), refreshKey = libraryRefreshKey
        sequenceSearchToken = token
        sequenceSearchRunning = true
        sequenceSearchFailure = nil
        sequenceSearchTask = Task { [weak self] in
            let result: Result<[LibrarySequenceMatch], Error>
            do { result = .success(try await repository.searchLibrarySequence(pattern, options: options, in: query)) }
            catch is CancellationError {
                // A refresh that then fails must not leave the spinner running.
                if self?.sequenceSearchToken == token { self?.sequenceSearchRunning = false }
                return
            }
            catch { result = .failure(error) }
            guard !Task.isCancelled, let self, self.sequenceSearchToken == token, self.libraryRefreshKey == refreshKey else { return }
            self.sequenceSearchRunning = false
            self.sequenceSearchTask = nil
            switch result {
            case .success(let matches):
                self.sequenceMatches = Dictionary(matches.map { ($0.id, $0.hits) }, uniquingKeysWith: { first, _ in first })
                self.records = self.sortSummaries(matches.map(\.summary))
                self.selection.formIntersection(Set(self.records.map(\.id)))
            case .failure(let error):
                self.sequenceMatches = [:]; self.records = []; self.selection = []
                self.sequenceSearchFailure = error.localizedDescription
            }
        }
    }

    /// Opening a record listed by a DNA search fills Find in Sequence with the query, so
    /// its hits are highlighted. Once per record and query; focus stays where it was.
    func prefillFindFromLibrarySearch() {
        guard case .ready = sequenceSearchInput, let record = active, sequenceMatches[record.id] != nil else { return }
        let options = sequenceSearchOptions
        let key = "\(search)|\(options.iupac)|\(options.strands.rawValue)"
        guard findPrefills[record.id] != key else { return }
        findPrefills[record.id] = key
        updateInspection {
            $0.motif.visible = true; $0.motif.mode = .dna; $0.motif.options = options; $0.motif.withinSelection = nil
        }
        setMotifQuery(search, force: true)
    }

    // MARK: Favorites
    var selectionIsFavorite: Bool { !selection.isEmpty && selection.isSubset(of: favorites) }

    func toggleFavorites(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        library.toggleFavorites(ids)
    }

    /// Records dropped on Favorites become favorites; nothing moves.
    func handleFavoriteDrop(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier("public.file-url") }
        let acceptedFiles = !files.isEmpty && handleDrop(files, on: .folder(nil))
        let strings = providers.filter { $0.canLoadObject(ofClass: NSString.self) && !$0.hasItemConformingToTypeIdentifier("public.file-url") }
        guard canMutate, !strings.isEmpty else { return acceptedFiles }
        Task { @MainActor in
            var ids = Set<String>()
            for provider in strings {
                if let text = try? await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<String?, Error>) in
                    _ = provider.loadObject(ofClass: NSString.self) { object, error in
                        if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: object as? String) }
                    }
                }), text.hasPrefix(LibraryPayload.record) { ids.insert(String(text.dropFirst(LibraryPayload.record.count))) }
            }
            let added = ids.subtracting(favorites)
            if !added.isEmpty { toggleFavorites(added) }
        }
        return true
    }

    // MARK: Empty listing
    var libraryEmptyMessage: (title: String, detail: String?) {
        switch sequenceSearchInput {
        case .tooShort(let count): return ("Enter at least \(Self.minimumLibraryMotif) bases", count > 0 ? "\(count) so far. IUPAC letters; spaces are ignored." : nil)
        case .invalid(let message): return ("Not a DNA sequence", message)
        case .ready: return sequenceSearchRunning ? ("Searching DNA…", nil) : (sequenceSearchFailure.map { ("DNA search failed", $0) } ?? ("No sequences contain this DNA", libraryFilters.isActive ? "Filters also apply." : nil))
        case .inactive: break
        }
        if !search.isEmpty { return ("No matching sequences", withScratchpadHint(libraryFilters.isActive ? "Filters also apply." : nil)) }
        if libraryFilters.isActive { return ("No sequences match the filters", nil) }
        if inTrash { return ("Trash is empty", nil) }
        if location == "favorites" && !globalSearch { return ("No favorites yet", "Click a star in the list, or drag sequences here.") }
        if inScratchpad { return ("The Scratchpad is empty", "Import or paste into the Scratchpad for disposable sequences. They are real, versioned records that All Sequences and search leave out; Discard Scratchpad moves them to Trash.") }
        return ("No sequences here", ["all", "root"].contains(location) ? withScratchpadHint(nil) : nil)
    }
}

// MARK: - Views

/// The scope menu at the start of the library search field.
struct LibrarySearchScopeMenu: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Menu {
            Picker("Search", selection: $model.searchScope) {
                ForEach(LibrarySearchScope.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.inline)
            Section("DNA Sequence Options") {
                Toggle("IUPAC Codes Match Their Bases", isOn: $model.sequenceSearchIUPAC)
                Picker("Strands", selection: $model.sequenceSearchStrands) {
                    ForEach(StrandScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }.disabled(model.searchScope != .sequence)
        } label: {
            Image(systemName: model.searchScope == .allText ? "text.magnifyingglass" : "magnifyingglass")
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
        .help("Search: \(model.searchScope.rawValue)")
    }
}

/// Header controls beside the location scope: subfolders and the filter popover.
struct LibraryFilterControls: View {
    @ObservedObject var model: AppModel
    @State private var showFilters = false
    var body: some View {
        HStack(spacing: 8) {
            if !model.globalSearch && model.folderID != nil {
                Toggle("Include Subfolders", isOn: $model.includeSubfolders)
                    .toggleStyle(.checkbox).controlSize(.small).help("Also list sequences in folders nested inside this one")
            }
            Button { showFilters.toggle() } label: {
                Image(systemName: model.libraryFilters.isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .foregroundStyle(model.libraryFilters.isActive ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.borderless).help(model.libraryFilters.isActive ? "Filters: " + model.libraryFilters.summary.joined(separator: " · ") : "Filter by topology, length, feature type or date")
            .popover(isPresented: $showFilters, arrowEdge: .bottom) { LibraryFilterForm(model: model) }
        }
    }
}

/// A second header line: DNA search progress and hints, and active filters with Clear.
struct LibraryStatusRow: View {
    @ObservedObject var model: AppModel
    static func visible(_ model: AppModel) -> Bool { model.libraryFilters.isActive || model.sequenceSearchInput != .inactive }
    var body: some View {
        HStack(spacing: 8) {
            switch model.sequenceSearchInput {
            case .tooShort(let count):
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                Text("DNA search needs at least \(AppModel.minimumLibraryMotif) bases" + (count > 0 ? " (\(count) so far)" : ""))
            case .invalid(let message):
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(message).lineLimit(1).help(message)
            case .ready(let pattern):
                if model.sequenceSearchRunning { ProgressView().controlSize(.mini); Text("Searching DNA…") }
                else if let failure = model.sequenceSearchFailure { Text(failure).foregroundStyle(.red).lineLimit(1).help(failure) }
                else {
                    let options = model.sequenceSearchOptions
                    Text("\(pattern.count) bp · \(options.iupac ? "IUPAC" : "exact") · \(options.strands.rawValue.lowercased()) · \(model.records.count.formatted()) sequence\(model.records.count == 1 ? "" : "s") match")
                }
            case .inactive: EmptyView()
            }
            Spacer(minLength: 8)
            if model.libraryFilters.isActive {
                Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(Color.accentColor)
                Text(model.libraryFilters.summary.joined(separator: " · ")).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(model.libraryFilters.lengthConflict ? Color.red : Color.primary)
                    .help(model.libraryFilters.lengthConflict ? "The minimum length is above the maximum, so nothing can match." : model.libraryFilters.summary.joined(separator: " · "))
                Button("Clear") { model.libraryFilters = LibraryFilters() }.controlSize(.small)
            }
        }
        .font(.system(size: 11)).foregroundStyle(.secondary)
        .padding(.horizontal, 12).frame(height: 24)
    }
}

/// Filter popover. Filters are session state and narrow every location and search.
struct LibraryFilterForm: View {
    @ObservedObject var model: AppModel
    @State private var featureTypes: [String] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Picker("Topology", selection: $model.libraryFilters.topology) {
                    Text("Any").tag(Topology?.none)
                    Divider()
                    Text("Circular").tag(Topology?.some(.circular))
                    Text("Linear").tag(Topology?.some(.linear))
                    Text("Unknown").tag(Topology?.some(.unknown))
                }
                LabeledContent("Length") {
                    HStack(spacing: 6) {
                        TextField("Min", value: $model.libraryFilters.minimumLength, format: .number).frame(width: 78)
                        Text("–")
                        TextField("Max", value: $model.libraryFilters.maximumLength, format: .number).frame(width: 78)
                        Text("bp").foregroundStyle(.secondary)
                    }.textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.trailing)
                }
                Picker("Feature Type", selection: $model.libraryFilters.featureType) {
                    Text("Any").tag(String?.none)
                    Divider()
                    ForEach(shownTypes, id: \.self) { Text($0).tag(String?.some($0)) }
                }
                Picker("Modified", selection: $model.libraryFilters.modified) {
                    ForEach(LibraryFilters.Modified.allCases) { Text($0.rawValue).tag($0) }
                }
            }.formStyle(.grouped).scrollDisabled(true)
            HStack {
                if model.libraryFilters.lengthConflict {
                    Text("Minimum is above maximum").font(.caption).foregroundStyle(.red)
                } else {
                    Text("Filters apply to every location and search.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Clear Filters") { model.libraryFilters = LibraryFilters() }.disabled(!model.libraryFilters.isActive)
            }.padding(.horizontal, 20).padding(.bottom, 14)
        }
        .frame(width: 360)
        .task { featureTypes = (try? await model.repository?.featureTypes()) ?? [] }
    }
    /// Keeps a chosen type listed even if no live record has it any more.
    private var shownTypes: [String] {
        guard let chosen = model.libraryFilters.featureType, !featureTypes.contains(chosen) else { return featureTypes }
        return featureTypes + [chosen]
    }
}

/// The library table's star: a per-library favorite, never repository data. Value-based,
/// so table cells do not each observe the model.
struct FavoriteStar: View {
    let on: Bool
    let toggle: () -> Void
    var body: some View {
        Button(action: toggle) {
            Image(systemName: on ? "star.fill" : "star").foregroundStyle(on ? Color.yellow : Color.secondary.opacity(0.45))
        }
        .buttonStyle(.borderless).help(on ? "Remove from Favorites" : "Add to Favorites")
        .accessibilityLabel(on ? "Remove from Favorites" : "Add to Favorites")
    }
}

/// Hit count beside a record found by a DNA search.
struct SequenceHitBadge: View {
    let hits: Int
    var body: some View {
        Text("\(hits.formatted()) hit\(hits == 1 ? "" : "s")")
            .font(.system(size: 10, weight: .medium)).monospacedDigit().foregroundStyle(.teal)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Color.teal.opacity(0.14), in: Capsule())
            .help("\(hits.formatted()) DNA match\(hits == 1 ? "" : "es"). Opening it fills Find in Sequence.")
    }
}

/// The empty-table message for the current location, search and filters.
struct LibraryEmptyState: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let message = model.libraryEmptyMessage
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                if model.sequenceSearchRunning { ProgressView().controlSize(.small) }
                Text(message.title).font(.headline)
            }
            if let detail = message.detail { Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) }
            if model.search.isEmpty && !model.inTrash && !model.libraryFilters.isActive && model.location != "favorites" {
                Button("Import Sequences…") { model.importFiles() }.disabled(!model.canMutate)
            } else if model.libraryFilters.isActive {
                Button("Clear Filters") { model.libraryFilters = LibraryFilters() }
            }
        }.padding().frame(maxWidth: 320).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
}
