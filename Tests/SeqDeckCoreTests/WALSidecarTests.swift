import Foundation
import Testing
@testable import SeqDeckCore

/// A WAL-mode library is read through its `-wal` and `-shm` sidecars, which SQLite creates
/// on a connection's first read. A read-only connection cannot create them.
extension RepositoryTests {
    func sidecarsExist(_ url: URL) -> [Bool] { ["-wal", "-shm"].map { FileManager.default.fileExists(atPath: url.path + $0) } }

    /// A checkpointed library copied or restored as its main file alone, with or without a stale
    /// `-shm`, opens with every record instead of failing into Recovery Mode.
    @Test func checkpointedLibraryWithoutItsWALOpensWithEveryRecord() async throws {
        let repo = try Repository(url: databaseURL)
        let folder = try await repo.createFolder(name: "Freezer", parentID: nil)
        let ids = try await repo.importFASTA(urls: [file(">alpha\nACGTN\n>beta\nTTTT\n")], folderID: folder)
        try await repo.setTrashed(ids: [ids[1]], trashed: true)
        let checkpoint = try SQLite(path: databaseURL.path, mode: .snapshot).query("PRAGMA wal_checkpoint(TRUNCATE)")
        #expect(checkpoint.first?.int("busy") == 0)
        for keepSHM in [false, true] {
            let copy = directory.appendingPathComponent("copy-\(keepSHM)/repository.sqlite")
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: databaseURL, to: copy)
            if keepSHM { try FileManager.default.copyItem(atPath: databaseURL.path + "-shm", toPath: copy.path + "-shm") }
            #expect(sidecarsExist(copy) == [false, keepSHM])
            let bytes = try Data(contentsOf: copy)
            if !keepSHM {
                // The defect's precondition: the linked SQLite cannot read this file read-only.
                #expect(throws: (any Error).self) { try SQLite(path: copy.path, mode: .readOnly).query("SELECT count(*) FROM records") }
            }
            do {
                let opened = try Repository(url: copy)
                #expect(sidecarsExist(copy) == [true, true])
                #expect(try await opened.records(folderID: folder).map(\.id) == [ids[0]])
                #expect(try await opened.records(trash: true).map(\.id) == [ids[1]])
                #expect(try await opened.record(id: ids[0]).bases == "ACGTN")
                #expect(try await opened.integrityCheck() == "ok")
                #expect(try Data(contentsOf: copy) == bytes, "opening does not write the database file")
                #expect(!FileManager.default.fileExists(atPath: opened.backupDirectory.path), "no migration ran")
            }
            #expect(try await Repository(url: copy).records(trash: true).map(\.id) == [ids[1]])
        }
    }

    /// A library just switched to WAL (new, or installed by unopened recovery) has its sidecars
    /// before it is returned, so a process ending right then leaves a library the next launch's
    /// read-only probe can open.
    @Test func newAndRecoveredLibrariesHaveTheirSidecarsWhenReturned() async throws {
        let fresh = try Repository(url: databaseURL)
        #expect(sidecarsExist(databaseURL) == [true, true])
        let ids = try await fresh.importFASTA(urls: [file(">safe\nACGT\n")], folderID: nil)
        let backup = try await fresh.backup()
        let damaged = directory.appendingPathComponent("library/repository.sqlite")
        try FileManager.default.createDirectory(at: damaged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("damaged".utf8).write(to: damaged)
        let (recovered, evidence) = try Repository.recoverUnopened(at: damaged, from: backup)
        #expect(evidence != nil)
        #expect(sidecarsExist(damaged) == [true, true])
        // These are the files a relaunch would find if the process ended now.
        let probe = try SQLite(path: damaged.path, mode: .readOnly)
        #expect(try probe.query("SELECT id FROM records").map { $0.string("id") } == ids)
        #expect(try await Repository(url: damaged).record(id: ids[0]).bases == "ACGT")
        #expect(try await recovered.record(id: ids[0]).bases == "ACGT")
    }

    /// The read-write fallback never creates a database file, and refuses changes.
    @Test func probeFallbackNeverCreatesOrChangesADatabase() throws {
        let missing = directory.appendingPathComponent("missing/repository.sqlite")
        try FileManager.default.createDirectory(at: missing.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try SQLite.probe(path: missing.path) }
        #expect(throws: (any Error).self) { try SQLite(path: missing.path, mode: .readExisting) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: missing.deletingLastPathComponent().path).isEmpty)
        _ = try Repository(url: databaseURL)
        let existing = try SQLite(path: databaseURL.path, mode: .readExisting)
        #expect(throws: (any Error).self) { try existing.execute("CREATE TABLE intruder(x)") }
        #expect(throws: (any Error).self) { try existing.execute("PRAGMA user_version = 9") }
        #expect(try existing.query("PRAGMA user_version")[0].int("user_version") == Repository.schemaVersion)
    }
}

