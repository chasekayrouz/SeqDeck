import Foundation
import Darwin

public struct LibraryExportOptions: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// The current version as GenBank (`.gb`).
    public static let currentGenBank = LibraryExportOptions(rawValue: 1)
    /// The retained import file, byte for byte. Records imported together share one copy per folder.
    public static let originalSources = LibraryExportOptions(rawValue: 2)
    /// The current DNA as FASTA (`.fasta`), named by the current record name.
    public static let fasta = LibraryExportOptions(rawValue: 4)
}

/// `manifest.json`, written last; its presence marks a complete export.
public struct LibraryExportManifest: Codable, Equatable, Sendable {
    public struct File: Codable, Equatable, Sendable {
        public let kind: String // genbank, fasta or original
        public let path: String // relative to the export folder, "/"-separated
        public let sha256: String // of the bytes written
        public let bytes: Int
    }
    public struct Record: Codable, Equatable, Sendable {
        public let recordID: String
        public let name: String
        public let folderID: String?
        public let folderPath: String // library path, e.g. "Plasmids / Freezer A"
        public let trashed: Bool
        public let versionID: String
        public let topology: String
        public let length: Int
        public let dnaSHA256: String
        public let files: [File]
        /// Formats that could not be written for this record; the others were.
        public let problems: [String]
    }
    public let format: String
    public let version: Int
    public let exportedAt: String
    public let folderID: String?
    public let includeSubfolders: Bool
    public let includeTrash: Bool
    public let records: [Record]
}

public struct LibraryExportResult: Sendable {
    public let directory: URL
    public let manifest: LibraryExportManifest
    public var problems: [String] { manifest.records.flatMap { record in record.problems.map { "‘\(record.name)’: \($0)" } } }
}

public enum LibraryExport {
    public static let manifestName = "manifest.json"
    static let markerName = "SeqDeck export incomplete.txt"

    /// Validates the manifest and every distinct file it names. Shared descriptors
    /// must agree; relative paths and resolved symlinks must stay inside the export.
    /// With `expected` (the manifest an export just returned), a manifest rewritten
    /// since, such as one listing fewer records, is a problem rather than a pass.
    public static func verify(_ directory: URL, expecting expected: LibraryExportManifest? = nil) throws -> [String] {
        guard directory.isFileURL else { throw SeqDeckError.message("Choose a folder on this Mac.") }
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        func contained(_ path: String) throws -> URL {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }), !path.contains("\0") else {
                throw SeqDeckError.message("Invalid export path: \(path)")
            }
            let url = root.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
            guard url.path.hasPrefix(prefix) else {
                throw SeqDeckError.message("Export path leaves the export folder: \(path)")
            }
            return url
        }
        let manifest = try JSONDecoder().decode(LibraryExportManifest.self, from: Data(contentsOf: contained(manifestName)))
        guard manifest.format == "SeqDeck library export", manifest.version == 1 else {
            throw SeqDeckError.message("Unsupported SeqDeck export manifest format or version.")
        }
        if let expected, manifest != expected { return ["\(manifestName) no longer matches the export SeqDeck wrote."] }
        var problems = [String](), descriptors = [String: (file: LibraryExportManifest.File, url: URL)]()
        for record in manifest.records {
            try Task.checkCancellation()
            for file in record.files {
                guard ["genbank", "fasta", "original"].contains(file.kind), file.bytes >= 0,
                      file.sha256.utf8.count == 64, file.sha256.utf8.allSatisfy({ "0123456789abcdef".utf8.contains($0) }) else {
                    problems.append("Invalid file descriptor: \(file.path)"); continue
                }
                let url = try contained(file.path), name = key(url.path)
                if let previous = descriptors[name] {
                    if previous.file != file { problems.append("Conflicting file descriptors: \(file.path)") }
                } else { descriptors[name] = (file, url) }
            }
        }
        // Validate every descriptor before opening data files. A repeated original
        // is read once only after all records agree about its bytes and checksum.
        guard problems.isEmpty else { return problems }
        for (file, url) in descriptors.values.sorted(by: { $0.file.path < $1.file.path }) {
            try Task.checkCancellation()
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = FileManager.default.contents(atPath: url.path) else {
                problems.append("Missing or unreadable \(file.path)"); continue
            }
            if data.count != file.bytes || Repository.digest(data) != file.sha256 { problems.append("Changed \(file.path)") }
        }
        return problems
    }

    /// One physical TSV row per exported file. JSON retains the original text;
    /// TSV escapes backslash, tab, carriage return and newline reversibly.
    static func tsvField(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\t", with: "\\t")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// A filesystem-safe, nonempty single path component (no `/` or `:`, no leading dot).
    static func safeName(_ name: String) -> String {
        var result = name.precomposedStringWithCanonicalMapping.unicodeScalars.map { scalar -> String in
            scalar == "/" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) ? "-" : String(scalar)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix(".") { result = "_" + result.dropFirst() }
        while result.utf8.count > 150 { result.removeLast() }
        result = result.trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? "Untitled" : result
    }

    /// Default macOS volumes compare names case- and normalization-insensitively.
    static func key(_ name: String) -> String { name.decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil) }

    /// Names for items in one directory. Duplicate names all get a short ID suffix, so
    /// no item silently takes the plain name; `used` holds names already taken there.
    static func disambiguate(_ items: [(id: String, name: String)], used: inout Set<String>) -> [String: String] {
        var counts = [String: Int]()
        for item in items { counts[key(safeName(item.name)), default: 0] += 1 }
        var result = [String: String]()
        for item in items {
            let base = safeName(item.name)
            var name = counts[key(base)]! > 1 || used.contains(key(base)) ? "\(base) (\(item.id.prefix(8)))" : base
            var attempt = 2
            while used.contains(key(name)) { name = "\(base) (\(item.id.prefix(8)) \(attempt))"; attempt += 1 }
            used.insert(key(name)); result[item.id] = name
        }
        return result
    }

    /// A name unused in its directory: `stem.ext`, then `stem 2.ext`, ...
    static func unique(_ stem: String, _ ext: String, used: inout Set<String>) -> String {
        var name = stem + ext, attempt = 2
        while used.contains(key(name)) { name = "\(stem) \(attempt)\(ext)"; attempt += 1 }
        used.insert(key(name))
        return name
    }

    /// Writes beside the destination and publishes with an exclusive rename, so a
    /// file is either complete or absent and an existing file is never replaced.
    static func publish(_ bytes: Data, to destination: URL) throws {
        try Task.checkCancellation()
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".seqdeck-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try bytes.write(to: staging, options: .withoutOverwriting)
        try Task.checkCancellation()
        let result = staging.path.withCString { from in destination.path.withCString { to in renamex_np(from, to, UInt32(RENAME_EXCL)) } }
        guard result == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: destination.path])
        }
    }
}

