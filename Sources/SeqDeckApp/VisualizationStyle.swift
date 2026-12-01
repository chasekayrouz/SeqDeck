import AppKit
import SwiftUI
import SeqDeckCore

/// Presentation only: source colors are read without changing annotation payloads.
enum VisualizationStyle {
    /// Reverse-strand pieces prefer `ApEinfo_revcolor`; features without a color use the
    /// cached per-type default (Settings ▸ Colors).
    static func color(_ feature: SequenceFeature?, type: String, dark: Bool, strand: Strand = .forward) -> NSColor {
        let reverse = strand == .reverse ? FeatureColors.color(hex: feature?.values("ApEinfo_revcolor").first) : nil
        let base = reverse ?? FeatureColors.color(hex: feature?.values("ApEinfo_fwdcolor").first) ?? FeatureTypeColors.color(for: type)
        return base.blended(withFraction: dark ? 0.12 : 0.10, of: .white) ?? base
    }
    /// Black or white text, whichever reads better on the fill (WCAG relative luminance).
    static func labelColor(on fill: NSColor) -> NSColor {
        guard let rgb = fill.usingColorSpace(.sRGB) else { return .black }
        func linear(_ c: CGFloat) -> CGFloat { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let luminance = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        return luminance > 0.36 ? .black : .white
    }

    /// Types drawn without arrowheads unless an explicit complement() gives them a strand.
    static let nondirectionalTypes: Set<String> = [
        "source", "misc_feature", "misc_difference", "variation", "repeat_region", "gap", "assembly_gap", "misc_structure",
        "unsure", "modified_base", "old_sequence", "STS", "misc_binding", "stem_loop", "mobile_element", "region"
    ]
    /// Gaps between consecutive pieces of a joined/ordered feature, as forward-traversal
    /// bonds. `from > to` means the gap crosses a circular origin.
    static func joinGaps(_ feature: SequenceFeature, length: Int, circular: Bool) -> [(from: Int, to: Int)] {
        let pieces = feature.location.segments
        var gaps = [(from: Int, to: Int)]()
        for (a, b) in zip(pieces, pieces.dropFirst()) where a.strand == b.strand {
            let (from, to) = a.strand == .forward ? (a.range.upperBound, b.range.lowerBound) : (b.range.upperBound, a.range.lowerBound)
            // Only a piece that restarts beyond the origin wraps; overlapping pieces
            // (for example ribosomal slippage) have no gap at all.
            let wraps = a.strand == .forward ? b.range.lowerBound < a.range.lowerBound : b.range.upperBound > a.range.upperBound
            if from < to && !wraps { gaps.append((from, to)) }
            else if circular && wraps && from > to && !(from == length && to == 0) { gaps.append((from % length, to)) }
        }
        return gaps
    }
    static func isDirectional(_ feature: SequenceFeature) -> Bool {
        feature.location.segments.contains { $0.strand == .reverse } || !nondirectionalTypes.contains(feature.type)
    }

    /// Glyph ends: an arrowhead only where a directional feature truly ends, a zigzag
    /// on partial (`<`/`>`) boundaries, and a flat edge where a row clips the feature.
    struct Ends { var headLower = false, headUpper = false, jaggedLower = false, jaggedUpper = false }
    /// `finalPiece` is the biologically last segment of a joined feature; only it carries the 3′ arrowhead.
    static func ends(strand: Strand, directional: Bool, startsHere: Bool, endsHere: Bool, partialLower: Bool, partialUpper: Bool, finalPiece: Bool = true) -> Ends {
        Ends(headLower: directional && finalPiece && strand == .reverse && startsHere && !partialLower,
             headUpper: directional && finalPiece && strand == .forward && endsHere && !partialUpper,
             jaggedLower: startsHere && partialLower, jaggedUpper: endsHere && partialUpper)
    }
    static func glyph(_ rect: CGRect, ends: Ends) -> Path {
        let head = min(10, rect.width * 0.48)
        var p = Path()
        let teeth = max(2, Int(rect.height / 5)), tooth = rect.height / CGFloat(teeth * 2), depth = min(3.5, rect.width * 0.2)
        // Lower (left) edge, drawn bottom to top.
        p.move(to: CGPoint(x: ends.headLower ? rect.minX + head : rect.minX, y: rect.maxY))
        if ends.headLower { p.addLine(to: CGPoint(x: rect.minX, y: rect.midY)); p.addLine(to: CGPoint(x: rect.minX + head, y: rect.minY)) }
        else if ends.jaggedLower {
            for i in 0..<(teeth * 2) { p.addLine(to: CGPoint(x: rect.minX + (i % 2 == 0 ? depth : 0), y: rect.maxY - CGFloat(i + 1) * tooth)) }
        } else { p.addLine(to: CGPoint(x: rect.minX, y: rect.minY)) }
        // Upper (right) edge, drawn top to bottom.
        p.addLine(to: CGPoint(x: ends.headUpper ? rect.maxX - head : rect.maxX, y: rect.minY))
        if ends.headUpper { p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)); p.addLine(to: CGPoint(x: rect.maxX - head, y: rect.maxY)) }
        else if ends.jaggedUpper {
            for i in 0..<(teeth * 2) { p.addLine(to: CGPoint(x: rect.maxX - (i % 2 == 0 ? depth : 0), y: rect.minY + CGFloat(i + 1) * tooth)) }
        } else { p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY)) }
        p.closeSubpath(); return p
    }
    static func arrow(_ rect: CGRect, strand: Strand) -> Path {
        glyph(rect, ends: Ends(headLower: strand == .reverse, headUpper: strand == .forward))
    }

    /// Residue fills grouped by side-chain property (Benchling-like hues).
    static func residueColor(_ residue: Character, dark: Bool) -> NSColor {
        let rgb: (Double, Double, Double)
        switch residue {
        case "A", "V", "L", "I", "M": rgb = (0.98, 0.80, 0.30)   // aliphatic
        case "F", "W", "Y": rgb = (0.62, 0.48, 0.86)             // aromatic
        case "G", "P": rgb = (0.80, 0.80, 0.76)                  // special backbone
        case "S", "T", "N", "Q": rgb = (0.45, 0.80, 0.55)        // polar
        case "C": rgb = (0.96, 0.92, 0.45)                       // thiol
        case "K", "R", "H": rgb = (0.40, 0.58, 0.95)             // basic
        case "D", "E": rgb = (0.94, 0.42, 0.40)                  // acidic
        case "*": rgb = (0.80, 0.16, 0.18)                       // stop
        default: rgb = (0.70, 0.70, 0.70)                        // unknown (X)
        }
        let color = NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        return dark ? (color.blended(withFraction: 0.18, of: .black) ?? color) : color
    }

    static func baseColor(_ base: UInt8, mode: BaseColorMode, complement: Bool) -> NSColor {
        let neutral: NSColor = complement ? .secondaryLabelColor : .labelColor
        switch mode {
        case .none: return neutral
        case .nucleotide:
            let color: NSColor
            switch base {
            case 65: color = .systemGreen; case 67: color = .systemBlue; case 71: color = .systemOrange; case 84: color = .systemRed
            default: return neutral
            }
            return complement ? color.withAlphaComponent(0.7) : color
        case .gc:
            return base == 67 || base == 71 ? (complement ? NSColor.systemPurple.withAlphaComponent(0.75) : .systemPurple) : neutral
        }
    }

    static func textWidth(_ text: String, size: CGFloat = 11, weight: NSFont.Weight = .medium) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width
    }
    static func fitted(_ text: String, width: CGFloat, size: CGFloat = 11) -> String {
        guard width > 12 else { return "" }
        if textWidth(text, size: size) <= width { return text }
        var s = text
        while !s.isEmpty && textWidth(s + "…", size: size) > width { s.removeLast() }
        return s + "…"
    }
    /// One-based restriction label used on maps, e.g. "EcoRI (396)".
    static func siteLabel(_ site: RestrictionSite, length: Int, topology: Topology) -> String {
        "\(site.enzyme.name) (\(site.cutPosition(length: length, topology: topology)))"
    }
}

