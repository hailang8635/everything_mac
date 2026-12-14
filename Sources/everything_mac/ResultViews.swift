import AppKit
import FileSearchCore
import QuickLookThumbnailing
import Quartz
import SwiftUI

struct PreviewPane: View {
    let item: SearchResult?

    var body: some View {
        if let item {
            VStack(alignment: .leading, spacing: 10) {
                Text(item.name).font(.headline).lineLimit(2)
                InlinePreview(url: item.url).frame(maxWidth: .infinity, maxHeight: .infinity)
                Text(item.path).textSelection(.enabled).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(4).truncationMode(.middle)
            }.padding()
        } else {
            ContentUnavailableView("选择文件以预览", systemImage: "doc.viewfinder")
        }
    }
}

private struct InlinePreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .compact)!
        view.autostarts = false
        view.shouldCloseWithWindow = false
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if view.previewItem?.previewItemURL != url { view.previewItem = url as NSURL }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}

private final class ImageLoader: ObservableObject {
    @Published var image: NSImage?
}

struct ResultImage: View {
    let item: SearchResult
    var thumbnail = false
    @StateObject private var loader = ImageLoader()

    var body: some View {
        Group {
            if let image = loader.image { Image(nsImage: image).resizable().scaledToFit() }
            else { Image(systemName: item.kind == .directory ? "folder" : "doc").foregroundStyle(.secondary) }
        }
        .task(id: "\(item.path)-\(item.modificationDate?.timeIntervalSince1970 ?? 0)") {
            loader.image = nil
            let url = item.url
            if thumbnail && item.kind == .file && SearchModel.FileType.images.extensions.contains(url.pathExtension.lowercased()) {
                let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 160, height: 128),
                                                          scale: 2, representationTypes: .thumbnail)
                if let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
                    if !Task.isCancelled { loader.image = representation.nsImage }
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let icon = await Task.detached(priority: .utility) { NSWorkspace.shared.icon(forFile: url.path) }.value
            if !Task.isCancelled { loader.image = icon }
        }
    }
}

struct MatchedText: View {
    let value: String
    let query: String

    var body: some View {
        var label = AttributedString(value)
        let words = query.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "|()\"*?")))
        for word in words where !word.isEmpty && !word.hasPrefix("!") {
            let term = word.hasPrefix("path:") ? String(word.dropFirst(5)) : word
            guard !term.isEmpty && !term.contains(":") else { continue }
            var start = value.startIndex
            while start < value.endIndex,
                  let range = value.range(of: term, options: .caseInsensitive, range: start..<value.endIndex),
                  let match = Range(range, in: label), range.upperBound > start {
                label[match].backgroundColor = .yellow.opacity(0.42)
                label[match].inlinePresentationIntent = .stronglyEmphasized
                start = range.upperBound
            }
        }
        return Text(label)
    }
}

struct ThumbnailResults: View {
    @ObservedObject var model: SearchModel

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [.init(.adaptive(minimum: 146, maximum: 200), spacing: 12)], spacing: 14) {
                ForEach(model.results) { item in
                    VStack(spacing: 8) {
                        ResultImage(item: item, thumbnail: true).frame(height: 106)
                        MatchedText(value: item.name, query: model.query)
                            .font(.callout).lineLimit(2).truncationMode(.middle).frame(height: 36)
                    }
                    .padding(8).frame(maxWidth: .infinity)
                    .background(model.selection.contains(item.id) ? Color.accentColor.opacity(0.22) : .clear,
                                in: RoundedRectangle(cornerRadius: 9))
                    .help(item.path)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { model.open(item) }
                    .onTapGesture { select(item) }
                    .onDrag { NSItemProvider(object: item.url as NSURL) }
                    .contextMenu {
                        Button("打开") { model.open(item) }
                        Button("快速预览") { model.preview([item]) }
                        Button("在 Finder 中显示") { model.reveal([item]) }
                        Button("复制文件") { model.copyFiles([item]) }
                        Button("复制路径") { model.copyPaths([item]) }
                    }
                }
            }
            .padding()
        }
    }

    private func select(_ item: SearchResult) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift), let anchor = model.thumbnailAnchor,
           let start = model.results.firstIndex(where: { $0.id == anchor }),
           let end = model.results.firstIndex(of: item) {
            model.selection = Set(model.results[min(start,end)...max(start,end)].map(\.id))
        } else {
            if flags.contains(.command) { model.selection.formSymmetricDifference([item.id]) }
            else { model.selection = [item.id] }
            model.thumbnailAnchor = item.id
        }
    }
}