/// Files and folders created by one export run, removed again if the run fails.
final class ExportRun {
    let root: URL
    var files = [URL](), directories = [URL]()
    var createdRoot = false
    init(root: URL) { self.root = root }

    func directory(_ components: [String]) throws -> URL {
        var url = root
        for component in components {
            url = url.appendingPathComponent(component, isDirectory: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                directories.append(url)
            }
        }
        return url
    }

    func write(_ bytes: Data, _ name: String, in components: [String]) throws -> String {
        let url = try directory(components).appendingPathComponent(name)
        try LibraryExport.publish(bytes, to: url)
        files.append(url)
        return (components + [name]).joined(separator: "/")
    }

    /// Removes only what this run created; folders only when empty. The marker stays
    /// if anything could not be removed.
    func rollback(marker: URL) {
        var clean = true
        for file in files.reversed() where (try? FileManager.default.removeItem(at: file)) == nil { clean = false }
        for directory in directories.reversed() where rmdir(directory.path) != 0 { clean = false }
        guard clean else { return }
        try? FileManager.default.removeItem(at: marker)
        if createdRoot { rmdir(root.path) }
    }
}

extension Repository {
    /// Current versions as one multi-record GenBank file, in the given order, from one read snapshot.
    public func genbank(ids: [String]) throws -> Data {
        guard !ids.isEmpty else { throw SeqDeckError.message("Select at least one sequence to export.") }
        return try db.readSnapshot {
            var output = Data()
            for id in ids {
                let current = try record(id: id)
                do { output.append(try GenBankExport.encode(current, identity: genBankIdentity(for: current))) }
                catch { throw SeqDeckError.message("‘\(current.summary.name)’: \(error.localizedDescription)") }
            }
            return output
        }
    }

