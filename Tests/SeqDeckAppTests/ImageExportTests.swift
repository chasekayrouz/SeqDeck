import AppKit
import SwiftUI
import Testing
@testable import SeqDeckApp
@testable import SeqDeckCore

/// Image export: the SVG writer, size and page logic, and headless renders of the real
/// map and sequence drawing code (no window, no app launch).
struct SVGWriterTests {
    @Test func numbersAreCompactAndLocaleFree() {
        #expect(SVGWriter.number(1) == "1")
        #expect(SVGWriter.number(2.5) == "2.5")
        #expect(SVGWriter.number(1.23456) == "1.235")
        #expect(SVGWriter.number(-0.0001) == "0")
        #expect(SVGWriter.number(-12.1) == "-12.1")
        #expect(SVGWriter.number(.nan) == "0")
    }

    @Test func fastNumbersMatchLocaleFormatting() {
        // The previous formatter, kept as the reference for the integer fast path.
        func reference(_ value: CGFloat) -> String {
            guard value.isFinite else { return "0" }
            let rounded = (value * 1000).rounded() / 1000
            if rounded == 0 { return "0" }
            if rounded == rounded.rounded() { return String(Int(rounded)) }
            var text = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), Double(rounded))
            while text.hasSuffix("0") { text.removeLast() }
            return text
        }
        var values: [CGFloat] = [0.0005, -0.0005, 0.0004999, 0.9995, -0.9995, 0.001, -0.001, 0.01, 0.1, 999.9999, 1e11 + 0.123, -1e11 - 0.5, 1e13 + 0.25]
        values += (0..<4_000).map { CGFloat($0) * 0.0137 - 27.4 } + (0..<500).map { CGFloat($0) * 123.4567 - 30_000 }
        for value in values { #expect(SVGWriter.number(value) == reference(value), "\(value)") }
    }

    @Test func pathElementsConvertToAbsoluteCommands() {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0)); path.addLine(to: CGPoint(x: 10, y: 0))
        path.addQuadCurve(to: CGPoint(x: 10, y: 10), control: CGPoint(x: 15, y: 5))
        path.addCurve(to: CGPoint(x: 0, y: 10), control1: CGPoint(x: 5, y: 15), control2: CGPoint(x: 0.5, y: 15.25))
        path.closeSubpath()
        #expect(SVGWriter.pathData(path) == "M0 0L10 0Q15 5 10 10C5 15 0.5 15.25 0 10Z")
        #expect(SVGWriter.pathData(CGMutablePath()) == "")
    }

    @Test func textAndAttributesAreEscaped() {
        #expect(SVGWriter.escape("A<&>\"' B") == "A&lt;&amp;&gt;&quot;&apos; B")
        // XML 1.0 cannot carry most control characters; tabs and newlines survive.
        #expect(SVGWriter.escape("a\u{1}b\u{FFFE}\tc") == "ab\tc")
        #expect(SVGWriter.escape("5′ → 3′ · ⚠") == "5′ → 3′ · ⚠")
    }

    @Test func documentHasViewBoxInPoints() {
        let svg = SVGWriter.document(size: CGSize(width: 120.5, height: 80), defs: ["<clipPath id=\"c\"/>"], body: ["<path d=\"M0 0\"/>"])
        #expect(svg.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg "))
        #expect(svg.contains("width=\"120.5\" height=\"80\" viewBox=\"0 0 120.5 80\""))
        #expect(svg.contains("<defs>\n<clipPath id=\"c\"/>\n</defs>"))
        #expect(svg.hasSuffix("</svg>\n"))
        #expect(!SVGWriter.document(size: CGSize(width: 1, height: 1), defs: [], body: []).contains("<defs>"))
    }

    @Test func colorsAreClampedHex() {
        #expect(SVGWriter.hex(1, 0, 0.5) == "#ff0080")
        #expect(SVGWriter.hex(-1, 2, 0) == "#00ff00")
    }

    @Test func fontNamesMapToFamiliesAndWeights() {
        let system = SVGWriter.font("AAAAAB+.SFNS-Regular_wdth_opsz110000_GRAD_wght24E0000", fixedPitch: false)
        #expect(system.weight == 600 && system.family.hasPrefix("'Helvetica Neue', -apple-system") && system.family.hasSuffix("sans-serif") && !system.italic)
        let mono = SVGWriter.font("AAAAAC+.SFNSMono-Medium", fixedPitch: true)
        #expect(mono.weight == 500 && mono.family.hasPrefix("Menlo, ui-monospace") && mono.family.hasSuffix("monospace"))
        let menlo = SVGWriter.font("Menlo-BoldItalic", fixedPitch: false)
        #expect(menlo.family.hasPrefix("'Menlo', Menlo") && menlo.weight == 700 && menlo.italic)
        #expect(SVGWriter.font("Helvetica-Light", fixedPitch: false).weight == 300)
        #expect(SVGWriter.font("Helvetica", fixedPitch: false).weight == 400)
    }

    @Test func toUnicodeCMapsParse() {
        let cmap = """
        2 beginbfchar
        <0003> <0020>
        <0010> <2032>
        endbfchar
        2 beginbfrange
        <0041> <0043> <0061>
        <0050> <0051> [<00B7> <2192>]
        endbfrange
        """
        let map = SVGConverter.cmapEntries(cmap)
        #expect(map[3] == " " && map[0x10] == "′")
        #expect(map[0x41] == "a" && map[0x42] == "b" && map[0x43] == "c")
        #expect(map[0x50] == "·" && map[0x51] == "→")
        #expect(map[0x44] == nil)
    }

    /// A PDF drawn the way the AppKit canvases draw (flipped, AppKit text) converts to SVG in
    /// the same top-left coordinates, with clipping, alpha, dashes and escaped text.
    @Test @MainActor func pdfPageConvertsToSVG() throws {
        let size = CGSize(width: 200, height: 100)
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        let context = try #require(CGContext(consumer: CGDataConsumer(data: data as CFMutableData)!, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.translateBy(x: 0, y: size.height); context.scaleBy(x: 1, y: -1)
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5))
        context.fill(CGRect(x: 10, y: 10, width: 50, height: 30))
        context.saveGState()
        context.clip(to: CGRect(x: 0, y: 50, width: 100, height: 50))
        context.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); context.setLineWidth(2); context.setLineDash(phase: 0, lengths: [3, 3])
        context.move(to: CGPoint(x: 5, y: 60)); context.addLine(to: CGPoint(x: 95, y: 60)); context.strokePath()
        context.restoreGState()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        ("A<B & C" as NSString).draw(at: CGPoint(x: 100, y: 20), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage(); context.closePDF()

        let svg = try SVGConverter.svg(fromPDF: data as Data)
        #expect(svg.contains("viewBox=\"0 0 200 100\""))
        #expect(svg.contains("<path d=\"M10 10L60 10L60 40L10 40Z\" fill=\"#ff0000\" fill-opacity=\"0.5\"/>"), "\(svg)")
        #expect(svg.contains("<clipPath id=\"clip1\"><path d=\"M0 100L100 100L100 50L0 50Z\"/></clipPath>"), "\(svg)")
        #expect(svg.contains("<path d=\"M5 60L95 60\" fill=\"none\" stroke=\"#0000ff\" stroke-width=\"2\" stroke-miterlimit=\"10\" stroke-dasharray=\"3 3\" clip-path=\"url(#clip1)\"/>"), "\(svg)")
        let text = try #require(svg.split(separator: "\n").first { $0.hasPrefix("<text ") })
        #expect(text.hasSuffix(">A&lt;B &amp; C</text>"))
        #expect(text.contains("font-family=\"Menlo, ui-monospace") && text.contains("font-weight=\"500\"") && text.contains("font-size=\"12\""))
        // One x per character from the PDF's own advances: monospaced, so evenly spaced.
        let xs = try #require(text.split(separator: "\"").dropFirst().first).split(separator: " ").compactMap { Double($0) }
        #expect(xs.count == 7 && abs(xs[0] - 100) < 0.01)
        let steps = zip(xs, xs.dropFirst()).map { $1 - $0 }
        #expect(steps.allSatisfy { abs($0 - steps[0]) < 0.01 && $0 > 6 && $0 < 9 })
        #expect(!svg.contains("clip-path=\"url(#clip1)\">A"), "text after restoreGState is not clipped")
    }
}

