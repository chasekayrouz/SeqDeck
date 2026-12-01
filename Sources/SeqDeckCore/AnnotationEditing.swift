import Foundation

/// Optimistic baseline for a committed form, bound to this repository lifetime.
public struct AnnotationSnapshot: Sendable {
    public let record: DNARecord
    let epoch: UUID
    let revision: Int
}
public struct AnnotationEdit: Sendable {
    public var type: String
    public var label: String
    /// nil preserves the full existing expression AND its original spelling.
    public var locationText: String?
    /// Only the first occurrence of explicitly supplied keys changes. All others retain order/raw data.
    public var qualifiers: [String: String]
    public var refreshTranslation: Bool
    public init(type: String, label: String, locationText: String? = nil, qualifiers: [String:String] = [:], refreshTranslation: Bool = false) {
        self.type=type; self.label=label; self.locationText=locationText; self.qualifiers=qualifiers; self.refreshTranslation=refreshTranslation
    }
}
/// One undoable content operation, as the immutable versions before and after it. Undo
/// memory is independent of sequence length, and undo is exact by construction.
struct ContentTransition { let before: String; let after: String; let name: String }
/// A record's session undo stack, shared by annotation, notes, topology and DNA operations.
/// `headVersionID` is the version it describes; renames advance it because undo never renames.
struct ContentHistory { var undo=[ContentTransition](); var redo=[ContentTransition](); var headVersionID: String? }
public struct AnnotationUndoState: Sendable { public let undo: String?; public let redo: String? }

