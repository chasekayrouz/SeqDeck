import AppKit
import SwiftUI
import SeqDeckCore

/// UserDefaults keys for presentation preferences. None of these are repository data.
enum ViewSetting {
    static let showComplement = "showComplementStrand"
    static let showTranslations = "showTranslations"
    static let showFeatures = "showFeatures"
    static let showRuler = "showRuler"
    static let hiddenTypes = "hiddenFeatureTypes"          // comma-separated INSDC keys
    static let zoom = "sequenceZoom"
    static let mapLabelSize = "mapLabelSize"
    static let mapHiddenLabelTypes = "mapHiddenLabelTypes"
    static let plasmidLabels = "plasmidLabelPlacement"
    static let showGC = "showGCPlot"
    static let showRepeats = "showRepeatTrack"
    static let gcWindow = "gcWindow"
    static let splitRatio = "splitRatio"
    static let featureTableHeight = "featureTableHeight"
    static let defaultHiddenTypes = "source"
    static let zoomRange: ClosedRange<Double> = 0.7...2.4
    /// Every key this app writes, so isolated harnesses can start from defaults.
    static let all = [DisplayPreference.lowercase, DisplayPreference.baseColors, DisplayPreference.threeLetter,
                      showComplement, showTranslations, showFeatures, showRuler, hiddenTypes, zoom, mapLabelSize,
                      mapHiddenLabelTypes, plasmidLabels, showGC, showRepeats, gcWindow, splitRatio, featureTableHeight,
                      "browserHeight", "inspectorWidth", "digestsWidth", "libraryColumns", FeatureTypeColors.key] + analysisKeys

    static func types(_ csv: String) -> Set<String> { Set(csv.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }) }
    static func csv(_ types: Set<String>) -> String { types.sorted().joined(separator: ",") }
}

enum MapLabelSize: String, CaseIterable, Identifiable {
    case small = "Small", medium = "Medium", large = "Large"
    var id: String { rawValue }
    var points: CGFloat { switch self { case .small: return 10; case .medium: return 11; case .large: return 13 } }
}

enum PlasmidLabelPlacement: String, CaseIterable, Identifiable {
    case automatic = "On features when they fit", outside = "Always outside"
    var id: String { rawValue }
}

/// Map presentation options shared by Linear and Plasmid Maps.
struct MapDisplayOptions: Equatable {
    var labelSize: MapLabelSize = .medium
    var hiddenLabelTypes: Set<String> = []
    var placement: PlasmidLabelPlacement = .automatic
    var showGC = false
    var showRepeats = false
    var gcWindow = 0 // 0 = automatic
    /// Per-type default colors (Settings ▸ Colors); a change only repaints.
    var featureColors = ""
}

/// The visible sequence rows, published by the nucleotide canvas for the split view's
/// map indicator. Kept outside AppModel so scrolling never republishes the workspace.
@MainActor final class ViewportState: ObservableObject {
    /// Shared placeholder for maps outside the split view; it never publishes.
    static let inert = ViewportState()
    @Published private(set) var visible: Range<Int>?
    func set(_ value: Range<Int>?) { if visible != value { visible = value } }
}