extension RepositoryTests {
    /// An unversioned WAL-mode file is an older library whose content lived in a `-wal` that is
    /// now gone (older builds switched to WAL before creating their schema). The read-write probe
    /// fallback can open it, but it is refused, unchanged, rather than initialized as a new library.
    @Test func unversionedWALFileWithoutItsWALIsNotReset() throws {
        _ = try Repository(url: databaseURL) // supplies a real, stale -shm for the second case
        for keepSHM in [false, true] {
            let lost = directory.appendingPathComponent("lost-wal-\(keepSHM)/repository.sqlite")
            try FileManager.default.createDirectory(at: lost.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                let old = try SQLite(path: lost.path, mode: .repository)
                _ = try old.query("SELECT count(*) FROM sqlite_master")
            }
            for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: lost.path + suffix) }
            if keepSHM { try FileManager.default.copyItem(atPath: databaseURL.path + "-shm", toPath: lost.path + "-shm") }
            #expect(Repository.headerIsWAL(lost) && Repository.fileSize(lost) > 0)
            #expect(sidecarsExist(lost) == [false, keepSHM])
            let before = try Data(contentsOf: lost)
            do { _ = try Repository(url: lost); Issue.record("An unversioned WAL-mode file was initialized") }
            catch { #expect(error.localizedDescription.contains("-wal file, which held its content, is missing")) }
            #expect(try Data(contentsOf: lost) == before, "the file was not changed")
            #expect(!FileManager.default.fileExists(atPath: lost.deletingLastPathComponent().appendingPathComponent("Backups").path))
        }
    }

    /// A zero-length database file beside its `-wal` is treated as missing: opening it would make
    /// SQLite delete the WAL. Without sidecars an empty file still becomes a new library.
    @Test func zeroLengthDatabaseBesideItsWALIsNotOpened() async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importFASTA(urls: [file(">kept only in the WAL\nACGT\n")], folderID: nil)
        let truncated = directory.appendingPathComponent("truncated/repository.sqlite")
        try FileManager.default.createDirectory(at: truncated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: truncated)
        try FileManager.default.copyItem(atPath: databaseURL.path + "-wal", toPath: truncated.path + "-wal")
        let wal = try Data(contentsOf: URL(fileURLWithPath: truncated.path + "-wal"))
        #expect(!wal.isEmpty)
        do { _ = try Repository(url: truncated); Issue.record("A zero-length database beside its WAL was opened") }
        catch { #expect(error.localizedDescription.contains("missing or empty")) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: truncated.path + "-wal")) == wal)
        #expect(Repository.fileSize(truncated) == 0)

        // Through a symbolic link SQLite uses the target's sidecars, so the checks look there too.
        let linked = directory.appendingPathComponent("linked/repository.sqlite")
        try FileManager.default.createDirectory(at: linked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: truncated)
        do { _ = try Repository(url: linked); Issue.record("A link to a zero-length database beside its WAL was opened") }
        catch { #expect(error.localizedDescription.contains("missing or empty")) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: truncated.path + "-wal")) == wal)

        let empty = directory.appendingPathComponent("empty/repository.sqlite")
        try FileManager.default.createDirectory(at: empty.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: empty)
        #expect(try await Repository(url: empty).records(folderID: nil).isEmpty)
    }

    /// A database path that is a symbolic link leading nowhere is refused, whether or not the
    /// missing destination's folder holds sidecars: SQLite would follow the link, create the
    /// destination and use that folder's sidecars, deleting a WAL left there.
    @Test func databaseLinkThatLeadsNowhereIsRefused() async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importFASTA(urls: [file(">kept only in the WAL\nACGT\n")], folderID: nil)
        let manager = FileManager.default
        for (name, hops, kept) in [("orphan", 1, ["-wal", "-shm"]), ("bare", 1, []), ("chain", 2, ["-wal"])] {
            let missing = directory.appendingPathComponent("\(name)-destination/repository.sqlite")
            try manager.createDirectory(at: missing.deletingLastPathComponent(), withIntermediateDirectories: true)
            for suffix in kept { try manager.copyItem(atPath: databaseURL.path + suffix, toPath: missing.path + suffix) }
            let before = try kept.map { try Data(contentsOf: URL(fileURLWithPath: missing.path + $0)) }
            #expect(before.allSatisfy { !$0.isEmpty })
            // Each link leads to the one before it; the first leads to the missing database.
            var links = [missing]
            for hop in 1...hops {
                let link = directory.appendingPathComponent("\(name)-link\(hop)/repository.sqlite")
                try manager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.createSymbolicLink(at: link, withDestinationURL: links.last!)
                links.append(link)
            }
            do { _ = try Repository(url: links.last!); Issue.record("A library was created through a link that leads nowhere (\(name))") }
            catch { #expect(error.localizedDescription.contains("is a symbolic link to \(links[hops - 1].path), which is missing or can't be reached")) }
            #expect(!manager.fileExists(atPath: missing.path), "the destination was not created")
            #expect(try kept.map { try Data(contentsOf: URL(fileURLWithPath: missing.path + $0)) } == before)
            #expect(try manager.contentsOfDirectory(atPath: missing.deletingLastPathComponent().path).sorted()
                    == kept.map { "repository.sqlite" + $0 }.sorted())
            for (link, destination) in zip(links.dropFirst(), links) {
                #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == destination.path)
                #expect(try manager.contentsOfDirectory(atPath: link.deletingLastPathComponent().path) == ["repository.sqlite"])
            }
        }
    }

    /// A `-wal` or `-shm` left without its database is never replaced by a new library; creating
    /// one would make SQLite delete the WAL, and with it every change not yet checkpointed.
    @Test func sidecarsWithoutTheirDatabaseAreNotReplacedByANewLibrary() async throws {
        let repo = try Repository(url: databaseURL)
        _ = try await repo.importFASTA(urls: [file(">kept only in the WAL\nACGT\n")], folderID: nil)
        for kept in [["-wal", "-shm"], ["-wal"], ["-shm"]] {
            let orphan = directory.appendingPathComponent("orphan\(kept.joined())/repository.sqlite")
            try FileManager.default.createDirectory(at: orphan.deletingLastPathComponent(), withIntermediateDirectories: true)
            for suffix in kept { try FileManager.default.copyItem(atPath: databaseURL.path + suffix, toPath: orphan.path + suffix) }
            let before = try kept.map { try Data(contentsOf: URL(fileURLWithPath: orphan.path + $0)) }
            #expect(before.allSatisfy { !$0.isEmpty })
            do { _ = try Repository(url: orphan); Issue.record("A library was created beside \(kept)") }
            catch { #expect(error.localizedDescription.contains("repository file is missing")) }
            #expect(try kept.map { try Data(contentsOf: URL(fileURLWithPath: orphan.path + $0)) } == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: orphan.deletingLastPathComponent().path).sorted()
                    == kept.map { "repository.sqlite" + $0 }.sorted())
        }
    }
}