extension SequenceFeature {
    func replacing(ordinal: Int? = nil, type: String? = nil, label: String? = nil, rawLocation: String? = nil,
                   location: FeatureLocation? = nil, qualifiers: [FeatureQualifier]? = nil, provenance: String? = nil) -> Self {
        Self(id:id,ordinal:ordinal ?? self.ordinal,type:type ?? self.type,label:label ?? self.label,
             rawLocation:rawLocation ?? self.rawLocation,location:location ?? self.location,
             qualifiers:qualifiers ?? self.qualifiers,provenance:provenance ?? self.provenance)
    }
}
public enum AnnotationForms {
    public static func location(start: Int, end: Int, reverse: Bool, length: Int, topology: Topology) throws -> String {
        guard (1...length).contains(start), (1...length).contains(end) else {throw SeqDeckError.message("Coordinates must be between 1 and \(length).")}
        guard start <= end || topology == .circular else {throw SeqDeckError.message("Crossing the origin requires explicitly circular DNA.")}
        let span=start <= end ? "\(start)..\(end)" : "join(\(start)..\(length),1..\(end))"
        return reverse ? "complement(\(span))" : span
    }
    public static func simpleLocation(_ feature: SequenceFeature, length: Int, topology: Topology) -> (start:Int,end:Int,reverse:Bool)? {
        var location=feature.location; var reverse=false
        if case .complement(let inner)=location {location=inner;reverse=true}
        if case let .span(start,end,false,false)=location {return(start+1,end,reverse)}
        if topology == .circular, case .join(let parts)=location, parts.count == 2,
           case let .span(start,end,false,false)=parts[0], case let .span(a,b,false,false)=parts[1],end == length,a == 0,start >= b {
            return(start+1,b,reverse)
        }
        return nil
    }
    static func qualifier(_ key:String,_ value:String)->FeatureQualifier {
        FeatureQualifier(key:key,value:value,raw:"/\(key)=\"\(value.replacingOccurrences(of:"\"",with:"\"\""))\"")
    }
    static func apply(_ edit:AnnotationEdit,to old:SequenceFeature,record:DNARecord,isNew:Bool) throws -> SequenceFeature {
        let validKey: (String)->Bool = { !$0.isEmpty && $0.utf8.allSatisfy { "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-'".utf8.contains($0) } }
        guard validKey(edit.type),edit.type.count <= 15,!edit.label.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !edit.label.contains(where:{$0.isNewline || $0.asciiValue == 0}) else {throw SeqDeckError.message("Use a feature type (up to 15 letters/digits/_/-) and a nonempty single-line label.")}
        var raw=old.rawLocation, location=old.location
        if let new=edit.locationText, isNew || new != old.rawLocation {
            guard isNew || simpleLocation(old,length:record.bases.count,topology:record.topology) != nil else {throw SeqDeckError.message("This complex location is preserved read-only. Label and qualifier edits remain available.")}
            location=try LocationParser.parse(new,length:record.bases.count)
            let probe=old.replacing(rawLocation:new,location:location)
            guard simpleLocation(probe,length:record.bases.count,topology:record.topology) != nil else {throw SeqDeckError.message("Use a simple span or circular origin-spanning join in the editor.")}
            raw=new
        }
        let allowed=Set(["note","gene","product","codon_start","transl_table","ApEinfo_fwdcolor"])
        guard Set(edit.qualifiers.keys).isSubset(of:allowed) else {throw SeqDeckError.message("Unsupported editable qualifier; original qualifiers are retained.")}
        var qualifiers=old.qualifiers
        var changes=edit.qualifiers
        if edit.label != old.displayLabel || isNew {changes["label"]=edit.label}
        for key in changes.keys.sorted() {
            let value=changes[key]!
            guard !value.unicodeScalars.contains(where:{$0.value < 32 && $0.value != 10}) else {throw SeqDeckError.message("Unsupported control character in /\(key).")}
            // GenBank prose folding treats physical newlines as spaces. Normalize only edited values explicitly.
            let normalized=value.replacingOccurrences(of:"\n",with:" ")
            if let index=qualifiers.firstIndex(where:{$0.key == key}) {
                if qualifiers[index].value != normalized {qualifiers[index]=qualifier(key,normalized)}
            } else if !normalized.isEmpty {qualifiers.append(qualifier(key,normalized))}
        }
        if let value=changes["codon_start"], !["1","2","3"].contains(value) {throw SeqDeckError.message("CDS frame must be 1, 2 or 3.")}
        if let value=changes["transl_table"], (Int(value) ?? 0) < 1 {throw SeqDeckError.message("Genetic code must be a positive NCBI table number.")}
        if let value=changes["ApEinfo_fwdcolor"],!value.isEmpty {
            guard value.count == 7,value.first == "#",UInt32(value.dropFirst(),radix:16) != nil else {throw SeqDeckError.message("Display color must be #RRGGBB or empty.")}
        }
        let changedBiology=location != old.location || edit.type != old.type || ["codon_start","transl_table"].contains { key in qualifiers.filter{$0.key == key} != old.qualifiers.filter{$0.key == key} }
        if changedBiology && old.qualifiers.contains(where:{["transl_except","exception","ribosomal_slippage"].contains($0.key)}) {
            throw SeqDeckError.message("Location/type/frame/code changes are not supported for translation-exception features. Their coordinates and qualifiers remain intact; label/note edits are available.")
        }
        let refresh=edit.refreshTranslation || changedBiology || (isNew && edit.type == "CDS")
        if refresh {
            let previous=qualifiers.filter{$0.key == "translation"}
            qualifiers.removeAll{$0.key == "translation"}
            for q in previous {qualifiers.append(qualifier("note","SeqDeck previous /translation (superseded annotation): \(q.value ?? "")"))}
        }
        var result=old.replacing(type:edit.type,label:edit.label,rawLocation:raw,location:location,qualifiers:qualifiers)
        if edit.refreshTranslation,edit.type == "CDS",Translation.evaluate(result,bases:record.bases)?.derived == nil {
            throw SeqDeckError.message("Cannot derive this CDS reliably. Original translation was not changed.")
        }
        if refresh,let translated=Translation.evaluate(result,bases:record.bases)?.derived {
            let protein=translated.hasSuffix("*") ? String(translated.dropLast()):translated
            if !protein.isEmpty {qualifiers.append(qualifier("translation",protein));result=result.replacing(qualifiers:qualifiers)}
        }
        if result != old {result=result.replacing(provenance:isNew ? "Created in SeqDeck" : old.provenance + (old.provenance.contains("; edited in SeqDeck") ? "":"; edited in SeqDeck"))}
        return result
    }
}

