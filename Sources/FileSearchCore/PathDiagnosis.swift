import Darwin
import Foundation

public struct PathDiagnosis: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case indexed
        case hidden
        case ignored(String)
        case notIndexed
        case missing
        case accessDenied
        case unableToRead(String)
    }

    public let path: String
    public let isDirectory: Bool
    public let status: Status

    public var folderToIndex: URL {
        let url = URL(fileURLWithPath: path, isDirectory: isDirectory)
        return isDirectory ? url : url.deletingLastPathComponent()
    }

    static func read(_ target: URL, from databaseURL: URL, excludedDirectory: String) throws -> PathDiagnosis {
        let proposed = target.standardizedFileURL.path
        var info = stat()
        guard lstat(proposed, &info) == 0 else {
            return PathDiagnosis(path: proposed, isDirectory: false, status: fileError(errno))
        }

        let isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
        let isSymlink = (info.st_mode & S_IFMT) == S_IFLNK
        let parent = (proposed as NSString).deletingLastPathComponent
        let canonicalParent = (try? canonicalPath(parent)) ?? parent
        let path = if isSymlink {
            joinPath(canonicalParent, (proposed as NSString).lastPathComponent)
        } else {
            (try? canonicalPath(proposed)) ?? proposed
        }

        let status = try inspect(path: path, isDirectory: isDirectory, parent: canonicalParent,
                                 databaseURL: databaseURL, excludedDirectory: excludedDirectory)
        return PathDiagnosis(path: path, isDirectory: isDirectory, status: status)
    }

    private static func inspect(path: String, isDirectory: Bool, parent: String,
                                databaseURL: URL, excludedDirectory: String) throws -> Status {
        if containsPath(excludedDirectory, path) { return .ignored("应用索引数据目录") }
        if !isDirectory, (path as NSString).lastPathComponent == ".DS_Store" { return .ignored(".DS_Store") }

        let database = try SQLiteConnection(url: databaseURL, readOnly: true)
        try database.execute("BEGIN")
        defer { try? database.execute("ROLLBACK") }

        let settings = try database.prepare("""
            SELECT name, value FROM index_settings WHERE name IN ('ignorePatterns', 'ignoredPaths', 'ignoredDirectoryNames')
            """)
        var patterns: [String: [String]] = [:]
        while try settings.step() {
            patterns[settings.text(0)] = try JSONDecoder().decode([String].self, from: Data(settings.text(1).utf8))
        }
        let exclusions = if let configured = patterns["ignorePatterns"] {
            IndexExclusions(patterns: configured)
        } else {
            IndexExclusions(patterns["ignoredPaths"] ?? [], directoryNames: patterns["ignoredDirectoryNames"] ?? [])
        }
        let shares = try database.prepare("SELECT path FROM roots WHERE volume LIKE 'share:%'")
        var mountedShare = false
        while try shares.step() {
            if containsPath(shares.text(0), path) { mountedShare = true; break }
        }
        if let rule = exclusions.exclusionRule(for: path, isDirectory: isDirectory, mountedShare: mountedShare) {
            return .ignored(rule)
        }

        let exactRule = try database.prepare("SELECT is_directory FROM ignored_paths WHERE path = ?")
        var current = path
        while !current.isEmpty {
            if mountedShare && current == "/Volumes" { break }
            try exactRule.bind([.text(current)])
            if try exactRule.step(), current == path || exactRule.integer(0) != 0 { return .ignored(current) }
            if current == "/" { break }
            current = (current as NSString).deletingLastPathComponent
        }

        // Check directory access without listing children or reading file contents.
        let fd = open(isDirectory ? path : parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return fileError(errno) }
        close(fd)

        guard let entry = try SearchReader.indexedEntry(at: path, database: database) else { return .notIndexed }
        return entry.hidden ? .hidden : .indexed
    }

    private static func fileError(_ code: Int32) -> Status {
        switch code {
        case EACCES, EPERM: return .accessDenied
        case ENOENT, ENOTDIR: return .missing
        default: return .unableToRead(String(cString: strerror(code)))
        }
    }
}
