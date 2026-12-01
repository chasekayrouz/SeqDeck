import SwiftUI
import AppKit
import SeqDeckCore

struct AnnotationEditorRequest: Identifiable {
    enum Baseline {
        case saved(AnnotationSnapshot)
        case scratch(DNARecord, revision: UUID)

        var record: DNARecord {
            switch self {
            case .saved(let snapshot): return snapshot.record
            case .scratch(let record, _): return record
            }
        }
    }

    let id = UUID()
    let baseline: Baseline
    let feature: SequenceFeature?
    let selection: Range<Int>?
    var region: SequenceRegion?
    var lastRegion: SequenceRegion?
    var record: DNARecord { baseline.record }

    init(baseline: AnnotationSnapshot, feature: SequenceFeature?, selection: Range<Int>?,
         region: SequenceRegion? = nil, lastRegion: SequenceRegion? = nil) {
        self.init(baseline: .saved(baseline), feature: feature, selection: selection, region: region, lastRegion: lastRegion)
    }

    init(baseline: Baseline, feature: SequenceFeature?, selection: Range<Int>?,
         region: SequenceRegion?, lastRegion: SequenceRegion?) {
        self.baseline = baseline
        self.feature = feature
        self.selection = selection
        self.region = region
        self.lastRegion = lastRegion
    }
}
/// The feature editor: identity, segment location, CDS options, display colors and
/// every qualifier. It commits once on Save through `commitAnnotations` (one version,
/// one undo step). Untouched locations and qualifiers keep their exact stored text.
struct AnnotationEditor: View {
    @ObservedObject var model:AppModel
    let request:AnnotationEditorRequest
    @State private var type="misc_feature"
    /// Name shown while no /label row exists (the feature's current display name).
    @State private var nameFallback=""
    @State private var qualifiers=[QualifierDraft]()
    @State private var segments=[SegmentRow]()
    @State private var kind=LocationDraft.Kind.join
    @State private var initialLocation:LocationDraft?
    @State private var separateReverse=false
    @State private var refreshTranslation=false
    @State private var formError:String?
    @State private var saving=false
    @FocusState private var nameFocused:Bool
    @Environment(\.dismiss) private var dismiss
    private var record:DNARecord {request.record}
    /// The latest non-feature selection on this record, even if a feature is selected now.
    private var lastRegion: SequenceRegion? { request.lastRegion }
    private var readOnlyReason:String? {request.feature.flatMap{LocationDraft.readOnlyReason($0.location)}}
    private static let commonTypes=["CDS","gene","promoter","terminator","rep_origin","primer_bind","protein_bind","RBS","enhancer","polyA_signal","sig_peptide","LTR","misc_feature"]

