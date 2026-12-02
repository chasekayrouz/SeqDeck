import Foundation

public enum LibraryUpgrade: Equatable, Sendable {
    case refuse
    case approved(from: Int)
}

public enum LibraryOpenError: LocalizedError, Equatable {
    case inUse, upgradeRequired(from: Int, to: Int), libraryChanged
    case inUseAfterUpgrade(from: Int, to: Int)
    case recoveryInUse(staging: URL, backupInstalled: Bool)

    public var errorDescription: String? {
        switch self {
        case .inUse: "Another program is using this library."
        case let .upgradeRequired(from, to): "This library needs an upgrade from format \(from) to format \(to)."
        case .libraryChanged: "SeqDeck couldn’t confirm that the same library and format are still at this location. Choose Try Again to check the library."
        case let .inUseAfterUpgrade(from, to):
            "SeqDeck saved a backup and upgraded this library from format \(from) to format \(to). Another program has the library open. Quit that program and choose Try Again."
        case .recoveryInUse(let staging, true):
            "The backup is installed. SeqDeck kept its recovery files in \(staging.path). Quit the program using the library files and choose Try Again to open the restored library."
        case .recoveryInUse(let staging, false):
            "Recovery ended before the backup was installed. SeqDeck kept its recovery files in \(staging.path). Quit the program using the library files and choose Try Again to check the library."
        }
    }
}

extension Repository {
    /// Check the on-disk evidence before opening SQLite. Creating an empty database
    /// over an orphaned WAL could discard committed rows.
    static func existingLibrary(_ url: URL) throws -> Bool {
        let existed = FileManager.default.fileExists(atPath: url.path)
        if !existed, let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
            throw SeqDeckError.message("The repository file at \(url.path) is a symbolic link to \(destination), which is missing or can't be reached. No library was opened or created; check where the link leads and its permissions.")
        }
        let target = url.resolvingSymlinksInPath()
        if !existed || Self.fileSize(target) == 0,
           let sidecar = ["-wal", "-shm", "-journal"].first(where: { suffix in
               [url, target].contains { FileManager.default.fileExists(atPath: $0.path + suffix) } }) {
            throw SeqDeckError.message("The repository file is missing or empty at \(url.path), but its \(sidecar) file remains. No library was created and nothing was changed; restore the repository file or choose a SeqDeck backup.")
        }
        return existed
    }

    /// No probe survives into the gate. The gate closes before the normal WAL session opens.
    static func checkExisting(_ url: URL, upgrade: LibraryUpgrade, backupDirectory: URL, lock: LibraryLock.Held? = nil) throws -> CheckedLibrary {
        let target = url.resolvingSymlinksInPath()
        func inspectFormat(_ db: SQLite) throws -> Int {
            let applicationID = try db.query("PRAGMA application_id")[0].int("application_id")
            let manifest = try db.query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'bundle_info'")
            guard applicationID != ShareBundle.applicationID, manifest.isEmpty else { throw ShareBundle.notARepository }
            let version = try db.query("PRAGMA user_version")[0].int("user_version")
            if version == 0, try db.hasWALHeader() {
                throw SeqDeckError.message("The repository file at \(url.path) is a write-ahead-log library whose -wal file, which held its content, is missing. The database file was not changed; restore the -wal file beside it or choose a SeqDeck backup.")
            }
            guard applicationID == (version >= 4 ? RepositorySchema.applicationID : 0) else {
                throw SeqDeckError.message("This file is not a SeqDeck repository (application ID \(applicationID)). It was not changed.")
            }
            if version <= 0 {
                guard version == 0, try db.query("SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'").isEmpty else {
                    throw SeqDeckError.message("Unrecognized unversioned database. SeqDeck has not modified its contents.")
                }
            }
            return version
        }

        if let version = try SQLite.standaloneProbe(at: url, read: inspectFormat) {
            try requireApproval(upgrade, for: version)
        } else if !FileManager.default.fileExists(atPath: target.path + "-wal"),
                  FileManager.default.fileExists(atPath: target.path + "-journal") {
            // A hot rollback journal cannot be replayed just to ask for approval.
            _ = try inspectFormat(SQLite(path: url.path, mode: .readOnly))
        }
        // A normal shared WAL probe can create/rebuild -shm. Use the exclusive
        // connection's private WAL index so even a crash-left WAL can be declined intact.
        let gate = try SQLite.exclusiveGate(at: url)
        defer { gate.close() }
        let version = try inspectFormat(gate)
        try requireApproval(upgrade, for: version)
        let identity = try gate.fileIdentity()
        try lock?.require(for: url, opened: identity)
        try Migrations.apply(gate, current: version, target: schemaVersion, upgrade: upgrade,
                             backupDirectory: backupDirectory, steps: RepositorySchema.migrations)
        return CheckedLibrary(identity: identity, originalFormat: version)
    }

    private static func requireApproval(_ approval: LibraryUpgrade, for version: Int) throws {
        guard version <= schemaVersion else {
            throw SeqDeckError.message("This repository was created by a newer SeqDeck. Update SeqDeck to open it; no data was reset.")
        }
        if version > 0 && version < schemaVersion {
            guard approval == .approved(from: version) else { throw LibraryOpenError.upgradeRequired(from: version, to: schemaVersion) }
        } else if approval != .refuse { throw LibraryOpenError.libraryChanged }
    }

    struct CheckedLibrary {
        let identity: SQLite.FileIdentity
        let originalFormat: Int

        func openSession(at url: URL) throws -> SQLite {
            do {
                let connection = try SQLite(path: url.path, mode: .session, expectedIdentity: identity)
                try connection.readSnapshot {
                    guard try connection.query("PRAGMA user_version")[0].int("user_version") == Repository.schemaVersion else {
                        throw LibraryOpenError.libraryChanged
                    }
                    // Validate the pages on the actual session connection, including after an upgrade.
                    try RepositorySnapshots.validate(connection)
                }
                try connection.startWALSession()
                return connection
            } catch LibraryOpenError.inUse where originalFormat > 0 && originalFormat < Repository.schemaVersion {
                throw LibraryOpenError.inUseAfterUpgrade(from: originalFormat, to: Repository.schemaVersion)
            }
        }
    }
}
