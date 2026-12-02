import Foundation
import Testing
@testable import SeqDeckApp

/// Every bundle identifier against every way of naming a library. Paths are temporary and
/// never created: resolution must not touch the file system.
@Suite struct LibraryLocationTests {
    static let daily = "com.chasekayrouz.seqdeck"
    static let development = "com.chasekayrouz.seqdeck.development"
    static let refused: [String?] = [
        nil, "com.chasekayrouz.seqdeck.acceptance.0f1e2d3c4b5a69788796a5b4c3d2e1f0", "com.chasekayrouz.seqdeck.acceptance",
        "com.chasekayrouz.seqdeckX", "com.chasekayrouz.seqdeck.", "com.chasekayrouz.SeqDeck", "COM.CHASEKAYROUZ.SEQDECK",
        " com.chasekayrouz.seqdeck", "com.chasekayrouz", "", "com.chasekayrouz.seqdeck.Development",
        "com.chasekayrouz.seqdeck.DEVELOPMENT", "com.chasekayrouz.seqdeck.developmentX", "com.chasekayrouz.seqdeck-development"
    ]
    static let identifiers: [String?] = [daily, development] + refused

    enum Override: String, CaseIterable, Sendable {
        case none, explicit, variable, smokeTest, variableAndSmokeTest, emptyVariable, explicitAndBoth
        /// `--smoke-test` without a usable folder after it: last, empty, or followed by another flag.
        case danglingSmokeTest, emptySmokeTest, flagAfterSmokeTest, danglingSmokeTestWithVariable
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckLibraryLocation-" + UUID().uuidString)
    var applicationSupport: URL { root.appendingPathComponent("Application Support", isDirectory: true) }
    var explicitURL: URL { root.appendingPathComponent("Explicit/repository.sqlite") }
    var variablePath: String { root.path + "/Variable/repository.sqlite" }
    var smokeDirectory: String { root.path + "/Smoke" }

    func resolve(_ identifier: String?, _ override: Override) -> Result<LibraryLocation, LibraryRefusal> {
        var environment = ["HOME": root.path, "TMPDIR": root.path]
        var arguments = ["/Applications/SeqDeck.app/Contents/MacOS/SeqDeck"]
        let smokeTest = ["--smoke-test", smokeDirectory, "--sidebar-acceptance", root.path + "/Evidence"]
        var url: URL?
        switch override {
        case .none: break
        case .explicit: url = explicitURL
        case .variable: environment["SEQDECK_DATABASE_PATH"] = variablePath
        case .smokeTest: arguments += smokeTest
        case .variableAndSmokeTest:
            environment["SEQDECK_DATABASE_PATH"] = variablePath
            arguments += smokeTest
        case .emptyVariable: environment["SEQDECK_DATABASE_PATH"] = ""
        case .danglingSmokeTest: arguments += ["--sidebar-acceptance", root.path + "/Evidence", "--smoke-test"]
        case .emptySmokeTest: arguments += ["--smoke-test", "", "--sidebar-acceptance", root.path + "/Evidence"]
        case .flagAfterSmokeTest: arguments += ["--smoke-test", "--sidebar-acceptance", root.path + "/Evidence"]
        case .danglingSmokeTestWithVariable:
            environment["SEQDECK_DATABASE_PATH"] = variablePath
            arguments += ["--sidebar-acceptance", root.path + "/Evidence", "--smoke-test"]
        case .explicitAndBoth:
            url = explicitURL
            environment["SEQDECK_DATABASE_PATH"] = variablePath
            arguments += smokeTest
        }
        return LibraryLocation.resolve(bundleIdentifier: identifier, environment: environment, arguments: arguments,
                                       override: url, applicationSupport: applicationSupport)
    }

    enum Expected {
        case library(path: String, preferences: LibraryLocation.Preferences, smokeTest: Bool)
        /// A refusal whose reason contains this text.
        case refused(String)
    }

