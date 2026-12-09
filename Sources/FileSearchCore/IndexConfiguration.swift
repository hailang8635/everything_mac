import Darwin
import Foundation

public struct IndexConfiguration: Codable, Sendable {
    public var indexWholeDisk: Bool
    public var priorityFolders: [String]
    public var ignoredPaths: [String]
    public var ignoredDirectoryNames: [String]
    public var maintenanceIntervalSeconds: UInt32
    public var incrementalScanIntervalSeconds: UInt32
    public private(set) var ignoredFolderPaths: [String] = []

    public static let defaultMaintenanceIntervalSeconds: UInt32 = 300
    public static let defaultIncrementalScanIntervalSeconds: UInt32 = 60
    private static let defaultIgnoredDirectoryNames = ["node_modules", "site-packages", ".venv"]

    private enum CodingKeys: String, CodingKey {
        case indexWholeDisk, priorityFolders, ignoredPaths, ignoredDirectoryNames, ignoredFolderPaths
        case maintenanceIntervalSeconds, incrementalScanIntervalSeconds
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        indexWholeDisk = try fields.decode(Bool.self, forKey: .indexWholeDisk)
        priorityFolders = try fields.decode([String].self, forKey: .priorityFolders)
        try Self.validatePriorityFolders(priorityFolders)
        maintenanceIntervalSeconds = try fields.decodeIfPresent(UInt32.self, forKey: .maintenanceIntervalSeconds)
            ?? Self.defaultMaintenanceIntervalSeconds
        try Self.validateMaintenanceInterval(maintenanceIntervalSeconds)
        incrementalScanIntervalSeconds = try fields.decodeIfPresent(UInt32.self, forKey: .incrementalScanIntervalSeconds)
            ?? Self.defaultIncrementalScanIntervalSeconds

        var directories = try fields.decodeIfPresent([String].self, forKey: .ignoredDirectoryNames)
            ?? Self.defaultIgnoredDirectoryNames
        for name in directories where !Self.isDirectoryName(name) {
            throw IndexFailure("ignoredDirectoryNames 只接受单个目录名：\(name)")
        }
        var knownNames = Set(directories)
        var paths: [String] = []
        for rule in try fields.decode([String].self, forKey: .ignoredPaths) {
            if Self.isAbsolutePath(rule) {
                paths.append(rule)
            } else if Self.isDirectoryName(rule) {
                if knownNames.insert(rule).inserted { directories.append(rule) }
            } else {
                throw IndexFailure("ignoredPaths 需要以 / 或 ~/ 开头的路径，或单个目录名：\(rule)")
            }
        }
        ignoredPaths = paths
        ignoredDirectoryNames = directories
        ignoredFolderPaths = try fields.decodeIfPresent([String].self, forKey: .ignoredFolderPaths) ?? []
        for path in ignoredFolderPaths where !Self.isAbsolutePath(path) {
            throw IndexFailure("ignoredFolderPaths 的路径必须以 / 或 ~/ 开头：\(path)")
        }
    }

    private static func isAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") || path.hasPrefix("~/")
    }

    static func validatePriorityFolders(_ paths: [String]) throws {
        for path in paths where !isAbsolutePath(path) {
            throw IndexFailure("priorityFolders 的路径必须以 / 或 ~/ 开头：\(path)")
        }
    }

    static func validateMaintenanceInterval(_ seconds: UInt32) throws {
        guard seconds > 0 else { throw IndexFailure("maintenanceIntervalSeconds 必须为正整数。") }
    }

    private static func isDirectoryName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
    }

    public static func load(at url: URL) throws -> IndexConfiguration {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let template = try defaultTemplate()
            let configuration = try decode(template, from: url)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try template.write(to: url, options: [.atomic])
            return configuration
        }
        return try decode(data, from: url)
    }

    private static func defaultTemplate() throws -> Data {
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        guard let url = bundle.url(forResource: "index-config", withExtension: "json") else {
            throw IndexFailure("缺少默认的 index-config.json。")
        }
        return try Data(contentsOf: url)
    }

    static func decode(_ data: Data, from url: URL) throws -> IndexConfiguration {
        do {
            return try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw IndexFailure("无法读取 \(url.lastPathComponent)：\(error.localizedDescription)")
        }
    }

    public func priorityURLs() -> [URL] {
        priorityFolders.map(Self.directoryURL)
    }

    public static func directoryURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    }

    public static func normalizedDirectoryPath(_ path: String) -> String {
        let absolute = directoryURL(path).path
        return (try? canonicalPath(absolute)) ?? absolute
    }

    public func bootDiskRoots() throws -> [URL] {
        guard indexWholeDisk else { return [] }
        // The writable Data volume contains user files and third-party applications.
        // Use the ordinary mount path for entries visible through a macOS firmlink.
        let data = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
        let entries = try FileManager.default.contentsOfDirectory(at: data, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return entries.sorted { $0.path < $1.path }.compactMap { entry in
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { return nil }
            let projected = URL(fileURLWithPath: "/" + entry.lastPathComponent, isDirectory: true)
            var actual = stat(), alias = stat()
            if lstat(entry.path, &actual) == 0, lstat(projected.path, &alias) == 0,
               actual.st_dev == alias.st_dev, actual.st_ino == alias.st_ino {
                return projected
            }
            return entry
        }
    }
}