struct ImageExportLimitTests {
    @Test func pngLimits() {
        #expect(ImageExportLimits.pixels(CGSize(width: 100.2, height: 50), scale: 3) == (301, 150))
        #expect(ImageExportLimits.pngProblem(CGSize(width: 1200, height: 900), scale: 3) == nil)
        #expect(ImageExportLimits.pngProblem(CGSize(width: 9000, height: 100), scale: 2) != nil)      // side
        #expect(ImageExportLimits.pngProblem(CGSize(width: 5000, height: 5000), scale: 2) != nil)     // area
        #expect(ImageExportLimits.pngProblem(CGSize(width: 5000, height: 5000), scale: 1) == nil)
    }

    @Test func svgAndPageLimits() {
        #expect(ImageExportLimits.svgProblem(CGSize(width: 800, height: 149_000)) == nil)
        #expect(ImageExportLimits.svgProblem(CGSize(width: 800, height: 151_000)) != nil)
        #expect(ImageExportLimits.pageHeight(width: 400) == 720)
        #expect(ImageExportLimits.pageHeight(width: 1000) == 1300)
    }

    @Test func widthsAreClamped() {
        var options = ImageExportOptions()
        options.width = 50; #expect(options.clampedWidth == 200)
        options.width = 1e9; #expect(options.clampedWidth == 10_000)
        options.width = .nan; #expect(options.clampedWidth == 1200)
    }

