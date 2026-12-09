import Foundation

struct SavedDirectoryScan {
    let completedAt: Date?
    let searchable: Bool
}

extension IndexStore {
    static func prepareScanStorage(_ database: SQLiteConnection) throws {
        try database.execute("""
            CREATE TABLE IF NOT EXISTS directory_scans (
                root_id INTEGER PRIMARY KEY,
                completed_ms INTEGER,
                searchable INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS pending_directories (
                position INTEGER PRIMARY KEY,
                root_id INTEGER NOT NULL,
                entry_id INTEGER NOT NULL UNIQUE,
                path TEXT NOT NULL,
                recursive INTEGER NOT NULL,
                hidden INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS pending_directories_by_root ON pending_directories(root_id, position);
            CREATE TRIGGER IF NOT EXISTS pending_directories_delete AFTER DELETE ON entries WHEN old.kind = 2 BEGIN
                DELETE FROM pending_directories WHERE entry_id = old.id;
            END;
            """)
    }

    func prepareHomeLibraryVisibility(at path: String) throws {
        let applied = try database.prepare("SELECT 1 FROM index_settings WHERE name = 'homeLibraryVisibility' AND value = ?")
        try applied.bind([.text(path)])
        guard try !applied.step() else { return }

        try database.transaction {
            let hiddenDirectory = try database.prepare("SELECT 1 FROM entries WHERE id = ? AND kind = 2 AND hidden = 1")
            for root in try roots() where root.path != path && containsPath(root.path, path) {
                let scan = try savedScan(root.id)
                guard scan != nil || root.event != nil, let id = try entryID(at: path, in: root) else { continue }
                try hiddenDirectory.bind([.integer(id)])
                guard try hiddenDirectory.step() else { continue }
                let directory = IndexedDirectory(id: id, path: path, recursive: true, hidden: true)

                if let scan, scan.completedAt == nil {
                    // Pending descendants may still carry the old inherited visibility.
                    try database.run("DELETE FROM pending_directories WHERE root_id = ? AND (path = ? OR instr(path, ?) = 1)",
                                     [.integer(root.id), .text(path), .text(path + "/")])
                    try enqueueDirectories([directory], in: root.id)
                } else {
                    try beginScan(root.id, at: directory, searchable: true)
                }
            }
            try database.run("INSERT OR REPLACE INTO index_settings VALUES ('homeLibraryVisibility', ?)", [.text(path)])
        }
    }

    func savedScan(_ root: Int64) throws -> SavedDirectoryScan? {
        let statement = try database.prepare("SELECT completed_ms, searchable FROM directory_scans WHERE root_id = ?")
        try statement.bind([.integer(root)])
        guard try statement.step() else { return nil }
        return SavedDirectoryScan(
            completedAt: statement.optionalInteger(0).map { Date(timeIntervalSince1970: Double($0) / 1000) },
            searchable: statement.integer(1) != 0
        )
    }

    func clearSavedScan(_ root: Int64) throws {
        try database.run("DELETE FROM pending_directories WHERE root_id = ?", [.integer(root)])
        try database.run("DELETE FROM directory_scans WHERE root_id = ?", [.integer(root)])
    }

    func beginScan(_ root: Int64, at directory: IndexedDirectory, searchable: Bool) throws {
        try clearSavedScan(root)
        try database.run("INSERT INTO directory_scans(root_id, searchable) VALUES (?, ?)",
                         [.integer(root), .integer(searchable ? 1 : 0)])
        try enqueueDirectories([directory], in: root)
    }

    func completeScan(_ root: Int64, at date: Date) throws {
        let milliseconds = Int64(date.timeIntervalSince1970 * 1000)
        try database.run("""
            INSERT INTO directory_scans(root_id, completed_ms, searchable) VALUES (?, ?, 1)
            ON CONFLICT(root_id) DO UPDATE SET completed_ms = excluded.completed_ms, searchable = 1
            """, [.integer(root), .integer(milliseconds)])
    }

    func enqueueDirectories(_ directories: [IndexedDirectory], in root: Int64) throws {
        guard !directories.isEmpty else { return }
        let statement = try database.prepare("""
            INSERT OR IGNORE INTO pending_directories(root_id, entry_id, path, recursive, hidden) VALUES (?, ?, ?, ?, ?)
            """)
        for directory in directories.reversed() {
            try statement.bind([.integer(root), .integer(directory.id), .text(directory.path),
                                .integer(directory.recursive ? 1 : 0), .integer(directory.hidden ? 1 : 0)])
            _ = try statement.step()
        }
    }

    func nextPendingDirectory(in root: Int64) throws -> IndexedDirectory? {
        try selectPendingDirectory.bind([.integer(root)])
        guard try selectPendingDirectory.step() else { return nil }
        let directory = IndexedDirectory(id: selectPendingDirectory.integer(0), path: selectPendingDirectory.text(1),
                                         recursive: selectPendingDirectory.integer(2) != 0, hidden: selectPendingDirectory.integer(3) != 0)
        _ = try selectPendingDirectory.step()
        return directory
    }

    func pendingDirectoryCount(in root: Int64) throws -> Int {
        let statement = try database.prepare("SELECT count(*) FROM pending_directories WHERE root_id = ?")
        try statement.bind([.integer(root)])
        _ = try statement.step()
        return Int(statement.integer(0))
    }

    func consumeDirectory(_ id: Int64) throws {
        try database.run("DELETE FROM pending_directories WHERE entry_id = ?", [.integer(id)])
    }
}
