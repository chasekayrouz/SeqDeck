import Foundation

/// Retained import files written for a set of records.
public struct OriginalSourcesExportResult: Sendable {
    public let directory: URL
    /// File names written, in record order. Records imported together share one file.
    public let files: [String]
    /// Records whose original source was written.
    public let recordCount: Int
    /// Records whose original source could not be read; the others were written.
    public let problems: [String]
}

extension Repository {
    /// The retained import files of `ids`, byte for byte, into a new or empty folder,
    /// with filesystem-safe names (`name 2.ext` when two imports share a name). Records
    /// imported together share one copy. Reads one snapshot and never modifies the
    /// repository; any write failure or cancellation removes what this run wrote.
    public func exportOriginalSources(ids: [String], to destination: URL, protecting protectedDirectory: URL) throws -> OriginalSourcesExportResult {
        guard !ids.isEmpty else { throw SeqDeckError.message("Select at least one sequence to export.") }
        try Task.checkCancellation()
        let run = try exportRoot(destination, protecting: protectedDirectory)
        do {
            return try db.readSnapshot {
                var used = Set<String>(), files = [String](), written = [String: String](), problems = [String](), count = 0, seen = Set<String>()
                for id in ids where seen.insert(id).inserted {
                    try Task.checkCancellation()
                    guard let row = try db.query("SELECT name, import_id FROM records WHERE id = ?", [.text(id)]).first else {
                        problems.append("A selected sequence no longer exists."); continue
                    }
                    let name = row.string("name"), importID = row.string("import_id")
                    if written[importID] != nil { count += 1; continue }
                    let original: (filename: String, bytes: Data)
                    do { original = try originalSource(recordID: id) } catch { problems.append("‘\(name)’: \(error.localizedDescription)"); continue }
                    let filename = original.filename as NSString, ext = filename.pathExtension
                    let keep = !ext.isEmpty && ext.count <= 10 && ext.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
                    let file = LibraryExport.unique(LibraryExport.safeName(keep ? filename.deletingPathExtension : original.filename), keep ? "." + ext : "", used: &used)
                    _ = try run.write(original.bytes, file, in: [])
                    written[importID] = file; files.append(file); count += 1
                }
                try Task.checkCancellation()
                guard count > 0 else { throw SeqDeckError.message(problems.first ?? "Nothing was exported.") }
                return OriginalSourcesExportResult(directory: run.root, files: files, recordCount: count, problems: problems)
            }
        } catch {
            run.rollback(marker: run.root.appendingPathComponent(LibraryExport.markerName))
            throw error
        }
    }
}
