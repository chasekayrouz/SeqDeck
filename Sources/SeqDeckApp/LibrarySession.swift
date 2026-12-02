import Combine
import Foundation
import SeqDeckCore

/// The live repository and library-wide display state. Window queries and their
/// selection stay local, while identical reads share a task for the current revision.
@MainActor final class LibrarySession: ObservableObject {
    static weak var applicationLibrary: LibrarySession?

    struct Catalog: Sendable {
        let folders: [Folder]
        let counts: FolderCounts
        let favoriteCount: Int
    }

    enum OpenState: Sendable {
        case loading
        case awaitingUpgrade(from: Int, to: Int)
        case inUse(String)
        case libraryChanged
        case ready(Repository)
        case failed(String)
    }

    let databaseURL: URL
    let preferences: UserDefaults
    let appearanceDefaults: UserDefaults
    private(set) var openState: OpenState = .loading
    private(set) var openTask: Task<Void, Never>?
    private let lock: LibraryLock.Held?
    private let openRepository: @Sendable (URL, LibraryUpgrade) async throws -> Repository
    var repository: Repository? {
        if case .ready(let repository) = openState { return repository }
        return nil
    }
    var recoveryError: String? {
        if case .failed(let message) = openState { return message }
        return nil
    }
    nonisolated static let inUseMessage = "Another program, possibly an older copy of SeqDeck, has this library open. Quit that program and choose Try Again."
    var workspaceURL: URL { databaseURL.deletingPathExtension().appendingPathExtension("workspace.json") }
    var markerURL: URL { LibraryLocation.markerURL(for: databaseURL) }
    var directory: URL { databaseURL.deletingLastPathComponent() }
    var backupDirectory: URL { directory.appendingPathComponent("Backups") }
    var lastBackup: BackupFile?
    var quitBackupRunning = false
    var restoring = false
    /// File providers of accepted drops still being handled, whose URLs may not have reached an import queue.
    var dropsLoading = 0
    var terminating = false
    var libraryUndo = LibraryUndoJournal()
    var appearance: AppAppearance
    private(set) var favorites: Set<String>
    private var favoritesKey: String { "favorites:" + databaseURL.standardizedFileURL.path }
    private var catalogRead: (UUID, Task<Catalog, Error>)?
    private var listings: [(LibraryQuery, UUID, Task<[RecordSummary], Error>)] = []
    private var backupRead: Task<Void, Never>?
    weak var windows: RepositoryWindows?
    private var models: [WeakModel] = []
    private struct WeakModel { weak var value: AppModel? }
    var workspaces: [AppModel] { models.compactMap(\.value) }

    /// The location is resolved before any session exists (`SeqDeckLauncher`), so a refused
    /// launch never creates a session, its defaults suites or its files.
    init(location: LibraryLocation, lock: LibraryLock.Held?,
         openRepository: (@Sendable (URL, LibraryUpgrade) async throws -> Repository)? = nil) {
        self.lock = lock
        self.openRepository = openRepository ?? { try Repository(url: $0, upgrade: $1, lock: lock) }
        databaseURL = location.databaseURL
        preferences = location.preferences.librarySuite.map { UserDefaults(suiteName: $0)! } ?? .standard
        appearanceDefaults = location.preferences.appearanceSuite.map { UserDefaults(suiteName: $0)! } ?? .standard
        appearance = AppAppearance(rawValue: appearanceDefaults.string(forKey: "appearance") ?? "") ?? .light
        favorites = Set(preferences.stringArray(forKey: "favorites:" + databaseURL.standardizedFileURL.path) ?? [])
    }

    /// A library named by path, with its own defaults suites. There is no default library.
    convenience init(databaseURL: URL,
                     openRepository: @escaping @Sendable (URL, LibraryUpgrade) async throws -> Repository = { try Repository(url: $0, upgrade: $1) }) {
        self.init(location: .explicit(databaseURL), lock: nil, openRepository: openRepository)
    }

