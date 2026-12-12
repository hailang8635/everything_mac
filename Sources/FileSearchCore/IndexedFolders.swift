import Foundation

public struct IndexedFolder: Identifiable, Sendable, Equatable {
    public let name: String
    public let path: String
    public let fileCount: Int64
    public let children: [IndexedFolder]?
    public var id: String { path }
}

public struct IndexInventory: Sendable {
    public static let maximumFolderDepth = 10

    public let folders: [IndexedFolder]
    public let fileCount: Int64
}

enum IndexedFolders {
    static func read(from url: URL, showHidden: Bool, cancellation: SearchCancellation) throws -> [IndexedFolder] {
        try inventory(from: url, showHidden: showHidden, cancellation: cancellation).folders
    }

    static func inventory(from url: URL, showHidden: Bool, cancellation: SearchCancellation) throws -> IndexInventory {
        let database = try SQLiteConnection(url: url, readOnly: true)
        return try database.withCancellation(cancellation) {
            try readInventory(in: database, showHidden: showHidden, cancellation: cancellation)
        }
    }

    private static func readInventory(in database: SQLiteConnection, showHidden: Bool,
                                      cancellation: SearchCancellation) throws -> IndexInventory {
        // Keep counting beneath hidden, pending and depth-limited folders. Their files
        // contribute to the nearest displayed ancestor when the root is searchable.
        let rows = try database.prepare("""
            WITH RECURSIVE folders(id, path, depth, visible, available) AS (
                SELECT e.id, CASE WHEN p.entry_id IS NULL THEN r.path END,
                       length(rtrim(r.path, '/')) - length(replace(rtrim(r.path, '/'), '/', '')),
                       p.entry_id IS NULL, r.available
                FROM roots r JOIN entries e ON e.root_id = r.id AND e.parent_id IS NULL
                LEFT JOIN directory_scans s ON s.root_id = r.id
                LEFT JOIN pending_directories p ON p.entry_id = e.id
                WHERE (r.available = 1 OR (s.completed_ms IS NULL AND s.searchable = 1)) AND e.blocked = 0

                UNION ALL
                SELECT e.id,
                       CASE WHEN f.visible AND f.depth < ?1 AND (?2 OR e.hidden = 0) AND p.entry_id IS NULL
                            THEN rtrim(f.path, '/') || '/' || e.name ELSE f.path END,
                       f.depth + 1, f.visible AND (?2 OR e.hidden = 0) AND p.entry_id IS NULL, f.available
                FROM folders f JOIN entries e ON e.parent_id = f.id
                LEFT JOIN pending_directories p ON p.entry_id = e.id
                WHERE e.kind = 2 AND e.blocked = 0
            )
            SELECT f.path, min(f.depth), sum(CASE WHEN f.available THEN (
                SELECT count(*) FROM entries e WHERE e.parent_id = f.id AND e.kind = 1 AND e.blocked = 0
            ) ELSE 0 END)
            FROM folders f
            GROUP BY f.path
            """)
        let maximumDepth = IndexInventory.maximumFolderDepth
        try rows.bind([.integer(Int64(maximumDepth)), .integer(showHidden ? 1 : 0)])
        var totalFiles: Int64 = 0
        var filesByPath: [String: Int64] = [:]
        var paths: Set<String> = []
        while try rows.step() {
            try cancellation.check()
            let fileCount = rows.integer(2)
            totalFiles += fileCount
            guard !rows.isNull(0) else { continue }
            var path = rows.text(0)
            if rows.integer(1) > Int64(maximumDepth) {
                path = "/" + path.split(separator: "/").prefix(maximumDepth).joined(separator: "/")
            }
            filesByPath[path, default: 0] += fileCount
            // Once a path is present, all of its ancestors have already been added.
            while path != "/", paths.insert(path).inserted {
                path = (path as NSString).deletingLastPathComponent
            }
        }
        let byParent = Dictionary(grouping: paths) { ($0 as NSString).deletingLastPathComponent }
        func children(of path: String) throws -> [IndexedFolder] {
            try cancellation.check()
            return try (byParent[path] ?? []).sorted {
                let order = $0.localizedStandardCompare($1)
                return order == .orderedSame ? $0 < $1 : order == .orderedAscending
            }.map { child in
                let descendants = try children(of: child)
                let fileCount = descendants.reduce(filesByPath[child, default: 0]) { $0 + $1.fileCount }
                return IndexedFolder(name: (child as NSString).lastPathComponent, path: child, fileCount: fileCount,
                                     children: descendants.isEmpty ? nil : descendants)
            }
        }
        return IndexInventory(folders: try children(of: "/"), fileCount: totalFiles)
    }
}
