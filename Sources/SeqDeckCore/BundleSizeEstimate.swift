import Foundation

/// The approximate size of a `.seqdeck` bundle before it is written, for both history choices.
/// It is a display hint only: the written file reports its real size.
public struct BundleSizeEstimate: Equatable, Sendable {
    /// Live records counted (Trash records are not exported).
    public let records: Int
    /// Versions a `full` bundle would carry; a `head` bundle carries one per record.
    public let versions: Int
    public let headBytes: Int
    public let fullBytes: Int

    public func bytes(_ history: BundleHistory) -> Int { history == .head ? headBytes : fullBytes }
    public func versions(_ history: BundleHistory) -> Int { history == .head ? records : versions }
}

extension Repository {
    /// Estimates the bundle size of the live records `recordIDs` from stored lengths: original
    /// import sizes (shared imports once), current DNA length and feature text, and version
    /// counts. No original import or historical version is read, so a full-history estimate
    /// scales each record's current version by its version count. Nothing is written.
    public func estimateBundleSize(recordIDs: [String]) throws -> BundleSizeEstimate {
        let ids = try AnnotationCoding.encode(Set(recordIDs).sorted())
        return try db.readSnapshot {
            // length() of a BLOB column reads only its stored size, never the bytes.
            let rows = try db.query("""
                SELECT r.import_id, length(i.original_bytes) + length(i.filename) AS import_bytes, r.length,
                       (SELECT count(*) FROM record_versions v WHERE v.record_id = r.id) AS versions,
                       (SELECT count(*) FROM version_features f WHERE f.version_id = h.current_version_id) AS features,
                       (SELECT coalesce(sum(length(f.feature_json) + length(f.label) + length(f.search_names)), 0)
                          FROM version_features f WHERE f.version_id = h.current_version_id) AS feature_bytes
                FROM records r JOIN record_heads h ON h.record_id = r.id JOIN imports i ON i.id = r.import_id
                WHERE r.id IN (SELECT value FROM json_each(?)) AND r.deleted_at IS NULL
                """, [.text(ids)])
            var imports = Set<String>(), shared = 0, head = 0, full = 0, versions = 0
            for row in rows {
                if imports.insert(row.string("import_id")).inserted { shared += row.int("import_bytes") + Self.bundleImportOverhead }
                let version = row.int("length") + row.int("feature_bytes") + row.int("features") * Self.bundleFeatureOverhead + Self.bundleVersionOverhead
                let count = max(1, row.int("versions"))
                head += version
                full += version * count + (count - 1) * Self.bundleOperationOverhead
                versions += count
            }
            // SQLite pages are rarely full; every table and index starts with its own page.
            func file(_ payload: Int) -> Int { Self.bundleEmptyBytes + (shared + payload) * 23 / 20 }
            return BundleSizeEstimate(records: rows.count, versions: versions, headBytes: file(head), fullBytes: file(full))
        }
    }

    /// The schema page plus one page per table and index (4 KiB pages).
    static let bundleEmptyBytes = 20 * 4096
    /// Identities, checksums, timestamps and index entries per row.
    static let bundleVersionOverhead = 700, bundleFeatureOverhead = 320, bundleImportOverhead = 240, bundleOperationOverhead = 400
}
