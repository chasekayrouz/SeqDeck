import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SeqDeckCore

// Every view draws a vector PDF with its own drawing code: SwiftUI
// canvases through ImageRenderer, AppKit canvases through their draw(_:). PNG rasterizes that
// PDF and SVG replays its paths and text (SVGExport.swift). SVG omits raster effects and
// gradients. Exports are display-only and never touch the repository.

// MARK: Options

enum ImageExportFormat: String, CaseIterable, Identifiable {
    case pdf = "PDF", png = "PNG", svg = "SVG"
    var id: String { rawValue }
    var fileExtension: String { rawValue.lowercased() }
    var contentType: UTType { switch self { case .pdf: return .pdf; case .png: return .png; case .svg: return .svg } }
}

enum ImageExportBackground: String, CaseIterable, Identifiable {
    case white = "White", transparent = "Transparent", view = "View Background"
    var id: String { rawValue }
}

enum ImageExportAppearance: String, CaseIterable, Identifiable {
    case light = "Light", dark = "Dark"
    var id: String { rawValue }
    var appearance: NSAppearance { NSAppearance(named: self == .dark ? .darkAqua : .aqua)! }
    var colorScheme: ColorScheme { self == .dark ? .dark : .light }
}

enum SequenceExportExtent: String, CaseIterable, Identifiable {
    case visible = "Visible Area", selection = "Selected Rows", whole = "Whole Sequence"
    var id: String { rawValue }
    /// Alignments wrap into rows or blocks of columns.
    func title(_ view: ImageExportView) -> String {
        guard view == .comparison else { return rawValue }
        switch self { case .visible: return rawValue; case .selection: return "Selected Columns"; case .whole: return "Whole Alignment" }
    }
}

/// The exportable views. A nil view in an action means "the active view".
enum ImageExportView: Equatable { case map, sequence, gel, comparison }
enum ImageExportAction { case export(ImageExportView?), copy(ImageExportView?) }

struct ImageExportOptions: Equatable {
    var format = ImageExportFormat.pdf
    var background = ImageExportBackground.white
    /// Light by default: exports are usually for print and slides.
    var appearance = ImageExportAppearance.light
    var scale = 2
    var extent = SequenceExportExtent.visible
    /// Maps and the gel: false keeps the on-screen size, true uses `width`.
    var customWidth = false
    var width: Double = 1200
    /// Draws the selection, the selected feature or site, and Find highlights.
    var includeSelection = false

    var clampedWidth: CGFloat { CGFloat(min(ImageExportLimits.widths.upperBound, max(ImageExportLimits.widths.lowerBound, width.isFinite ? width : 1200))) }
    /// The page fill resolved in the rendering appearance; nil leaves the page transparent.
    func backgroundColor() -> CGColor? {
        switch background {
        case .white: return CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        case .transparent: return nil
        case .view:
            var color = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
            appearance.appearance.performAsCurrentDrawingAppearance { color = NSColor.textBackgroundColor.cgColor }
            return color
        }
    }
}

// MARK: Sizes, limits and pages

enum ImageExportLimits {
    /// Larger bitmaps are slow to encode and many apps refuse them.
    static let maxPixelSide = 16_384
    static let maxPixels = 64_000_000
    /// One SVG page; taller row exports should use paged PDF.
    static let maxSVGHeight: CGFloat = 150_000
    /// Whole-sequence exports above this length warn before rendering.
    static let largeSequence = 50_000
    static let widths: ClosedRange<Double> = 200...10_000
    static let rowPadding: CGFloat = 10
    static let bandGap: CGFloat = 14

    static func pixels(_ size: CGSize, scale: Int) -> (width: Int, height: Int) {
        (Int((size.width * CGFloat(scale)).rounded(.up)), Int((size.height * CGFloat(scale)).rounded(.up)))
    }
    /// Why a PNG of this size cannot be made, or nil.
    static func pngProblem(_ size: CGSize, scale: Int) -> String? {
        let px = pixels(size, scale: scale)
        guard px.width > maxPixelSide || px.height > maxPixelSide || px.width * px.height > maxPixels else { return nil }
        return "A \(px.width.formatted()) × \(px.height.formatted()) px PNG is too large. Use PDF, a lower scale or a smaller extent."
    }
    static func svgProblem(_ size: CGSize) -> String? {
        size.height > maxSVGHeight ? "Too tall for one SVG (\(Int(size.height).formatted()) pt). Use PDF, which is split into pages." : nil
    }
    /// PDF pages break between rows near a printable aspect ratio.
    static func pageHeight(width: CGFloat) -> CGFloat { max(720, (width * 1.3).rounded()) }
}

enum ImageExportPagination {
    /// Consecutive row indices merged into bands (input need not be sorted).
    static func bands(_ indices: [Int]) -> [ClosedRange<Int>] {
        var result: [ClosedRange<Int>] = []
        for index in Set(indices).sorted() {
            if let last = result.last, last.upperBound + 1 == index { result[result.count - 1] = last.lowerBound...index }
            else { result.append(index...index) }
        }
        return result
    }
    /// Packs bands of adjacent rows into pages. Pages break only between rows; a row taller
    /// than `maxHeight` gets a page of its own. Each page is a list of source rects (one per
    /// band piece), stacked with `gap` between bands. A nil `maxHeight` makes one page.
    static func pages(_ bands: [[CGRect]], maxHeight: CGFloat?, gap: CGFloat) -> [[CGRect]] {
        var pages: [[CGRect]] = [], page: [CGRect] = [], height: CGFloat = 0
        for band in bands where !band.isEmpty {
            var slice: CGRect?
            for row in band {
                let added = row.height + (slice == nil && !page.isEmpty ? gap : 0)
                if let maxHeight, height + added > maxHeight, !(page.isEmpty && slice == nil) {
                    if let current = slice { page.append(current) }
                    pages.append(page); page = []; slice = nil; height = 0
                }
                if slice == nil && !page.isEmpty { height += gap }
                slice = slice.map { $0.union(row) } ?? row
                height += row.height
            }
            if let slice { page.append(slice) }
        }
        if !page.isEmpty { pages.append(page) }
        return pages
    }
    static func height(of page: [CGRect], gap: CGFloat) -> CGFloat {
        page.reduce(0) { $0 + $1.height } + CGFloat(max(0, page.count - 1)) * gap
    }
}

