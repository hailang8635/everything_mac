import CDirectoryScan
import Darwin
import Foundation
import PDFKit

struct ContentSource {
    let id: Int64
    let rootID: Int64
    let path: String
    let inode: UInt64
    let size: Int64
    let modified: Int64
    let changed: Int64
    let previousAccess: Int64?
    let isPDF: Bool

    func matches(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_ino == inode && info.st_size == size
            && milliseconds(info.st_mtimespec) == modified
            && milliseconds(info.st_ctimespec) == changed
    }
}

struct ExtractedContent {
    let source: ContentSource
    let body: String?
    let cacheResult: Bool
    let indexedRead: Int64?
}

enum ContentIndex {
    private static let textLimit = 8 * 1024 * 1024
    private static let pdfLimit = 64 * 1024 * 1024
    private static let extensions = """
        pdf txt text md markdown mdx log csv tsv json jsonl xml yaml yml toml ini cfg conf properties
        htm html css scss less svg js jsx mjs cjs ts tsx vue astro swift m mm h c cc cpp hpp go rs
        py rb php java kt kts scala cs fs vb r dart lua pl sh zsh bash fish ps1 sql tex gradle
        """.split(whereSeparator: \.isWhitespace).map(String.init)

    static func prepare(_ database: SQLiteConnection) throws {
        try database.execute("""
            CREATE TABLE IF NOT EXISTS entry_contents (
                entry_id INTEGER PRIMARY KEY,
                body TEXT
            );
            CREATE TRIGGER IF NOT EXISTS entry_contents_prune AFTER DELETE ON entries BEGIN
                DELETE FROM entry_contents WHERE entry_id = old.id;
            END;
            CREATE TRIGGER IF NOT EXISTS entry_contents_invalidate
            AFTER UPDATE OF modified_ms, changed_ms, size_bytes ON entries
            WHEN old.modified_ms IS NOT new.modified_ms OR old.changed_ms IS NOT new.changed_ms
                OR old.size_bytes IS NOT new.size_bytes BEGIN
                DELETE FROM entry_contents WHERE entry_id = old.id;
            END;
            """)
        if try IndexStore.hasTrigram(database),
           try !database.prepare("SELECT 1 FROM sqlite_schema WHERE name = 'entry_body_fts'").step() {
            try database.transaction {
                try database.execute("""
                    CREATE VIRTUAL TABLE entry_body_fts USING fts5(
                        body, content='entry_contents', content_rowid='entry_id', tokenize='trigram case_sensitive 1'
                    );
                    CREATE TRIGGER entry_body_insert AFTER INSERT ON entry_contents
                    WHEN new.body IS NOT NULL BEGIN
                        INSERT INTO entry_body_fts(rowid, body) VALUES(new.entry_id, new.body);
                    END;
                    CREATE TRIGGER entry_body_delete AFTER DELETE ON entry_contents
                    WHEN old.body IS NOT NULL BEGIN
                        INSERT INTO entry_body_fts(entry_body_fts, rowid, body) VALUES('delete', old.entry_id, old.body);
                    END;
                    INSERT INTO entry_body_fts(rowid, body) SELECT entry_id, body FROM entry_contents WHERE body IS NOT NULL;
                    """)
            }
        }
    }

    static func pending(
        at url: URL, after previous: ContentSource?, directory: String?, showHidden: Bool, cancellation: SearchCancellation
    ) throws -> [ContentSource] {
        let reader = try SQLiteConnection(url: url, readOnly: true)
        return try reader.withCancellation(cancellation) {
            try reader.execute("BEGIN")
            defer { try? reader.execute("ROLLBACK") }
            var definitions = SearchReader.blockedDirectories
            var scopeCondition = ""
            var scopeBinding: [SQLiteValue] = []
            if let directory {
                guard let id = try SearchReader.directoryID(directory, database: reader) else {
                    throw IndexFailure("该文件夹还没有可用的文件索引。")
                }
                definitions += """
                    , scope(id) AS (
                        SELECT ? UNION ALL SELECT e.id FROM entries e JOIN scope ON e.parent_id = scope.id
                    )
                    """
                scopeCondition = "AND e.id IN (SELECT id FROM scope)"
                scopeBinding = [.integer(id)]
            }
            let placeholders = Array(repeating: "?", count: extensions.count).joined(separator: ", ")
            let select = try reader.prepare("""
                WITH RECURSIVE \(definitions)
                SELECT e.id, e.name, e.parent_id, r.path, e.inode, e.size_bytes,
                       e.modified_ms, e.changed_ms, e.accessed_ms, e.extension, e.root_id
                FROM entries e JOIN roots r ON r.id = e.root_id
                LEFT JOIN entry_contents c ON c.entry_id = e.id
                WHERE (e.root_id, e.id) > (?, ?) AND c.entry_id IS NULL AND e.kind = 1 AND r.available = 1
                    AND e.size_bytes IS NOT NULL AND e.modified_ms IS NOT NULL AND e.changed_ms IS NOT NULL
                    AND e.id NOT IN (SELECT id FROM blocked) AND (? = 1 OR e.hidden = 0)
                    AND (e.extension IN (\(placeholders)) OR e.folded IN ('makefile', 'dockerfile', 'readme', 'license'))
                    \(scopeCondition)
                ORDER BY e.root_id, e.id LIMIT 24
                """)
            try select.bind(scopeBinding + [
                .integer(previous?.rootID ?? 0), .integer(previous?.id ?? 0), .integer(showHidden ? 1 : 0),
            ] + extensions.map(SQLiteValue.text))
            let parents = try reader.prepare("SELECT parent_id, name FROM entries WHERE id = ?")
            var pathCache: [Int64: String] = [:]
            var sources: [ContentSource] = []
            while try select.step() {
                let folder = try SearchReader.pathForParent(
                    select.integer(2), rootPath: select.text(3), statement: parents, cache: &pathCache
                )
                sources.append(ContentSource(
                    id: select.integer(0), rootID: select.integer(10), path: joinPath(folder, select.text(1)),
                    inode: UInt64(select.text(4)) ?? 0,
                    size: select.integer(5), modified: select.integer(6), changed: select.integer(7),
                    previousAccess: select.optionalInteger(8), isPDF: select.text(9) == "pdf"
                ))
            }
            return sources
        }
    }

