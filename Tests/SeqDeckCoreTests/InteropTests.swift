import Foundation
import Testing
@testable import SeqDeckCore

private struct ReferenceCorpus: Decodable {
    let biopythonVersion: String
    let records: [ReferenceRecord]
}
private struct ReferenceRecord: Decodable {
    let file: String, name: String, id: String, topology: String, bases: String
    let features: [ReferenceFeature]
}
private struct ReferenceFeature: Decodable {
    let type: String, `operator`: String
    let segments: [ReferenceSegment]
    let qualifiers: [ReferenceQualifier]
}
private struct ReferenceSegment: Decodable {
    let start: Int, end: Int, strand: Int?, remote: Bool, partialStart: Bool, partialEnd: Bool
}
private struct ReferenceQualifier: Decodable {
    let key: String, values: [String]
}

extension RepositoryTests {
    @Test func publicGenBankCorpusParses() throws {
        let folder = fixtureDirectory.appendingPathComponent("PublicGenBank")
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "gb" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(urls.count == 14)
        for url in urls {
            do {
                let records = try GenBank.parse(String(contentsOf: url, encoding: .utf8))
                #expect(records.count == 1, "\(url.lastPathComponent): record count")
            } catch { Issue.record("\(url.lastPathComponent): \(error.localizedDescription)") }
        }
    }

    @Test func publicGenBankMatchesBiopythonReference() throws {
        let folder = fixtureDirectory.appendingPathComponent("PublicGenBank")
        let reference = try JSONDecoder().decode(ReferenceCorpus.self, from: Data(contentsOf: folder.appendingPathComponent("biopython-reference.json")))
        var differences: [String] = []
        for expected in reference.records {
            let actual = try GenBank.parse(String(contentsOf: folder.appendingPathComponent(expected.file), encoding: .utf8))[0]
            func diff(_ label: String, _ a: Any, _ b: Any) { differences.append("\(expected.file) \(label): SeqDeck=\(a), Biopython=\(b)") }
            if actual.bases != expected.bases {
                let mismatch = zip(actual.bases.utf8, expected.bases.utf8).enumerated().first { $0.element.0 != $0.element.1 }?.offset
                differences.append("\(expected.file) DNA differs at zero-based offset \(mismatch.map(String.init) ?? "length"); SeqDeck SHA \(Repository.digest(Data(actual.bases.utf8))), Biopython SHA \(Repository.digest(Data(expected.bases.utf8)))")
            }
            if actual.bases.count != expected.bases.count { diff("length", actual.bases.count, expected.bases.count) }
            if actual.topology.rawValue != expected.topology { diff("topology", actual.topology, expected.topology) }
            if actual.metadata?.locus != expected.name { diff("locus", actual.metadata?.locus ?? "nil", expected.name) }
            if actual.metadata?.version != expected.id { diff("version", actual.metadata?.version ?? "nil", expected.id) }
            if actual.features.count != expected.features.count { diff("feature count", actual.features.count, expected.features.count) }
            for (index, pair) in zip(actual.features, expected.features).enumerated() {
                let (feature, oracle) = pair
                let prefix = "feature \(index) \(feature.type)"
                if feature.type != oracle.type { diff("\(prefix) type", feature.type, oracle.type) }
                func locationOperator(_ location: FeatureLocation) -> String {
                    switch location {
                    case .join: return "join"
                    case .order: return "order"
                    case .complement(let inner): return locationOperator(inner)
                    default: return "span"
                    }
                }
                if locationOperator(feature.location) != oracle.operator {
                    diff("\(prefix) operator", locationOperator(feature.location), oracle.operator)
                }
                let remote = oracle.segments.contains(where: \.remote)
                if !remote {
                    let got = feature.location.segments.map { ($0.range.lowerBound, $0.range.upperBound, $0.strand == .reverse ? -1 : 1) }
                    let want = oracle.segments.map { ($0.start, $0.end, $0.strand ?? 0) }
                    if got.map({ "\($0)" }) != want.map({ "\($0)" }) { diff("\(prefix) segments", got, want) }
                    let gotPartial = feature.location.segments.map(\.partial)
                    let wantPartial = oracle.segments.map { $0.partialStart || $0.partialEnd }
                    if gotPartial != wantPartial { diff("\(prefix) partial", gotPartial, wantPartial) }
                }
                let got = Dictionary(grouping: feature.qualifiers, by: \.key).mapValues { $0.map { $0.value ?? "" } }
                let want = Dictionary(uniqueKeysWithValues: oracle.qualifiers.map { ($0.key, $0.values) })
                if got != want {
                    for key in Set(got.keys).union(want.keys).sorted() where got[key] != want[key] {
                        diff("\(prefix) /\(key)", got[key] ?? [], want[key] ?? [])
                    }
                }
            }
        }
        #expect(differences.isEmpty, "Biopython \(reference.biopythonVersion): \(differences.joined(separator: "; "))")
    }