// MARK: Export hooks

/// A SwiftUI drawing the export renders offscreen (maps, gel). The view must be the real
/// on-screen drawing code at the requested size, with no background, hover or handles.
@MainActor protocol ExportableCanvas {
    /// The drawing's size at the current on-screen size (nil) or at a chosen width.
    func exportSize(width: CGFloat?) -> CGSize
    func makeExportView(width: CGFloat?, includeSelection: Bool) -> AnyView
}

/// An AppKit canvas exported from its live instance (sequence, comparison). It draws exactly
/// what `draw(_:)` draws, minus background, hover cards and drag handles, and minus selection
/// and Find highlights unless asked. Pages break between `exportRows`.
@MainActor protocol PagedExportCanvas: NSView {
    /// What "Visible Area" exports, in view coordinates.
    var exportVisibleRect: CGRect { get }
    /// Row frames in view coordinates, top to bottom.
    var exportRows: [CGRect] { get }
    /// Indices of rows holding the current selection.
    var exportSelectedRows: [Int] { get }
    /// Selected row bands; an alignment snapshot can trim the first and last block to exact columns.
    var exportSelectionBands: [[CGRect]] { get }
    /// Changes whenever rows are rebuilt, so a long export stops instead of mixing layouts.
    var exportLayoutToken: String { get }
    func drawExport(_ rect: CGRect, includeSelection: Bool)
}

extension PagedExportCanvas {
    var exportVisibleRect: CGRect { visibleRect.intersection(bounds) }
    var exportSelectionBands: [[CGRect]] {
        let rows = exportRows
        return ImageExportPagination.bands(exportSelectedRows).map { band in band.filter { rows.indices.contains($0) }.map { rows[$0] } }
    }
}

/// The workspace Linear or Plasmid Map as last laid out on screen.
struct MapExportCanvas: ExportableCanvas {
    let map: MoleculeMapView
    /// The map's on-screen viewport (its scroll view's size).
    let viewport: CGSize
    var name: String { map.mode == .linear ? "Linear Map" : "Plasmid Map" }
    /// A chosen width keeps a Plasmid Map's proportions; a Linear Map keeps its height and zoom.
    func viewport(width: CGFloat?) -> CGSize {
        guard let width, viewport.width > 0 else { return viewport }
        if map.mode == .linear { return CGSize(width: width / CGFloat(max(1, map.zoom)), height: viewport.height) }
        return CGSize(width: width, height: max(200, viewport.height * width / viewport.width))
    }
    func exportSize(width: CGFloat?) -> CGSize { map.exportCopy(viewport: viewport(width: width), includeSelection: false).exportSize() }
    func makeExportView(width: CGFloat?, includeSelection: Bool) -> AnyView {
        AnyView(map.exportCopy(viewport: viewport(width: width), includeSelection: includeSelection))
    }
}

/// The virtual gel as drawn in the workspace (VirtualGelViews.swift `GelRenderer`): every
/// lane, label and ladder, without hover chrome. "As shown" is the gel panel at its on-screen
/// size (the workspace centres it in wider views); a chosen width scales the whole figure.
struct GelExportCanvas: ExportableCanvas {
    let figure: GelFigure
    /// The gel canvas's on-screen size.
    let size: CGSize
    /// The listed band, outlined when the selection is included.
    var pinned: GelPin? = nil
    var shownSize: CGSize {
        guard size.width > 0, size.height > 0 else { return CGSize(width: figure.idealWidth, height: 480) }
        return CGSize(width: min(size.width, GelLayout(size: size, figure: figure).panel.width), height: size.height)
    }
    func exportSize(width: CGFloat?) -> CGSize {
        let shown = shownSize
        guard let width, shown.width > 0 else { return shown }
        return CGSize(width: width, height: (shown.height * width / shown.width).rounded())
    }
    func makeExportView(width: CGFloat?, includeSelection: Bool) -> AnyView {
        let shown = shownSize, size = exportSize(width: width), scale = size.width / max(1, shown.width)
        let figure = figure, pinned = includeSelection ? pinned : nil
        return AnyView(Canvas { context, _ in
            context.scaleBy(x: scale, y: scale)
            let layout = GelLayout(size: shown, figure: figure)
            GelRenderer.draw(figure, layout: layout, in: &context)
            if let pinned { GelRenderer.drawPinned(pinned, figure: figure, layout: layout, in: &context) }
        }.frame(width: size.width, height: size.height))
    }
}

/// Native canvas menu actions resolve the window that supplied the canvas.
@MainActor enum ImageExportRegistry {
    static weak var windows: RepositoryWindows?
    static func model(in window: NSWindow?) -> AppModel? { windows?.commandModel(for: window) }

