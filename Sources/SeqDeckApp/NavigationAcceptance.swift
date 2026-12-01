#if DEBUG
import AppKit
import SwiftUI
import SeqDeckCore

extension AppModel {
    func runNavigationAcceptance() async {
        let output = URL(fileURLWithPath: CommandLine.arguments.last!)
        var evidence = [String]()
        func require(_ value: Bool, _ message: String) throws { if !value { throw SeqDeckError.message(message) }; evidence.append(message) }
        func pause() async throws { try await Task.sleep(for: .milliseconds(300)) }
        func descendants(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(descendants) }
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            guard let repository, try await repository.records().isEmpty else { throw SeqDeckError.message("Requires an empty isolated library") }
            let motif = String(repeating: "ACCG", count: 30)
            let dna = "TT" + motif + String(repeating: "A", count: 178) + motif + String(repeating: "C", count: 180)
            let source = databaseURL.deletingLastPathComponent().appendingPathComponent("navigation.gb")
            let text = """
            LOCUS       navigation \(dna.count) bp DNA circular SYN 01-JAN-2026
            FEATURES             Location/Qualifiers
                 misc_feature    21..80
                                 /label="First feature"
                 misc_feature    complement(201..260)
                                 /label="Reverse feature"
                 misc_feature    join(571..600,1..10)
                                 /label="Origin feature"
                 misc_feature    join(301..310,341..350)
                                 /label="Joined feature"
            ORIGIN
                    1 \(dna)
            //
            """
            try Data(text.utf8).write(to: source)
            await importURLs([source], destination: nil)
            guard let record = active, let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }) else { throw SeqDeckError.message(error ?? "No acceptance record/window") }
            let retained = try await repository.originalSource(recordID: record.id)
            browserVisible = false; inspectorVisible = false; digestsVisible = false; showCuts = false
            window.setContentSize(NSSize(width: 1250,height: 850)); window.makeKeyAndOrderFront(nil)
            try await pause()
            func nativeKey(_ key: UInt16, flags: CGEventFlags = []) async throws {
                // System Events key codes go to the foreground app, even inside a process tell.
                // Target this process so focus changes cannot redirect acceptance keystrokes.
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                for _ in 0..<100 where !NSApp.isActive || !window.isKeyWindow { try await Task.sleep(for: .milliseconds(20)) }
                guard NSApp.isActive && window.isKeyWindow else { throw SeqDeckError.message("Acceptance window did not become active") }
                var receivedDown = false, receivedUp = false
                let modifiers = NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue))
                    .intersection([.command, .shift, .option, .control])
                guard let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp], handler: { event in
                    if event.keyCode == key && event.modifierFlags.intersection([.command, .shift, .option, .control]) == modifiers {
                        if event.type == .keyDown { receivedDown = true }
                        if event.type == .keyUp { receivedUp = true }
                    }
                    return event
                }) else { throw SeqDeckError.message("Cannot observe native keyboard delivery") }
                defer { NSEvent.removeMonitor(monitor) }
                guard let source = CGEventSource(stateID: .privateState),
                      let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
                    throw SeqDeckError.message("Cannot create native keyboard events")
                }
                down.flags = flags; up.flags = flags
                down.postToPid(ProcessInfo.processInfo.processIdentifier)
                up.postToPid(ProcessInfo.processInfo.processIdentifier)
                for _ in 0..<100 where !receivedDown || !receivedUp { try await Task.sleep(for: .milliseconds(20)) }
                guard receivedDown && receivedUp else { throw SeqDeckError.message("Native keyboard delivery failed for key \(key)") }
                try await pause()
            }
            func menu(_ key: String, shifted: Bool = false) -> NSMenuItem? {
                func items(_ value: NSMenu?) -> [NSMenuItem] { value?.items.flatMap { [$0] + items($0.submenu) } ?? [] }
                return items(NSApp.mainMenu).first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask.contains(.shift) == shifted }
            }
            // Native keyboard input targets this isolated process only.
            try await nativeKey(3, flags: .maskCommand)
            try require(motifState.visible, "Cmd+F opens motif search")
            guard let field = window.firstResponder as? NSTextView else { throw SeqDeckError.message("Motif search did not focus a native field editor") }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(motif, forType: .string)
            try await nativeKey(9, flags: .maskCommand)
            for _ in 0..<100 where motifState.running || motifState.results == nil { try await Task.sleep(for: .milliseconds(20)) }
            try require(motifState.results?.hits.count == 2, "Pasted 120 bp motif immediately finds both exact occurrences")
            try require(sequenceSelection?.ranges == [2..<122], "First hit uses canonical reference coordinates")
            try await nativeKey(36)
            try require(motifState.current == 1 && sequenceSelection?.ranges == [300..<420], "Return selects next occurrence")
            try await nativeKey(36, flags: .maskShift)
            try require(motifState.current == 0, "Shift-Return selects previous occurrence")
            try await nativeKey(36, flags: .maskShift)
            try require(motifState.current == 1, "Previous navigation wraps")
            field.setSelectedRange(NSRange(location:0,length:4))
            try await nativeKey(8,flags:.maskCommand)
            try require(NSPasteboard.general.string(forType:.string) == "ACCG", "Cmd+C in search copies selected field text")
            let hitSelection = sequenceSelection
            for mode in SequenceViewMode.allCases {
                activeViewMode = mode; try await pause()
                try require(sequenceSelection == hitSelection, "\(mode.rawValue) retains active motif coordinates")
                try captureAnnotation(window,to:output.appendingPathComponent("Motif-\(mode.rawValue.replacingOccurrences(of:" ",with:"-" )).png"))
            }
            appearance = .light;try await pause()
            try captureAnnotation(window,to:output.appendingPathComponent("Motif-Plasmid-Map-Light.png"))
            appearance = .dark;try await pause()
            try await nativeKey(53)
            try require(!motifState.visible && sequenceSelection == hitSelection, "Escape dismisses highlights but retains active selection [visible=\(motifState.visible) sameSel=\(sequenceSelection == hitSelection) responder=\(String(describing: window.firstResponder))]")
            try await nativeKey(8,flags:.maskCommand)
            try require(clipboardString() == motif, "Map Cmd+C copies selected forward DNA")
            try await nativeKey(8,flags:[.maskCommand,.maskShift])
            let reverseCopyItem = menu("c", shifted: true) ?? menu("C", shifted: true)
            try require(clipboardString() == String(repeating:"CGGT",count:30),
                        "Map Cmd+Shift+C copies reverse complement [menu=\(reverseCopyItem?.title ?? "missing") enabled=\(reverseCopyItem?.isEnabled == true) front=\(library.windows?.focusedModel === self) responder=\(String(describing: window.firstResponder)) clip=\(clipboardString()?.prefix(12) ?? "")]")

            activeViewMode = .sequence; try await pause()
            guard let root = window.contentView, let canvas = descendants(root).compactMap({ $0 as? NucleotideView }).first else { throw SeqDeckError.message("No nucleotide canvas") }
            func baseEvent(_ type: NSEvent.EventType, base: Int, complement: Bool = false, shift: Bool = false) throws {
                guard let p = canvas.basePoint(base,complement:complement), let event = NSEvent.mouseEvent(with:type,location:canvas.convert(p,to:nil),modifierFlags:shift ? .shift : [],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1) else { throw SeqDeckError.message("No base event") }
                if type == .leftMouseDown { canvas.mouseDown(with:event) } else if type == .leftMouseDragged { canvas.mouseDragged(with:event) } else { canvas.mouseUp(with:event) }
            }
            try baseEvent(.leftMouseDown,base:99,complement:true);try baseEvent(.leftMouseDragged,base:249);try baseEvent(.leftMouseUp,base:249)
            try require(sequenceSelection?.ranges == [99..<250], "Complement-row drag selects both strands through wrapped lines")
            try baseEvent(.leftMouseDown,base:49,shift:true)
            try require(sequenceSelection?.ranges == [49..<100], "Shift-click retains initial drag anchor and includes endpoints")
            try await pause();try await nativeKey(8,flags:.maskCommand)
            try require(clipboardString() == String(Array(dna)[49..<100]), "Sequence canvas native copy agrees with exact bases")

            for mode in [SequenceViewMode.linear,.plasmid] {
                inspectorVisible = true
                activeViewMode = mode; try await pause()
                guard let root = window.contentView, let surface = descendants(root).compactMap({ $0 as? SequenceCopyResponder.CopyView }).first else { throw SeqDeckError.message("No map copy responder") }
                let map = MoleculeMapView(record:record,mode:mode,selectedFeatureID:nil,selectedBases:nil,selectedFragment:nil,sites:[],selectedSite:nil,onFeature:{_ in},onSite:{_ in},onInterval:{_ in})
                let points = map.acceptancePoints(in:surface.bounds.size)
                func pointer(_ type: CGEventType, at point: CGPoint, flags: CGEventFlags = []) async throws {
                    let local = surface.isFlipped ? point : CGPoint(x:point.x,y:surface.bounds.height-point.y)
                    let eventType: NSEvent.EventType = type == .leftMouseDown ? .leftMouseDown : (type == .leftMouseUp ? .leftMouseUp : .leftMouseDragged)
                    let modifiers: NSEvent.ModifierFlags = flags.contains(.maskShift) ? .shift : []
                    guard let event = NSEvent.mouseEvent(with:eventType,location:surface.convert(local,to:nil),modifierFlags:modifiers,timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1) else { throw SeqDeckError.message("No pointer event") }
                    NSApp.postEvent(event,atStart:false)
                    try await Task.sleep(for:.milliseconds(35))
                }
                func click(_ point: CGPoint, shift: Bool = false) async throws {
                    try await pointer(.leftMouseDown,at:point,flags:shift ? .maskShift : [])
                    try await pointer(.leftMouseUp,at:point,flags:shift ? .maskShift : [])
                    try await pause()
                }
                guard let first = points[record.features[0].id],let second = points[record.features[1].id] else { throw SeqDeckError.message("Missing feature geometry") }
                try await click(first)
                try require(selectedFeatureID == record.features[0].id, "\(mode.rawValue) native feature click selects annotation")
                try await nativeKey(8,flags:.maskCommand)
                try require(clipboardString() == String(Array(dna)[20..<80]), "\(mode.rawValue) feature Cmd+C copies exact span")
                try await click(second,shift:true)
                try require(sequenceSelection?.ranges == [20..<260], "\(mode.rawValue) Shift-feature selects enclosing region including gap")
                try await nativeKey(8,flags:[.maskCommand,.maskShift])
                try require(clipboardString() == ComparisonEngine.reverseComplement(String(Array(dna)[20..<260])), "\(mode.rawValue) range reverse-complement shortcut")
                // Native pointer sweep along the molecule axis; no zoom required.
                let start = points["base-99"]!, end = points["base-249"]!
                try await pointer(.leftMouseDown,at:start)
                for step in 1...12 {
                    let fraction = CGFloat(step)/12
                    let point: CGPoint
                    if mode == .linear { point = CGPoint(x:start.x+(end.x-start.x)*fraction,y:start.y) }
                    else {
                        let origin = points["base-0"]!, center = CGPoint(x:surface.bounds.midX,y:surface.bounds.midY)
                        let radius = hypot(origin.x-center.x,origin.y-center.y)
                        let angle = (99.5+150*Double(fraction))/Double(dna.count)*2 * .pi
                        point = CGPoint(x:center.x+sin(angle)*radius,y:center.y-cos(angle)*radius)
                    }
                    try await pointer(.leftMouseDragged,at:point)
                }
                try await pointer(.leftMouseUp,at:end);try await pause()
                try require(sequenceSelection?.ranges == [99..<250], "\(mode.rawValue) native drag maps inclusive nucleotide coordinates")
                try captureAnnotation(window,to:output.appendingPathComponent("Selection-\(mode.rawValue.replacingOccurrences(of:" ",with:"-" )).png"))
                if mode == .plasmid {
                    let center = CGPoint(x:surface.bounds.midX,y:surface.bounds.midY)
                    let origin = points["base-0"]!, radius = hypot(origin.x-center.x,origin.y-center.y)
                    let start = points["base-550"]!, end = points["base-49"]!
                    try await pointer(.leftMouseDown,at:start)
                    for step in 1...12 {
                        let angle = (550.5+99*Double(step)/12)/600*2 * .pi
                        try await pointer(.leftMouseDragged,at:CGPoint(x:center.x+sin(angle)*radius,y:center.y-cos(angle)*radius))
                    }
                    try await pointer(.leftMouseUp,at:end);try await pause()
                    try require(sequenceSelection?.ranges == [550..<600,0..<50], "Ring drag crosses the origin without selecting the long arc")
                    try await nativeKey(8,flags:.maskCommand)
                    try require(clipboardString() == String(Array(dna)[550..<600])+String(Array(dna)[0..<50]), "Origin drag copies exact tail then head")
                    let shrinkAngle = 580.5/600*2 * Double.pi
                    try await click(CGPoint(x:center.x+sin(shrinkAngle)*radius,y:center.y-cos(shrinkAngle)*radius),shift:true)
                    try require(sequenceSelection?.ranges == [550..<581], "Shift-click after ring drag retains mouse-down anchor and can shrink the range")
                    try await click(start);try await click(end,shift:true)
                    try require(sequenceSelection?.ranges == [550..<600,0..<50], "Ring Shift-click chooses the shorter inclusive arc")
                    try captureAnnotation(window,to:output.appendingPathComponent("Origin-Plasmid-Map.png"))
                }
            }
            chooseFeature(record.features[2].id)
            try require(sequenceSelection?.ranges == [570..<600,0..<10], "Origin feature retains forward traversal across base one")
            try await pause();try await nativeKey(8,flags:.maskCommand)
            try require(clipboardString() == String(Array(dna)[570..<600])+String(Array(dna)[0..<10]), "Origin feature native copy uses tail then head")
            editAnnotation(create:true);try await pause()
            try require(annotationEditor?.region?.start == 570 && annotationEditor?.region?.endInclusive == 9, "Origin annotation draft receives exact circular coordinates")
            annotationEditor = nil;try await pause()
            chooseFeature(record.features[3].id)
            try require(sequenceSelection?.copiedBases(sequenceBytes) == String(Array(dna)[300..<310])+String(Array(dna)[340..<350]), "Multipart feature omits intervening gap")
            focusMotifSearch();setMotifQuery("ACCG");setMotifQuery("TTTTTTTTTTTTTTTTTT")
            for _ in 0..<100 where motifState.running { try await Task.sleep(for:.milliseconds(20)) }
            try require(motifState.query == "TTTTTTTTTTTTTTTTTT" && motifState.results?.hits.allSatisfy({$0.region.count == 18}) == true, "Rapid query replacement rejects stale results")
            setMotifQuery("A");chooseBase(50,extending:false);try await pause()
            try require(sequenceSelection?.ranges == [50..<51], "Late search cannot override manual selection")
            let secondSource = databaseURL.deletingLastPathComponent().appendingPathComponent("other.fasta")
            try Data(">other\nACGTACGT\n".utf8).write(to:secondSource)
            await importURLs([secondSource],destination:nil)
            try require(sequenceSelection == nil && motifState.query.isEmpty, "New tab has independent selection and search")
            selection = []
            activeID = record.id
            try require(sequenceSelection?.ranges == [50..<51] && motifState.query == "A", "Returning tab restores shared state")
            dismissMotifSearch();try await pause()
            let previousLocationFocus = searchFocusRequest
            try await nativeKey(1,flags:.maskCommand)
            try require(searchFocusRequest == previousLocationFocus && menu("s")?.title != "Find in Current Location", "Cmd+S does not invoke location search")
            try await nativeKey(3,flags:[.maskCommand,.maskShift])
            try require(menu("f",shifted:true)?.title == "Find in Current Location" && searchFocusRequest == previousLocationFocus + 1 && window.firstResponder is NSTextView, "Cmd+Shift+F focuses existing location search")
            try require(menu("f")?.title == "Find in Sequence", "Cmd+F remains dedicated to sequence search")
            let originalRecord = try await repository.record(id:record.id)
            try require(originalRecord.features == record.features, "Selection and cancelled annotation draft preserve features")
            try require(try await repository.record(id:record.id).bases == dna, "Stored DNA unchanged")
            try require(try await repository.originalSource(recordID:record.id).bytes == retained.bytes, "Original import bytes unchanged")
            try Data(("PASS: navigation acceptance\n"+evidence.joined(separator:"\n")+"\n").utf8).write(to:output.appendingPathComponent("result.txt"))
        } catch {
            if let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }) { try? captureAnnotation(window,to:output.appendingPathComponent("failure.png")) }
            try? Data(("FAIL: \(error.localizedDescription)\n"+evidence.joined(separator:"\n")+"\n").utf8).write(to:output.appendingPathComponent("result.txt"))
        }
        NSApp.terminate(nil)
    }
    private func clipboardString() -> String? { NSPasteboard.general.string(forType:.string) }
}
#endif
