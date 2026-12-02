import Foundation
import Testing
@testable import SeqDeckCore
@testable import SeqDeckApp

/// Release re-check of the user-library guard and the daily library's upgrade path, on temporary
/// fixtures only. The real Application Support folders are never named or examined: every root
/// is injected.
@Suite struct LibraryGuardRecheckTests {
    static let daily = "com.chasekayrouz.seqdeck"
    static let development = "com.chasekayrouz.seqdeck.development"
    static let identifiers: [String?] = [daily, development, nil, "com.chasekayrouz.seqdeck.acceptance.0123abcd", "org.example.other"]
    /// The package root, which is under the `/Users` firmlink like the real home folder.
    static let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path

    static func physical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func makeRoot(under base: String) throws -> String {
        let root = base + "/GuardRecheck-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return physical(root)
    }

    /// Every entry below `root` with its type, size, inode and modification time, without following links.
    static func snapshot(_ root: String) -> [String] {
        var entries: [String] = []
        func visit(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return }
            entries.append("\(path) \(info.st_mode) \(info.st_size) \(info.st_ino) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)")
            if (info.st_mode & S_IFMT) == S_IFDIR {
                for name in ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted() { visit(path + "/" + name) }
            }
        }
        visit(root)
        return entries
    }

    static func makeLibrary(_ folder: String, backups: Bool = false) throws {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for (name, size) in [("repository.sqlite", 4096), ("repository.sqlite-wal", 8192), ("repository.sqlite-shm", 32768), ("repository.initialized", 0)] {
            #expect(FileManager.default.createFile(atPath: folder + "/" + name, contents: Data(count: size)))
        }
        if backups {
            try FileManager.default.createDirectory(atPath: folder + "/Backups", withIntermediateDirectories: true)
            #expect(FileManager.default.createFile(atPath: folder + "/Backups/SeqDeck-backup-1.sqlite", contents: Data(count: 4096)))
        }
    }

    static func owns(_ identifier: String?, _ library: UserLibrary) -> Bool {
        switch library {
        case .daily: identifier == daily
        case .development: identifier == development
        }
    }

    /// `path` by variable, explicit override and `--smoke-test` folder: opens only for its owner, never as a smoke test.
    static func expectGuarded(_ path: String, _ library: UserLibrary, support: String, account: String, label: String) {
        let folder = (path as NSString).deletingLastPathComponent
        for identifier in identifiers {
            for (how, result) in [
                ("variable", LibraryLocation.resolve(bundleIdentifier: identifier, environment: ["SEQDECK_DATABASE_PATH": path], arguments: ["SeqDeck"],
                                                     override: nil, applicationSupport: URL(fileURLWithPath: support), accountApplicationSupport: URL(fileURLWithPath: account))),
                ("explicit", LibraryLocation.resolve(bundleIdentifier: identifier, environment: [:], arguments: ["SeqDeck"],
                                                     override: URL(fileURLWithPath: path), applicationSupport: URL(fileURLWithPath: support), accountApplicationSupport: URL(fileURLWithPath: account))),
                ("smoke", LibraryLocation.resolve(bundleIdentifier: identifier, environment: [:], arguments: ["SeqDeck", "--smoke-test", folder],
                                                  override: nil, applicationSupport: URL(fileURLWithPath: support), accountApplicationSupport: URL(fileURLWithPath: account)))
            ] {
                let allowed = how != "smoke" && owns(identifier, library)
                switch result {
                case .success(let location):
                    #expect(allowed, "\(label): \(how) \(path) opened for \(identifier ?? "nil") as \(location.databaseURL.path)")
                case .failure(let refusal):
                    #expect(!allowed, "\(label): \(how) \(path) refused for its owner \(identifier ?? "nil"): \(refusal.reason)")
                    #expect(refusal.reason.contains(library.name), "\(label): \(how) \(path): \(refusal.reason)")
                }
            }
        }
    }

    /// The `/System/Volumes/Data` spelling of an existing and a not-yet-created library folder,
    /// under the `/Users` firmlink (as the real home is) and the `/private` one (temporary folders),
    /// with the roots spelled either way. Nothing is created.
    @Test(arguments: ["users", "private"])
    func firmlinkedSpellingsAreRefused(base: String) throws {
        let root = try Self.makeRoot(under: base == "users" ? Self.package + "/.build" : Self.physical(FileManager.default.temporaryDirectory.path))
        defer { try? FileManager.default.removeItem(atPath: root) }
        let support = root + "/Application Support"
        try Self.makeLibrary(support + "/SeqDeck")
        let firm = "/System/Volumes/Data" + support
        #expect(FileManager.default.fileExists(atPath: firm + "/SeqDeck/repository.sqlite"), "the firmlinked spelling exists: \(firm)")
        let before = Self.snapshot(root)
        for (rootSpelling, pathSpelling) in [(support, firm), (firm, support), (firm, firm)] {
            Self.expectGuarded(pathSpelling + "/SeqDeck/repository.sqlite", .daily, support: rootSpelling, account: rootSpelling, label: "roots \(rootSpelling)")
            Self.expectGuarded(pathSpelling + "/SEQDECK/repository.sqlite", .daily, support: rootSpelling, account: rootSpelling, label: "roots \(rootSpelling)")
            Self.expectGuarded(pathSpelling + "/SeqDeck Development/repository.sqlite", .development, support: rootSpelling, account: rootSpelling, label: "roots \(rootSpelling)")
            Self.expectGuarded(pathSpelling + "/ſeqDeck development/repository.sqlite", .development, support: rootSpelling, account: rootSpelling, label: "roots \(rootSpelling)")
            Self.expectGuarded(pathSpelling + "//SeqDeck/./repository.sqlite", .daily, support: rootSpelling, account: rootSpelling, label: "roots \(rootSpelling)")
            Self.expectGuarded(pathSpelling + "/SeqDeck/Backups/x.sqlite", .daily, support: rootSpelling, account: rootSpelling, label: "roots \(rootSpelling)")
            // The startup volume's /Volumes link to /.
            if FileManager.default.fileExists(atPath: "/Volumes/Macintosh HD" + support) {
                Self.expectGuarded("/Volumes/Macintosh HD" + pathSpelling + "/SeqDeck/repository.sqlite", .daily, support: rootSpelling, account: rootSpelling, label: "volumes")
            }
        }
        #expect(Self.snapshot(root) == before, "resolution changed nothing")
        #expect(!FileManager.default.fileExists(atPath: support + "/SeqDeck Development"))
    }

    /// The real layout: the launch's and the account's Application Support are the same folder,
    /// holding both libraries. Each app opens its own; no one else opens either; nothing changes.
    @Test func dailyAndDevelopmentAppsOpenTheirOwnLibraries() throws {
        let root = try Self.makeRoot(under: Self.package + "/.build")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let support = root + "/Application Support"
        try Self.makeLibrary(support + "/SeqDeck")
        try Self.makeLibrary(support + "/SeqDeck Development", backups: true)
        try FileManager.default.createDirectory(atPath: support + "/Other App", withIntermediateDirectories: true)
        let before = Self.snapshot(root)
        for account in [support, "/System/Volumes/Data" + support] {
            for arguments in [["/Applications/SeqDeck.app/Contents/MacOS/SeqDeck"], ["/Applications/SeqDeck.app/Contents/MacOS/SeqDeck", "-psn_0_12345"],
                              ["SeqDeck", "-NSDocumentRevisionsDebugMode", "YES"]] {
                for identifier in Self.identifiers {
                    let result = LibraryLocation.resolve(bundleIdentifier: identifier, environment: ["HOME": root], arguments: arguments, override: nil,
                                                         applicationSupport: URL(fileURLWithPath: support, isDirectory: true),
                                                         accountApplicationSupport: URL(fileURLWithPath: account, isDirectory: true))
                    switch (identifier, result) {
                    case (Self.daily, .success(let location)):
                        #expect(location.databaseURL.path == support + "/SeqDeck/repository.sqlite")
                        #expect(location.preferences == .standard && !location.isSmokeTest)
                    case (Self.development, .success(let location)):
                        #expect(location.databaseURL.path == support + "/SeqDeck Development/repository.sqlite")
                        #expect(location.preferences == .isolated(key: "development") && !location.isSmokeTest)
                    case (Self.daily, .failure(let refusal)), (Self.development, .failure(let refusal)):
                        Issue.record("\(identifier!) refused its own library: \(refusal.reason)")
                    case (_, .success(let location)):
                        Issue.record("\(identifier ?? "nil") opened \(location.databaseURL.path)")
                    case (_, .failure(let refusal)):
                        #expect(refusal.reason.contains("bundle identifier"), "\(refusal.reason)")
                    }
                }
            }
        }
        // Crossing over is refused both ways.
        Self.expectGuarded(support + "/SeqDeck/repository.sqlite", .daily, support: support, account: support, label: "cross")
        Self.expectGuarded(support + "/SeqDeck Development/repository.sqlite", .development, support: support, account: support, label: "cross")
        #expect(Self.snapshot(root) == before, "resolution changed nothing")
    }

    /// The launches `scripts/*` make: raw executables (no identifier) and acceptance identifiers
    /// with a mktemp folder after --smoke-test, or SEQDECK_DATABASE_PATH with CFFIXED_USER_HOME,
    /// first with no library yet and then with one, against an account holding both libraries.
    @Test func scriptLaunchesStillResolve() throws {
        let accountRoot = try Self.makeRoot(under: Self.package + "/.build")
        defer { try? FileManager.default.removeItem(atPath: accountRoot) }
        let account = accountRoot + "/Library/Application Support"
        try Self.makeLibrary(account + "/SeqDeck")
        try Self.makeLibrary(account + "/SeqDeck Development", backups: true)
        let accountBefore = Self.snapshot(account)
        // As `mktemp -d "${TMPDIR:-/tmp}/…"` spells it: unresolved, through the /var link.
        let tmp = FileManager.default.temporaryDirectory.path
        var made: [String] = []
        defer { for path in made { try? FileManager.default.removeItem(atPath: path) } }
        func mktemp(_ prefix: String) throws -> String {
            let path = tmp + "/" + prefix + UUID().uuidString.prefix(6)
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            made.append(path)
            return path
        }
        let acceptance = "com.chasekayrouz.seqdeck.acceptance." + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let smoke = try mktemp("SeqDeckSmoke."), phase4 = try mktemp("SeqDeckPhase4."), phase5 = try mktemp("SeqDeckPhase5.")
        let realPath = try mktemp("SeqDeckRealPath-"), startup = try mktemp("SeqDeckStartup.")
        struct Launch { let identifier: String?; let environment: [String: String]; let arguments: [String]; let database: String; let smoke: Bool }
        func redirected(_ home: String) -> [String: String] { ["CFFIXED_USER_HOME": home] }
        let launches = [
            Launch(identifier: nil, environment: [:], arguments: ["--smoke-test", smoke], database: smoke + "/repository.sqlite", smoke: true),
            Launch(identifier: nil, environment: [:], arguments: ["--smoke-test", smoke, "--verify-recovery"], database: smoke + "/repository.sqlite", smoke: true),
            Launch(identifier: nil, environment: redirected(phase4 + "/PreferencesHome"), arguments: ["--smoke-test", phase4 + "/Library", "--phase4-acceptance", phase4 + "/out"],
                   database: phase4 + "/Library/repository.sqlite", smoke: true),
            Launch(identifier: nil, environment: redirected(phase4 + "/PreferencesHome").merging(["SEQDECK_DATABASE_PATH": phase4 + "/QuitLibrary/repository.sqlite"]) { $1 },
                   arguments: ["--phase4-quit-acceptance", phase4 + "/quit"], database: phase4 + "/QuitLibrary/repository.sqlite", smoke: false),
            Launch(identifier: nil, environment: redirected(phase5 + "/PreferencesHome").merging(["SEQDECK_DATABASE_PATH": phase5 + "/Library/repository.sqlite"]) { $1 },
                   arguments: ["--phase5-acceptance", phase5 + "/run"], database: phase5 + "/Library/repository.sqlite", smoke: false),
            Launch(identifier: acceptance, environment: redirected(startup + "/PreferencesHome").merging(["SEQDECK_DATABASE_PATH": startup + "/Library/repository.sqlite"]) { $1 },
                   arguments: [], database: startup + "/Library/repository.sqlite", smoke: false),
            Launch(identifier: acceptance, environment: redirected(Self.physical(realPath) + "/run/Preferences").merging(["SEQDECK_DATABASE_PATH": Self.physical(realPath) + "/run/Library/repository.sqlite"]) { $1 },
                   arguments: ["-psn_0_1"], database: Self.physical(realPath) + "/run/Library/repository.sqlite", smoke: false),
            Launch(identifier: Self.development, environment: [:], arguments: ["--smoke-test", smoke], database: smoke + "/repository.sqlite", smoke: true),
        ]
        for pass in ["fresh", "existing"] {
            for launch in launches {
                let home = launch.environment["CFFIXED_USER_HOME"]
                let support = home.map { $0 + "/Library/Application Support" } ?? account
                let result = LibraryLocation.resolve(bundleIdentifier: launch.identifier, environment: launch.environment, arguments: ["SeqDeck"] + launch.arguments,
                                                     override: nil, applicationSupport: URL(fileURLWithPath: support, isDirectory: true),
                                                     accountApplicationSupport: URL(fileURLWithPath: account, isDirectory: true))
                switch result {
                case .success(let location):
                    #expect(location.databaseURL.path == launch.database && location.isSmokeTest == launch.smoke, "\(pass) \(launch.arguments)")
                case .failure(let refusal):
                    Issue.record("\(pass) \(launch.identifier ?? "nil") \(launch.arguments) \(launch.environment) was refused: \(refusal.reason)")
                }
            }
            // The second pass finds each library as a run leaves it: database, sidecars, marker, Backups.
            if pass == "fresh" {
                for launch in launches { try Self.makeLibrary((launch.database as NSString).deletingLastPathComponent, backups: true) }
            }
        }
        #expect(Self.snapshot(account) == accountBefore, "resolution changed nothing in the account's libraries")
    }
}