    #if DEBUG
    // Compatibility for the acceptance harness and headless image export fixtures.
    private(set) static var map: MapExportCanvas?
    private(set) static var gel: GelExportCanvas?
    static func note(gel: GelExportCanvas) { self.gel = gel }
    static func clear() { map = nil; gel = nil }
    #endif
}

extension AppModel {
    func noteGelExport(_ canvas: GelExportCanvas) {
        gelExportCanvas = canvas
        #if DEBUG
        if Self.isHarnessRun { ImageExportRegistry.note(gel: canvas) }
        #endif
    }

    func clearImageExport(recordID: String? = nil) {
        if recordID == nil || mapExportCanvas?.map.record.id == recordID { mapExportCanvas = nil }
        if recordID == nil || gelExportCanvas?.figure.recordID == recordID { gelExportCanvas = nil }
        #if DEBUG
        if recordID == nil { ImageExportRegistry.clear() }
        #endif
    }
}

enum ImageExportMenu {
    /// "Export Image…" and "Copy Image" at the end of a canvas context menu.
    static func addItems(to menu: NSMenu, view: ImageExportView, perform: @escaping (ImageExportAction) -> Void) {
        if let last = menu.items.last, !last.isSeparatorItem { menu.addItem(.separator()) }
        menu.addItem(ClosureMenuItem(title: "Export Image…") { perform(.export(view)) })
        menu.addItem(ClosureMenuItem(title: "Copy Image") { perform(.copy(view)) })
    }
}

/// The current comparison alignment has no other context menu.
extension ComparisonBasesView: PagedExportCanvas {
    var exportRows: [CGRect] { rows.map { CGRect(x: 0, y: $0.y, width: bounds.width, height: $0.height) } }
    var exportSelectedRows: [Int] {
        guard let selection, !selection.isEmpty, columnsPerRow > 0 else { return [] }
        return Array((selection.lowerBound / columnsPerRow)...min(rows.count - 1, (selection.upperBound - 1) / columnsPerRow))
    }
    var exportLayoutToken: String { "\(result.analysisID)|\(threeLetter)|\(rows.count)|\(columnsPerRow)|\(Int(width))|\(Int(frame.height))" }
    func drawExport(_ rect: CGRect, includeSelection: Bool) {
        let saved = selection
        if !includeSelection { selection = nil }
        paintsBackground = false
        defer { selection = saved; paintsBackground = true }
        draw(rect)
    }
    override func menu(for event: NSEvent) -> NSMenu? { ImageExportMenu.comparison(in: window) }
}

extension ImageExportMenu {
    /// The comparison canvases have no other context menu.
    @MainActor static func comparison(in window: NSWindow? = nil) -> NSMenu {
        let menu = NSMenu()
        addItems(to: menu, view: .comparison) { ImageExportRegistry.model(in: window)?.performImageExport($0) }
        return menu
    }
}

extension MultipleAlignmentGrid {
    override func menu(for event: NSEvent) -> NSMenu? { ImageExportMenu.comparison(in: window) }
}

extension MultipleAlignmentContainer {
    /// The ruler, names and corner pass right-clicks up to here.
    override func menu(for event: NSEvent) -> NSMenu? { ImageExportMenu.comparison(in: window) }
    /// A snapshot of what is shown, for export; nil before the first merge.
    var exportCanvas: MultipleAlignmentExportCanvas? {
        guard let renderer else { return nil }
        return MultipleAlignmentExportCanvas(renderer: renderer, visible: CGRect(origin: scroll.contentView.bounds.origin, size: bounds.size),
                                             selection: grid.selection, selectedRow: grid.selectedRow)
    }
}

/// The multiple alignment for image export, a fixed snapshot so later merges cannot mix into a
/// long export. "Visible Area" is the view as shown (ruler, names and the scrolled grid), drawn
/// at the top; below it the whole alignment wraps into blocks of columns, each with its own
/// ruler and names. Pages break between blocks; amino-acid rows come with their query rows.
final class MultipleAlignmentExportCanvas: NSView, PagedExportCanvas {
    private var renderer: MultipleAlignmentRenderer
    /// The grid's scroll position at the snapshot.
    private let scrolled: CGPoint
    private let shown: CGRect
    let visibleColumns: Range<Int>
    let visibleRows: Range<Int>
    let blocks: [Range<Int>]
    private let blockFrames: [CGRect]
    private let selectionBlocks: [Range<Int>]
    private let selectionFrames: [CGRect]
    let selection: Range<Int>?
    let selectedRow: Int?
    override var isFlipped: Bool { true }