    @Test func rowBandsMerge() {
        #expect(ImageExportPagination.bands([5, 1, 2, 3, 9, 8, 2]) == [1...3, 5...5, 8...9])
        #expect(ImageExportPagination.bands([]).isEmpty)
    }

    @Test func pagesBreakBetweenRows() {
        let heights: [CGFloat] = [100, 100, 100, 300, 50]
        var y: CGFloat = 0
        let rows = heights.map { h -> CGRect in defer { y += h }; return CGRect(x: 0, y: y, width: 500, height: h) }
        let pages = ImageExportPagination.pages([rows], maxHeight: 250, gap: 14)
        #expect(pages.count == 4)
        #expect(pages[0] == [rows[0].union(rows[1])])
        #expect(pages[1] == [rows[2]])
        #expect(pages[2] == [rows[3]], "a row taller than a page gets its own page")
        #expect(pages[3] == [rows[4]])
        // Separate bands stack on one page with a gap; nil means a single page.
        let single = ImageExportPagination.pages([[rows[0]], [rows[2], rows[3]]], maxHeight: nil, gap: 14)
        #expect(single.count == 1 && single[0] == [rows[0], rows[2].union(rows[3])])
        #expect(ImageExportPagination.height(of: single[0], gap: 14) == CGFloat(514))
        // The gap counts toward the page height.
        let gapped = ImageExportPagination.pages([[rows[0]], [rows[1]]], maxHeight: 210, gap: 14)
        #expect(gapped.count == 2)
        #expect(ImageExportPagination.pages([[], []], maxHeight: 100, gap: 14).isEmpty)
    }

    @Test func fileNamesAreSafe() async throws {
        try await MainActor.run {
            let figure = try #require(try ImageExportRenderTests.gelFigure(samples: 1))
            let canvas = GelExportCanvas(figure: figure, size: CGSize(width: 400, height: 300))
            let target = ImageExportTarget(view: .gel, name: "Virtual Gel", recordName: "pUC19/v2: final", recordLength: 10, source: .canvas(canvas))
            #expect(target.fileName(.svg) == "pUC19-v2- final Virtual Gel.svg")
        }
    }

    @Test func comparisonExtentsAreNamedForAlignments() {
        #expect(SequenceExportExtent.allCases.map { $0.title(.comparison) } == ["Visible Area", "Selected Columns", "Whole Alignment"])
        #expect(SequenceExportExtent.allCases.map { $0.title(.sequence) } == ["Visible Area", "Selected Rows", "Whole Sequence"])
    }
}

/// Headless renders of the real drawing code through the export pipeline.
@MainActor struct ImageExportRenderTests {
    // GenBank U62637.1, bases 1342–1454 (inclusive), repeated 30 times.
    static let dna = String(repeating: "ATGGCTAGCAAAGGAGAAGAACTTTTCACTGGAGTTGTCCCAATTCTTGTTGAATTAGATGGTGATGTTAATGGGCACAAATTTTCTGTCAGTGGAGAGGGTGAAGGTGATGC", count: 30)

    func record(_ topology: Topology) throws -> DNARecord {
        let length = Self.dna.count
        let features = try [AnnotationForms.newFeature(type: "CDS", label: "gfp-like", location: "1..720", length: length),
                            AnnotationForms.newFeature(type: "promoter", label: "pTest", location: "complement(900..1100)", length: length).replacing(ordinal: 1)]
        let summary = RecordSummary(id: UUID().uuidString, folderID: nil, name: "Export Test", folderPath: "", length: length, sourceName: "test.gb",
                                    importedAt: "", deletedAt: nil, currentVersionID: UUID().uuidString, topology: topology)
        return DNARecord(summary: summary, bases: Self.dna, originalHeader: "", sha256: Repository.digest(Data(Self.dna.utf8)),
                         topology: topology, metadata: nil, features: features)
    }

    func map(_ record: DNARecord, mode: SequenceViewMode, selection: SequenceSelection? = nil) -> MoleculeMapView {
        MoleculeMapView(record: record, mode: mode, selectedFeatureID: nil, selectedBases: nil, selection: selection,
                        selectedFragment: nil, sites: [], selectedSite: nil, zoom: mode == .linear ? 2 : 1,
                        onFeature: { _ in }, onSite: { _ in }, onInterval: { _ in })
    }

    func pages(_ pdf: Data) throws -> [CGRect] {
        let document = try #require(CGPDFDocument(CGDataProvider(data: pdf as CFData)!))
        return (0..<document.numberOfPages).compactMap { document.page(at: $0 + 1)?.getBoxRect(.mediaBox) }
    }

