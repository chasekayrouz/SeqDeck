import Foundation

/// Deliberately strict DNA-only FASTA. Never silently strips invalid biological data.
public enum FASTA {
    public static func parse(_ text: String) throws -> [ParsedSequence] {
        let alphabet = Set("ACGTRYSWKMBDHVN".utf8)
        var records: [ParsedSequence] = []
        var header: String?
        var bases = ""
        func finish() throws {
            guard let header else { return }
            guard !bases.isEmpty else { throw SeqDeckError.message("FASTA record ‘\(header)’ has no sequence.") }
            records.append(ParsedSequence(name: header, header: header, bases: bases))
        }
        // Normalize line endings only, including old Macintosh CR files.
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for (offset, raw) in normalized.components(separatedBy: "\n").enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix(">") {
                try finish()
                let value = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty else { throw SeqDeckError.message("Missing FASTA name on line \(offset + 1).") }
                header = value
                bases = ""
            } else {
                guard header != nil else { throw SeqDeckError.message("Expected a FASTA header (>) on line \(offset + 1).") }
                // Only ASCII spaces/tabs are permitted inside a sequence line.
                guard line.utf8.allSatisfy({ $0 < 128 }) else { throw SeqDeckError.message("Non-ASCII DNA on line \(offset + 1).") }
                let sequence = line.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\t", with: "").uppercased()
                guard sequence.utf8.allSatisfy({ alphabet.contains($0) }) else {
                    throw SeqDeckError.message("Invalid DNA on line \(offset + 1). Use IUPAC DNA letters ACGTRYSWKMBDHVN; RNA, gaps, digits and protein symbols are not accepted.")
                }
                bases += sequence
            }
        }
        try finish()
        guard !records.isEmpty else { throw SeqDeckError.message("This FASTA file contains no sequences.") }
        return records
    }
}
