import Foundation

public enum ImportFormat: String, Sendable { case fasta = "FASTA", genBank = "GenBank", snapGene = "SnapGene" }

/// One sequence in a previewed batch: its file's position in the URL list, then its order in that file.
public struct ImportItemID: Hashable, Comparable, Sendable {
    public let file: Int
    public let sequence: Int
    public init(file: Int, sequence: Int) { self.file = file; self.sequence = sequence }
    public static func < (a: Self, b: Self) -> Bool { (a.file, a.sequence) < (b.file, b.sequence) }
}

/// Duplicates always have identical normalized DNA (equal DNA SHA-256); topology may differ.
/// Rotations and reverse complements are not detected.
public enum DuplicateMatch: String, Sendable { case sameDNAAndTopology, sameDNA }

public struct ImportDuplicate: Sendable {
    /// A live or Trash record; `folderPath` and `folderID` locate it.
    public let record: RecordSummary
    public let match: DuplicateMatch
    public var inTrash: Bool { record.deletedAt != nil }
}

public struct ImportBatchDuplicate: Sendable {
    public let item: ImportItemID
    public let match: DuplicateMatch
}

/// A view of one shared DNA group, avoiding a copy of every match for every preview item.
public struct ImportLibraryMatches: RandomAccessCollection, Sendable {
    fileprivate let records: [RecordSummary]
    fileprivate let topology: Topology
    public var startIndex: Int { 0 }
    public var endIndex: Int { records.count }
    public func index(after i: Int) -> Int { i + 1 }
    public func index(before i: Int) -> Int { i - 1 }
    public subscript(position: Int) -> ImportDuplicate {
        let record = records[position]
        return ImportDuplicate(record: record, match: record.topology == topology ? .sameDNAAndTopology : .sameDNA)
    }
}

/// All other batch members with the same DNA, sharing storage and excluding this item.
public struct ImportBatchMatches: RandomAccessCollection, Sendable {
    fileprivate struct Entry: Sendable {
        let item: ImportItemID
        let topology: Topology
    }
    fileprivate let entries: [Entry]
    fileprivate let excludedIndex: Int
    fileprivate let topology: Topology
    public var startIndex: Int { 0 }
    public var endIndex: Int { entries.count - 1 }
    public func index(after i: Int) -> Int { i + 1 }
    public func index(before i: Int) -> Int { i - 1 }
    public subscript(position: Int) -> ImportBatchDuplicate {
        precondition(indices.contains(position))
        let entry = entries[position < excludedIndex ? position : position + 1]
        return ImportBatchDuplicate(item: entry.item, match: entry.topology == topology ? .sameDNAAndTopology : .sameDNA)
    }
}

/// What `importSequences` would store, computed without writing. It retains the parsed files,
/// so importing a preview stores exactly the bytes and sequences that were shown.
public struct ImportPreview: Sendable {
    public struct Item: Identifiable, Sendable {
        public let id: ImportItemID
        public let name: String
        public let length: Int
        public let topology: Topology
        public let featureCount: Int
        /// Skipped or inexactly representable source content (SnapGene only).
        public let warnings: [String]
        /// SHA-256 of the normalized DNA only, as stored for records.
        public let sha256: String
        /// Live records first, then Trash, each by name.
        public let duplicates: ImportLibraryMatches
        /// Every other item in this batch with the same DNA, in batch order.
        public let batchDuplicates: ImportBatchMatches
        /// Matches a library/Trash record or an earlier batch item in both DNA and topology.
        public let isExactDuplicate: Bool
    }
    public struct File: Identifiable, Sendable {
        public let id: Int
        public let url: URL
        public let format: ImportFormat?
        public let items: [Item]
        /// Read or parse failure; such a file is never imported from this preview.
        public let error: String?
        public var filename: String { url.lastPathComponent }
    }
    public let files: [File]
    let parsed: [ParsedImportFile?]
    public var items: [Item] { files.flatMap(\.items) }
}

/// One selected file parsed exactly as import stores it, shared by import and preview.
struct ParsedImportFile: Sendable {
    let filename: String
    let bytes: Data
    let format: ImportFormat
    let sequences: [ImportedSequence]

    /// SnapGene is recognized by its cookie before the text checks; a binary `.dna` file without
    /// one is reported as an invalid SnapGene file. Errors carry the filename.
    static func read(_ url: URL) throws -> ParsedImportFile {
        guard url.isFileURL else { throw SeqDeckError.message("Choose a file on this Mac.") }
        return try parse(Data(contentsOf: url), filename: url.lastPathComponent)
    }

    static func parse(_ data: Data, filename: String) throws -> ParsedImportFile {
        let path = filename as NSString
        let text = data.contains(0) ? nil : String(data: data, encoding: .utf8)
        do {
            if SnapGene.hasCookie(data) || (text == nil && path.pathExtension.lowercased() == "dna") {
                // .dna files have no reliable record name, so the filename stem names the record.
                let stem = path.deletingPathExtension
                let name = stem.trimmingCharacters(in: .whitespaces).isEmpty ? filename : stem
                return Self(filename: filename, bytes: data, format: .snapGene, sequences: [try SnapGene.parse(data, name: name, header: filename)])
            }
            guard let text else { throw SeqDeckError.message("expected a UTF-8 DNA text file or a SnapGene .dna file.") }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("LOCUS ") {
                return Self(filename: filename, bytes: data, format: .genBank, sequences: try GenBank.parse(text))
            }
            return Self(filename: filename, bytes: data, format: .fasta, sequences: try FASTA.parse(text).map {
                ImportedSequence(name: $0.name, header: $0.header, bases: $0.bases, topology: .unknown, metadata: nil, features: [])
            })
        } catch { throw SeqDeckError.message("\(filename): \(error.localizedDescription)") }
    }
}

