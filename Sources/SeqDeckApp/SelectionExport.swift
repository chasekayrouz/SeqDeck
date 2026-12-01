import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SeqDeckCore

// Edit ▸ Copy As, the canvas and map context
// menus, and Repository ▸ Export Selection…. Everything reads the stored record; nothing
// here writes to the repository.

/// A Copy As format for the current sequence selection.
enum SelectionCopyFormat: Equatable {
    case fasta(reverseComplement: Bool), location, protein, proteinFASTA, richText
}

/// What the current selection can be copied or exported as. Region formats need one
/// continuous region, which may cross the origin of circular DNA only. A selected CDS
/// translates from its own location; any other region reads frame +1 of the selection,
/// on the bottom strand for a reverse-strand feature.
struct SelectionCopyAvailability {
    let region: SequenceRegion?
    let feature: SequenceFeature?
    /// Why region formats are unavailable (no selection, several pieces, linear origin).
    let reason: String?
    let length: Int

    init(selection: SequenceSelection?, feature lookup: (String) -> SequenceFeature?, length: Int, circular: Bool) {
        self.length = length
        if case .feature(let id) = selection?.source { feature = lookup(id) } else { feature = nil }
        guard let selection, !selection.ranges.isEmpty else { region = nil; reason = "Select bases or a feature first."; return }
        if let unavailable = selection.copyUnavailable { region = nil; reason = unavailable; return }
        guard let candidate = selection.region else { region = nil; reason = "The selection has several pieces. Select one continuous region."; return }
        guard (try? RegionExport.locationString(region: candidate, length: length, topology: circular ? .circular : .linear)) != nil else {
            region = nil; reason = "Only circular DNA can be selected across the origin."; return
        }
        region = candidate; reason = nil
    }

    var cds: SequenceFeature? { feature?.type == "CDS" ? feature : nil }
    /// A non-CDS selection translates the bottom strand only for a reverse-strand feature.
    var reverse: Bool {
        guard let segments = feature?.location.segments, !segments.isEmpty else { return false }
        return segments.allSatisfy { $0.strand == .reverse }
    }
    var any: Bool { feature != nil || region != nil }
    func enabled(_ format: SelectionCopyFormat) -> Bool {
        switch format {
        case .fasta, .richText: return region != nil
        case .location: return feature != nil || region != nil
        case .protein, .proteinFASTA: return cds.map { $0.location.canTranslate } ?? ((region?.count ?? 0) >= 3)
        }
    }
    var exportable: Bool { region != nil }
    /// Names the protein a Copy Protein item copies.
    var proteinTitle: String {
        if let cds { return "Protein of CDS “\(cds.displayLabel)”" }
        return reverse ? "Protein, Bottom Strand (Frame −1)" : "Protein, Top Strand (Frame +1)"
    }
}

extension SelectionCopyAvailability {
    /// A right-clicked feature, which the click also selects.
    init(feature: SequenceFeature, length: Int, circular: Bool) {
        self.init(selection: SequenceSelection(feature: feature, length: length, circular: circular), feature: { $0 == feature.id ? feature : nil },
                  length: length, circular: circular)
    }
    @MainActor init(model: AppModel) {
        let record = model.active
        self.init(selection: model.sequenceSelection, feature: { id in record?.features.first { $0.id == id } },
                  length: record?.summary.length ?? 0, circular: record?.topology == .circular)
    }
}

