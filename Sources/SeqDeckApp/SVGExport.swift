import CoreGraphics
import Foundation

/// SVG text for image export. Every view first draws a vector PDF with its real drawing code;
/// `SVGConverter` replays that PDF page, so an SVG never drifts from the screen or the PDF.
/// Paths keep their exact geometry, text stays text (`<text>` with named fonts and the PDF's
/// own glyph positions), and colors are converted to sRGB. Images and shadings are skipped;
/// SeqDeck's canvases draw neither.
enum SVGWriter {
    /// Compact, locale-independent number: at most three decimals, no trailing zeros, no "-0".
    static func number(_ value: CGFloat) -> String {
        guard value.isFinite else { return "0" }
        let thousandths = (value * 1000).rounded()
        if thousandths == 0 { return "0" }
        // Every coordinate passes through here, so format exact integer thousandths directly.
        if abs(thousandths) < 1e15 {
            let scaled = Int(thousandths), magnitude = scaled.magnitude, fraction = Int(magnitude % 1000)
            var text = (scaled < 0 ? "-" : "") + String(magnitude / 1000)
            if fraction != 0 {
                var digits: [UInt8] = [46, UInt8(48 + fraction / 100), UInt8(48 + fraction / 10 % 10), UInt8(48 + fraction % 10)]
                while digits.last == 48 { digits.removeLast() }
                text += String(decoding: digits, as: UTF8.self)
            }
            return text
        }
        let rounded = thousandths / 1000
        if rounded == rounded.rounded() { return String(Int(rounded)) }
        var text = String(format: "%.3f", locale: posix, Double(rounded))
        while text.hasSuffix("0") { text.removeLast() }
        return text
    }
    private static let posix = Locale(identifier: "en_US_POSIX")
    /// SVG path data (absolute M/L/Q/C/Z) for a path already in SVG coordinates.
    static func pathData(_ path: CGPath) -> String {
        var parts: [String] = []
        func p(_ point: CGPoint) -> String { number(point.x) + " " + number(point.y) }
        path.applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint: parts.append("M" + p(points[0]))
            case .addLineToPoint: parts.append("L" + p(points[0]))
            case .addQuadCurveToPoint: parts.append("Q" + p(points[0]) + " " + p(points[1]))
            case .addCurveToPoint: parts.append("C" + p(points[0]) + " " + p(points[1]) + " " + p(points[2]))
            case .closeSubpath: parts.append("Z")
            @unknown default: break
            }
        }
        return parts.joined()
    }
    /// XML-escapes attribute values and text; drops characters XML 1.0 cannot carry.
    static func escape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            case "\t", "\n", "\r": result.unicodeScalars.append(scalar)
            default:
                let v = scalar.value
                if v < 0x20 || (0xFFFE...0xFFFF).contains(v) { continue }
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
    /// `#rrggbb` for sRGB components in 0…1.
    static func hex(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> String {
        func byte(_ v: CGFloat) -> Int { Int((min(1, max(0, v)) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(r), byte(g), byte(b))
    }
    /// Document wrapper. The viewBox is in points, so one SVG unit is one on-screen point.
    static func document(size: CGSize, defs: [String], body: [String]) -> String {
        let w = number(size.width), h = number(size.height)
        var lines = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
                     "<svg xmlns=\"http://www.w3.org/2000/svg\" version=\"1.1\" width=\"\(w)\" height=\"\(h)\" viewBox=\"0 0 \(w) \(h)\" xml:space=\"preserve\">"]
        if !defs.isEmpty { lines.append("<defs>"); lines += defs; lines.append("</defs>") }
        lines += body
        lines.append("</svg>")
        return lines.joined(separator: "\n") + "\n"
    }
    /// CSS font family list, weight and style for a PDF font name such as
    /// `AAAAAB+.SFNS-Regular_wdth_opsz110000_GRAD_wght24E0000` or `Menlo-Bold`.
    static func font(_ baseFont: String, fixedPitch: Bool) -> (family: String, weight: Int, italic: Bool) {
        var name = baseFont
        if let plus = name.firstIndex(of: "+"), name.distance(from: name.startIndex, to: plus) == 6 { name = String(name[name.index(after: plus)...]) }
        let lower = name.lowercased()
        var weight = 400
        if let range = lower.range(of: "wght"), let value = Int(lower[range.upperBound...].prefix { $0.isHexDigit }, radix: 16), value > 0 {
            weight = min(1000, max(100, Int((Double(value) / 65536 / 100).rounded()) * 100))
        } else {
            let style = lower.split(separator: "-").dropFirst().joined()
            for (key, value) in [("thin", 100), ("ultralight", 200), ("extralight", 200), ("light", 300), ("medium", 500),
                                 ("semibold", 600), ("demibold", 600), ("extrabold", 800), ("heavy", 800), ("black", 900), ("bold", 700)]
            where style.contains(key) { weight = value; break }
        }
        let italic = lower.contains("italic") || lower.contains("oblique")
        let mono = fixedPitch || lower.contains("mono") || lower.hasPrefix("menlo") || lower.hasPrefix("courier") || lower.hasPrefix("monaco")
        let system = name.hasPrefix(".") || lower.hasPrefix("sfpro") || lower.hasPrefix("sfns")
        var families: [String] = []
        if !system {
            let family = String(name.split(separator: "-").first ?? Substring(name))
            if !family.isEmpty { families.append("'\(family)'") }
        }
        // Many SVG renderers (Quick Look, editors) use only the first family, and Apple's
        // system fonts are not installed under a family name, so an installed face leads.
        families += mono ? ["Menlo", "ui-monospace", "'SF Mono'", "Monaco", "monospace"]
                         : ["'Helvetica Neue'", "-apple-system", "system-ui", "'SF Pro Text'", "Helvetica", "Arial", "sans-serif"]
        return (families.joined(separator: ", "), weight, italic)
    }
}

enum SVGConversionError: LocalizedError {
    case unreadable
    var errorDescription: String? { "The rendered image could not be converted to SVG." }
}

/// Replays one PDF page (as drawn by CoreGraphics) into SVG elements.
final class SVGConverter {
    private struct Color: Equatable { var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0 }
    private struct Space { var components: Int; var cg: CGColorSpace? }
    private struct State {
        var ctm = CGAffineTransform.identity
        var fill = Color(), stroke = Color()
        var fillSpace = Space(components: 1, cg: nil), strokeSpace = Space(components: 1, cg: nil)
        var fillAlpha: CGFloat = 1, strokeAlpha: CGFloat = 1
        var lineWidth: CGFloat = 1, cap = 0, join = 0, miter: CGFloat = 10
        var dash: [CGFloat] = [], dashPhase: CGFloat = 0
        var clip: String?
        var font: Font?, fontSize: CGFloat = 0
        var charSpacing: CGFloat = 0, wordSpacing: CGFloat = 0, horizontalScale: CGFloat = 1, leading: CGFloat = 0, rise: CGFloat = 0, renderMode = 0
    }
    private final class Font {
        var twoByte = false
        var widths: [Int: CGFloat] = [:]
        var defaultWidth: CGFloat = 0
        var unicode: [Int: String] = [:]
        var fallback: String.Encoding = .macOSRoman
        var family = "", weight = 400, italic = false
    }

    private let page: CGPDFPage
    private let pageBox: CGRect
    /// PDF page space to SVG space (y down, origin at the top-left of the media box).
    private let flip: CGAffineTransform
    private var state = State()
    private var stack: [State] = []
    private var streams: [CGPDFContentStreamRef] = []
    private var path = CGMutablePath()
    private var pendingClip: Bool?   // even-odd flag of a W/W* awaiting the painting operator
    private var textMatrix = CGAffineTransform.identity, lineMatrix = CGAffineTransform.identity
    private var fonts: [Int: Font] = [:]
    private var spaces: [Int: Space] = [:]
    private var defs: [String] = []
    private var body: [String] = []
    private var clipCount = 0
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    private init(page: CGPDFPage) {
        self.page = page
        pageBox = page.getBoxRect(.mediaBox)
        flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -pageBox.minX, ty: pageBox.maxY)
    }

    /// SVG for the first page of `pdf`.
    static func svg(fromPDF pdf: Data) throws -> String {
        guard let provider = CGDataProvider(data: pdf as CFData), let document = CGPDFDocument(provider), let page = document.page(at: 1) else { throw SVGConversionError.unreadable }
        let converter = SVGConverter(page: page)
        converter.run()
        return SVGWriter.document(size: converter.pageBox.size, defs: converter.defs, body: converter.body)
    }

    private func run() {
        let stream = CGPDFContentStreamCreateWithPage(page)
        scan(stream)
    }
    private func scan(_ stream: CGPDFContentStreamRef) {
        streams.append(stream)
        let scanner = CGPDFScannerCreate(stream, Self.operators, Unmanaged.passUnretained(self).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        streams.removeLast()
    }

    // MARK: Operand helpers
    private static func me(_ info: UnsafeMutableRawPointer?) -> SVGConverter { Unmanaged<SVGConverter>.fromOpaque(info!).takeUnretainedValue() }
    private static func numbers(_ scanner: CGPDFScannerRef, _ count: Int) -> [CGFloat]? {
        var values = [CGFloat](repeating: 0, count: count)
        for i in stride(from: count - 1, through: 0, by: -1) {
            var value: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &value) else { return nil }
            values[i] = value
        }
        return values
    }
    private static func name(_ scanner: CGPDFScannerRef) -> String? {
        var pointer: UnsafePointer<CChar>?
        guard CGPDFScannerPopName(scanner, &pointer), let pointer else { return nil }
        return String(cString: pointer)
    }
    private func resource(_ category: String, _ name: String) -> CGPDFObjectRef? {
        guard let stream = streams.last else { return nil }
        return CGPDFContentStreamGetResource(stream, category, name)
    }

    // MARK: Path construction and painting
    private func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(state.ctm.concatenating(flip)) }
    private var strokeScale: CGFloat {
        let m = state.ctm
        return sqrt(abs(m.a * m.d - m.b * m.c))
    }
    private func paint(fill: Bool, stroke: Bool, evenOdd: Bool, close: Bool) {
        if close { path.closeSubpath() }
        if (fill || stroke) && !path.isEmpty {
            var attributes = "d=\"\(SVGWriter.pathData(path))\""
            if fill {
                attributes += " fill=\"\(colorText(state.fill))\""
                if state.fillAlpha < 1 { attributes += " fill-opacity=\"\(SVGWriter.number(state.fillAlpha))\"" }
                if evenOdd { attributes += " fill-rule=\"evenodd\"" }
            } else { attributes += " fill=\"none\"" }
            if stroke { attributes += strokeAttributes() }
            if let clip = state.clip { attributes += " clip-path=\"url(#\(clip))\"" }
            body.append("<path \(attributes)/>")
        }
        if let evenOdd = pendingClip, !path.isEmpty {
            clipCount += 1
            let id = "clip\(clipCount)"
            let parent = state.clip.map { " clip-path=\"url(#\($0))\"" } ?? ""
            defs.append("<clipPath id=\"\(id)\"\(parent)><path d=\"\(SVGWriter.pathData(path))\"\(evenOdd ? " clip-rule=\"evenodd\"" : "")/></clipPath>")
            state.clip = id
        }
        pendingClip = nil
        path = CGMutablePath()
    }
    private func strokeAttributes() -> String {
        let scale = strokeScale
        var text = " stroke=\"\(colorText(state.stroke))\" stroke-width=\"\(SVGWriter.number(max(0.01, state.lineWidth * scale)))\""
        if state.strokeAlpha < 1 { text += " stroke-opacity=\"\(SVGWriter.number(state.strokeAlpha))\"" }
        if state.cap == 1 { text += " stroke-linecap=\"round\"" } else if state.cap == 2 { text += " stroke-linecap=\"square\"" }
        if state.join == 1 { text += " stroke-linejoin=\"round\"" } else if state.join == 2 { text += " stroke-linejoin=\"bevel\"" }
        if state.join == 0 && state.miter != 4 { text += " stroke-miterlimit=\"\(SVGWriter.number(max(1, state.miter)))\"" }
        if !state.dash.isEmpty, state.dash.contains(where: { $0 > 0 }) {
            text += " stroke-dasharray=\"\(state.dash.map { SVGWriter.number($0 * scale) }.joined(separator: " "))\""
            if state.dashPhase != 0 { text += " stroke-dashoffset=\"\(SVGWriter.number(state.dashPhase * scale))\"" }
        }
        return text
    }
    private func colorText(_ color: Color) -> String { SVGWriter.hex(color.r, color.g, color.b) }

    // MARK: Color
    private func space(named name: String) -> Space {
        switch name {
        case "DeviceGray", "G", "CalGray": return Space(components: 1, cg: nil)
        case "DeviceRGB", "RGB", "CalRGB": return Space(components: 3, cg: nil)
        case "DeviceCMYK", "CMYK": return Space(components: 4, cg: nil)
        default: break
        }
        guard let object = resource("ColorSpace", name) else { return Space(components: 3, cg: nil) }
        let key = unsafeBitCast(object, to: Int.self)
        if let cached = spaces[key] { return cached }
        var result = Space(components: 3, cg: nil)
        var array: CGPDFArrayRef?
        var family: UnsafePointer<CChar>?
        if CGPDFObjectGetValue(object, .array, &array), let array, CGPDFArrayGetName(array, 0, &family), let family {
            switch String(cString: family) {
            case "ICCBased":
                var stream: CGPDFStreamRef?
                if CGPDFArrayGetStream(array, 1, &stream), let stream {
                    var count: CGPDFInteger = 3
                    if let dict = CGPDFStreamGetDictionary(stream) { CGPDFDictionaryGetInteger(dict, "N", &count) }
                    var format = CGPDFDataFormat.raw
                    let profile = CGPDFStreamCopyData(stream, &format).flatMap { CGColorSpace(iccData: $0) }
                    result = Space(components: Int(count), cg: profile)
                }
            case "CalGray", "DeviceGray": result = Space(components: 1, cg: nil)
            case "DeviceCMYK": result = Space(components: 4, cg: nil)
            default: result = Space(components: 3, cg: nil)
            }
        } else if let named = Self.objectName(object) { result = space(named: named) }
        spaces[key] = result
        return result
    }
    private static func objectName(_ object: CGPDFObjectRef) -> String? {
        var pointer: UnsafePointer<CChar>?
        return CGPDFObjectGetValue(object, .name, &pointer) ? pointer.map { String(cString: $0) } : nil
    }
    private func color(_ values: [CGFloat], in space: Space) -> Color {
        if let cg = space.cg, values.count == cg.numberOfComponents,
           let converted = CGColor(colorSpace: cg, components: values + [1])?.converted(to: Self.sRGB, intent: .defaultIntent, options: nil),
           let c = converted.components, c.count >= 3 {
            return Color(r: c[0], g: c[1], b: c[2])
        }
        switch values.count {
        case 1: return Color(r: values[0], g: values[0], b: values[0])
        case 3: return Color(r: values[0], g: values[1], b: values[2])
        case 4:
            let k = values[3]
            return Color(r: (1 - values[0]) * (1 - k), g: (1 - values[1]) * (1 - k), b: (1 - values[2]) * (1 - k))
        default: return Color()
        }
    }

    // MARK: Graphics state dictionaries
    private func applyExtGState(_ name: String) {
        guard let object = resource("ExtGState", name) else { return }
        var dict: CGPDFDictionaryRef?
        guard CGPDFObjectGetValue(object, .dictionary, &dict), let dict else { return }
        var value: CGPDFReal = 0
        if CGPDFDictionaryGetNumber(dict, "ca", &value) { state.fillAlpha = value }
        if CGPDFDictionaryGetNumber(dict, "CA", &value) { state.strokeAlpha = value }
        if CGPDFDictionaryGetNumber(dict, "LW", &value) { state.lineWidth = value }
        if CGPDFDictionaryGetNumber(dict, "ML", &value) { state.miter = value }
        var integer: CGPDFInteger = 0
        if CGPDFDictionaryGetInteger(dict, "LC", &integer) { state.cap = Int(integer) }
        if CGPDFDictionaryGetInteger(dict, "LJ", &integer) { state.join = Int(integer) }
    }

    // MARK: Fonts and text
    private func font(_ name: String) -> Font? {
        guard let object = resource("Font", name) else { return nil }
        let key = unsafeBitCast(object, to: Int.self)
        if let cached = fonts[key] { return cached }
        var dict: CGPDFDictionaryRef?
        guard CGPDFObjectGetValue(object, .dictionary, &dict), let dict else { return nil }
        let font = Font()
        var pointer: UnsafePointer<CChar>?
        let subtype = CGPDFDictionaryGetName(dict, "Subtype", &pointer) ? pointer.map { String(cString: $0) } ?? "" : ""
        let base = CGPDFDictionaryGetName(dict, "BaseFont", &pointer) ? pointer.map { String(cString: $0) } ?? "" : ""
        var descriptor: CGPDFDictionaryRef?
        if subtype == "Type0" {
            font.twoByte = true
            var descendants: CGPDFArrayRef?, cid: CGPDFDictionaryRef?
            if CGPDFDictionaryGetArray(dict, "DescendantFonts", &descendants), let descendants, CGPDFArrayGetDictionary(descendants, 0, &cid), let cid {
                var dw: CGPDFReal = 1000
                font.defaultWidth = CGPDFDictionaryGetNumber(cid, "DW", &dw) ? dw : 1000
                var w: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(cid, "W", &w), let w { Self.readCIDWidths(w, into: font) }
                CGPDFDictionaryGetDictionary(cid, "FontDescriptor", &descriptor)
            }
        } else {
            var first: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(dict, "FirstChar", &first)
            var widths: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(dict, "Widths", &widths), let widths {
                for i in 0..<CGPDFArrayGetCount(widths) {
                    var value: CGPDFReal = 0
                    if CGPDFArrayGetNumber(widths, i, &value) { font.widths[Int(first) + i] = value }
                }
            }
            if CGPDFDictionaryGetName(dict, "Encoding", &pointer), let pointer, String(cString: pointer) == "WinAnsiEncoding" { font.fallback = .windowsCP1252 }
            var encoding: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(dict, "Encoding", &encoding), let encoding { Self.readDifferences(encoding, into: font) }
            CGPDFDictionaryGetDictionary(dict, "FontDescriptor", &descriptor)
        }
        var toUnicode: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(dict, "ToUnicode", &toUnicode), let toUnicode {
            var format = CGPDFDataFormat.raw
            if let data = CGPDFStreamCopyData(toUnicode, &format) { Self.readCMap(data as Data, into: font) }
        }
        var flags: CGPDFInteger = 0
        var italicAngle: CGPDFReal = 0
        if let descriptor {
            CGPDFDictionaryGetInteger(descriptor, "Flags", &flags)
            CGPDFDictionaryGetNumber(descriptor, "ItalicAngle", &italicAngle)
        }
        let style = SVGWriter.font(base, fixedPitch: flags & 1 == 1)
        font.family = style.family; font.weight = style.weight; font.italic = style.italic || italicAngle != 0
        fonts[key] = font
        return font
    }
    private static func readCIDWidths(_ array: CGPDFArrayRef, into font: Font) {
        var i = 0
        let count = CGPDFArrayGetCount(array)
        while i < count {
            var start: CGPDFInteger = 0
            guard CGPDFArrayGetInteger(array, i, &start) else { return }
            var list: CGPDFArrayRef?
            if CGPDFArrayGetArray(array, i + 1, &list), let list {
                for j in 0..<CGPDFArrayGetCount(list) {
                    var value: CGPDFReal = 0
                    if CGPDFArrayGetNumber(list, j, &value) { font.widths[Int(start) + j] = value }
                }
                i += 2
            } else {
                var end: CGPDFInteger = 0, value: CGPDFReal = 0
                guard CGPDFArrayGetInteger(array, i + 1, &end), CGPDFArrayGetNumber(array, i + 2, &value), end >= start, end - start < 65536 else { return }
                for code in Int(start)...Int(end) { font.widths[code] = value }
                i += 3
            }
        }
    }
    private static let glyphNames: [String: String] = [
        "space": " ", "bullet": "•", "endash": "–", "emdash": "—", "periodcentered": "·", "quoteright": "’", "quoteleft": "‘",
        "quotedblleft": "“", "quotedblright": "”", "ellipsis": "…", "minus": "−", "multiply": "×", "arrowright": "→", "arrowleft": "←",
        "prime": "′", "degree": "°", "plusminus": "±", "greaterequal": "≥", "lessequal": "≤"
    ]
    private static func readDifferences(_ encoding: CGPDFDictionaryRef, into font: Font) {
        var differences: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(encoding, "Differences", &differences), let differences else { return }
        var code = 0
        for i in 0..<CGPDFArrayGetCount(differences) {
            var value: CGPDFInteger = 0
            var pointer: UnsafePointer<CChar>?
            if CGPDFArrayGetInteger(differences, i, &value) { code = Int(value) }
            else if CGPDFArrayGetName(differences, i, &pointer), let pointer {
                let name = String(cString: pointer)
                if let text = glyphNames[name] { font.unicode[code] = text }
                else if name.count == 1 { font.unicode[code] = name }
                else if name.hasPrefix("uni"), name.count == 7, let scalar = UInt32(name.dropFirst(3), radix: 16).flatMap(Unicode.Scalar.init) { font.unicode[code] = String(Character(scalar)) }
                code += 1
            }
        }
    }
    /// bfchar/bfrange entries of a ToUnicode CMap.
    static func cmapEntries(_ text: String) -> [Int: String] {
        var result: [Int: String] = [:]
        func hex(_ token: Substring) -> [UInt8] {
            let digits = token.filter(\.isHexDigit)
            var bytes: [UInt8] = []
            var index = digits.startIndex
            while index < digits.endIndex {
                let next = digits.index(index, offsetBy: 2, limitedBy: digits.endIndex) ?? digits.endIndex
                bytes.append(UInt8(digits[index..<next], radix: 16) ?? 0); index = next
            }
            return bytes
        }
        func code(_ bytes: [UInt8]) -> Int { bytes.reduce(0) { $0 << 8 | Int($1) } }
        func unicode(_ bytes: [UInt8]) -> String {
            var units: [UInt16] = []
            var i = 0
            while i + 1 < bytes.count { units.append(UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])); i += 2 }
            return String(decoding: units, as: UTF16.self)
        }
        func tokens(_ section: Substring) -> [Substring] {
            var list: [Substring] = []
            var i = section.startIndex
            while i < section.endIndex {
                let c = section[i]
                if c == "<" { let end = section[i...].firstIndex(of: ">") ?? section.endIndex; list.append(section[i..<min(section.endIndex, section.index(after: end))]); i = end < section.endIndex ? section.index(after: end) : end }
                else if c == "[" { let end = section[i...].firstIndex(of: "]") ?? section.endIndex; list.append(section[i..<min(section.endIndex, section.index(after: end))]); i = end < section.endIndex ? section.index(after: end) : end }
                else { i = section.index(after: i) }
            }
            return list
        }
        for (open, close, size) in [("beginbfchar", "endbfchar", 2), ("beginbfrange", "endbfrange", 3)] {
            var rest = text[...]
            while let start = rest.range(of: open), let end = rest[start.upperBound...].range(of: close) {
                let list = tokens(rest[start.upperBound..<end.lowerBound])
                var i = 0
                while i + size <= list.count {
                    if size == 2 { result[code(hex(list[i]))] = unicode(hex(list[i + 1])) }
                    else {
                        let low = code(hex(list[i])), high = code(hex(list[i + 1]))
                        if high >= low && high - low < 65536 {
                            if list[i + 2].hasPrefix("[") {
                                let targets = list[i + 2].dropFirst().split(separator: ">").map { hex($0) }
                                for (offset, target) in targets.enumerated() where low + offset <= high { result[low + offset] = unicode(target) }
                            } else {
                                var target = hex(list[i + 2])
                                for c in low...high {
                                    result[c] = unicode(target)
                                    if let last = target.indices.last { target[last] &+= 1 }
                                }
                            }
                        }
                    }
                    i += size
                }
                rest = rest[end.upperBound...]
            }
        }
        return result
    }
    private static func readCMap(_ data: Data, into font: Font) {
        for (code, text) in cmapEntries(String(decoding: data, as: UTF8.self)) { font.unicode[code] = text }
    }

    private func show(_ bytes: [UInt8], adjustments: [(index: Int, amount: CGFloat)] = []) {
        guard let font = state.font else { return }
        let size = state.fontSize, h = state.horizontalScale
        var x: CGFloat = 0
        var glyphs: [(x: CGFloat, text: String)] = []
        var codes: [Int] = []
        if font.twoByte { var i = 0; while i + 1 < bytes.count { codes.append(Int(bytes[i]) << 8 | Int(bytes[i + 1])); i += 2 } }
        else { codes = bytes.map(Int.init) }
        var nextAdjustment = 0
        for (index, code) in codes.enumerated() {
            while nextAdjustment < adjustments.count && adjustments[nextAdjustment].index == index {
                x -= adjustments[nextAdjustment].amount / 1000 * size * h; nextAdjustment += 1
            }
            let text = font.unicode[code] ?? (font.twoByte ? "" : String(data: Data([UInt8(code)]), encoding: font.fallback) ?? "")
            glyphs.append((x, text))
            let width = font.widths[code] ?? font.defaultWidth
            x += (width / 1000 * size + state.charSpacing + (!font.twoByte && code == 32 ? state.wordSpacing : 0)) * h
        }
        while nextAdjustment < adjustments.count { x -= adjustments[nextAdjustment].amount / 1000 * size * h; nextAdjustment += 1 }
        emitText(glyphs, font: font)
        textMatrix = CGAffineTransform(translationX: x, y: 0).concatenating(textMatrix)
    }
    private func emitText(_ glyphs: [(x: CGFloat, text: String)], font: Font) {
        guard state.renderMode != 3, state.renderMode != 7 else { return }
        var characters = "", xs: [CGFloat] = []
        for glyph in glyphs where !glyph.text.isEmpty {
            for (offset, scalar) in glyph.text.unicodeScalars.enumerated() {
                characters.unicodeScalars.append(scalar); xs.append(glyph.x + CGFloat(offset) * 0.01)
            }
        }
        guard !characters.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        // Local text coordinates run x right, y down; text space runs y up.
        let m = CGAffineTransform(a: state.horizontalScale, b: 0, c: 0, d: 1, tx: 0, ty: state.rise)
            .concatenating(textMatrix).concatenating(state.ctm).concatenating(flip)
        let local = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 0).concatenating(m)
        var attributes: String
        let k = local.a
        if abs(local.b) < 1e-6, abs(local.c) < 1e-6, k > 0, abs(local.d - k) < 1e-6 * max(1, k) {
            attributes = "x=\"\(xs.map { SVGWriter.number(local.tx + $0 / state.horizontalScale * k) }.joined(separator: " "))\" y=\"\(SVGWriter.number(local.ty))\" font-size=\"\(SVGWriter.number(state.fontSize * k))\""
        } else {
            attributes = "transform=\"matrix(\([local.a, local.b, local.c, local.d, local.tx, local.ty].map(SVGWriter.number).joined(separator: " ")))\" x=\"\(xs.map { SVGWriter.number($0 / state.horizontalScale) }.joined(separator: " "))\" y=\"0\" font-size=\"\(SVGWriter.number(state.fontSize))\""
        }
        attributes += " font-family=\"\(SVGWriter.escape(font.family))\""
        if font.weight != 400 { attributes += " font-weight=\"\(font.weight)\"" }
        if font.italic { attributes += " font-style=\"italic\"" }
        let fills = [0, 2, 4, 6].contains(state.renderMode), strokes = [1, 2, 5, 6].contains(state.renderMode)
        attributes += fills ? " fill=\"\(colorText(state.fill))\"" : " fill=\"none\""
        if fills && state.fillAlpha < 1 { attributes += " fill-opacity=\"\(SVGWriter.number(state.fillAlpha))\"" }
        if strokes { attributes += strokeAttributes() }
        let element = "<text \(attributes)>\(SVGWriter.escape(characters))</text>"
        // A clip path is read in the referencing element's space, so transformed text is clipped by a parent group.
        if let clip = state.clip { body.append(attributes.hasPrefix("transform") ? "<g clip-path=\"url(#\(clip))\">\(element)</g>" : element.replacingOccurrences(of: "<text ", with: "<text clip-path=\"url(#\(clip))\" ")) }
        else { body.append(element) }
    }
    private static func string(_ scanner: CGPDFScannerRef) -> [UInt8]? {
        var string: CGPDFStringRef?
        guard CGPDFScannerPopString(scanner, &string), let string, let bytes = CGPDFStringGetBytePtr(string) else { return nil }
        return Array(UnsafeBufferPointer(start: bytes, count: CGPDFStringGetLength(string)))
    }
    private func newLine(_ tx: CGFloat, _ ty: CGFloat) {
        lineMatrix = CGAffineTransform(translationX: tx, y: ty).concatenating(lineMatrix); textMatrix = lineMatrix
    }

    // MARK: Form XObjects
    private func drawObject(_ name: String) {
        guard let object = resource("XObject", name) else { return }
        var stream: CGPDFStreamRef?
        guard CGPDFObjectGetValue(object, .stream, &stream), let stream, let dict = CGPDFStreamGetDictionary(stream) else { return }
        var pointer: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dict, "Subtype", &pointer), let pointer, String(cString: pointer) == "Form" else { return }
        // A form without its own resources uses the page's.
        var resources: CGPDFDictionaryRef?
        if !CGPDFDictionaryGetDictionary(dict, "Resources", &resources), let pageDictionary = page.dictionary { CGPDFDictionaryGetDictionary(pageDictionary, "Resources", &resources) }
        guard let resources, let parent = streams.last else { return }
        stack.append(state)
        let savedPath = path
        var matrix: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dict, "Matrix", &matrix), let matrix, CGPDFArrayGetCount(matrix) == 6 {
            var v = [CGFloat](repeating: 0, count: 6)
            for i in 0..<6 { var n: CGPDFReal = 0; CGPDFArrayGetNumber(matrix, i, &n); v[i] = n }
            state.ctm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(state.ctm)
        }
        // A transparency group's constant alpha applies to the group as a whole.
        var group: CGPDFDictionaryRef?
        let grouped = CGPDFDictionaryGetDictionary(dict, "Group", &group) && state.fillAlpha < 1
        if grouped { body.append("<g opacity=\"\(SVGWriter.number(state.fillAlpha))\">"); state.fillAlpha = 1; state.strokeAlpha = 1 }
        let content = CGPDFContentStreamCreateWithStream(stream, resources, parent)
        path = CGMutablePath()
        scan(content)
        CGPDFContentStreamRelease(content)
        if grouped { body.append("</g>") }
        path = savedPath
        state = stack.removeLast()
    }

    // MARK: Operator table
    private static let operators: CGPDFOperatorTableRef = {
        let table = CGPDFOperatorTableCreate()!
        func on(_ name: String, _ callback: CGPDFOperatorCallback) { CGPDFOperatorTableSetCallback(table, name, callback) }
        on("q") { _, info in let c = SVGConverter.me(info); c.stack.append(c.state) }
        on("Q") { _, info in let c = SVGConverter.me(info); if let last = c.stack.popLast() { c.state = last } }
        on("cm") { s, info in let c = SVGConverter.me(info); if let v = SVGConverter.numbers(s, 6) { c.state.ctm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(c.state.ctm) } }
        on("w") { s, info in if let v = SVGConverter.numbers(s, 1) { SVGConverter.me(info).state.lineWidth = v[0] } }
        on("J") { s, info in if let v = SVGConverter.numbers(s, 1) { SVGConverter.me(info).state.cap = Int(v[0]) } }
        on("j") { s, info in if let v = SVGConverter.numbers(s, 1) { SVGConverter.me(info).state.join = Int(v[0]) } }
        on("M") { s, info in if let v = SVGConverter.numbers(s, 1) { SVGConverter.me(info).state.miter = v[0] } }
        on("d") { s, info in
            let c = SVGConverter.me(info)
            guard let phase = SVGConverter.numbers(s, 1) else { return }
            var array: CGPDFArrayRef?
            guard CGPDFScannerPopArray(s, &array), let array else { return }
            c.state.dash = (0..<CGPDFArrayGetCount(array)).map { i in var n: CGPDFReal = 0; CGPDFArrayGetNumber(array, i, &n); return n }
            c.state.dashPhase = phase[0]
        }
        on("gs") { s, info in if let n = SVGConverter.name(s) { SVGConverter.me(info).applyExtGState(n) } }
        on("CS") { s, info in let c = SVGConverter.me(info); if let n = SVGConverter.name(s) { c.state.strokeSpace = c.space(named: n); c.state.stroke = Color() } }
        on("cs") { s, info in let c = SVGConverter.me(info); if let n = SVGConverter.name(s) { c.state.fillSpace = c.space(named: n); c.state.fill = Color() } }
        let strokeColor: CGPDFOperatorCallback = { s, info in let c = SVGConverter.me(info); c.state.stroke = c.color(SVGConverter.numbers(s, c.state.strokeSpace.components) ?? [], in: c.state.strokeSpace) }
        let fillColor: CGPDFOperatorCallback = { s, info in let c = SVGConverter.me(info); c.state.fill = c.color(SVGConverter.numbers(s, c.state.fillSpace.components) ?? [], in: c.state.fillSpace) }
        on("SC", strokeColor); on("SCN", strokeColor); on("sc", fillColor); on("scn", fillColor)
        on("G") { s, info in let c = SVGConverter.me(info); c.state.strokeSpace = Space(components: 1, cg: nil); c.state.stroke = c.color(SVGConverter.numbers(s, c.state.strokeSpace.components) ?? [], in: c.state.strokeSpace) }
        on("g") { s, info in let c = SVGConverter.me(info); c.state.fillSpace = Space(components: 1, cg: nil); c.state.fill = c.color(SVGConverter.numbers(s, c.state.fillSpace.components) ?? [], in: c.state.fillSpace) }
        on("RG") { s, info in let c = SVGConverter.me(info); c.state.strokeSpace = Space(components: 3, cg: nil); c.state.stroke = c.color(SVGConverter.numbers(s, c.state.strokeSpace.components) ?? [], in: c.state.strokeSpace) }
        on("rg") { s, info in let c = SVGConverter.me(info); c.state.fillSpace = Space(components: 3, cg: nil); c.state.fill = c.color(SVGConverter.numbers(s, c.state.fillSpace.components) ?? [], in: c.state.fillSpace) }
        on("K") { s, info in let c = SVGConverter.me(info); c.state.strokeSpace = Space(components: 4, cg: nil); c.state.stroke = c.color(SVGConverter.numbers(s, c.state.strokeSpace.components) ?? [], in: c.state.strokeSpace) }
        on("k") { s, info in let c = SVGConverter.me(info); c.state.fillSpace = Space(components: 4, cg: nil); c.state.fill = c.color(SVGConverter.numbers(s, c.state.fillSpace.components) ?? [], in: c.state.fillSpace) }
        on("m") { s, info in let c = SVGConverter.me(info); if let v = SVGConverter.numbers(s, 2) { c.path.move(to: c.point(v[0], v[1])) } }
        on("l") { s, info in let c = SVGConverter.me(info); if let v = SVGConverter.numbers(s, 2), !c.path.isEmpty { c.path.addLine(to: c.point(v[0], v[1])) } }
        on("c") { s, info in let c = SVGConverter.me(info); if let v = SVGConverter.numbers(s, 6), !c.path.isEmpty { c.path.addCurve(to: c.point(v[4], v[5]), control1: c.point(v[0], v[1]), control2: c.point(v[2], v[3])) } }
        on("v") { s, info in let c = SVGConverter.me(info); if let v = SVGConverter.numbers(s, 4), !c.path.isEmpty { c.path.addCurve(to: c.point(v[2], v[3]), control1: c.path.currentPoint, control2: c.point(v[0], v[1])) } }
        on("y") { s, info in let c = SVGConverter.me(info); if let v = SVGConverter.numbers(s, 4), !c.path.isEmpty { let end = c.point(v[2], v[3]); c.path.addCurve(to: end, control1: c.point(v[0], v[1]), control2: end) } }
        on("h") { _, info in let c = SVGConverter.me(info); if !c.path.isEmpty { c.path.closeSubpath() } }
        on("re") { s, info in
            let c = SVGConverter.me(info)
            guard let v = SVGConverter.numbers(s, 4) else { return }
            c.path.move(to: c.point(v[0], v[1])); c.path.addLine(to: c.point(v[0] + v[2], v[1]))
            c.path.addLine(to: c.point(v[0] + v[2], v[1] + v[3])); c.path.addLine(to: c.point(v[0], v[1] + v[3])); c.path.closeSubpath()
        }
        on("S") { _, info in SVGConverter.me(info).paint(fill: false, stroke: true, evenOdd: false, close: false) }
        on("s") { _, info in SVGConverter.me(info).paint(fill: false, stroke: true, evenOdd: false, close: true) }
        on("f") { _, info in SVGConverter.me(info).paint(fill: true, stroke: false, evenOdd: false, close: false) }
        on("F") { _, info in SVGConverter.me(info).paint(fill: true, stroke: false, evenOdd: false, close: false) }
        on("f*") { _, info in SVGConverter.me(info).paint(fill: true, stroke: false, evenOdd: true, close: false) }
        on("B") { _, info in SVGConverter.me(info).paint(fill: true, stroke: true, evenOdd: false, close: false) }
        on("B*") { _, info in SVGConverter.me(info).paint(fill: true, stroke: true, evenOdd: true, close: false) }
        on("b") { _, info in SVGConverter.me(info).paint(fill: true, stroke: true, evenOdd: false, close: true) }
        on("b*") { _, info in SVGConverter.me(info).paint(fill: true, stroke: true, evenOdd: true, close: true) }
        on("n") { _, info in SVGConverter.me(info).paint(fill: false, stroke: false, evenOdd: false, close: false) }
        on("W") { _, info in SVGConverter.me(info).pendingClip = false }
        on("W*") { _, info in SVGConverter.me(info).pendingClip = true }
        on("BT") { _, info in let c = SVGConverter.me(info); c.textMatrix = .identity; c.lineMatrix = .identity }
        on("Tf") { s, info in let c = SVGConverter.me(info); if let v = SVGConverter.numbers(s, 1), let n = SVGConverter.name(s) { c.state.fontSize = v[0]; c.state.font = c.font(n) } }
        on("Tc") { s, info in if let v = SVGConverter.numbers(s, 1) { SVGConverter.me(info).state.charSpacing = v[0] } }
        on("Tw") { s, info in if let v = SVGConverter.numbers(s, 1) { SVGConverter.me(info).state.wordSpacing = v[0] } }
        on("Tz") { s, info in if let v = SVGConverter.numbers(s, 1) { SVGConverter.me(info).state.horizontalScale = v[0] / 100 } }
        on("TL") { s, info in if let v = SVGConverter.numbers(s, 1) { SVGConverter.me(info).state.leading = v[0] } }
        on("Ts") { s, info in if let v = SVGConverter.numbers(s, 1) { SVGConverter.me(info).state.rise = v[0] } }
        on("Tr") { s, info in if let v = SVGConverter.numbers(s, 1) { SVGConverter.me(info).state.renderMode = Int(v[0]) } }
        on("Td") { s, info in if let v = SVGConverter.numbers(s, 2) { SVGConverter.me(info).newLine(v[0], v[1]) } }
        on("TD") { s, info in let c = SVGConverter.me(info); if let v = SVGConverter.numbers(s, 2) { c.state.leading = -v[1]; c.newLine(v[0], v[1]) } }
        on("Tm") { s, info in
            let c = SVGConverter.me(info)
            if let v = SVGConverter.numbers(s, 6) { c.lineMatrix = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]); c.textMatrix = c.lineMatrix }
        }
        on("T*") { _, info in let c = SVGConverter.me(info); c.newLine(0, -c.state.leading) }
        on("Tj") { s, info in if let bytes = SVGConverter.string(s) { SVGConverter.me(info).show(bytes) } }
        on("'") { s, info in let c = SVGConverter.me(info); if let bytes = SVGConverter.string(s) { c.newLine(0, -c.state.leading); c.show(bytes) } }
        on("\"") { s, info in
            let c = SVGConverter.me(info)
            guard let bytes = SVGConverter.string(s), let v = SVGConverter.numbers(s, 2) else { return }
            c.state.wordSpacing = v[0]; c.state.charSpacing = v[1]; c.newLine(0, -c.state.leading); c.show(bytes)
        }
        on("TJ") { s, info in
            let c = SVGConverter.me(info)
            var array: CGPDFArrayRef?
            guard CGPDFScannerPopArray(s, &array), let array else { return }
            var bytes: [UInt8] = [], adjustments: [(index: Int, amount: CGFloat)] = []
            let width = c.state.font?.twoByte == true ? 2 : 1
            for i in 0..<CGPDFArrayGetCount(array) {
                var string: CGPDFStringRef?
                var number: CGPDFReal = 0
                if CGPDFArrayGetString(array, i, &string), let string, let pointer = CGPDFStringGetBytePtr(string) {
                    bytes += UnsafeBufferPointer(start: pointer, count: CGPDFStringGetLength(string))
                } else if CGPDFArrayGetNumber(array, i, &number) { adjustments.append((bytes.count / width, number)) }
            }
            c.show(bytes, adjustments: adjustments)
        }
        on("Do") { s, info in if let n = SVGConverter.name(s) { SVGConverter.me(info).drawObject(n) } }
        return table
    }()
}
