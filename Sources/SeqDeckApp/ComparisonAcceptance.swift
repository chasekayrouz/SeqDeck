#if DEBUG
import AppKit
import SeqDeckCore

extension AppModel {
    func runComparisonAcceptance() async {
        let output=URL(fileURLWithPath:CommandLine.arguments.last!)
        let resultFile=output.appendingPathComponent("result.txt")
        do {
            try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
            guard let repository, try await repository.records().isEmpty else {throw SeqDeckError.message("Comparison acceptance requires an empty test repository")}
            let root=URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
            let fixture=root.appendingPathComponent("Fixtures/Comparison")
            await importURLs([fixture.appendingPathComponent("expected.gb")],destination:nil)
            guard let reference=active else {throw SeqDeckError.message(error ?? "No reference")}
            let source=try await repository.originalSource(recordID:reference.id)
            selection=[]; browserVisible=false; inspectorVisible=false; showComparison()
            guard let session=comparisons[reference.id] else {throw SeqDeckError.message("No comparison session")}
            let started=Date()
            session.intent = .whole; session.load(urls:[fixture.appendingPathComponent("whole.fasta")])
            try await waitForComparison(session)
            guard let whole=session.selected, whole.coveredBases == 6000, whole.editDistance == 9 else {throw SeqDeckError.message("Whole synthetic differences incorrect: \(session.selected?.editDistance ?? -1)")}
            let wholeMS=Date().timeIntervalSince(started)*1000
            // Cancel and immediately replace; a late result from the old run must not appear.
            let stale=ComparisonInput(name:"stale",bases:String(repeating:"A",count:50_000))
            session.compare(inputs:[stale]);session.cancel()
            session.intent = .partial;session.load(urls:[fixture.appendingPathComponent("reads.fasta")])
            try await waitForComparison(session)
            guard session.results.count == 3, !session.results.contains(where:{$0.query.name == "stale"}),
                  session.results[0].orientation == .reverse, session.results[0].coveredBases == 750 else {throw SeqDeckError.message("Replacement or reverse/partial result failed")}
            // Selection and digest ownership are exercised without any ContentView callback.
            selectedBases=10..<25; digestWorkspace=true
            let firstQuery=session.inputs[0]
            let secondFile=databaseURL.deletingLastPathComponent().appendingPathComponent("second.fasta")
            try Data(">Second reference\nACGTACGTACGT\n".utf8).write(to:secondFile)
            let secondID=try await repository.importSequences(urls:[secondFile],folderID:nil)[0]
            await open(secondID)
            guard selectedBases == nil, digestResult == nil, !digestWorkspace, !comparisonVisible else {throw SeqDeckError.message("Cross-tab state leak")}
            selectedBases=1..<3;showComparison()
            activeID=reference.id
            guard selectedBases == 10..<25,digestWorkspace,comparisons[reference.id] === session else {throw SeqDeckError.message("Per-tab state not restored")}
            digestWorkspace=false
            // Rerun SAME query identity with changed intent, then inspect mounted NSView result identity.
            session.compare(inputs:[firstQuery]);try await waitForComparison(session)
            session.intent = .whole;try await waitForComparison(session)
            guard session.results.allSatisfy({$0.intent == .whole}) else {throw SeqDeckError.message("Intent/results mismatch")}
            session.intent = .partial;try await waitForComparison(session)
            try await Task.sleep(for:.milliseconds(200))
            guard let window=NSApp.windows.first(where:{$0.isVisible && $0.sheetParent == nil}) else {throw SeqDeckError.message("No mounted window")}
            func canvas(_ view:NSView)->ComparisonBasesView? {
                if let view=view as? ComparisonBasesView{return view}
                for child in view.subviews {if let found=canvas(child){return found}};return nil
            }
            guard let mounted=window.contentView.flatMap(canvas), mounted.result.analysisID == session.selected?.analysisID,
                  mounted.result.intent == .partial else {throw SeqDeckError.message("Stale mounted alignment after rerun")}
            mounted.selectAll(nil)
            guard session.selection?.count == session.selected?.columns.count else {throw SeqDeckError.message("Comparison selection failed")}
            session.copy(query:true,original:true)
            guard NSPasteboard.general.string(forType:.string) == firstQuery.bases else {throw SeqDeckError.message("Original reverse-query copy failed")}
            var renderMS=[Double]()
            for (name,size) in [("standard",NSSize(width:1400,height:900)),("large",NSSize(width:1800,height:1050)),("narrow",NSSize(width:1000,height:760))] {
                window.setContentSize(size)
                for theme in [AppAppearance.light,.dark] {
                    appearance=theme
                    for intent in [ComparisonIntent.whole,.partial] {
                        session.intent=intent
                        session.load(urls:[fixture.appendingPathComponent(intent == .whole ? "whole.fasta":"reads.fasta")])
                        try await waitForComparison(session)
                        session.navigate(0)
                        try await Task.sleep(for:.milliseconds(250))
                        guard let view=window.contentView?.superview else {throw SeqDeckError.message("Missing content")}
                        view.layoutSubtreeIfNeeded()
                        let start=Date(); if let bases=canvas(view) { bases.needsDisplay=true; bases.displayIfNeeded() };renderMS.append(Date().timeIntervalSince(start)*1000)
                        guard let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds) else {throw SeqDeckError.message("No bitmap")}
                        view.cacheDisplay(in:view.bounds,to:bitmap)
                        let data=bitmap.representation(using:.png,properties:[:])!
                        try data.write(to:output.appendingPathComponent("Comparison-\(intent == .whole ? "Whole":"Partial")-\(theme.rawValue)-\(name).png"))
                    }
                }
            }
            session.compare(inputs:[stale]);close(reference.id)
            try await Task.sleep(for:.milliseconds(200))
            guard comparisons[reference.id] == nil else {throw SeqDeckError.message("Closed session reappeared")}
            let after=try await repository.record(id:reference.id)
            guard after.bases == reference.bases,after.features == reference.features,after.topology == reference.topology,
                  try await repository.originalSource(recordID:reference.id).bytes == source.bytes,
                  try await repository.records().count == 2,try await repository.integrityCheck() == "ok" else {throw SeqDeckError.message("Comparison mutated repository")}
            struct RegressionFixture: Decodable { struct Case: Decodable { let name:String;let reference:String;let query:String };let cases:[Case] }
            let regression=try JSONDecoder().decode(RegressionFixture.self,from:Data(contentsOf:fixture.appendingPathComponent("circular-terminal-indels.json")))
            guard let six=regression.cases.first(where:{$0.reference.count == 6000}) else {throw SeqDeckError.message("Missing circular regression fixture")}
            let regressionFile=databaseURL.deletingLastPathComponent().appendingPathComponent("circular-regression.gb")
            let regressionText="LOCUS       circular_regression 6000 bp DNA circular SYN 01-JAN-2026\nFEATURES             Location/Qualifiers\nORIGIN\n        1 \(six.reference.lowercased())\n//\n"
            try Data(regressionText.utf8).write(to:regressionFile)
            await importURLs([regressionFile],destination:nil)
            guard let regressionReference=active,regressionReference.bases == six.reference else {throw SeqDeckError.message("Circular regression reference did not mount")}
            let regressionSource=try await repository.originalSource(recordID:regressionReference.id)
            showComparison()
            guard let regressionSession=comparisons[regressionReference.id] else {throw SeqDeckError.message("No circular regression comparison workspace")}
            regressionSession.intent = .whole
            let forward=ComparisonInput(name:"Regression forward",bases:six.query)
            let reverse=ComparisonInput(name:"Regression reverse",bases:ComparisonEngine.reverseComplement(six.query))
            regressionSession.compare(inputs:[forward,reverse])
            try await waitForComparison(regressionSession)
            guard regressionSession.results.count == 2 else {throw SeqDeckError.message("Circular regression result count")}
            for compared in regressionSession.results {
                let kinds=compared.columns.compactMap(\.kind)
                guard compared.editDistance == 7,kinds.filter({$0 == .insertion}).count == 7,
                      !kinds.contains(.substitution),!kinds.contains(.deletion),
                      compared.coveredBases == 6000,compared.unalignedQueryBases == 0 else {
                    throw SeqDeckError.message("Mounted circular regression still reports spurious differences")
                }
            }
            regressionSession.select(forward.id)
            regressionSession.navigate(0)
            window.setContentSize(NSSize(width:1400,height:900));appearance = .light
            try await Task.sleep(for:.milliseconds(250))
            guard let regressionView=window.contentView?.superview,
                  let regressionCanvas=canvas(regressionView),regressionCanvas.result.analysisID == regressionSession.selected?.analysisID,
                  let regressionBitmap=regressionView.bitmapImageRepForCachingDisplay(in:regressionView.bounds) else {
                throw SeqDeckError.message("Corrected comparison did not mount in workspace")
            }
            regressionView.cacheDisplay(in:regressionView.bounds,to:regressionBitmap)
            try regressionBitmap.representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent("Comparison-Circular-Terminal-Indels.png"))
            let regressionAfter=try await repository.record(id:regressionReference.id)
            guard regressionAfter.bases == regressionReference.bases,regressionAfter.features == regressionReference.features,
                  try await repository.originalSource(recordID:regressionReference.id).bytes == regressionSource.bytes,
                  try await repository.integrityCheck() == "ok" else {throw SeqDeckError.message("Circular comparison mutated repository")}
            let report="PASS: synthetic 6kb whole/partial/reverse/origin differences; circular terminal-indel correction (both orientations); cancellation/replacement; tab state; intent rerun and mounted identity; copy; immutable repository; 13 public-safe captures.\nWhole comparison load+analysis+UI wait: \(wholeMS) ms. Redraw max: \(renderMS.max() ?? 0) ms.\n"
            try Data(report.utf8).write(to:resultFile)
        } catch {try? Data("FAIL: \(error.localizedDescription)\n".utf8).write(to:resultFile)}
        NSApp.terminate(nil)
    }
    private func waitForComparison(_ session:ComparisonSession) async throws {
        for _ in 0..<600 where session.running {try await Task.sleep(for:.milliseconds(20))}
        guard !session.running,!session.results.isEmpty else {throw SeqDeckError.message("Comparison failed/timed out: \(session.status)")}
    }
}
#endif
