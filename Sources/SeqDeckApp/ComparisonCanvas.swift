import AppKit
import SwiftUI
import SeqDeckCore

struct ComparisonCanvas: NSViewRepresentable {
    let result: SequenceComparison
    let features: [SequenceFeature]
    var translation: AlignmentTranslation? = nil
    var threeLetter = false
    let selection: Range<Int>?
    let focus: Int
    let navigationToken: Int
    let onSelection: (Range<Int>?) -> Void
    func makeNSView(context: Context) -> ComparisonScroll {
        let scroll=ComparisonScroll(); scroll.hasVerticalScroller=true; scroll.autohidesScrollers=true
        let view=ComparisonBasesView(result:result,features:features,translation:translation); scroll.documentView=view
        view.threeLetter=threeLetter
        view.onSelection=onSelection; return scroll
    }
    func updateNSView(_ scroll:ComparisonScroll,context:Context) {
        guard let view=scroll.documentView as? ComparisonBasesView else{return}
        view.onSelection=onSelection; view.selection=selection; view.threeLetter=threeLetter; view.needsDisplay=true
        if view.navigationToken != navigationToken {
            view.navigationToken=navigationToken; view.focus(focus)
        }
    }
}
final class ComparisonScroll:NSScrollView {
    override func layout() { super.layout(); (documentView as? ComparisonBasesView)?.fit(contentSize.width) }
}
final class ComparisonBasesView:NSView {
    let result:SequenceComparison
    struct Span { let feature:SequenceFeature; let range:Range<Int>; let reverse:Bool }
    struct Track { let span:Span; let range:Range<Int>; let lane:Int }
    struct Row { let range:Range<Int>; let y:CGFloat; let height:CGFloat; let tracks:[Track]; let lanes:Int; let referenceText:NSAttributedString; let queryText:NSAttributedString
        /// Codon tracks (indices into `codons`) drawn under the Ref and Query lines of this row.
        var codonLanes:[Int] = [] }
    var spans=[Span](), rows=[Row](), width:CGFloat=0, cell:CGFloat=10, columnsPerRow=60
    /// Aligned amino acids per CDS, placed on pairwise columns.
    var codons=[CodonTrack](), threeLetter=false
    let aminoHeight:CGFloat=15
    var selection:Range<Int>?, onSelection:((Range<Int>?)->Void)?
    var navigationToken = -1, anchor:Int?, copyQuery=false
    let left:CGFloat=74
    /// Off while drawing for image export (ImageExport.swift).
    var paintsBackground = true
    override var isFlipped:Bool {true}
    override var acceptsFirstResponder:Bool {true}
    init(result:SequenceComparison,features:[SequenceFeature],translation:AlignmentTranslation?=nil) {
        self.result=result; super.init(frame:.zero)
        if let translation {
            var column=[Int](repeating:-1,count:result.reference.bases.utf8.count)
            for (i,c) in result.columns.enumerated() { if let p=c.referencePosition {column[p]=i} }
            codons=CodonTrack.tracks(translation) { column.indices.contains($0) && column[$0] >= 0 ? column[$0] : nil }.filter { !$0.marks.isEmpty }
        }
        // Projection only. Original feature expressions and input coordinates are never rewritten.
        for feature in features where feature.type != "source" {
            for segment in feature.location.segments {
                var start:Int?
                for (i,column) in result.columns.enumerated() {
                    let inside=column.referencePosition.map { segment.range.contains($0) } ?? false
                    if inside && start == nil {start=i}
                    if !inside, let s=start {spans.append(Span(feature:feature,range:s..<i,reverse:segment.strand == .reverse)); start=nil}
                }
                if let s=start {spans.append(Span(feature:feature,range:s..<result.columns.count,reverse:segment.strand == .reverse))}
            }
        }
        fit(700)
    }
    required init?(coder:NSCoder){fatalError("init(coder:) has not been implemented")}
    func fit(_ value:CGFloat) {
        guard value > 100, abs(value-width)>1 else{return}
        let top=rows.first(where:{$0.y+$0.height >= visibleRect.minY})?.range.lowerBound ?? 0
        width=value; columnsPerRow=max(20,Int((width-left-24)/10)/10*10); cell=(width-left-24)/CGFloat(columnsPerRow)
        rows=[]; var y:CGFloat=8
        for start in stride(from:0,to:result.columns.count,by:columnsPerRow) {
            let range=start..<min(start+columnsPerRow,result.columns.count)
            var ends=[Int](), tracks=[Track]()
            for span in spans where span.range.overlaps(range) {
                let clipped=span.range.clamped(to:range)
                let lane=ends.firstIndex(where:{$0 < clipped.lowerBound}) ?? ends.count
                if lane==ends.count {ends.append(clipped.upperBound)} else {ends[lane]=clipped.upperBound}
                tracks.append(Track(span:span,range:clipped,lane:lane))
            }
            let codonLanes=codons.indices.filter { codons[$0].marks(in:range).contains { range.contains($0.center) } }
            let h=CGFloat(ends.count)*22+91+CGFloat(codonLanes.count*2)*aminoHeight
            let font=NSFont.monospacedSystemFont(ofSize:12,weight:.medium)
            let advance=("A" as NSString).size(withAttributes:[.font:font]).width
            func line(query:Bool)->NSAttributedString {
                let text=String(result.columns[range].map { column -> Character in
                    (query ? column.queryBase : column.referenceBase).map { Character(UnicodeScalar($0)) } ?? "–"
                })
                let attributed=NSMutableAttributedString(string:text,attributes:[.font:font,.kern:cell-advance,.foregroundColor:query ? NSColor.secondaryLabelColor:NSColor.labelColor])
                for i in range {
                    let column=result.columns[i]
                    if query && column.kind != nil {attributed.addAttribute(.foregroundColor,value:NSColor.labelColor,range:NSRange(location:i-range.lowerBound,length:1))}
                }
                return attributed
            }
            rows.append(Row(range:range,y:y,height:h,tracks:tracks,lanes:ends.count,referenceText:line(query:false),queryText:line(query:true),codonLanes:codonLanes)); y += h
        }
        setFrameSize(NSSize(width:width,height:y+10)); needsDisplay=true
        if let row=rows.first(where:{$0.range.contains(top)}) {scroll(NSPoint(x:0,y:row.y))}
    }
    func focus(_ column:Int) {
        guard let row=rows.first(where:{$0.range.contains(column)}) else{return}
        let y=max(0,min(frame.height-visibleRect.height,row.y-max(0,(visibleRect.height-row.height)/2)))
        scroll(NSPoint(x:0,y:y))
    }
    private func text(_ value:String,_ x:CGFloat,_ y:CGFloat,_ color:NSColor = .labelColor,_ size:CGFloat=12) {
        (value as NSString).draw(at:NSPoint(x:x,y:y),withAttributes:[.font:NSFont.monospacedSystemFont(ofSize:size,weight:.medium),.foregroundColor:color])
    }
    override func draw(_ dirtyRect:NSRect) {
        if paintsBackground { NSColor.textBackgroundColor.setFill(); dirtyRect.fill() }
        for row in rows where row.y < dirtyRect.maxY && row.y+row.height > dirtyRect.minY {
            let baseY=row.y+CGFloat(row.lanes)*22+17
            for track in row.tracks {
                let x=left+CGFloat(track.range.lowerBound-row.range.lowerBound)*cell
                let rect=CGRect(x:x,y:row.y+CGFloat(track.lane)*22,width:CGFloat(track.range.count)*cell-1,height:18)
                let path=VisualizationStyle.arrow(rect,strand:track.span.reverse ? .reverse : .forward)
                let color=VisualizationStyle.color(track.span.feature,type:track.span.feature.type,dark:effectiveAppearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua,strand:track.span.reverse ? .reverse : .forward)
                NSGraphicsContext.current?.cgContext.setFillColor(color.cgColor); NSGraphicsContext.current?.cgContext.addPath(path.cgPath); NSGraphicsContext.current?.cgContext.fillPath()
                if rect.width>35 { text(VisualizationStyle.fitted(track.span.feature.displayLabel,width:rect.width-12,size:10),x+4,rect.minY+2,VisualizationStyle.labelColor(on:color),10) }
            }
            let amino=CGFloat(row.codonLanes.count)*aminoHeight, queryY=baseY+24+amino
            text("Ref",6,baseY,.secondaryLabelColor,11); text("Query",6,queryY,.secondaryLabelColor,11)
            let coords=comparisonCoordinates(result,range:row.range)
            text(coords,left,queryY+25+amino,.secondaryLabelColor,10)
            for i in row.range {
                let c=result.columns[i],x=left+CGFloat(i-row.range.lowerBound)*cell
                if let kind=c.kind {
                    NSColor(differenceColor(kind)).withAlphaComponent(0.15).setFill()
                    NSRect(x:x,y:baseY-1,width:cell,height:43+amino).fill()
                }
                if selection?.contains(i)==true {
                    NSColor.selectedTextBackgroundColor.withAlphaComponent(0.35).setFill()
                    NSRect(x:x,y:baseY-1,width:cell,height:43+amino).fill()
                }
                if let rp=c.referencePosition, rp%10==0 {text("\(rp+1)",x,baseY-14,.tertiaryLabelColor,9)}
            }
            row.referenceText.draw(at:NSPoint(x:left,y:baseY));row.queryText.draw(at:NSPoint(x:left,y:queryY))
            // Aligned amino acids under each line; analysis of the read's codons, not verification.
            for (lane,index) in row.codonLanes.enumerated() {
                let track=codons[index], marks=track.marks(in:row.range).filter { row.range.contains($0.center) }
                func column(_ c:Int)->CGFloat {left+CGFloat(c-row.range.lowerBound)*cell}
                for (query,y) in [(false,baseY+19),(true,queryY+19)] {
                    let band=CGRect(x:0,y:y+CGFloat(lane)*aminoHeight,width:0,height:aminoHeight-1)
                    CodonTrack.draw(marks[...],query:query,threeLetter:threeLetter,band:band,x:column,cell:cell)
                    text(VisualizationStyle.fitted(track.label,width:left-12,size:9),12,band.minY+2,.tertiaryLabelColor,9)
                }
            }
            NSColor.separatorColor.setFill(); NSRect(x:0,y:row.y+row.height-4,width:width,height:0.5).fill()
        }
    }
    private func position(_ event:NSEvent)->Int? {
        let p=convert(event.locationInWindow,from:nil)
        guard let row=rows.first(where:{$0.y <= p.y && $0.y+$0.height > p.y}) else{return nil}
        return min(row.range.upperBound-1,max(row.range.lowerBound,row.range.lowerBound+Int((p.x-left)/cell)))
    }
    override func mouseDown(with event:NSEvent) {
        window?.makeFirstResponder(self)
        guard let p=position(event) else{return}; anchor=p
        if let row=rows.first(where:{$0.range.contains(p)}) {copyQuery=convert(event.locationInWindow,from:nil).y >= row.y+CGFloat(row.lanes)*22+37+CGFloat(row.codonLanes.count)*aminoHeight}
        selection=p..<(p+1); onSelection?(selection); needsDisplay=true
    }
    override func mouseDragged(with event:NSEvent) {
        autoscroll(with:event)
        guard let anchor,let p=position(event) else{return}
        selection=min(anchor,p)..<(max(anchor,p)+1); onSelection?(selection); needsDisplay=true
    }
    @objc func copy(_ sender:Any?) {
        guard let selection else{return}
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(result.copiedBases(columns:selection,query:copyQuery),forType:.string)
    }
    override func selectAll(_ sender:Any?) {selection=result.columns.indices;onSelection?(selection);needsDisplay=true}
    override func viewDidChangeEffectiveAppearance(){super.viewDidChangeEffectiveAppearance();needsDisplay=true}
}
