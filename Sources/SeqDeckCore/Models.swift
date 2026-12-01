import Foundation

public struct Folder: Identifiable, Sendable, Equatable {
    public let id: String
    public let parentID: String?
    public let name: String
}

/// Lightweight catalog entry: nucleotide payloads are loaded only when opened.
public struct RecordSummary: Identifiable, Sendable, Equatable {
    public let id: String
    public let folderID: String?
    public let name: String
    public let folderPath: String
    public let length: Int
    public let sourceName: String
    public let importedAt: String
    public let deletedAt: String?
    public let currentVersionID: String
    public var topology: Topology = .unknown
    public var featureCount = 0
    /// Timestamp of the current content version (rename or annotation changes included).
    /// A schema-migration baseline is not a user change, so it reports the import time.
    public var modifiedAt = ""
    public var definition = ""
    /// In the Scratchpad: a real, versioned record outside every folder.
    public var isScratch = false
}

public struct DNARecord: Identifiable, Sendable {
    public let summary: RecordSummary
    public let bases: String
    public let originalHeader: String
    public let sha256: String
    public let topology: Topology
    public let metadata: RecordMetadata?
    public let features: [SequenceFeature]
    /// The current version's free-text notes.
    public var notes: String? = nil
    public var id: String { summary.id }
    public var versionID: String { summary.currentVersionID }
    /// Ambiguous bases remain in the denominator; they are not counted as G or C.
    public var gcPercent: Double {
        100 * Double(bases.utf8.filter { $0 == 71 || $0 == 67 }.count) / Double(bases.utf8.count)
    }
}

public struct ParsedSequence: Sendable {
    public let name: String
    public let header: String
    public let bases: String
}

public enum SeqDeckError: LocalizedError {
    case message(String)
    public var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}
