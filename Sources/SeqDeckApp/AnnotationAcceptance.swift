#if DEBUG
import AppKit
import SeqDeckCore

extension AppModel {
    func runAnnotationAcceptance() async {
        let output=URL(fileURLWithPath:CommandLine.arguments.last!)
        let report=output.appendingPathComponent("result.txt")
        do {
            try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
            guard let repository,try await repository.records().isEmpty else {throw SeqDeckError.message("Requires an empty isolated repository")}
            let fixture=URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("Fixtures/Comparison/expected.gb")
            await importURLs([fixture],destination:nil)
            guard let record=active else {throw SeqDeckError.message(error ?? "No reference")}
            selection=[];browserVisible=false;inspectorVisible=true
            let source=try await repository.originalSource(recordID:record.id)
            selectedBases=180..<540;editAnnotation(create:true)
            try await Task.sleep(for:.milliseconds(250))
            guard let request=annotationEditor else {throw SeqDeckError.message("Selection did not open editor")}
            guard let window=NSApp.windows.first(where:{$0.isVisible && $0.sheetParent == nil}) else {throw SeqDeckError.message("No window")}
            for theme in [AppAppearance.light,.dark] {
                appearance=theme;window.setContentSize(NSSize(width:1250,height:900))
                try await Task.sleep(for:.milliseconds(200))
                try captureAnnotation(window,to:output.appendingPathComponent("Annotation-Editor-\(theme.rawValue).png"))
            }
            try await commitAnnotation(request,edit:AnnotationEdit(type:"CDS",label:"New reporter",locationText:"181..540",qualifiers:["note":"Synthetic \"quoted\" note with multiple lines\ncontinued here","transl_table":"11","ApEinfo_fwdcolor":"#68A8DC"]))
            dismissAcceptanceAnnotationSheet()
            guard let created=active?.features.last,created.label == "New reporter" else {throw SeqDeckError.message("Creation failed")}
            if ProcessInfo.processInfo.environment["SEQDECK_NATIVE_KEYBOARD"] == "1" {
                try await checkNativeUndo(recordID: record.id, output: output)
            }
            let baseline=try await repository.annotationSnapshot(recordID:record.id)
            let editRequest=AnnotationEditorRequest(baseline:baseline,feature:created,selection:nil)
            annotationEditor=editRequest
            for theme in [AppAppearance.light,.dark] {
                appearance=theme;window.setContentSize(NSSize(width:1000,height:760))
                try await Task.sleep(for:.milliseconds(250))
                try captureAnnotation(window,to:output.appendingPathComponent("Annotation-Edit-CDS-\(theme.rawValue).png"))
            }
            dismissAcceptanceAnnotationSheet()
            try await commitAnnotation(editRequest,edit:AnnotationEdit(type:"CDS",label:"Reverse reporter",locationText:"complement(181..540)",qualifiers:["codon_start":"2"]))
            guard active?.features.last?.location.segments.first?.strand == .reverse else {throw SeqDeckError.message("Reverse edit failed")}
            await undoAnnotation();guard active?.features.last == created else {throw SeqDeckError.message("Saved Undo failed")}
            await undoAnnotation(redo:true)
            let edited=try await repository.record(id:record.id)
            // Explicit circular origin-spanning annotation via the same repository boundary.
            let origin=try AnnotationForms.location(start:5800,end:90,reverse:true,length:6000,topology:.circular)
            let originRequest=AnnotationEditorRequest(baseline:try await repository.annotationSnapshot(recordID:record.id),feature:nil,selection:nil)
            try await commitAnnotation(originRequest,edit:AnnotationEdit(type:"gene",label:"Origin crossing",locationText:origin))
            selectedFeatureID=created.id
            for (sizeName,size) in [("standard",NSSize(width:1400,height:900)),("narrow",NSSize(width:1000,height:760))] {
                window.setContentSize(size)
                for theme in [AppAppearance.light,.dark] {
                    appearance=theme
                    for mode in SequenceViewMode.allCases {
                        activeViewMode=mode
                        try await Task.sleep(for:.milliseconds(200))
                        try captureAnnotation(window,to:output.appendingPathComponent("Annotation-\(mode.rawValue.replacingOccurrences(of:" ",with:"-"))-\(theme.rawValue)-\(sizeName).png"))
                    }
                }
            }
            activeViewMode = .sequence
            let current=try await repository.record(id:record.id)
            let exported=try await repository.genbank(recordID:record.id)
            try SafeExport.write(exported,to:output.appendingPathComponent("edited.gb"))
            try writeAnnotationManifest(current,to:output.appendingPathComponent("edited.json"))
            let roundTrip=try await repository.importSequences(urls:[output.appendingPathComponent("edited.gb")],folderID:nil)[0]
            let reimported=try await repository.record(id:roundTrip)
            guard reimported.bases == current.bases,reimported.features.map(\.location) == current.features.map(\.location) else {throw SeqDeckError.message("Semantic reimport failed")}
            // Cross-tab undo does not target the former active record.
            await open(roundTrip);await refreshAnnotationUndo()
            guard annotationUndo?.undo == nil else {throw SeqDeckError.message("Cross-tab undo leaked")}
            activeID=record.id;await refreshAnnotationUndo()
            guard annotationUndo?.undo != nil else {throw SeqDeckError.message("Original undo history missing")}
            showComparison();guard comparisons[record.id] != nil else {throw SeqDeckError.message("No comparison")}
            selectedFeatureID=created.id;deleteSelectedAnnotation()
            // The delete task may not have started yet. Wait for its committed
            // state and complete UI refresh, rather than a fixed timing window.
            for _ in 0..<100 {
                if !busy, comparisons[record.id]?.reference.features.contains(where:{$0.id == created.id}) == false,
                   active?.features.contains(where:{$0.id == created.id}) == false { break }
                try await Task.sleep(for:.milliseconds(20))
            }
            guard !busy else {throw SeqDeckError.message("Annotation deletion did not finish")}
            // Annotation-only changes keep the comparison, rebound to the current annotations.
            guard let kept=comparisons[record.id],kept.reference.features == active?.features else {throw SeqDeckError.message("Comparison was not rebound to the current annotations")}
            comparisonVisible=false
            await undoAnnotation()
            guard active?.features.contains(where:{$0.id == created.id}) == true else {throw SeqDeckError.message("Deleted identity not restored")}
            let fasta=databaseURL.deletingLastPathComponent().appendingPathComponent("annotated.fasta")
            try Data(">FASTA record with spaces\n\(String(repeating:"ATGAAA",count:30))\n".utf8).write(to:fasta)
            let fastaID=try await repository.importSequences(urls:[fasta],folderID:nil)[0]
            _ = try await repository.saveAnnotation(baseline:repository.annotationSnapshot(recordID:fastaID),featureID:nil,edit:AnnotationEdit(type:"CDS",label:"FASTA coding",locationText:"1..180",qualifiers:["note":String(repeating:"Multiline quoted \"text\" example. ",count:5)]))
            let fastaRecord=try await repository.record(id:fastaID)
            try SafeExport.write(try await repository.genbank(recordID:fastaID),to:output.appendingPathComponent("annotated-fasta.gb"))
            try writeAnnotationManifest(fastaRecord,to:output.appendingPathComponent("annotated-fasta.json"))
            let complexFixture=URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("Fixtures/GenBank/circular.gb")
            let complexID=try await repository.importSequences(urls:[complexFixture],folderID:nil)[0]
            let complexBaseline=try await repository.annotationSnapshot(recordID:complexID)
            let joined=complexBaseline.record.features[5]
            _ = try await repository.saveAnnotation(baseline:complexBaseline,featureID:joined.id,edit:AnnotationEdit(type:joined.type,label:"Joined edited",qualifiers:["note":"Preserved joined location; quoted \"content\"."]))
            let complexRecord=try await repository.record(id:complexID)
            try SafeExport.write(try await repository.genbank(recordID:complexID),to:output.appendingPathComponent("complex.gb"))
            try writeAnnotationManifest(complexRecord,to:output.appendingPathComponent("complex.json"))
            guard try await repository.originalSource(recordID:record.id).bytes == source.bytes,
                  edited.bases == record.bases,edited.sha256 == record.sha256,edited.topology == record.topology else {throw SeqDeckError.message("Immutable payload changed")}
            try await checkLongNameExport(output: output)
            let backup=try await repository.backup();await restoreBackup(from:backup)
            await refreshAnnotationUndo()
            guard annotationUndo?.undo == nil,comparisons.isEmpty,try await repository.integrityCheck() == "ok" else {throw SeqDeckError.message("Restore did not invalidate analysis/history")}
            try Data("PASS: mounted long-name export; native keyboard \(ProcessInfo.processInfo.environment["SEQDECK_NATIVE_KEYBOARD"] == "1" ? "checked" : "not requested"); create/edit/Undo/Redo/delete/Undo/export/reimport; CDS refresh; circular feature; cross-tab undo; comparison rebinding; backup/restore; unchanged DNA/source; both appearances/two sizes.\n".utf8).write(to:report)
        } catch {try? Data("FAIL: \(error.localizedDescription)\n".utf8).write(to:report)}
        dismissAcceptanceAnnotationSheet()
        try? await Task.sleep(for: .milliseconds(350))
        NSApp.terminate(nil)
    }
    /// Direct model saves bypass the editor's native dismiss action. Close its
    /// sheet explicitly so later map captures and process termination are real.
    private func dismissAcceptanceAnnotationSheet() {
        annotationEditor = nil
        for window in NSApp.windows where window.sheetParent == nil {
            if let sheet = window.attachedSheet { window.endSheet(sheet); sheet.orderOut(nil) }
        }
    }
    func captureAnnotation(_ window:NSWindow,to url:URL) throws {
        guard let view=window.contentView?.superview,let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds) else {throw SeqDeckError.message("No capture")}
        view.layoutSubtreeIfNeeded();view.cacheDisplay(in:view.bounds,to:bitmap)
        try bitmap.representation(using:.png,properties:[:])!.write(to:url)
        if let sheet=window.attachedSheet,let root=sheet.contentView?.superview,let bmp=root.bitmapImageRepForCachingDisplay(in:root.bounds) {
            root.layoutSubtreeIfNeeded();root.cacheDisplay(in:root.bounds,to:bmp)
            try bmp.representation(using:.png,properties:[:])!.write(to:url)
        }
    }
    func writeAnnotationManifest(_ record:DNARecord,to url:URL) throws {
        let features:[[String:Any]]=record.features.map { f in
            ["type":f.type,"label":f.displayLabel,"rawLocation":f.rawLocation,"partial":f.location.segments.map{$0.partial},"segments":f.location.segments.map{["start":$0.range.lowerBound,"end":$0.range.upperBound,"strand":$0.strand == .forward ? 1 : -1]},
             "qualifiers":f.qualifiers.map{["key":$0.key,"value":$0.value as Any? ?? NSNull()]}]
        }
        let object:[String:Any] = ["name":record.summary.name,"bases":record.bases,"topology":record.topology.rawValue,"definition":record.metadata?.definition ?? "","features":features,"locus":record.metadata?.locus ?? record.summary.name,"accession":record.metadata?.accession ?? "","version":record.metadata?.version ?? ""]
        try JSONSerialization.data(withJSONObject:object,options:[.prettyPrinted,.sortedKeys]).write(to:url)
    }
}
#endif