    /// Exports a folder (or the library root) into a new or empty folder, mirroring
    /// library folders with filesystem-safe, disambiguated names, plus `manifest.json`
    /// and `manifest.tsv`. `folderID` nil with `includeSubfolders` exports everything;
    /// without, only root-level records. Trashed records go under `Trash/` when requested.
    /// Reads one snapshot and never modifies the repository. A record whose GenBank or
    /// original source cannot be written is listed with the problem; its other formats
    /// are still written. Any I/O failure or cancellation removes what this run wrote.
    /// `progress` receives (records written, records to write) on the actor.
    @discardableResult
    public func exportLibrary(folderID: String?, includeSubfolders: Bool, to destination: URL, options: LibraryExportOptions,
                              includeTrash: Bool = false, protecting protectedDirectory: URL,
                              progress: (@Sendable (Int, Int) -> Void)? = nil) throws -> LibraryExportResult {
        guard !options.isEmpty else { throw SeqDeckError.message("Choose at least one export format.") }
        try Task.checkCancellation()
        let fm = FileManager.default
        let run = try exportRoot(destination, protecting: protectedDirectory)
        let root = run.root
        let marker = root.appendingPathComponent(LibraryExport.markerName)
        do {
            try LibraryExport.publish(Data("This SeqDeck export did not finish. A complete export contains \(LibraryExport.manifestName).\n".utf8), to: marker)
            let manifest = try db.readSnapshot {
                try writeExport(run, folderID: folderID, includeSubfolders: includeSubfolders, options: options, includeTrash: includeTrash, progress: progress)
            }
            // A leftover marker beside a complete manifest is harmless; never undo a finished export for it.
            try? fm.removeItem(at: marker)
            return LibraryExportResult(directory: root, manifest: manifest)
        } catch {
            run.rollback(marker: marker)
            throw error
        }
    }