    @Test func plasmidMapRendersAllThreeFormats() async throws {
        let record = try record(.circular)
        let canvas = MapExportCanvas(map: map(record, mode: .plasmid), viewport: CGSize(width: 640, height: 520))
        let target = ImageExportTarget(view: .map, name: canvas.name, recordName: record.summary.name, recordLength: record.summary.length, source: .canvas(canvas))
        var options = ImageExportOptions()
        let plan = target.plan(options, selectionAvailable: false)
        #expect(plan.problem == nil && plan.pages.count == 1 && plan.pages[0].width >= 640)
        let pdf = try await ImageExportRenderer.pdf(target, plan: plan, options: options)
        let boxes = try pages(pdf)
        #expect(boxes.count == 1 && boxes[0].size == plan.pages[0])

        let svg = String(decoding: try ImageExportRenderer.encode(pdf, format: .svg, scale: 1), as: UTF8.self)
        #expect(svg.contains("viewBox=\"0 0 \(SVGWriter.number(plan.pages[0].width)) \(SVGWriter.number(plan.pages[0].height))\""))
        #expect(svg.contains(">Export Test</text>"), "the center title is text")
        let first = try #require(svg.split(separator: "\n").first { $0.hasPrefix("<path ") })
        let (w, h) = (SVGWriter.number(plan.pages[0].width), SVGWriter.number(plan.pages[0].height))
        #expect(first == "<path d=\"M0 \(h)L\(w) \(h)L\(w) 0L0 0Z\" fill=\"#ffffff\"/>", "white page first: \(first)")
        #expect(svg.components(separatedBy: "<path ").count > 20)

        let png = try ImageExportRenderer.encode(pdf, format: .png, scale: 2)
        let image = try #require(CGImageSourceCreateWithData(png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.width == Int((plan.pages[0].width * 2).rounded(.up)) && image.height == Int((plan.pages[0].height * 2).rounded(.up)))

        // Dark rendering on the view background: a near-black page, light text.
        options.appearance = .dark; options.background = .view
        let dark = String(decoding: try ImageExportRenderer.encode(try await ImageExportRenderer.pdf(target, plan: plan, options: options), format: .svg, scale: 1), as: UTF8.self)
        let fill = try #require(dark.range(of: "fill=\"#").map { String(dark[$0.upperBound...].prefix(6)) })
        #expect(Int(fill.prefix(2), radix: 16)! < 0x40, "page fill \(fill)")
        // Transparent: no page rectangle at all.
        options.background = .transparent
        let clear = String(decoding: try ImageExportRenderer.encode(try await ImageExportRenderer.pdf(target, plan: plan, options: options), format: .svg, scale: 1), as: UTF8.self)
        #expect(clear.components(separatedBy: "<path ").count == dark.components(separatedBy: "<path ").count - 1)
    }

    @Test func mapSelectionIsDrawnOnlyWhenIncluded() async throws {
        let record = try record(.linear)
        let selection = SequenceSelection(region: SequenceRegion(start: 100, count: 400, length: record.summary.length, circular: false)!)
        let canvas = MapExportCanvas(map: map(record, mode: .linear, selection: selection), viewport: CGSize(width: 500, height: 400))
        #expect(canvas.exportSize(width: nil).width == 1000, "a zoomed Linear Map exports its whole canvas")
        #expect(canvas.viewport(width: 1600) == CGSize(width: 800, height: 400))
        #expect(canvas.exportSize(width: 1600).width == 1600)
        let target = ImageExportTarget(view: .map, name: canvas.name, recordName: "x", recordLength: record.summary.length, source: .canvas(canvas))
        var options = ImageExportOptions()
        func svg() async throws -> String {
            let pdf = try await ImageExportRenderer.pdf(target, plan: target.plan(options, selectionAvailable: true), options: options)
            return String(decoding: try ImageExportRenderer.encode(pdf, format: .svg, scale: 1), as: UTF8.self)
        }
        let without = try await svg()
        options.includeSelection = true
        let with = try await svg()
        #expect(with.components(separatedBy: "<path ").count > without.components(separatedBy: "<path ").count)
        #expect(with.contains("401–500 · 400 bp") || with.contains("101–500"), "selection readout")
        #expect(!without.contains("400 bp</text>"))
    }