/// The daily library's real shape, from SEQDECK_WAL_FIXTURE, placed as `Application Support/SeqDeck`
/// in a temporary root: only the daily identifier resolves it, refusals leave it byte-identical,
/// and the resolved path then upgrades through LibrarySession with its pre-migration backup.
@MainActor @Suite struct DailyShapeResolveAndUpgradeTests {
    nonisolated static let fixture = ProcessInfo.processInfo.environment["SEQDECK_WAL_FIXTURE"].flatMap { $0.isEmpty ? nil : $0 }

    static func sha(_ path: String) throws -> String { try RepositorySnapshots.fileSHA256(URL(fileURLWithPath: path)) }

    @Test(.enabled(if: fixture != nil, "Set SEQDECK_WAL_FIXTURE"))
    func dailyShapeResolvesOnlyForTheDailyAppAndUpgrades() async throws {
        let source = try #require(Self.fixture)
        let sourceSums = try ["repository.sqlite", "repository.sqlite-wal", "repository.sqlite-shm"].map { try Self.sha(source + "/" + $0) }
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: source + "/expected.json"))) as! [String: [[String: String]]]
        let root = try LibraryGuardRecheckTests.makeRoot(under: LibraryGuardRecheckTests.package + "/.build")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let support = root + "/Application Support", library = support + "/SeqDeck"
        try FileManager.default.createDirectory(atPath: library, withIntermediateDirectories: true)
        for name in ["repository.sqlite", "repository.sqlite-wal", "repository.sqlite-shm"] {
            try FileManager.default.copyItem(atPath: source + "/" + name, toPath: library + "/" + name)
        }
        try Data().write(to: URL(fileURLWithPath: library + "/repository.initialized"))
        let names = ["repository.sqlite", "repository.sqlite-wal", "repository.sqlite-shm", "repository.initialized"]
        let original = try names.map { try Self.sha(library + "/" + $0) }
        let before = LibraryGuardRecheckTests.snapshot(root)

        // Refusals first: the development app, other identifiers, and smoke tests, by every spelling.
        for spelling in [support, "/System/Volumes/Data" + support] {
            LibraryGuardRecheckTests.expectGuarded(spelling + "/SeqDeck/repository.sqlite", .daily, support: support, account: support, label: "fixture")
        }
        #expect(LibraryGuardRecheckTests.snapshot(root) == before, "refusals changed nothing")
        #expect(try names.map { try Self.sha(library + "/" + $0) } == original)

        // The daily app's default.
        let location = try LibraryLocation.resolve(bundleIdentifier: LibraryGuardRecheckTests.daily, environment: [:], arguments: ["SeqDeck"], override: nil,
                                                   applicationSupport: URL(fileURLWithPath: support, isDirectory: true),
                                                   accountApplicationSupport: URL(fileURLWithPath: support, isDirectory: true)).get()
        #expect(location.databaseURL.path == library + "/repository.sqlite" && location.preferences == .standard)
        #expect(LibraryGuardRecheckTests.snapshot(root) == before, "resolution changed nothing")

        // A 4 KiB WAL-mode main file can be upgraded when its WAL contains the schema and data.
        let url = location.databaseURL
        #expect(try Repository.fileSize(url) == 4096 && SQLite(path: url.path, mode: .unopened).hasWALHeader())

        // Open as the app does (isolated preferences so the test runner's defaults stay untouched).
        let session = LibrarySession(databaseURL: url)
        await session.open()
        await session.continueOpening(.approved(from: 2))
        #expect(session.recoveryError == nil, "\(session.recoveryError ?? "")")
        let repository = try #require(session.repository)
        let live = try await repository.records(trash: false), trash = try await repository.records(trash: true)
        let rows = try #require(expected["records"])
        #expect(live.count + trash.count == rows.count && trash.count == rows.filter { $0["deleted_at"] != "null" }.count)
        var featureTotal = 0
        for row in rows {
            let id = String(try #require(row["id"]).dropFirst(5))
            let record = try await repository.record(id: id)
            #expect("text:" + record.bases == row["bases"] && "text:" + record.summary.name == row["name"] && "text:" + record.sha256 == row["sha256"], "\(id)")
            featureTotal += record.features.count
        }
        #expect(featureTotal == expected["features"]!.count)
        #expect(try await repository.folders().count == expected["folders"]!.count)
        let backups = try FileManager.default.contentsOfDirectory(atPath: library + "/Backups")
        #expect(backups.count == 1 && backups[0].hasPrefix("SeqDeck-pre-migration-v2-"), "\(backups)")
        let backup = library + "/Backups/" + backups[0]
        let verification = try BackupVerifier.verify(URL(fileURLWithPath: backup), activeDatabase: url)
        #expect(verification.isValid && verification.schemaVersion == 2 && verification.records == rows.count, "\(verification.problems)")
        #expect(FileManager.default.fileExists(atPath: library + "/repository.sqlite-wal"))
        print("DAILY-SHAPE records=\(rows.count) trash=\(trash.count) features=\(featureTotal) backup=\(backups[0])")

        // After the upgrade (Backups now exists) the guard still gives the daily app its library and no one else.
        LibraryGuardRecheckTests.expectGuarded(library + "/repository.sqlite", .daily, support: support, account: support, label: "upgraded")
        #expect(try LibraryLocation.resolve(bundleIdentifier: LibraryGuardRecheckTests.daily, environment: [:], arguments: ["SeqDeck"], override: nil,
                                            applicationSupport: URL(fileURLWithPath: support, isDirectory: true),
                                            accountApplicationSupport: URL(fileURLWithPath: support, isDirectory: true)).get().databaseURL.path == url.path)
        #expect(try ["repository.sqlite", "repository.sqlite-wal", "repository.sqlite-shm"].map { try Self.sha(source + "/" + $0) } == sourceSums, "the fixture is unchanged")
    }

    /// The daily shape with its content-bearing `-wal` lost (with and without `-shm`), and with a
    /// zero-length main file beside the real `-wal`: the app's open refuses into Recovery Mode and
    /// the main file and WAL keep their bytes.
    @Test(.enabled(if: fixture != nil, "Set SEQDECK_WAL_FIXTURE"))
    func dailyShapeWithoutItsContentIsRefusedUnchanged() async throws {
        let source = try #require(Self.fixture)
        let root = try LibraryGuardRecheckTests.makeRoot(under: LibraryGuardRecheckTests.package + "/.build")
        defer { try? FileManager.default.removeItem(atPath: root) }
        for (label, files, emptyMain) in [("lost wal, shm kept", ["repository.sqlite", "repository.sqlite-shm"], false),
                                          ("lost wal and shm", ["repository.sqlite"], false),
                                          ("zero-length main", ["repository.sqlite-wal", "repository.sqlite-shm"], true)] {
            let library = root + "/" + label
            try FileManager.default.createDirectory(atPath: library, withIntermediateDirectories: true)
            for name in files { try FileManager.default.copyItem(atPath: source + "/" + name, toPath: library + "/" + name) }
            if emptyMain { #expect(FileManager.default.createFile(atPath: library + "/repository.sqlite", contents: Data())) }
            try Data().write(to: URL(fileURLWithPath: library + "/repository.initialized"))
            let mainBefore = try Data(contentsOf: URL(fileURLWithPath: library + "/repository.sqlite"))
            let walBefore = try? Data(contentsOf: URL(fileURLWithPath: library + "/repository.sqlite-wal"))
            let session = LibrarySession(databaseURL: URL(fileURLWithPath: library + "/repository.sqlite"))
            await session.open()
            #expect(session.repository == nil && session.recoveryError != nil, "\(label) opened")
            #expect(try Data(contentsOf: URL(fileURLWithPath: library + "/repository.sqlite")) == mainBefore, "\(label): main file changed")
            let walAfter = try? Data(contentsOf: URL(fileURLWithPath: library + "/repository.sqlite-wal"))
            #expect(walBefore == nil ? (walAfter ?? Data()).isEmpty : walAfter == walBefore, "\(label): WAL changed")
            #expect(!FileManager.default.fileExists(atPath: library + "/Backups"), "\(label)")
            // Repository itself refuses too, for any caller other than the session.
            do { _ = try Repository(url: URL(fileURLWithPath: library + "/repository.sqlite")); Issue.record("\(label): Repository opened it") }
            catch { print("REFUSED \(label): \(error.localizedDescription) | session: \(session.recoveryError ?? "")") }
            #expect(try Data(contentsOf: URL(fileURLWithPath: library + "/repository.sqlite")) == mainBefore, "\(label): main file changed")
            let walAgain = try? Data(contentsOf: URL(fileURLWithPath: library + "/repository.sqlite-wal"))
            #expect(walBefore == nil ? (walAgain ?? Data()).isEmpty : walAgain == walBefore, "\(label): WAL changed")
            let left = ((try? FileManager.default.contentsOfDirectory(atPath: library)) ?? []).sorted().map { name in
                "\(name)=\(((try? FileManager.default.attributesOfItem(atPath: library + "/" + name))?[.size] as? NSNumber)?.intValue ?? -1)"
            }
            print("LEFT \(label): \(left)")
        }
    }
}
