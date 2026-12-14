import Foundation

enum SearchReader {
    static let blockedDirectories = """
        blocked(id) AS (
            SELECT id FROM entries WHERE blocked = 1
            UNION SELECT e.id FROM entries e JOIN blocked ON e.parent_id = blocked.id
        )
        """

    static func search(url: URL, text: String, showHidden: Bool, searchContents: Bool, priorityFoldersWhenEmpty: [URL]?,
                       filter: SearchFilter, ordering: SearchOrdering, after: SearchCursor?,
                       limit: Int, cancellation: SearchCancellation,
                       visit: ((SearchResult) throws -> Void)? = nil) throws -> SearchPage {
        let database = try SQLiteConnection(url: url, readOnly: true)
        return try database.withCancellation(cancellation) {
            try database.execute("BEGIN")
            defer { try? database.execute("ROLLBACK") }

            let advanced = try AdvancedQuery(text, body: searchContents, database: database)
            let query = SearchQuery(advanced == nil ? text : "", inferPaths: !searchContents)
            let matchBody = searchContents && !query.terms.isEmpty
            let joinBody = advanced?.needsBody == true ? "LEFT JOIN entry_contents c ON c.entry_id = e.id" : matchBody ? "JOIN entry_contents c ON c.entry_id = e.id" : ""
            let matchColumn = matchBody ? "c.body" : "e.folded"
            let trigramTable = matchBody ? "entry_body_fts" : "entry_names"
            var definitions = [blockedDirectories]
            var conditions = [
                "e.parent_id IS NOT NULL", "r.available = 1", "e.id NOT IN (SELECT id FROM blocked)",
            ]
            if !showHidden { conditions.append("e.hidden = 0") }
            var bindings: [SQLiteValue] = []
            let emptySearch = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let defaultFolders = emptySearch && filter.extensions.isEmpty ? priorityFoldersWhenEmpty : nil
            if let folders = filter.folders ?? defaultFolders {
                let directoryIDs = try folders.compactMap { folder in
                    try directoryID((try? canonicalPath(folder.path)) ?? folder.path, database: database)
                }
                let roots = Set(directoryIDs).sorted()
                guard !roots.isEmpty else { return SearchPage(results: [], next: nil) }
                let placeholders = Array(repeating: "?", count: roots.count).joined(separator: ", ")
                definitions.append("""
                    priority_directories(id) AS (
                        SELECT id FROM entries WHERE id IN (\(placeholders))
                        UNION
                        SELECT e.id FROM entries e JOIN priority_directories p ON e.parent_id = p.id
                        WHERE e.kind = 2 AND e.blocked = 0
                    )
                    """)
                bindings.append(contentsOf: roots.map(SQLiteValue.integer))
                conditions.append("e.parent_id IN (SELECT id FROM priority_directories)")
                if emptySearch { conditions.append("e.kind = 1") }
            }
            var pathBindings: [SQLiteValue] = []
            var searchesPathFragments = advanced?.needsPath == true || ordering.field == .path
            if let advanced {
                conditions.append(advanced.predicate)
                pathBindings.append(contentsOf: advanced.bindings)
            }
            for path in query.paths {
                let canonical = path.hasPrefix("/") ? try? canonicalPath(path) : nil
                if let canonical, let scope = try directoryID(canonical, database: database) {
                    let name = "scope_\(definitions.count)"
                    definitions.append("""
                        \(name)(id) AS (
                            SELECT ? UNION ALL SELECT e.id FROM entries e JOIN \(name) ON e.parent_id = \(name).id
                        )
                        """)
                    bindings.append(.integer(scope))
                    conditions.append("(e.id IN (SELECT id FROM \(name)) AND e.id != ?)")
                    pathBindings.append(.integer(scope))
                } else {
                    searchesPathFragments = true
                    let column = "rtrim(folder.folded, '/') || '/' || e.folded"
                    if let canonical, canonical != path {
                        conditions.append("(instr(\(column), ?) > 0 OR instr(\(column), ?) > 0)")
                        pathBindings.append(.text(foldSearchText(canonical)))
                    } else {
                        conditions.append("instr(\(column), ?) > 0")
                    }
                    pathBindings.append(.text(foldSearchText(path)))
                }
            }
            bindings.append(contentsOf: pathBindings)
            if try IndexStore.hasTrigram(database), let term = query.trigramTerm {
                conditions.append("e.id IN (SELECT rowid FROM \(trigramTable) WHERE \(trigramTable) MATCH ?)")
                bindings.append(.text("\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\""))
            }
            for term in query.terms {
                conditions.append("instr(\(matchColumn), ?) > 0")
                bindings.append(.text(term))
            }
            let filterExtensions = Set(filter.extensions.map(foldSearchText))
            let queryExtensions = Set(query.extensions)
            let extensions = filterExtensions.isEmpty || queryExtensions.isEmpty
                ? filterExtensions.union(queryExtensions) : filterExtensions.intersection(queryExtensions)
            if extensions.isEmpty && !filterExtensions.isEmpty && !queryExtensions.isEmpty {
                return SearchPage(results: [], next: nil)
            }
            if !extensions.isEmpty {
                let placeholders = Array(repeating: "?", count: extensions.count).joined(separator: ", ")
                conditions.append("e.extension IN (\(placeholders)) AND e.kind != 2")
                bindings.append(contentsOf: extensions.sorted().map(SQLiteValue.text))
            }
            let numericSort: (column: String, resultIndex: Int32)?
            switch ordering.field {
            case .name, .path: numericSort = nil
            case .size: numericSort = ("e.size_bytes", 6)
            case .modified: numericSort = ("e.modified_ms", 7)
            case .accessed: numericSort = ("e.accessed_ms", 8)
            }
            let direction = ordering.ascending ? "ASC" : "DESC"
            let comparison = ordering.ascending ? ">" : "<"
            let sortKey = ordering.field == .path ? "folder.folded || '/' || e.folded" : "e.folded"
            let nameOrder = "\(sortKey) \(direction), e.id \(direction)"
            let order = numericSort.map { "\($0.column) \(direction) NULLS LAST, \(nameOrder)" } ?? nameOrder
            if let after, after.ordering == ordering {
                let nameCursor = "(\(sortKey), e.id) \(comparison) (?, ?)"
                if let column = numericSort?.column {
                    if let value = after.sortValue {
                        conditions.append("(\(column) IS NULL OR (\(column), e.folded, e.id) \(comparison) (?, ?, ?))")
                        bindings.append(.integer(value))
                    } else {
                        conditions.append("\(column) IS NULL AND \(nameCursor)")
                    }
                } else {
                    conditions.append(nameCursor)
                }
                bindings.append(contentsOf: [.text(after.folded), .integer(after.id)])
            }

            let limit = min(1_000, max(1, limit))
            let joinPathIndex = searchesPathFragments ? "JOIN folder_paths folder ON folder.id = e.parent_id" : ""
            let selection = try database.prepare("""
                WITH RECURSIVE \(definitions.joined(separator: ", "))
                SELECT e.id, e.name, e.folded, e.kind, e.parent_id, r.path, e.size_bytes, e.modified_ms, e.accessed_ms, \(sortKey)
                FROM entries e JOIN roots r ON r.id = e.root_id \(joinBody) \(joinPathIndex)
                WHERE \(conditions.joined(separator: " AND "))
                ORDER BY \(order) LIMIT ?
                """)
            bindings.append(.integer(visit == nil ? Int64(limit + 1) : -1))
            try selection.bind(bindings)

            let ancestors = try database.prepare("SELECT parent_id, name FROM entries WHERE id = ?")
            var pathCache: [Int64: String] = [:]
            var results: [SearchResult] = []
            var next: SearchCursor?
            while try selection.step() {
                try cancellation.check()
                if results.count == limit {
                    return SearchPage(results: results, next: next)
                }
                let id = selection.integer(0)
                let name = selection.text(1)
                let path = try pathForParent(
                    selection.integer(4), rootPath: selection.text(5), statement: ancestors, cache: &pathCache
                )
                let result = SearchResult(
                    id: id, name: name, path: joinPath(path, name),
                    kind: FileKind(rawValue: Int(selection.integer(3))) ?? .other,
                    sizeBytes: selection.optionalInteger(6),
                    modificationDate: date(selection.optionalInteger(7)),
                    lastAccessDate: date(selection.optionalInteger(8))
                )
                if let visit { try visit(result); continue }
                results.append(result)
                next = SearchCursor(ordering: ordering, folded: selection.text(9), id: id,
                                    sortValue: numericSort.flatMap { selection.optionalInteger($0.resultIndex) })
            }
            return SearchPage(results: results, next: nil)
        }
    }

