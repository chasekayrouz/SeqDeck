import Foundation

extension Repository {
    /// The caller supplies the selected order; each entry is read and verified
    /// from the actor immediately before export.
    public func fasta(ids: [String]) throws -> Data {
        guard !ids.isEmpty else { throw SeqDeckError.message("Select at least one sequence to export.") }
        var output = Data()
        for id in ids {
            let sequence = try record(id: id)
            // Current labels cannot contain control characters. Imported headers
            // are deliberately not used because they can describe a different name.
            output.append(Data(">\(sequence.summary.name)\n".utf8))
            let bytes = Array(sequence.bases.utf8)
            for offset in stride(from: 0, to: bytes.count, by: 80) {
                output.append(contentsOf: bytes[offset..<min(offset + 80, bytes.count)])
                output.append(10)
            }
        }
        return output
    }

    public func originalSource(recordID: String) throws -> (filename: String, bytes: Data) {
        guard let row = try db.query("""
            SELECT i.filename, i.original_bytes, i.sha256 FROM imports i
            JOIN records r ON r.import_id = i.id WHERE r.id = ?
            """, [.text(recordID)]).first,
            case .blob(let bytes) = row["original_bytes"],
            Self.digest(bytes) == row.string("sha256") else {
            throw SeqDeckError.message("The retained original source is missing or failed its checksum.")
        }
        return (row.string("filename"), bytes)
    }
}