/// Copy As and Export Selection… entries for the native canvas and map context menus,
/// grouped so the existing menus keep their shape.
enum SelectionExportMenu {
    @MainActor static func add(to menu: NSMenu, _ availability: SelectionCopyAvailability, perform: @escaping (CanvasAction) -> Void) {
        let submenu = NSMenu(title: "Copy As")
        func add(_ title: String, _ format: SelectionCopyFormat) {
            let item = ClosureMenuItem(title: title) { perform(.copyAs(format)) }
            item.isEnabled = availability.enabled(format)
            submenu.addItem(item)
        }
        for (title, format) in SelectionCopyMenu.entries(availability) { add(title, format) }
        submenu.autoenablesItems = false
        let parent = NSMenuItem(title: "Copy As", action: nil, keyEquivalent: "")
        parent.submenu = submenu
        parent.isEnabled = availability.any
        menu.addItem(parent)
        let export = ClosureMenuItem(title: "Export Selection…") { perform(.exportSelection) }
        export.isEnabled = availability.exportable
        menu.addItem(export)
    }
}

/// Context menus auto-enable their items; keep the enabled state each item was built with.
extension ClosureMenuItem: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { menuItem.isEnabled }
}

/// Edit ▸ Copy As.
struct SelectionCopyMenu: View {
    @ObservedObject var model: AppModel
    static func entries(_ availability: SelectionCopyAvailability) -> [(String, SelectionCopyFormat)] {
        [("FASTA", .fasta(reverseComplement: false)), ("FASTA, Reverse Complement", .fasta(reverseComplement: true)),
         ("Location", .location), (availability.proteinTitle, .protein), ("Protein FASTA", .proteinFASTA), ("Rich Text", .richText)]
    }
    var body: some View {
        let availability = SelectionCopyAvailability(model: model)
        Menu("Copy As") {
            ForEach(Array(Self.entries(availability).enumerated()), id: \.offset) { index, entry in
                let button = Button(entry.0) { model.copySelection(as: entry.1) }.disabled(!availability.enabled(entry.1) || !model.selectionCopyAllowed)
                if index == 0 { button.keyboardShortcut("c", modifiers: [.command, .option]) } else { button }
            }
        }.disabled(!availability.any)
    }
}

/// Repository ▸ Export Selection….
struct SelectionExportMenuItems: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Button("Export Selection…") { model.promptSelectionExport() }
            .disabled(!SelectionCopyAvailability(model: model).exportable || model.exportBlocker != nil)
    }
}

extension AppModel {
    /// Selection commands defer to sheets and modal panels, like Copy.
    var selectionCopyAllowed: Bool { NSApp.modalWindow == nil && !comparisonVisible && !digestWorkspace }

    func copySelection(as format: SelectionCopyFormat) {
        guard let record = active else { return }
        let availability = SelectionCopyAvailability(model: self)
        guard availability.enabled(format) else { message = availability.reason ?? "Nothing to copy"; NSSound.beep(); return }
        do {
            switch format {
            case .fasta(let reverse):
                guard let region = availability.region else { return }
                let data = try RegionExport.fasta(record, region: region, reverseComplement: reverse)
                setPasteboard(String(decoding: data, as: UTF8.self))
                message = "Copied \(region.count.formatted()) bp as FASTA" + (reverse ? " (reverse complement)" : "")
            case .location:
                if let feature = availability.feature {
                    setPasteboard(feature.rawLocation)
                    message = "Copied location of \(feature.displayLabel): \(feature.rawLocation)"
                } else if let region = availability.region {
                    let text = try RegionExport.locationString(region: region, length: record.summary.length, topology: record.topology)
                    setPasteboard(text)
                    message = "Copied location \(text)"
                }
            case .protein, .proteinFASTA:
                let fasta = format == .proteinFASTA
                if let cds = availability.cds {
                    let protein = try RegionExport.protein(feature: cds, in: record)
                    setPasteboard(fasta ? String(decoding: try RegionExport.proteinFASTA(feature: cds, in: record), as: UTF8.self) : protein)
                    message = "Copied \(protein.count.formatted())-residue DNA-derived translation of CDS \(cds.displayLabel)" + (fasta ? " as FASTA" : "")
                } else if let region = availability.region {
                    let reverse = availability.reverse
                    let protein = try RegionExport.protein(record, region: region, frame: 0, reverse: reverse)
                    setPasteboard(fasta ? String(decoding: try RegionExport.proteinFASTA(record, region: region, frame: 0, reverse: reverse), as: UTF8.self) : protein)
                    message = "Copied \(protein.count.formatted()) residues · \(reverse ? "bottom strand, frame −1" : "top strand, frame +1") of the selection · standard code"
                        + (fasta ? " · FASTA" : "")
                }
            case .richText:
                guard let region = availability.region else { return }
                copyRichText(record, region: region)
            }
        } catch { message = error.localizedDescription; NSSound.beep() }
    }

