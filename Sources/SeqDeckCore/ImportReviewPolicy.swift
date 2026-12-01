import Foundation

/// Decisions the import review makes from a preview. Nothing here writes or rereads files.
extension ImportPreview {
    /// Files that could not be read or parsed; they are never imported.
    public var failedFiles: [File] { files.filter { $0.error != nil } }

    /// True when a person should look before anything is stored: more than one file, a failed
    /// file, nothing to import, or any warning or duplicate (library, Trash or in-batch).
    /// A single clean file can be imported directly.
    public var needsReview: Bool {
        files.count != 1 || !failedFiles.isEmpty || items.isEmpty
            || items.contains { !$0.warnings.isEmpty || !$0.duplicates.isEmpty || !$0.batchDuplicates.isEmpty }
    }

    /// Items "Skip Duplicates" unchecks: an exact match (same DNA and topology) of a library or
    /// Trash record, or of an earlier item in this batch. The first of exact in-batch copies is
    /// kept; same-DNA matches with a different topology are never skipped.
    public var exactDuplicates: Set<ImportItemID> {
        Set(items.filter(\.isExactDuplicate).map(\.id))
    }

    /// The `skipping` set for `importSequences(_:folderID:skipping:)` that imports exactly `included`.
    public func skipping(including included: Set<ImportItemID>) -> Set<ImportItemID> {
        Set(items.map(\.id)).subtracting(included)
    }
}