extension AnnotationForms {
    static let qualifierKey: (String) -> Bool = { key in
        !key.isEmpty && key.count <= 40 && key.utf8.allSatisfy { "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-'".utf8.contains($0) }
    }
    /// Builds a qualifier from user input. Values keep their text (newlines become spaces,
    /// as GenBank folds them); nil is a flag such as /pseudo.
    public static func makeQualifier(_ key: String, _ value: String?) throws -> FeatureQualifier {
        guard qualifierKey(key) else { throw SeqDeckError.message("Qualifier names use letters, digits, _ or -.") }
        guard let value else { return FeatureQualifier(key: key, value: nil, raw: "/\(key)") }
        guard !value.unicodeScalars.contains(where: {
            ($0.properties.generalCategory == .control || CharacterSet.newlines.contains($0)) && $0.value != 10
        }) else { throw SeqDeckError.message("Unsupported control character in /\(key).") }
        return qualifier(key, value.replacingOccurrences(of: "\n", with: " "))
    }
    /// A new feature for a commit. The location is parsed from INSDC text (one-based), so
    /// the stored expression and its spelling always agree.
    public static func newFeature(type: String, label: String, location: String, qualifiers: [FeatureQualifier] = [],
                                  provenance: String = "Created in SeqDeck", length: Int) throws -> SequenceFeature {
        SequenceFeature(id: UUID().uuidString, ordinal: 0, type: type, label: label, rawLocation: location,
                        location: try LocationParser.parse(location, length: length), qualifiers: qualifiers, provenance: provenance)
    }
    /// Refuses a changed or new feature the editor could not have written: invalid type or
    /// label, a location that does not match its text or fit the DNA, or invalid qualifier
    /// names, frame, code or display colors. A value carried over unchanged from `old` (an
    /// imported ApE color name, say) is not re-checked, so stored annotations never block
    /// unrelated edits.
    static func validate(_ new: SequenceFeature, old: SequenceFeature?, length: Int) throws {
        let validType = !new.type.isEmpty && new.type.count <= 15 && qualifierKey(new.type)
        let validLabel = !new.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !new.label.contains(where: { $0.isNewline || $0.asciiValue == 0 })
        guard validType || new.type == old?.type, validLabel || new.label == old?.label else {
            throw SeqDeckError.message("Use a feature type (up to 15 letters/digits/_/-) and a nonempty single-line label.")
        }
        guard UUID(uuidString: new.id) != nil else { throw SeqDeckError.message("Feature identity is invalid.") }
        guard new.location == (try LocationParser.parse(new.rawLocation, length: length)) else {
            throw SeqDeckError.message("The location does not match its text.")
        }
        try new.location.validate(length: length)
        let kept = old?.qualifiers ?? []
        for qualifier in new.qualifiers where !qualifierKey(qualifier.key) && !kept.contains(qualifier) { throw SeqDeckError.message("Invalid qualifier /\(qualifier.key).") }
        func edited(_ key: String) -> Bool { new.qualifiers.filter { $0.key == key } != kept.filter { $0.key == key } }
        if edited("codon_start"), let value = new.values("codon_start").first, !["1", "2", "3"].contains(value) { throw SeqDeckError.message("CDS frame must be 1, 2 or 3.") }
        if edited("transl_table"), let value = new.values("transl_table").first, (Int(value) ?? 0) < 1 { throw SeqDeckError.message("Genetic code must be a positive NCBI table number.") }
        for key in ["ApEinfo_fwdcolor", "ApEinfo_revcolor"] where edited(key) {
            if let value = new.values(key).first, !value.isEmpty, !(value.count == 7 && value.first == "#" && UInt32(value.dropFirst(), radix: 16) != nil) {
                throw SeqDeckError.message("Display colors must be #RRGGBB.")
            }
        }
    }
    /// Applies the editor's integrity rules (`validate`) to any changed feature;
    /// translation-exception features keep their biology, and a changed CDS supersedes
    /// /translation into a note before a fresh derivation is stored.
    static func reconcile(_ new: SequenceFeature, old: SequenceFeature?, record: DNARecord) throws -> SequenceFeature {
        if let old, new == old { return old }
        try validate(new, old: old, length: record.bases.count)
        guard let old else {
            var feature = new
            if feature.type == "CDS", !feature.qualifiers.contains(where: { $0.key == "translation" }),
               let protein = Translation.evaluate(feature, bases: record.bases)?.derived {
                let trimmed = protein.hasSuffix("*") ? String(protein.dropLast()) : protein
                if !trimmed.isEmpty { feature = feature.replacing(qualifiers: feature.qualifiers + [qualifier("translation", trimmed)]) }
            }
            return feature
        }
        let changedBiology = new.location != old.location || new.type != old.type ||
            ["codon_start", "transl_table"].contains { key in new.qualifiers.filter { $0.key == key } != old.qualifiers.filter { $0.key == key } }
        var qualifiers = new.qualifiers
        if changedBiology {
            if old.qualifiers.contains(where: { ["transl_except", "exception", "ribosomal_slippage"].contains($0.key) }) {
                throw SeqDeckError.message("Location/type/frame/code changes are not supported for translation-exception features.")
            }
            let previous = qualifiers.filter { $0.key == "translation" }
            qualifiers.removeAll { $0.key == "translation" }
            for q in previous { qualifiers.append(qualifier("note", "SeqDeck previous /translation (superseded annotation): \(q.value ?? "")")) }
            if new.type == "CDS", let protein = Translation.evaluate(new.replacing(qualifiers: qualifiers), bases: record.bases)?.derived {
                let trimmed = protein.hasSuffix("*") ? String(protein.dropLast()) : protein
                if !trimmed.isEmpty { qualifiers.append(qualifier("translation", trimmed)) }
            }
        }
        let provenance = old.provenance.contains("; edited in SeqDeck") ? old.provenance : old.provenance + "; edited in SeqDeck"
        return new.replacing(qualifiers: qualifiers, provenance: provenance)
    }