/// Unopened recovery of a database path that is a symbolic link keeps, as evidence, the link
/// entry and independent copies of the bytes SQLite used through it: the destination database
/// and the `-wal` and `-shm` beside that destination.
extension RepositoryTests {
    static let trioSuffixes = ["", "-wal", "-shm"]

    /// A recoverable backup, and a damaged library whose database path is an absolute link to a
    /// file of the same name in another folder, with distinct bytes in the destination's files
    /// and in stray sidecars beside the link.
    func linkedDamagedLibrary(_ name: String) async throws -> (link: URL, store: URL, backup: URL, id: String, trio: [Data], strays: [Data]) {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">safe\nACGT\n")], folderID: nil)[0]
        let backup = try await repo.backup()
        let store = directory.appendingPathComponent("\(name)-store/repository.sqlite")
        let link = directory.appendingPathComponent("\(name)-library/repository.sqlite")
        for url in [store, link] { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        let trio = Self.trioSuffixes.map { Data("damaged destination\($0)".utf8) }
        for (suffix, bytes) in zip(Self.trioSuffixes, trio) { try bytes.write(to: URL(fileURLWithPath: store.path + suffix)) }
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: store.path)
        let strays = ["-wal", "-shm"].map { Data("stray beside the link\($0)".utf8) }
        for (suffix, bytes) in zip(["-wal", "-shm"], strays) { try bytes.write(to: URL(fileURLWithPath: link.path + suffix)) }
        return (link, store, backup, id, trio, strays)
    }

    func fileBytes(_ path: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }
    /// The entry's own type; a link is not followed.
    func entryType(_ path: String) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }
    func damagedEvidence(beside link: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: link.deletingLastPathComponent().appendingPathComponent("Backups").path)) ?? [])
            .filter { $0.hasPrefix("SeqDeck-damaged-") }
    }

    /// The evidence keeps the destination's bytes and sidecars apart from the link entry and the
    /// strays beside it, and still reads them after the destination moves. The snapshot is
    /// installed at the requested path, replacing the link, and the destination is not touched.
    @Test func unopenedRecoveryThroughALinkKeepsTheDestinationBytes() async throws {
        let manager = FileManager.default
        let (link, store, backup, id, trio, strays) = try await linkedDamagedLibrary("absolute")
        let (recovered, evidence) = try Repository.recoverUnopened(at: link, from: backup)
        #expect(try await recovered.record(id: id).bases == "ACGT")
        #expect(entryType(link.path) == .typeRegular)
        #expect(try Self.trioSuffixes.map { try fileBytes(store.path + $0) } == trio)
        guard let evidence else { Issue.record("No evidence was kept"); return }
        let names = Self.trioSuffixes.map { "repository.sqlite" + $0 }
        #expect(try manager.contentsOfDirectory(atPath: evidence.path).sorted() == ["destination", "link"])
        let destination = evidence.appendingPathComponent("destination").path, saved = evidence.appendingPathComponent("link").path
        #expect((try? manager.contentsOfDirectory(atPath: destination).sorted()) == names.sorted())
        #expect((try? manager.contentsOfDirectory(atPath: saved).sorted()) == names.sorted())
        #expect(names.map { entryType(destination + "/" + $0) } == Array(repeating: .typeRegular, count: 3))
        #expect(names.map { entryType(saved + "/" + $0) } == [.typeSymbolicLink, .typeRegular, .typeRegular])
        #expect((try? manager.destinationOfSymbolicLink(atPath: saved + "/repository.sqlite")) == store.path)
        #expect((try? names.dropFirst().map { try fileBytes(saved + "/" + $0) }) == strays)
        try manager.moveItem(at: store.deletingLastPathComponent(), to: directory.appendingPathComponent("absolute-moved"))
        #expect((try? names.map { try fileBytes(destination + "/" + $0) }) == trio)
        // Overwritten in place, as a shared or hard-linked file would show.
        let moved = directory.appendingPathComponent("absolute-moved/repository.sqlite").path
        for suffix in Self.trioSuffixes { try Data("overwritten".utf8).write(to: URL(fileURLWithPath: moved + suffix)) }
        #expect((try? names.map { try fileBytes(destination + "/" + $0) }) == trio)
    }

    /// Through a relative chain of differently named links, the evidence holds the final
    /// destination's database and the sidecars beside it, not an intermediate link's. Sidecars
    /// that are themselves links are copied as regular files with the bytes they lead to.
    @Test func unopenedRecoveryThroughARelativeChainKeepsTheFinalDestination() async throws {
        let manager = FileManager.default
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">safe\nACGT\n")], folderID: nil)[0]
        let backup = try await repo.backup()
        for folder in ["lib", "hop", "store", "elsewhere"] {
            try manager.createDirectory(at: directory.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let link = directory.appendingPathComponent("lib/repository.sqlite"), real = directory.path + "/store/real.sqlite"
        try Data("damaged real".utf8).write(to: URL(fileURLWithPath: real))
        try Data("damaged real wal".utf8).write(to: URL(fileURLWithPath: real + "-wal"))
        try Data("shm behind a link".utf8).write(to: directory.appendingPathComponent("elsewhere/shm"))
        try manager.createSymbolicLink(atPath: real + "-shm", withDestinationPath: "../elsewhere/shm")
        try Data("intermediate wal".utf8).write(to: directory.appendingPathComponent("hop/middle.sqlite-wal"))
        try manager.createSymbolicLink(atPath: directory.path + "/hop/middle.sqlite", withDestinationPath: "../store/real.sqlite")
        try manager.createSymbolicLink(atPath: link.path, withDestinationPath: "../hop/middle.sqlite")
        try Data("stray wal behind a link".utf8).write(to: directory.appendingPathComponent("elsewhere/wal"))
        try manager.createSymbolicLink(atPath: link.path + "-wal", withDestinationPath: "../elsewhere/wal")
        let (recovered, evidence) = try Repository.recoverUnopened(at: link, from: backup)
        #expect(try await recovered.record(id: id).bases == "ACGT")
        #expect(try fileBytes(real) == Data("damaged real".utf8))
        guard let evidence else { Issue.record("No evidence was kept"); return }
        let destination = evidence.appendingPathComponent("destination").path, saved = evidence.appendingPathComponent("link").path
        #expect((try? manager.contentsOfDirectory(atPath: destination).sorted()) == ["real.sqlite", "real.sqlite-shm", "real.sqlite-wal"])
        for (name, contents) in [("real.sqlite", "damaged real"), ("real.sqlite-wal", "damaged real wal"), ("real.sqlite-shm", "shm behind a link")] {
            #expect(entryType(destination + "/" + name) == .typeRegular)
            #expect((try? fileBytes(destination + "/" + name)) == Data(contents.utf8))
        }
        #expect((try? manager.contentsOfDirectory(atPath: saved).sorted()) == ["repository.sqlite", "repository.sqlite-wal"])
        #expect(entryType(saved + "/repository.sqlite") == .typeSymbolicLink)
        #expect((try? manager.destinationOfSymbolicLink(atPath: saved + "/repository.sqlite")) == "../hop/middle.sqlite")
        #expect(entryType(saved + "/repository.sqlite-wal") == .typeRegular)
        #expect((try? fileBytes(saved + "/repository.sqlite-wal")) == Data("stray wal behind a link".utf8))
    }

    /// A database link that leads nowhere, or only back to itself, is refused, naming both paths,
    /// before any evidence directory is created or the link is moved.
    @Test func unopenedRecoveryRefusesALinkThatLeadsNowhere() async throws {
        let manager = FileManager.default
        let backup = try await Repository(url: databaseURL).backup()
        let missing = directory.appendingPathComponent("missing/repository.sqlite").path
        let loop = directory.appendingPathComponent("loop/repository.sqlite").path
        for (name, text, destination) in [("dangling", missing, missing), ("loop", "repository.sqlite", loop)] {
            let link = directory.appendingPathComponent("\(name)/repository.sqlite")
            try manager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createSymbolicLink(atPath: link.path, withDestinationPath: text)
            do { _ = try Repository.recoverUnopened(at: link, from: backup); Issue.record("Recovered through a link that leads nowhere (\(name))") }
            catch {
                #expect(error.localizedDescription.contains("The repository file at \(link.path) is a symbolic link to \(destination)"))
                #expect(error.localizedDescription.contains("nothing was changed"))
            }
            #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == text)
            #expect(try manager.contentsOfDirectory(atPath: link.deletingLastPathComponent().path) == ["repository.sqlite"])
            #expect(damagedEvidence(beside: link).isEmpty)
        }
    }

    /// The longest link chain the system resolves is recovered through, but the same chain behind a
    /// folder link exceeds the kernel's limit, which SQLite's own open obeys, and is refused before the
    /// stray beside it moves. (Links in the temporary folder's own path, such as /var, count too.)
    @Test func unopenedRecoveryRefusesALinkChainBeyondTheKernelLimit() async throws {
        let manager = FileManager.default
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">safe\nACGT\n")], folderID: nil)[0]
        let backup = try await repo.backup()
        for folder in ["lib", "hops", "store"] {
            try manager.createDirectory(at: directory.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let real = directory.path + "/store/real.sqlite"
        try Data("damaged real".utf8).write(to: URL(fileURLWithPath: real))
        // hops/l1 -> hops/l2 -> … -> hops/l40 -> store/real.sqlite
        try manager.createSymbolicLink(atPath: directory.path + "/hops/l40", withDestinationPath: "../store/real.sqlite")
        for hop in (1...39).reversed() {
            try manager.createSymbolicLink(atPath: directory.path + "/hops/l\(hop)", withDestinationPath: "l\(hop + 1)")
        }
        let link = directory.appendingPathComponent("lib/repository.sqlite")
        try manager.createSymbolicLink(atPath: directory.path + "/folder", withDestinationPath: "lib")
        let behindFolder = directory.appendingPathComponent("folder/repository.sqlite")
        var info = stat()
        for hop in 1...40 {
            try? manager.removeItem(at: link)
            try manager.createSymbolicLink(atPath: link.path, withDestinationPath: "../hops/l\(hop)")
            if stat(link.path, &info) == 0 { break }
        }
        let text = try manager.destinationOfSymbolicLink(atPath: link.path)
        try #require(stat(link.path, &info) == 0, "the system resolves the chain directly")
        try #require(stat(behindFolder.path, &info) != 0 && errno == ELOOP, "one folder link more exceeds the limit")
        try Data("stray".utf8).write(to: URL(fileURLWithPath: link.path + "-wal"))
        do { _ = try Repository.recoverUnopened(at: behindFolder, from: backup); Issue.record("Recovered past the link limit") }
        catch { #expect(error.localizedDescription.contains("nothing was changed")) }
        #expect(try manager.contentsOfDirectory(atPath: link.deletingLastPathComponent().path).sorted() == ["repository.sqlite", "repository.sqlite-wal"])
        #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == text)
        #expect(try fileBytes(link.path + "-wal") == Data("stray".utf8))
        let (recovered, evidence) = try Repository.recoverUnopened(at: link, from: backup)
        #expect(try await recovered.record(id: id).bases == "ACGT")
        #expect((try? fileBytes((evidence?.path ?? "") + "/destination/real.sqlite")) == Data("damaged real".utf8))
    }

    /// A database path whose own entry cannot be checked (here an unsearchable folder; a read error
    /// would do the same) is refused rather than treated as missing or unlinked.
    @Test func unopenedRecoveryRefusesADatabasePathItCannotCheck() async throws {
        let manager = FileManager.default
        let backup = try await Repository(url: databaseURL).backup()
        let folder = directory.appendingPathComponent("closed")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let damaged = folder.appendingPathComponent("repository.sqlite")
        try Data("damaged".utf8).write(to: damaged)
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        var info = stat()
        try #require(lstat(damaged.path, &info) != 0 && errno == EACCES, "this process cannot search a mode-000 folder")
        do { _ = try Repository.recoverUnopened(at: damaged, from: backup); Issue.record("Recovered a path it could not check") }
        catch { #expect(error.localizedDescription.contains("could not be checked")) }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(try manager.contentsOfDirectory(atPath: folder.path) == ["repository.sqlite"])
        #expect(try fileBytes(damaged.path) == Data("damaged".utf8))
    }

    /// A destination `-wal` this process cannot read stops recovery before the link or the
    /// strays beside it are moved, and nothing at the destination changes.
    @Test func unopenedRecoveryRefusesAnUnreadableDestinationWAL() async throws {
        let manager = FileManager.default
        let (link, store, backup, _, trio, strays) = try await linkedDamagedLibrary("unreadable")
        let wal = store.path + "-wal"
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: wal)
        defer { try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: wal) }
        #expect(throws: (any Error).self, "this process cannot read a mode-000 file") { try FileHandle(forReadingFrom: URL(fileURLWithPath: wal)) }
        do { _ = try Repository.recoverUnopened(at: link, from: backup); Issue.record("Recovered past an unreadable destination -wal") }
        catch { #expect(error.localizedDescription.contains("could not be copied safely; restore was stopped")) }
        #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == store.path)
        #expect(try ["-wal", "-shm"].map { try fileBytes(link.path + $0) } == strays)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: wal)
        #expect(try Self.trioSuffixes.map { try fileBytes(store.path + $0) } == trio)
    }

    /// A destination `-shm` that is a FIFO is refused before anything opens it, which could block.
    @Test func unopenedRecoveryRefusesADestinationSidecarThatIsNotARegularFile() async throws {
        let manager = FileManager.default
        let (link, store, backup, _, trio, strays) = try await linkedDamagedLibrary("fifo")
        try manager.removeItem(atPath: store.path + "-shm")
        #expect(mkfifo(store.path + "-shm", 0o600) == 0)
        do { _ = try Repository.recoverUnopened(at: link, from: backup); Issue.record("Recovered past a FIFO beside the destination") }
        catch { #expect(error.localizedDescription.contains("could not be copied safely; restore was stopped")) }
        #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == store.path)
        #expect(try ["-wal", "-shm"].map { try fileBytes(link.path + $0) } == strays)
        #expect(try ["", "-wal"].map { try fileBytes(store.path + $0) } == Array(trio.prefix(2)))
        var info = stat()
        #expect(lstat(store.path + "-shm", &info) == 0 && info.st_mode & S_IFMT == S_IFIFO)
    }
}