enum BaseColorMode: String, CaseIterable, Identifiable {
    case none = "None", nucleotide = "By Nucleotide", gc = "Highlight G/C"
    var id: String { rawValue }
}

enum DisplayPreference {
    static let lowercase = "sequenceLowercase"
    static let baseColors = "sequenceBaseColors"
    static let threeLetter = "aminoAcidThreeLetter"
}

/// Display-only sequence preferences. Copy and export always use stored bases.
struct SequenceDisplayOptions: Equatable {
    var lowercase = false
    var baseColors: BaseColorMode = .none
    var threeLetter = false
    var showComplement = true
    var showTranslations = true
    var showRuler = true
    var zoom: Double = 1
    /// Per-type default colors (Settings ▸ Colors); a change only repaints.
    var featureColors = ""
    /// Options that change row geometry, not just paint.
    func sameLayout(as other: SequenceDisplayOptions) -> Bool {
        showComplement == other.showComplement && showTranslations == other.showTranslations && showRuler == other.showRuler && zoom == other.zoom
    }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case system = "System", light = "Light", dark = "Dark"
    var id: String { rawValue }
    var native: NSAppearance? {
        switch self { case .system: return nil; case .light: return NSAppearance(named: .aqua); case .dark: return NSAppearance(named: .darkAqua) }
    }
}