struct IgnoredFolderConfigurationEdit {
    let paths: Set<String>
    let fileEdit: IndexConfigurationEdit

    init(at url: URL, adding additions: Set<String> = [], removing removal: String? = nil) throws {
        let contents = try Data(contentsOf: url)
        let config = try IndexConfiguration.decode(contents, from: url)
        var folderPaths = config.ignoredFolderPaths
        if let removal {
            folderPaths.removeAll { IndexConfiguration.normalizedDirectoryPath($0) == removal }
        }
        var resolved = Set(folderPaths.map(IndexConfiguration.normalizedDirectoryPath))
        for path in additions.sorted() where resolved.insert(path).inserted {
            folderPaths.append(path)
        }
        paths = resolved
        fileEdit = try IndexConfigurationEdit(at: url, original: contents, replacing: "ignoredFolderPaths",
                                              with: folderPaths == config.ignoredFolderPaths ? nil : folderPaths)
    }
}

struct IndexConfigurationEdit {
    private let url: URL
    private let original: Data
    private let updated: Data

    init(at url: URL, original: Data, replacing field: String, with values: [String]?) throws {
        self.url = url
        self.original = original
        guard let values else {
            updated = original
            return
        }
        guard var object = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
            throw IndexFailure("无法更新 \(url.lastPathComponent)。")
        }
        object[field] = values
        var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        updated = data
    }

    func write() throws -> Bool {
        guard original != updated else { return false }
        guard try Data(contentsOf: url) == original else {
            throw IndexFailure("索引配置刚刚被修改，请重试。")
        }
        try updated.write(to: url, options: .atomic)
        return true
    }

    func restoreOriginalIfUnchanged() throws {
        if try Data(contentsOf: url) == updated {
            try original.write(to: url, options: .atomic)
        }
    }
}

struct IndexExclusions {
    let paths: Set<String>
    let globs: [(prefix: String, pattern: String)]
    let directoryNames: Set<String>

    init(_ rawPaths: [String] = [], directoryNames: [String] = []) {
        var exact: Set<String> = []
        var patterns: [String] = []
        for raw in rawPaths {
            let expanded = (raw as NSString).expandingTildeInPath
            if expanded.contains("*") || expanded.contains("?") || expanded.contains("[") {
                let path = (expanded as NSString).standardizingPath
                let prefix = path.prefix { $0 != "*" && $0 != "?" && $0 != "[" }
                let parent = (String(prefix) as NSString).deletingLastPathComponent
                if let resolved = try? canonicalPath(parent), parent != resolved, containsPath(parent, path) {
                    patterns.append(resolved + String(path.dropFirst(parent.count)))
                } else {
                    patterns.append(path)
                }
            } else {
                let path = (expanded as NSString).standardizingPath
                exact.insert(path)
                if let resolved = try? canonicalPath(path) { exact.insert(resolved) }
            }
        }
        paths = exact
        self.directoryNames = Set(directoryNames)
        globs = Set(patterns).sorted().map { pattern in
            (String(pattern.prefix { $0 != "*" && $0 != "?" && $0 != "[" }), pattern)
        }
    }

    func matches(_ path: String, directoryName: String? = nil) -> Bool {
        if let directoryName, directoryNames.contains(directoryName) { return true }
        return paths.contains(path) || globs.contains { path.hasPrefix($0.prefix) && fnmatch($0.pattern, path, FNM_PATHNAME) == 0 }
    }

    func excludes(_ path: String, isDirectory: Bool = true) -> Bool {
        if paths.isEmpty && globs.isEmpty && directoryNames.isEmpty { return false }
        var current = path
        var directory = isDirectory
        while !current.isEmpty {
            let name = directory && !directoryNames.isEmpty ? (current as NSString).lastPathComponent : nil
            if matches(current, directoryName: name) { return true }
            if current == "/" { break }
            current = (current as NSString).deletingLastPathComponent
            directory = true
        }
        return false
    }
}