    /// `visible` is the container's on-screen size with the grid's scroll origin.
    init(renderer: MultipleAlignmentRenderer, visible: CGRect, selection: Range<Int>?, selectedRow: Int?) {
        var renderer = renderer
        renderer.paintsBackground = false
        self.renderer = renderer; self.selection = selection; self.selectedRow = selectedRow
        // Crop to complete cells and complete rows, keeping each row's protein lanes.
        let g = renderer.gutter, size = renderer.size, total = renderer.alignment.columns.count
        let firstColumn = min(max(0, total - 1), max(0, Int(ceil((visible.minX - renderer.pad) / renderer.cell))))
        let lastColumn = min(total, max(firstColumn + 1, Int(floor((visible.minX + max(renderer.cell, visible.width - g) - renderer.pad) / renderer.cell))))
        visibleColumns = firstColumn..<min(lastColumn, firstColumn + max(1, Int((visible.width - g - 2 * renderer.pad) / renderer.cell)))
        let count = renderer.alignment.rows.count
        let firstRow = min(max(0, count - 1), max(0, Int(ceil((visible.minY - 4) / renderer.rowHeight))))
        let lastRow = min(count, max(firstRow + 1, Int(floor((visible.minY + max(renderer.rowHeight, visible.height - renderer.header) - 4) / renderer.rowHeight))))
        visibleRows = firstRow..<lastRow
        scrolled = CGPoint(x: CGFloat(firstColumn) * renderer.cell, y: CGFloat(firstRow) * renderer.rowHeight)
        shown = CGRect(x: 0, y: 0, width: g + 2 * renderer.pad + CGFloat(visibleColumns.count) * renderer.cell,
                       height: renderer.header + CGFloat(visibleRows.count) * renderer.rowHeight + 8)
        // Whole/selected alignment blocks retain the viewport width.
        let width = max(shown.width, min(visible.width, g + size.width)).rounded(.up)
        // Blocks of whole tens of columns, or one block when everything fits.
        let fits = Int((width - g - 2 * renderer.pad) / renderer.cell)
        let perBlock = fits >= total ? max(1, total) : max(10, fits / 10 * 10), height = (renderer.header + size.height + 14).rounded(.up)
        blocks = stride(from: 0, to: total, by: perBlock).map { $0..<min(total, $0 + perBlock) }
        let top = shown.maxY + 24
        blockFrames = blocks.indices.map { CGRect(x: 0, y: top + CGFloat($0) * height, width: width, height: height) }
        selectionBlocks = blocks.compactMap { columns in
            guard let selection else { return nil }
            let part = selection.clamped(to: columns)
            return part.isEmpty ? nil : part
        }
        let selectionTop = (blockFrames.last?.maxY ?? shown.maxY) + 24
        selectionFrames = selectionBlocks.enumerated().map { index, columns in
            CGRect(x: 0, y: selectionTop + CGFloat(index) * height,
                   width: g + 2 * renderer.pad + CGFloat(columns.count) * renderer.cell, height: height)
        }
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: (selectionFrames.last?.maxY ?? blockFrames.last?.maxY ?? shown.maxY)))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var exportVisibleRect: CGRect { shown }
    var exportRows: [CGRect] { blockFrames }
    var exportSelectedRows: [Int] {
        guard let selection, !selection.isEmpty else { return [] }
        return blocks.indices.filter { blocks[$0].overlaps(selection) }
    }
    var exportSelectionBands: [[CGRect]] { selectionFrames.isEmpty ? [] : [selectionFrames] }
    var exportLayoutToken: String { "\(blocks.count)|\(Int(bounds.width))" }

    func drawExport(_ rect: CGRect, includeSelection: Bool) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let selection = includeSelection ? selection : nil, row = includeSelection ? selectedRow : nil
        let g = renderer.gutter, h = renderer.header, width = shown.width
        func clipped(_ dx: CGFloat, _ dy: CGFloat, _ clip: CGRect, _ draw: () -> Void) {
            context.saveGState(); context.translateBy(x: dx, y: dy); context.clip(to: clip); draw(); context.restoreGState()
        }
        if rect.intersects(shown) {
            let rows = shown.height - h
            MultipleAlignmentCorner.drawLabels(CGRect(x: 0, y: 0, width: g, height: h))
            clipped(g, 0, CGRect(x: 0, y: 0, width: width - g, height: h)) { renderer.drawHeader(width: width - g, offset: scrolled.x, selection: selection, only: visibleColumns) }
            clipped(0, h, CGRect(x: 0, y: 0, width: g, height: rows)) { renderer.drawNames(height: rows, offset: scrolled.y, selectedRow: row, only: visibleRows) }
            let grid = CGRect(x: scrolled.x, y: scrolled.y, width: width - g, height: rows)
            clipped(g - scrolled.x, h - scrolled.y, grid) { renderer.drawGrid(grid, selectedRow: row, selection: selection, only: visibleColumns, onlyRows: visibleRows) }
        }
        for (columns, frame) in zip(blocks + selectionBlocks, blockFrames + selectionFrames) where frame.intersects(rect) {
            // Column `columns.lowerBound` lands where column 0 does on screen.
            let shift = renderer.x(columns.lowerBound) - renderer.pad, rows = renderer.size.height, width = frame.width
            let part = selection?.clamped(to: columns)
            MultipleAlignmentCorner.drawLabels(CGRect(x: 0, y: frame.minY, width: g, height: h))
            clipped(g, frame.minY, CGRect(x: 0, y: 0, width: width - g, height: h)) {
                renderer.drawHeader(width: width - g, offset: shift, selection: part, only: columns)
            }
            clipped(0, frame.minY + h, CGRect(x: 0, y: 0, width: g, height: rows)) { renderer.drawNames(height: rows, offset: 0, selectedRow: row) }
            let grid = CGRect(x: shift, y: 0, width: width - g, height: rows)
            clipped(g - shift, frame.minY + h, grid) { renderer.drawGrid(grid, selectedRow: row, selection: part, only: columns) }
        }
    }
}

// MARK: Targets and plans

/// What one export covers: page sizes and, for AppKit canvases, the source rect of each piece.
struct ImageExportPlan {
    var pages: [CGSize] = []
    var slices: [[CGRect]] = []
    var padding: CGFloat = 0
    /// Blocks the chosen format.
    var problem: String?
    var warning: String?
    var summary = ""
    var layoutToken: String?
}

@MainActor struct ImageExportTarget {
    enum Source { case canvas(ExportableCanvas), paged(PagedExportCanvas) }
    let view: ImageExportView
    /// "Plasmid Map", "Sequence Map", "Virtual Digest", "Comparison".
    let name: String
    let recordName: String
    let recordLength: Int
    let source: Source
    var paged: Bool { if case .paged = source { return true }; return false }

