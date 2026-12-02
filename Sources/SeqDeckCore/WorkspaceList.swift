import Foundation

/// Ordered main-window preferences for a single library. Version 1 stored one window.
public struct WorkspaceList: Codable, Sendable, Equatable {
    public let version: Int
    public let windows: [WorkspaceState]

    public init(windows: [WorkspaceState] = [WorkspaceState()]) {
        version = 2
        self.windows = windows.isEmpty ? [WorkspaceState()] : windows
    }

    public static func load(from url: URL) -> WorkspaceList {
        guard url.isFileURL, let data = try? Data(contentsOf: url) else { return WorkspaceList() }
        let decoder = JSONDecoder()
        if let state = try? decoder.decode(Self.self, from: data), state.version == 2,
           !state.windows.isEmpty, state.windows.allSatisfy({ $0.version == 1 }) { return state }
        if let legacy = try? decoder.decode(WorkspaceState.self, from: data), legacy.version == 1 {
            return WorkspaceList(windows: [legacy])
        }
        return WorkspaceList()
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
