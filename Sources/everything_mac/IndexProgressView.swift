import FileSearchCore
import SwiftUI

struct IndexProgressView: View {
    @ObservedObject var model: SearchModel
    @StateObject private var snapshot = IndexedFolderSnapshot()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            IndexProgressStatus(model: model, indexedFileCount: snapshot.fileCount)
                .padding(20)
            Divider()
            recentFiles
            Divider()
            Text("已索引目录（/ 下前 \(IndexInventory.maximumFolderDepth) 层）")
                .font(.headline)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            if let error = snapshot.error {
                ContentUnavailableView("无法读取索引目录", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else if snapshot.loading {
                ProgressView("读取目录…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if snapshot.folders.isEmpty {
                ContentUnavailableView("暂无已索引目录", systemImage: "folder")
            } else {
                List {
                    OutlineGroup(snapshot.folders, children: \.children) { folder in
                        HStack(spacing: 6) {
                            Label(folder.name, systemImage: "folder")
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("(已索引 \(folder.fileCount.formatted()) 个文件)")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .fixedSize()
                        }
                        .help("\(folder.path) · 含子目录中的已索引文件")
                        .contextMenu {
                            Button("忽略此文件夹及子目录") { model.ignoreFolder(folder.path) }
                        }
                    }
                }
            }
        }
        .frame(minWidth: 520, minHeight: 340)
        .task { await snapshot.follow(model) }
    }

    private var recentFiles: some View {
        VStack(alignment: .leading, spacing: 8) {
            let indexing = model.isIndexingFiles || model.indexingContents
            Text(indexing ? "正在处理的文件" : "最近处理的文件")
                .font(.headline)
            if model.progressFilePaths.isEmpty {
                Text(indexing ? "等待文件…" : "暂无处理记录")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(model.progressFilePaths.enumerated()), id: \.offset) { offset, path in
                            Text((path as NSString).lastPathComponent)
                                .fontWeight(offset == 0 ? .semibold : .regular)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(path)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(height: 106, alignment: .topLeading)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

@MainActor
private final class IndexedFolderSnapshot: ObservableObject {
    @Published private(set) var folders: [IndexedFolder] = []
    @Published private(set) var fileCount: Int64?
    @Published private(set) var loading = true
    @Published private(set) var error: String?

    func follow(_ model: SearchModel) async {
        var revision: UInt64?
        var lastScanning = false
        var lastShowHidden = false
        while !Task.isCancelled {
            let scanning = model.isIndexingFiles
            let showHidden = model.showHidden
            if revision != model.indexRevision || scanning || lastScanning != scanning || lastShowHidden != showHidden {
                revision = model.indexRevision
                lastScanning = scanning
                lastShowHidden = showHidden
                do {
                    let updated = try await model.loadIndexInventory()
                    try Task.checkCancellation()
                    if let updated, folders != updated.folders { folders = updated.folders }
                    if fileCount != updated?.fileCount { fileCount = updated?.fileCount }
                    if error != nil { error = nil }
                } catch is CancellationError {
                    return
                } catch {
                    self.error = error.localizedDescription
                }
                if loading { loading = false }
            }
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
        }
    }
}

struct IndexProgressStatus: View {
    @ObservedObject var model: SearchModel
    var indexedFileCount: Int64? = nil

    private var title: String {
        if model.workingPath != nil { return "正在索引文件" }
        if model.indexProgress != nil { return "正在载入索引" }
        if model.indexingContents { return "正在索引正文" }
        if model.roots.contains(where: \.available) { return "索引已就绪" }
        return "等待可用索引"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(title)
                    .fontWeight(.semibold)
                Spacer()
                if let indexedFileCount {
                    Text("已索引 \(indexedFileCount.formatted()) 个文件")
                        .help("当前可搜索索引中的文件总数，包含隐藏文件。")
                }
                if let progress = model.indexProgress {
                    Text("已扫描 \(progress.scannedItems.formatted()) 项")
                    if progress.totalScopes > 1 {
                        Text("范围 \(progress.completedScopes)/\(progress.totalScopes)")
                    }
                } else if model.indexingContents {
                    Text("已处理 \(model.processedContents.formatted()) 个文件")
                } else if let last = model.lastIndexProgress {
                    Text("上次扫描 \(last.scannedItems.formatted()) 项")
                }
            }
            .monospacedDigit()
            if model.isIndexingFiles || model.indexingContents {
                IndexProgressBar(progress: model.indexProgress, label: title)
            }
            if let path = model.indexProgress?.currentPath ?? model.workingPath {
                Text(path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

struct IndexProgressBar: View {
    let progress: IndexProgress?
    let label: String

    var body: some View {
        Group {
            if let progress, progress.completedUnits > 0 {
                ProgressView(value: Double(progress.completedUnits), total: Double(progress.discoveredUnits))
            } else {
                ProgressView()
            }
        }
        .progressViewStyle(.linear)
        .accessibilityLabel(label)
    }
}