    func fileName(_ format: ImageExportFormat) -> String {
        let base = "\(recordName) \(name)".map { "/:\\".contains($0) ? "-" : $0 }
        return String(base).trimmingCharacters(in: .whitespacesAndNewlines) + "." + format.fileExtension
    }

    func plan(_ options: ImageExportOptions, selectionAvailable: Bool) -> ImageExportPlan {
        var plan = ImageExportPlan()
        switch source {
        case .canvas(let canvas):
            let size = canvas.exportSize(width: options.customWidth ? options.clampedWidth : nil)
            plan.pages = [size]
            plan.summary = "\(Int(size.width.rounded()).formatted()) × \(Int(size.height.rounded()).formatted()) pt"
        case .paged(let canvas):
            plan.layoutToken = canvas.exportLayoutToken
            let rows = canvas.exportRows
            var bands: [[CGRect]] = []
            switch options.extent {
            case .visible:
                let visible = canvas.exportVisibleRect
                if !visible.isEmpty { bands = [[visible]] }
            case .selection:
                bands = canvas.exportSelectionBands
                plan.padding = ImageExportLimits.rowPadding
            case .whole:
                bands = [rows]
                plan.padding = ImageExportLimits.rowPadding
            }
            let width = bands.flatMap { $0 }.map(\.width).max() ?? canvas.bounds.width
            let maxHeight = options.format == .pdf && options.extent != .visible ? ImageExportLimits.pageHeight(width: width) - 2 * plan.padding : nil
            plan.slices = ImageExportPagination.pages(bands, maxHeight: maxHeight, gap: ImageExportLimits.bandGap)
            plan.pages = plan.slices.map { CGSize(width: width, height: ImageExportPagination.height(of: $0, gap: ImageExportLimits.bandGap) + 2 * plan.padding) }
            let rowCount = options.extent == .visible ? 0 : bands.reduce(0) { $0 + $1.count }
            if options.extent == .selection && !selectionAvailable {
                plan.problem = view == .comparison ? "Nothing is selected. Select alignment columns first, or choose another extent."
                    : "Nothing is selected. Select bases or a feature first, or choose another extent."
            }
            else if plan.pages.isEmpty { plan.problem = "There are no rows to export." }
            var parts: [String] = []
            if rowCount > 0 { parts.append("\(rowCount.formatted()) row\(rowCount == 1 ? "" : "s")") }
            if options.format == .pdf && plan.pages.count > 1 { parts.append("\(plan.pages.count.formatted()) pages") }
            else if let page = plan.pages.first { parts.append("\(Int(page.width.rounded()).formatted()) × \(Int(page.height.rounded()).formatted()) pt") }
            plan.summary = parts.joined(separator: " · ")
            if options.extent == .whole && recordLength > ImageExportLimits.largeSequence {
                plan.warning = "Large export (\(recordLength.formatted()) \(view == .comparison ? "columns" : "bp")). Rendering can take a while; you can cancel it."
            }
        }
        if plan.problem == nil {
            switch options.format {
            case .png:
                if let page = plan.pages.first {
                    plan.problem = ImageExportLimits.pngProblem(page, scale: options.scale)
                    let px = ImageExportLimits.pixels(page, scale: options.scale)
                    plan.summary += " · \(px.width.formatted()) × \(px.height.formatted()) px"
                }
            case .svg: plan.problem = plan.pages.first.flatMap(ImageExportLimits.svgProblem)
            case .pdf: break
            }
        }
        return plan
    }
}

// MARK: Rendering

enum ImageExportError: LocalizedError {
    case changed, unreadable
    var errorDescription: String? {
        switch self {
        case .changed: return "The view changed while the image was being exported. Export it again."
        case .unreadable: return "The rendered image could not be read."
        }
    }
}

