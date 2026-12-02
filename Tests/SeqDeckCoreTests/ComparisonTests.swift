import Foundation
import Testing
@testable import SeqDeckCore

struct ComparisonTests {
    let dna = "ACGATAGCCTGCCGATTGAACCTGAGCAGATCCGCTATAACCAGCGCCACTAGACTTAGAATGAGGCGAGCTACTCACGCGTCCACGGTAGCAGGTAA"
    func run(_ query:String, reference:String? = nil, circular:Bool=false, intent:ComparisonIntent = .whole) throws -> SequenceComparison {
        try ComparisonEngine.compare(reference:ComparisonInput(name:"Expected",bases:reference ?? dna,topology:circular ? .circular : .linear),
            query:ComparisonInput(name:"Query",bases:query),intent:intent)
    }
    func accounting(_ result:SequenceComparison) {
        #expect(result.placed)
        #expect(result.unalignedQueryBases == 0)
        #expect(Set(result.columns.compactMap(\.referencePosition)).count == result.coveredBases)
        #expect(Set(result.columns.compactMap(\.queryPosition)).count == result.query.bases.count)
        #expect(result.copiedBases(columns:result.columns.indices,query:true,originalQueryOrientation:true) == result.query.bases)
        let rb=Array(result.reference.bases.utf8), qb=Array(result.query.bases.utf8)
        for column in result.columns {
            if let p=column.referencePosition {#expect(column.referenceBase == rb[p])}
            if let p=column.queryPosition {
                let b = result.orientation == .forward ? qb[p] : ComparisonEngine.reverseComplement(String(UnicodeScalar(qb[p]))).utf8.first!
                #expect(column.queryBase == b)
            }
        }
    }
    @Test func inputReadersRejectNonFileURLs() throws {
        // An inline URL exercises the readers without making a network request.
        let url = try #require(URL(string: "data:text/plain,%3Etest%0AACGT"))
        #expect { try ParsedImportFile.read(url) } throws: { $0.localizedDescription == "Choose a file on this Mac." }
        #expect { try ComparisonInput.load(urls: [url]) } throws: { $0.localizedDescription == "Choose a file on this Mac." }
    }

    @Test func identicalAndSubstitution() throws {
        let same=try run(dna); accounting(same); #expect(same.completeExactAgreement)
        var q=Array(dna);q[30] = q[30] == "A" ? "C":"A"
        let result=try run(String(q));accounting(result)
        #expect(result.differences.count == 1)
        #expect(result.differences[0].kind == .substitution)
        #expect(result.columns[result.differences[0].id].referencePosition == 30)
        #expect(result.editDistance == 1)
    }
    @Test func indelsAndBoundaries() throws {
        let q=String(dna.prefix(30))+"TTT"+String(dna.dropFirst(30))
        let inserted=try run(q);accounting(inserted)
        #expect(inserted.differences.filter{$0.kind == .insertion}.reduce(0){$0+$1.affectedBases} == 3)
        #expect(inserted.columns.filter{$0.kind == .insertion}.allSatisfy{$0.referencePosition == nil})
        let deleted=try run(String(dna.prefix(40))+String(dna.dropFirst(44)));accounting(deleted)
        #expect(deleted.coveredBases == dna.count)
        #expect(deleted.differences.filter{$0.kind == .deletion}.reduce(0){$0+$1.affectedBases} == 4)
        for q in ["TTT"+dna,dna+"AAA"] {let r=try run(q); accounting(r);#expect(r.editDistance == 3)}
    }
    @Test func reverseAndPartial() throws {
        let q=String(dna.dropFirst(20).prefix(45))
        let result=try run(ComparisonEngine.reverseComplement(q),intent:.partial);accounting(result)
        #expect(result.orientation == .reverse)
        #expect(result.coveredBases == 45)
        #expect(result.columns.first?.referencePosition == 20)
        #expect(result.columns.first?.queryPosition == 44)
        #expect(!result.completeExactAgreement)
        #expect(result.differences.isEmpty)
    }
    @Test func circularRotationsAndOriginReads() throws {
        for offset in [1,30,dna.count-1] {
            let q=String(dna.dropFirst(offset))+String(dna.prefix(offset))
            for reverse in [false,true] {
                let result=try run(reverse ? ComparisonEngine.reverseComplement(q):q,circular:true);accounting(result)
                #expect(result.differences.isEmpty);#expect(result.coveredBases == dna.count)
            }
        }
        let q=String(dna.suffix(25))+String(dna.prefix(25))
        let read=try run(q,circular:true,intent:.partial);accounting(read)
        #expect(read.coveredBases == 50);#expect(read.differences.isEmpty)
        #expect(read.columns[25].referencePosition == 0)
        var altered=Array(q);altered[25] = "T"
        let change=try run(String(altered),circular:true,intent:.partial);accounting(change)
        #expect(change.columns[change.differences[0].id].referencePosition == 0)
    }
    @Test func circularIndelsAndReverseOrigin() throws {
        let rotation=String(dna.suffix(30))+String(dna.dropLast(30))
        for q in [String(rotation.prefix(30))+"GGG"+String(rotation.dropFirst(30)),String(rotation.prefix(29))+String(rotation.dropFirst(32))] {
            let result=try run(ComparisonEngine.reverseComplement(q),circular:true);accounting(result)
            #expect(result.orientation == .reverse);#expect(result.editDistance == 3)
            #expect(result.coveredBases == dna.count)
        }
    }
    @Test func ambiguityRepeatsUnrelatedAndUnknown() throws {
        var q=Array(dna);q[30]="N"
        let ambiguous=try run(String(q));accounting(ambiguous)
        #expect(ambiguous.differences.contains{$0.kind == .ambiguous});#expect(!ambiguous.completeExactAgreement)
        let sameAmbiguity=try run(String(q),reference:String(q));#expect(sameAmbiguity.exactBases == dna.count-1)
        let repeated=try run("ACGTTGCA",reference:"ACGTTGCAGGGGACGTTGCA",intent:.partial)
        #expect(repeated.alternativePlacements > 0);#expect(repeated.warning != nil)
        let no=try run(String(repeating:"A",count:80),intent:.partial)
        #expect(!no.placed);#expect(no.unalignedQueryBases == 80);#expect(no.coveredBases == 0)
        let unknown=try ComparisonEngine.compare(reference:ComparisonInput(name:"Unknown",bases:dna),query:ComparisonInput(name:"rotated",bases:String(dna.suffix(40))+String(dna.dropLast(40))),intent:.whole)
        #expect(!unknown.completeExactAgreement)
    }
    @Test func independentOracle() throws {
        struct Fixture: Decodable { let cases: [Case] }
        struct Case: Decodable { let name: String; let reference: String; let query: String; let partial: Bool; let circular: Bool; let editDistance: Int; let alignmentCost: Int }
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture=try JSONDecoder().decode(Fixture.self,from:Data(contentsOf:root.appendingPathComponent("Fixtures/Comparison/oracle.json")))
        for c in fixture.cases {
            let result=try run(c.query,reference:c.reference,circular:c.circular,intent:c.partial ? .partial:.whole)
            accounting(result); #expect(result.editDistance == c.editDistance, "\(c.name)"); #expect(result.alignmentCost == c.alignmentCost, "\(c.name)")
        }
    }
    @Test func circularTerminalRepeatInsertion() throws {
        for query in [dna+String(dna.prefix(1)),String(dna.suffix(1))+dna] {
            for q in [query,ComparisonEngine.reverseComplement(query)] {
                let result=try run(q,circular:true);accounting(result)
                #expect(result.editDistance == 1);#expect(result.coveredBases == dna.count)
            }
        }
    }
    @Test func syntheticCircularTerminalIndels() throws {
        struct Fixture: Decodable { let cases: [Case] }
        struct Case: Decodable {
            let name: String
            let reference: String
            let query: String
            let expected_minimum_edit_distance: Int
            let expected_inserted_bases: Int
            let expected_substituted_bases: Int
            let expected_deleted_bases: Int
        }
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture=try JSONDecoder().decode(Fixture.self,from:Data(contentsOf:root.appendingPathComponent("Fixtures/Comparison/circular-terminal-indels.json")))
        for c in fixture.cases {
            for reverse in [false,true] {
                let query=reverse ? ComparisonEngine.reverseComplement(c.query):c.query
                let result=try run(query,reference:c.reference,circular:true)
                accounting(result)
                let insertions=result.columns.filter{$0.kind == .insertion}.count
                let substitutions=result.columns.filter{$0.kind == .substitution}.count
                let deletions=result.columns.filter{$0.kind == .deletion}.count
                print("Regression \(c.name) \(reverse ? "reverse":"forward"): distance \(result.editDistance ?? -1), I/S/D \(insertions)/\(substitutions)/\(deletions), start \(result.columns.first?.referenceBoundary ?? -1)")
                #expect(result.editDistance == c.expected_minimum_edit_distance)
                #expect(insertions == c.expected_inserted_bases)
                #expect(substitutions == c.expected_substituted_bases)
                #expect(deletions == c.expected_deleted_bases)
                #expect(result.coveredBases == c.reference.count)
            }
        }
    }
    @Test func exhaustiveShortCircularOracle() throws {
        // Independent full-matrix Gotoh recurrence: no native adapter or banding.
        func affineCost(_ a: [UInt8], _ b: [UInt8]) -> Int {
            let inf = 1_000_000
            var previous = (0...b.count).map { $0 == 0 ? 0 : 5+$0 }
            var vertical = Array(repeating:inf,count:b.count+1)
            for (i,base) in a.enumerated() {
                var next = Array(repeating:inf,count:b.count+1)
                next[0] = 6+i
                var horizontal = inf
                for (j,other) in b.enumerated() {
                    vertical[j+1] = min(previous[j+1]+6,vertical[j+1]+1)
                    horizontal = min(next[j]+6,horizontal+1)
                    next[j+1] = min(previous[j]+(base == other ? 0:4),vertical[j+1],horizontal)
                }
                previous = next
            }
            return previous[b.count]
        }
        func oracle(_ reference:String,_ query:String) -> Int {
            let r=Array(reference.utf8), orientations=[Array(query.utf8),Array(ComparisonEngine.reverseComplement(query).utf8)]
            return (0..<r.count).flatMap { start in
                let rotation=Array(r[start...])+Array(r[..<start])
                return orientations.map { affineCost(rotation,$0) }
            }.min()!
        }
        var state:UInt64=0x519C1
        let alphabet=Array("ACGT".utf8)
        for index in 0..<24 {
            let n=25+(index%7)*3
            let reference=String(decoding:(0..<n).map { _ -> UInt8 in
                state=state &* 6364136223846793005 &+ 1
                return alphabet[Int((state >> 32) % 4)]
            },as:UTF8.self)
            let start=[0,1,2,n-1,n/2,7][index%6]
            var query=Array((String(reference.dropFirst(start))+String(reference.prefix(start))).utf8)
            switch index%6 {
            case 0: query.insert(contentsOf:Array("GGC".utf8),at:0)
            case 1: query.append(contentsOf:Array("TTA".utf8))
            case 2: query.insert(contentsOf:Array("CC".utf8),at:1)
            case 3: query.removeFirst(2)
            case 4: query.removeLast(2)
            default:
                let middle=query.count/2
                query[middle]=query[middle] == 65 ? 67:65
                query.insert(71,at:middle+1)
            }
            let forward=String(decoding:query,as:UTF8.self)
            let input=index.isMultiple(of:2) ? forward:ComparisonEngine.reverseComplement(forward)
            let expected=oracle(reference,input)
            let result=try run(input,reference:reference,circular:true)
            accounting(result)
            #expect(result.alignmentCost == expected,"Generated case \(index), origin \(start)")
            #expect(result.coveredBases == n)
        }
        // Cross the production exhaustive-search threshold, then independently
        // enumerate every rotation for a few terminal-plus-internal edits.
        for index in 0..<4 {
            let n=137+index*5
            let reference=String(decoding:(0..<n).map { _ -> UInt8 in
                state=state &* 6364136223846793005 &+ 1
                return alphabet[Int((state >> 32) % 4)]
            },as:UTF8.self)
            let start=[1,2,51,n-1][index]
            var query=Array((String(reference.dropFirst(start))+String(reference.prefix(start))).utf8)
            query.insert(contentsOf:Array("GGC".utf8),at:index%2 == 0 ? 0:query.count)
            let middle=query.count/2
            query[middle]=query[middle] == 65 ? 67:65
            let forward=String(decoding:query,as:UTF8.self)
            let input=index.isMultiple(of:2) ? forward:ComparisonEngine.reverseComplement(forward)
            let result=try run(input,reference:reference,circular:true)
            accounting(result)
            let expected=oracle(reference,input)
            #expect(result.alignmentCost == expected,"Bounded-search case \(index), origin \(start)")
            #expect(result.coveredBases == n)
            if expected > (input.count == n ? 0 : abs(input.count-n)+5) {
                #expect(result.placementSearchLimited)
                #expect(result.warning?.contains("lower affine cost may exist") == true)
            }
        }
        let repeated=String(repeating:"AT",count:20)
        let tied=try run(repeated,reference:repeated,circular:true)
        accounting(tied)
        #expect(tied.alignmentCost == oracle(repeated,repeated))
        #expect(tied.alternativePlacements > 0)
    }
    @Test func variedMediumCircularTerminalGaps() throws {
        var state:UInt64=0xA11CE
        let alphabet=Array("ACGT".utf8)
        let reference=String(decoding:(0..<420).map { _ -> UInt8 in
            state=state &* 6364136223846793005 &+ 1
            return alphabet[Int((state >> 32) % 4)]
        },as:UTF8.self)
        for offset in [1,2,37,177,419] {
            let rotation=String(reference.dropFirst(offset))+String(reference.prefix(offset))
            let inserted="CGCTA"+rotation.prefix(10)+"GG"+rotation.dropFirst(10)
            let deleted=String(rotation.dropFirst(3).dropLast(2))
            for (query,expected,kind) in [(inserted,7,DifferenceKind.insertion),(deleted,5,.deletion)] {
                for input in [query,ComparisonEngine.reverseComplement(query)] {
                    let result=try run(input,reference:reference,circular:true)
                    accounting(result)
                    #expect(result.editDistance == expected,"Offset \(offset), \(kind)")
                    #expect(result.coveredBases == reference.count)
                    #expect(result.columns.filter{$0.kind == kind}.count == expected)
                    #expect(result.columns.filter{$0.kind != nil && $0.kind != kind}.isEmpty)
                }
            }
        }
    }
    @Test func circularTerminalGapTimingAndCancellation() async throws {
        struct Fixture: Decodable { let cases: [Case] }
        struct Case: Decodable { let name:String; let reference:String; let query:String }
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture=try JSONDecoder().decode(Fixture.self,from:Data(contentsOf:root.appendingPathComponent("Fixtures/Comparison/circular-terminal-indels.json")))
        let six=fixture.cases.first{$0.reference.count == 6000}!
        let began=Date()
        let sixResult=try run(six.query,reference:six.reference,circular:true)
        #expect(sixResult.editDistance == 7)
        print("Circular terminal indels, 6kb: \(Date().timeIntervalSince(began)*1000) ms")
        var state:UInt64=0x51A11
        let alphabet=Array("ACGT".utf8)
        let reference=String(decoding:(0..<30_000).map { _ -> UInt8 in
            state=state &* 6364136223846793005 &+ 1
            return alphabet[Int((state >> 32) % 4)]
        },as:UTF8.self)
        let rotation=String(reference.dropFirst(7123))+String(reference.prefix(7123))
        let query="CCGC"+rotation.prefix(100)+"CTA"+rotation.dropFirst(100)
        let start=Date()
        let result=try run(query,reference:reference,circular:true)
        #expect(result.editDistance == 7)
        accounting(result)
        print("Circular terminal indels, 30kb: \(Date().timeIntervalSince(start)*1000) ms")
        let task=Task.detached { try ComparisonEngine.compare(
            reference:ComparisonInput(name:"30kb",bases:reference,topology:.circular),
            query:ComparisonInput(name:"query",bases:query),intent:.whole) }
        try await Task.sleep(for:.milliseconds(5))
        task.cancel()
        do { _ = try await task.value; Issue.record("30kb cancellation finished before interruption") }
        catch is CancellationError {} catch { throw error }
    }
    @Test func ordinaryComparisonTiming() throws {
        var state: UInt64 = 502026
        let alphabet=Array("ACGT".utf8)
        let bases=String(decoding:(0..<30_000).map { _ -> UInt8 in
            state = state &* 6364136223846793005 &+ 1
            return alphabet[Int((state >> 32) % 4)]
        },as:UTF8.self)
        let rotated=String(bases.dropFirst(7123))+String(bases.prefix(7123))
        let start=Date()
        let result=try run(rotated,reference:bases,circular:true)
        let ms=Date().timeIntervalSince(start)*1000
        #expect(result.completeExactAgreement);accounting(result)
        print("Comparison benchmark: 30kb circular rotation, both orientations, \(ms) ms")
    }
    @Test func cancellation() async throws {
        let task=Task { try Task.checkCancellation(); return try run(dna) }
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancellation ignored") } catch is CancellationError {} catch {throw error}
    }
    @Test func fileInputsAndRepositorySafety() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let file=dir.appendingPathComponent("reads.fasta"), bytes=Data(">one\n\(dna)\n>two\n\(dna)\n".utf8)
        try bytes.write(to:file)
        let repository=try Repository(url:dir.appendingPathComponent("test.sqlite"))
        let ids=try await repository.importSequences(urls:[file],folderID:nil)
        let before=try await repository.record(id:ids[0]), source=try await repository.originalSource(recordID:ids[0])
        let inputs=try ComparisonInput.load(urls:[file]);#expect(inputs.count == 2)
        #expect(inputs[0].sourceSHA256 == ComparisonInput.checksum(bytes));#expect(inputs[0].topology == .unknown)
        for query in inputs {_ = try ComparisonEngine.compare(reference:ComparisonInput(record:before),query:query,intent:.whole)}
        let after=try await repository.record(id:ids[0])
        #expect(after.bases == before.bases);#expect(after.features == before.features);#expect(after.sha256 == before.sha256)
        #expect(try await repository.originalSource(recordID:ids[0]).bytes == source.bytes)
        #expect(try await repository.records().count == 2)
        #expect(try Data(contentsOf:file) == bytes)
    }
}
