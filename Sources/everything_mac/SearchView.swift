import AppKit
import FileSearchCore
import QuickLook
import SwiftUI

struct SearchView: View {
    private enum Focus { case query, table }

    @ObservedObject var model: SearchModel
    @FocusState private var focus: Focus?

    var body: some View {
        VStack(spacing: 0) {
            SearchTools(model: model)
                .padding(.top, 10)
            Divider()
            searchBar
                .dropDestination(for: URL.self) { urls, _ in
                    guard let folder = urls.first, folder.isFileURL,
                          (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
                    guard !folder.path.contains("\"") else {
                        model.errorMessage = "此目录包含双引号，请直接粘贴完整路径。"
                        return false
                    }
                    model.searchScope = .all
                    model.query = "path:\"\(folder.path)\" " + model.query
                    focus = .query
                    return true
                }
            quickFilters
            Divider()
            HSplitView {
                results
                    .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
                    .onCopyCommand {
                        guard focus != .query else { return [] }
                        return model.selectedResults(model.selection).map { NSItemProvider(object: $0.url as NSURL) }
                    }
                    .onKeyPress(characters: CharacterSet(charactersIn: "cC"), phases: .down) { key in
                        guard focus != .query, !model.selection.isEmpty else { return .ignored }
                        let items = model.selectedResults(model.selection)
                        if key.modifiers == [.command, .shift] { model.copyPaths(items) }
                        else if key.modifiers == .command { model.copyFiles(items) }
                        else { return .ignored }
                        return .handled
                    }
                if model.previewPane {
                    PreviewPane(item: model.selectedResults(model.selection).first)
                        .frame(minWidth: 260, idealWidth: 340, maxWidth: 600, maxHeight: .infinity)
                }
            }
            Divider()
            statusBar
        }
        .frame(minWidth: 800, minHeight: 500)
        .toolbar {
            Button("索引目录", systemImage: "folder") { model.showingFolders = true }
            Button("添加目录", systemImage: "plus") { model.chooseFolder() }
                .keyboardShortcut("o")
        }
        .sheet(isPresented: $model.showingFolders) { folderSheet }
        .sheet(isPresented: $model.showingIgnoreRules) { ignoreRulesSheet }
        .sheet(isPresented: $model.showingPriorityFolders) { PriorityFoldersView(model: model) }
        .sheet(isPresented: $model.showingDiskAccess) { diskAccessSheet }
        .sheet(isPresented: $model.showingPathDiagnosis) {
            PathDiagnosisView(initialPath: model.query, diagnose: model.diagnosePath,
                              search: model.searchDiagnosedPath, reindex: model.indexDiagnosedFolder)
        }
        .quickLookPreview($model.previewURL, in: model.previewURLs)
        .onChange(of: model.searchContents) { _, _ in focus = .query }
        .task {
            focus = .query
            await model.prepareLaunch()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.recheckDiskAccessAfterActivation() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusFileSearch)) { _ in
            focus = .query
        }
        .alert(model.appName, isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(model.searchContents ? "搜索已索引正文，例如 年度预算 ext:pdf" : "搜索文件名或路径，例如 path:Documents",
                      text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 20))
                .focused($focus, equals: .query)
                .accessibilityLabel(model.searchContents ? "搜索文件内容" : "搜索文件名或路径")
                .onSubmit {
                    model.remember()
                    model.open(model.selectedResults(model.selection).first ?? model.results.first)
                }
                .onKeyPress(.downArrow) {
                    guard let first = model.results.first else { return .ignored }
                    model.selection = [first.id]
                    focus = .table
                    return .handled
                }
            if !model.query.isEmpty {
                Button {
                    model.query = ""
                    focus = .query
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
            Toggle("显示隐藏", isOn: $model.showHidden)
                .toggleStyle(.checkbox)
                .fixedSize()
            Toggle("搜内容", isOn: $model.searchContents)
                .toggleStyle(.checkbox)
                .fixedSize()
                .help("搜索已建立的纯文本、Markdown、源码和有文字层的 PDF 正文索引。通过「索引」菜单手动建立。")
        }
        .padding(.horizontal, 20)
        .frame(height: 60)
    }

    private var quickFilters: some View {
        HStack(spacing: 12) {
            Picker("搜索范围", selection: $model.searchScope) {
                ForEach(SearchModel.Scope.allCases, id: \.self) { scope in Text(scope.rawValue).tag(scope) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .help("自动：搜索框留空时展示优先目录；输入关键词或选择文件类型时查找已索引目录。")

            Picker("文件类型", selection: $model.fileType) {
                ForEach(SearchModel.FileType.allCases, id: \.self) { type in Text(type.rawValue).tag(type) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()

            Spacer()
            if model.commonFoldersOnly {
                Label("常用目录模式", systemImage: "folder")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help("本次启动索引优先目录和手动添加的目录。")
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private var ignoreRulesSheet: some View {
        let display = NSScreen.main?.visibleFrame.size
        let width = min(1180, (display?.width ?? 1220) - 40)
        let height = min(560, (display?.height ?? 640) - 80)
        return VStack(alignment: .leading, spacing: 14) {
            Text("忽略规则").font(.title2.bold())
            if model.ignoreRules.isEmpty {
                Text("暂无忽略规则。")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                List(model.ignoreRules) { rule in
                    HStack(spacing: 10) {
                        Image(systemName: rule.isDirectory ? "folder" : "doc")
                            .accessibilityLabel(rule.isDirectory ? "文件夹和子目录" : "文件")
                        Text(rule.path)
                            .textSelection(.enabled)
                        Spacer()
                        Button("恢复索引") { model.restore(rule) }
                            .buttonStyle(.borderless)
                            .disabled(model.indexingManually)
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: .infinity)
            }
            HStack {
                Button("忽略自定义文件夹…") { model.chooseIgnoredFolder() }
                Spacer()
                Button("完成") { model.showingIgnoreRules = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: width, height: height)
    }

    private var diskAccessSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("开启完全磁盘访问权限").font(.title2.bold())
            Text("\(model.appName) 请求完全磁盘访问权限，用于索引微信、WPS 等受 macOS 保护的目录。")
            Text("请在系统设置的「隐私与安全性」→「完全磁盘访问权限」中添加并开启此应用。返回应用后会重新检查。")
                .foregroundStyle(.secondary)
            if model.diskAccessCheckFailed {
                Text("应用仍无法读取受保护目录。如果刚刚开启权限，请退出并重新打开应用。")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("暂不开启，搜常用目录") { Task { await model.beginIndexing(commonFoldersOnly: true) } }
                    .help("索引优先目录和手动添加的目录。")
                Spacer()
                Button("重新检查") { Task { await model.recheckDiskAccess() } }
                Button("打开系统设置") { model.openDiskAccessSettings() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 455)
        .interactiveDismissDisabled()
    }

    @ViewBuilder
    private var results: some View {
        if let message = model.queryError {
            ContentUnavailableView(message, systemImage: "text.magnifyingglass")
        } else if model.roots.isEmpty {
            ContentUnavailableView {
                Label("选择要搜索的目录", systemImage: "folder")
            } actions: {
                Button("添加目录…") { model.chooseFolder() }
                    .buttonStyle(.borderedProminent)
                Button("网络共享…") { model.chooseShare() }
            }
        } else if model.results.isEmpty, model.workingPath != nil || model.searching || model.indexingContents {
            ProgressView(model.indexingContents ? "正在索引正文…" : "正在读取索引…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.results.isEmpty, !model.roots.contains(where: \.available) {
            ContentUnavailableView {
                Label("索引目录暂不可用", systemImage: "folder.badge.questionmark")
            } actions: {
                Button("查看索引目录") { model.showingFolders = true }
                Button("诊断路径…") { model.showingPathDiagnosis = true }
            }
        } else if model.results.isEmpty {
            ContentUnavailableView {
                Label(emptyResultsTitle, systemImage: "magnifyingglass")
            } actions: {
                Button("诊断路径…") { model.showingPathDiagnosis = true }
            }
        } else {
            if model.thumbnails {
                ThumbnailResults(model: model)
                    .focusable()
                    .focused($focus, equals: .table)
                    .onTapGesture { focus = .table }
                    .onKeyPress(.space) {
                        model.preview(model.selectedResults(model.selection))
                        return .handled
                    }
                    .onKeyPress(.return) {
                        model.open(model.selectedResults(model.selection).first)
                        return .handled
                    }
            } else {
                resultTable
            }
        }
    }

    private var resultTable: some View {
        Table(of: SearchResult.self, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("名称", value: \.name) { item in
                HStack(spacing: 5) {
                    ResultImage(item: item).frame(width: 17, height: 17)
                    MatchedText(value: item.name, query: model.query).lineLimit(1)
                }.help(item.name)
            }
            .width(min: 155, ideal: 300)
            TableColumn("所在目录", value: \.folder) { item in
                MatchedText(value: item.folder, query: model.query)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(item.folder)
            }
            .width(min: 160, ideal: 360)
            TableColumn("最近访问", sortUsing: KeyPathComparator(\SearchResult.lastAccessDate)) { item in
                dateCell(item.lastAccessDate)
            }
            .width(min: 132, ideal: 158)
            TableColumn("修改时间", sortUsing: KeyPathComparator(\SearchResult.modificationDate)) { item in
                dateCell(item.modificationDate)
            }
            .width(min: 132, ideal: 158)
            TableColumn("大小", sortUsing: KeyPathComparator(\SearchResult.sizeBytes)) { item in
                if let bytes = item.sizeBytes {
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .lineLimit(1)
                        .help("\(bytes) 字节")
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            .width(min: 68, ideal: 95)
        } rows: {
            ForEach(model.results) { item in
                TableRow(item).itemProvider { NSItemProvider(object: item.url as NSURL) }
            }
        }
        .focused($focus, equals: .table)
        .onKeyPress(.return) {
            let items = model.selectedResults(model.selection)
            guard !items.isEmpty else { return .ignored }
            for item in items { model.open(item) }
            return .handled
        }
        .onKeyPress(.space) {
            let items = model.selectedResults(model.selection)
            guard !items.isEmpty else { return .ignored }
            model.preview(items)
            return .handled
        }
        .contextMenu(forSelectionType: SearchResult.ID.self) { ids in
            let items = model.selectedResults(ids)
            if !items.isEmpty {
                Button("打开") { for item in items { model.open(item) } }
                Button("快速预览") { model.preview(items) }
                Button("在 Finder 中显示") { model.reveal(items) }
                Button("复制文件") { model.copyFiles(items) }
                Button("复制路径") { model.copyPaths(items) }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                Divider()
                Button(items.count > 1 ? "忽略选中项" : items[0].kind == .directory ? "忽略此文件夹及子目录" : "忽略此文件") {
                    model.ignore(items)
                }
                if items.count == 1, let item = items.first {
                    Menu("忽略上级文件夹") {
                        ForEach(model.ancestorFolders(of: item), id: \.self) { path in
                            Button(path) { model.ignoreFolder(path) }
                        }
                        Divider()
                        Button("选择自定义文件夹…") { model.chooseIgnoredFolder() }
                    }
                } else {
                    Button("自定义「忽略」文件夹…") { model.chooseIgnoredFolder() }
                }
                Divider()
                Button("移到废纸篓", role: .destructive) { model.moveToTrash(items) }
                    .disabled(model.trashInProgress)
            }
        } primaryAction: { ids in
            for item in model.selectedResults(ids) { model.open(item) }
        }
    }

    private var emptyResultsTitle: String {
        let empty = model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if empty, model.fileType == .all, model.searchScope != .all { return "优先目录中暂无文件" }
        return "没有匹配的文件"
    }

    @ViewBuilder
    private func dateCell(_ date: Date?) -> some View {
        if let date {
            Text(date, format: .dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute())
                .lineLimit(1)
        } else {
            Text("—").foregroundStyle(.secondary)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Text(model.hasMore ? "已显示 \(model.results.count) 条" : "\(model.results.count) 条结果")
            if !model.selection.isEmpty {
                Text("已选中 \(model.selection.count) 项")
            }
            if let job = model.job {
                ProgressView().controlSize(.small)
                Text(job)
                Button("停止") { model.cancelJob() }
            } else if let url = model.exportPath {
                Button("显示导出文件") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            if !model.pendingIgnoreRules.isEmpty {
                Text("正在保存忽略规则…")
            }
            if model.isIndexingFiles {
                IndexProgressBar(progress: model.indexProgress, label: "文件索引进度")
                    .frame(width: 84)
                if let progress = model.indexProgress {
                    Text("已扫描 \(progress.scannedItems.formatted()) 项")
                        .monospacedDigit()
                        .help(progress.currentPath ?? "正在索引文件")
                } else {
                    Text("正在索引文件")
                }
            } else if model.indexingContents {
                IndexProgressBar(progress: nil, label: "正文索引进度")
                    .frame(width: 84)
                Text("正在索引正文")
            } else if let summary = model.contentIndexSummary {
                Text(summary)
            }
            if let root = model.roots.first(where: { $0.warning != nil }) {
                Button {
                    model.showingFolders = true
                } label: {
                    Label("目录状态", systemImage: "exclamationmark.triangle")
                }
                .buttonStyle(.plain)
                .help(root.warning ?? "")
            }
            Spacer()
            if model.hasMore {
                Button("加载更多") { model.loadMore() }
                    .disabled(model.searching)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(height: 37)
    }

    private var folderSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("索引目录").font(.title2.bold())
            if model.roots.isEmpty {
                Text("添加本地 APFS 目录，或从索引菜单添加网络共享。")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                List(model.roots) { root in
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: root.available ? "folder" : "folder.badge.questionmark")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(root.path).textSelection(.enabled)
                            if let warning = root.warning {
                                Text(warning).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("移除") { model.remove(root.id) }
                            .buttonStyle(.borderless)
                            .help("从搜索范围移除")
                    }
                    .padding(.vertical, 5)
                    .contextMenu {
                        Button("忽略此文件夹及子目录") { model.ignoreFolder(root.path) }
                    }
                }
            }
            HStack {
                Button("添加目录…") { model.chooseFolder() }
                Button("网络共享…") { model.chooseShare() }
                Button("索引全部文件") {
                    model.showingFolders = false
                    model.rebuild()
                }
                    .disabled(model.roots.isEmpty || model.indexingManually)
                Spacer()
                Button("完成") { model.showingFolders = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 740, height: 510)
    }
}