@MainActor enum ImageExportRenderer {
    /// A vector PDF of the plan, one page per planned page. Long AppKit exports pause between
    /// pages so the window stays responsive; cancel the calling task to stop.
    static func pdf(_ target: ImageExportTarget, plan: ImageExportPlan, options: ImageExportOptions,
                    progress: ((Double) -> Void)? = nil) async throws -> Data {
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: nil, [kCGPDFContextCreator: "SeqDeck"] as CFDictionary) else { throw ImageExportError.unreadable }
        let background = options.backgroundColor()
        let appearance = options.appearance.appearance
        func page(_ size: CGSize, draw: () -> Void) {
            var box = CGRect(origin: .zero, size: size)
            context.beginPDFPage([kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)] as CFDictionary)
            if let background { context.setFillColor(background); context.fill(box) }
            appearance.performAsCurrentDrawingAppearance(draw)
            context.endPDFPage()
        }
        switch target.source {
        case .canvas(let canvas):
            let width = options.customWidth ? options.clampedWidth : nil
            let renderer = ImageRenderer(content: canvas.makeExportView(width: width, includeSelection: options.includeSelection)
                .environment(\.colorScheme, options.appearance.colorScheme))
            renderer.render { size, draw in page(size) { draw(context) } }
        case .paged(let canvas):
            let token = canvas.exportLayoutToken
            guard plan.layoutToken == token else { throw ImageExportError.changed }
            let saved = canvas.appearance
            for (index, slices) in plan.slices.enumerated() {
                try Task.checkCancellation()
                guard canvas.exportLayoutToken == token else { throw ImageExportError.changed }
                let size = plan.pages[index]
                // The canvas reads its colors from its own appearance; restore it before yielding.
                if canvas.effectiveAppearance.name != appearance.name { canvas.appearance = appearance }
                page(size) {
                    context.saveGState()
                    context.translateBy(x: 0, y: size.height); context.scaleBy(x: 1, y: -1)
                    let graphics = NSGraphicsContext(cgContext: context, flipped: true)
                    var y = plan.padding
                    for slice in slices {
                        context.saveGState()
                        context.translateBy(x: -slice.minX, y: y - slice.minY)
                        context.clip(to: slice)
                        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = graphics
                        canvas.drawExport(slice, includeSelection: options.includeSelection)
                        NSGraphicsContext.restoreGraphicsState()
                        context.restoreGState()
                        y += slice.height + ImageExportLimits.bandGap
                    }
                    context.restoreGState()
                }
                if canvas.appearance !== saved { canvas.appearance = saved }
                if plan.slices.count > 1 {
                    progress?(Double(index + 1) / Double(plan.slices.count))
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
            }
        }
        context.closePDF()
        try Task.checkCancellation()
        return data as Data
    }

    /// Rasterizes the first PDF page at `scale` (72 × scale dpi). Safe off the main thread.
    nonisolated static func png(fromPDF pdf: Data, scale: CGFloat) throws -> Data {
        guard let provider = CGDataProvider(data: pdf as CFData), let document = CGPDFDocument(provider), let page = document.page(at: 1) else { throw ImageExportError.unreadable }
        let box = page.getBoxRect(.mediaBox)
        let width = Int((box.width * scale).rounded(.up)), height = Int((box.height * scale).rounded(.up))
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageExportError.unreadable }
        context.interpolationQuality = .high
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.drawPDFPage(page)
        let output = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { throw ImageExportError.unreadable }
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyDPIWidth: 72 * scale, kCGImagePropertyDPIHeight: 72 * scale] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ImageExportError.unreadable }
        return output as Data
    }

    /// The file bytes for a rendered PDF in the chosen format. Safe off the main thread.
    nonisolated static func encode(_ pdf: Data, format: ImageExportFormat, scale: Int) throws -> Data {
        switch format {
        case .pdf: return pdf
        case .png: return try png(fromPDF: pdf, scale: CGFloat(scale))
        case .svg: return Data(try SVGConverter.svg(fromPDF: pdf).utf8)
        }
    }
}

// MARK: Model actions

/// Progress for long exports; the sheet's Cancel stops rendering.
@MainActor final class ImageExportProgress: ObservableObject, Identifiable {
    let id = UUID()
    let title: String
    @Published var fraction = 0.0
    var task: Task<Void, Never>?
    init(title: String) { self.title = title }
}

extension AppModel {
    /// Cheap enough for menu validation; `imageExportTarget` reports anything finer.
    var canExportImage: Bool { dnaDraft == nil && exportBlocker == nil && imageExportTask == nil && active != nil && !(digestWorkspace && !gelVisible && !comparisonVisible) }

    func performImageExport(_ action: ImageExportAction) {
        switch action {
        case .export(let view): promptImageExport(view)
        case .copy(let view): copyImage(view)
        }
    }

    func imageExportTarget(_ requested: ImageExportView? = nil) throws -> ImageExportTarget {
        guard let record = active else { throw SeqDeckError.message("Open a sequence to export an image.") }
        let name = record.summary.name, length = record.summary.length
        var view: ImageExportView
        if comparisonVisible { view = .comparison }
        else if digestWorkspace {
            guard gelVisible else { throw SeqDeckError.message("Switch the digest result to Virtual Digest to export the gel.") }
            view = .gel
        } else if let requested, requested == .map || requested == .sequence { view = requested }
        else {
            switch activeViewMode {
            case .sequence: view = .sequence
            case .linear, .plasmid: view = .map
            case .split:
                // The pane with keyboard focus; the map otherwise.
                let responder = (nativeWindow ?? NSApp.keyWindow)?.firstResponder
                view = responder is NucleotideView ? .sequence : .map
            }
        }
        switch view {
        case .map:
            guard let map = mapExportCanvas, map.map.record.id == record.id, map.viewport.width > 0,
                  activeViewMode == .split || map.map.mode == activeViewMode else { throw SeqDeckError.message("The map is not on screen yet.") }
            return ImageExportTarget(view: view, name: map.name, recordName: name, recordLength: length, source: .canvas(map))
        case .gel:
            // The figure comes from the tab's lanes; the registry supplies only the on-screen size.
            guard let figure = virtualGelFigure() else { throw SeqDeckError.message("The gel is still being analyzed.") }
            guard let shown = gelExportCanvas, shown.figure.recordID == record.id, shown.size.width > 0 else { throw SeqDeckError.message("The gel is not on screen yet.") }
            let canvas = GelExportCanvas(figure: figure, size: shown.size, pinned: gelSession.pinned)
            return ImageExportTarget(view: view, name: "Virtual Gel", recordName: name, recordLength: length, source: .canvas(canvas))
        case .sequence:
            guard let canvas = liveCanvas(NucleotideView.self, where: { $0.exportRecordID == record.id }) else { throw SeqDeckError.message("The sequence is not on screen yet.") }
            return ImageExportTarget(view: view, name: "Sequence Map", recordName: name, recordLength: length, source: .paged(canvas))
        case .comparison:
            // Whichever view the workspace shows: the multiple alignment or one pairwise comparison.
            if comparisons[record.id]?.showsMultipleAlignment == true {
                guard let canvas = liveCanvas(MultipleAlignmentContainer.self, where: { $0.renderer?.alignment.reference.id == record.id })?.exportCanvas else {
                    throw SeqDeckError.message("The multiple alignment is still being merged.")
                }
                return ImageExportTarget(view: view, name: "Multiple Alignment", recordName: name, recordLength: canvas.blocks.last?.upperBound ?? 0, source: .paged(canvas))
            }
            guard let canvas = liveCanvas(ComparisonBasesView.self, where: { $0.result.analysisID == comparisons[record.id]?.selected?.analysisID }) else { throw SeqDeckError.message("Select a placed query to export its alignment.") }
            return ImageExportTarget(view: view, name: "Comparison", recordName: name, recordLength: canvas.result.columns.count, source: .paged(canvas))
        }
    }

