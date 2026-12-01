#if DEBUG
import AppKit
import SeqDeckCore

extension AppModel {
    func runVisualAcceptance() async {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--visual-acceptance"), args.count > index + 2, let repository else { return }
        let input = URL(fileURLWithPath: args[index + 1]), output = URL(fileURLWithPath: args[index + 2])
        let result = output.appendingPathComponent("result.txt")
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            if args.contains("--verify-appearance") {
                guard appearance == .dark else { throw SeqDeckError.message("Appearance did not survive process relaunch") }
                try Data("PASS: Dark appearance persisted across process relaunch\n".utf8).write(to: output.appendingPathComponent("appearance-result.txt"))
                NSApp.terminate(nil); return
            }
            guard try await repository.records().isEmpty else { throw SeqDeckError.message("Visual acceptance requires a new isolated repository") }
            // Screenshots use default display and pane preferences, never values left by earlier runs.
            for key in ViewSetting.all { UserDefaults.standard.removeObject(forKey: key) }
            await importURLs([input], destination: nil)
            guard let record = active, error == nil else { throw SeqDeckError.message(error ?? "No imported record") }
            browserVisible = false; inspectorVisible = false; digestsVisible = false; selection = []
            for _ in 0..<100 where activeRestrictionResults.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            selectedEnzymes = Set(["XbaI","NcoI","AvrII","Bsu36I","SnaBI","AscI","StuI","PaqCI","RsrII","PpuMI","BstEII","PshAI","BstBI","ZraI","AatII","NheI","BmtI","AgeI","PciI","BglII","MluI","MscI","CspCI","BsiWI","BclI","PmlI","SrfI","PspOMI","ApaI","SgrAI","PspXI","EcoRI","HindIII","NotI","PsiI","SspI","AsiSI","EcoNI","BstZ17I","SapI","BspQI","HpaI","EcoRV","BsrDI"])
            guard !visibleSites.isEmpty else { throw SeqDeckError.message("Restriction sites unavailable") }
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }) else { throw SeqDeckError.message("No acceptance window") }
            var measurements = [String]()
            for (sizeName,size) in [("standard",NSSize(width:1400,height:950)),("large",NSSize(width:1800,height:1150)),("narrow",NSSize(width:1000,height:760))] {
                window.setContentSize(size)
                for theme in [AppAppearance.light,.dark] {
                    appearance = theme
                    for mode in SequenceViewMode.allCases {
                        activeViewMode = mode
                        try await Task.sleep(for: .milliseconds(300))
                        guard let root = window.contentView?.superview else { throw SeqDeckError.message("No window content") }
                        root.layoutSubtreeIfNeeded(); root.displayIfNeeded()
                        if mode == .sequence {
                            func find(_ view:NSView) -> NucleotideView? {
                                if let canvas=view as? NucleotideView { return canvas }
                                for child in view.subviews { if let found=find(child) { return found } }; return nil
                            }
                            guard let canvas=find(root) else { throw SeqDeckError.message("Missing sequence canvas") }
                            measurements.append("\(sizeName) \(theme.rawValue): window \(Int(root.bounds.width))×\(Int(root.bounds.height)), \(canvas.columns) bases/row")
                            canvas.selectAll(nil)
                            guard selectedBases == 0..<record.summary.length else { throw SeqDeckError.message("Resize changed selection coordinates") }
                            selectedBases = nil
                            try await Task.sleep(for:.milliseconds(60))
                        }
                        guard let bitmap=root.bitmapImageRepForCachingDisplay(in:root.bounds) else { throw SeqDeckError.message("No capture bitmap") }
                        root.cacheDisplay(in:root.bounds,to:bitmap)
                        guard let png=bitmap.representation(using:.png,properties:[:]) else { throw SeqDeckError.message("PNG encoding failed") }
                        let name=mode.rawValue.replacingOccurrences(of:" ",with:"-")+"-"+theme.rawValue+"-"+sizeName+".png"
                        try png.write(to:output.appendingPathComponent(name))
                    }
                }
            }
            // Full workspace chrome: library table, digests panel, inspector, a selected
            // CDS and strand-specific motif hits, at the standard size in both appearances.
            window.setContentSize(NSSize(width: 1400, height: 950))
            browserVisible = true; inspectorVisible = true; digestsVisible = true; activeViewMode = .sequence
            if let cds = record.features.first(where: { $0.type == "CDS" }) { chooseFeature(cds.id, reveal: true) }
            focusMotifSearch(); setMotifQuery("GGA")
            for theme in [AppAppearance.light, .dark] {
                appearance = theme
                try await Task.sleep(for: .milliseconds(500))
                guard let root = window.contentView?.superview, let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { throw SeqDeckError.message("No panel capture") }
                root.layoutSubtreeIfNeeded(); root.cacheDisplay(in: root.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent("Workspace-Panels-\(theme.rawValue).png"))
            }
            dismissMotifSearch()
            // Hover readouts: a residue card and a feature card, posted as real pointer events.
            func canvas(_ view: NSView) -> NucleotideView? { (view as? NucleotideView) ?? view.subviews.lazy.compactMap(canvas).first }
            if let root = window.contentView?.superview, let canvas = canvas(root), let cds = record.features.first(where: { $0.type == "CDS" }) {
                for (name, point) in [("Residue", canvas.residuePoint(featureID: cds.id, codon: 4)), ("Feature", canvas.featurePoint(cds.id))] {
                    guard let point else { continue }
                    canvas.scrollToVisible(CGRect(x: point.x, y: point.y - 80, width: 1, height: 260))
                    root.layoutSubtreeIfNeeded()
                    guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0) else { continue }
                    canvas.mouseMoved(with: event)
                    try await Task.sleep(for: .milliseconds(200))
                    root.layoutSubtreeIfNeeded()
                    if let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
                        root.cacheDisplay(in: root.bounds, to: bitmap)
                        try bitmap.representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent("Hover-\(name).png"))
                    }
                    canvas.mouseExited(with: event)
                }
            }
            // Capture Split View, the feature table, Find options and results, and Linear Map tracks and zoom.
            func capture(_ name: String) async throws {
                try await Task.sleep(for: .milliseconds(450))
                guard let root = window.contentView?.superview, let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return }
                root.layoutSubtreeIfNeeded(); root.cacheDisplay(in: root.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent(name + ".png"))
            }
            appearance = .light; browserVisible = false; digestsVisible = false; inspectorVisible = true
            activeViewMode = .split; try await capture("Split-View")
            activeViewMode = .sequence; featureTableVisible = true; try await capture("Feature-Table")
            featureTableVisible = false
            focusMotifSearch(); updateFind { $0.options = PatternOptions(iupac: true, mismatches: 1); $0.listVisible = true }
            setMotifQuery("GGANTC", force: true)
            for _ in 0..<100 where motifState.running { try await Task.sleep(for: .milliseconds(20)) }
            try await capture("Find-Options-List")
            dismissMotifSearch()
            UserDefaults.standard.set(true, forKey: ViewSetting.showGC); UserDefaults.standard.set(true, forKey: ViewSetting.showRepeats)
            activeViewMode = .linear; requestComposition(record)
            for _ in 0..<100 where compositionTracks[record.id]?.ready != true { try await Task.sleep(for: .milliseconds(30)) }
            try await capture("Linear-Tracks")
            if let cds = record.features.first(where: { $0.type == "CDS" }) { chooseFeature(cds.id) }
            zoomToSelection(); try await capture("Linear-Zoom")
            resetZoom()
            for key in ViewSetting.all { UserDefaults.standard.removeObject(forKey: key) }
            activeViewMode = .sequence; appearance = .dark // the relaunch check expects Dark
            browserVisible = false; inspectorVisible = false; digestsVisible = false
            // Real renderer geometry, stressed with overlapping synthetic features
            // and coincident cut labels. This is a separate temporary record.
            let stressURL = databaseURL.deletingLastPathComponent().appendingPathComponent("layout-stress.gb")
            var stress = "LOCUS       layout_stress 120 bp DNA circular SYN 01-JAN-2026\nFEATURES             Location/Qualifiers\n"
            for i in 0..<20 { stress += "     CDS             1..120\n                     /label=\"overlap-\(i)\"\n" }
            stress += "ORIGIN\n        1 " + String(repeating:"GAATTC",count:20) + "\n//\n"
            try Data(stress.utf8).write(to:stressURL)
            let stressID = try await repository.importSequences(urls:[stressURL],folderID:nil)[0]
            let dense = try await repository.record(id:stressID)
            let stressSite = RestrictionAnalysis.sites(bases:dense.bases,topology:.circular,
                enzyme:RestrictionEnzyme(name:"stress",recognition:"GAATTC",topOffset:1,bottomOffset:5))[0]
            for mode in [SequenceViewMode.linear,.plasmid] {
                let view = MoleculeMapView(record:dense,mode:mode,selectedFeatureID:nil,selectedBases:nil,selectedFragment:nil,
                    sites:Array(repeating:stressSite,count:45),selectedSite:nil,onFeature:{ _ in },onSite:{ _ in },onInterval:{ _ in })
                try view.validatePresentation(in:CGSize(width:400,height:260))
            }
            let after = try await repository.record(id:record.id)
            guard after.bases == record.bases, after.features == record.features,
                  try await repository.originalSource(recordID:record.id).bytes == Data(contentsOf:input),
                  try await repository.integrityCheck() == "ok" else { throw SeqDeckError.message("Visual acceptance changed repository data") }
            try Data(("PASS: three views, two appearances, three window sizes; selection and source/annotation integrity preserved\n"+measurements.joined(separator:"\n")+"\n").utf8).write(to:result)
        } catch { try? Data("FAIL: \(error.localizedDescription)\n".utf8).write(to:result) }
        NSApp.terminate(nil)
    }
}
#endif