    private func setPasteboard(_ text: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }

    /// Builds RTF off the main thread; a newer copy supersedes a slower earlier one.
    private func copyRichText(_ record: DNARecord, region: SequenceRegion) {
        guard region.count <= SelectionRichText.limit else {
            message = "Rich text is limited to \(SelectionRichText.limit.formatted()) bp. Use Copy or Copy As ▸ FASTA instead."; NSSound.beep(); return
        }
        let hidden = hiddenFeatureIDs(for: record, hiddenTypes: ViewSetting.types(UserDefaults.standard.string(forKey: ViewSetting.hiddenTypes) ?? ViewSetting.defaultHiddenTypes),
                                      showFeatures: UserDefaults.standard.object(forKey: ViewSetting.showFeatures) as? Bool ?? true)
        let ranges = region.ranges
        let shown = record.features.filter { feature in
            !hidden.contains(feature.id) && feature.location.segments.contains { segment in ranges.contains { $0.overlaps(segment.range) } }
        }
        let paints = shown.map { feature -> SelectionRichText.Paint in
            let strand = feature.location.segments.allSatisfy { $0.strand == .reverse } ? Strand.reverse : .forward
            return SelectionRichText.Paint(label: feature.displayLabel, type: feature.type, ranges: feature.location.segments.map(\.range),
                                           hex: FeatureColors.hex(VisualizationStyle.color(feature, type: feature.type, dark: false, strand: strand)) ?? "#B09CBF")
        }
        let location = (try? RegionExport.locationString(region: region, length: record.summary.length, topology: record.topology)) ?? ""
        let header = "\(record.summary.name) · \(location) · \(region.count.formatted()) bp"
        let bytes = sequenceBytes, token = UUID()
        richTextToken = token
        message = "Preparing rich text…"
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = SelectionRichText.make(bases: bytes, ranges: region.ranges, paints: paints, header: header)
            await MainActor.run { [weak self] in
                guard let self, self.richTextToken == token else { return }
                guard let result else { self.message = "Rich text could not be created"; NSSound.beep(); return }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.declareTypes([.rtf, .string], owner: nil)
                pasteboard.setData(result.rtf, forType: .rtf)
                pasteboard.setString(result.plain, forType: .string)
                self.message = "Copied \(region.count.formatted()) bp as rich text" + (result.colored > 0 ? " with \(result.colored) feature color\(result.colored == 1 ? "" : "s")" : "")
            }
        }
    }

    /// Repository ▸ Export Selection…: FASTA or a clipped GenBank region. Features that
    /// cannot be clipped are listed in the save panel before anything is written.
    func promptSelectionExport() {
        guard let record = active else { return }
        let availability = SelectionCopyAvailability(model: self)
        guard let region = availability.region else { message = availability.reason ?? "Nothing to export"; NSSound.beep(); return }
        guard exportAllowed("Export Selection") else { return }
        Task {
            // Save appears only on this window, and not at all if it closed while the region was prepared.
            guard let options = await prepareSelectionExport(record, region: region), let window = nativeWindow, exportAllowed("Export Selection") else { return }
            // Unfinished from Save on, so the window stays open and quit waits until the file is published.
            selectionExports += 1
            defer { selectionExports -= 1 }
            let panel = NSSavePanel()
            panel.title = "Export Selection"
            panel.prompt = "Export"
            panel.message = "Exports \(options.location) of ‘\(record.summary.name)’ as a new linear sequence. The library is not changed."
            panel.nameFieldStringValue = options.filename
            panel.allowedContentTypes = [options.contentType]
            panel.isExtensionHidden = false
            let accessory = NSHostingView(rootView: SelectionExportAccessory(options: options))
            accessory.frame.size = accessory.fittingSize
            panel.accessoryView = accessory
            options.changed = { [weak panel, weak accessory, weak options] in
                guard let panel, let options else { return }
                panel.allowedContentTypes = [options.contentType]
                let stem = (panel.nameFieldStringValue as NSString).deletingPathExtension
                panel.nameFieldStringValue = stem + "." + options.format.fileExtension
                if let accessory { accessory.frame.size = accessory.fittingSize }
            }
            let response: NSApplication.ModalResponse
            if window.attachedSheet == nil { response = await panel.beginSheetModal(for: window) } else { response = panel.runModal() }
            guard response == .OK, let url = panel.url else { return }
            await exportSelection(options, to: url)
        }
    }

    /// The region clipped off the main actor, or nil if that failed or this window closed meanwhile.
    func prepareSelectionExport(_ record: DNARecord, region: SequenceRegion) async -> SelectionExportOptions? {
        // Decision 13: a region of DNA changed since import is labelled "derived from" its accession.
        // The identity is that of the captured version, whatever the head is by now.
        guard let repository else { return nil }
        let identity: GenBankIdentity
        do { identity = try await repository.genBankIdentity(of: record) } catch { self.error = error.localizedDescription; return nil }
        let clipped = await Task.detached(priority: .userInitiated) { Result { try RegionExport.clip(record, region: region, identity: identity) } }.value
        guard windowIsOpen else { return nil }
        return SelectionExportOptions(record: record, region: region, clipped: clipped)
    }

    func exportSelection(_ options: SelectionExportOptions, to url: URL,
                         write: @escaping @Sendable (Data, URL, URL) async throws -> Void = { try SafeExport.write($0, to: $1, protecting: $2) }) async {
        // A closed window's model is out of quit's sight, so its export never starts.
        guard windowIsOpen, exportAllowed("Export Selection", saving: true) else { return }
        let protected = libraryDirectory, format = options.format, reverse = options.reverseComplement
        let record = options.record, region = options.region, clipped = options.clipped
        // Unfinished work from before the writer starts until it publishes or fails, so quit and window closing wait.
        selectionExports += 1
        defer { selectionExports -= 1 }
        let outcome = await Task.detached(priority: .userInitiated) { () async -> Result<Void, Error> in
            do {
                let data: Data
                switch format {
                case .genbank: data = try clipped.get().genbank()
                case .fasta: data = try RegionExport.fasta(record, region: region, reverseComplement: reverse)
                }
                try await write(data, url, protected)
                return .success(())
            } catch { return .failure(error) }
        }.value
        switch outcome {
        case .success:
            let excluded = format == .genbank ? options.excluded.count : 0
            message = "Exported \(options.location) of \(record.summary.name) as \(format == .genbank ? "GenBank" : "FASTA")"
                + (excluded > 0 ? " · \(excluded) feature\(excluded == 1 ? "" : "s") left out (listed before saving)" : "")
        case .failure(let error): self.error = error.localizedDescription
        }
    }
}