    @Test func sequenceExportsPagesAndSelectedRows() async throws {
        let record = try record(.linear)
        let view = NucleotideView(frame: CGRect(x: 0, y: 0, width: 760, height: 500))
        view.configure(options: SequenceDisplayOptions(), uniqueEnzymes: [], hover: nil, onCodon: nil, motifForward: [], motifReverse: [])
        let selection = SequenceSelection(region: SequenceRegion(start: 130, count: 20, length: record.summary.length, circular: false)!)
        view.setRecord(record, selection: selection, onSelection: { _ in })
        view.fit(width: 760)
        #expect(view.exportRows.count > 20)
        let target = ImageExportTarget(view: .sequence, name: "Sequence Map", recordName: "x", recordLength: record.summary.length, source: .paged(view))

        var options = ImageExportOptions()
        options.extent = .whole
        let plan = target.plan(options, selectionAvailable: true)
        #expect(plan.pages.count > 1 && plan.pages.allSatisfy { $0.width == 760 && $0.height <= ImageExportLimits.pageHeight(width: 760) })
        let pdf = try await ImageExportRenderer.pdf(target, plan: plan, options: options)
        #expect(try pages(pdf).map(\.size) == plan.pages)

        options.extent = .selection; options.format = .svg
        let rows = view.exportSelectedRows
        #expect(!rows.isEmpty && rows.count <= 2)
        let selected = target.plan(options, selectionAvailable: true)
        #expect(selected.pages.count == 1 && selected.problem == nil)
        func svg(_ options: ImageExportOptions) async throws -> String {
            let pdf = try await ImageExportRenderer.pdf(target, plan: target.plan(options, selectionAvailable: true), options: options)
            return String(decoding: try ImageExportRenderer.encode(pdf, format: .svg, scale: 1), as: UTF8.self)
        }
        let without = try await svg(options)
        let firstRow = rows[0] * view.columns
        let bases = String(Self.dna.dropFirst(firstRow).prefix(view.columns))
        #expect(without.contains(">\(bases)</text>"), "bases stay text")
        options.includeSelection = true
        let with = try await svg(options)
        #expect(with.components(separatedBy: "<path ").count > without.components(separatedBy: "<path ").count)
        // Drawing for export leaves the live view's state alone.
        #expect(view.paintsBackground && view.exportSelectedRows == rows)

        options.extent = .selection
        #expect(target.plan(options, selectionAvailable: false).problem != nil)
        options.format = .png; options.extent = .whole; options.scale = 3
        let tall = target.plan(options, selectionAvailable: true)
        #expect(tall.pages.count == 1)
        #expect((tall.problem != nil) == (ImageExportLimits.pngProblem(tall.pages[0], scale: 3) != nil))
    }

