import Foundation

/// The folder and live-record selection shown in a folder export review.
public struct BundleSubtree: Equatable, Sendable {
    public struct Record: Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let folderID: String
    }

    public let root: Folder
    /// Includes the root, with every parent before its children.
    public let folders: [Folder]
    public let records: [Record]
}

struct BundleFolderGraph: Sendable {
    static let maximumFolders = 100_000
    static let maximumDepth = 128
    static let maximumLabelBytes = 4096
    static let maximumTotalLabelBytes = 16 << 20
    static let invalid = SeqDeckError.message("This bundle's folder structure is invalid or exceeds SeqDeck's limits.")

    let subtreeRootID: String?
    let ordered: [Folder]
    private let byID: [String: Folder]
    private let ambiguous: Set<String>

    /// Validates and orders the forest without recursion. A subtree has exactly one root.
    init(_ folders: [Folder], subtreeRootID: String?) throws {
        guard folders.count <= Self.maximumFolders else { throw Self.invalid }
        var byID = [String: Folder](), uuids = Set<UUID>(), labelBytes = 0
        for folder in folders {
            let bytes = folder.name.utf8.count
            labelBytes += bytes
            guard let uuid = UUID(uuidString: folder.id), uuids.insert(uuid).inserted,
                  bytes <= Self.maximumLabelBytes, labelBytes <= Self.maximumTotalLabelBytes,
                  try Repository.validName(folder.name) == folder.name else { throw Self.invalid }
            byID[folder.id] = folder
        }
        let children = Dictionary(grouping: folders, by: \.parentID)
        let roots = children[nil] ?? []
        if let subtreeRootID, roots.map(\.id) != [subtreeRootID] { throw Self.invalid }
        var queue = roots.map { (folder: $0, depth: 1) }
        var index = 0
        while index < queue.count {
            let (folder, depth) = queue[index]
            guard depth <= Self.maximumDepth else { throw Self.invalid }
            queue.append(contentsOf: (children[folder.id] ?? []).map { ($0, depth + 1) })
            index += 1
        }
        // A component absent from the queue has a cycle or a missing parent.
        guard queue.count == folders.count else { throw Self.invalid }
        self.subtreeRootID = subtreeRootID
        self.ordered = queue.map(\.folder)
        self.byID = byID
        self.ambiguous = Set(children.values.flatMap { siblings in
            Dictionary(grouping: siblings, by: { $0.name.lowercased() }).values
                .filter { $0.count > 1 }.flatMap { $0.map(\.id) }
        })
    }

    func contains(_ id: String) -> Bool { byID[id] != nil }

    func path(to id: String) -> [String] {
        var labels = [String]()
        var next = byID[id]
        while let folder = next {
            labels.append(folder.name)
            next = folder.parentID.flatMap { byID[$0] }
        }
        return labels.reversed()
    }

    func displayPath(to id: String) -> String {
        var labels = [String]()
        var next = byID[id]
        while let folder = next, labels.count < 4 {
            let label = String(folder.name.prefix(70))
            labels.append(ambiguous.contains(folder.id) ? "\(label) [\(folder.id.prefix(8))]" : label)
            next = folder.parentID.flatMap { byID[$0] }
        }
        if next != nil { labels.append("…") }
        return labels.reversed().joined(separator: " / ")
    }

    /// Retain only checked records' folders and their ancestors for a partial import.
    func ancestors(of locations: [String]) -> [Folder] {
        var needed = Set(locations)
        for folder in ordered.reversed() where needed.contains(folder.id) {
            if let parent = folder.parentID { needed.insert(parent) }
        }
        return ordered.filter { needed.contains($0.id) }
    }
}

extension Repository {
    public func previewBundleSubtree(folderID: String) throws -> BundleSubtree {
        try db.readSnapshot { try bundleSubtree(folderID: folderID) }
    }

    /// Reads only folder and catalog rows. The selected folder becomes the root of the bundle.
    func bundleSubtree(folderID: String) throws -> BundleSubtree {
        guard let row = try db.query("SELECT name FROM folders WHERE id = ?", [.text(folderID)]).first else {
            throw SeqDeckError.message("The selected folder no longer exists.")
        }
        let root = Folder(id: folderID, parentID: nil, name: row.string("name"))
        var folders = [root], seen: Set<String> = [folderID]
        var index = 0, depth = 1, endOfLevel = 1, labelBytes = root.name.utf8.count
        while index < folders.count {
            if index == endOfLevel {
                endOfLevel = folders.count
                depth += 1
            }
            guard depth <= BundleFolderGraph.maximumDepth else { throw BundleFolderGraph.invalid }
            let parent = folders[index].id
            let remaining = BundleFolderGraph.maximumFolders - folders.count
            for child in try db.query("SELECT id, name FROM folders WHERE parent_id = ? ORDER BY name COLLATE NOCASE, id LIMIT ?",
                                      [.text(parent), .integer(remaining + 1)]) {
                let id = child.string("id"), name = child.string("name")
                labelBytes += name.utf8.count
                guard seen.insert(id).inserted, folders.count < BundleFolderGraph.maximumFolders,
                      labelBytes <= BundleFolderGraph.maximumTotalLabelBytes else { throw BundleFolderGraph.invalid }
                folders.append(Folder(id: id, parentID: parent, name: name))
            }
            index += 1
        }
        _ = try BundleFolderGraph(folders, subtreeRootID: folderID)
        let folderIDs = try AnnotationCoding.encode(folders.map(\.id))
        let records = try db.query("""
            SELECT id, name, folder_id FROM records
            WHERE folder_id IN (SELECT value FROM json_each(?)) AND deleted_at IS NULL
            ORDER BY name COLLATE NOCASE, id LIMIT ?
            """, [.text(folderIDs), .integer(ShareBundle.maximumRecords + 1)]).map {
            BundleSubtree.Record(id: $0.string("id"), name: $0.string("name"), folderID: $0.string("folder_id"))
        }
        guard records.count <= ShareBundle.maximumRecords else { throw ShareBundle.sizeLimit }
        return BundleSubtree(root: root, folders: folders, records: records)
    }

    /// Collects only the paths to the selected records, stopping early on previously read paths.
    func bundleFolderGraph(locations: [String]) throws -> BundleFolderGraph {
        var folders = [String: Folder](), labelBytes = 0
        for location in Set(locations) {
            var next: String? = location
            var depth = 0
            while let id = next, folders[id] == nil {
                depth += 1
                guard depth <= BundleFolderGraph.maximumDepth, folders.count < BundleFolderGraph.maximumFolders,
                      let row = try db.query("SELECT parent_id, name FROM folders WHERE id = ?", [.text(id)]).first else {
                    throw BundleFolderGraph.invalid
                }
                let name = row.string("name")
                labelBytes += name.utf8.count
                guard labelBytes <= BundleFolderGraph.maximumTotalLabelBytes else { throw BundleFolderGraph.invalid }
                next = row.optionalString("parent_id")
                folders[id] = Folder(id: id, parentID: next, name: name)
            }
        }
        return try BundleFolderGraph(folders.values.sorted { $0.id < $1.id }, subtreeRootID: nil)
    }

    /// Caller holds the import transaction. Only new folders are created.
    func recreateBundleFolders(_ folders: [Folder], under destination: String?) throws -> [String: String] {
        var copied = [String: String]()
        for folder in folders {
            let parent = folder.parentID.flatMap { copied[$0] }
            guard folder.parentID == nil || parent != nil else { throw BundleFolderGraph.invalid }
            copied[folder.id] = try createFolder(name: folder.name, parentID: parent ?? destination)
        }
        return copied
    }
}
