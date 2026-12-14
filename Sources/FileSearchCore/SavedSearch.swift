import Foundation

public struct SavedSearch: Codable, Equatable, Sendable {
    public var text: String
    public var scope: String
    public var fileType: String
    public var hidden: Bool
    public var contents: Bool
    public var field: SearchOrdering.Field
    public var ascending: Bool

    public init(text: String, scope: String = "自动", fileType: String = "全部类型",
                hidden: Bool = false, contents: Bool = false,
                field: SearchOrdering.Field = .accessed, ascending: Bool = false) {
        self.text = text
        self.scope = scope
        self.fileType = fileType
        self.hidden = hidden
        self.contents = contents
        self.field = field
        self.ascending = ascending
    }
}

public struct SearchBookmark: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var search: SavedSearch

    public init(name: String, search: SavedSearch) {
        id = UUID()
        self.name = name
        self.search = search
    }
}

public struct SearchLibrary: Codable, Sendable {
    public static let builtins: [SearchBookmark] = [
        .init(name: "下载文件", search: .init(text: "path:~/Downloads file:", field: .modified)),
        .init(name: "今天修改", search: .init(text: "file: dm:today", field: .modified)),
        .init(name: "最近文档", search: .init(text: "", fileType: "文档", field: .accessed)),
        .init(name: "照片和图片", search: .init(text: "", fileType: "图片", field: .modified)),
        .init(name: "视频", search: .init(text: "ext:mp4;mov;m4v;mkv;avi;webm;mpg;mpeg;wmv;flv;3gp;ts;mts;m2ts", field: .modified)),
        .init(name: "大文件", search: .init(text: "size:>=500mb", field: .size))
    ]
    public var custom: [SearchBookmark] = []
    public var history: [SavedSearch] = []
    public var historyEnabled = false {
        didSet { if !historyEnabled { history.removeAll() } }
    }

    public init() {}

    public mutating func save(_ bookmark: SearchBookmark) {
        if let position = custom.firstIndex(where: { $0.id == bookmark.id }) { custom[position] = bookmark }
        else { custom.append(bookmark) }
    }

    public mutating func record(_ search: SavedSearch) {
        guard historyEnabled, !search.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              history.first != search else { return }
        history.removeAll { $0 == search }
        history.insert(search, at: 0)
        if history.count > 50 { history.removeLast() }
    }
}
