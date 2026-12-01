import AppKit
import SwiftUI
import SeqDeckCore

/// Display-only reading-frame translation in the sequence view: the selection on either
/// strand, one frame, or all six. CDS translations remain a separate option.
enum FrameTranslationMode: String, CaseIterable, Identifiable {
    case none, selection, selectionReverse, plus1, plus2, plus3, minus1, minus2, minus3, all
    var id: String { rawValue }
    static let singleFrames: [FrameTranslationMode] = [.plus1, .plus2, .plus3, .minus1, .minus2, .minus3]
    var title: String {
        switch self {
        case .none: return "None"
        case .selection: return "Selection"
        case .selectionReverse: return "Selection, Reverse Strand"
        case .all: return "All Six Frames"
        default: return "Frame " + frames[0].label
        }
    }
    var frames: [ReadingFrame] {
        switch self {
        case .all: return ReadingFrame.all
        case .plus1, .plus2, .plus3, .minus1, .minus2, .minus3: return [ReadingFrame.all[Self.singleFrames.firstIndex(of: self)!]]
        default: return []
        }
    }
    /// Lanes above the bases (forward readings) and below the bottom strand (reverse readings).
    var lanes: (above: [TranslationLane], below: [TranslationLane]) {
        switch self {
        case .none: return ([], [])
        case .selection: return ([.selection(reverse: false)], [])
        case .selectionReverse: return ([], [.selection(reverse: true)])
        default:
            return (frames.filter { !$0.reverse }.map { .frame($0) }, frames.filter(\.reverse).map { .frame($0) })
        }
    }
}

enum TranslationLane: Hashable {
    case frame(ReadingFrame), selection(reverse: Bool)
    var reverse: Bool { switch self { case .frame(let frame): return frame.reverse; case .selection(let reverse): return reverse } }
    var gutter: String { switch self { case .frame(let frame): return frame.label; case .selection(let reverse): return reverse ? "← sel" : "sel →" } }
}

/// Residue fills and label inks resolved once per appearance, so translation lanes do no
/// color work per codon. Frame lanes use softened fills; stops and Met keep full color.
@MainActor struct ResiduePalette {
    let fill: [CGColor]
    let softFill: [CGColor]
    let ink: [NSColor]
    let softInk: [NSColor]
    static let light = ResiduePalette(dark: false), dark = ResiduePalette(dark: true)
    private init(dark: Bool) {
        var fill = [CGColor](), softFill = [CGColor](), ink = [NSColor](), softInk = [NSColor]()
        let background: NSColor = dark ? NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 1) : .white
        for code in 0..<128 {
            let residue = Character(UnicodeScalar(UInt8(code)))
            let color = VisualizationStyle.residueColor(residue, dark: dark)
            let soft = residue == "*" || residue == "M" ? color : (color.blended(withFraction: 0.45, of: background) ?? color)
            fill.append(color.cgColor); softFill.append(soft.cgColor)
            ink.append(VisualizationStyle.labelColor(on: color)); softInk.append(VisualizationStyle.labelColor(on: soft))
        }
        self.fill = fill; self.softFill = softFill; self.ink = ink; self.softInk = softInk
    }
    static func index(_ residue: Character) -> Int { Int(residue.asciiValue ?? 88) & 127 }
}

/// What the nucleotide canvas shows in its analysis lanes; compared cheaply by key.
struct AnalysisLaneInput: Equatable {
    /// Nil when ORFs are hidden.
    var orfs: ORFResult?
    var mode = FrameTranslationMode.none
}

extension SequenceCanvas {
    /// ORF arrows and reading-frame translations for this canvas.
    func analysisLanes(_ input: AnalysisLaneInput) -> SequenceCanvas {
        var copy = self
        copy.analysis = input
        return copy
    }
}

/// View-menu items for ORFs and reading-frame translations. State stays in the Commands'
/// @AppStorage, so these menus update like the other track toggles.
struct AnalysisTrackCommands: View {
    @ObservedObject var model: AppModel
    @Binding var showORFs: Bool
    @Binding var translation: FrameTranslationMode
    @Binding var orfMinimum: Int
    @Binding var orfTable: Int
    var body: some View {
        Menu("Translation") {
            choice(.none)
            Divider()
            choice(.selection)
            choice(.selectionReverse)
            Divider()
            ForEach(FrameTranslationMode.singleFrames) { choice($0) }
            Divider()
            choice(.all)
        }
        Toggle("Show ORFs", isOn: $showORFs).keyboardShortcut("o", modifiers: [.command, .option])
        Menu("ORF Options") {
            Menu("Minimum Length") {
                ForEach(ORFSettings.minimumPresets, id: \.self) { value in
                    Toggle("\(value) aa", isOn: Binding(get: { orfMinimum == value }, set: { if $0 { orfMinimum = value } }))
                }
                if !ORFSettings.minimumPresets.contains(orfMinimum) {
                    Divider()
                    Toggle("\(ORFSettings(minimum: orfMinimum).minimum) aa (Settings)", isOn: .constant(true))
                }
            }
            Menu("Genetic Code") {
                ForEach([1, 11], id: \.self) { table in
                    Toggle(ORFSettings.tableName(table), isOn: Binding(get: { ORFSettings(table: orfTable).table == table }, set: { if $0 { orfTable = table } }))
                }
            }
            Divider()
            Button("Show ORF List") { showORFs = true; model.orfListVisible = true }.disabled(model.active == nil)
        }
    }
    private func choice(_ mode: FrameTranslationMode) -> some View {
        Toggle(mode.title, isOn: Binding(get: { translation == mode }, set: { if $0 { translation = mode } }))
    }
}

/// Settings › Sequence: the ORF finder and reading-frame translation.
struct AnalysisTrackSettings: View {
    @AppStorage(ViewSetting.showORFs) private var showORFs = false
    @AppStorage(ViewSetting.orfMinimum) private var minimum = ORFFinder.defaultMinimum
    @AppStorage(ViewSetting.orfTable) private var table = 1
    @AppStorage(ViewSetting.frameTranslation) private var translation = FrameTranslationMode.none
    var body: some View {
        Section("Open reading frames") {
            Toggle("Show ORFs", isOn: $showORFs)
            LabeledContent("Minimum length") {
                HStack(spacing: 6) {
                    TextField("Minimum length", value: $minimum, format: .number).labelsHidden().frame(width: 64).multilineTextAlignment(.trailing)
                        .onSubmit { minimum = ORFSettings(minimum: minimum).minimum }
                    Stepper("Minimum length", value: $minimum, in: ORFSettings.minimumRange, step: 25).labelsHidden()
                    Text("amino acids").foregroundStyle(.secondary)
                }
            }
            Picker("Genetic code", selection: $table) {
                ForEach([1, 11], id: \.self) { Text(ORFSettings.tableName($0)).tag($0) }
            }
            Text("Complete ORFs, start codon through stop, on both strands; circular DNA is read across the origin. Lengths exclude the stop and must be \(ORFSettings.minimumRange.lowerBound)–\(ORFSettings.minimumRange.upperBound.formatted()). ORFs become annotations only through Annotate ORF as CDS.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Section("Reading-frame translation") {
            Picker("Translate", selection: $translation) { ForEach(FrameTranslationMode.allCases) { Text($0.title).tag($0) } }
            Text("Shown in the sequence view under each codon, with forward readings above the bases and reverse readings below. Codes 1 and 11 give the same residues; a frame is read linearly, so codons across a circular origin are not shown.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
