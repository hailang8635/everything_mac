import AppKit
import FileSearchCore
import SwiftUI

struct SearchTools: View {
    @ObservedObject var model: SearchModel

    var body: some View {
        HStack(spacing: 12) {
            Menu {
                Section("内置书签") {
                    ForEach(SearchLibrary.builtins) { item in
                        Button(item.name) { model.restoreSearch(item.search) }
                    }
                }
                Section("我的书签") {
                    ForEach(model.library.custom) { item in
                        Button(item.name) { model.restoreSearch(item.search) }
                    }
                    Button("保存当前搜索…") { model.editingBookmark = .init(name: model.query, search: model.savedSearch) }
                        .keyboardShortcut("d")
                    if !model.library.custom.isEmpty {
                        Menu("编辑或删除…") {
                            ForEach(model.library.custom) { item in
                                Button(item.name) { model.editingBookmark = item }
                            }
                        }
                    }
                }
            } label: { Label("书签", systemImage: "bookmark") }
            Menu {
                Toggle("记录搜索历史", isOn: $model.library.historyEnabled)
                Button("记录当前查询") { model.remember() }
                    .disabled(!model.library.historyEnabled || model.query.isEmpty || model.queryError != nil)
                Divider()
                ForEach(Array(model.library.history.enumerated()), id: \.offset) { _, value in
                    Button(value.text + (value.contents ? " · 正文" : "") + " · " + value.fileType) {
                        model.restoreSearch(value)
                    }
                }
                Button("清空历史", role: .destructive) { model.library.history.removeAll() }
                    .disabled(model.library.history.isEmpty)
            } label: { Label("历史", systemImage: "clock") }
            Button { model.findDuplicates() } label: { Label("查找重复文件", systemImage: "doc.on.doc") }
                .disabled(model.job != nil || model.results.isEmpty || model.searching)
                .help("按内容比较当前查询的全部文件，可能读取网络共享或触发云端下载")
            Menu {
                Section("全部命中") { formats(selected: false) }
                Section("仅选中项") { formats(selected: true).disabled(model.selection.isEmpty) }
            } label: { Label("导出", systemImage: "square.and.arrow.up") }
                .disabled(model.results.isEmpty || model.job != nil || model.searching)
            Spacer()
            Picker("视图", selection: $model.thumbnails) {
                Image(systemName: "list.bullet").tag(false).help("列表")
                Image(systemName: "square.grid.2x2").tag(true).help("缩略图")
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 80)
            Toggle(isOn: $model.previewPane) { Image(systemName: "sidebar.right") }
                .toggleStyle(.button).help("显示或隐藏预览栏")
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 20).padding(.bottom, 10)
        .sheet(item: $model.editingBookmark) { item in
            BookmarkEditor(model: model, draft: item)
        }
        .sheet(isPresented: $model.showingDuplicates) {
            DuplicateView(model: model)
                .onDisappear { if model.duplicates == nil { model.cancelJob() } }
        }
    }

    private func formats(selected: Bool) -> some View {
        ForEach([OutputFormat.csv, .json, .txt], id: \.rawValue) { format in
            Button(format.rawValue.uppercased()) { model.exportResults(format, selected: selected) }
        }
    }
}

private final class BookmarkForm: ObservableObject {
    @Published var draft: SearchBookmark
    init(_ draft: SearchBookmark) { self.draft = draft }
}

private struct BookmarkEditor: View {
    @ObservedObject var model: SearchModel
    @StateObject private var form: BookmarkForm

    init(model: SearchModel, draft: SearchBookmark) {
        self.model = model
        _form = StateObject(wrappedValue: BookmarkForm(draft))
    }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("搜索书签").font(.title2.bold())
            Form {
                TextField("名称", text: $form.draft.name)
                TextField("查询条件", text: $form.draft.search.text)
                Picker("范围", selection: $form.draft.search.scope) {
                    ForEach(SearchModel.Scope.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                }
                Picker("类型", selection: $form.draft.search.fileType) {
                    ForEach(SearchModel.FileType.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                }
                Picker("排序", selection: $form.draft.search.field) {
                    Text("最近访问").tag(SearchOrdering.Field.accessed)
                    Text("修改时间").tag(SearchOrdering.Field.modified)
                    Text("大小").tag(SearchOrdering.Field.size)
                    Text("路径").tag(SearchOrdering.Field.path)
                    Text("名称").tag(SearchOrdering.Field.name)
                }
                HStack {
                    Toggle("升序", isOn: $form.draft.search.ascending)
                    Toggle("显示隐藏", isOn: $form.draft.search.hidden)
                    Toggle("搜内容", isOn: $form.draft.search.contents)
                }
            }
            HStack {
                if model.library.custom.contains(where: { $0.id == form.draft.id }) {
                    Button("删除书签", role: .destructive) {
                        model.library.custom.removeAll { $0.id == form.draft.id }
                        dismiss()
                    }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    form.draft.name = form.draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    model.library.save(form.draft)
                    dismiss()
                }
                .disabled(form.draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 480)
    }
}

private struct DuplicateView: View {
    @ObservedObject var model: SearchModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("重复文件").font(.title2.bold())
            Text("比较全部命中文件的大小和 SHA-256，硬链接只计一次。不会删除文件。")
                .foregroundStyle(.secondary)
            if let report = model.duplicates {
                Text("发现 \(report.groups.count) 组 · 跳过 \(report.skipped) 个不可读或已变化的文件")
                List {
                    ForEach(Array(report.groups.enumerated()), id: \.offset) { offset, group in
                        Section("第 \(offset + 1) 组 · \(group.count) 份 · 每份 \(ByteCountFormatter.string(fromByteCount: group[0].sizeBytes ?? 0, countStyle: .file))") {
                            ForEach(group) { item in
                                HStack {
                                    Text(item.path).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                                    Spacer()
                                    Button("预览") { model.preview([item]) }
                                    Button("定位") { model.reveal([item]) }
                                }
                            }
                        }
                    }
                }
                .quickLookPreview($model.previewURL, in: model.previewURLs)
            } else {
                ProgressView("正在读取文件并校验内容…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Spacer()
                Button(model.duplicates == nil ? "停止查找" : "完成") {
                    if model.duplicates == nil { model.cancelJob() }
                    dismiss()
                }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 740, height: 480)
    }
}