    /// The database path, preferences and harness flag each case must choose, or its refusal.
    func expected(_ identifier: String?, _ override: Override) -> Expected {
        switch override {
        case .explicit, .explicitAndBoth: return .library(path: explicitURL.path, preferences: .isolated(key: explicitURL.path), smokeTest: false)
        case .variable: return .library(path: variablePath, preferences: .isolated(key: variablePath), smokeTest: false)
        case .smokeTest, .variableAndSmokeTest:
            let path = smokeDirectory + "/repository.sqlite"
            return .library(path: path, preferences: .isolated(key: path), smokeTest: true)
        case .danglingSmokeTest, .danglingSmokeTestWithVariable: return .refused("--smoke-test needs a test library folder right after it, but it is followed by nothing.")
        case .emptySmokeTest: return .refused("--smoke-test needs a test library folder right after it, but it is followed by an empty argument.")
        case .flagAfterSmokeTest: return .refused("--smoke-test needs a test library folder right after it, but it is followed by “--sidebar-acceptance”.")
        case .none, .emptyVariable:
            switch identifier {
            case Self.daily: return .library(path: root.path + "/Application Support/SeqDeck/repository.sqlite", preferences: .standard, smokeTest: false)
            case Self.development:
                return .library(path: root.path + "/Application Support/SeqDeck Development/repository.sqlite", preferences: .isolated(key: "development"), smokeTest: false)
            default: return .refused(identifier.map { "“\($0)”" } ?? "no bundle identifier")
            }
        }
    }

    @Test(arguments: identifiers, Override.allCases)
    func choosesTheLibraryOrRefuses(identifier: String?, override: Override) throws {
        let result = resolve(identifier, override)
        switch expected(identifier, override) {
        case .library(let path, let preferences, let smokeTest):
            let location = try result.get()
            #expect(location.databaseURL.isFileURL && !location.databaseURL.hasDirectoryPath)
            #expect(location.databaseURL.path == path)
            #expect(location.preferences == preferences)
            #expect(location.isSmokeTest == smokeTest, "Only a valid --smoke-test <dir> launch is a harness run")
        case .refused(let reason):
            guard case .failure(let refusal) = result else {
                Issue.record("Expected a refusal, got \(result)")
                return
            }
            #expect(refusal.reason.contains(reason))
        }
        #expect(!FileManager.default.fileExists(atPath: root.path), "Resolution created nothing")
    }

    /// Only the first `--smoke-test` counts, and its folder is the very next argument.
    @Test func smokeTestTakesTheArgumentRightAfterTheFirstFlag() throws {
        func resolve(_ arguments: [String]) -> Result<LibraryLocation, LibraryRefusal> {
            LibraryLocation.resolve(bundleIdentifier: Self.development, environment: [:], arguments: ["SeqDeck"] + arguments,
                                    override: nil, applicationSupport: applicationSupport)
        }
        let location = try resolve(["--smoke-test", smokeDirectory, "--smoke-test"]).get()
        #expect(location.databaseURL.path == smokeDirectory + "/repository.sqlite" && location.isSmokeTest)
        if case .success(let location) = resolve(["--smoke-test", "-", smokeDirectory]) { Issue.record("A lone dash chose \(location)") }
        #expect(try !resolve([]).get().isSmokeTest)
        #expect(!FileManager.default.fileExists(atPath: root.path), "Resolution created nothing")
    }

    /// Who may open each user library, written out rather than computed with
    /// `UserLibrary.belongs(to:)`: the exact daily identifier, and identifiers ending in `.development`.
    static let owners: [UserLibrary: Set<String>] = [.daily: [daily], .development: [development, otherDevelopment]]
    static let otherDevelopment = "org.example.seqdeck.development"
    static let guardIdentifiers: [String?] = identifiers + [otherDevelopment]

    /// What a chosen path reaches, and so who may open it.
    enum Reach {
        /// Opens only for an identifier that owns every one of these libraries, and never as a `--smoke-test`.
        case libraries(Set<UserLibrary>)
        /// A link that leads nowhere, or `..` below a missing folder: refused for everyone.
        case unresolvable
        /// Not a user library: opens for everyone, including as a `--smoke-test`.
        case neighbour
    }

