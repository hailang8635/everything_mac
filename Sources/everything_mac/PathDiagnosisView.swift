import AppKit
import FileSearchCore
import SwiftUI

@MainActor
private final class PathDiagnosisForm: ObservableObject {
    @Published var path: String {
        didSet {
            diagnosis = nil
            error = nil
        }
    }
    @Published var diagnosis: PathDiagnosis?
    @Published var error: String?
    @Published var checking = false

    init(path: String) { self.path = path }
}

@MainActor
struct PathDiagnosisView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form: PathDiagnosisForm

    let diagnose: (URL) async throws -> PathDiagnosis
    let search: (PathDiagnosis) -> Void
    let reindex: (URL) -> Void

    init(initialPath: String, diagnose: @escaping (URL) async throws -> PathDiagnosis,
         search: @escaping (PathDiagnosis) -> Void, reindex: @escaping (URL) -> Void) {
        let value = initialPath.trimmingCharacters(in: .whitespacesAndNewlines)
        _form = StateObject(wrappedValue: PathDiagnosisForm(path: Self.fileURL(value) == nil ? "" : value))
        self.diagnose = diagnose
        self.search = search
        self.reindex = reindex
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("路径诊断").font(.title2.bold())
            Text("输入或拖入一个文件或文件夹，查看它为何没有出现在搜索结果中。")
                .foregroundStyle(.secondary)
            HStack {
                TextField("文件或文件夹的完整路径", text: $form.path)
                    .onSubmit(check)
                    .accessibilityLabel("要诊断的路径")
                Button("选取…", action: choose)
            }
            .disabled(form.checking)
            .dropDestination(for: URL.self) { urls, _ in
                guard !form.checking, let url = urls.first, url.isFileURL else { return false }
                form.path = url.path
                check()
                return true
            }

            if form.checking {
                ProgressView("正在检查路径…").controlSize(.small)
            } else if let diagnosis = form.diagnosis {
                Text(description(for: diagnosis.status))
                    .textSelection(.enabled)
                Text(diagnosis.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                diagnosisActions(diagnosis)
            } else if let error = form.error {
                Text(error).foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("关闭", role: .cancel) { dismiss() }
                Button("检查路径", action: check)
                    .keyboardShortcut(.defaultAction)
                    .disabled(form.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || form.checking)
            }
        }
        .padding(22)
        .frame(width: 580)
    }

    @ViewBuilder
    private func diagnosisActions(_ result: PathDiagnosis) -> some View {
        switch result.status {
        case .indexed, .hidden:
            Button(result.status == .hidden ? "显示隐藏并搜索此路径" : "清除筛选并搜索此路径") {
                search(result)
                dismiss()
            }
        case .notIndexed:
            Button("索引这个文件夹") {
                reindex(result.folderToIndex)
                dismiss()
            }
        default:
            EmptyView()
        }
    }

    private func description(for status: PathDiagnosis.Status) -> String {
        switch status {
        case .indexed: "此路径已索引。关键词、正文模式或筛选条件可能影响显示。"
        case .hidden: "此路径已索引，当前被标记为隐藏。"
        case let .ignored(rule): "此路径命中忽略规则「\(rule)」。可在索引配置中调整。"
        case .notIndexed: "此路径存在，但当前搜索范围内没有可用记录。"
        case .missing: "在磁盘上找不到此路径。请检查拼写，或确认文件是否已移动。"
        case .accessDenied: "macOS 拒绝访问此路径。请检查系统设置中的文件与文件夹或完全磁盘访问权限。"
        case let .unableToRead(message): "无法读取此路径。\(message)"
        }
    }

    private static func fileURL(_ input: String) -> URL? {
        let path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("file://"), let url = URL(string: path), url.isFileURL, url.path.hasPrefix("/") {
            return url
        }
        guard path.hasPrefix("/") || path.hasPrefix("~/") else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "选择要诊断的文件或文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            form.path = url.path
            check()
        }
    }

    private func check() {
        guard !form.checking else { return }
        guard let url = Self.fileURL(form.path) else {
            form.error = "请输入以 / 或 ~/ 开头的完整路径。"
            return
        }
        form.diagnosis = nil
        form.error = nil
        form.checking = true
        Task {
            defer { form.checking = false }
            do {
                form.diagnosis = try await diagnose(url)
            } catch {
                form.error = error.localizedDescription
            }
        }
    }
}
