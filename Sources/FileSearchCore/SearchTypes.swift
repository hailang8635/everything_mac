import Foundation

public enum FileKind: Int, Sendable {
    case file = 1
    case directory
    case symlink
    case other
}

public struct SearchResult: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let name: String
    public let path: String
    public let kind: FileKind
    public let sizeBytes: Int64?
    public let modificationDate: Date?
    public let lastAccessDate: Date?

    public var folder: String { (path as NSString).deletingLastPathComponent }
    public var url: URL { URL(fileURLWithPath: path, isDirectory: kind == .directory) }
}

public struct SearchFilter: Sendable {
    public let folders: [URL]?
    public let extensions: [String]

    public init(folders: [URL]? = nil, extensions: [String] = []) {
        self.folders = folders
        self.extensions = extensions
    }
}

public struct SearchOrdering: Equatable, Sendable {
    public enum Field: String, Equatable, Codable, Sendable {
        case path
        case name
        case modified
        case size
        case accessed
    }

    public let field: Field
    public let ascending: Bool

    public static let recentFirst = SearchOrdering(field: .accessed, ascending: false)

    public init(field: Field = .name, ascending: Bool = true) {
        self.field = field
        self.ascending = ascending
    }
}

public struct SearchCursor: Sendable {
    let ordering: SearchOrdering
    let folded: String
    let id: Int64
    let sortValue: Int64?
}

public struct SearchPage: Sendable {
    public let results: [SearchResult]
    public let next: SearchCursor?
}

public final class SearchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func check() throws {
        if isCancelled { throw CancellationError() }
    }
}

struct SearchQuery {
    var terms: [String] = []
    var extensions: [String] = []
    var paths: [String] = []

    init(_ text: String, inferPaths: Bool = true) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if inferPaths && (trimmed.hasPrefix("/") || trimmed.hasPrefix("~/")) && !trimmed.contains(" ext:") && !trimmed.contains("\"") {
            paths = [Self.expandPath(trimmed)]
            return
        }
        var words: [String] = []
        var word = ""
        var quoted = false
        for char in text {
            if char == "\"" {
                quoted.toggle()
            } else if char.isWhitespace && !quoted {
                if !word.isEmpty { words.append(word) }
                word = ""
            } else {
                word.append(char)
            }
        }
        if !word.isEmpty { words.append(word) }

        for word in words {
            if word.lowercased().hasPrefix("ext:"), word.count > 4 {
                extensions.append(contentsOf: word.dropFirst(4).split(whereSeparator: { ",;".contains($0) }).map {
                    foldSearchText(String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".")))
                })
            } else if word.lowercased().hasPrefix("path:"), word.count > 5 {
                paths.append(Self.expandPath(String(word.dropFirst(5))))
            } else if inferPaths && word.contains("/") && !word.contains("://") {
                paths.append(Self.expandPath(word))
            } else {
                terms.append(foldSearchText(word))
            }
        }
    }

    private static func expandPath(_ path: String) -> String {
        path.hasPrefix("~/") ? (path as NSString).expandingTildeInPath : path
    }

    var trigramTerm: String? {
        terms.filter { $0.unicodeScalars.count >= 3 }.max {
            $0.unicodeScalars.count < $1.unicodeScalars.count
        }
    }
}

func foldSearchText(_ value: String) -> String {
    value.precomposedStringWithCanonicalMapping
        .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        .precomposedStringWithCanonicalMapping
}

func joinPath(_ parent: String, _ name: String) -> String {
    parent == "/" ? "/" + name : parent + "/" + name
}

func containsPath(_ parent: String, _ child: String) -> Bool {
    child == parent || child.hasPrefix(parent == "/" ? "/" : parent + "/")
}
