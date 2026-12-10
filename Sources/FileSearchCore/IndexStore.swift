import Foundation

struct IndexedRoot {
    let id: Int64
    let path: String
    let volume: String?
    let inode: UInt64?
    let event: UInt64?
    let available: Bool
    let warning: String?
}

struct DirectoryEntry {
    let name: String
    let kind: FileKind
    let inode: UInt64
    var hidden: Bool
    var sizeBytes: Int64? = nil
    var modifiedMilliseconds: Int64? = nil
    var changedMilliseconds: Int64? = nil
    var accessedMilliseconds: Int64? = nil
}

struct StoredChild {
    let id: Int64
    let entry: DirectoryEntry
    let blocked: Bool
    let indexedReadMilliseconds: Int64?
}

final class IndexStore {
    let database: SQLiteConnection
    let selectPendingDirectory: SQLiteStatement
    private let selectChildren: SQLiteStatement
    private let insertEntry: SQLiteStatement
    private let deleteTree: SQLiteStatement
    private let setBlocked: SQLiteStatement
    private let updateMetadata: SQLiteStatement

    init(url: URL) throws {
        let database = try SQLiteConnection(url: url)
        self.database = database
        try database.execute("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;

            CREATE TABLE IF NOT EXISTS roots (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT NOT NULL UNIQUE,
                volume TEXT,
                inode TEXT,
                event TEXT,
                available INTEGER NOT NULL DEFAULT 0,
                warning TEXT
            );
            CREATE TABLE IF NOT EXISTS omitted_default_roots (
                path TEXT PRIMARY KEY
            );
            CREATE TABLE IF NOT EXISTS ignored_paths (
                path TEXT PRIMARY KEY,
                is_directory INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS disk_roots (path TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS index_settings (name TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS entries (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                root_id INTEGER NOT NULL,
                parent_id INTEGER,
                name TEXT NOT NULL,
                folded TEXT NOT NULL,
                extension TEXT NOT NULL,
                kind INTEGER NOT NULL,
                inode TEXT NOT NULL,
                hidden INTEGER NOT NULL DEFAULT 0,
                size_bytes INTEGER,
                modified_ms INTEGER,
                changed_ms INTEGER,
                accessed_ms INTEGER,
                indexed_read_ms INTEGER,
                blocked INTEGER NOT NULL DEFAULT 0,
                UNIQUE (parent_id, name)
            );
            CREATE UNIQUE INDEX IF NOT EXISTS root_entries ON entries(root_id) WHERE parent_id IS NULL;
            CREATE INDEX IF NOT EXISTS entries_by_root ON entries(root_id);
            CREATE INDEX IF NOT EXISTS entries_by_name ON entries(folded, id);
            CREATE INDEX IF NOT EXISTS entries_by_extension ON entries(extension, folded, id);
            CREATE INDEX IF NOT EXISTS blocked_entries ON entries(root_id) WHERE blocked = 1;
            """)

        if try !database.prepare("SELECT 1 FROM pragma_table_info('entries') WHERE name = 'hidden'").step() {
            try database.transaction {
                try database.execute("""
                    ALTER TABLE entries ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0;
                    DELETE FROM entries WHERE name = '.DS_Store' AND kind != 2;
                    UPDATE roots SET event = NULL;
                    """)
            }
        }

        if try !database.prepare("SELECT 1 FROM pragma_table_info('entries') WHERE name = 'modified_ms'").step() {
            try database.transaction {
                try database.execute("""
                    ALTER TABLE entries ADD COLUMN size_bytes INTEGER;
                    ALTER TABLE entries ADD COLUMN modified_ms INTEGER;
                    UPDATE roots SET event = NULL;
                    """)
            }
        }
        if try !database.prepare("SELECT 1 FROM pragma_table_info('entries') WHERE name = 'accessed_ms'").step() {
            try database.transaction {
                try database.execute("""
                    ALTER TABLE entries ADD COLUMN accessed_ms INTEGER;
                    UPDATE roots SET event = NULL;
                    """)
            }
        }
        if try !database.prepare("SELECT 1 FROM pragma_table_info('entries') WHERE name = 'changed_ms'").step() {
            try database.transaction {
                try database.execute("""
                    ALTER TABLE entries ADD COLUMN changed_ms INTEGER;
                    ALTER TABLE entries ADD COLUMN indexed_read_ms INTEGER;
                    UPDATE roots SET event = NULL;
                    """)
            }
        }
        try database.execute("""
            CREATE INDEX IF NOT EXISTS entries_by_size ON entries(size_bytes, folded, id);
            CREATE INDEX IF NOT EXISTS entries_by_modified ON entries(modified_ms, folded, id);
            CREATE INDEX IF NOT EXISTS entries_by_accessed ON entries(accessed_ms, folded, id);
            """)

        if try !Self.hasTrigram(database) {
            do {
                try database.transaction {
                    try database.execute("""
                        CREATE VIRTUAL TABLE entry_names USING fts5(
                            folded, content='entries', content_rowid='id', tokenize='trigram case_sensitive 1'
                        );
                        CREATE TRIGGER entry_names_insert AFTER INSERT ON entries WHEN new.parent_id IS NOT NULL BEGIN
                            INSERT INTO entry_names(rowid, folded) VALUES(new.id, new.folded);
                        END;
                        CREATE TRIGGER entry_names_delete AFTER DELETE ON entries WHEN old.parent_id IS NOT NULL BEGIN
                            INSERT INTO entry_names(entry_names, rowid, folded) VALUES('delete', old.id, old.folded);
                        END;
                        INSERT INTO entry_names(rowid, folded)
                        SELECT id, folded FROM entries WHERE parent_id IS NOT NULL;
                        """)
                }
            } catch let error as SQLiteFailure where
                error.message.contains("no such module: fts5") || error.message.contains("no such tokenizer") {
                // Older system SQLite builds can still use the substring scan.
            }
        }
        try ContentIndex.prepare(database)
        try Self.prepareFolderPaths(database)
        try Self.prepareScanStorage(database)

        selectPendingDirectory = try database.prepare("""
            SELECT entry_id, path, recursive, hidden FROM pending_directories
            WHERE root_id = ? ORDER BY position DESC LIMIT 1
            """)
        selectChildren = try database.prepare("""
            SELECT id, name, kind, inode, hidden, blocked, size_bytes, modified_ms, changed_ms, accessed_ms, indexed_read_ms
            FROM entries WHERE parent_id = ?
            """)
        insertEntry = try database.prepare("""
            INSERT INTO entries(root_id, parent_id, name, folded, extension, kind, inode, hidden,
                                size_bytes, modified_ms, changed_ms, accessed_ms)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        deleteTree = try database.prepare("""
            WITH RECURSIVE tree(id) AS (
                SELECT ? UNION ALL SELECT e.id FROM entries e JOIN tree ON e.parent_id = tree.id
            )
            DELETE FROM entries WHERE id IN (SELECT id FROM tree)
            """)
        setBlocked = try database.prepare("UPDATE entries SET blocked = ? WHERE id = ? AND blocked != ?")
        updateMetadata = try database.prepare("""
            UPDATE entries SET hidden = ?, size_bytes = ?, modified_ms = ?, changed_ms = ?, accessed_ms = ? WHERE id = ?
            """)
    }

    static func hasTrigram(_ database: SQLiteConnection) throws -> Bool {
        let statement = try database.prepare("SELECT 1 FROM sqlite_schema WHERE name = 'entry_names' AND type = 'table'")
        return try statement.step()
    }

    private static func prepareFolderPaths(_ database: SQLiteConnection) throws {
        guard try !database.prepare("SELECT 1 FROM sqlite_schema WHERE name = 'folder_paths'").step() else { return }
        try database.transaction {
            try database.execute("""
                CREATE TABLE folder_paths (id INTEGER PRIMARY KEY, folded TEXT NOT NULL);
                CREATE TRIGGER folder_paths_insert AFTER INSERT ON entries WHEN new.kind = 2 AND new.parent_id IS NOT NULL BEGIN
                    INSERT INTO folder_paths(id, folded)
                    SELECT new.id, rtrim(folded, '/') || '/' || new.folded FROM folder_paths WHERE id = new.parent_id;
                END;
                CREATE TRIGGER folder_paths_delete AFTER DELETE ON entries WHEN old.kind = 2 BEGIN
                    DELETE FROM folder_paths WHERE id = old.id;
                END;
                """)
            let roots = try database.prepare("""
                SELECT e.id, r.path FROM entries e JOIN roots r ON r.id = e.root_id WHERE e.parent_id IS NULL
                """)
            while try roots.step() {
                try database.run("""
                    WITH RECURSIVE directories(id, folded) AS (
                        SELECT ?, ?
                        UNION ALL
                        SELECT e.id, rtrim(d.folded, '/') || '/' || e.folded FROM entries e
                        JOIN directories d ON e.parent_id = d.id WHERE e.kind = 2
                    )
                    INSERT INTO folder_paths SELECT id, folded FROM directories
                    """, [.integer(roots.integer(0)), .text(foldSearchText(roots.text(1)))])
            }
        }
    }

    func roots() throws -> [IndexedRoot] {
        let statement = try database.prepare("""
            SELECT id, path, volume, inode, event, available, warning FROM roots ORDER BY path
            """)
        var roots: [IndexedRoot] = []
        while try statement.step() {
            roots.append(IndexedRoot(
                id: statement.integer(0), path: statement.text(1),
                volume: statement.isNull(2) ? nil : statement.text(2),
                inode: UInt64(statement.text(3)), event: UInt64(statement.text(4)),
                available: statement.integer(5) != 0,
                warning: statement.isNull(6) ? nil : statement.text(6)
            ))
        }
        return roots
    }

    func createRoot(_ path: String, disk: Bool = false) throws -> Int64 {
        try database.transaction { try insertRoot(path, disk: disk) }
    }

    func insertRoot(_ path: String, disk: Bool = false) throws -> Int64 {
        try database.run("INSERT INTO roots(path) VALUES (?)", [.text(path)])
        let rootID = database.lastInsertID
        let entry = DirectoryEntry(name: "", kind: .directory, inode: 0, hidden: false)
        let entryID = try insert(entry, parent: nil, root: rootID)
        try database.run("INSERT INTO folder_paths(id, folded) VALUES (?, ?)", [.integer(entryID), .text(foldSearchText(path))])
        try database.run("DELETE FROM omitted_default_roots WHERE path = ?", [.text(path)])
        if disk { try database.run("INSERT OR IGNORE INTO disk_roots(path) VALUES (?)", [.text(path)]) }
        return rootID
    }

    func omittedDefaultRoots() throws -> Set<String> {
        let statement = try database.prepare("SELECT path FROM omitted_default_roots")
        var paths: Set<String> = []
        while try statement.step() { paths.insert(statement.text(0)) }
        return paths
    }

    func diskRoots() throws -> Set<String> {
        let selection = try database.prepare("SELECT path FROM disk_roots")
        var paths: Set<String> = []
        while try selection.step() { paths.insert(selection.text(0)) }
        return paths
    }

    func prepareIgnorePatterns(_ patterns: [String]) throws {
        let selection = try database.prepare("SELECT value FROM index_settings WHERE name = 'ignorePatterns'")
        let previous = try selection.step()
            ? JSONDecoder().decode([String].self, from: Data(selection.text(0).utf8))
            : nil
        if previous == patterns { return }
        try database.transaction {
            if let previous, patterns.starts(with: previous) {
                let added = patterns.dropFirst(previous.count)
                let names = added.compactMap { IgnorePattern($0)?.literalDirectoryName }
                if names.count == added.count {
                    try pruneDirectories(named: Set(names))
                } else {
                    try invalidateExclusionScans()
                }
            } else {
                try invalidateExclusionScans()
            }
            try saveIgnorePatterns(patterns)
        }
    }

    func saveIgnorePatterns(_ patterns: [String]) throws {
        try database.run("INSERT OR REPLACE INTO index_settings VALUES ('ignorePatterns', ?)",
                         [.text(try encodedIgnorePatterns(patterns))])
        try database.run("DELETE FROM index_settings WHERE name IN ('ignoredPaths', 'ignoredDirectoryNames')")
    }

    private func encodedIgnorePatterns(_ patterns: [String]) throws -> String {
        String(decoding: try JSONEncoder().encode(patterns), as: UTF8.self)
    }

    private func invalidateExclusionScans() throws {
        try database.run("UPDATE roots SET event = NULL")
        try database.run("DELETE FROM pending_directories")
        try database.run("DELETE FROM directory_scans")
    }

    func prepareExclusions(_ patterns: [String], directoryNames: [String] = []) throws {
        let selection = try database.prepare("SELECT name, value FROM index_settings WHERE name IN ('ignoredPaths', 'ignoredDirectoryNames', 'ignorePatterns')")
        var previous: [String: String] = [:]
        while try selection.step() { previous[selection.text(0)] = selection.text(1) }
        let paths = String(decoding: try JSONEncoder().encode(Array(Set(patterns)).sorted()), as: UTF8.self)
        let currentNames = Set(directoryNames)
        let names = String(decoding: try JSONEncoder().encode(currentNames.sorted()), as: UTF8.self)
        let previousNamesValue = previous["ignoredDirectoryNames"] ?? "[]"
        let samePaths = previous["ignoredPaths"] == paths
        if samePaths && previousNamesValue == names { return }
        let previousNames = Set(try JSONDecoder().decode([String].self, from: Data(previousNamesValue.utf8)))
        try database.transaction {
            if samePaths && previousNames.isSubset(of: currentNames) {
                try pruneDirectories(named: currentNames.subtracting(previousNames))
            } else {
                try invalidateExclusionScans()
            }
            try database.run("DELETE FROM index_settings WHERE name = 'ignorePatterns'")
            try database.run("INSERT OR REPLACE INTO index_settings VALUES ('ignoredPaths', ?), ('ignoredDirectoryNames', ?)",
                             [.text(paths), .text(names)])
        }
    }

    private func pruneDirectories(named names: Set<String>) throws {
        let candidates = try database.prepare("""
            SELECT id, name FROM entries WHERE folded = ? AND kind = 2 AND parent_id IS NOT NULL
            """)
        for name in names {
            try candidates.bind([.text(foldSearchText(name))])
            var matches: [Int64] = []
            while try candidates.step() {
                if candidates.text(1) == name { matches.append(candidates.integer(0)) }
            }
            for entry in matches { try removeTree(entry) }
        }
    }

    func ignoreRules() throws -> [IndexIgnoreRule] {
        let selection = try database.prepare("SELECT path, is_directory FROM ignored_paths ORDER BY path")
        var rules: [IndexIgnoreRule] = []
        while try selection.step() {
            rules.append(IndexIgnoreRule(path: selection.text(0), isDirectory: selection.integer(1) != 0))
        }
        return rules
    }

    func saveIgnoreRule(_ rule: IndexIgnoreRule) throws {
        try database.run("""
            INSERT INTO ignored_paths(path, is_directory) VALUES (?, ?)
            ON CONFLICT(path) DO UPDATE SET is_directory = excluded.is_directory
            """, [.text(rule.path), .integer(rule.isDirectory ? 1 : 0)])
    }

    func removeIgnoreRule(_ path: String) throws {
        try database.run("DELETE FROM ignored_paths WHERE path = ?", [.text(path)])
    }

    func clearIgnoredRoot(_ id: Int64) throws {
        try clearSavedScan(id)
        try database.run("DELETE FROM entries WHERE root_id = ? AND parent_id IS NOT NULL", [.integer(id)])
        try database.run("UPDATE roots SET available = 0, event = NULL, warning = NULL WHERE id = ?", [.integer(id)])
    }

    func invalidateScan(_ id: Int64) throws {
        try clearSavedScan(id)
        try database.run("UPDATE roots SET event = NULL WHERE id = ?", [.integer(id)])
    }

    func entryID(at path: String, in root: IndexedRoot) throws -> Int64? {
        guard containsPath(root.path, path) else { return nil }
        var id = try rootEntry(root.id)
        let selection = try database.prepare("SELECT id FROM entries WHERE parent_id = ? AND name = ?")
        let components = path.utf8.dropFirst(root.path.utf8.count).split(separator: UInt8(ascii: "/"))
        for component in components {
            let name = String(decoding: component, as: UTF8.self)
            try selection.bind([.integer(id), .text(name)])
            guard try selection.step() else { return nil }
            id = selection.integer(0)
        }
        return id
    }

    func removeRoot(_ id: Int64, rememberRemoval: Bool = true) throws {
        try database.transaction {
            if rememberRemoval {
                try database.run("""
                    INSERT OR IGNORE INTO omitted_default_roots(path) SELECT path FROM roots WHERE id = ?
                    """, [.integer(id)])
            }
            try database.run("DELETE FROM disk_roots WHERE path = (SELECT path FROM roots WHERE id = ?)", [.integer(id)])
            try clearSavedScan(id)
            try database.run("DELETE FROM entries WHERE root_id = ?", [.integer(id)])
            try database.run("DELETE FROM roots WHERE id = ?", [.integer(id)])
        }
    }

    func suspendRoot(_ id: Int64) throws {
        try database.run("UPDATE roots SET available = 0, warning = NULL WHERE id = ?", [.integer(id)])
    }

    func rootEntry(_ root: Int64) throws -> Int64 {
        let statement = try database.prepare("SELECT id FROM entries WHERE root_id = ? AND parent_id IS NULL")
        try statement.bind([.integer(root)])
        guard try statement.step() else {
            throw SQLiteFailure(code: -1, message: "索引缺少根目录")
        }
        return statement.integer(0)
    }

    func hasChildren(_ directory: Int64) throws -> Bool {
        let statement = try database.prepare("SELECT 1 FROM entries WHERE parent_id = ? LIMIT 1")
        try statement.bind([.integer(directory)])
        return try statement.step()
    }

    func updateRoot(_ root: Int64, volume: String?, inode: UInt64?, event: UInt64?,
                    available: Bool, warning: String?) throws {
        try database.run("""
            UPDATE roots SET volume = ?, inode = ?, event = ?, available = ?, warning = ? WHERE id = ?
            """, [
                volume.map(SQLiteValue.text) ?? .null, inode.map { .text(String($0)) } ?? .null,
                event.map { .text(String($0)) } ?? .null, .integer(available ? 1 : 0),
                warning.map(SQLiteValue.text) ?? .null, .integer(root),
            ])
    }

    func children(_ directory: Int64) throws -> [Data: StoredChild] {
        try selectChildren.bind([.integer(directory)])
        var children: [Data: StoredChild] = [:]
        while try selectChildren.step() {
            let name = selectChildren.text(1)
            let kind = FileKind(rawValue: Int(selectChildren.integer(2))) ?? .other
            let entry = DirectoryEntry(name: name, kind: kind, inode: UInt64(selectChildren.text(3)) ?? 0,
                                       hidden: selectChildren.integer(4) != 0,
                                       sizeBytes: selectChildren.optionalInteger(6),
                                       modifiedMilliseconds: selectChildren.optionalInteger(7),
                                       changedMilliseconds: selectChildren.optionalInteger(8),
                                       accessedMilliseconds: selectChildren.optionalInteger(9))
            children[Data(name.utf8)] = StoredChild(
                id: selectChildren.integer(0), entry: entry, blocked: selectChildren.integer(5) != 0,
                indexedReadMilliseconds: selectChildren.optionalInteger(10)
            )
        }
        return children
    }

    func insert(_ entry: DirectoryEntry, parent: Int64?, root: Int64) throws -> Int64 {
        let ext = entry.kind == .directory ? "" : (entry.name as NSString).pathExtension
        try insertEntry.bind([
            .integer(root), parent.map(SQLiteValue.integer) ?? .null, .text(entry.name),
            .text(foldSearchText(entry.name)), .text(foldSearchText(ext)),
            .integer(Int64(entry.kind.rawValue)), .text(String(entry.inode)),
            .integer(entry.hidden ? 1 : 0),
            SQLiteValue(entry.sizeBytes), SQLiteValue(entry.modifiedMilliseconds),
            SQLiteValue(entry.changedMilliseconds), SQLiteValue(entry.accessedMilliseconds),
        ])
        _ = try insertEntry.step()
        return database.lastInsertID
    }

    func updateMetadata(_ id: Int64, entry: DirectoryEntry) throws {
        try updateMetadata.bind([
            .integer(entry.hidden ? 1 : 0), SQLiteValue(entry.sizeBytes),
            SQLiteValue(entry.modifiedMilliseconds), SQLiteValue(entry.changedMilliseconds),
            SQLiteValue(entry.accessedMilliseconds), .integer(id),
        ])
        _ = try updateMetadata.step()
    }

    func recordAccess(_ id: Int64, milliseconds: Int64) throws {
        try database.run("""
            UPDATE entries SET accessed_ms = ?
            WHERE id = ? AND (accessed_ms IS NULL OR accessed_ms < ?)
            """, [.integer(milliseconds), .integer(id), .integer(milliseconds)])
    }

    func removeTree(_ entry: Int64) throws {
        try deleteTree.bind([.integer(entry)])
        _ = try deleteTree.step()
    }

    func block(_ entry: Int64, _ blocked: Bool) throws {
        let flag = SQLiteValue.integer(blocked ? 1 : 0)
        try setBlocked.bind([flag, .integer(entry), flag])
        _ = try setBlocked.step()
    }

    func hasBlockedEntries(in root: Int64) throws -> Bool {
        let statement = try database.prepare("SELECT 1 FROM entries WHERE root_id = ? AND blocked = 1 LIMIT 1")
        try statement.bind([.integer(root)])
        return try statement.step()
    }
}
