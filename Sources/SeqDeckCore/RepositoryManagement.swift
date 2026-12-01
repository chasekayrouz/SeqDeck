import Foundation

extension Repository {
    static func validName(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw SeqDeckError.message("Enter a nonempty name without control characters.")
        }
        return name
    }

    private func requireRecord(_ id: String) throws {
        guard try !db.query("SELECT id FROM records WHERE id = ?", [.text(id)]).isEmpty else {
            throw SeqDeckError.message("A selected sequence no longer exists. No records were changed.")
        }
    }

    func requireFolder(_ id: String?) throws {
        if let id, try db.query("SELECT id FROM folders WHERE id = ?", [.text(id)]).isEmpty {
            throw SeqDeckError.message("The selected folder no longer exists.")
        }
    }

    /// Expected version is supplied by editing sessions. Omission is an immediate
    /// command against the head read inside this transaction, not a saved form.
    public func renameRecord(id: String, name: String, expectedCurrentVersionID: String? = nil) throws {
        let name = try Self.validName(name)
        let versionID: String? = try db.transaction {
            try checkExternalAnnotationWrites()
            let head = try VersionStorage.current(db, recordID: id)
            let current = try checkedCurrentVersion(recordID: id, expectedID: expectedCurrentVersionID ?? head.id, allowTrashed: true)
            guard current.content.name != name else { return nil }
            let version = try commitVersion(current: current, content: current.content.replacing(name: name), kind: .rename)
            return version.id
        }
        // Update session state only after COMMIT succeeds.
        if let versionID { advanceAnnotationHead(recordID: id, versionID: versionID) }
    }

    public func renameFolder(id: String, name: String) throws {
        let name = try Self.validName(name)
        try db.transaction {
            try requireFolder(id)
            try db.execute("UPDATE folders SET name = ? WHERE id = ?", [.text(name), .text(id)])
        }
    }

    /// Moving a Scratchpad record into a folder or to the root promotes it: its membership
    /// ends in the same transaction.
    public func moveRecords(ids: [String], toFolderID: String?) throws {
        try db.transaction {
            try requireFolder(toFolderID)
            for id in ids {
                try requireRecord(id)
                try db.execute("DELETE FROM scratch_records WHERE record_id = ?", [.text(id)])
                try db.execute("UPDATE records SET folder_id = ? WHERE id = ?", [toFolderID.map(SQLValue.text) ?? .null, .text(id)])
            }
        }
    }

    /// Duplicate sibling labels are supported, as in v1; identity is always UUID.
    public func moveFolder(id: String, toParentID: String?) throws {
        try db.transaction {
            try requireFolder(id)
            try requireFolder(toParentID)
            let folders = try folders()
            let byID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
            var ancestor = toParentID
            var visited = Set<String>()
            while let current = ancestor {
                guard current != id, visited.insert(current).inserted else {
                    throw SeqDeckError.message("A folder cannot be moved into itself or one of its descendants.")
                }
                ancestor = byID[current]?.parentID
            }
            try db.execute("UPDATE folders SET parent_id = ? WHERE id = ?", [toParentID.map(SQLValue.text) ?? .null, .text(id)])
        }
    }

    /// Creates a folder and moves records into it in one transaction ("New Folder with
    /// Selection"). Any missing parent or record leaves the library unchanged.
    @discardableResult public func createFolder(name: String, parentID: String?, moving ids: [String]) throws -> String {
        let name = try Self.validName(name)
        let id = UUID().uuidString
        try db.transaction {
            try requireFolder(parentID)
            try db.execute("INSERT INTO folders(id, parent_id, name, created_at) VALUES (?, ?, ?, ?)", [.text(id), parentID.map(SQLValue.text) ?? .null, .text(name), .text(Self.now())])
            for record in ids {
                try requireRecord(record)
                try db.execute("DELETE FROM scratch_records WHERE record_id = ?", [.text(record)])
                try db.execute("UPDATE records SET folder_id = ? WHERE id = ?", [.text(id), .text(record)])
            }
        }
        return id
    }

    /// Live (non-Trash) record counts per folder, at the root and in the Scratchpad, plus the Trash count.
    public func folderCounts() throws -> FolderCounts {
        var folders = [String: Int](), root = 0, trash = 0, scratch = 0
        for row in try db.query("""
            SELECT folder_id, deleted_at IS NOT NULL AS trashed, EXISTS(SELECT 1 FROM scratch_records s WHERE s.record_id = records.id) AS scratch,
                   count(*) AS n FROM records GROUP BY folder_id, trashed, scratch
            """) {
            let count = row.int("n")
            if row.int("trashed") != 0 { trash += count }
            else if row.int("scratch") != 0 { scratch += count }
            else if let folder = row.optionalString("folder_id") { folders[folder] = count }
            else { root = count }
        }
        return FolderCounts(folders: folders, root: root, trash: trash, scratch: scratch)
    }

    public func deleteEmptyFolder(id: String) throws {
        try db.transaction {
            try requireFolder(id)
            guard try db.query("SELECT id FROM records WHERE folder_id = ? LIMIT 1", [.text(id)]).isEmpty,
                  try db.query("SELECT id FROM folders WHERE parent_id = ? LIMIT 1", [.text(id)]).isEmpty else {
                throw SeqDeckError.message("This folder contains sequences (including Trash) or subfolders. Move them elsewhere before deleting the folder.")
            }
            try db.execute("DELETE FROM folders WHERE id = ?", [.text(id)])
        }
    }
}

public struct FolderCounts: Equatable, Sendable {
    public let folders: [String: Int]
    public let root: Int
    public let trash: Int
    /// Live Scratchpad records, which `total` (All Sequences) leaves out.
    public let scratch: Int
    public init(folders: [String: Int] = [:], root: Int = 0, trash: Int = 0, scratch: Int = 0) {
        self.folders = folders; self.root = root; self.trash = trash; self.scratch = scratch
    }
    public var total: Int { root + folders.values.reduce(0, +) }
}
