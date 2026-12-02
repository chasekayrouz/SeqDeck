import Foundation

/// Preferences only: no duplicate sequence payloads, provenance, or repository data.
public struct WorkspaceState: Codable, Sendable, Equatable {
    public var version = 1
    public var location: String
    public var tabIDs: [String]
    public var activeID: String?
    public var inspectorVisible: Bool

    public init(location: String = "all", tabIDs: [String] = [], activeID: String? = nil, inspectorVisible: Bool = true) {
        self.location = location
        self.tabIDs = tabIDs
        self.activeID = activeID
        self.inspectorVisible = inspectorVisible
    }

    public static func load(from url: URL) -> WorkspaceState {
        guard url.isFileURL, let data = try? Data(contentsOf: url), let state = try? JSONDecoder().decode(Self.self, from: data), state.version == 1 else {
            return WorkspaceState()
        }
        return state
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

public struct RecoveredWorkspace: Sendable {
    public let state: WorkspaceState
    public let tabs: [DNARecord]
}

extension Repository {
    public func recoverWorkspace(_ saved: WorkspaceState) throws -> RecoveredWorkspace {
        let folderIDs = Set(try folders().map(\.id))
        let location = ["all", "root", "trash", "favorites", "scratchpad"].contains(saved.location) || folderIDs.contains(saved.location) ? saved.location : "all"
        var seen = Set<String>()
        var tabs: [DNARecord] = []
        for id in saved.tabIDs where seen.insert(id).inserted {
            // Missing IDs are stale UI state. A checksum/SQL failure is different:
            // surface it, never silently treat damaged data as a missing record.
            guard try !db.query("SELECT id FROM records WHERE id = ?", [.text(id)]).isEmpty else { continue }
            tabs.append(try record(id: id))
        }
        let active = tabs.contains { $0.id == saved.activeID } ? saved.activeID : tabs.last?.id
        return RecoveredWorkspace(state: WorkspaceState(location: location, tabIDs: tabs.map(\.id), activeID: active,
                                                         inspectorVisible: saved.inspectorVisible), tabs: tabs)
    }
}
