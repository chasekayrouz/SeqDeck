import Foundation
import SeqDeckCore

/// The library a launch opens and the defaults that go with it. Resolving one opens no file and
/// creates no file or defaults suite, so a
/// refused launch can exit untouched.
struct LibraryLocation: Equatable, Sendable {
    /// Where library-wide and appearance preferences live.
    enum Preferences: Equatable, Sendable {
        /// The app's own standard defaults. Only the daily app uses them.
        case standard
        /// Private suites derived from `key`: a library path, or "development".
        case isolated(key: String)

        /// Nil means `UserDefaults.standard`.
        var librarySuite: String? { suite("library") }
        var appearanceSuite: String? { suite("appearance") }

        private func suite(_ kind: String) -> String? {
            guard case .isolated(let key) = self else { return nil }
            return "com.chasekayrouz.seqdeck.\(kind).test." + Data(key.utf8).base64EncodedString()
        }
    }

    static let dailyBundleIdentifier = "com.chasekayrouz.seqdeck"
    static let developmentSuffix = ".development"
    static let pathVariable = "SEQDECK_DATABASE_PATH"

    let databaseURL: URL
    let preferences: Preferences
    /// True only when a valid `--smoke-test <dir>` chose this library. Harness behaviour, such
    /// as quitting without prompts or a quit backup, follows this and never the raw arguments.
    private(set) var isSmokeTest = false

    static func markerURL(for database: URL) -> URL {
        database.deletingPathExtension().appendingPathExtension("initialized")
    }

    /// Some operations standardize the database path, while SQLite follows links before "..".
    /// Compare existing files by identity, including a marker linked back to the database.
    static func markerRefusal(for database: URL) -> LibraryRefusal? {
        let marker = markerURL(for: database)
        let collision = LibraryRefusal(reason: "The library and its initialization marker point to the same file. Choose another database filename.")
        for path in Set([marker.path, marker.standardizedFileURL.path]) {
            if let id = FileIdentity(path) {
                if [database, database.standardizedFileURL].contains(where: { FileIdentity($0.path) == id }) { return collision }
            } else if FileIdentity.exists(path) {
                // Even a dangling marker could point to the database we are about to create.
                return .unresolvable(path)
            }
        }
        if database.lastPathComponent == marker.lastPathComponent { return collision }
        guard UserLibrary.folded(database.lastPathComponent) == UserLibrary.folded(marker.lastPathComponent) else { return nil }
        // For a new library the files have no inode yet. Ask the containing volume.
        guard let parent = try? DiskPath.resolve(database.deletingLastPathComponent().path).get() else { return collision }
        return pathconf(parent.existing, _PC_CASE_SENSITIVE) == 1 ? nil : collision
    }

    /// A library named by path, with suites keyed by that path.
    static func path(_ path: String) -> LibraryLocation {
        LibraryLocation(databaseURL: URL(fileURLWithPath: path, isDirectory: false), preferences: .isolated(key: path))
    }

    /// A harness library in `directory`, named by `--smoke-test <directory>`.
    static func smokeTest(_ directory: String) -> LibraryLocation {
        var location = path(directory + "/repository.sqlite")
        location.isSmokeTest = true
        return location
    }

    /// A library named explicitly by the caller, as in tests.
    static func explicit(_ url: URL) -> LibraryLocation {
        LibraryLocation(databaseURL: url, preferences: .isolated(key: url.path))
    }