    func open() async { await open(upgrade: .refuse) }

    /// The button supplies the format it displayed. A delayed press from an
    /// old window or from Try Again cannot approve a different decision.
    func continueOpening(_ approval: LibraryUpgrade) async {
        switch (openState, approval) {
        case let (.awaitingUpgrade(from, _), .approved(shown)) where from == shown: break
        case (.inUse, .refuse), (.libraryChanged, .refuse): break
        default: return
        }
        guard !terminating else { return }
        finishOpening(.loading)
        await open(upgrade: approval)
        if repository != nil {
            for model in workspaces { await model.start() }
        }
    }

    private func open(upgrade: LibraryUpgrade) async {
        guard case .loading = openState, !terminating else { return }
        if let openTask {
            await openTask.value
            return
        }
        let url = databaseURL
        // A SQLite sidecar without its database is evidence of an existing library.
        let evidence = [markerURL, workspaceURL, backupDirectory] + ["-wal", "-shm", "-journal"].map { URL(fileURLWithPath: url.path + $0) }
        let lock = lock
        let marker = markerURL
        let opener = openRepository
        // The session owns the open even if the initiating scene disappears.
        let task = Task {
            let state = await Task.detached(priority: .userInitiated) {
                do {
                    try lock?.require(for: url)
                    guard LibraryLocation.markerRefusal(for: url) == nil else { throw LibraryOpenError.libraryChanged }
                    let files = FileManager.default
                    // A zero-length database file is as good as missing (measured where a link leads).
                    let size = ((try? files.attributesOfItem(atPath: url.resolvingSymlinksInPath().path))?[.size] as? NSNumber)?.intValue ?? 0
                    if !files.fileExists(atPath: url.path) || size == 0,
                       evidence.contains(where: { files.fileExists(atPath: $0.path) }) {
                        throw SeqDeckError.message("The repository file is missing at \(url.path). Choose a SeqDeck backup to restore it.")
                    }
                    let repository = try await opener(url, upgrade)
                    try? Data().write(to: marker, options: .withoutOverwriting)
                    return OpenState.ready(repository)
                } catch let failure as LibraryOpenError {
                    switch failure {
                    case .upgradeRequired(let from, let to): return OpenState.awaitingUpgrade(from: from, to: to)
                    case .libraryChanged: return OpenState.libraryChanged
                    case .inUse: return OpenState.inUse(Self.inUseMessage)
                    case .inUseAfterUpgrade, .recoveryInUse: return OpenState.inUse(failure.localizedDescription)
                    }
                } catch {
                    // Even a damaged main file or an orphaned -shm can belong to a
                    // live process. All of this session's SQLite handles have closed.
                    let message = error.localizedDescription
                    do { try Repository.requireUnopenedFilesIdle(at: url) }
                    catch LibraryOpenError.inUse { return OpenState.inUse(Self.inUseMessage) }
                    catch { /* Keep the original diagnostic for an unreadable file. */ }
                    return OpenState.failed(message)
                }
            }.value
            finishOpening(state)
            openTask = nil
        }
        openTask = task
        await task.value
    }

    func recoverUnopened(from backup: URL) async throws -> URL? {
        guard case .failed = openState else { throw SeqDeckError.message("Recovery requires an unopened, damaged library.") }
        let url = databaseURL
        let lock = lock
        let marker = markerURL
        do {
            let (repository, evidence) = try await Task.detached(priority: .userInitiated) {
                guard LibraryLocation.markerRefusal(for: url) == nil else { throw LibraryOpenError.libraryChanged }
                let result = try Repository.recoverUnopened(at: url, from: backup, lock: lock)
                try? Data().write(to: marker, options: .withoutOverwriting)
                return result
            }.value
            finishOpening(.ready(repository))
            return evidence
        } catch LibraryOpenError.libraryChanged {
            finishOpening(.libraryChanged)
            throw LibraryOpenError.libraryChanged
        } catch LibraryOpenError.recoveryInUse(let staging, let installed) {
            let failure = LibraryOpenError.recoveryInUse(staging: staging, backupInstalled: installed)
            finishOpening(.inUse(failure.localizedDescription))
            throw failure
        } catch LibraryOpenError.inUse {
            finishOpening(.inUse(Self.inUseMessage))
            throw LibraryOpenError.inUse
        } catch {
            finishOpening(.failed(error.localizedDescription))
            throw error
        }
    }

