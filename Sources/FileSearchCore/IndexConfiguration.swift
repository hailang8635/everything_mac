import Darwin
import Foundation

public struct IndexConfiguration: Codable, Sendable {
    public var indexWholeDisk: Bool
    public var priorityFolders: [String]
    public var ignorePatterns: [String]
    public var maintenanceIntervalSeconds: UInt32
    public var incrementalScanIntervalSeconds: UInt32

    public var folderIntervals: [String: UInt32]
    public var networkScanIntervalSeconds: UInt32

    public static let defaultMaintenanceIntervalSeconds: UInt32 = 300
    public static let defaultIncrementalScanIntervalSeconds: UInt32 = 60
    private static let defaultIgnoredDirectoryNames = ["node_modules", "site-packages", ".venv"]

    private enum CodingKeys: String, CodingKey {
        case indexWholeDisk, priorityFolders, ignorePatterns
        case maintenanceIntervalSeconds, incrementalScanIntervalSeconds, folderIntervals, networkScanIntervalSeconds
    }

    private enum LegacyKeys: String, CodingKey, CaseIterable {
        case ignoredPaths, ignoredDirectoryNames, ignoredFolderPaths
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

        let intervals = try fields.decodeIfPresent([String: UInt32].self, forKey: .folderIntervals)
        folderIntervals = intervals ?? ["~/Desktop": 1, "~/Downloads": 1, "~/Documents": 2,
            "~/Library/Containers/com.tencent.xinWeChat": 5, "~/Library/Containers/com.kingsoft.wpsoffice.mac": 5,
            "~/Library/Containers/com.kingsoft.wpsoffice.mac.global": 5]
        try Self.validatePriorityFolders(Array(folderIntervals.keys))
        networkScanIntervalSeconds = try fields.decodeIfPresent(UInt32.self, forKey: .networkScanIntervalSeconds) ?? 300
        try Self.validateMaintenanceInterval(networkScanIntervalSeconds)

        if let configured = try fields.decodeIfPresent([String].self, forKey: .ignorePatterns) {
            ignorePatterns = configured
        } else {
            ignorePatterns = try Self.legacyPatterns(from: decoder)
        }
    }

    private static func legacyPatterns(from decoder: Decoder) throws -> [String] {
        let fields = try decoder.container(keyedBy: LegacyKeys.self)
        var directories = try fields.decodeIfPresent([String].self, forKey: .ignoredDirectoryNames)
            ?? defaultIgnoredDirectoryNames
        for name in directories where !isDirectoryName(name) {
            throw IndexFailure("ignoredDirectoryNames 只接受单个目录名：\(name)")
        }
        var paths: [String] = []
        for rule in try fields.decodeIfPresent([String].self, forKey: .ignoredPaths) ?? [] {
            if isAbsolutePath(rule) {
                paths.append(rule)
            } else if isDirectoryName(rule) {
                directories.append(rule)
            } else {
                throw IndexFailure("ignoredPaths 需要以 / 或 ~/ 开头的路径，或单个目录名：\(rule)")
            }
        }
        let folders = try fields.decodeIfPresent([String].self, forKey: .ignoredFolderPaths) ?? []
        for path in folders where !isAbsolutePath(path) {
            throw IndexFailure("ignoredFolderPaths 的路径必须以 / 或 ~/ 开头：\(path)")
        }
        return convertLegacyPatterns(paths: paths, names: directories, folders: folders)
    }

    static func convertLegacyPatterns(paths: [String], names: [String], folders: [String] = []) -> [String] {
        // Old path rules used single-component globbing and matched either kind of entry.
        let globPaths = paths.map { path in
            if !path.contains(where: { "*?[".contains($0) }) {
                var literalPath = path
                while literalPath.count > 1 && literalPath.hasSuffix("/") { literalPath.removeLast() }
                return IgnorePattern.literal(literalPath, directory: false)
            }
            var pattern = path.replacingOccurrences(of: #"(?<!\\)\*{2,}"#, with: "*", options: .regularExpression)
            while pattern.count > 1 && pattern.hasSuffix("/") { pattern.removeLast() }
            return pattern.hasSuffix(" ") ? String(pattern.dropLast()) + #"\ "# : pattern
        }
        var seen: Set<String> = []
        return (globPaths + names.map { IgnorePattern.literal($0, directory: true) }
                + folders.map { IgnorePattern.literal($0, directory: true) })
            .filter { seen.insert($0).inserted }
    }

    static var legacyFieldNames: [String] { LegacyKeys.allCases.map(\.rawValue) }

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
        let config = try decode(data, from: url)
        let migration = try IndexConfigurationEdit(at: url, original: data, replacing: "ignorePatterns",
                                                    with: config.ignorePatterns, migratingIgnorePatterns: true)
        _ = try migration.write()
        return config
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
    let originalPatterns: [String]
    let patterns: [String]
    let fileEdit: IndexConfigurationEdit

    init(at url: URL, adding additions: Set<String> = [], removing removal: String? = nil) throws {
        let contents = try Data(contentsOf: url)
        let config = try IndexConfiguration.decode(contents, from: url)
        originalPatterns = config.ignorePatterns
        patterns = Self.update(originalPatterns, adding: additions, removing: removal)
        fileEdit = try IndexConfigurationEdit(at: url, original: contents, replacing: "ignorePatterns",
                                              with: patterns, migratingIgnorePatterns: true)
    }

    static func update(_ patterns: [String], adding additions: Set<String>, removing removal: String?) -> [String] {
        guard !additions.isEmpty || removal != nil else { return patterns }
        let exclusions = IndexExclusions(patterns: patterns)
        let existing = exclusions.explicitDirectoryPaths
        var updated = patterns
        if let removal {
            updated.removeAll { IgnorePattern($0)?.literalDirectoryPath == removal }
        }
        for path in additions.sorted() where !existing.contains(path) {
            updated.append(IgnorePattern.literal(path, directory: true))
        }
        return updated
    }
}

struct IndexConfigurationEdit {
    private let url: URL
    private let original: Data
    private let updated: Data

    init(at url: URL, original: Data, replacing field: String, with values: [String]?,
         migratingIgnorePatterns: Bool = false) throws {
        self.url = url
        self.original = original
        guard let values else {
            updated = original
            return
        }
        guard var object = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
            throw IndexFailure("无法更新 \(url.lastPathComponent)。")
        }
        let legacyFields = migratingIgnorePatterns ? IndexConfiguration.legacyFieldNames : []
        guard object[field] as? [String] != values || legacyFields.contains(where: { object[$0] != nil }) else {
            updated = original
            return
        }
        for key in legacyFields { object.removeValue(forKey: key) }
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