    /// An explicit override, then `--smoke-test <dir>`, then a nonempty `SEQDECK_DATABASE_PATH`
    /// win over the bundle identifier. Without one, only the exact daily identifier opens the
    /// daily library and only a `.development` suffix opens the development library; every
    /// other identifier, including none, is refused rather than given a user library to migrate.
    /// A `--smoke-test` without a directory after it (missing, empty or another flag) is refused
    /// for every identifier, so a harness launch can never fall through to a user library.
    /// Whichever path is chosen, every user library it reaches (`UserLibrary.reached`) under the
    /// launch's Application Support folder or `accountApplicationSupport`, the account's real
    /// one that `CFFIXED_USER_HOME` does not move, must be the identifier's own, and a
    /// `--smoke-test` may reach none. A redirected launch without the account's folder is refused.
    static func resolve(bundleIdentifier: String?, environment: [String: String], arguments: [String],
                        override: URL?, applicationSupport: URL,
                        accountApplicationSupport: URL? = nil) -> Result<LibraryLocation, LibraryRefusal> {
        func guarded(_ location: LibraryLocation) -> Result<LibraryLocation, LibraryRefusal> {
            if accountApplicationSupport == nil && environment["CFFIXED_USER_HOME"] != nil {
                return .failure(LibraryRefusal(reason: "CFFIXED_USER_HOME moves this launch’s home folder, and SeqDeck can’t find the account’s own Application Support folder to keep its libraries apart."))
            }
            if let refusal = markerRefusal(for: location.databaseURL) { return .failure(refusal) }
            let roots = [applicationSupport] + (accountApplicationSupport.map { [$0] } ?? [])
            return UserLibrary.reached(by: location.databaseURL, roots: roots).flatMap { reached in
                // Every library the path reaches must be the identifier's own; a harness owns none.
                guard let library = UserLibrary.allCases.first(where: {
                    reached.contains($0) && (location.isSmokeTest || !$0.belongs(to: bundleIdentifier))
                }) else { return .success(location) }
                return .failure(LibraryRefusal(reason: "\(location.databaseURL.path) is inside the \(library.name), which only the \(library.owner) opens"
                                               + (location.isSmokeTest ? ", and never as a --smoke-test library." : ".")))
            }
        }
        if let override { return guarded(.explicit(override)) }
        if let index = arguments.firstIndex(of: "--smoke-test") {
            let next = arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
            guard let directory = next, !directory.isEmpty, !directory.hasPrefix("-") else {
                let found = next.map { $0.isEmpty ? "an empty argument" : "“\($0)”" } ?? "nothing"
                return .failure(LibraryRefusal(reason: "--smoke-test needs a test library folder right after it, but it is followed by \(found)."))
            }
            return guarded(.smokeTest(directory))
        }
        if let variable = environment[pathVariable], !variable.isEmpty { return guarded(.path(variable)) }
        guard let bundleIdentifier else {
            return .failure(LibraryRefusal(reason: "This copy of SeqDeck has no bundle identifier."))
        }
        if bundleIdentifier == dailyBundleIdentifier {
            return guarded(LibraryLocation(databaseURL: applicationSupport.appending(path: "SeqDeck/repository.sqlite", directoryHint: .notDirectory),
                                           preferences: .standard))
        }
        if bundleIdentifier.hasSuffix(developmentSuffix) {
            return guarded(LibraryLocation(databaseURL: applicationSupport.appending(path: "SeqDeck Development/repository.sqlite", directoryHint: .notDirectory),
                                           preferences: .isolated(key: "development")))
        }
        return .failure(LibraryRefusal(reason: "This copy of SeqDeck has the bundle identifier “\(bundleIdentifier)”, which is neither the daily nor the development app."))
    }
}

/// A user's own library folder in Application Support, which only its bundle identifier opens.
enum UserLibrary: CaseIterable {
    case daily, development

    var folder: String { self == .daily ? "SeqDeck" : "SeqDeck Development" }
    var name: String { self == .daily ? "daily library" : "development library" }
    var owner: String {
        self == .daily ? "daily app (\(LibraryLocation.dailyBundleIdentifier))"
            : "development app (an identifier ending in \(LibraryLocation.developmentSuffix))"
    }

    func belongs(to identifier: String?) -> Bool {
        switch self {
        case .daily: identifier == LibraryLocation.dailyBundleIdentifier
        case .development: identifier?.hasSuffix(LibraryLocation.developmentSuffix) == true
        }
    }