    private func finishOpening(_ state: OpenState) {
        openState = state
        // A window closed before the library opened leaves the saved list now, even if Quit is
        // waiting for this open and no window will start. A failed open writes nothing.
        if case .ready = state { windows?.saveClosedWindows() }
        notify()
    }

    func register(_ model: AppModel) {
        models.removeAll { $0.value == nil }
        models.append(WeakModel(value: model))
    }

    func unregister(_ model: AppModel) { models.removeAll { $0.value == nil || $0.value === model } }

    func notify() {
        objectWillChange.send()
        for model in workspaces { model.objectWillChange.send() }
    }

    func toggleFavorites(_ ids: Set<String>) {
        if ids.isSubset(of: favorites) { favorites.subtract(ids) } else { favorites.formUnion(ids) }
        preferences.set(favorites.sorted(), forKey: favoritesKey)
        invalidateCatalog()
        notify()
        for model in workspaces {
            model.enqueueLibraryChange(ids: [], rescan: model.location == "favorites")
        }
    }

    func invalidateCatalog() {
        catalogRead = nil
        listings.removeAll()
    }

    func catalog() async throws -> Catalog {
        if let catalogRead { return try await catalogRead.1.value }
        guard let repository else { throw SeqDeckError.message("The repository is unavailable.") }
        let favorites = favorites
        let read = Task {
            let folders = try await repository.folders()
            let counts = try await repository.folderCounts()
            let favoriteCount = favorites.isEmpty ? 0 : try await repository.records(matching: LibraryQuery(ids: favorites)).count
            return Catalog(folders: folders, counts: counts, favoriteCount: favoriteCount)
        }
        let token = UUID()
        catalogRead = (token, read)
        defer { if catalogRead?.0 == token { catalogRead = nil } }
        return try await read.value
    }

    func records(matching query: LibraryQuery) async throws -> [RecordSummary] {
        if let cached = listings.first(where: { $0.0 == query }) { return try await cached.2.value }
        guard let repository else { return [] }
        let read = Task { try await repository.records(matching: query) }
        let token = UUID()
        listings.append((query, token, read))
        defer { listings.removeAll { $0.1 == token } }
        return try await read.value
    }

    /// Nil IDs denote a folder-tree change, which can change a path in any open tab.
    func didCommit(from source: AppModel, ids: Set<String>?, rescan: Bool = true) {
        invalidateCatalog()
        for model in workspaces where model !== source { model.enqueueLibraryChange(ids: ids, rescan: rescan) }
    }

    func refreshBackupStatus() {
        guard let repository, backupRead == nil else { return }
        backupRead = Task { [weak self] in
            let latest = await Task.detached(priority: .utility) { try? repository.latestBackup() }.value
            guard let self else { return }
            self.backupRead = nil
            if self.lastBackup != latest { self.lastBackup = latest; self.notify() }
        }
    }
}

struct LibraryChangeNotice {
    /// Nil means every open repository tab may be affected.
    var ids: Set<String>?
    var rescan: Bool

    mutating func merge(ids: Set<String>?, rescan: Bool) {
        if let ids { self.ids?.formUnion(ids) } else { self.ids = nil }
        self.rescan = self.rescan || rescan
    }
}

