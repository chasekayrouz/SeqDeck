import AppKit
import SwiftUI
import SeqDeckCore

/// Feature display colors. Explicit colors are stored as ApE `#RRGGBB` qualifiers
/// (kept in GenBank export); per-type defaults are a display-only preference.
enum FeatureColors {
    /// Curated swatches: distinct hues of medium lightness that keep black or white
    /// labels readable in both appearances.
    static let palette: [(name: String, hex: String)] = [
        ("Sky", "#78ABD9"), ("Blue", "#4F7FD6"), ("Teal", "#3FAFAA"), ("Mint", "#7ABFA3"),
        ("Green", "#6CB850"), ("Lime", "#B4CF3C"), ("Yellow", "#E9C94A"), ("Orange", "#F09A45"),
        ("Coral", "#EE7E6D"), ("Red", "#D65450"), ("Pink", "#E58BC0"), ("Purple", "#9A80D4"),
        ("Lavender", "#B09CBF"), ("Brown", "#AF8A5C"), ("Gray", "#9BA1A8"), ("Slate", "#5F7183")
    ]

    static func color(hex: String?) -> NSColor? {
        guard let hex, hex.hasPrefix("#"), hex.count == 7, let rgb = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return NSColor(srgbRed: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255, alpha: 1)
    }
    static func hex(_ color: NSColor) -> String? {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        func byte(_ c: CGFloat) -> Int { Int((min(1, max(0, c)) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(rgb.redComponent), byte(rgb.greenComponent), byte(rgb.blueComponent))
    }
    static func name(hex: String) -> String? { palette.first { $0.hex.caseInsensitiveCompare(hex) == .orderedSame }?.name }

    /// Non-template swatch images for native menus, which ignore SwiftUI tints.
    @MainActor static func swatchImage(_ hex: String?) -> NSImage {
        if let cached = swatchImages[hex ?? ""] { return cached }
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            let path = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            (color(hex: hex) ?? .clear).setFill(); path.fill()
            NSColor.secondaryLabelColor.setStroke(); path.lineWidth = 0.5; path.stroke()
            if hex == nil { let slash = NSBezierPath(); slash.move(to: NSPoint(x: 2.5, y: 2.5)); slash.line(to: NSPoint(x: 9.5, y: 9.5)); slash.stroke() }
            return true
        }
        swatchImages[hex ?? ""] = image
        return image
    }
    @MainActor private static var swatchImages: [String: NSImage] = [:]
}

/// Per-type default colors for features without their own color qualifier. Stored as one
/// `type=#RRGGBB` list (only user overrides); `*` is every other type. Drawing reads a
/// resolved cache, invalidated when defaults change, never UserDefaults per feature.
enum FeatureTypeColors {
    static let key = "featureTypeColors"
    static let other = "*"
    static let common = ["CDS", "gene", "promoter", "terminator", "rep_origin", "primer_bind", "protein_bind", "RBS",
                         "enhancer", "polyA_signal", "sig_peptide", "LTR", "misc_feature", other]
    static let builtInTypes: Set<String> = ["CDS", "gene", "promoter", "terminator", "protein_bind", "rep_origin"]
    /// The built-in colors (unchanged from earlier releases).
    static func builtIn(_ type: String) -> NSColor {
        switch type {
        case "CDS", "gene": return NSColor(srgbRed: 0.47, green: 0.67, blue: 0.85, alpha: 1)
        case "promoter", "terminator", "protein_bind": return NSColor(srgbRed: 0.48, green: 0.75, blue: 0.64, alpha: 1)
        case "rep_origin": return NSColor(srgbRed: 0.86, green: 0.78, blue: 0.34, alpha: 1)
        default: return NSColor(srgbRed: 0.69, green: 0.61, blue: 0.75, alpha: 1)
        }
    }
    static func parse(_ text: String) -> [String: String] {
        var table = [String: String]()
        for entry in text.split(separator: ",") {
            let parts = entry.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, AnnotationForms.isDisplayColor(parts[1]) { table[parts[0]] = parts[1].uppercased() }
        }
        return table
    }
    static func encode(_ table: [String: String]) -> String { table.keys.sorted().map { "\($0)=\(table[$0]!)" }.joined(separator: ",") }

    /// The default fill for a feature type: user override, else the `*` override for
    /// types without a built-in color, else the built-in color.
    static func color(for type: String) -> NSColor { Cache.shared.color(for: type) }

