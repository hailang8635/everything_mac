import Foundation

public struct IndexedFolder: Identifiable, Sendable, Equatable {
    public let name: String
    public let path: String
    public let children: [IndexedFolder]?
    public var id: String { path }
}

public struct IndexInventory: Sendable {
    public let folders: [IndexedFolder]
    public let fileCount: Int64
}

enum IndexedFolders {
    static func read(from url: URL, showHidden: Bool, cancellation: SearchCancellation) throws -> [IndexedFolder] {
        let database = try SQLiteConnection(url: url, readOnly: true)
        return try database.withCancellation(cancellation) {
            try readFolders(in: database, showHidden: showHidden, cancellation: cancellation)
        }
    }

    static func inventory(from url: URL, showHidden: Bool, cancellation: SearchCancellation) throws -> IndexInventory {
        let database = try SQLiteConnection(url: url, readOnly: true)
        return try database.withCancellation(cancellation) {
            try database.execute("BEGIN")
            defer { try? database.execute("ROLLBACK") }
            let count = try database.prepare("""
                WITH RECURSIVE \(SearchReader.blockedDirectories)
                SELECT count(*) FROM entries e JOIN roots r ON r.id = e.root_id
                WHERE r.available = 1 AND e.kind = 1 AND e.id NOT IN (SELECT id FROM blocked)
                """)
            _ = try count.step()
            return IndexInventory(folders: try readFolders(in: database, showHidden: showHidden, cancellation: cancellation),
                                  fileCount: count.integer(0))
        }
    }

    private static func readFolders(in database: SQLiteConnection, showHidden: Bool,
                                    cancellation: SearchCancellation) throws -> [IndexedFolder] {
        let rows = try database.prepare("""
            WITH RECURSIVE folders(id, path, depth) AS (
                SELECT e.id, r.path, length(rtrim(r.path, '/')) - length(replace(rtrim(r.path, '/'), '/', ''))
                FROM roots r JOIN entries e ON e.root_id = r.id AND e.parent_id IS NULL
                LEFT JOIN directory_scans s ON s.root_id = r.id
                WHERE (r.available = 1 OR (s.completed_ms IS NULL AND s.searchable = 1))
                    AND e.blocked = 0 AND e.id NOT IN (SELECT entry_id FROM pending_directories)
                UNION ALL
                SELECT e.id, rtrim(f.path, '/') || '/' || e.name, f.depth + 1
                FROM folders f JOIN entries e ON e.parent_id = f.id
                WHERE f.depth < 3 AND e.kind = 2 AND e.blocked = 0 AND (? OR e.hidden = 0)
                    AND e.id NOT IN (SELECT entry_id FROM pending_directories)
            )
            SELECT path FROM folders
            """)
        try rows.bind([.integer(showHidden ? 1 : 0)])
        var paths: Set<String> = []
        while try rows.step() {
            try cancellation.check()
            var parent = "/"
            for component in rows.text(0).split(separator: "/").prefix(3) {
                parent = joinPath(parent, String(component))
                paths.insert(parent)
            }
        }
        let byParent = Dictionary(grouping: paths) { ($0 as NSString).deletingLastPathComponent }
        func children(of path: String) -> [IndexedFolder] {
            (byParent[path] ?? []).sorted {
                let order = $0.localizedStandardCompare($1)
                return order == .orderedSame ? $0 < $1 : order == .orderedAscending
            }.map { child in
                let descendants = children(of: child)
                return IndexedFolder(name: (child as NSString).lastPathComponent,
                                     path: child, children: descendants.isEmpty ? nil : descendants)
            }
        }
        return children(of: "/")
    }
}