/// Save-panel options for Export Selection….
@MainActor final class SelectionExportOptions: ObservableObject {
    enum Format: String, CaseIterable, Identifiable {
        case genbank = "GenBank", fasta = "FASTA"
        var id: String { rawValue }
        var fileExtension: String { self == .genbank ? "gb" : "fasta" }
    }
    let record: DNARecord
    let region: SequenceRegion
    let clipped: Result<RegionRecord, Error>
    let location: String
    @Published var format = Format.genbank { didSet { changed?() } }
    @Published var reverseComplement = false
    var changed: (() -> Void)?

    init(record: DNARecord, region: SequenceRegion, clipped: Result<RegionRecord, Error>) {
        self.record = record; self.region = region; self.clipped = clipped
        location = (try? RegionExport.locationString(region: region, length: record.summary.length, topology: record.topology)) ?? ""
        // A region that cannot be clipped can still be saved as FASTA.
        if case .failure = clipped { format = .fasta }
    }
    var excluded: [ExcludedFeature] { (try? clipped.get().excluded) ?? [] }
    var kept: [SequenceFeature] { (try? clipped.get().record.features) ?? [] }
    var contentType: UTType { UTType(filenameExtension: format.fileExtension) ?? .data }
    /// `<record> 1201-2400.gb`, one-based; an origin-crossing region reads `5801-90`.
    var filename: String {
        LibraryExportNames.safe("\(record.summary.name) \(region.start + 1)-\(region.endInclusive + 1)") + "." + format.fileExtension
    }
}

