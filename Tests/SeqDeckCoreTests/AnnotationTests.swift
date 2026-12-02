import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    var fixtureDirectory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
    }
    func genbank(_ name: String = "circular.gb") -> URL { fixtureDirectory.appendingPathComponent("GenBank/" + name) }
    func releasedV1(at url: URL) throws {
        let db = try SQLite(path: url.path, mode: .snapshot)
        let sql = try String(contentsOf: fixtureDirectory.appendingPathComponent("released-v1.sql"), encoding: .utf8)
        for statement in sql.components(separatedBy: ";") where !statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { try db.execute(statement) }
        try RepositorySnapshots.validate(db)
    }

    @Test func releasedV1MigrationAndOldBackupRestore() async throws {
        try releasedV1(at: databaseURL)
        let old = directory.appendingPathComponent("v1.sqlite")
        try releasedV1(at: old)
        let bytes = try Data(contentsOf: old)
        let repo = try Repository(url: databaseURL, upgrade: .approved(from: 1))
        let id = "22222222-2222-4222-8222-222222222222"
        let record = try await repo.record(id: id)
        #expect(record.bases == "ACGTN" && record.features.isEmpty && record.metadata == nil && record.topology == .unknown)
        #expect(record.summary.importedAt == "2026-01-01T00:00:00Z")
        let snapshots = try FileManager.default.contentsOfDirectory(at: repo.backupDirectory, includingPropertiesForKeys: nil)
        #expect(snapshots.count == 1 && snapshots[0].lastPathComponent.contains("pre-migration-v1"))
        let backup = try SQLite(path: snapshots[0].path, mode: .readOnly)
        #expect(try backup.query("PRAGMA user_version")[0].int("user_version") == 1)
        try RepositorySnapshots.validate(backup)
        try await repo.renameRecord(id: id, name: "mutation")
        _ = try await repo.importSequences(urls: [genbank()], folderID: nil)
        _ = try await repo.restore(from: old)
        #expect(try await repo.records().count == 1)
        let restored = try await repo.record(id: id)
        #expect(restored.summary.id == record.summary.id && restored.summary.name == record.summary.name)
        #expect(restored.summary.importedAt == record.summary.importedAt && restored.bases == record.bases)
        #expect(try Data(contentsOf: old) == bytes)
        #expect(try SQLite(path: databaseURL.path).query("PRAGMA user_version")[0].int("user_version") == Repository.schemaVersion)
        let emergency = directory.appendingPathComponent("damaged.sqlite")
        try Data("damaged".utf8).write(to: emergency)
        let (recovered, _) = try Repository.recoverUnopened(at: emergency, from: old)
        #expect(try await recovered.record(id: id).bases == "ACGTN")
        #expect(try Data(contentsOf: old) == bytes)
    }

    @Test func migrationValidationFailureRollsBackAndBlockedBackupStopsStartup() throws {
        try releasedV1(at: databaseURL)
        let db = try SQLite(path: databaseURL.path)
        #expect(throws: (any Error).self) {
            try Migrations.apply(db, current: 1, target: 2, upgrade: .approved(from: 1), backupDirectory: self.directory.appendingPathComponent("Backups"), steps: [2: { connection in
                try RepositorySchema.migrateToV2(connection)
                try connection.execute("UPDATE records SET bases = 'AAAAA'")
            }])
        }
        #expect(try db.query("PRAGMA user_version")[0].int("user_version") == 1)
        #expect(try db.query("SELECT bases FROM records")[0].string("bases") == "ACGTN")
        try RepositorySnapshots.validate(db)
        db.close()
        let blocked = try file("blocked", "not a directory")
        #expect(throws: (any Error).self) { try Repository(url: self.databaseURL, backupDirectory: blocked, upgrade: .approved(from: 1)) }
        #expect(try SQLite(path: databaseURL.path, mode: .readOnly).query("PRAGMA user_version")[0].int("user_version") == 1)
    }

    @Test func genbankSemanticFidelityPersistenceAndLifecycle() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importSequences(urls: [genbank("multiple.genbank")], folderID: nil)
        #expect(ids.count == 2)
        let record = try await repo.record(id: ids[0])
        #expect(record.bases == "ATGAAATTTTAA" + String(repeating: "A", count: 18) + "TTATTTCAT" + String(repeating: "C", count: 141))
        #expect(record.topology == .circular && record.features.count == 9)
        #expect(record.metadata?.accession == "SEQDECKSYN001" && record.metadata?.version == "SEQDECKSYN001.1")
        #expect(record.features[1].values("note") == ["Repeated notes preserve order and \"quotes\". This is a continued note.", "Second note"])
        #expect(record.features[4].location.segments.map(\.range) == [169..<180, 0..<6])
        #expect(record.features[7].location.hasUnresolvedParts)
        #expect(try await repo.originalSource(recordID: ids[0]).bytes == Data(contentsOf: genbank("multiple.genbank")))
        let linear = try await repo.record(id: ids[1])
        #expect(linear.topology == .linear && linear.features.count == 1 && linear.summary.name == "RNAi_plasmid")
        #expect(Translation.evaluate(linear.features[0], bases: linear.bases)?.derived == "MK*")
        let backup = try await repo.backup()
        try await repo.renameRecord(id: ids[0], name: "renamed")
        let folder = try await repo.createFolder(name: "nested", parentID: nil)
        try await repo.moveRecords(ids: ids, toFolderID: folder)
        try await repo.setTrashed(ids: ids, trashed: true)
        #expect(try await repo.record(id: ids[0]).features == record.features)
        try await repo.setTrashed(ids: ids, trashed: false)
        #expect(try await repo.records(search: "kanR").map(\.id) == [ids[0]])
        #expect(try await repo.records(folderID: folder, search: "kanR").map(\.id) == [ids[0]])
        #expect(try await repo.records(search: "kanR", rootOnly: true).isEmpty)
        _ = try await repo.restore(from: backup)
        await repo.closeForRelaunch()
        let reopened = try Repository(url: databaseURL)
        #expect(try await reopened.record(id: ids[0]).features == record.features)
        #expect(try await reopened.record(id: ids[0]).metadata == record.metadata)
        // History deliberately prevents permanent deletion; Trash retains it all.
        let db = try SQLite(path: databaseURL.path)
        #expect(throws: (any Error).self) { try db.execute("DELETE FROM records WHERE id = ?", [.text(ids[0])]) }
        #expect(try db.query("SELECT * FROM features WHERE record_id = ?", [.text(ids[0])]).count == record.features.count)
        #expect(try db.query("SELECT * FROM record_metadata WHERE record_id = ?", [.text(ids[0])]).count == 1)
        #expect(try db.query("PRAGMA foreign_key_check").isEmpty)
        #expect(try await reopened.integrityCheck() == "ok")
    }

    @Test func importFailureIsAtomicAndInvalidAnnotationBackupRejected() async throws {
        let repo = try Repository(url: databaseURL)
        let text = try String(contentsOf: genbank(), encoding: .utf8)
        for malformed in [text.replacingOccurrences(of: "180 bp", with: "181 bp"), text.replacingOccurrences(of: "1..12", with: "1..999"), text.replacingOccurrences(of: "//", with: ""), text.replacingOccurrences(of: "\"Second note\"", with: "\"unclosed"), text.replacingOccurrences(of: "atgaaatttt", with: "atguaatttt")] {
            let url = try file("bad.gb", malformed)
            await #expect(throws: (any Error).self) { try await repo.importSequences(urls: [self.genbank(), url], folderID: nil) }
            #expect(try await repo.records().isEmpty)
        }
        let ids = try await repo.importSequences(urls: [genbank()], folderID: nil)
        let before = try await repo.record(id: ids[0])
        let backup = try await repo.backup()
        let raw = try SQLite(path: backup.path, mode: .snapshot)
        try raw.execute("UPDATE features SET feature_json = '{}' WHERE ordinal = 1")
        await #expect(throws: (any Error).self) { try await repo.restore(from: backup) }
        #expect(try await repo.record(id: ids[0]).features == before.features)
    }

    @Test func coordinatesTranslationAndLayout() throws {
        let record = try GenBank.parse(String(contentsOf: genbank(), encoding: .utf8))[0]
        let forward = Translation.evaluate(record.features[1], bases: record.bases)!
        #expect(forward.derived == "MKF*" && !forward.disagrees)
        let reverse = Translation.evaluate(record.features[3], bases: record.bases)!
        #expect(reverse.derived == "MK*" && reverse.codons[0].positions == [38, 37, 36])
        #expect(Translation.evaluate(record.features[5], bases: record.bases)?.derived == "MK*")
        func feature(_ location: String, _ qualifiers: [(String, String)] = []) throws -> SequenceFeature {
            SequenceFeature(id: UUID().uuidString, ordinal: 0, type: "CDS", label: "test", rawLocation: location,
                location: try LocationParser.parse(location, length: 9), qualifiers: qualifiers.map { FeatureQualifier(key: $0.0, value: $0.1, raw: "/\($0.0)=\($0.1)") }, provenance: "synthetic")
        }
        #expect(Translation.evaluate(try feature("1..9", [("translation", "ZZ")]), bases: "ATGAAATAA")?.disagrees == true)
        #expect(Translation.evaluate(try feature("1..9", [("transl_table", "4")]), bases: "ATGAAATAA")?.derived == nil)
        #expect(Translation.evaluate(try feature("1..9", [("codon_start", "2")]), bases: "AATGAAATA")?.derived == "MK")
        #expect(Translation.evaluate(try feature("<1..9", [("transl_table", "11")]), bases: "GTGAAATAA")?.derived == "VK*")
        #expect(Translation.evaluate(try feature("complement(<1..9)", [("transl_table", "11")]), bases: "TTATTTCAC")?.derived == "MK*")
        #expect(Translation.evaluate(try feature("complement(1..>9)", [("transl_table", "11")]), bases: "TTATTTCAC")?.derived == "VK*")
        #expect(Translation.evaluate(try feature("1..9"), bases: "ATGNNNTAA")?.derived == "MX*")
        let circular = Translation.evaluate(try feature("join(7..9,1..6)"), bases: "AAATAAATG")!
        #expect(circular.derived == "MK*" && circular.codons[0].positions == [6, 7, 8])
        #expect(Translation.evaluate(try feature("1..9", [("transl_except", "(pos:4..6,aa:Sec)")]), bases: "ATGAAATAA")?.derived == nil)
        #expect(throws: (any Error).self) { try LocationParser.parse("0..9", length: 9) }
        #expect(Translation.evaluate(try feature("order(1..3,7..9)"), bases: "ATGAAATAA")?.derived == nil)
        let nested = try LocationParser.parse("complement(join(1..3,7..9))", length: 9)
        #expect(nested.segments.map(\.range) == [6..<9, 0..<3] && nested.segments.allSatisfy { $0.strand == .reverse })
        #expect(throws: (any Error).self) { try LocationParser.parse("join(1..3,)", length: 9) }
        #expect(try LocationParser.parse("one-of(2,4)..9", length: 9).hasUnresolvedParts)
        let layout = AnnotatedSequenceLayout(bases: record.bases, features: record.features)
        #expect(layout.rows.count == 3)
        let first = layout.rows[0]
        #expect(first.tracks.filter { $0.range.contains(0) }.map(\.lane).count == Set(first.tracks.filter { $0.range.contains(0) }.map(\.lane)).count)
        for (index, row) in layout.rows.enumerated() { #expect(layout.rowIndex(at: row.nucleotideY) == index) }
    }

    @Test func projectedFeatureNamesAndPayloadChecksumsAreValidated() async throws {
        let source = try String(contentsOf: genbank("linear.gbk"), encoding: .utf8)
            .replacingOccurrences(of: "/gene=\"partial-end\"", with: "/label=\"Resistance cassette\"\n                     /gene=\"kanR\"")
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importSequences(urls: [file("names.gb", source)], folderID: nil)[0]
        #expect(try await repo.records(search: "kanR").map(\.id) == [id])
        #expect(try await repo.records(search: "Resistance").map(\.id) == [id])
        let backup = try await repo.backup()
        let db = try SQLite(path: databaseURL.path)
        try db.execute("UPDATE features SET feature_json = replace(feature_json, 'kanR', 'ampR')")
        await #expect(throws: (any Error).self) { try await repo.record(id: id) }
        _ = try await repo.restore(from: backup)
        try db.execute("UPDATE record_metadata SET metadata_json = replace(metadata_json, 'SEQDECKSYN002', 'CHANGED')")
        await #expect(throws: (any Error).self) { try await repo.record(id: id) }
        _ = try await repo.restore(from: backup)
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func annotatedTwentyFiveThousandRecordSearchAndLayoutPerformance() async throws {
        let repo = try Repository(url: databaseURL)
        let fasta = (0..<22500).map { ">plain-\($0)\nACGT\n" }.joined()
        _ = try await repo.importSequences(urls: [file(fasta)], folderID: nil)
        let template = try String(contentsOf: genbank("linear.gbk"), encoding: .utf8)
        let bulk = (0..<2500).map { template.replacingOccurrences(of: "RNAi_plasmid", with: "annotated-\($0)") }.joined()
        _ = try await repo.importSequences(urls: [file("bulk.gb", bulk)], folderID: nil)
        var times = [Double]()
        for _ in 0..<5 {
            let start = Date()
            #expect(try await repo.records(search: "partial-end").count == 2500)
            times.append(Date().timeIntervalSince(start) * 1000)
        }
        let bases = String(repeating: "ATG", count: 10000)
        let features = try (0..<200).map { i -> SequenceFeature in
            let raw = "\(i * 100 + 1)..\(i * 100 + 600)"
            return SequenceFeature(id: UUID().uuidString, ordinal: i, type: "CDS", label: "CDS-\(i)", rawLocation: raw,
                location: try LocationParser.parse(raw, length: bases.count), qualifiers: [], provenance: "synthetic")
        }
        let start = Date()
        let layout = AnnotatedSequenceLayout(bases: bases, features: features)
        let elapsed = Date().timeIntervalSince(start) * 1000
        #expect(layout.rows.count == 500)
        print("25k annotated search (2,500 annotated records): median \(times.sorted()[2]) ms, max \(times.max()!) ms; 30kb/200 CDS layout \(elapsed) ms")
    }
}