    func opens(_ identifier: String?, _ libraries: Set<UserLibrary>) -> Bool {
        libraries.allSatisfy { library in identifier.map { Self.owners[library]!.contains($0) } ?? false }
    }

    /// Checks `path` named by `SEQDECK_DATABASE_PATH`, by an explicit override and, as its folder
    /// with and without a trailing slash, by `--smoke-test`.
    func check(_ path: String, _ reach: Reach, for identifier: String?,
               _ resolve: ([String: String], [String], URL?) -> Result<LibraryLocation, LibraryRefusal>) {
        let folder = (path as NSString).deletingLastPathComponent
        for (how, result) in [("variable", resolve(["SEQDECK_DATABASE_PATH": path], [], nil)),
                              ("explicit", resolve([:], [], URL(fileURLWithPath: path))),
                              ("--smoke-test", resolve([:], ["--smoke-test", folder], nil)),
                              ("--smoke-test with a trailing slash", resolve([:], ["--smoke-test", folder + "/"], nil))] {
            let smokeTest = how.hasPrefix("--smoke-test")
            let label = "\(how) \(path) for \(identifier ?? "nil")"
            switch (reach, result) {
            case (.libraries(let libraries), .success(let location)):
                #expect(!smokeTest && opens(identifier, libraries), "\(label) opened \(libraries)")
                #expect(!location.isSmokeTest)
            case (.libraries(let libraries), .failure(let refusal)):
                #expect(smokeTest || !opens(identifier, libraries), "\(label) was refused for its owner: \(refusal.reason)")
                #expect(libraries.contains { refusal.reason.contains($0.name) }, "\(label): \(refusal.reason)")
            case (.unresolvable, .success): Issue.record("\(label) opened a path that can't be resolved")
            case (.unresolvable, .failure(let refusal)): #expect(refusal.reason.contains("can’t tell where the library would be"), "\(label): \(refusal.reason)")
            case (.neighbour, .success(let location)): #expect(location.isSmokeTest == smokeTest, "\(label)")
            case (.neighbour, .failure(let refusal)): Issue.record("\(label) is not a user library: \(refusal.reason)")
            }
        }
    }

    /// A path into a user library's folder opens only with that library's own identifier, and
    /// never as a harness run, however the path is spelled and whichever root it is under.
    /// Folders are temporary fixtures; the real user folders are never named or examined.
    @Test func bothLockFileLocationsRespectTheLibraryIdentityGuard() throws {
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let daily = applicationSupport.appendingPathComponent("SeqDeck")
        let target = root.appendingPathComponent("Store")
        let alias = root.appendingPathComponent("Alias")
        for folder in [daily, target, alias] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let database = target.appendingPathComponent("target.sqlite")
        try Data().write(to: database)
        let link = alias.appendingPathComponent("repository.sqlite")
        try files.createSymbolicLink(at: link, withDestinationURL: database)
        let protected = daily.appendingPathComponent("repository.lock")
        try Data().write(to: protected)
        for lock in [alias.appendingPathComponent("repository.lock"), target.appendingPathComponent("target.lock")] {
            try files.linkItem(at: protected, to: lock)
            let result = LibraryLocation.resolve(bundleIdentifier: Self.development, environment: [:], arguments: [], override: link,
                                                 applicationSupport: applicationSupport)
            guard case .failure = result else { Issue.record("A development launch reached the daily lock through \(lock)"); return }
            try files.removeItem(at: lock)
        }
    }