    static func reconcile(_ proposed: [SequenceFeature], record: DNARecord) throws -> [SequenceFeature] {
        let previous = Dictionary(record.features.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard Set(proposed.map(\.id)).count == proposed.count else {
            throw SeqDeckError.message("Duplicate feature identity; no changes were saved.")
        }
        return try proposed.enumerated().map { ordinal, feature in
            try reconcile(feature.replacing(ordinal: ordinal), old: previous[feature.id]?.replacing(ordinal: ordinal), record: record)
        }
    }
}

extension Repository {
    /// Commits a whole edited feature list as ONE version and ONE undo step (bulk edits,
    /// qualifier and segment editing, ORF and library annotation). Unchanged features keep
    /// their exact stored form; every changed or new one passes `reconcile`.
    @discardableResult public func commitAnnotations(baseline: AnnotationSnapshot, features proposed: [SequenceFeature], name: String) throws -> [String] {
        try annotationTransaction {
            try checkExternalAnnotationWrites()
            let record = try checkedBaseline(baseline)
            let after = try AnnotationForms.reconcile(proposed, record: record)
            if after != record.features {
                let version = try writeAnnotations(recordID: record.id, features: after, length: record.bases.count)
                remember(recordID: record.id, before: record.versionID, after: version.id, name: name)
            }
            return after.map(\.id)
        }
    }