struct SelectionExportAccessory: View {
    @ObservedObject var options: SelectionExportOptions
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Format:", selection: $options.format) {
                Text("GenBank (clipped features)").tag(SelectionExportOptions.Format.genbank)
                Text("FASTA").tag(SelectionExportOptions.Format.fasta)
            }.fixedSize()
            switch options.format {
            case .fasta:
                Toggle("Reverse complement", isOn: $options.reverseComplement)
                Text("The selected bases from the stored sequence.").font(.caption).foregroundStyle(.secondary)
            case .genbank: genbankSummary
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12).frame(width: 460, alignment: .leading)
    }

    @ViewBuilder private var genbankSummary: some View {
        switch options.clipped {
        case .failure(let error):
            Label(error.localizedDescription, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
        case .success:
            let kept = options.kept.count, excluded = options.excluded
            Text("A new linear record with \(kept) feature\(kept == 1 ? "" : "s"). Features crossing the selection ends are truncated, marked partial (< or >) and noted with their original location; a clipped CDS keeps its reading frame.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !excluded.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Label("\(excluded.count) overlapping feature\(excluded.count == 1 ? " is" : "s are") left out:", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(excluded.enumerated()), id: \.offset) { _, feature in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("\(feature.label) · \(feature.type) · \(feature.location)").font(.caption).lineLimit(1).truncationMode(.middle)
                                    Text(feature.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: min(130, CGFloat(excluded.count) * 44))
                }
            }
        }
    }
}

/// Styled RTF for Copy As ▸ Rich Text: monospaced bases with feature colors as backgrounds
/// (an overlapping second feature underlines in its color), a header and a color key.
enum SelectionRichText {
    static let limit = 1_000_000
    static let lineLength = 60
    struct Paint: Sendable { let label: String; let type: String; let ranges: [Range<Int>]; let hex: String }
    struct Output { let rtf: Data; let plain: String; let colored: Int }