    /// The largest on-screen instance in the workspace window.
    private func liveCanvas<T: NSView>(_ type: T.Type, where matches: (T) -> Bool) -> T? {
        func collect(_ view: NSView, into found: inout [T]) {
            if let match = view as? T, !match.isHiddenOrHasHiddenAncestor, matches(match) { found.append(match) }
            for subview in view.subviews { collect(subview, into: &found) }
        }
        var found: [T] = []
        let windows = nativeWindow.map { [$0] } ?? [NSApp.keyWindow].compactMap { $0 }
        for window in windows where window.isVisible {
            if let content = window.contentView { collect(content, into: &found) }
            if !found.isEmpty { break }
        }
        return found.max { $0.visibleRect.width * $0.visibleRect.height < $1.visibleRect.width * $1.visibleRect.height }
    }

    private var hasSelectionForExport: Bool {
        if comparisonVisible, let session = activeID.flatMap({ comparisons[$0] }) {
            return (session.showsMultipleAlignment ? session.msaSelection : session.selection) != nil
        }
        return sequenceSelection != nil || selectedFragment != nil
    }

    func promptImageExport(_ requested: ImageExportView? = nil) {
        guard exportAllowed("Export Image"), canExportImage, !importPresentationBlocked, importReviewPending == nil else { return }
        let target: ImageExportTarget
        do { target = try imageExportTarget(requested) } catch { self.error = error.localizedDescription; return }
        let state = ImageExportPanelState(target: target, options: imageExportOptions, selectionAvailable: hasSelectionForExport)
        let panel = NSSavePanel()
        panel.title = "Export \(target.name) Image"
        panel.prompt = "Export"
        panel.message = "Export “\(target.recordName)” as it is shown. Exports never change the record."
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [state.options.format.contentType]
        panel.nameFieldStringValue = target.fileName(state.options.format)
        let accessory = NSHostingView(rootView: ImageExportAccessory(state: state))
        accessory.setFrameSize(accessory.fittingSize)
        panel.accessoryView = accessory
        let delegate = ImageExportPanelDelegate(state: state, protected: libraryDirectory)
        panel.delegate = delegate
        state.onFormatChange = { [weak panel] format in
            guard let panel else { return }
            panel.allowedContentTypes = [format.contentType]
            let stem = (panel.nameFieldStringValue as NSString).deletingPathExtension
            panel.nameFieldStringValue = (stem.isEmpty ? (target.fileName(format) as NSString).deletingPathExtension : stem) + "." + format.fileExtension
        }
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            withExtendedLifetime(delegate) {}
            guard response == .OK, let url = panel.url, let self else { return }
            self.imageExportOptions = state.options
            self.runImageExport(target, options: state.options, plan: state.plan, to: url)
        }
        if let window = nativeWindow ?? NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: finish) }
        else { finish(panel.runModal()) }
    }

    func cancelImageExport() {
        imageExportTask?.cancel()
        // Keep busy until encoding acknowledges cancellation, so quit cannot race a file write.
    }

    private func finishImageExport(_ token: UUID) {
        guard imageExportToken == token else { return }
        imageExportTask = nil; imageExportRecordID = nil; imageExportToken = nil; imageExportProgress = nil
        busy = false
    }

    func runImageExport(_ target: ImageExportTarget, options: ImageExportOptions, plan: ImageExportPlan, to url: URL) {
        guard exportAllowed("Export Image", saving: true), imageExportTask == nil else { return }
        if let problem = plan.problem { error = problem; return }
        let long = plan.slices.count > 2 || (target.paged && options.extent == .whole && target.recordLength > 20_000)
        let progress = long ? ImageExportProgress(title: "Exporting \(url.lastPathComponent)…") : nil
        let protected = libraryDirectory, token = UUID()
        imageExportToken = token; imageExportRecordID = activeID; busy = true
        let task = Task { [weak self] in
            defer { self?.finishImageExport(token) }
            do {
                let pdf = try await ImageExportRenderer.pdf(target, plan: plan, options: options) { progress?.fraction = $0 * 0.9 }
                let format = options.format, scale = options.scale
                let work = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let bytes = try ImageExportRenderer.encode(pdf, format: format, scale: scale)
                    try Task.checkCancellation()
                    try SafeExport.write(bytes, to: url, protecting: protected)
                }
                try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                self?.message = "Exported image: \(url.lastPathComponent)"
            } catch is CancellationError {
                self?.message = "Image export cancelled"
            } catch { self?.error = error.localizedDescription }
        }
        imageExportTask = task; progress?.task = task; imageExportProgress = progress
    }

    /// PDF and a 2× PNG of the active view on the pasteboard, using the last export's
    /// appearance, background and selection choices (sequence views copy the visible area).
    func copyImage(_ requested: ImageExportView? = nil) {
        guard exportAllowed("Copy Image"), canExportImage else { return }
        let target: ImageExportTarget
        do { target = try imageExportTarget(requested) } catch { self.error = error.localizedDescription; return }
        var options = imageExportOptions
        options.format = .png; options.scale = 2; options.extent = .visible; options.customWidth = false
        let plan = target.plan(options, selectionAvailable: hasSelectionForExport)
        let pngProblem = plan.problem
        options.format = .pdf
        let token = UUID()
        imageExportToken = token; imageExportRecordID = activeID; busy = true
        imageExportTask = Task { [weak self] in
            defer { self?.finishImageExport(token) }
            do {
                let pdf = try await ImageExportRenderer.pdf(target, plan: target.plan(options, selectionAvailable: true), options: options)
                let png: Data?
                if pngProblem == nil {
                    let work = Task.detached(priority: .userInitiated) { try ImageExportRenderer.png(fromPDF: pdf, scale: 2) }
                    png = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                } else { png = nil }
                try Task.checkCancellation()
                let board = NSPasteboard.general
                board.clearContents()
                board.declareTypes(png == nil ? [.pdf] : [.pdf, .png], owner: nil)
                board.setData(pdf, forType: .pdf)
                if let png { board.setData(png, forType: .png) }
                self?.message = "Copied \(target.name) image" + (png == nil ? " as PDF only (too large for PNG)" : "")
            } catch is CancellationError { self?.message = "Image copy cancelled" }
            catch { self?.error = error.localizedDescription }
        }
    }
}

