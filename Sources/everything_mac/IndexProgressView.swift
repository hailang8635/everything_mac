import FileSearchCore
import SwiftUI

struct IndexProgressView: View {
    @ObservedObject var model: SearchModel
    @StateObject private var snapshot = IndexedFolderSnapshot()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            IndexProgressStatus(model: model)
                .padding(20)
            Divider()
            Text("已索引目录（/ 下前 3 层）")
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
                        Label(folder.name, systemImage: "folder")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(folder.path)
                    }
                }
            }
        }
        .frame(minWidth: 570, minHeight: 420)
        .task { await snapshot.follow(model) }
    }
}

@MainActor
private final class IndexedFolderSnapshot: ObservableObject {
    @Published private(set) var folders: [IndexedFolder] = []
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
                    let updated = try await model.loadIndexedFolders()
                    try Task.checkCancellation()
                    if folders != updated { folders = updated }
                    error = nil
                } catch is CancellationError {
                    return
                } catch {
                    self.error = error.localizedDescription
                }
                loading = false
            }
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
        }
    }
}

struct IndexProgressStatus: View {
    @ObservedObject var model: SearchModel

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
                if let progress = model.indexProgress, progress.completedUnits > 0 {
                    ProgressView(value: Double(progress.completedUnits), total: Double(progress.discoveredUnits))
                        .accessibilityLabel("文件索引进度")
                } else {
                    ProgressView()
                        .accessibilityLabel(title)
                }
            }
            if let path = model.indexProgress?.currentPath ?? model.workingPath {
                Text(path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
            }
        }
        .progressViewStyle(.linear)
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}