    private final class Cache: @unchecked Sendable {
        static let shared = Cache()
        private let lock = NSLock()
        private var overrides: [String: NSColor]?
        private var resolved: [String: NSColor] = [:]
        private var observer: NSObjectProtocol?
        init() {
            observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.overrides = nil; self.resolved = [:]; self.lock.unlock()
            }
        }
        func color(for type: String) -> NSColor {
            lock.lock(); defer { lock.unlock() }
            if let color = resolved[type] { return color }
            if overrides == nil {
                overrides = FeatureTypeColors.parse(UserDefaults.standard.string(forKey: FeatureTypeColors.key) ?? "").compactMapValues { FeatureColors.color(hex: $0) }
            }
            let color = overrides?[type] ?? (FeatureTypeColors.builtInTypes.contains(type) ? nil : overrides?[FeatureTypeColors.other]) ?? FeatureTypeColors.builtIn(type)
            resolved[type] = color
            return color
        }
    }
}

/// Settings ▸ Colors: default colors by feature type.
struct ColorSettings: View {
    @AppStorage(FeatureTypeColors.key) private var stored = ""
    private var table: [String: String] { FeatureTypeColors.parse(stored) }
    var body: some View {
        Form {
            Section {
                ForEach(FeatureTypeColors.common, id: \.self) { type in
                    LabeledContent(type == FeatureTypeColors.other ? "Other types" : type) {
                        HStack(spacing: 8) {
                            if table[type] != nil {
                                Button { set(type, nil) } label: { Image(systemName: "arrow.uturn.backward") }
                                    .buttonStyle(.borderless).help("Use the built-in color")
                            }
                            ColorPicker("Color for \(type)", selection: binding(type), supportsOpacity: false).labelsHidden()
                        }
                    }
                }
            } header: { Text("Default feature colors") } footer: {
                HStack(alignment: .top) {
                    Text("Used for features without their own color. Display only: annotations and exports are unchanged.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Reset to Defaults") { stored = "" }.disabled(stored.isEmpty)
                }
            }
        }.formStyle(.grouped)
    }
    private func binding(_ type: String) -> Binding<Color> {
        Binding(get: { Color(nsColor: FeatureTypeColors.color(for: type)) },
                set: { if let hex = FeatureColors.hex(NSColor($0)) { set(type, hex) } })
    }
    private func set(_ type: String, _ hex: String?) {
        var table = self.table
        table[type] = hex
        let encoded = FeatureTypeColors.encode(table)
        if encoded != stored { stored = encoded }
    }
}

/// A row of palette swatches plus Default and a native custom color well.
struct ColorSwatchPicker: View {
    /// `#RRGGBB`, or nil for the default (no qualifier).
    @Binding var hex: String?
    var defaultColor: NSColor
    var defaultTitle = "Default"
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            swatch(nil, fill: Color(nsColor: defaultColor), help: "\(defaultTitle): no color qualifier")
            Divider().frame(height: 18)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(20), spacing: 6), count: 8), spacing: 6) {
                ForEach(FeatureColors.palette, id: \.hex) { entry in
                    swatch(entry.hex, fill: Color(nsColor: FeatureColors.color(hex: entry.hex)!), help: entry.name)
                }
            }.fixedSize()
            Divider().frame(height: 18)
            ColorPicker("Custom", selection: Binding(
                get: { Color(nsColor: FeatureColors.color(hex: hex) ?? defaultColor) },
                set: { if let value = FeatureColors.hex(NSColor($0)) { hex = value } }), supportsOpacity: false)
                .help("Choose any color")
            if let hex, FeatureColors.name(hex: hex) == nil {
                Text(hex).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
    }
    private func swatch(_ value: String?, fill: Color, help: String) -> some View {
        let selected = value.map { hex?.caseInsensitiveCompare($0) == .orderedSame } ?? (hex == nil)
        return Button { hex = value } label: {
            ZStack {
                Circle().fill(fill).frame(width: 18, height: 18)
                Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5).frame(width: 18, height: 18)
                if value == nil { Image(systemName: "slash.circle").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary) }
                if selected { Circle().strokeBorder(Color.accentColor, lineWidth: 2).frame(width: 23, height: 23) }
            }.frame(width: 24, height: 24).contentShape(Circle())
        }
        .buttonStyle(.plain).help(help)
        .accessibilityLabel(help).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