    @Test func proseNotesStayInspectibleWithoutBecomingTrackLabels() async throws {
        func qualifier(_ key: String, _ value: String) -> FeatureQualifier {
            FeatureQualifier(key: key, value: value, raw: "/\(key)=\"\(value)\"")
        }
        let choices = [qualifier("note", String(repeating: "prose ", count: 30)), qualifier("product", "Protein"),
                       qualifier("standard_name", "Standard"), qualifier("gene", "geneA"), qualifier("label", "Visible")]
        #expect(SequenceFeature.preferredLabel(type: "misc_feature", qualifiers: choices) == "Visible")
        #expect(SequenceFeature.preferredLabel(type: "misc_feature", qualifiers: Array(choices.dropLast())) == "geneA")
        #expect(SequenceFeature.preferredLabel(type: "misc_feature", qualifiers: Array(choices.dropLast(2))) == "Standard")
        #expect(SequenceFeature.preferredLabel(type: "misc_feature", qualifiers: Array(choices.dropLast(3))) == "Protein")
        #expect(SequenceFeature.preferredLabel(type: "misc_feature", qualifiers: [choices[0]]) == "misc_feature")
        let source = fixtureDirectory.appendingPathComponent("PublicGenBank/M77789_2.gb")
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importSequences(urls: [source], folderID: nil)[0]
        let record = try await repo.record(id: id)
        let feature = record.features[3]
        let note = try #require(feature.values("note").first)
        #expect(note.count > 60)
        #expect(feature.label == feature.type)
        #expect(feature.displayLabel == feature.type)
        #expect(try await repo.originalSource(recordID: id).bytes == Data(contentsOf: source))
        let old = SequenceFeature(id: feature.id, ordinal: feature.ordinal, type: feature.type, label: note,
                                  rawLocation: feature.rawLocation, location: feature.location,
                                  qualifiers: feature.qualifiers, provenance: feature.provenance)
        #expect(old.displayLabel == feature.type)
        #expect(old.values("note") == [note])
    }

    @Test func publicCDSTranslationsRemainSeparateFromDerivedValues() throws {
        let folder = fixtureDirectory.appendingPathComponent("PublicGenBank")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "gb" }
        var supplied = 0, derived = 0, comparable = 0, disagreements = 0
        for file in files {
            let record = try GenBank.parse(String(contentsOf: file, encoding: .utf8))[0]
            for feature in record.features where feature.type == "CDS" {
                guard let translation = Translation.evaluate(feature, bases: record.bases) else { continue }
                if let source = translation.source {
                    supplied += 1
                    #expect(source == feature.values("translation").first, "\(file.lastPathComponent) \(feature.ordinal) source translation")
                }
                if translation.derived != nil { derived += 1 }
                if translation.source != nil && translation.derived != nil { comparable += 1 }
                if translation.disagrees { disagreements += 1 }
            }
        }
        print("Public CDS translations: \(supplied) supplied, \(derived) derived, \(comparable) comparable, \(disagreements) disagree")
        #expect(supplied > 5 && derived > 5)
        #expect(comparable == 25)
        #expect(disagreements == 0)
        let slippage = try GenBank.parse(String(contentsOf: folder.appendingPathComponent("CP199606_1.gb"), encoding: .utf8))[0]
        let exceptional = slippage.features[16]
        #expect(exceptional.qualifiers.contains(where: { $0.key == "ribosomal_slippage" }))
        #expect(Translation.evaluate(exceptional, bases: slippage.bases)?.source != nil)
        #expect(Translation.evaluate(exceptional, bases: slippage.bases)?.derived == nil)
    }
}