// MARK: Save panel options

@MainActor final class ImageExportPanelState: ObservableObject {
    let target: ImageExportTarget
    let selectionAvailable: Bool
    @Published var options: ImageExportOptions {
        didSet {
            if oldValue.appearance != options.appearance {
                // A dark drawing on white (or a light one on near-black) is rarely wanted.
                if options.appearance == .dark && options.background == .white { options.background = .view }
                else if options.appearance == .light && options.background == .view { options.background = .white }
            }
            if oldValue.format != options.format { onFormatChange?(options.format) }
            if oldValue != options { plan = target.plan(options, selectionAvailable: selectionAvailable) }
        }
    }
    @Published private(set) var plan: ImageExportPlan
    var onFormatChange: ((ImageExportFormat) -> Void)?
    init(target: ImageExportTarget, options: ImageExportOptions, selectionAvailable: Bool) {
        self.target = target; self.selectionAvailable = selectionAvailable
        var options = options
        if !target.paged, options.extent == .selection { options.extent = .visible }
        self.options = options
        plan = target.plan(options, selectionAvailable: selectionAvailable)
    }
}

/// Keeps the panel open (with the reason) for a blocked format or a library-folder destination.
final class ImageExportPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    private let state: ImageExportPanelState
    private let protected: URL
    init(state: ImageExportPanelState, protected: URL) { self.state = state; self.protected = protected }
    func panel(_ sender: Any, validate url: URL) throws {
        let problem = MainActor.assumeIsolated { state.plan.problem }
        if let problem { throw SeqDeckError.message(problem) }
        try SafeExport.validate(url, protectedDirectory: protected)
    }
}

struct ImageExportAccessory: View {
    @ObservedObject var state: ImageExportPanelState
    private var options: Binding<ImageExportOptions> { $state.options }
    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 9) {
            GridRow {
                label("Format:")
                Picker("Format", selection: options.format) { ForEach(ImageExportFormat.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            GridRow {
                label("Scale:")
                Picker("Scale", selection: options.scale) { ForEach([1, 2, 3], id: \.self) { Text("\($0)×").tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().disabled(state.options.format != .png)
                    .help("PNG pixels per point; PDF and SVG are vector")
            }
            GridRow {
                label("Appearance:")
                Picker("Appearance", selection: options.appearance) { ForEach(ImageExportAppearance.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            GridRow {
                label("Background:")
                Picker("Background", selection: options.background) { ForEach(ImageExportBackground.allCases) { Text($0.rawValue).tag($0) } }
                    .labelsHidden().fixedSize()
                    .help("View Background is the canvas color of the chosen appearance")
            }
            if state.target.paged {
                GridRow {
                    label(state.target.view == .comparison ? "Alignment:" : "Sequence:")
                    Picker("Extent", selection: options.extent) { ForEach(SequenceExportExtent.allCases) { Text($0.title(state.target.view)).tag($0) } }
                        .labelsHidden().fixedSize()
                }
            } else {
                GridRow {
                    label("Size:")
                    HStack(spacing: 8) {
                        Picker("Size", selection: options.customWidth) {
                            Text("As shown").tag(false)
                            Text("Width:").tag(true)
                        }.pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden().fixedSize()
                        TextField("Width", value: options.width, format: .number.grouping(.never)).frame(width: 64).disabled(!state.options.customWidth)
                        Text("pt").foregroundStyle(.secondary)
                    }
                }
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                Toggle("Include selection and Find highlights", isOn: options.includeSelection)
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                VStack(alignment: .leading, spacing: 4) {
                    Text(state.plan.summary).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    if let problem = state.plan.problem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                    } else if let warning = state.plan.warning {
                        Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    }
                }.frame(width: 320, height: 44, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
        .frame(width: 480)
    }
    private func label(_ text: String) -> some View { Text(text).gridColumnAlignment(.trailing) }
}

struct ImageExportProgressSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var progress: ImageExportProgress
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(progress.title).font(.headline).lineLimit(2)
            ProgressView(value: progress.fraction).frame(width: 320)
            HStack { Spacer(); Button("Cancel") { model.cancelImageExport() }.keyboardShortcut(.cancelAction) }
        }.padding(20).interactiveDismissDisabled()
    }
}
