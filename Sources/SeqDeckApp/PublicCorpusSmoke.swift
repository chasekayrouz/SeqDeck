#if DEBUG
import AppKit
import Foundation
import SeqDeckCore

extension AppModel {
    func runPublicCorpusSmokeIfRequested(repository: Repository) async {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--public-corpus"), index + 1 < arguments.count else { return }
        let verifying = arguments.contains("--verify-public-corpus")
        let directory = databaseURL.deletingLastPathComponent()
        let result = directory.appendingPathComponent(verifying ? "public-relaunch-result.txt" : "public-result.txt")
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw SeqDeckError.message(message) }
        }
        do {
            let corpus = URL(fileURLWithPath: arguments[index + 1])
            let urls = try FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "gb" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            try require(urls.count == 14, "Public fixture count")
            if verifying {
                try require(try await repository.records().count == 14, "Public records persist after process relaunch")
                try require(tabs.count == 2 && active?.features.count == 50, "Annotated tabs reload by ID")
                try require(active?.features.contains(where: { $0.values("gene").contains("tet") }) == true, "Feature payload survived relaunch")
                try Data("PASS: public corpus persisted; annotated tabs and features reloaded\n".utf8).write(to: result)
            } else {
                let began = Date()
                await importURLs(urls, destination: nil)
                let importSeconds = Date().timeIntervalSince(began)
                try require(error == nil, error ?? "Public import failed")
                try require(records.count == 14, "All public records imported")
                let bySource = Dictionary(uniqueKeysWithValues: records.map { ($0.sourceName, $0.id) })
                var featureCount = 0
                for url in urls {
                    guard let id = bySource[url.lastPathComponent] else { throw SeqDeckError.message("Missing catalog record for \(url.lastPathComponent)") }
                    let imported = try await repository.record(id: id)
                    featureCount += imported.features.count
                    try require(try await repository.originalSource(recordID: id).bytes == Data(contentsOf: url), "Original bytes for \(url.lastPathComponent)")
                }
                try require(featureCount == 199, "Public feature count")
                let joined = try await repository.record(id: bySource["CP174338_1.gb"]!)
                try require(joined.topology == .circular && joined.features[2].location.segments.count == 2, "Origin-spanning CDS imported")
                let denseID = bySource["J01749_1.gb"]!
                await open(joined.id)
                await open(denseID)
                let dense = try await repository.record(id: denseID)
                try require(dense.features.count == 50 && dense.features.contains(where: { $0.values("gene").contains("bla") }), "Dense annotation inspector data")
                try require(Translation.evaluate(dense.features[38], bases: dense.bases)?.derived != nil, "Reverse CDS translation")
                let layoutStart = Date()
                let layout = AnnotatedSequenceLayout(bases: dense.bases, features: dense.features)
                let layoutMS = Date().timeIntervalSince(layoutStart) * 1000
                try require(!layout.rows.isEmpty, "Plasmid annotation layout")
                try require(!dense.features.contains(where: { feature in
                    feature.displayLabel.count > 80 && feature.values("note").contains(feature.displayLabel)
                }), "Long notes are not track labels")
                selection = []
                globalSearch = true
                try await Task.sleep(for: .milliseconds(200))
                search = "tet"
                try await Task.sleep(for: .milliseconds(250))
                try require(records.contains(where: { $0.id == denseID }), "Mounted global gene search")
                for term in ["tetracycline resistance protein", "bla"] {
                    try require(try await repository.records(search: term).contains(where: { $0.id == denseID }), "Repository feature search: \(term)")
                }
                activeID = denseID
                selectedFeatureID = dense.features[38].id
                try await Task.sleep(for: .milliseconds(200))
                func canvas(in view: NSView) -> NucleotideView? {
                    if let match = view as? NucleotideView { return match }
                    for child in view.subviews { if let match = canvas(in: child) { return match } }
                    return nil
                }
                guard let root = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil })?.contentView,
                      canvas(in: root) != nil else { throw SeqDeckError.message("Annotated canvas did not mount") }
                let circlePlan = MoleculeMapLayout(length: dense.summary.length, topology: dense.topology, features: dense.features)
                try require(circlePlan.segments.count >= dense.features.count, "Public pBR322 map plan")
                activeViewMode = .linear
                try await Task.sleep(for: .milliseconds(120))
                activeViewMode = .plasmid
                try await Task.sleep(for: .milliseconds(120))
                try require(activeViewMode == .plasmid, "Public circular map mounted")
                for _ in 0..<40 where activeRestrictionResults.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
                guard let single = RestrictionCatalog.enzymes.first(where: { activeRestrictionResults[$0.name]?.count == 1 }) else {
                    throw SeqDeckError.message("No single cutter in public pBR322")
                }
                selectedEnzymes = [single.name]
                runDigest()
                try require(digestResult?.fragments.count == 1 && digestResult?.fragments.first?.length == dense.summary.length,
                            "Public plasmid single-cutter digest linearizes to one full-length fragment")
                try Data("PASS: imported 14 public records / 199 features in \(String(format: "%.3f", importSeconds)) s; pBR322 layout \(String(format: "%.2f", layoutMS)) ms; joined CDS, map views, \(single.name) single-cutter digest, labels, reverse translation and search verified\n".utf8).write(to: result)
            }
        } catch { try? Data("FAIL: \(error.localizedDescription)\n".utf8).write(to: result) }
        NSApp.terminate(nil)
    }
}
#endif
