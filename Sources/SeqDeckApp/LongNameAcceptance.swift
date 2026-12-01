#if DEBUG
import AppKit
import SeqDeckCore

extension AppModel {
    func checkLongNameExport(output: URL) async throws {
        guard let repository else { throw SeqDeckError.message("No repository") }
        for (stem, length, fasta) in [("long-locus-180",180,false),("long-locus-6000",6000,false),("long-fasta-6000",6000,true),("long-fasta-spaces",6000,true)] {
            let name = stem == "long-fasta-spaces" ? "Long FASTA construct with spaces and \"quotes\" Ω :: name" : "pExample_EnzymeVariant_Verified_2026"
            let bases = String(repeating: "ATGAAA", count: length / 6)
            let file = databaseURL.deletingLastPathComponent().appendingPathComponent(stem + (fasta ? ".fasta" : ".gb"))
            let text = fasta ? ">\(name)\n\(bases)\n" : """
            LOCUS       \(name) \(length) bp DNA circular
            DEFINITION  Synthetic long-name export regression.
            ACCESSION   TEST0001
            VERSION     TEST0001.1
            FEATURES             Location/Qualifiers
                 gene            complement(10..40)
                                 /label="imported feature"
                                 /note="first"
                                 /note="second"
            ORIGIN
                    1 \(bases)
            //
            """
            try Data(text.utf8).write(to: file)
            await importURLs([file], destination: nil)
            guard let original = active else { throw SeqDeckError.message("Long-name import failed") }
            let source = try await repository.originalSource(recordID: original.id)
            let request = AnnotationEditorRequest(baseline: try await repository.annotationSnapshot(recordID: original.id), feature: nil, selection: 0..<18)
            try await commitAnnotation(request, edit: AnnotationEdit(type: "gene", label: "Created in SeqDeck", locationText: "1..18"))
            let edit = AnnotationEditorRequest(baseline: try await repository.annotationSnapshot(recordID: original.id), feature: active!.features.last, selection: nil)
            try await commitAnnotation(edit, edit: AnnotationEdit(type: "gene", label: "Edited in SeqDeck", locationText: "complement(20..80)", qualifiers: ["note":"Current annotation after long-name import."]))
            let current = try await repository.record(id: original.id)
            let data = try await repository.genbank(recordID: original.id)
            let out = output.appendingPathComponent(stem + ".gb")
            try SafeExport.write(data, to: out)
            try writeAnnotationManifest(current, to: output.appendingPathComponent(stem + ".json"))
            let imported = try await repository.importSequences(urls: [out], folderID: nil)[0]
            let restored = try await repository.record(id: imported)
            guard restored.summary.name == name, restored.metadata?.locus == name,
                  restored.bases == current.bases, restored.topology == current.topology,
                  restored.features.map(\.location) == current.features.map(\.location),
                  restored.features.map(\.label) == current.features.map(\.label),
                  try await repository.genbank(recordID: imported) == data,
                  try await repository.originalSource(recordID: original.id).bytes == source.bytes,
                  current.bases == original.bases, current.sha256 == original.sha256 else { throw SeqDeckError.message("Long-name export changed content") }
            if stem == "long-locus-6000", let window = NSApp.windows.first(where: { $0.isVisible }) {
                browserVisible = false; selectedFeatureID = current.features.last?.id;activeViewMode = .sequence
                for theme in [AppAppearance.light,.dark] {
                    appearance = theme;try await Task.sleep(for: .milliseconds(150))
                    try captureAnnotation(window,to:output.appendingPathComponent("Long-Name-\(theme.rawValue).png"))
                }
            }
        }
    }
}
#endif