    private static func date(_ milliseconds: Int64?) -> Date? {
        milliseconds.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
    }

    static func directoryID(_ path: String, database: SQLiteConnection) throws -> Int64? {
        try indexedEntry(at: path, directoryOnly: true, database: database)?.id
    }

    static func indexedEntry(at path: String, directoryOnly: Bool = false,
                             database: SQLiteConnection) throws -> (id: Int64, hidden: Bool)? {
        let roots = try database.prepare("""
            SELECT e.id, r.path, e.hidden FROM entries e JOIN roots r ON r.id = e.root_id
            WHERE e.parent_id IS NULL AND e.blocked = 0 AND r.available = 1 ORDER BY length(r.path) DESC
            """)
        let children = try database.prepare("""
            SELECT id, hidden, kind FROM entries WHERE parent_id = ? AND name = ? AND blocked = 0
            """)
        rootLoop: while try roots.step() {
            let root = roots.text(1)
            guard containsPath(root, path) else { continue }
            var id = roots.integer(0)
            var hidden = roots.integer(2) != 0
            let components = path.utf8.dropFirst(root.utf8.count).split(separator: UInt8(ascii: "/"))
            for (offset, component) in components.enumerated() {
                try children.bind([.integer(id), .text(String(decoding: component, as: UTF8.self))])
                guard try children.step() else { continue rootLoop }
                if directoryOnly || offset < components.count - 1 {
                    guard children.integer(2) == Int64(FileKind.directory.rawValue) else { continue rootLoop }
                }
                id = children.integer(0)
                hidden = children.integer(1) != 0
            }
            return (id, hidden)
        }
        return nil
    }

    static func pathForParent(
        _ parent: Int64, rootPath: String, statement: SQLiteStatement, cache: inout [Int64: String]
    ) throws -> String {
        var trail: [(id: Int64, name: String)] = []
        var current = parent
        while cache[current] == nil {
            try statement.bind([.integer(current)])
            guard try statement.step() else {
                throw SQLiteFailure(code: -1, message: "无法解析索引中的父目录")
            }
            if statement.isNull(0) {
                cache[current] = rootPath
                break
            }
            trail.append((current, statement.text(1)))
            current = statement.integer(0)
        }
        var path = cache[current] ?? rootPath
        for node in trail.reversed() {
            path = joinPath(path, node.name)
            cache[node.id] = path
        }
        return path
    }
}