    /// Optional synthetic render artifacts for headless visual inspection.
    func saveArtifacts(_ pdf: Data, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["SEQDECK_RENDER_ARTIFACTS"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for format in ImageExportFormat.allCases {
            try ImageExportRenderer.encode(pdf, format: format, scale: 2)
                .write(to: directory.appendingPathComponent(name + "." + format.fileExtension))
        }
    }

    // MARK: Virtual gel

    /// A deterministic, unrepetitive circular test molecule.
    static func randomDNA(_ count: Int, seed: UInt64) -> String {
        var state = seed
        return String((0..<count).map { _ -> Character in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Array("ACGT")[Int(state >> 62)]
        })
    }

    static func gelRecord() throws -> DNARecord {
        let bases = randomDNA(5_000, seed: 7)
        let summary = RecordSummary(id: "gel-record", folderID: nil, name: "Gel Test", folderPath: "", length: bases.count, sourceName: "test.gb",
                                    importedAt: "", deletedAt: nil, currentVersionID: "v1", topology: .circular)
        return DNARecord(summary: summary, bases: bases, originalHeader: "", sha256: Repository.digest(Data(bases.utf8)),
                         topology: .circular, metadata: nil, features: [])
    }

    /// Ladders on both sides and up to three samples: uncut, one cutter, then two cutters.
    static func gelFigure(samples: Int, ladders: [String] = ["N3200", "SM1331"]) throws -> GelFigure? {
        let record = try gelRecord()
        let sites = RestrictionAnalysis.analyze(bases: record.bases, topology: .circular)
        let cutters = RestrictionCatalog.enzymes.filter { (2...4).contains(sites[$0.name]?.count ?? 0) }
        let lanes: [[RestrictionEnzyme]] = [[], Array(cutters.prefix(1)), Array(cutters.dropFirst(1).prefix(2))]
        let specs = lanes.prefix(samples).map { enzymes in
            (GelLaneSpec(enzymes: enzymes.map(\.name)),
             VirtualDigest.run(length: record.summary.length, topology: .circular, sites: enzymes.flatMap { sites[$0.name] ?? [] }, enzymes: enzymes))
        }
        return GelFigure(record: record, ladders: ladders.compactMap(LadderCatalog.ladder(id:)), samples: Array(specs))
    }

    @Test func virtualGelExportsEveryLaneInAllThreeFormats() async throws {
        let figure = try #require(try Self.gelFigure(samples: 3))
        #expect(figure.lanes.count == 5 && figure.sampleCount == 3 && figure.hasUncutCircle)
        #expect(figure.lanes.first?.ladder != nil && figure.lanes.last?.ladder != nil)
        let onScreen = CGSize(width: 900, height: 460)
        let pin = GelPin(lane: figure.lanes[2].id, bands: [0])
        let canvas = GelExportCanvas(figure: figure, size: onScreen, pinned: pin)
        // As shown: the gel panel only (the workspace centres it in the wider view).
        let panel = GelLayout(size: onScreen, figure: figure).panel
        #expect(panel.width < onScreen.width && canvas.exportSize(width: nil) == CGSize(width: panel.width, height: 460))
        #expect(canvas.exportSize(width: 1200) == CGSize(width: 1200, height: (460 * 1200 / panel.width).rounded()))
        let target = ImageExportTarget(view: .gel, name: "Virtual Gel", recordName: "Gel Test", recordLength: 5_000, source: .canvas(canvas))
        var options = ImageExportOptions()
        let plan = target.plan(options, selectionAvailable: true)
        #expect(plan.problem == nil && plan.pages == [canvas.exportSize(width: nil)])

        let pdf = try await ImageExportRenderer.pdf(target, plan: plan, options: options)
        #expect(try pages(pdf).map(\.size) == plan.pages)
        try saveArtifacts(pdf, name: "gel-three-samples-two-ladders")
        func svg(_ options: ImageExportOptions) async throws -> String {
            let pdf = try await ImageExportRenderer.pdf(target, plan: target.plan(options, selectionAvailable: true), options: options)
            return String(decoding: try ImageExportRenderer.encode(pdf, format: .svg, scale: 1), as: UTF8.self)
        }
        let text = try await svg(options)
        // Every lane caption and both ladders, as text.
        for caption in figure.lanes.map(\.caption) {
            for word in caption.split(separator: " ").prefix(1) { #expect(text.contains(">\(word)"), "caption \(caption)") }
        }
        #expect(text.contains(">Uncut</text>") && text.contains("linear equiv"), "uncut lane and its caveat")
        #expect(text.contains("stroke-dasharray=\"3 2\""), "the dashed uncut-circle band")
        // Sizes beside both ladders: NEB's 500/517 doublet on the left, GeneRuler's 75 bp on the right.
        #expect(text.contains(">517</text>") && text.contains(">75</text>"))
        #expect(text.contains(">1 kb Plus</text>") && text.contains(">GeneRuler 1 kb Plus</text>"))
        // Mass-scaled brightness: sample bands are drawn at more than one opacity.
        let opacities = Set(text.split(separator: "\n").compactMap { line -> Substring? in
            guard line.contains("fill=\"#dbf7ff\""), let range = line.range(of: "fill-opacity=\"") else { return nil }
            return line[range.upperBound...].prefix { $0 != "\"" }
        })
        #expect(opacities.count > 2, "band opacities \(opacities)")
        // The pinned band is outlined only with the selection; hover chrome never is.
        options.includeSelection = true
        let selected = try await svg(options)
        #expect(selected.components(separatedBy: "<path ").count == text.components(separatedBy: "<path ").count + 1)
        #expect(!text.contains("stroke=\"#ff9500\"") && !text.contains("stroke=\"#ff9f0a\""))

        let png = try ImageExportRenderer.encode(pdf, format: .png, scale: 2)
        let image = try #require(CGImageSourceCreateWithData(png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.width == Int((plan.pages[0].width * 2).rounded(.up)) && image.height == Int((plan.pages[0].height * 2).rounded(.up)))

        // A chosen width scales the whole figure rather than widening the margins.
        options.customWidth = true; options.width = 1200; options.includeSelection = false
        let wide = try await svg(options)
        #expect(wide.contains("viewBox=\"0 0 1200 "))
        #expect(wide.components(separatedBy: "<path ").count == text.components(separatedBy: "<path ").count)
    }

    // MARK: Multiple alignment

    static func multipleAlignment(reads: Int) throws -> (MultipleAlignment, [SequenceFeature]) {
        let dna = randomDNA(900, seed: 11)
        let length = dna.count
        let reference = ComparisonInput(id: "reference", name: "Reference", bases: dna, topology: .linear)
        func mutated(_ range: Range<Int>, substitute: Int?, insert: Int?) -> String {
            var bases = Array(dna.utf8)[range]
            if let substitute { let i = range.lowerBound + substitute; bases[i] = bases[i] == 65 ? 67 : 65 }
            var text = String(decoding: bases, as: UTF8.self)
            if let insert { text.insert(contentsOf: "GGG", at: text.index(text.startIndex, offsetBy: insert)) }
            return text
        }
        let queries = [ComparisonInput(id: "read-1", name: "read-1", bases: mutated(20..<700, substitute: 100, insert: nil)),
                       ComparisonInput(id: "read-2", name: "read-2", bases: mutated(150..<880, substitute: 300, insert: 200)),
                       ComparisonInput(id: "read-3", name: "read-3", bases: mutated(40..<600, substitute: nil, insert: nil))].prefix(reads)
        let msa = try MultipleAlignment.build(reference: reference, queries: Array(queries), intent: .partial)
        let features = [try AnnotationForms.newFeature(type: "CDS", label: "orf", location: "31..630", length: length)]
        return (msa, features)
    }

    @Test func alignmentSelectionChangesRedrawOnlyChangedColumns() {
        func changed(_ old: Range<Int>?, _ new: Range<Int>?) -> Set<Int> {
            Set(MultipleAlignmentGrid.changedColumns(old, new).flatMap { $0 })
        }
        // Dragging one column further redraws one column, not the whole selection.
        #expect(MultipleAlignmentGrid.changedColumns(100..<110, 100..<111) == [110..<111])
        #expect(MultipleAlignmentGrid.changedColumns(100..<110, 100..<110).isEmpty)
        #expect(changed(nil, 5..<8) == [5, 6, 7] && changed(5..<8, nil) == [5, 6, 7] && changed(nil, nil).isEmpty)
        // Every column selected in exactly one of the two ranges is covered.
        let ranges: [Range<Int>?] = [nil, 0..<0, 0..<4, 2..<6, 3..<4, 5..<9, 8..<12, 0..<12]
        for old in ranges {
            for new in ranges {
                let flipped = (0..<14).filter { (old?.contains($0) ?? false) != (new?.contains($0) ?? false) }
                #expect(Set(flipped).isSubset(of: changed(old, new)), "\(String(describing: old)) → \(String(describing: new))")
            }
        }
    }

    @Test func multipleAlignmentExportsVisibleSelectedAndWhole() async throws {
        let (msa, features) = try Self.multipleAlignment(reads: 3)
        #expect(msa.rows.count == 4 && msa.comparisons.allSatisfy(\.placed))
        let translations = try msa.comparisons.map { try AlignmentConsequences.analyze($0, features: features) as AlignmentTranslation? }
        let plain = MultipleAlignmentRenderer(alignment: msa, translations: translations, showTranslations: false, threeLetter: false, dots: false)
        let amino = MultipleAlignmentRenderer(alignment: msa, translations: translations, showTranslations: true, threeLetter: false, dots: false)
        #expect(amino.lanes == 1 && amino.rowHeight > plain.rowHeight)
        // The on-screen container: 900 × 420 pt, scrolled 220 pt right.
        let visible = CGRect(x: 220, y: 0, width: 900, height: 420)
        let canvas = MultipleAlignmentExportCanvas(renderer: amino, visible: visible, selection: 300..<320, selectedRow: 2)
        let perBlock = canvas.blocks[0].count
        #expect(perBlock % 10 == 0 && canvas.blocks.count == (msa.columns.count + perBlock - 1) / perBlock)
        #expect(canvas.blocks.last?.upperBound == msa.columns.count && canvas.exportRows.count == canvas.blocks.count)
        #expect(canvas.exportSelectedRows == [300 / perBlock])
        #expect(canvas.visibleColumns == 20..<84 && canvas.visibleRows == 0..<4)
        #expect(canvas.exportVisibleRect.size == CGSize(width: 896, height: (amino.header + amino.size.height).rounded(.up)))
        let target = ImageExportTarget(view: .comparison, name: "Multiple Alignment", recordName: "x", recordLength: msa.columns.count, source: .paged(canvas))

        func svg(_ canvas: MultipleAlignmentExportCanvas, _ options: ImageExportOptions) async throws -> String {
            let target = ImageExportTarget(view: .comparison, name: "Multiple Alignment", recordName: "x", recordLength: msa.columns.count, source: .paged(canvas))
            let plan = target.plan(options, selectionAvailable: true)
            #expect(plan.problem == nil)
            let pdf = try await ImageExportRenderer.pdf(target, plan: plan, options: options)
            try saveArtifacts(pdf, name: "msa-\(options.extent.id)-\(canvas.exportVisibleRect.width)-\(options.appearance.id)")
            return String(decoding: try ImageExportRenderer.encode(pdf, format: .svg, scale: 1), as: UTF8.self)
        }
        // Visible area: what the view shows, with the ruler, consensus and every read's name.
        var options = ImageExportOptions()
        options.format = .svg
        let shown = try await svg(canvas, options)
        #expect(shown.contains(">Reference position</text>") && shown.contains(">Consensus</text>"))
        for name in ["read-1", "read-2", "read-3"] { #expect(shown.contains(name), "\(name)") }
        let reference = Array(msa.rows[0].bases)
        let scrolledColumn = Int((220 - amino.pad) / amino.cell) + 2
        #expect(shown.contains(String(decoding: reference[scrolledColumn..<(scrolledColumn + 6)], as: UTF8.self)), "scrolled grid")
        #expect(!shown.contains(">" + String(decoding: reference[0..<12], as: UTF8.self)), "columns scrolled out of view are not drawn")

        // Selected columns: one block, starting at its first column; amino-acid rows add text.
        options.extent = .selection
        let block = try await svg(canvas, options)
        let first = 300
        #expect(block.contains(">" + String(decoding: reference[first..<(first + 8)], as: UTF8.self)))
        #expect(target.plan(options, selectionAvailable: true).pages.first?.width == amino.gutter + 2 * amino.pad + 20 * amino.cell)
        let withoutAmino = try await svg(MultipleAlignmentExportCanvas(renderer: plain, visible: visible, selection: 300..<320, selectedRow: 2), options)
        #expect(block.components(separatedBy: "<text ").count > withoutAmino.components(separatedBy: "<text ").count, "amino-acid rows")
        options.includeSelection = true
        let highlighted = try await svg(canvas, options)
        #expect(highlighted.components(separatedBy: "<path ").count > block.components(separatedBy: "<path ").count)

        // Whole alignment: every block, paginated in PDF; drawing leaves the snapshot alone.
        options.extent = .whole; options.format = .pdf; options.includeSelection = false
        let plan = target.plan(options, selectionAvailable: true)
        #expect(plan.problem == nil && plan.pages.allSatisfy { $0.width == 900 && $0.height <= ImageExportLimits.pageHeight(width: 900) })
        #expect(plan.slices.flatMap { $0 }.reduce(0) { $0 + $1.height } >= canvas.exportRows.reduce(0) { $0 + $1.height })
        let pdf = try await ImageExportRenderer.pdf(target, plan: plan, options: options)
        #expect(try pages(pdf).map(\.size) == plan.pages)
        options.format = .svg
        let whole = try await svg(canvas, options)
        #expect(whole.components(separatedBy: ">Reference position</text>").count - 1 == canvas.blocks.count, "a ruler per block")
        // Narrow alignments are not padded to the on-screen width.
        let (short, _) = try Self.multipleAlignment(reads: 2)
        let tiny = MultipleAlignmentRenderer(alignment: short, translations: [], showTranslations: false, threeLetter: false, dots: false)
        let narrow = MultipleAlignmentExportCanvas(renderer: tiny, visible: CGRect(x: 0, y: 0, width: 40_000, height: 300), selection: nil, selectedRow: nil)
        #expect(narrow.bounds.width == (tiny.gutter + tiny.size.width).rounded(.up) && narrow.blocks == [0..<short.columns.count])
    }
    @Test func scrolledMultipleExportKeepsOnlyCompleteCellsAndProteinRows() async throws {
        let (msa, features) = try Self.multipleAlignment(reads: 3)
        let translations = try msa.comparisons.map { try AlignmentConsequences.analyze($0, features: features) as AlignmentTranslation? }
        let renderer = MultipleAlignmentRenderer(alignment: msa, translations: translations, showTranslations: true, threeLetter: true, dots: true)
        let canvas = MultipleAlignmentExportCanvas(renderer: renderer, visible: CGRect(x: 223, y: 30, width: 803, height: 175), selection: nil, selectedRow: nil)
        #expect(canvas.visibleColumns == 20..<75 && canvas.visibleRows == 1..<3)
        #expect(canvas.exportVisibleRect.width <= 803 && canvas.exportVisibleRect.height <= 175)
        let target = ImageExportTarget(view: .comparison, name: "Multiple", recordName: "x", recordLength: msa.columns.count, source: .paged(canvas))
        var options = ImageExportOptions(); options.appearance = .dark; options.background = .view
        let plan = target.plan(options, selectionAvailable: false)
        #expect(plan.pages == [canvas.exportVisibleRect.size])
        let pdf = try await ImageExportRenderer.pdf(target, plan: plan, options: options)
        let svg = String(decoding: try ImageExportRenderer.encode(pdf, format: .svg, scale: 1), as: UTF8.self)
        #expect(svg.contains("read-1") && svg.contains("read-2") && !svg.contains("read-3"))
        #expect(!svg.contains("Reference · Reference"))
        #expect(svg.contains("orf"), "protein lane labels accompany the two complete rows")
        try saveArtifacts(pdf, name: "msa-scrolled-complete-rows-three-letter-dark")
    }

    @Test func pairwiseExportRetainsProteinRowsAndRejectsChangedPlan() async throws {
        let (msa, features) = try Self.multipleAlignment(reads: 3)
        let result = msa.comparisons[0]
        let translation = try AlignmentConsequences.analyze(result, features: features)
        let view = ComparisonBasesView(result: result, features: features, translation: translation)
        view.selection = 300..<320
        let target = ImageExportTarget(view: .comparison, name: "Pairwise", recordName: "x", recordLength: result.columns.count, source: .paged(view))
        var options = ImageExportOptions(); options.extent = .selection
        let plan = target.plan(options, selectionAvailable: true)
        let pdf = try await ImageExportRenderer.pdf(target, plan: plan, options: options)
        #expect(try pages(pdf).map(\.size) == plan.pages)
        try saveArtifacts(pdf, name: "pairwise-selected-protein-rows")
        view.fit(810)
        await #expect(throws: ImageExportError.self) { try await ImageExportRenderer.pdf(target, plan: plan, options: options) }
        let cancelled = Task { @MainActor in try await ImageExportRenderer.pdf(target, plan: target.plan(options, selectionAvailable: true), options: options) }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

}