    /// One BEGIN IMMEDIATE transaction for a content operation; on failure the session undo
    /// stacks return to their state before it.
    func annotationTransaction<T>(_ operation:() throws -> T) throws -> T {
        let epoch=annotationEpoch, histories=contentHistories, revisions=annotationRevisions
        do {return try db.transaction(operation)}
        catch {
            if epoch == annotationEpoch {contentHistories=histories;annotationRevisions=revisions}
            throw error
        }
    }
    func invalidateContentHistory() {annotationEpoch=UUID();contentHistories=[:];annotationRevisions=[:]}
    func checkExternalAnnotationWrites() throws {
        let version=try db.query("PRAGMA data_version").first?.int("data_version") ?? 0
        if let prior=annotationDataVersion,prior != version {invalidateContentHistory()}
        annotationDataVersion=version
    }
    public func annotationSnapshot(recordID:String) throws -> AnnotationSnapshot {
        try checkExternalAnnotationWrites()
        return AnnotationSnapshot(record:try record(id:recordID),epoch:annotationEpoch,revision:annotationRevisions[recordID,default:0])
    }
    /// The record's next content Undo and Redo (annotation, notes, topology and DNA operations).
    public func annotationUndoState(recordID:String) throws -> AnnotationUndoState {
        try checkExternalAnnotationWrites()
        let h=contentHistories[recordID]
        return AnnotationUndoState(undo:h?.undo.last?.name,redo:h?.redo.last?.name)
    }
    public func contentUndoState(recordID: String) throws -> AnnotationUndoState { try annotationUndoState(recordID: recordID) }
    public func discardAnnotationHistory(recordID:String) {contentHistories[recordID]=nil;annotationRevisions[recordID,default:0] += 1}
    @discardableResult public func saveAnnotation(baseline:AnnotationSnapshot,featureID:String?,edit:AnnotationEdit) throws -> String {
        try annotationTransaction {
            try checkExternalAnnotationWrites()
            let record=try checkedBaseline(baseline)
            let old:SequenceFeature
            if let featureID {
                guard let existing=record.features.first(where:{$0.id == featureID}) else {throw SeqDeckError.message("Annotation no longer exists.")};old=existing
            } else {
                guard let raw=edit.locationText else {throw SeqDeckError.message("Select a nucleotide region first.")}
                old=SequenceFeature(id:UUID().uuidString,ordinal:record.features.count,type:edit.type,label:edit.label,rawLocation:raw,
                    location:try LocationParser.parse(raw,length:record.bases.count),qualifiers:[],provenance:"Created in SeqDeck")
            }
            let feature=try AnnotationForms.apply(edit,to:old,record:record,isNew:featureID == nil)
            var after=record.features
            if let index=after.firstIndex(where:{$0.id == feature.id}) {after[index]=feature} else {after.append(feature)}
            if after != record.features {
                let version=try writeAnnotations(recordID:record.id,features:after,length:record.bases.count)
                remember(recordID:record.id,before:record.versionID,after:version.id,name:featureID == nil ? "Create Annotation":"Edit Annotation")
            }
            return feature.id
        }
    }
    public func deleteAnnotation(baseline:AnnotationSnapshot,featureID:String) throws {
        try annotationTransaction {
            try checkExternalAnnotationWrites();let record=try checkedBaseline(baseline)
            guard record.features.contains(where:{$0.id == featureID}) else {throw SeqDeckError.message("Annotation no longer exists.")}
            let after=record.features.filter{$0.id != featureID}.enumerated().map{$0.element.replacing(ordinal:$0.offset)}
            let version=try writeAnnotations(recordID:record.id,features:after,length:record.bases.count)
            remember(recordID:record.id,before:record.versionID,after:version.id,name:"Delete Annotation")
        }
    }
    /// Undo (or Redo) of the record's latest content operation of any kind. It appends an
    /// `undo` (`redo`) version reproducing the version before (after) that operation, keeping
    /// the current name, and records which version it reproduces. It never rewinds history,
    /// and refuses without writing when the head moved outside this history.
    public func undoAnnotation(recordID:String,redo:Bool = false,expectedCurrentVersionID:String? = nil) throws {
        try annotationTransaction {
            try checkExternalAnnotationWrites()
            guard var history=contentHistories[recordID],let change=(redo ? history.redo:history.undo).last else {throw SeqDeckError.message("No \(redo ? "redo":"undo") remains for this record.")}
            let current=try VersionStorage.current(db,recordID:recordID)
            guard expectedCurrentVersionID == nil || current.id == expectedCurrentVersionID else {
                throw SeqDeckError.message("This record changed in another window. Review the updated record before using Undo or Redo.")
            }
            let trashed=try db.query("SELECT deleted_at FROM records WHERE id = ?",[.text(recordID)]).first?.optionalString("deleted_at") != nil
            guard !trashed,current.id == history.headVersionID else {
                invalidateContentHistory();throw SeqDeckError.message("This record changed outside this history. Undo was discarded without overwriting data.")
            }
            let target=try VersionStorage.load(db,versionID:redo ? change.after:change.before)
            guard target.recordID == recordID else {throw SeqDeckError.message("Undo history belongs to another record. Nothing was changed.")}
            let step=ContentStep(reproduces:target.id,before:change.before,after:change.after)
            let version=try commitVersion(current:current,content:target.content.replacing(name:current.content.name),kind:redo ? .redo:.undo,
                                          operation:redo ? .redo(step):.undo(step))
            if redo {history.redo.removeLast();history.undo.append(change)} else {history.undo.removeLast();history.redo.append(change)}
            history.headVersionID=version.id;contentHistories[recordID]=history;annotationRevisions[recordID,default:0] += 1
        }
    }
    public func undoContent(recordID: String) throws { try undoAnnotation(recordID: recordID) }
    public func redoContent(recordID: String) throws { try undoAnnotation(recordID: recordID, redo: true) }
    private func checkedBaseline(_ baseline:AnnotationSnapshot) throws -> DNARecord {
        let record=try record(id:baseline.record.id)
        guard baseline.epoch == annotationEpoch,baseline.revision == annotationRevisions[record.id,default:0],
              baseline.record.versionID == record.versionID,
              baseline.record.features == record.features,baseline.record.sha256 == record.sha256,record.summary.deletedAt == nil else {
            throw SeqDeckError.message("This annotation form is stale or the record is in Trash. Reopen it; no changes were saved.")
        }
        return record
    }
    /// Pushes a committed operation; a stack that no longer describes `before` starts over.
    func remember(recordID:String,before:String,after:String,name:String) {
        var history=contentHistories[recordID] ?? ContentHistory()
        if let head=history.headVersionID, head != before {history=ContentHistory()}
        history.undo.append(ContentTransition(before:before,after:after,name:name));history.redo=[];history.headVersionID=after
        contentHistories[recordID]=history;annotationRevisions[recordID,default:0] += 1
    }
    private func writeAnnotations(recordID:String,features:[SequenceFeature],length:Int) throws -> RecordVersion {
        let current = try VersionStorage.current(db, recordID: recordID)
        guard current.content.bases.count == length else { throw SeqDeckError.message("Annotation length changed; no changes were saved.") }
        return try commitVersion(current: current, content: current.content.replacing(features: features), kind: .annotation)
    }
}