    /// A new or empty export folder outside the library folder, its backups and the
    /// protected folder (including through a symbolic link). Creates it when missing.
    func exportRoot(_ destination: URL, protecting protectedDirectory: URL) throws -> ExportRun {
        let fm = FileManager.default
        let root = destination.standardizedFileURL
        for protected in [protectedDirectory, databaseURL.deletingLastPathComponent(), backupDirectory] {
            try SafeExport.validate(root, protectedDirectory: protected)
            try SafeExport.validate(root.resolvingSymlinksInPath(), protectedDirectory: protected)
        }
        let run = ExportRun(root: root)
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: root.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue, try fm.contentsOfDirectory(atPath: root.path).allSatisfy({ $0 == ".DS_Store" }) else {
                throw SeqDeckError.message("Choose a new or empty folder. SeqDeck does not overwrite existing files.")
            }
        } else {
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            run.createdRoot = true
        }
        return run
    }

    private func writeExport(_ run: ExportRun, folderID: String?, includeSubfolders: Bool, options: LibraryExportOptions,
                             includeTrash: Bool, progress: (@Sendable (Int, Int) -> Void)?) throws -> LibraryExportManifest {
        let folders = try self.folders()
        if let folderID, !folders.contains(where: { $0.id == folderID }) { throw SeqDeckError.message("The selected folder no longer exists.") }
        // Folders below the export root, named per directory (the root reserves its manifest and Trash names).
        let children = Dictionary(grouping: folders, by: \.parentID)
        var directories = [String: [String]](), usedNames = [String: Set<String>]()
        usedNames[""] = Set(([LibraryExport.manifestName, "manifest.tsv", LibraryExport.markerName] + (includeTrash ? ["Trash"] : [])).map(LibraryExport.key))
        if let folderID { directories[folderID] = [] }
        var pending: [(parent: String?, path: [String])] = includeSubfolders ? [(folderID, [])] : []
        while let next = pending.popLast() {
            try Task.checkCancellation()
            let (parent, path) = next
            let siblings = (children[parent] ?? []).sorted { ($0.name, $0.id) < ($1.name, $1.id) }
            var used = usedNames[path.joined(separator: "/")] ?? []
            let names = LibraryExport.disambiguate(siblings.map { ($0.id, $0.name) }, used: &used)
            usedNames[path.joined(separator: "/")] = used
            for folder in siblings {
                directories[folder.id] = path + [names[folder.id]!]
                pending.append((folder.id, path + [names[folder.id]!]))
                _ = try run.directory(path + [names[folder.id]!])
            }
        }
        func directory(_ summary: RecordSummary) -> [String] {
            let path = summary.folderID.flatMap { directories[$0] } ?? []
            return summary.deletedAt == nil ? path : ["Trash"] + path
        }
        let query = LibraryQuery(folderID: folderID, rootOnly: folderID == nil && !includeSubfolders, includeSubfolders: includeSubfolders)
        var summaries = try records(matching: query)
        if includeTrash {
            var trash = query; trash.trash = true
            summaries += try records(matching: trash)
        }
        // Trash folders are created on demand; reserve their names before any file is named.
        for summary in summaries where summary.deletedAt != nil {
            let components = directory(summary)
            for index in components.indices.dropFirst() {
                usedNames[components[..<index].joined(separator: "/"), default: []].insert(LibraryExport.key(components[index]))
            }
        }
        // Duplicate record names in one directory share no stem; file names are then made unique there.
        var stems = [String: String]()
        for members in Dictionary(grouping: summaries, by: { directory($0).joined(separator: "/") }).values {
            var taken = Set<String>()
            stems.merge(LibraryExport.disambiguate(members.map { ($0.id, $0.name) }, used: &taken)) { a, _ in a }
        }
        var entries = [LibraryExportManifest.Record]()
        var originals = [String: LibraryExportManifest.File]() // directory + import ID
        let ordered = summaries.sorted { (directory($0).joined(separator: "/"), stems[$0.id]!) < (directory($1).joined(separator: "/"), stems[$1.id]!) }
        for (index, summary) in ordered.enumerated() {
            try Task.checkCancellation()
            progress?(index, ordered.count)
            try Task.checkCancellation()
            let record = try record(id: summary.id)
            let components = directory(summary), path = components.joined(separator: "/"), stem = stems[summary.id]!
            var files = [LibraryExportManifest.File](), problems = [String]()
            func write(_ bytes: Data, kind: String, stem: String, ext: String) throws -> LibraryExportManifest.File {
                var used = usedNames[path] ?? []
                let name = LibraryExport.unique(stem, ext, used: &used)
                usedNames[path] = used
                return LibraryExportManifest.File(kind: kind, path: try run.write(bytes, name, in: components),
                                                  sha256: Repository.digest(bytes), bytes: bytes.count)
            }
            if options.contains(.currentGenBank) {
                var bytes: Data?
                do { bytes = try GenBankExport.encode(record, identity: genBankIdentity(for: record)) } catch { problems.append("GenBank not written: \(error.localizedDescription)") }
                if let bytes { files.append(try write(bytes, kind: "genbank", stem: stem, ext: ".gb")) }
            }
            if options.contains(.fasta) {
                files.append(try write(RegionExport.fasta(header: record.summary.name, Array(record.bases.utf8)), kind: "fasta", stem: stem, ext: ".fasta"))
            }
            if options.contains(.originalSources) {
                let importID = try db.query("SELECT import_id FROM records WHERE id = ?", [.text(summary.id)]).first?.string("import_id") ?? ""
                if let shared = originals[path + "\n" + importID] { files.append(shared) }
                else {
                    var original: (filename: String, bytes: Data)?
                    do { original = try originalSource(recordID: summary.id) } catch { problems.append("Original source not written: \(error.localizedDescription)") }
                    if let original {
                        let filename = original.filename as NSString, ext = filename.pathExtension
                        let keep = !ext.isEmpty && ext.count <= 10 && ext.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
                        let file = try write(original.bytes, kind: "original", stem: LibraryExport.safeName(keep ? filename.deletingPathExtension : original.filename) + " (original)",
                                             ext: keep ? "." + ext : "")
                        originals[path + "\n" + importID] = file
                        files.append(file)
                    }
                }
            }
            entries.append(LibraryExportManifest.Record(recordID: summary.id, name: record.summary.name, folderID: summary.folderID,
                                                        folderPath: summary.folderPath, trashed: summary.deletedAt != nil,
                                                        versionID: record.versionID, topology: record.topology.rawValue,
                                                        length: record.bases.utf8.count, dnaSHA256: record.sha256, files: files, problems: problems))
        }
        progress?(ordered.count, ordered.count)
        try Task.checkCancellation()
        let manifest = LibraryExportManifest(format: "SeqDeck library export", version: 1, exportedAt: Self.now(), folderID: folderID,
                                             includeSubfolders: includeSubfolders, includeTrash: includeTrash, records: entries)
        var tsv = "record_id\tname\tfolder_path\ttrashed\tversion_id\ttopology\tlength\tdna_sha256\tkind\tpath\tsha256\n"
        for entry in entries {
            try Task.checkCancellation()
            let prefix = [entry.recordID, entry.name, entry.folderPath, entry.trashed ? "yes" : "no", entry.versionID, entry.topology, String(entry.length), entry.dnaSHA256]
            for file in entry.files.isEmpty ? [nil] : entry.files.map(Optional.some) {
                tsv += (prefix + [file?.kind ?? "", file?.path ?? "", file?.sha256 ?? ""]).map(LibraryExport.tsvField).joined(separator: "\t") + "\n"
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        _ = try run.write(Data(tsv.utf8), "manifest.tsv", in: [])
        _ = try run.write(try encoder.encode(manifest), LibraryExport.manifestName, in: [])
        return manifest
    }
}