    /// A name as APFS compares it: canonical decomposition and full case folding, so `ſeqDeck`
    /// and `SEQDECK` are `SeqDeck`.
    static func folded(_ name: String) -> String {
        name.decomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    /// Every user library that a database at `url`, its SQLite sidecars or its Backups folder
    /// would reach under any of `roots`. A library folder that exists is recognised by its file
    /// identity (device and inode), however a path spells it: case, Unicode form, `..`, symbolic
    /// links or the firmlinked `/System/Volumes/Data` path. One that doesn't exist yet is
    /// recognised by its `folded` name under its root's identity. Links are followed by
    /// `realpath`, never folded away lexically, and the path is also checked as `URL.standardized`
    /// spells it, because some file operations fold `..` that way. A link that doesn't resolve,
    /// or `.` or `..` below a missing folder, is refused: where it leads can't be known before
    /// SQLite creates something there. Only `stat`, `lstat` and `realpath` run; nothing is opened.
    static func reached(by url: URL, roots: [URL]) -> Result<Set<UserLibrary>, LibraryRefusal> {
        // Each library's folder, by identity if it exists and by name below its root's nearest existing ancestor.
        var folders: [(library: UserLibrary, anchor: FileIdentity, names: [String])] = []
        // Its database and sidecars, which a hard link elsewhere would reach without the folder.
        var files: [(library: UserLibrary, identity: FileIdentity)] = []
        for root in roots {
            switch DiskPath.resolve(root.path) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let resolved):
                guard let anchor = FileIdentity(resolved.existing) else { return .failure(.unresolvable(resolved.existing)) }
                for library in allCases {
                    let folder = root.path + "/" + library.folder
                    folders.append((library, anchor, (resolved.missing + [library.folder]).map(folded)))
                    guard let identity = FileIdentity(folder) else { continue }
                    folders.append((library, identity, []))
                    files += databaseFiles("repository.sqlite").compactMap { name in FileIdentity(folder + "/" + name).map { (library, $0) } }
                }
            }
        }
        /// The libraries holding `existing` (a `realpath`) or an ancestor, with `missing` below it.
        func holding(_ existing: String, missing: [String]) -> Set<UserLibrary> {
            var found = Set<UserLibrary>(), current = existing, below = missing.map(folded)
            while true {
                if let identity = FileIdentity(current) {
                    for folder in folders where folder.anchor == identity && below.starts(with: folder.names) { found.insert(folder.library) }
                }
                if current == "/" { return found }
                below.insert(folded((current as NSString).lastPathComponent), at: 0)
                current = (current as NSString).deletingLastPathComponent
            }
        }
        let path = url.path.hasPrefix("/") ? url.path : FileManager.default.currentDirectoryPath + "/" + url.path
        var reached = Set<UserLibrary>()
        for spelling in Set([path, URL(fileURLWithPath: path).standardized.path]) {
            let components = spelling.split(separator: "/").map(String.init)
            guard let name = components.last, name != ".", name != ".." else {
                return .failure(LibraryRefusal(reason: "\(url.path) does not name a library file."))
            }
            // The folder that will hold the database, its sidecars, workspace, marker and Backups.
            let directory = "/" + components.dropLast().joined(separator: "/")
            switch DiskPath.resolve(directory) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let resolved): reached.formUnion(holding(resolved.existing, missing: resolved.missing))
            }
            // Where the database, its sidecars and Backups lead if they already exist, possibly as links.
            for entry in databaseFiles(name) + ["Backups"] {
                let entryPath = directory + "/" + entry
                guard FileIdentity.exists(entryPath) else { continue }
                guard let target = realpath(entryPath, nil) else { return .failure(.unresolvable(entryPath)) }
                let resolved = String(cString: target)
                free(target)
                if entry == name {
                    // A linked database also holds a process lock beside its resolved destination.
                    let lock = LibraryLock.url(for: URL(fileURLWithPath: resolved)).path
                    if FileIdentity.exists(lock) {
                        guard let path = realpath(lock, nil) else { return .failure(.unresolvable(lock)) }
                        defer { free(path) }
                        reached.formUnion(holding(String(cString: path), missing: []))
                        if let id = FileIdentity(lock) { reached.formUnion(files.filter { $0.identity == id }.map(\.library)) }
                    }
                }
                reached.formUnion(holding(resolved, missing: []))
                if let identity = FileIdentity(resolved) { reached.formUnion(files.filter { $0.identity == identity }.map(\.library)) }
            }
        }
        return .success(reached)
    }

    /// A database and the files SQLite and the process lock open beside it by name.
    private static func databaseFiles(_ name: String) -> [String] {
        ["", "-wal", "-shm", "-journal"].map { name + $0 } + [LibraryLock.url(for: URL(fileURLWithPath: name)).lastPathComponent]
    }
}

/// A file's identity on its volume, the same however a path spells it.
private struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    /// `stat`, which follows symbolic links; nil when nothing is there.
    init?(_ path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
    }

    /// Whether anything, even a link that leads nowhere, is at `path` (`lstat`).
    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }
}

/// An absolute path as the file system resolves it, without folding `..` lexically: the
/// `realpath` of its longest existing prefix, then the components that don't exist yet.
private struct DiskPath {
    let existing: String
    let missing: [String]

    static func resolve(_ path: String) -> Result<DiskPath, LibraryRefusal> {
        let components = path.split(separator: "/").map(String.init)
        var existing = "/", prefix = "", index = 0
        while index < components.count {
            let next = prefix + "/" + components[index]
            guard let resolved = realpath(next, nil) else {
                // Something there that doesn't resolve: a dangling or looping link, or an unreadable folder.
                if FileIdentity.exists(next) { return .failure(.unresolvable(next)) }
                break
            }
            existing = String(cString: resolved)
            free(resolved)
            prefix = next
            index += 1
        }
        let missing = Array(components[index...])
        guard !missing.contains(where: { $0 == "." || $0 == ".." }) else {
            return .failure(LibraryRefusal(reason: "\(path) uses “.” or “..” below a folder that doesn’t exist, so SeqDeck can’t tell where the library would be."))
        }
        return .success(DiskPath(existing: existing, missing: missing))
    }
}

/// Why a launch has no library. The app shows it and exits before opening anything.
struct LibraryRefusal: Error, Equatable, Sendable {
    let reason: String

    static func unresolvable(_ path: String) -> LibraryRefusal {
        LibraryRefusal(reason: "\(path) is a symbolic link that leads nowhere or something SeqDeck can’t read, so SeqDeck can’t tell where the library would be.")
    }

    static let guidance = """
        Only the daily app (\(LibraryLocation.dailyBundleIdentifier)) opens the daily library, and only a development \
        build (an identifier ending in \(LibraryLocation.developmentSuffix)) opens the development library. To run any \
        other copy, give it its own library with \(LibraryLocation.pathVariable), for example:
        open -n -a SeqDeck.app --env \(LibraryLocation.pathVariable)="$HOME/SeqDeckTest/repository.sqlite"
        """
}