    @Test(arguments: guardIdentifiers)
    func pathsIntoUserLibrariesNeedTheirOwnIdentifier(identifier: String?) throws {
        let files = FileManager.default
        // The account's own folder exists but holds no library yet, so its libraries match by name.
        let account = root.appendingPathComponent("Account/Library/Application Support", isDirectory: true)
        let support = applicationSupport.path, daily = support + "/SeqDeck", outside = root.path + "/Outside"
        defer { try? files.removeItem(at: root) }
        for folder in [daily + "/Inner", daily + "/Backups", support + "/SeqDeck Development", support + "/Other", account.path,
                       outside, root.path + "/Away/Deep", root.path + "/Dangling", root.path + "/Pointer", root.path + "/Hard", root.path + "/Sidecar",
                       root.path + "/Linked Backups"] {
            try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        for file in [daily + "/repository.sqlite", daily + "/repository.sqlite-wal", outside + "/repository.sqlite"] {
            #expect(files.createFile(atPath: file, contents: Data()))
        }
        let links = [
            (root.path + "/Linked", daily),
            (root.path + "/Hop", daily + "/Inner"),
            (daily + "/Out", root.path + "/Away/Deep"),
            (root.path + "/Dangling/repository.sqlite", daily + "/new.sqlite"),
            (root.path + "/Dangling Folder", daily + "/Missing"),
            (root.path + "/Loop", root.path + "/Loop"),
            (support + "/SeqDeck Development/repository.sqlite", outside + "/repository.sqlite"),
            (root.path + "/Pointer/repository.sqlite", daily + "/repository.sqlite"),
            (root.path + "/Sidecar/repository.sqlite-wal", daily + "/repository.sqlite-wal"),
            (root.path + "/Linked Backups/Backups", daily + "/Backups")
        ]
        for (link, destination) in links { try files.createSymbolicLink(atPath: link, withDestinationPath: destination) }
        try files.linkItem(atPath: daily + "/repository.sqlite", toPath: root.path + "/Hard/repository.sqlite")
        // The same database relative to the current directory, which leads up to `/` first.
        let up = String(repeating: "../", count: files.currentDirectoryPath.split(separator: "/").count)
        var cases: [(path: String, reach: Reach)] = [
            (daily + "/repository.sqlite", .libraries([.daily])),
            (support + "/seqdeck/repository.sqlite", .libraries([.daily])),
            (support + "/ſeqDeck/repository.sqlite", .libraries([.daily])),
            (support + "/SEQDECK/Backups/SeqDeck-backup-1.sqlite", .libraries([.daily])),
            (support + "/Other/../SeqDeck/repository.sqlite", .libraries([.daily])),
            (daily + "/repository.sqlite/", .libraries([.daily])),
            (up + daily.dropFirst() + "/repository.sqlite", .libraries([.daily])),
            (root.path + "/Linked/repository.sqlite", .libraries([.daily])),
            // `..` after a link leads back from the link's destination, not the link's folder.
            (root.path + "/Hop/../repository.sqlite", .libraries([.daily])),
            // Here the destination is outside, but `URL.standardized` folds the path back into the folder.
            (daily + "/Out/../repository.sqlite", .libraries([.daily])),
            (root.path + "/Pointer/repository.sqlite", .libraries([.daily])),
            (root.path + "/Hard/repository.sqlite", .libraries([.daily])),
            (root.path + "/Sidecar/repository.sqlite", .libraries([.daily])),
            (root.path + "/Linked Backups/repository.sqlite", .libraries([.daily])),
            (account.path + "/SeqDeck/repository.sqlite", .libraries([.daily])),
            (account.path + "/ſeqDeck/repository.sqlite", .libraries([.daily])),
            (account.path + "/SEQDECK DEVELOPMENT/repository.sqlite", .libraries([.development])),
            // The database is a link out of the folder, but its sidecars, marker and Backups would be inside it.
            (support + "/SeqDeck Development/repository.sqlite", .libraries([.development])),
            (support + "/seqdeck development/repository.sqlite", .libraries([.development])),
            (account.path + "/SeqDeck Development/repository.sqlite", .libraries([.development])),
            // The file that database links to is the development library's database wherever it is named.
            (outside + "/repository.sqlite", .libraries([.development])),
            (root.path + "/Dangling/repository.sqlite", .unresolvable),
            (root.path + "/Dangling Folder/repository.sqlite", .unresolvable),
            (root.path + "/Loop/repository.sqlite", .unresolvable),
            (support + "/Missing/../SeqDeck/repository.sqlite", .unresolvable),
            // Neighbours of the user folders and the scripts' temporary libraries are not user libraries.
            (support + "/SeqDeckTest/repository.sqlite", .neighbour),
            (support + "/SeqDeck Development Copy/repository.sqlite", .neighbour),
            (account.path + "/SeqDeckTest/repository.sqlite", .neighbour),
            (root.path + "/SeqDeck/repository.sqlite", .neighbour),
            (root.path + "/Away/Deep/../repository.sqlite", .neighbour),
            (root.path + "/SeqDeckSmoke.a1B2c3/repository.sqlite", .neighbour),
            (root.path + "/SeqDeckPhase4.a1B2c3/Library/repository.sqlite", .neighbour),
            (root.path + "/SeqDeckPhase4.a1B2c3/QuitLibrary/repository.sqlite", .neighbour),
            (root.path + "/SeqDeckPhase5.a1B2c3/Library/repository.sqlite", .neighbour),
            (root.path + "/SeqDeckCloseQuit-a1B2c3/Close/Library/repository.sqlite", .neighbour)
        ]
        // The Data volume's firmlinked spelling of the same folder. `realpath` keeps `/private`
        // (`resolvingSymlinksInPath` drops it, giving a spelling that doesn't exist), and the
        // case must run rather than be skipped.
        let real = try #require(realpath(daily, nil))
        let firmlinked = "/System/Volumes/Data" + String(cString: real)
        free(real)
        #expect(files.fileExists(atPath: firmlinked), "The firmlinked spelling \(firmlinked) exists")
        cases.append((firmlinked + "/repository.sqlite", .libraries([.daily])))
        for (path, reach) in cases {
            check(path, reach, for: identifier) { environment, arguments, override in
                LibraryLocation.resolve(bundleIdentifier: identifier, environment: environment, arguments: ["SeqDeck"] + arguments,
                                        override: override, applicationSupport: applicationSupport, accountApplicationSupport: account)
            }
        }
    }

    /// A redirected launch whose development folder links to the account's daily folder reaches
    /// both libraries, and no identifier owns both.
    @Test(arguments: guardIdentifiers)
    func everyLibraryAPathReachesMustBeTheIdentifiersOwn(identifier: String?) throws {
        let files = FileManager.default
        let home = root.appendingPathComponent("Redirected Home")
        let launch = home.appendingPathComponent("Library/Application Support"), account = root.appendingPathComponent("Account/Library/Application Support")
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: launch, withIntermediateDirectories: true)
        try files.createDirectory(at: account.appendingPathComponent("SeqDeck"), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: launch.appendingPathComponent("SeqDeck Development"), withDestinationURL: account.appendingPathComponent("SeqDeck"))
        func resolve(_ environment: [String: String], _ arguments: [String], _ override: URL?) -> Result<LibraryLocation, LibraryRefusal> {
            LibraryLocation.resolve(bundleIdentifier: identifier, environment: environment.merging(["CFFIXED_USER_HOME": home.path]) { $1 },
                                    arguments: ["SeqDeck"] + arguments, override: override, applicationSupport: launch, accountApplicationSupport: account)
        }
        check(launch.path + "/SeqDeck Development/repository.sqlite", .libraries([.daily, .development]), for: identifier, resolve)
        check(account.path + "/SeqDeck/repository.sqlite", .libraries([.daily, .development]), for: identifier, resolve)
        check(launch.path + "/SeqDeck/repository.sqlite", .libraries([.daily]), for: identifier, resolve)
        // Without a chosen path, the development app's own folder is refused as well.
        switch (identifier, resolve([:], [], nil)) {
        case (Self.daily, .success(let location)): #expect(location.databaseURL.path == launch.path + "/SeqDeck/repository.sqlite")
        case (Self.development, .failure(let refusal)), (Self.otherDevelopment, .failure(let refusal)):
            #expect(refusal.reason.contains("daily library"), "\(refusal.reason)")
        case (_, .failure(let refusal)): #expect(refusal.reason.contains("bundle identifier"), "\(refusal.reason)")
        case (_, .success(let location)): Issue.record("\(identifier ?? "nil") opened \(location.databaseURL.path)")
        }
    }