extension LibrarySession {
    func draftBlocksTrash(_ ids: [String], from source: AppModel) -> Bool {
        if workspaces.contains(where: { model in ids.contains(where: { model.recordNotesDrafts[$0]?.dirty == true }) }) {
            source.error = "A sequence has unsaved notes. Save or discard them before moving it to Trash."
            return true
        }
        guard let owner = workspaces.first(where: {
            guard let draft = $0.dnaDraft else { return false }
            return draft.hasChanges && ids.contains(draft.recordID)
        }) else { return false }
        if owner === source { return source.dnaDraftBlocksTrash(ids) }
        source.error = "A sequence has unsaved DNA edits in another window. Save or discard those edits before moving it to Trash."
        return true
    }
}

extension AppModel {
    func enqueueLibraryChange(ids: Set<String>?, rescan: Bool) {
        if pendingLibraryChange == nil { pendingLibraryChange = LibraryChangeNotice(ids: ids, rescan: rescan) }
        else { pendingLibraryChange?.merge(ids: ids, rescan: rescan) }
        // A suspended open cannot install a pre-commit snapshot after this reload.
        if ids?.isEmpty != true { contentGeneration += 1 }
        if let activeID, ids?.contains(activeID) ?? true { annotationUndo = nil }
        scheduleLibraryChanges()
    }

    func scheduleLibraryChanges() {
        guard !busy, !library.restoring, workspaceReady, libraryChangeTask == nil, pendingLibraryChange != nil else { return }
        libraryChangeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.libraryChangeTask = nil; self.scheduleLibraryChanges() }
            while !self.busy, !self.library.restoring, !Task.isCancelled, let change = self.pendingLibraryChange {
                self.pendingLibraryChange = nil
                await self.receiveLibraryChange(change)
            }
        }
    }

    private func receiveLibraryChange(_ change: LibraryChangeNotice) async {
        guard let repository else { return }
        let affected = tabs.filter { !isScratchTab($0.id) && (change.ids?.contains($0.id) ?? true) }
        let generation = contentGeneration
        var reload: [DNARecord] = []
        do {
            for tab in affected { reload.append(try await repository.record(id: tab.id)) }
            if Task.isCancelled || library.restoring { return }
            if busy || generation != contentGeneration {
                enqueueLibraryChange(ids: change.ids, rescan: change.rescan)
                return
            }
            for record in reload {
                guard let index = tabs.firstIndex(where: { $0.id == record.id }) else { continue }
                let old = tabs[index]
                if old.summary.deletedAt != record.summary.deletedAt, dnaDraft?.recordID != record.id, recordNotesDrafts[record.id]?.dirty != true {
                    close(record.id)
                    continue
                }
                tabs[index] = record
                recordNotesDrafts[record.id]?.synchronize(with: record)
                if rebindComparison(record) { inspectionStates[record.id]?.comparisonVisible = false }
                let dnaChanged = refreshAfterDNAChange(from: old, to: record, shareSelection: false)
                if activeID == record.id { adoptDisplayedSelection() }
                if !dnaChanged, old.features != record.features, activeID == record.id,
                   motifState.visible, !motifState.query.isEmpty {
                    setMotifQuery(motifState.query, force: true)
                }
                if let draft = dnaDraft, draft.recordID == record.id,
                   record.summary.deletedAt != nil || record.sha256 != draft.baselineSHA256 ||
                   record.topology != draft.topology || record.features != draft.baselineFeatures {
                    draft.notice = "This record changed in another window. Your draft is kept, but it can’t be saved to the changed record."
                    if dnaReview?.fromDraft == true { dnaReview?.error = draft.notice }
                }
            }
            if !reload.isEmpty { canvasGeneration += 1 }
        } catch { self.error = error.localizedDescription }
        await refresh(rescanSequence: change.rescan)
        if let folderID, !folders.contains(where: { $0.id == folderID }) {
            location = "all"
            await refresh()
        }
        await refreshAnnotationUndo()
    }
}
