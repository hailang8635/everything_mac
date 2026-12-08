import SwiftUI

struct PriorityFoldersView: View {
    @ObservedObject var model: SearchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("优先文件夹").font(.title2.bold())
            Text("目录从上到下优先扫描，搜索框为空时展示这些目录中的文件。")
                .foregroundStyle(.secondary)
            List(selection: $model.selectedPriorityFolder) {
                ForEach(model.draftPriorityFolders.indices, id: \.self) { position in
                    let path = model.draftPriorityFolders[position]
                    Label(path, systemImage: "folder")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                        .tag(position)
                }
            }
            .overlay {
                if model.draftPriorityFolders.isEmpty {
                    ContentUnavailableView("暂无优先文件夹", systemImage: "folder")
                }
            }
            .disabled(model.savingPriorityFolders)

            if let error = model.priorityEditorError {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Button("添加文件夹…") { model.choosePriorityFolder() }
                Button("移除") { model.removePriorityFolder() }
                    .disabled(model.selectedPriorityFolder == nil)
                Button("上移", systemImage: "arrow.up") { model.movePriorityFolder(by: -1) }
                    .labelStyle(.iconOnly)
                    .help("上移")
                    .disabled((model.selectedPriorityFolder ?? 0) <= 0)
                Button("下移", systemImage: "arrow.down") { model.movePriorityFolder(by: 1) }
                    .labelStyle(.iconOnly)
                    .help("下移")
                    .disabled((model.selectedPriorityFolder ?? model.draftPriorityFolders.count) >= model.draftPriorityFolders.count - 1)
                Spacer()
                Button("取消") { model.showingPriorityFolders = false }
                    .keyboardShortcut(.cancelAction)
                Button(model.savingPriorityFolders ? "正在保存…" : "保存") { model.savePriorityFolders() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.hasPriorityChanges)
            }
            .disabled(model.savingPriorityFolders)
        }
        .padding(22)
        .frame(width: 710, height: 480)
        .interactiveDismissDisabled(model.savingPriorityFolders)
    }
}