    /// Under `CFFIXED_USER_HOME` the account's own folder must be known, or nothing opens.
    @Test func aRedirectedLaunchNeedsTheAccountFolder() throws {
        let redirected = ["CFFIXED_USER_HOME": root.path]
        for (identifier, environment) in [(Self.daily, redirected), (Self.development, redirected),
                                          (Self.development, redirected.merging(["SEQDECK_DATABASE_PATH": variablePath]) { $1 })] {
            let result = LibraryLocation.resolve(bundleIdentifier: identifier, environment: environment, arguments: ["SeqDeck"],
                                                 override: nil, applicationSupport: applicationSupport)
            guard case .failure(let refusal) = result else { Issue.record("Opened \(result) without the account folder"); continue }
            #expect(refusal.reason.contains("CFFIXED_USER_HOME"))
        }
        let unredirected = LibraryLocation.resolve(bundleIdentifier: Self.daily, environment: [:], arguments: ["SeqDeck"],
                                                   override: nil, applicationSupport: applicationSupport)
        #expect(try unredirected.get().databaseURL.path == applicationSupport.path + "/SeqDeck/repository.sqlite")
        #expect(!FileManager.default.fileExists(atPath: root.path), "Resolution created nothing")
    }

    /// Names that don't exist yet compare as APFS compares them.
    @Test func libraryNamesFoldLikeAPFS() {
        let daily = UserLibrary.folded("SeqDeck"), development = UserLibrary.folded("SeqDeck Development")
        for spelling in ["SeqDeck", "ſeqDeck", "SEQDECK", "seqdeck", "ſEQDECK", "SeqDeck".decomposedStringWithCanonicalMapping,
                         "SeqDeck".precomposedStringWithCanonicalMapping] {
            #expect(UserLibrary.folded(spelling) == daily, "\(spelling)")
        }
        #expect(UserLibrary.folded("ſeqdeck DEVELOPMENT") == development)
        #expect(UserLibrary.folded("Seq\u{E9}Deck") == UserLibrary.folded("SEQE\u{301}DECK"), "Precomposed and decomposed forms fold alike")
        for neighbour in ["SeqDeckTest", "SeqDeck Development Copy", "SeqDeck ", "Seq\u{E9}Deck"] {
            #expect(UserLibrary.folded(neighbour) != daily && UserLibrary.folded(neighbour) != development, "\(neighbour)")
        }
    }