    static func extract(_ source: ContentSource, cancellation: SearchCancellation) -> ExtractedContent {
        let unread = ExtractedContent(source: source, body: nil, cacheResult: false, indexedRead: nil)
        guard !cancellation.isCancelled else { return unread }
        let limit = source.isPDF ? pdfLimit : textLimit
        if source.size > limit || source.size == 0 {
            return ExtractedContent(source: source, body: nil, cacheResult: true, indexedRead: nil)
        }

        // Check the opened descriptor: an indexed path may have been replaced in the meantime.
        let fd = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return unread }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat()
        guard ms_validate_path(fd, source.path) == 0, fstat(fd, &before) == 0, source.matches(before) else { return unread }

        let data = try? file.read(upToCount: Int(source.size) + 1)
        var after = stat()
        guard fstat(fd, &after) == 0 else { return unread }
        let beforeAccess = milliseconds(before.st_atimespec)
        let afterAccess = milliseconds(after.st_atimespec)
        let indexedRead = beforeAccess == afterAccess ? nil : afterAccess
        guard let data, data.count == source.size, source.matches(after), !cancellation.isCancelled else {
            return ExtractedContent(source: source, body: nil, cacheResult: false, indexedRead: indexedRead)
        }
        let text = source.isPDF ? extractPDF(data, cancellation: cancellation) : decodeText(data)
        let body = text.map { foldSearchText($0.replacingOccurrences(of: "\0", with: " ")) }
        return ExtractedContent(source: source, body: body, cacheResult: !cancellation.isCancelled, indexedRead: indexedRead)
    }

    private static func decodeText(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        guard !data.contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func extractPDF(_ data: Data, cancellation: SearchCancellation) -> String? {
        guard let pdf = PDFDocument(data: data), !pdf.isLocked else { return nil }
        var text = ""
        var byteCount = 0
        for index in 0..<pdf.pageCount {
            guard !cancellation.isCancelled else { return nil }
            if let pageText = autoreleasepool(invoking: { pdf.page(at: index)?.string }), !pageText.isEmpty {
                byteCount += pageText.utf8.count + 1
                guard byteCount <= textLimit else { return nil }
                text.append(pageText)
                text.append("\n")
            }
        }
        return text.isEmpty ? nil : text
    }

    static func save(_ batch: [ExtractedContent], in database: SQLiteConnection) throws -> [String] {
        try database.transaction {
            var indexedPaths: [String] = []
            let insert = try database.prepare("""
                INSERT OR IGNORE INTO entry_contents(entry_id, body)
                SELECT e.id, ? FROM entries e JOIN roots r ON r.id = e.root_id
                WHERE e.id = ? AND e.size_bytes = ? AND e.modified_ms = ? AND e.changed_ms = ? AND r.available = 1
                """)
            let recordRead = try database.prepare("""
                UPDATE entries SET indexed_read_ms = ?,
                    accessed_ms = CASE WHEN accessed_ms IS ? THEN ? ELSE accessed_ms END
                WHERE id = ? AND size_bytes = ? AND modified_ms = ? AND changed_ms = ?
                """)
            for result in batch {
                let source = result.source
                let identity = [
                    SQLiteValue.integer(source.id), .integer(source.size), .integer(source.modified), .integer(source.changed),
                ]
                if let read = result.indexedRead {
                    try recordRead.bind([.integer(read), .integer(read), SQLiteValue(source.previousAccess)] + identity)
                    _ = try recordRead.step()
                }
                if result.cacheResult {
                    try insert.bind([result.body.map(SQLiteValue.text) ?? .null] + identity)
                    _ = try insert.step()
                    if result.body != nil && database.changedRows > 0 { indexedPaths.append(source.path) }
                }
            }
            return indexedPaths
        }
    }
}
