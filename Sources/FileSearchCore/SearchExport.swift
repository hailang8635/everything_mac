import Darwin
import Foundation

public struct SearchRequest: Sendable {
    public let text: String
    public let showHidden: Bool
    public let searchContents: Bool
    public let priorityFoldersWhenEmpty: [URL]?
    public let filter: SearchFilter
    public let ordering: SearchOrdering

    public init(text: String, showHidden: Bool = false, searchContents: Bool = false,
                priorityFoldersWhenEmpty: [URL]? = nil, filter: SearchFilter = .init(),
                ordering: SearchOrdering = .recentFirst) {
        self.text = text
        self.showHidden = showHidden
        self.searchContents = searchContents
        self.priorityFoldersWhenEmpty = priorityFoldersWhenEmpty
        self.filter = filter
        self.ordering = ordering
    }
}

public enum OutputFormat: String, CaseIterable, Sendable {
    case csv, json, txt, nul
}

public extension FileIndex {
    /// Stream one consistent read transaction, without the interactive page limit.
    func enumerate(_ request: SearchRequest, cancellation: SearchCancellation = .init(),
                   visit: @escaping (SearchResult) throws -> Void) throws {
        _ = try SearchReader.search(url: url, text: request.text, showHidden: request.showHidden,
            searchContents: request.searchContents, priorityFoldersWhenEmpty: request.priorityFoldersWhenEmpty,
            filter: request.filter, ordering: request.ordering, after: nil, limit: 1000, cancellation: cancellation,
            visit: visit)
    }

    /// Keep a pre-existing export intact if the query fails or is cancelled.
    func export(_ request: SearchRequest, selected: [SearchResult]? = nil, to destination: URL,
                format: OutputFormat, cancellation: SearchCancellation = .init()) throws {
        let path = destination.resolvingSymlinksInPath().path
        guard ![url.path, url.path + "-wal", url.path + "-shm", url.path + ".lock"].contains(path) else {
            throw IndexFailure("不能覆盖索引库。")
        }
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".emac-\(UUID())")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw ScanFailure(path: temp.path, code: errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try write(request, selected: selected, to: handle, format: format, cancellation: cancellation)
        try handle.close()
        try cancellation.check()
        guard rename(temp.path, destination.path) == 0 else { throw ScanFailure(path: path, code: errno) }
    }

    func write(_ request: SearchRequest, selected: [SearchResult]? = nil, to output: FileHandle,
               format: OutputFormat, limit: Int? = nil, cancellation: SearchCancellation = .init()) throws {
        func emit(_ string: String) throws { try output.write(contentsOf: Data(string.utf8)) }
        func cell(_ text: String) -> String {
            let prefix = text.first.map { "=+-@\t\r\n".contains($0) } == true ? "'" : ""
            return "\"" + prefix + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let formatter = ISO8601DateFormatter()
        if format == .csv { try emit("name,path,kind,size,modified,accessed\r\n") }
        if format == .json { try emit("[") }
        var count = 0
        enum Stop: Error { case limit }
        func record(_ item: SearchResult) throws {
            try cancellation.check()
            let kind = String(describing: item.kind)
            let modified = item.modificationDate.map(formatter.string) ?? ""
            let accessed = item.lastAccessDate.map(formatter.string) ?? ""
            switch format {
            case .txt, .nul: try emit(item.path + (format == .nul ? "\0" : "\n"))
            case .csv:
                try emit([cell(item.name), cell(item.path), kind, item.sizeBytes.map(String.init) ?? "", modified,
                          accessed].joined(separator: ",") + "\r\n")
            case .json:
                if count > 0 { try emit(",") }
                let row: [String: Any] = ["name": item.name, "path": item.path, "kind": kind,
                    "size": item.sizeBytes as Any, "modified": modified, "accessed": accessed]
                try output.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]))
            }
            count += 1
            if limit == count { throw Stop.limit }
        }
        do {
            if let selected { try selected.forEach(record) }
            else { try enumerate(request, cancellation: cancellation, visit: record) }
        } catch Stop.limit {}
        if format == .json { try emit("]\n") }
    }
}
