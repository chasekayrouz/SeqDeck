import Foundation
import Testing
@testable import SeqDeckCore

struct AnnotationEditingTests {
    let dna=String(repeating:"ATGAAA",count:30)
    func setup(_ fasta:Bool = false) async throws -> (Repository,String,URL) {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckAnnotation-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let file=dir.appendingPathComponent(fasta ? "input.fasta":"input.gb")
        let gb="""
        LOCUS       Editable 180 bp DNA circular SYN 01-JAN-2026
        DEFINITION  Synthetic annotation editing fixture.
        ACCESSION   TEST0001
        VERSION     TEST0001.1
        FEATURES             Location/Qualifiers
             CDS             1..18
                             /label="coding"
                             /translation="MKMKMK"
             misc_feature    complement(join(20..25,30..35))
                             /gene="complex"
                             /note="first note"
                             /unfamiliar="one"
                             /note="second note"
                             /unfamiliar="two"
             5'UTR           <40..>55
                             /label="partial UTR"
             misc_feature    J00194.1:1..10
                             /label="remote"
        ORIGIN
                1 \(dna)
        //
        """
        try Data((fasta ? ">FASTA with spaces\n\(dna)\n":gb).utf8).write(to:file)
        let repository=try Repository(url:dir.appendingPathComponent("library.sqlite"))
        let id=try await repository.importSequences(urls:[file],folderID:nil)[0]
        return(repository,id,dir)
    }
    @Test func savedOperationsUndoRedoAndSearch() async throws {
        let (r,id,dir)=try await setup();defer{try? FileManager.default.removeItem(at:dir)}
        let before=try await r.record(id:id),source=try await r.originalSource(recordID:id)
        let b=try await r.annotationSnapshot(recordID:id)
        let featureID=try await r.saveAnnotation(baseline:b,featureID:nil,edit:AnnotationEdit(type:"gene",label:"new marker",locationText:"complement(join(170..180,1..12))",qualifiers:["note":"my note","ApEinfo_fwdcolor":"#3388AA"]))
        #expect(try await r.records(search:"new marker").count == 1)
        let created=try await r.record(id:id)
        #expect(created.features.last?.id == featureID)
        #expect(created.features.last?.location.segments.first?.range == 0..<12)
        let edit=AnnotationEdit(type:"gene",label:"renamed marker",qualifiers:["note":"updated"])
        _ = try await r.saveAnnotation(baseline:r.annotationSnapshot(recordID:id),featureID:featureID,edit:edit)
        #expect(try await r.records(search:"new marker").isEmpty)
        #expect(try await r.records(search:"renamed marker").count == 1)
        try await r.deleteAnnotation(baseline:r.annotationSnapshot(recordID:id),featureID:featureID)
        #expect(try await r.record(id:id).features.count == before.features.count)
        try await r.undoAnnotation(recordID:id)
        #expect(try await r.record(id:id).features.last?.label == "renamed marker")
        try await r.undoAnnotation(recordID:id)
        #expect(try await r.record(id:id).features == created.features)
        try await r.undoAnnotation(recordID:id)
        #expect(try await r.record(id:id).features == before.features)
        try await r.undoAnnotation(recordID:id,redo:true)
        #expect(try await r.record(id:id).features == created.features)
        await r.closeForRelaunch()
        let reopened=try Repository(url:dir.appendingPathComponent("library.sqlite"))
        let after=try await reopened.record(id:id)
        #expect(after.features == created.features);#expect(after.bases == before.bases);#expect(after.sha256 == before.sha256)
        #expect(after.topology == before.topology);#expect(after.summary.importedAt == before.summary.importedAt)
        #expect(try await reopened.originalSource(recordID:id).bytes == source.bytes)
        #expect(try await reopened.annotationUndoState(recordID:id).undo == nil)
    }
    @Test func complexQualifiersAndCDSProvenance() async throws {
        let (r,id,dir)=try await setup();defer{try? FileManager.default.removeItem(at:dir)}
        let before=try await r.record(id:id),complex=before.features[1]
        _ = try await r.saveAnnotation(baseline:r.annotationSnapshot(recordID:id),featureID:complex.id,edit:AnnotationEdit(type:complex.type,label:"renamed complex"))
        let after=try await r.record(id:id).features[1]
        #expect(after.location == complex.location);#expect(after.rawLocation == complex.rawLocation)
        #expect(Array(after.qualifiers.prefix(complex.qualifiers.count)) == complex.qualifiers)
        #expect(after.provenance.contains("GenBank record"));#expect(after.provenance.contains("edited in SeqDeck"))
        let utr=before.features[2]
        _ = try await r.saveAnnotation(baseline:r.annotationSnapshot(recordID:id),featureID:utr.id,edit:AnnotationEdit(type:utr.type,label:"UTR edited",qualifiers:["note":"a \"quoted\" multiline\nnote"]))
        #expect(try await r.record(id:id).features[2].rawLocation == "<40..>55")
        let cds=before.features[0]
        _ = try await r.saveAnnotation(baseline:r.annotationSnapshot(recordID:id),featureID:cds.id,edit:AnnotationEdit(type:"CDS",label:"coding",locationText:"complement(1..18)",qualifiers:["codon_start":"2","transl_table":"11"]))
        let updated=try await r.record(id:id).features[0]
        let translation=try #require(Translation.evaluate(updated,bases:dna))
        #expect(!translation.disagrees);#expect(translation.source != "MKMKMK")
        #expect(updated.values("note").contains{$0.contains("MKMKMK")})
        try await r.undoAnnotation(recordID:id)
        #expect(try await r.record(id:id).features[0] == cds)
    }
    @Test func staleFormsExternalWritesRestoreAndFailedTrash() async throws {
        let (r,id,dir)=try await setup();defer{try? FileManager.default.removeItem(at:dir)}
        let baseline=try await r.annotationSnapshot(recordID:id)
        _ = try await r.saveAnnotation(baseline:baseline,featureID:nil,edit:AnnotationEdit(type:"gene",label:"created",locationText:"60..90"))
        do {_ = try await r.saveAnnotation(baseline:baseline,featureID:nil,edit:AnnotationEdit(type:"gene",label:"stale",locationText:"60..90"));Issue.record("Stale form saved")}catch{}
        do {try await r.setTrashed(ids:[id,"missing"],trashed:true);Issue.record("Invalid Trash succeeded")}catch{}
        #expect(try await r.annotationUndoState(recordID:id).undo != nil)
        try await r.undoAnnotation(recordID:id)
        #expect(try await r.record(id:id).features == baseline.record.features)
        try await r.undoAnnotation(recordID:id,redo:true)
        let backup=try await r.backup()
        let pending=try await r.annotationSnapshot(recordID:id)
        _ = try await r.restore(from:backup)
        #expect(try await r.annotationUndoState(recordID:id).undo == nil)
        do {_ = try await r.saveAnnotation(baseline:pending,featureID:nil,edit:AnnotationEdit(type:"gene",label:"bad",locationText:"60..90"));Issue.record("Restored baseline accepted")}catch{}
        let external=try Repository.legacyWriter(at:dir.appendingPathComponent("library.sqlite"))
        let stale=try await r.annotationSnapshot(recordID:id)
        _ = try await external.saveAnnotation(baseline:external.annotationSnapshot(recordID:id),featureID:nil,edit:AnnotationEdit(type:"gene",label:"external",locationText:"100..120"))
        do {_ = try await r.saveAnnotation(baseline:stale,featureID:nil,edit:AnnotationEdit(type:"gene",label:"bad",locationText:"60..90"));Issue.record("External changes overwritten")}catch{}
        #expect(try await r.records(search:"external").count == 1)
        #expect(try await r.integrityCheck() == "ok")
    }
    @Test func exceptionAndInvalidNumericEditsAreRejected() async throws {
        let (r,id,dir)=try await setup();defer{try? FileManager.default.removeItem(at:dir)}
        let baseline=try await r.annotationSnapshot(recordID:id),feature=baseline.record.features[0]
        for key in ["codon_start","transl_table"] {
            do {_ = try await r.saveAnnotation(baseline:baseline,featureID:feature.id,edit:AnnotationEdit(type:"CDS",label:feature.label,qualifiers:[key:""]));Issue.record("Blank numeric qualifier saved")}catch{}
        }
        let except=feature.replacing(qualifiers:feature.qualifiers+[AnnotationForms.qualifier("transl_except","(pos:4..6,aa:Sec)")])
        do {_ = try AnnotationForms.apply(AnnotationEdit(type:"CDS",label:feature.label,locationText:"40..57"),to:except,record:baseline.record,isNew:false);Issue.record("Exception coordinates made stale")}catch{}
        let labelOnly=try AnnotationForms.apply(AnnotationEdit(type:"CDS",label:"New name"),to:except,record:baseline.record,isNew:false)
        #expect(labelOnly.location == except.location);#expect(labelOnly.values("transl_except") == except.values("transl_except"))
        #expect(try await r.record(id:id).features == baseline.record.features)
    }
    @Test func SQLFailureRollsBackFeaturesAndUndo() async throws {
        let (r,id,dir)=try await setup();defer{try? FileManager.default.removeItem(at:dir)}
        let original=try await r.record(id:id)
        _ = try await r.saveAnnotation(baseline:r.annotationSnapshot(recordID:id),featureID:nil,edit:AnnotationEdit(type:"gene",label:"saved",locationText:"60..90"))
        let saved=try await r.record(id:id)
        try await r.installAnnotationTestTrigger()
        do {_ = try await r.saveAnnotation(baseline:r.annotationSnapshot(recordID:id),featureID:nil,edit:AnnotationEdit(type:"gene",label:"fail",locationText:"100..120"));Issue.record("Injected failure ignored")}catch{}
        #expect(try await r.record(id:id).features == saved.features)
        try await r.removeAnnotationTestTrigger()
        try await r.undoAnnotation(recordID:id)
        #expect(try await r.record(id:id).features == original.features)
    }
    @Test func exportEditedAndFASTA() async throws {
        for fasta in [false,true] {
            let (r,id,dir)=try await setup(fasta);defer{try? FileManager.default.removeItem(at:dir)}
            let before=try await r.record(id:id)
            _ = try await r.saveAnnotation(baseline:r.annotationSnapshot(recordID:id),featureID:nil,edit:AnnotationEdit(type:"gene",label:"portable \"gene\"",locationText:"complement(60..90)",qualifiers:["note":String(repeating:"line with quoted \"word\" and text ",count:8)]))
            let current=try await r.record(id:id)
            let bytes=try await r.genbank(recordID:id)
            let parsed=try GenBank.parse(String(decoding:bytes,as:UTF8.self))[0]
            #expect(parsed.bases == before.bases);#expect(parsed.topology == before.topology);#expect(parsed.name == before.summary.name)
            #expect(parsed.features.map(\.location) == current.features.map(\.location))
            #expect(parsed.features.map(\.label) == current.features.map(\.displayLabel))
            for (a,b) in zip(parsed.features,current.features) {#expect(a.qualifiers.map(\.key) == b.qualifiers.map(\.key));#expect(a.qualifiers.map(\.value) == b.qualifiers.map(\.value))}
            let backup=try await r.backup();_ = try await r.restore(from:backup)
            #expect(try await r.record(id:id).features == current.features)
        }
    }
    @Test func invalidLocationsAndExportFailureProtectDestination() async throws {
        let (r,id,dir)=try await setup();defer{try? FileManager.default.removeItem(at:dir)}
        let before=try await r.record(id:id)
        for location in ["0..10","190..200","one-of(2,5)..10"] {
            do {_ = try await r.saveAnnotation(baseline:r.annotationSnapshot(recordID:id),featureID:nil,edit:AnnotationEdit(type:"gene",label:"invalid",locationText:location));Issue.record("Invalid new location accepted")}catch{}
        }
        #expect(try await r.record(id:id).features == before.features)
        let destination=dir.appendingPathComponent("output.gb");try Data("keep".utf8).write(to:destination)
        let invalid=before.features[0].replacing(qualifiers:[AnnotationForms.qualifier("translation","WRONG")])
        let record=DNARecord(summary:before.summary,bases:before.bases,originalHeader:before.originalHeader,sha256:before.sha256,topology:before.topology,metadata:before.metadata,features:[invalid])
        do {try SafeExport.write(GenBankExport.encode(record),to:destination);Issue.record("Stale protein exported")}catch{}
        #expect(try Data(contentsOf:destination) == Data("keep".utf8))
        let folder=dir.appendingPathComponent("folder");try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        do {try SafeExport.write(Data("bad".utf8),to:folder);Issue.record("Directory replaced")}catch{}
        #expect(FileManager.default.fileExists(atPath:folder.path))
        try SafeExport.write(Data("replacement".utf8),to:destination)
        #expect(try Data(contentsOf:destination) == Data("replacement".utf8))
    }
}

extension Repository {
    func installAnnotationTestTrigger() throws {try db.execute("CREATE TEMP TRIGGER fail_annotations BEFORE INSERT ON features WHEN NEW.label = 'fail' BEGIN SELECT RAISE(ABORT, 'test failure'); END")}
    func removeAnnotationTestTrigger() throws {try db.execute("DROP TRIGGER fail_annotations")}
}