    @Test func preferencesKeepTheirSuiteNames() {
        let development = LibraryLocation.Preferences.isolated(key: "development")
        #expect(development.librarySuite == "com.chasekayrouz.seqdeck.library.test.ZGV2ZWxvcG1lbnQ=")
        #expect(development.appearanceSuite == "com.chasekayrouz.seqdeck.appearance.test.ZGV2ZWxvcG1lbnQ=")
        let path = smokeDirectory + "/repository.sqlite"
        let isolated = LibraryLocation.Preferences.isolated(key: path)
        #expect(isolated.librarySuite == "com.chasekayrouz.seqdeck.library.test." + Data(path.utf8).base64EncodedString())
        #expect(isolated.appearanceSuite == "com.chasekayrouz.seqdeck.appearance.test." + Data(path.utf8).base64EncodedString())
        #expect(LibraryLocation.Preferences.standard.librarySuite == nil)
        #expect(LibraryLocation.Preferences.standard.appearanceSuite == nil)
    }

    @MainActor @Test func explicitSessionUsesItsOwnDefaults() {
        let library = LibrarySession(databaseURL: explicitURL)
        #expect(library.databaseURL == explicitURL)
        #expect(library.preferences !== UserDefaults.standard)
        #expect(library.appearanceDefaults !== UserDefaults.standard)
        #expect(!FileManager.default.fileExists(atPath: root.path), "Creating a session opens nothing")
    }
}
