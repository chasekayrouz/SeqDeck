import SwiftUI

struct MoveSheet: View {
    @ObservedObject var model: AppModel
    let request: MoveRequest
    @Environment(\.dismiss) private var dismiss
    @State private var destination = "root"
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title).font(.headline).lineLimit(2)
            TextField("Filter folders", text: $filter).textFieldStyle(.roundedBorder)
            List(selection: $destination) {
                Label("Repository root", systemImage: "tray").tag("root")
                ForEach(model.allowedFolderDestinations(for: request.target).sorted {
                    model.folderDisplayPath($0.id).localizedStandardCompare(model.folderDisplayPath($1.id)) == .orderedAscending
                }.filter { filter.isEmpty || model.folderDisplayPath($0.id).localizedCaseInsensitiveContains(filter) }) { folder in
                    Label(model.folderDisplayPath(folder.id), systemImage: "folder").tag(folder.id)
                }
            }.frame(height: 220).border(.quaternary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Move") {
                    let id: String? = destination == "root" ? nil : destination
                    Task {
                        switch request.target {
                        case .records(let ids): await model.moveRecords(ids: ids, folderID: id)
                        case .folder(let folder): await model.moveFolder(id: folder, parentID: id)
                        }
                    }
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!model.canMutate)
            }
        }.padding(18).frame(width: 420).background(Color(nsColor: .windowBackgroundColor))
    }
}