/// Composition overlays for the Linear Map, computed off the main thread on request.
struct CompositionTrack: Equatable {
    let checksum: String
    var homopolymers: [SequenceRegion] = []
    var repeats: [SequenceComposition.RepeatPair] = []
    var ready = false
    static func == (a: CompositionTrack, b: CompositionTrack) -> Bool {
        a.checksum == b.checksum && a.ready == b.ready && a.homopolymers.count == b.homopolymers.count && a.repeats == b.repeats
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        TabView {
            GeneralSettings(model: model).tabItem { Label("General", systemImage: "gearshape") }
            SequenceSettings().tabItem { Label("Sequence", systemImage: "text.alignleft") }
            MapSettings().tabItem { Label("Maps", systemImage: "circle.dashed") }
            ColorSettings().tabItem { Label("Colors", systemImage: "paintpalette") }
        }.frame(width: 520).padding(20)
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject private var updates: UpdateNotice
    @ObservedObject var model: AppModel
    var body: some View {
        Form {
            Picker("Appearance", selection: $model.appearance) { ForEach(AppAppearance.allCases) { Text($0.rawValue).tag($0) } }
            Toggle("Check for updates automatically", isOn: $updates.automatic).disabled(!updates.eligible)
            LabeledContent("Enzymes") { Text("Each tab starts with the unique 6+ cutters selected. Use Sets in the Digests panel to switch.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            LabeledContent("Library") { Text(model.libraryDirectory.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            BackupPreferenceRows(model: model)
        }.formStyle(.grouped)
    }
}

private struct SequenceSettings: View {
    @AppStorage(DisplayPreference.lowercase) private var lowercase = false
    @AppStorage(DisplayPreference.baseColors) private var baseColors = BaseColorMode.none
    @AppStorage(DisplayPreference.threeLetter) private var threeLetter = false
    @AppStorage(ViewSetting.showComplement) private var showComplement = true
    @AppStorage(ViewSetting.showTranslations) private var showTranslations = true
    @AppStorage(ViewSetting.showRuler) private var showRuler = true
    @AppStorage(ViewSetting.zoom) private var zoom = 1.0
    var body: some View {
        Form {
            Section("Bases") {
                Toggle("Lowercase bases", isOn: $lowercase)
                Picker("Base colors", selection: $baseColors) { ForEach(BaseColorMode.allCases) { Text($0.rawValue).tag($0) } }
                LabeledContent("Text size") {
                    Slider(value: $zoom, in: ViewSetting.zoomRange) { Text("Text size") } minimumValueLabel: { Text("A").font(.caption) } maximumValueLabel: { Text("A").font(.title3) }
                }
            }
            Section("Tracks") {
                Toggle("Complement strand", isOn: $showComplement)
                Toggle("Translations", isOn: $showTranslations)
                Toggle("Three-letter amino acids", isOn: $threeLetter)
                Toggle("Ruler", isOn: $showRuler)
            }
            AnalysisTrackSettings()
            Text("Display only. Copy and export always use the stored sequence.").font(.caption).foregroundStyle(.secondary)
        }.formStyle(.grouped)
    }
}

private struct MapSettings: View {
    @AppStorage(ViewSetting.mapLabelSize) private var labelSize = MapLabelSize.medium
    @AppStorage(ViewSetting.plasmidLabels) private var placement = PlasmidLabelPlacement.automatic
    @AppStorage(ViewSetting.showGC) private var showGC = false
    @AppStorage(ViewSetting.showRepeats) private var showRepeats = false
    @AppStorage(ViewSetting.gcWindow) private var gcWindow = 0
    @AppStorage(ViewSetting.hiddenTypes) private var hiddenTypes = ViewSetting.defaultHiddenTypes
    var body: some View {
        Form {
            Section("Labels") {
                Picker("Label size", selection: $labelSize) { ForEach(MapLabelSize.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Plasmid feature labels", selection: $placement) { ForEach(PlasmidLabelPlacement.allCases) { Text($0.rawValue).tag($0) } }
            }
            Section("Linear Map tracks") {
                Toggle("GC content plot", isOn: $showGC)
                Picker("GC window", selection: $gcWindow) {
                    Text("Automatic").tag(0); ForEach([50, 100, 250, 500, 1000], id: \.self) { Text("\($0) bp").tag($0) }
                }.disabled(!showGC)
                Toggle("Homopolymers and repeats", isOn: $showRepeats)
            }
            Section("Hidden feature types") {
                TextField("Types", text: $hiddenTypes, prompt: Text("source"))
                Text("Comma-separated feature types hidden on every view. Hidden features stay listed in the feature table and inspector.").font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }
}