    /// `ranges` are the selection's reference ranges in order; paints use record coordinates.
    static func make(bases: [UInt8], ranges: [Range<Int>], paints: [Paint], header: String) -> Output? {
        guard ranges.allSatisfy({ $0.lowerBound >= 0 && $0.upperBound <= bases.count }) else { return nil }
        let selected = ranges.flatMap { bases[$0] }
        // Selection-offset intervals per paint.
        var intervals = [(start: Int, end: Int, paint: Int)]()
        var offset = 0
        for range in ranges {
            for (index, paint) in paints.enumerated() {
                for piece in paint.ranges {
                    let low = max(piece.lowerBound, range.lowerBound), high = min(piece.upperBound, range.upperBound)
                    if low < high { intervals.append((low - range.lowerBound + offset, high - range.lowerBound + offset, index)) }
                }
            }
            offset += range.count
        }
        // The most specific (shortest) feature fills a base; the next one underlines it.
        let spans = paints.map { $0.ranges.reduce(0) { $0 + $1.count } }
        func rank(_ a: Int, _ b: Int) -> Bool { (spans[a], a) < (spans[b], b) }
        var events = [(Int, Int, Bool)]() // position, paint, opens
        for interval in intervals { events.append((interval.start, interval.paint, true)); events.append((interval.end, interval.paint, false)) }
        events.sort { ($0.0, $0.2 ? 1 : 0) < ($1.0, $1.2 ? 1 : 0) }
        var active = [Int: Int](), runs = [(start: Int, end: Int, fill: Int, underline: Int?)](), cursor = 0, index = 0
        while index < events.count {
            let position = events[index].0
            if position > cursor, !active.isEmpty {
                let ordered = active.keys.sorted(by: rank)
                runs.append((cursor, position, ordered[0], ordered.count > 1 ? ordered[1] : nil))
            }
            while index < events.count && events[index].0 == position {
                let (_, paint, opens) = events[index]
                active[paint, default: 0] += opens ? 1 : -1
                if active[paint] == 0 { active[paint] = nil }
                index += 1
            }
            cursor = position
        }

        let mono = NSFont(name: "Menlo-Regular", size: 11) ?? NSFont.userFixedPitchFont(ofSize: 11) ?? .systemFont(ofSize: 11)
        let text = NSFont(name: "Helvetica", size: 11) ?? .systemFont(ofSize: 11)
        let bold = NSFont(name: "Helvetica-Bold", size: 12) ?? .boldSystemFont(ofSize: 12)
        // Uncolored text keeps the destination's default color (dark-mode Notes stays readable).
        let output = NSMutableAttributedString(string: header + "\n", attributes: [.font: bold])
        let baseStart = output.length
        var lines = String()
        lines.reserveCapacity(selected.count + selected.count / lineLength + 1)
        for start in stride(from: 0, to: selected.count, by: lineLength) {
            lines += String(decoding: selected[start..<min(start + lineLength, selected.count)], as: UTF8.self) + "\n"
        }
        output.append(NSAttributedString(string: lines, attributes: [.font: mono]))
        let colors = paints.map { FeatureColors.color(hex: $0.hex) ?? .systemPurple }
        var used = [Int]()
        for run in runs {
            let fill = colors[run.fill]
            var attributes: [NSAttributedString.Key: Any] = [.backgroundColor: fill, .foregroundColor: VisualizationStyle.labelColor(on: fill)]
            if let underline = run.underline {
                attributes[.underlineStyle] = NSUnderlineStyle.thick.rawValue
                attributes[.underlineColor] = colors[underline]
            }
            for paint in [run.fill] + (run.underline.map { [$0] } ?? []) where !used.contains(paint) { used.append(paint) }
            // Base b sits at b + b / lineLength after the header; never color the line breaks.
            var start = run.start
            while start < run.end {
                let end = min(run.end, (start / lineLength + 1) * lineLength)
                output.addAttributes(attributes, range: NSRange(location: baseStart + start + start / lineLength, length: end - start))
                start = end
            }
        }
        if !used.isEmpty {
            output.append(NSAttributedString(string: "\n", attributes: [.font: text]))
            let shown = used.prefix(40)
            for paint in shown {
                output.append(NSAttributedString(string: "■", attributes: [.font: text, .foregroundColor: colors[paint]]))
                output.append(NSAttributedString(string: " \(paints[paint].label) (\(paints[paint].type))\n", attributes: [.font: text]))
            }
            if used.count > shown.count {
                output.append(NSAttributedString(string: "and \(used.count - shown.count) more features\n", attributes: [.font: text]))
            }
        }
        guard let rtf = try? output.data(from: NSRange(location: 0, length: output.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) else { return nil }
        return Output(rtf: rtf, plain: String(decoding: selected, as: UTF8.self), colored: used.count)
    }
}