    var body:some View {
        VStack(spacing:0) {
            HStack(alignment:.firstTextBaseline) {
                Text(request.feature == nil ? "New Annotation":"Edit Annotation").font(.title3.weight(.semibold))
                Spacer()
                Text("\(record.summary.name) · \(record.bases.count.formatted()) bp · \(record.topology.rawValue)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.padding(.horizontal,20).padding(.vertical,14)
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:16) {
                    section("Identity") {identity}
                    section("Location") {location}
                    if type == "CDS" {section("Coding Sequence") {codingOptions}}
                    section("Appearance") {appearance}
                    section("Qualifiers") {QualifierListEditor(rows:$qualifiers)}
                }.padding(20)
            }
            Divider()
            HStack(spacing:12) {
                if let formError {
                    Label(formError,systemImage:"exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(3).fixedSize(horizontal:false,vertical:true)
                } else if request.feature != nil {
                    Text("One undo step · the original import stays unchanged").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel"){dismiss()}.keyboardShortcut(.cancelAction).disabled(saving)
                Button("Save"){save()}.keyboardShortcut(.defaultAction).disabled(saving)
            }.padding(.horizontal,20).padding(.vertical,12)
        }
        .textFieldStyle(.roundedBorder)
        .frame(minWidth:700,idealWidth:780,maxWidth:1200,minHeight:480,idealHeight:640,maxHeight:1200)
        .interactiveDismissDisabled(saving)
        .onAppear{load();DispatchQueue.main.async{nameFocused=true}}
    }

    private func section<Content:View>(_ title:String,@ViewBuilder _ content:() -> Content) -> some View {
        GroupBox {content().padding(10).frame(maxWidth:.infinity,alignment:.leading)} label: {Text(title).font(.headline)}
    }

    private var identity:some View {
        Grid(alignment:.leading,horizontalSpacing:12,verticalSpacing:10) {
            GridRow {
                Text("Name").gridColumnAlignment(.trailing)
                TextField("Name",text:name,prompt:Text("Feature name")).focused($nameFocused)
            }
            GridRow {
                Text("Type")
                HStack {
                    TextField("Type",text:$type).font(.system(.body,design:.monospaced)).frame(maxWidth:220)
                    Menu("Common Types") {ForEach(Self.commonTypes,id:\.self){value in Button(value){type=value}}}.fixedSize()
                    Spacer(minLength:0)
                }
            }
            if let feature=request.feature {
                GridRow {
                    Text("Provenance").foregroundStyle(.secondary)
                    Text(feature.provenance).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2)
                }
            }
        }
    }

    @ViewBuilder private var location:some View {
        if let reason=readOnlyReason, let feature=request.feature {
            VStack(alignment:.leading,spacing:8) {
                Text(feature.rawLocation).font(.system(.body,design:.monospaced)).textSelection(.enabled)
                    .padding(8).frame(maxWidth:.infinity,alignment:.leading).background(.quaternary.opacity(0.5),in:RoundedRectangle(cornerRadius:6))
                Text(reason+" It is preserved exactly and can't be edited here; name, type, colors and qualifiers remain editable.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        } else {
            LocationEditor(rows:$segments,kind:$kind,length:record.bases.count,circular:record.topology == .circular,preview:locationPreview,lastRegion:lastRegion)
        }
    }

    private var codingOptions:some View {
        VStack(alignment:.leading,spacing:10) {
            Grid(alignment:.leading,horizontalSpacing:12,verticalSpacing:10) {
                GridRow {
                    Text("Reading frame").gridColumnAlignment(.trailing)
                    Picker("Reading frame",selection:first("codon_start",default:"1")) {
                        ForEach(frameChoices,id:\.self){Text($0).tag($0)}
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                GridRow {
                    Text("Genetic code")
                    Picker("Genetic code",selection:first("transl_table",default:"1")) {
                        ForEach(tableChoices,id:\.self){value in Text(value == "1" ? "1 · Standard" : value == "11" ? "11 · Bacterial, archaeal and plant plastid" : value).tag(value)}
                    }.labelsHidden().fixedSize()
                }
            }
            Toggle("Refresh /translation from DNA",isOn:$refreshTranslation)
            Text("Location, strand, type or frame/code changes invalidate the old translation automatically. Previous protein values remain in notes; the original file stays unchanged.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }
    private var frameChoices:[String] {Array(Set(["1","2","3"]+[qualifiers.first("codon_start") ?? "1"])).sorted()}
    private var tableChoices:[String] {
        let current=qualifiers.first("transl_table") ?? "1"
        return ["1","11"]+(["1","11"].contains(current) ? []:[current])
    }

    private var appearance:some View {
        let forward=qualifiers.first("ApEinfo_fwdcolor")
        let typeColor=FeatureTypeColors.color(for:type.trimmingCharacters(in:.whitespaces))
        return Grid(alignment:.leading,horizontalSpacing:12,verticalSpacing:12) {
            GridRow {
                Text("Color").gridColumnAlignment(.trailing)
                ColorSwatchPicker(hex:Binding(get:{forward},set:{setForward($0)}),defaultColor:typeColor,defaultTitle:"Default for \(type)")
            }
            GridRow {
                Text("Reverse strand")
                VStack(alignment:.leading,spacing:8) {
                    Toggle("Use a different color on the reverse strand",isOn:Binding(get:{separateReverse},set:{setSeparateReverse($0)}))
                    if separateReverse {
                        ColorSwatchPicker(hex:Binding(get:{qualifiers.first("ApEinfo_revcolor")},set:{value in if let value {qualifiers.setFirst("ApEinfo_revcolor",value)} else {setSeparateReverse(false)}}),
                                          defaultColor:FeatureColors.color(hex:forward) ?? typeColor,defaultTitle:"Same as forward")
                    }
                }
            }
            GridRow {
                Color.clear.frame(width:1,height:1)
                Text("Saved as /ApEinfo_fwdcolor and /ApEinfo_revcolor (#RRGGBB), kept in GenBank export. Default uses the type color from Settings.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
    private func setForward(_ hex:String?) {
        if separateReverse {
            if let hex {qualifiers.setFirst("ApEinfo_fwdcolor",hex)} else {qualifiers.removeAll{$0.key == "ApEinfo_fwdcolor"}}
        } else {qualifiers.setDisplayColor(hex)}
    }
    private func setSeparateReverse(_ on:Bool) {
        separateReverse=on
        let forward=qualifiers.first("ApEinfo_fwdcolor")
        if on {
            if qualifiers.first("ApEinfo_revcolor") == nil {
                qualifiers.setFirst("ApEinfo_revcolor",forward ?? FeatureColors.hex(FeatureTypeColors.color(for:type)) ?? FeatureColors.palette[0].hex)
            }
        } else if let forward, request.feature?.qualifiers.contains(where:{$0.key == "ApEinfo_revcolor"}) == true {
            // ApE files carry both colors; keep the pair in step rather than dropping one.
            qualifiers.setFirst("ApEinfo_revcolor",forward)
        } else {qualifiers.removeAll{$0.key == "ApEinfo_revcolor"}}
    }

    /// Name edits the first /label (adding one only when the name actually changes).
    private var name:Binding<String> {
        Binding(get:{qualifiers.first("label") ?? nameFallback},
                set:{value in
                    if qualifiers.contains(where:{$0.key == "label"}) || value != nameFallback {qualifiers.setFirst("label",value)}
                })
    }
    /// First-occurrence qualifier with an implied default: choosing the default adds nothing.
    private func first(_ key:String,default implied:String) -> Binding<String> {
        Binding(get:{qualifiers.first(key) ?? implied},
                set:{value in if qualifiers.contains(where:{$0.key == key}) || value != implied {qualifiers.setFirst(key,value)}})
    }

    /// Generated text, or the original spelling when the segments are unchanged.
    private var locationPreview:(text:String?,error:String?,unchanged:Bool) {
        do {
            let draft=try SegmentRow.draft(segments,kind:kind)
            if let feature=request.feature, draft == initialLocation {return (feature.rawLocation,nil,true)}
            return (try draft.expression(length:record.bases.count,topology:record.topology),nil,false)
        } catch {return (nil,error.localizedDescription,false)}
    }

    private func load() {
        guard let f=request.feature else {
            if let region=request.region {segments=[SegmentRow(region:region)]}
            else {
                let range=request.selection ?? 0..<1
                segments=[SegmentRow(start:String(range.lowerBound+1),end:String(range.upperBound))]
            }
            return
        }
        type=f.type;nameFallback=f.displayLabel
        qualifiers=[QualifierDraft](qualifiers:f.qualifiers)
        if let draft=LocationDraft(location:f.location,length:record.bases.count,topology:record.topology) {
            initialLocation=draft;kind=draft.kind;segments=draft.segments.map(SegmentRow.init)
        }
        let forward=f.values("ApEinfo_fwdcolor").first, reverse=f.values("ApEinfo_revcolor").first
        separateReverse=reverse != nil && reverse?.caseInsensitiveCompare(forward ?? "") != .orderedSame
    }

    private func save() {
        formError=nil
        do {
            let length=record.bases.count
            let type=self.type.trimmingCharacters(in:.whitespaces)
            var locationText:String?
            if readOnlyReason == nil {
                let draft=try SegmentRow.draft(segments,kind:kind)
                if request.feature == nil || draft != initialLocation {locationText=try draft.expression(length:length,topology:record.topology)}
            }
            if let problem=qualifiers.lazy.compactMap(QualifierListEditor.problem).first {throw SeqDeckError.message(problem)}
            let built=try qualifiers.qualifiers()
            // The stored label stays exactly as it was unless the preferred name
            // (/label, /gene, /standard_name, /product) changed; a type-named feature follows its type.
            func preferred(_ q:[FeatureQualifier]) -> String? {
                ["label","gene","standard_name","product"].lazy.compactMap{key in q.first{$0.key == key}?.value}.first{!$0.isEmpty}
            }
            let label:String
            if let old=request.feature {
                label=preferred(built) == preferred(old.qualifiers) ? (old.label == old.type ? type:old.label) : (preferred(built) ?? type)
            } else {label=preferred(built) ?? ""}
            guard !label.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                nameFocused=true;throw SeqDeckError.message("Enter a name for this annotation.")
            }
            let feature:SequenceFeature
            if let old=request.feature {feature=try old.edited(type:type,label:label,location:locationText,qualifiers:built,length:length)}
            else {feature=try AnnotationForms.newFeature(type:type,label:label,location:locationText ?? "",qualifiers:built,length:length)}
            var features=request.record.features
            if let index=features.firstIndex(where:{$0.id == feature.id}) {features[index]=feature} else {features.append(feature)}
            saving=true
            let id=feature.id, name=request.feature == nil ? "Create Annotation":"Edit Annotation",refresh=refreshTranslation
            Task {
                do {try await model.commitEditedFeatures(request,features:features,selecting:id,name:name,refreshTranslation:refresh);dismiss()}
                catch {formError=error.localizedDescription;saving=false}
            }
        } catch {formError=error.localizedDescription}
    }
}

extension AppModel {
    func canEditAnnotation(_ record: DNARecord) -> Bool {
        canMutate && record.summary.deletedAt == nil && dnaDraft == nil && !importPresentationBlocked
            && scratchTabs[record.id]?.saving != true
    }

    /// Returns the task reading a saved record's baseline, or nil when the editor opened at once or not at all.
    @discardableResult func editAnnotation(create:Bool = false) -> Task<Void, Never>? {
        guard let record = active, canEditAnnotation(record) else { return nil }
        let feature = create ? nil : record.features.first { $0.id == selectedFeatureID }
        let region = annotationRegion
        guard create ? region != nil && !comparisonVisible : feature != nil else { return nil }
        pinActiveTab()
        let selection = selectedBases
        let last = inspectionStates[record.id]?.lastRegion
        let lastRegion = last?.length == record.summary.length ? last : nil
        if let tab = scratchTabs[record.id] {
            annotationEditor = AnnotationEditorRequest(baseline: .scratch(record, revision: tab.revision), feature: feature,
                                                       selection: selection, region: region, lastRegion: lastRegion)
            return nil
        }
        return Task {
            do {
                guard let repository else{return}
                let baseline=try await repository.annotationSnapshot(recordID:record.id)
                // A full restore or an approved quit may have started during the read.
                guard activeID == record.id, dnaDraft == nil, !sheetsLocked, !importPresentationBlocked else{return}
                guard baseline.record.sha256 == record.sha256,baseline.record.topology == record.topology,
                      feature == nil || baseline.record.features.contains(where:{$0.id == feature!.id}) else {throw SeqDeckError.message("Record or annotation changed; reopen it before editing.")}

                annotationEditor=AnnotationEditorRequest(baseline:baseline,feature:feature.flatMap {old in baseline.record.features.first{$0.id == old.id}},selection:selection,region:region,
                                                         lastRegion: lastRegion)
            } catch {self.error=error.localizedDescription}
        }
    }
    /// Apply the editor’s complete feature list as one Undo step.
    func commitEditedFeatures(_ request:AnnotationEditorRequest,features:[SequenceFeature],selecting id:String?,name:String,refreshTranslation:Bool=false) async throws {
        guard canMutate,let repository else{throw SeqDeckError.message("Repository is busy.")}
        busy=true;defer{busy=false}
        var proposed=features
        if refreshTranslation,let id,let index=proposed.firstIndex(where:{$0.id == id}) {
            let feature=proposed[index],old=request.feature,record=request.record
            let worker=Task.detached(priority:.userInitiated) {
                try Task.checkCancellation()
                return try AnnotationForms.refreshingTranslation(feature,old:old,record:record)
            }
            proposed[index]=try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
            try Task.checkCancellation()
        }
        switch request.baseline {
        case .saved(let baseline):
            try await repository.commitAnnotations(baseline: baseline, features: proposed, name: name)
            try await annotationsChanged(recordID: request.record.id, selectedID: id)
        case .scratch(let record, let revision):
            guard let tab = scratchTabs[record.id], tab.revision == revision, !tab.saving else {
                throw SeqDeckError.message("This scratch tab changed. Reopen the annotation editor to review it again.")
            }
            let updated = try tab.content.sequence.editingAnnotations(proposed)
            guard updated.record.features != tab.record.features else { return }
            recordScratchEdit(record.id, content: ScratchTab.Content(sequence: updated, pastedText: tab.content.pastedText),
                              name: name, selecting: id)
            message = "Annotations updated in the scratch tab · Undo available"
        }
    }
    func commitAnnotation(_ request:AnnotationEditorRequest,edit:AnnotationEdit) async throws {
        guard canMutate,let repository else{throw SeqDeckError.message("Repository is busy.")}
        busy=true;defer{busy=false}
        guard case .saved(let baseline) = request.baseline else {
            throw SeqDeckError.message("Use the annotation editor to update a scratch tab.")
        }
        let id=try await repository.saveAnnotation(baseline:baseline,featureID:request.feature?.id,edit:edit)
        try await annotationsChanged(recordID:request.record.id,selectedID:id)
    }
    func deleteSelectedAnnotation() {
        guard let record = active, canEditAnnotation(record), let id = selectedFeatureID else { return }
        if let tab = scratchTabs[record.id] {
            do {
                let updated = try tab.content.sequence.editingAnnotations(record.features.filter { $0.id != id })
                guard updated.record.features != record.features else { return }
                recordScratchEdit(record.id, content: ScratchTab.Content(sequence: updated, pastedText: tab.content.pastedText),
                                  name: "Delete Annotation")
            } catch { self.error = error.localizedDescription }
            return
        }
        Task {
            guard canMutate, let repository else{return};busy=true;defer{busy=false}
            do {
                let baseline=try await repository.annotationSnapshot(recordID:record.id)
                guard baseline.record.versionID == record.versionID else {throw SeqDeckError.message("Annotation changed; reopen before deleting.")}
                try await repository.deleteAnnotation(baseline:baseline,featureID:id)
                try await annotationsChanged(recordID:record.id,selectedID:nil)
            } catch {self.error=error.localizedDescription}
        }
    }
    func undoAnnotation(redo:Bool = false) async {
        guard canMutate,let repository,let id=activeID,annotationEditor == nil,dnaDraft == nil,!activeIsScratch,active?.summary.deletedAt == nil else{return}
        let expectedVersionID = active?.versionID
        busy=true;defer{busy=false}
        annotationStep = redo ? .redo : .undo; defer { annotationStep = .new }
        // Content Undo covers annotation, notes, topology and DNA operations alike.
        do {
            try await repository.undoAnnotation(recordID: id, redo: redo, expectedCurrentVersionID: expectedVersionID)
            try await annotationsChanged(recordID: id, selectedID: nil)
        }
        catch {self.error=error.localizedDescription;await refreshAnnotationUndo()}
    }
    func refreshAnnotationUndo() async {
        guard let repository, let record = active, !isScratchTab(record.id), record.summary.deletedAt == nil else {
            annotationUndo = nil
            return
        }
        let generation = contentGeneration
        let state = try? await repository.contentUndoState(recordID: record.id)
        if generation == contentGeneration, activeID == record.id, active?.versionID == record.versionID, self.repository === repository { annotationUndo = state }
    }
    func annotationsChanged(recordID:String,selectedID:String?) async throws {
        // Any annotation change (including delete and undo) pins a preview tab so its
        // session undo history is not discarded by the next library click.
        if previewID == recordID { previewID = nil }
        let shown = tabs.first { $0.id == recordID }, shownVersion = shown?.versionID
        // The name of the content operation an Undo or Redo is about to reverse.
        let reversed = annotationStep == .new ? nil : (annotationStep == .redo ? annotationUndo?.redo : annotationUndo?.undo)
        guard let repository else{libraryUndo.noteAnnotation(recordID: recordID, annotationStep);return}
        let record:DNARecord
        do {record=try await repository.record(id:recordID)}
        catch {
            library.didCommit(from: self, ids: [recordID])
            libraryUndo.noteAnnotation(recordID: recordID, annotationStep)
            throw error
        }
        // A save that changed nothing writes no version and no undo step. Stamping it
        // would make ⌘Z skip a newer library change and would end library Redo.
        if record.versionID != shownVersion { libraryUndo.noteAnnotation(recordID: recordID, annotationStep) }
        if let index=tabs.firstIndex(where:{$0.id == recordID}) {tabs[index]=record}
        canvasGeneration += 1
        clearImageExport(recordID: recordID)
        // Annotation-only changes keep the comparison and refresh its protein effects.
        let comparisonCleared=rebindComparison(record)
        var state = inspectionStates[recordID] ?? RecordInspectionState()
        if comparisonCleared || comparisons[recordID] == nil { state.comparisonVisible = false }
        if state.motif.running {
            motifTasks[recordID]?.cancel(); motifTasks[recordID] = nil
            state.motif.generation = UUID(); state.motif.running = false
            state.motif.message = "Search interrupted by annotation change"
        }
        if let selectedID, let feature = record.features.first(where: { $0.id == selectedID }) {
            state.coordinates.select(SequenceSelection(feature: feature, length: record.summary.length, circular: record.topology == .circular), length: record.summary.length)
            state.motif.current = nil
        } else if case .feature = state.coordinates.selected?.source { state.coordinates.clear() }
        storeInspection(state, for: recordID)
        // Refresh sequence-dependent views after undoing or redoing a DNA operation.
        let dnaChanged = shown.map { refreshAfterDNAChange(from: $0, to: record) } ?? false
        library.didCommit(from: self, ids: [recordID], rescan: dnaChanged)
        await refresh(rescanSequence:dnaChanged);await refreshAnnotationUndo()
        if let reversed {
            message = (annotationStep == .redo ? "Redid " : "Undid ") + reversed + (comparisonCleared ? " · comparison session cleared" : "")
        } else {
            message=comparisonCleared ? "Annotations saved · comparison session cleared · Undo available" : "Annotations saved · Undo available"
        }
    }
    func promptGenBankExport(_ id:String) {
        guard let repository,exportAllowed("Export GenBank") else{return}
        Task {
            do {
                // Bytes and suggested name come from one version.
                let export=try await repository.genbankExport(recordID:id)
                guard exportAllowed("Export GenBank") else{return}
                let panel=NSSavePanel();panel.title="Export Current Record as GenBank"
                panel.message="Current DNA and annotations. Original Source export remains separate and byte-exact."
                panel.nameFieldStringValue=export.name+".gb"
                guard panel.runModal() == .OK,let url=panel.url,exportAllowed("Export GenBank",saving:true) else{return}
                try SafeExport.write(export.data,to:url,protecting:libraryDirectory);message="Exported current GenBank record"
            } catch {self.error=error.localizedDescription}
        }
    }
}