extension Repository {
    /// Parses every file exactly as import would and reports DNA duplicates. Writes nothing.
    /// A file that cannot be read or parsed is reported with its error; the others still preview.
    /// `progress` receives (files read, total) after each file; cancelling the calling task stops
    /// between files and while grouping records with `CancellationError`.
    public func previewImport(urls: [URL], progress: (@Sendable (Int, Int) -> Void)? = nil) throws -> ImportPreview {
        var parsed = [Result<ParsedImportFile, Error>]()
        for url in urls {
            try Task.checkCancellation()
            parsed.append(Result { try ParsedImportFile.read(url) })
            progress?(parsed.count, urls.count)
        }
        try Task.checkCancellation()
        var checksums = [ImportItemID: String](), topologies = [ImportItemID: Topology]()
        for case let (fileIndex, .success(file)) in parsed.enumerated() {
            for (index, sequence) in file.sequences.enumerated() {
                try Task.checkCancellation()
                let id = ImportItemID(file: fileIndex, sequence: index)
                checksums[id] = Self.digest(Data(sequence.bases.utf8)); topologies[id] = sequence.topology
            }
        }
        let existing = try db.readSnapshot { try recordsWithDNA(Set(checksums.values)) }
        let existingTopologies = existing.mapValues { Set($0.map { $0.topology.rawValue }) }
        let batch = Dictionary(grouping: checksums.keys.sorted()) { checksums[$0]! }.mapValues {
            $0.map { ImportBatchMatches.Entry(item: $0, topology: topologies[$0]!) }
        }
        var positions = [ImportItemID: Int](), firstExact = [String: [String: ImportItemID]]()
        for (checksum, entries) in batch {
            var first = [String: ImportItemID]()
            for (position, entry) in entries.enumerated() {
                try Task.checkCancellation()
                positions[entry.item] = position
                if first[entry.topology.rawValue] == nil { first[entry.topology.rawValue] = entry.item }
            }
            firstExact[checksum] = first
        }
        let files = try parsed.enumerated().map { fileIndex, result -> ImportPreview.File in
            switch result {
            case .failure(let error):
                return ImportPreview.File(id: fileIndex, url: urls[fileIndex], format: nil, items: [], error: error.localizedDescription)
            case .success(let file):
                let items = try file.sequences.enumerated().map { index, sequence -> ImportPreview.Item in
                    try Task.checkCancellation()
                    let id = ImportItemID(file: fileIndex, sequence: index), checksum = checksums[id]!
                    return ImportPreview.Item(id: id, name: sequence.name, length: sequence.bases.utf8.count, topology: sequence.topology,
                        featureCount: sequence.features.count, warnings: sequence.warnings, sha256: checksum,
                        duplicates: ImportLibraryMatches(records: existing[checksum, default: []], topology: sequence.topology),
                        batchDuplicates: ImportBatchMatches(entries: batch[checksum]!, excludedIndex: positions[id]!, topology: sequence.topology),
                        isExactDuplicate: existingTopologies[checksum]?.contains(sequence.topology.rawValue) == true
                            || firstExact[checksum]![sequence.topology.rawValue]! < id)
                }
                return ImportPreview.File(id: fileIndex, url: urls[fileIndex], format: file.format, items: items, error: nil)
            }
        }
        return ImportPreview(files: files, parsed: parsed.map { try? $0.get() })
    }

    /// Live and Trash records whose DNA checksum is one of `checksums`, grouped by checksum:
    /// live records first, then Trash, each by name.
    func recordsWithDNA(_ checksums: Set<String>) throws -> [String: [RecordSummary]] {
        var checksumByID = [String: String]()
        for row in try db.query("SELECT id, sha256 FROM records WHERE sha256 IN (SELECT value FROM json_each(?))",
                                [.text(try AnnotationCoding.encode(checksums.sorted()))]) {
            checksumByID[row.string("id")] = row.string("sha256")
        }
        guard !checksumByID.isEmpty else { return [:] }
        let rows = try db.query(Self.summarySQL + " WHERE r.id IN (SELECT value FROM json_each(?)) ORDER BY r.deleted_at IS NOT NULL, r.name COLLATE NOCASE, r.id",
                                [.text(try AnnotationCoding.encode(checksumByID.keys.sorted()))])
        return Dictionary(grouping: rows.map(Self.summary)) { checksumByID[$0.id]! }
    }

    /// Imports the previewed files without reading them again, omitting `skipping`. Files that
    /// failed in the preview, or whose items are all skipped, store nothing. Like
    /// `importSequences(urls:folderID:declaredTopology:scratch:)`, any failure rolls back the whole batch.
    /// `declaredTopologies` declares the topology of individual FASTA sequences (`.unknown`
    /// declares none), overriding `declaredTopology`; any other format is refused.
    @discardableResult public func importSequences(_ preview: ImportPreview, folderID: String?, skipping: Set<ImportItemID> = [],
                                                   declaredTopology: Topology? = nil, declaredTopologies: [ImportItemID: Topology] = [:],
                                                   scratch: Bool = false) throws -> [String] {
        guard skipping.isSubset(of: preview.items.map(\.id)) else {
            throw SeqDeckError.message("The import selection does not match the preview. Nothing was imported.")
        }
        let fasta = Set(preview.files.filter { $0.format == .fasta }.flatMap { $0.items.map(\.id) })
        guard Set(declaredTopologies.keys).isSubset(of: fasta) else {
            throw SeqDeckError.message("Only FASTA sequences take a declared topology; GenBank and SnapGene files keep their own. Nothing was imported.")
        }
        return try insertImports(preview.parsed, folderID: folderID, skipping: skipping, declaredTopology: declaredTopology,
                                 declaredTopologies: declaredTopologies, scratch: scratch)
    }
}
