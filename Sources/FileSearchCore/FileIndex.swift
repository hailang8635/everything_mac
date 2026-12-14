import CoreServices
import Darwin
import Foundation

public struct IndexFailure: LocalizedError {
    let message: String

    init(_ message: String) { self.message = message }

    public var errorDescription: String? { message }
}

public struct RootStatus: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let path: String
    public let available: Bool
    public let warning: String?
}

public struct IndexUpdate: Sendable {
    public let roots: [RootStatus]
    public let workingPath: String?
    public let revision: UInt64
    public let progress: IndexProgress?
    public let ignoreRules: [IndexIgnoreRule]
    public let recentFilePaths: [String]
}

public struct IndexProgress: Equatable, Sendable {
    public let totalScopes: Int
    public internal(set) var completedScopes = 0
    public internal(set) var scannedItems = 0
    public internal(set) var currentPath: String?
    public internal(set) var completedUnits = 0
    public internal(set) var discoveredUnits: Int

    init(totalScopes: Int) {
        self.totalScopes = totalScopes
        discoveredUnits = totalScopes
    }
}

public final class FileIndex: @unchecked Sendable {
    private struct IgnoreRequest {
        let rules: [IndexIgnoreRule]
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct ActiveRoot {
        let location: RootLocation
        let events: VolumeEvents
        let watch: FileEventStream?
        let token: UUID
        var lastID: UInt64?
        var lastScan: Date
        let requiresReconciliation: Bool
    }

    private struct PendingChanges {
        let token: UUID
        var directories: [String: Bool] = [:]
        var lastEvent: UInt64 = 0
    }

    let url: URL
    private let queue = DispatchQueue(label: "everything_mac.Index", qos: .utility)
    private let eventQueue = DispatchQueue(label: "everything_mac.Events", qos: .utility)
    private let ignoreRequestLock = NSLock()
    private var ignoreRequests: [IgnoreRequest] = []
    private let onUpdate: @Sendable (IndexUpdate) -> Void
    private let onLogError: @Sendable (String) -> Void
    private var store: IndexStore?
    private var active: [Int64: ActiveRoot] = [:]
    private var maintenance: DispatchSourceTimer?
    private var timers: [DispatchSourceTimer] = []
    private var folderRules: [(path: String, seconds: UInt32)] = []
    private var defaultInterval: UInt32 = 0
    private var shares: [String: String] = [:]
    private var polling: [Int64: UUID] = [:]
    private var pendingChanges: [Int64: PendingChanges] = [:]
    private var writerLock: Int32 = -1
    private var revision: UInt64 = 0
    private var scanProgress: IndexProgress?
    private var scanLog: IndexFileLog?
    private var recentFiles = RecentIndexFiles()
    private var lastProgressTime = DispatchTime.now()
    private var previousScopeUnits = 0
    private var ignoreRules: [IndexIgnoreRule] = []
    private var ignoredPaths: Set<String> = []
    private var ignoredDirectories: Set<String> = []
    private var configurationExclusions = IndexExclusions()
    private var configurationPatterns: [String]?
    private var priorityPaths: [String] = []
    private var automaticDiskPaths: Set<String> = []
    private var includeAutomaticDiskRoots = true
    private let excludedDirectory: String
    private let homeLibraryPath: String
    private let configurationURL: URL?
    private let readShare: ShareSnapshot.Reader

    public convenience init(database: URL, configuration: URL? = nil,
                            onUpdate: @escaping @Sendable (IndexUpdate) -> Void = { _ in }) {
        self.init(database: database, configuration: configuration, onLogError: { _ in }, onUpdate: onUpdate)
    }

    public convenience init(database: URL, configuration: URL? = nil, onLogError: @escaping @Sendable (String) -> Void,
                            onUpdate: @escaping @Sendable (IndexUpdate) -> Void = { _ in }) {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        self.init(database: database, configuration: configuration, homeLibraryPath: library.resolvingSymlinksInPath().path,
                  onLogError: onLogError, onUpdate: onUpdate)
    }

    init(database: URL, configuration: URL? = nil, homeLibraryPath: String,
         readShare: @escaping ShareSnapshot.Reader = ShareSnapshot.read,
         onLogError: @escaping @Sendable (String) -> Void = { _ in },
         onUpdate: @escaping @Sendable (IndexUpdate) -> Void = { _ in }) {
        self.readShare = readShare
        url = database
        configurationURL = configuration
        excludedDirectory = database.deletingLastPathComponent().resolvingSymlinksInPath().path
        self.homeLibraryPath = homeLibraryPath
        self.onLogError = onLogError
        self.onUpdate = onUpdate
    }

    public var logDirectory: URL {
        url.deletingLastPathComponent().appendingPathComponent("index-logs", isDirectory: true)
    }

    deinit {
        maintenance?.cancel()
        timers.forEach { $0.cancel() }
        if writerLock >= 0 { close(writerLock) }
    }

    public func start(defaultRoots: [URL] = [], diskRoots: [URL] = [], ignoredPaths: [String] = [],
                      ignoredDirectoryNames: [String] = [], ignorePatterns: [String]? = nil,
                      maintenanceIntervalSeconds: UInt32 = IndexConfiguration.defaultMaintenanceIntervalSeconds,
                      incrementalScanIntervalSeconds: UInt32 = 0,
                      folderIntervals: [String: UInt32] = [:],
                      networkScanIntervalSeconds: UInt32 = 300,
                      includeAutomaticDiskRoots: Bool = true) async throws {
        try await perform { [self] in
            guard self.store == nil else { return }
            try IndexConfiguration.validateMaintenanceInterval(maintenanceIntervalSeconds)
            try FileManager.default.createDirectory(
                at: self.url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let lock = try Self.acquireWriterLock(for: self.url)
            let store: IndexStore
            let roots: [IndexedRoot]
            do {
                store = try IndexStore(url: self.url)
                try store.database.execute("UPDATE roots SET available = 0")
                if let configured = try self.synchronizeConfiguredIgnoreRules(in: store) {
                    self.setConfigurationPatterns(configured)
                    try store.prepareIgnorePatterns(configured)
                } else if let ignorePatterns {
                    self.setConfigurationPatterns(ignorePatterns)
                    try store.prepareIgnorePatterns(ignorePatterns)
                } else {
                    self.configurationPatterns = nil
                    self.configurationExclusions = IndexExclusions(ignoredPaths, directoryNames: ignoredDirectoryNames)
                    try store.prepareExclusions(ignoredPaths, directoryNames: ignoredDirectoryNames)
                }
                self.applyIgnoreRules(try store.ignoreRules())
                self.priorityPaths = defaultRoots.map { (try? canonicalPath($0.path)) ?? $0.path }
                try self.registerDefaults(defaultRoots, in: store)
                self.includeAutomaticDiskRoots = includeAutomaticDiskRoots
                if includeAutomaticDiskRoots { try self.registerDiskRoots(diskRoots, in: store) }
                self.automaticDiskPaths = try store.diskRoots()
                try store.prepareHomeLibraryVisibility(at: self.homeLibraryPath)
                roots = try self.orderedRoots(in: store)
            } catch {
                close(lock)
                throw error
            }
            self.shares = Dictionary(uniqueKeysWithValues: roots.compactMap { root in
                guard let identity = root.volume, identity.hasPrefix("share:") else { return nil }
                return (root.path, identity)
            })
            self.writerLock = lock
            self.store = store
            self.removeExpiredIndexLogs()
            self.publish(store)
            if !roots.isEmpty {
                self.withScanProgress(totalScopes: roots.count, in: store) {
                    var restored: Set<Int64> = []
                    for root in roots where !self.isCovered(root.path, in: store) {
                        if self.connect(root, in: store, force: false, cachedOnly: true) {
                            restored.insert(root.id)
                        }
                    }
                    for root in roots {
                        if !restored.contains(root.id) && !self.isCovered(root.path, in: store) {
                            self.connect(root, in: store, force: false)
                        }
                        self.finishScanScope(in: store)
                    }
                }
            }

            self.maintenance = self.scheduleTimer(every: maintenanceIntervalSeconds) { [weak self] in self?.maintain() }
            self.defaultInterval = incrementalScanIntervalSeconds
            self.folderRules = []
            for (key, value) in folderIntervals {
                self.folderRules.append((IndexConfiguration.normalizedDirectoryPath(key), value))
            }
            self.folderRules.sort { $0.path.count > $1.path.count }
            for seconds in Set(folderIntervals.values).union([incrementalScanIntervalSeconds]) where seconds > 0 {
                self.timers.append(self.scheduleTimer(every: seconds) { [weak self] in
                    self?.applyPendingChanges(interval: seconds)
                })
            }
            self.timers.append(self.scheduleTimer(every: max(1, networkScanIntervalSeconds)) { [weak self] in
                self?.refreshShares()
            })
        }
    }

    private func scheduleTimer(every seconds: UInt32, handler: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = DispatchTimeInterval.seconds(Int(seconds))
        timer.schedule(deadline: .now() + interval, repeating: interval,
                       leeway: .milliseconds(min(5_000, Int(seconds) * 100)))
        timer.setEventHandler(handler: handler)
        timer.resume()
        return timer
    }

    public func stop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.maintenance?.cancel()
                self.maintenance = nil
                self.timers.forEach { $0.cancel() }
                self.timers.removeAll()
                self.polling.removeAll()
                self.shares.removeAll()
                self.pendingChanges.removeAll()
                self.active.removeAll()
                try? self.store?.database.execute("PRAGMA wal_checkpoint(PASSIVE)")
                self.store = nil
                if self.writerLock >= 0 {
                    close(self.writerLock)
                    self.writerLock = -1
                }
                continuation.resume()
            }
        }
    }

    public func addRoot(_ url: URL) async throws {
        try await perform {
            let store = try self.requireStore()
            let path = try canonicalPath(url.path)
            guard !self.isIgnored(path) else { throw IndexFailure("此文件夹已在忽略规则中。") }
            _ = try RootLocation(path: path)
            guard !containsPath(self.excludedDirectory, path) else {
                throw IndexFailure("应用索引所在的目录无需加入搜索范围。")
            }
            let roots = try store.roots()
            if roots.contains(where: { $0.path == path }), self.rootIsInScope(path) { return }
            guard !roots.contains(where: { self.rootIsInScope($0.path) && containsPath($0.path, path) }) else {
                throw IndexFailure("所选目录已包含在现有索引范围内。")
            }
            let id = try self.manualRoot(path, in: roots, store: store)
            if let root = try store.roots().first(where: { $0.id == id }) {
                self.withScanProgress(totalScopes: 1, in: store) {
                    self.connect(root, in: store, force: true)
                    self.finishScanScope(in: store)
                }
            }
        }
    }

    public func setPriorityFolders(_ folders: [String], replacing original: [String]) async throws {
        try await perform {
            let store = try self.requireStore()
            guard let configurationURL = self.configurationURL else {
                throw IndexFailure("当前索引未配置 index-config.json。")
            }
            try IndexConfiguration.validatePriorityFolders(folders)
            let contents = try Data(contentsOf: configurationURL)
            let config = try IndexConfiguration.decode(contents, from: configurationURL)
            guard config.priorityFolders == original else {
                throw IndexFailure("优先文件夹已在配置文件中修改，请重新打开设置后再试。")
            }
            let edit = try IndexConfigurationEdit(at: configurationURL, original: contents, replacing: "priorityFolders",
                                                  with: folders == original ? nil : folders)
            let paths = folders.map(IndexConfiguration.normalizedDirectoryPath)
            var known = Set(self.priorityPaths)
            let added = paths.filter { known.insert($0).inserted }
            let additions = try self.unregisteredPaths(added.map(IndexConfiguration.directoryURL), in: store,
                                                       includeRemoved: true)
            let roots = try self.withConfigurationUpdate(in: store, configurationEdit: edit) {
                for path in additions { _ = try store.insertRoot(path) }
                let byPath = Dictionary(uniqueKeysWithValues: try store.roots().map { ($0.path, $0) })
                if !self.includeAutomaticDiskRoots {
                    for path in self.priorityPaths where self.automaticDiskPaths.contains(path) && !paths.contains(path) {
                        if let root = byPath[path] { try store.suspendRoot(root.id) }
                    }
                }
                return added.compactMap { byPath[$0] }
            }

            self.priorityPaths = paths
            self.active = self.active.filter { self.rootIsInScope($0.value.location.path) }
            self.publish(store, changed: true)
            let toScan = roots.filter {
                self.active[$0.id] == nil && !self.isIgnored($0.path) && !self.isCovered($0.path, in: store)
            }
            if !toScan.isEmpty {
                self.withScanProgress(totalScopes: toScan.count, in: store) {
                    for root in toScan {
                        if !self.isCovered(root.path, in: store) {
                            self.connect(root, in: store, force: false)
                        }
                        self.finishScanScope(in: store)
                    }
                }
            }
        }
    }

    public func removeRoot(_ id: Int64) async throws {
        try await perform {
            let store = try self.requireStore()
            let removedPath = try store.roots().first { $0.id == id }?.path
            try store.removeRoot(id)
            if let removedPath { self.shares[removedPath] = nil }
            self.polling[id] = nil
            self.automaticDiskPaths = try store.diskRoots()
            self.active[id] = nil
            self.publish(store, changed: true)
            // Removing a broader default can make a previously covered scope independent.
            for root in try self.orderedRoots(in: store)
                where self.active[root.id] == nil && !self.isIgnored(root.path) && !self.isCovered(root.path, in: store) {
                self.connect(root, in: store, force: false)
            }
        }
    }

    public func rebuild() async throws {
        try await perform {
            let store = try self.requireStore()
            let roots = try self.orderedRoots(in: store)
            guard !roots.isEmpty else { return }
            self.withScanProgress(totalScopes: roots.count, in: store) {
                for root in roots {
                    if !self.isIgnored(root.path) {
                        self.scanProgress?.currentPath = root.path
                        if !self.isCovered(root.path, in: store) {
                            self.connect(root, in: store, force: true)
                        } else if self.priorityPaths.contains(root.path), let location = try? RootLocation(path: root.path) {
                            _ = try? self.reindexWithinExistingRoot(location, in: store)
                        }
                    }
                    self.finishScanScope(in: store)
                }
            }
        }
    }

    public func indexFolder(_ url: URL) async throws {
        try await perform {
            let store = try self.requireStore()
            let path = try canonicalPath(url.path)
            guard !self.isIgnored(path) else { throw IndexFailure("此文件夹已在忽略规则中。") }
            let location = try RootLocation(path: path)
            guard !containsPath(self.excludedDirectory, path) else {
                throw IndexFailure("应用索引所在的目录无需加入搜索范围。")
            }
            try self.withScanProgress(totalScopes: 1, in: store) {
                self.scanProgress?.currentPath = path
                if try self.reindexWithinExistingRoot(location, in: store) {
                    self.finishScanScope(in: store)
                    return
                }

                let roots = try store.roots()
                let id = try self.manualRoot(path, in: roots, store: store)
                if let root = try store.roots().first(where: { $0.id == id }) {
                    self.connect(root, in: store, force: true)
                }
                self.finishScanScope(in: store)
            }
        }
    }

    public func removeTrashedResults(_ results: [SearchResult]) async throws {
        guard !results.isEmpty else { return }
        try await perform {
            let store = try self.requireStore()
            try store.database.transaction {
                for result in results {
                    var info = stat()
                    // A restore or replacement may have appeared while Finder moved the item.
                    if lstat(result.path, &info) == 0 { continue }
                    try store.removeTree(result.id)
                }
            }
            self.publish(store, changed: true)
        }
    }

    public func ignore(_ rules: [IndexIgnoreRule]) async throws {
        guard !rules.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let shouldSchedule = ignoreRequestLock.withLock {
                let wasEmpty = ignoreRequests.isEmpty
                ignoreRequests.append(IgnoreRequest(rules: rules, continuation: continuation))
                return wasEmpty
            }
            if shouldSchedule { queue.async { self.applyPendingIgnores() } }
        }
    }

    private func applyPendingIgnores(scanning root: Int64? = nil) {
        let requests = ignoreRequestLock.withLock {
            let pending = ignoreRequests
            ignoreRequests.removeAll()
            return pending
        }
        guard !requests.isEmpty else { return }
        let before = root.flatMap { try? store?.pendingDirectoryCount(in: $0) }
        for request in requests {
            request.continuation.resume(with: Result { try applyIgnore(request.rules) })
        }
        if let root, let before, let after = try? store?.pendingDirectoryCount(in: root) {
            scanProgress?.discoveredUnits -= max(0, before - after)
        }
    }

    private func applyIgnore(_ rules: [IndexIgnoreRule]) throws {
        let store = try requireStore()
        let roots = try store.roots()
        let normalized = rules.filter { $0.path.hasPrefix("/") }.map(normalizeIgnoreRule)
        let folders = Set(normalized.filter(\.isDirectory).map(\.path))
        let edit = try folders.isEmpty ? nil : configurationURL.map {
            try IgnoredFolderConfigurationEdit(at: $0, adding: folders)
        }
        let patterns = editedPatterns(edit, adding: folders)
        let (saved, suspended) = try withConfigurationUpdate(in: store, configurationEdit: edit?.fileEdit) {
            for rule in normalized { try store.saveIgnoreRule(rule) }
            let suspended = try removeIgnoredEntries(normalized, in: roots, store: store)
            if let edit, let patterns, edit.originalPatterns == configurationPatterns {
                try store.saveIgnorePatterns(patterns)
            }
            return (try store.ignoreRules(), suspended)
        }
        if let patterns { setConfigurationPatterns(patterns) }
        applyIgnoreRules(saved)
        for id in suspended { active[id] = nil }
        publish(store, changed: true)
    }

    public func removeIgnore(_ rule: IndexIgnoreRule) async throws {
        try await perform {
            let store = try self.requireStore()
            let affected = try store.roots().filter { self.overlaps($0, with: rule) }
            let edit = try rule.isDirectory ? self.configurationURL.map {
                try IgnoredFolderConfigurationEdit(at: $0, removing: rule.path)
            } : nil
            let patterns = self.editedPatterns(edit, removing: rule.path)
            let saved = try self.withConfigurationUpdate(in: store, configurationEdit: edit?.fileEdit) {
                try store.removeIgnoreRule(rule.path)
                if let edit {
                    if let patterns, edit.originalPatterns == self.configurationPatterns {
                        try store.saveIgnorePatterns(patterns)
                    }
                    for root in affected { try store.invalidateScan(root.id) }
                }
                return try store.ignoreRules()
            }
            if let patterns { self.setConfigurationPatterns(patterns) }
            self.applyIgnoreRules(saved)
            guard !self.isIgnored(rule.path, isDirectory: rule.isDirectory) else {
                self.publish(store, changed: true)
                return
            }
            if affected.isEmpty {
                self.publish(store, changed: true)
                return
            }
            try self.withScanProgress(totalScopes: affected.count, in: store) {
                for root in affected {
                    if !self.isIgnored(root.path) && !self.isCovered(root.path, in: store) {
                        if let connection = self.active[root.id], root.path != rule.path, containsPath(root.path, rule.path) {
                            let parent = (rule.path as NSString).deletingLastPathComponent
                            try self.rescanIndexedDirectory(parent, id: root.id, connection: connection, recursive: false, in: store)
                        } else {
                            self.connect(root, in: store, force: true)
                        }
                    }
                    self.finishScanScope(in: store)
                }
            }
        }
    }

    private func setConfigurationPatterns(_ patterns: [String]) {
        configurationPatterns = patterns
        configurationExclusions = IndexExclusions(patterns: patterns)
    }

    private func editedPatterns(_ edit: IgnoredFolderConfigurationEdit?, adding additions: Set<String> = [],
                                removing removal: String? = nil) -> [String]? {
        guard let edit, let configurationPatterns else { return nil }
        if edit.originalPatterns == configurationPatterns { return edit.patterns }
        // Keep external pattern edits pending until startup can reconcile the entire index.
        return IgnoredFolderConfigurationEdit.update(configurationPatterns, adding: additions, removing: removal)
    }

    private func synchronizeConfiguredIgnoreRules(in store: IndexStore) throws -> [String]? {
        guard let configurationURL else { return nil }
        let saved = try store.ignoreRules()
        let existingFolders = Set(saved.filter(\.isDirectory).map(\.path))
        let migrated = try store.database.prepare("SELECT 1 FROM index_settings WHERE name = 'folderExclusionsInConfig'").step()
        let edit = try IgnoredFolderConfigurationEdit(at: configurationURL, adding: migrated ? [] : existingFolders)
        let paths = IndexExclusions(patterns: edit.patterns).explicitDirectoryPaths
        let added = paths.subtracting(existingFolders).map { IndexIgnoreRule(path: $0, isDirectory: true) }
        let removed = saved.filter { $0.isDirectory && !paths.contains($0.path) }

        return try withConfigurationUpdate(in: store, configurationEdit: edit.fileEdit) {
            for rule in removed { try store.removeIgnoreRule(rule.path) }
            for rule in added { try store.saveIgnoreRule(rule) }
            try store.database.run("INSERT OR IGNORE INTO index_settings VALUES ('folderExclusionsInConfig', '1')")
            return edit.patterns
        }
    }

    private func withConfigurationUpdate<T>(in store: IndexStore, configurationEdit: IndexConfigurationEdit?,
                                            work: () throws -> T) throws -> T {
        var wroteConfiguration = false
        do {
            return try store.database.transaction {
                let result = try work()
                wroteConfiguration = try configurationEdit?.write() ?? false
                return result
            }
        } catch {
            if wroteConfiguration { try? configurationEdit?.restoreOriginalIfUnchanged() }
            throw error
        }
    }

    private func removeIgnoredEntries(_ rules: [IndexIgnoreRule], in roots: [IndexedRoot], store: IndexStore) throws -> Set<Int64> {
        var suspended: Set<Int64> = []
        for rule in rules {
            for root in roots where !suspended.contains(root.id) && overlaps(root, with: rule) {
                if containsPath(rule.path, root.path) {
                    try store.clearIgnoredRoot(root.id)
                    suspended.insert(root.id)
                } else if let id = try store.entryID(at: rule.path, in: root) {
                    try store.removeTree(id)
                }
            }
        }
        return suspended
    }

    private func overlaps(_ root: IndexedRoot, with rule: IndexIgnoreRule) -> Bool {
        containsPath(root.path, rule.path) || (rule.isDirectory && containsPath(rule.path, root.path))
    }

    public func search(_ text: String, showHidden: Bool = false, searchContents: Bool = false,
                       priorityFoldersWhenEmpty: [URL]? = nil, filter: SearchFilter = SearchFilter(),
                       ordering: SearchOrdering = .recentFirst,
                       after: SearchCursor? = nil, limit: Int = 200,
                       cancellation: SearchCancellation = SearchCancellation()) throws -> SearchPage {
        try SearchReader.search(url: url, text: text, showHidden: showHidden, searchContents: searchContents,
                                priorityFoldersWhenEmpty: priorityFoldersWhenEmpty, filter: filter, ordering: ordering,
                                after: after, limit: limit, cancellation: cancellation)
    }

    public func diagnosePath(_ target: URL) throws -> PathDiagnosis {
        try PathDiagnosis.read(target, from: url, excludedDirectory: excludedDirectory)
    }

    public func indexedFolders(showHidden: Bool = false, cancellation: SearchCancellation = SearchCancellation()) throws -> [IndexedFolder] {
        try IndexedFolders.read(from: url, showHidden: showHidden, cancellation: cancellation)
    }

    public func indexInventory(showHidden: Bool = false, cancellation: SearchCancellation = SearchCancellation()) throws -> IndexInventory {
        try IndexedFolders.inventory(from: url, showHidden: showHidden, cancellation: cancellation)
    }

    @discardableResult
    public func indexContents(in folder: URL? = nil, showHidden: Bool = false,
                              cancellation: SearchCancellation = SearchCancellation(),
                              didIndexBatch: @Sendable (Int) -> Void = { _ in },
                              didUpdateFiles: @Sendable ([String]) -> Void = { _ in }) async throws -> Int {
        let directory = try folder.map { try canonicalPath($0.path) }
        let log = IndexFileLog(in: logDirectory, kind: .content, onError: onLogError)
        log.begin()
        var processed = 0
        var after: ContentSource?
        var files = RecentIndexFiles()
        var nextFileUpdate = DispatchTime.now()
        defer { didUpdateFiles(files.newestFirst) }
        while !cancellation.isCancelled {
            let sources = try ContentIndex.pending(at: url, after: after, directory: directory,
                                                   showHidden: showHidden, cancellation: cancellation)
            guard let last = sources.last else { break }
            var extracted: [ExtractedContent] = []
            for source in sources {
                if cancellation.isCancelled { break }
                files.append(source.path)
                let now = DispatchTime.now()
                if now >= nextFileUpdate {
                    didUpdateFiles(files.newestFirst)
                    nextFileUpdate = now + .milliseconds(150)
                }
                extracted.append(autoreleasepool { ContentIndex.extract(source, cancellation: cancellation) })
            }
            let batch = extracted
            if !batch.isEmpty {
                let indexedPaths = try await perform {
                    let store = try self.requireStore()
                    return try ContentIndex.save(batch, in: store.database)
                }
                log.append(indexedPaths)
                processed += batch.count
                didIndexBatch(batch.count)
            }
            after = last
        }
        return processed
    }

    public func recordOpen(_ id: SearchResult.ID, at date: Date = Date()) async throws {
        guard let milliseconds = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded(.down)) else { return }
        try await perform {
            let store = try self.requireStore()
            try store.recordAccess(id, milliseconds: milliseconds)
            self.publish(store, changed: true)
        }
    }

    private func perform<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            queue.async {
                continuation.resume(with: Result(catching: operation))
            }
        }
    }

    private func requireStore() throws -> IndexStore {
        guard let store else { throw IndexFailure("索引尚未打开。") }
        return store
    }

    private func withScanProgress(totalScopes: Int, in store: IndexStore, work: () throws -> Void) rethrows {
        scanProgress = IndexProgress(totalScopes: totalScopes)
        recentFiles = RecentIndexFiles()
        lastProgressTime = .now()
        previousScopeUnits = 0
        publish(store)
        defer {
            scanProgress = nil
            scanLog = nil
            publish(store)
        }
        try work()
    }

    private func finishScanScope(in store: IndexStore) {
        scanProgress?.completedScopes += 1
        if scanProgress?.completedUnits == previousScopeUnits { scanProgress?.completedUnits += 1 }
        previousScopeUnits = scanProgress?.completedUnits ?? 0
        publish(store)
    }

    private func reportScan(_ path: String, _ count: Int, _ discovered: Int, in store: IndexStore) {
        guard scanProgress != nil else { return }
        scanProgress?.currentPath = path
        scanProgress?.scannedItems += count
        scanProgress?.completedUnits += 1
        scanProgress?.discoveredUnits += discovered
        publishProgressIfDue(in: store)
    }

    private func publishProgressIfDue(in store: IndexStore, filePath: String? = nil) {
        let now = DispatchTime.now()
        if now.uptimeNanoseconds - lastProgressTime.uptimeNanoseconds >= 150_000_000 {
            lastProgressTime = now
            publish(store, working: filePath.map { ($0 as NSString).deletingLastPathComponent })
        }
    }

    private func reindexWithinExistingRoot(_ location: RootLocation, in store: IndexStore) throws -> Bool {
        for (id, connection) in active.sorted(by: { $0.value.location.path.utf8.count > $1.value.location.path.utf8.count }) {
            guard connection.location.device == location.device,
                  connection.location.path != location.path,
                  containsPath(connection.location.path, location.path) else { continue }
            let scanner = reconciler(id, connection: connection, store: store)
            let rootEntry = try store.rootEntry(id)
            let found = try scanner.nearestIndexedDirectory(to: location.path, startingAt: rootEntry, recursive: true)
            guard found.path == location.path else { continue }
            try rescan(found, by: scanner, rootEntry: rootEntry, connection: connection, in: store)
            return true
        }
        return false
    }

    private func rescanIndexedDirectory(_ path: String, id: Int64, connection: ActiveRoot,
                                        recursive: Bool, in store: IndexStore) throws {
        let scanner = reconciler(id, connection: connection, store: store)
        let rootEntry = try store.rootEntry(id)
        let directory = try scanner.nearestIndexedDirectory(to: path, startingAt: rootEntry, recursive: recursive)
        try rescan(directory, by: scanner, rootEntry: rootEntry, connection: connection, in: store)
    }

    private func rescan(_ directory: IndexedDirectory, by scanner: DirectoryReconciler, rootEntry: Int64,
                        connection: ActiveRoot, in store: IndexStore) throws {
        scanProgress?.currentPath = directory.path
        publish(store)
        try store.database.transaction {
            try store.beginScan(scanner.root, at: directory, searchable: true)
        }
        do {
            try scanSavedDirectories(by: scanner, rootEntry: rootEntry, connection: connection, publishPartial: true, in: store)
        } catch {
            active[scanner.root] = nil
            throw error
        }
    }

    private func applyIgnoreRules(_ rules: [IndexIgnoreRule]) {
        ignoreRules = rules
        // With a configuration file, these directory rows back the restore menu.
        // Match their ordered patterns in the configuration, including negations.
        let databaseRules = configurationURL == nil ? rules : rules.filter { !$0.isDirectory }
        ignoredPaths = Set(databaseRules.map(\.path))
        ignoredDirectories = Set(databaseRules.filter(\.isDirectory).map(\.path))
    }

    private func isIgnored(_ path: String, isDirectory: Bool = true) -> Bool {
        let remote = path.hasPrefix("/Volumes/") && shares.keys.contains { containsPath($0, path) }
        if ignoredPaths.contains(path) || configurationExclusions.exclusionRule(for: path, isDirectory: isDirectory,
                                                                            mountedShare: remote) != nil { return true }
        if ignoredDirectories.isEmpty { return false }
        var parent = path
        while parent != "/" && !parent.isEmpty {
            parent = (parent as NSString).deletingLastPathComponent
            if ignoredDirectories.contains(parent) { return true }
        }
        return false
    }

    private func normalizeIgnoreRule(_ rule: IndexIgnoreRule) -> IndexIgnoreRule {
        let path = URL(fileURLWithPath: rule.path).standardizedFileURL.path
        if rule.isDirectory {
            return IndexIgnoreRule(path: IndexConfiguration.normalizedDirectoryPath(path), isDirectory: true)
        }
        let filename = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent
        return IndexIgnoreRule(path: joinPath((try? canonicalPath(parent)) ?? parent, filename), isDirectory: false)
    }

    private func registerDefaults(_ urls: [URL], in store: IndexStore, disk: Bool = false) throws {
        for path in try unregisteredPaths(urls, in: store) {
            _ = try store.createRoot(path, disk: disk)
        }
    }

    private func unregisteredPaths(_ urls: [URL], in store: IndexStore, includeRemoved: Bool = false) throws -> [String] {
        let omitted = includeRemoved ? [] : try store.omittedDefaultRoots()
        var registered = Set(try store.roots().map(\.path))
        var newPaths: [String] = []
        for url in urls {
            let proposed = url.standardizedFileURL.path
            guard !omitted.contains(proposed) else { continue }
            let path: String
            do {
                path = try canonicalPath(proposed)
            } catch let error as ScanFailure where error.code == ENOENT || error.code == ENOTDIR {
                continue
            } catch {
                // Keep a configured directory visible when macOS denies access.
                path = proposed
            }
            guard !omitted.contains(path),
                  !containsPath(excludedDirectory, path), registered.insert(path).inserted else { continue }
            newPaths.append(path)
        }
        return newPaths
    }

    private func registerDiskRoots(_ urls: [URL], in store: IndexStore) throws {
        let included = urls.filter { !configurationExclusions.excludes($0.path) }
        let paths = Set(included.map { (try? canonicalPath($0.path)) ?? $0.path })
        let former = try store.diskRoots()
        for root in try store.roots()
            where former.contains(root.path) && !paths.contains(root.path) && !priorityPaths.contains(root.path) {
            try store.removeRoot(root.id, rememberRemoval: false)
        }
        try registerDefaults(included, in: store, disk: true)
    }

    private func rootIsInScope(_ path: String) -> Bool {
        includeAutomaticDiskRoots || !automaticDiskPaths.contains(path) || priorityPaths.contains(path)
    }

    private func manualRoot(_ path: String, in roots: [IndexedRoot], store: IndexStore) throws -> Int64 {
        guard let existing = roots.first(where: { $0.path == path }) else { return try store.createRoot(path) }
        if !rootIsInScope(path) {
            try store.database.run("DELETE FROM disk_roots WHERE path = ?", [.text(path)])
            automaticDiskPaths.remove(path)
        }
        return existing.id
    }

    private func orderedRoots(in store: IndexStore) throws -> [IndexedRoot] {
        try store.roots().filter { rootIsInScope($0.path) }.sorted { left, right in
            let first = priorityPaths.firstIndex(of: left.path) ?? priorityPaths.count
            let second = priorityPaths.firstIndex(of: right.path) ?? priorityPaths.count
            return first == second ? left.path < right.path : first < second
        }
    }

    private func isCovered(_ path: String, in store: IndexStore) -> Bool {
        active.contains { id, connection in
            guard path != connection.location.path, containsPath(connection.location.path, path),
                  let entry = try? store.rootEntry(id) else { return false }
            let scanner = reconciler(id, connection: connection, store: store)
            return (try? scanner.nearestIndexedDirectory(to: path, startingAt: entry, recursive: false).path) == path
        }
    }

    private func suspendCoveredRoots(by scanner: DirectoryReconciler, entry: Int64, in store: IndexStore) throws -> [Int64] {
        var suspended: [Int64] = []
        for root in try store.roots() where root.id != scanner.root && (root.available || root.warning != nil) {
            guard containsPath(scanner.location.path, root.path),
                  try scanner.nearestIndexedDirectory(to: root.path, startingAt: entry, recursive: false).path == root.path
            else { continue }
            try store.suspendRoot(root.id)
            suspended.append(root.id)
        }
        return suspended
    }

    static func acquireWriterLock(for database: URL) throws -> Int32 {
        let path = database.path + ".lock"
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ScanFailure(path: path, code: errno) }
        if flock(fd, LOCK_EX | LOCK_NB) < 0 {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { throw IndexFailure("另一个 everything_mac 实例正在维护这个索引。") }
            throw ScanFailure(path: path, code: code)
        }
        return fd
    }

    @discardableResult
    private func connect(_ root: IndexedRoot, in store: IndexStore, force: Bool, cachedOnly: Bool = false) -> Bool {
        guard rootIsInScope(root.path), !isIgnored(root.path) else { return false }
        do {
            if let identity = shares[root.path] {
                if !cachedOnly { poll(root, identity: identity) }
                return false
            }
            let saved = try store.savedScan(root.id)
            if cachedOnly && saved?.completedAt == nil && (saved != nil || root.event == nil) { return false }
            let location = try RootLocation(path: root.path)
            let events = try VolumeEvents(location: location)
            let sameRoot = location.inode == root.inode && events.identity == root.volume
            let latestID = max(events.lastID, FSEventsGetCurrentEventId())
            let checkpoint = root.event.flatMap { $0 > 0 && $0 <= latestID ? $0 : nil }
            let hasSnapshot = sameRoot && (saved != nil || (events.identity != nil && checkpoint != nil))
            let reuse = !force && hasSnapshot
            let unfinished = saved != nil && saved?.completedAt == nil
            if cachedOnly && (!reuse || unfinished) { return false }

            active[root.id] = nil
            let baseline = events.identity != nil && events.lastID > 0 ? events.lastID : nil
            let since = reuse ? checkpoint : nil
            let token = UUID()
            let rootID = root.id
            let watch = try? FileEventStream(
                device: location.device, path: events.relativeRoot, since: since, queue: eventQueue
            ) { [weak self] batch in
                guard let self else { return }
                self.queue.async { self.receive(batch, for: rootID, token: token) }
            }
            var connection = ActiveRoot(
                location: location, events: events, watch: watch, token: token,
                lastID: reuse ? checkpoint : baseline, lastScan: reuse ? saved?.completedAt ?? Date() : Date(),
                requiresReconciliation: reuse && since == nil && watch != nil
            )
            let rootEntry = try store.rootEntry(root.id)
            let scanner = reconciler(root.id, connection: connection, store: store)
            if reuse && !unfinished {
                let suspended = try store.database.transaction {
                    if saved == nil { try store.completeScan(root.id, at: connection.lastScan) }
                    try saveRoot(root.id, connection: connection, store: store)
                    return try suspendCoveredRoots(by: scanner, entry: rootEntry, in: store)
                }
                for descendant in suspended { active[descendant] = nil }
                publish(store, changed: true)
            } else {
                let overlapping = try store.roots().contains {
                    $0.id != root.id && $0.available && containsPath(root.path, $0.path)
                }
                let trusted = hasSnapshot && (saved?.searchable ?? true)
                var searchable = trusted
                if reuse && unfinished {
                    let remaining = try store.pendingDirectoryCount(in: root.id)
                    scanProgress?.discoveredUnits += max(0, remaining - 1)
                    try saveRoot(root.id, connection: connection, available: searchable && !overlapping, store: store)
                } else {
                    let start = IndexedDirectory(id: rootEntry, path: root.path, recursive: true, hidden: false)
                    searchable = try store.database.transaction {
                        if !sameRoot && root.inode != nil { try store.clearIgnoredRoot(root.id) }
                        let showPartial = try trusted || !store.hasChildren(rootEntry)
                        try store.beginScan(root.id, at: start, searchable: showPartial)
                        try saveRoot(root.id, connection: connection, available: showPartial && !overlapping, store: store)
                        return showPartial
                    }
                }
                scanProgress?.currentPath = root.path
                publish(store, working: root.path, changed: searchable && !overlapping)
                try scanSavedDirectories(by: scanner, rootEntry: rootEntry, connection: connection,
                                         publishPartial: searchable && !overlapping, in: store)
                connection.lastScan = Date()
            }
            guard !isIgnored(root.path) else { return false }
            active[root.id] = connection
            publish(store)
            return true
        } catch {
            if !cachedOnly { fail(root, in: store, error: error) }
            return false
        }
    }

    private func scanSavedDirectories(by initialScanner: DirectoryReconciler, rootEntry: Int64, connection: ActiveRoot,
                                      publishPartial: Bool, in store: IndexStore) throws {
        try store.database.execute("PRAGMA synchronous = FULL")
        defer { try? store.database.execute("PRAGMA synchronous = NORMAL") }

        let log = scanLog ?? IndexFileLog(in: logDirectory, kind: .files, onError: onLogError)
        if scanProgress != nil { scanLog = log }
        log.begin()
        var nextResultRefresh = DispatchTime.now()
        while true {
            // Apply interactive exclusions between committed scan batches on the writer queue.
            applyPendingIgnores(scanning: initialScanner.root)
            guard !isIgnored(connection.location.path) else { return }
            var indexedPaths: [String] = []
            let scanner = reconciler(initialScanner.root, connection: connection, store: store,
                                     recordFile: { indexedPaths.append($0) })
            let batch = try store.database.transaction {
                let deadline = DispatchTime.now() + .seconds(2)
                var next = try store.nextPendingDirectory(in: scanner.root)
                for _ in 0..<128 {
                    guard let directory = next else { break }
                    scanProgress?.currentPath = directory.path
                    let result = try scanner.reconcileDirectory(directory)
                    try store.enqueueDirectories(result.children, in: scanner.root)
                    try store.consumeDirectory(directory.id)
                    reportScan(directory.path, result.items, result.children.count, in: store)
                    next = try store.nextPendingDirectory(in: scanner.root)
                    if DispatchTime.now() >= deadline { break }
                }
                guard next == nil else {
                    return (finished: false, suspended: [Int64]())
                }
                try store.completeScan(scanner.root, at: Date())
                try saveRoot(scanner.root, connection: connection, store: store)
                let suspended = try suspendCoveredRoots(by: scanner, entry: rootEntry, in: store)
                return (finished: true, suspended: suspended)
            }
            log.append(indexedPaths)
            for descendant in batch.suspended { active[descendant] = nil }
            let now = DispatchTime.now()
            if batch.finished || (publishPartial && now >= nextResultRefresh) {
                publish(store, changed: true)
                nextResultRefresh = now + .milliseconds(500)
            }
            if batch.finished { return }
        }
    }

    private func receive(_ batch: [FileEvent], for id: Int64, token: UUID) {
        guard let connection = active[id], connection.token == token, let store else { return }

        let invalidHistory = kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged
        if batch.contains(where: { $0.has(invalidHistory) }) {
            pendingChanges[id] = nil
            reconnect(id, in: store)
            return
        }

        var changes = pendingChanges.removeValue(forKey: id) ?? PendingChanges(token: token)
        if changes.token != token { changes = PendingChanges(token: token) }
        changes.directories.merge(directories(in: batch, connection: connection)) { $0 || $1 }
        let event = batch.lazy
            .filter { !$0.has(kFSEventStreamEventFlagHistoryDone) && $0.id < UInt64.max }
            .map(\.id).max() ?? 0
        changes.lastEvent = max(changes.lastEvent, event)
        pendingChanges[id] = changes
        flush(id, interval: 0, store: store)
    }

    private func applyPendingChanges(interval: UInt32) {
        guard let store else { return }
        for id in Array(pendingChanges.keys) { flush(id, interval: interval, store: store) }
    }

    private func flush(_ id: Int64, interval: UInt32, store: IndexStore) {
        guard var pending = pendingChanges[id], active[id]?.token == pending.token else {
            pendingChanges[id] = nil
            return
        }
        var batch = PendingChanges(token: pending.token)
        for (path, recursive) in pending.directories {
            let rule = folderRules.first { containsPath($0.path, path) }
            let seconds = defaultInterval == 0 ? 0 : (rule?.seconds ?? defaultInterval)
            if seconds == interval {
                batch.directories[path] = recursive
                pending.directories[path] = nil
            }
        }
        guard !batch.directories.isEmpty || (pending.directories.isEmpty && interval == defaultInterval) else { return }
        // Never advance the durable event cursor past changes still waiting for a slower timer.
        if pending.directories.isEmpty {
            batch.lastEvent = pending.lastEvent
            pendingChanges[id] = nil
        } else {
            pendingChanges[id] = pending
        }
        apply(batch, to: id, in: store)
    }

    private func apply(_ changes: PendingChanges, to id: Int64, in store: IndexStore) {
        guard var connection = active[id], connection.token == changes.token else { return }

        do {
            let scope = try RootLocation(path: connection.location.path)
            guard scope.device == connection.location.device, scope.inode == connection.location.inode else {
                reconnect(id, in: store)
                return
            }
            let work = changes.directories
            if changes.lastEvent > (connection.lastID ?? 0) {
                connection.lastID = changes.lastEvent
            }
            var indexedPaths: [String] = []
            var scanner = reconciler(id, connection: connection, store: store)
            scanner.didWriteFile = { indexedPaths.append($0) }
            let (entriesChanged, suspended) = try store.database.transaction {
                let entry = try store.rootEntry(id)
                let before = store.database.totalChangedRows
                for path in work.keys.sorted() {
                    let directory = try scanner.nearestIndexedDirectory(
                        to: path, startingAt: entry, recursive: work[path] == true
                    )
                    try scanner.reconcile(directory)
                }
                let entriesChanged = store.database.totalChangedRows != before
                try saveRoot(id, connection: connection, store: store)
                let suspended = work.isEmpty ? [] : try suspendCoveredRoots(by: scanner, entry: entry, in: store)
                return (entriesChanged, suspended)
            }
            if !indexedPaths.isEmpty {
                IndexFileLog(in: logDirectory, kind: .incremental, onError: onLogError).append(indexedPaths)
                for path in indexedPaths { recentFiles.append(path) }
            }
            for descendant in suspended { active[descendant] = nil }
            active[id] = connection
            if entriesChanged || !suspended.isEmpty { publish(store, changed: true) }
        } catch {
            if let root = try? store.roots().first(where: { $0.id == id }) {
                fail(root, in: store, error: error)
            }
        }
    }

    private func directories(in batch: [FileEvent], connection: ActiveRoot) -> [String: Bool] {
        let root = connection.location.path
        let changes = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemRenamed
        let access = kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemChangeOwner
        let visibility = kFSEventStreamEventFlagItemFinderInfoMod | kFSEventStreamEventFlagItemXattrMod
        let mounts = kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
        var work: [String: Bool] = [:]

        for event in batch {
            let isDirectory = event.has(kFSEventStreamEventFlagItemIsDir)
            guard !event.has(kFSEventStreamEventFlagHistoryDone),
                  let path = connection.events.resolve(event.path, root: root),
                  !containsPath(excludedDirectory, path) else { continue }

            let parent = path == root ? root : (path as NSString).deletingLastPathComponent
            if isIgnored(path, isDirectory: isDirectory) {
                // A directory may have replaced a visible file of the same name.
                if event.has(changes), parent != path, !isIgnored(parent) { work[parent] = work[parent] ?? false }
                continue
            }
            if event.has(kFSEventStreamEventFlagMustScanSubDirs) || event.has(mounts) {
                let directory = event.has(kFSEventStreamEventFlagItemIsFile) ? parent : path
                work[directory] = true
            } else if !isDirectory && (path as NSString).lastPathComponent == ".DS_Store" {
                continue
            } else if event.has(changes) {
                work[parent] = work[parent] ?? false
                if parent != root {
                    let grandparent = (parent as NSString).deletingLastPathComponent
                    work[grandparent] = work[grandparent] ?? false
                }
            } else if event.has(access | visibility | kFSEventStreamEventFlagItemModified) {
                work[parent] = work[parent] ?? false
                if isDirectory && event.has(access) { work[path] = true }
            } else if !event.has(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsSymlink)
                        && !isDirectory {
                work[path] = work[path] ?? false
            }
        }
        return work
    }

    private func reconciler(_ id: Int64, connection: ActiveRoot, store: IndexStore,
                            recordFile: ((String) -> Void)? = nil) -> DirectoryReconciler {
        DirectoryReconciler(store: store, root: id, location: connection.location,
                            excluded: self.excludedDirectory, ignored: self.ignoredPaths, configuration: self.configurationExclusions,
                            homeLibraryPath: homeLibraryPath,
                            willIndexFile: { path in
                                guard let recordFile else { return }
                                recordFile(path)
                                self.recentFiles.append(path)
                                self.publishProgressIfDue(in: store, filePath: path)
                            })
    }

    private func saveRoot(_ id: Int64, connection: ActiveRoot, available: Bool = true, store: IndexStore) throws {
        let blocked = try store.hasBlockedEntries(in: id)
        var warnings: [String] = []
        if blocked { warnings.append("部分子目录暂时无法访问。") }
        if connection.watch == nil { warnings.append("实时监听暂不可用，将定期重新扫描。") }
        try store.updateRoot(
            id, volume: connection.events.identity, inode: connection.location.inode,
            event: connection.requiresReconciliation ? nil : connection.lastID,
            available: available, warning: warnings.isEmpty ? nil : warnings.joined(separator: " ")
        )
    }

    private func reconnect(_ id: Int64, in store: IndexStore) {
        if let root = try? store.roots().first(where: { $0.id == id }) {
            connect(root, in: store, force: true)
        }
    }

    private func fail(_ root: IndexedRoot, in store: IndexStore, error: Error) {
        active[root.id] = nil
        let saved = (try? store.roots().first(where: { $0.id == root.id })) ?? root
        try? store.updateRoot(
            root.id, volume: saved.volume, inode: saved.inode, event: saved.event,
            available: false, warning: error.localizedDescription
        )
        if saved.available || saved.warning != error.localizedDescription {
            publish(store, changed: true)
        } else {
            publish(store)
        }
    }

    private func maintain() {
        guard let store else { return }
        removeExpiredIndexLogs()
        guard let roots = try? orderedRoots(in: store) else { return }
        for root in roots where shares[root.path] == nil && !isIgnored(root.path) && !isCovered(root.path, in: store) {
            guard let connection = active[root.id] else {
                connect(root, in: store, force: false)
                continue
            }
            let age = Date().timeIntervalSince(connection.lastScan)
            let diskScope = automaticDiskPaths.contains(root.path)
            let retryInterval: TimeInterval = diskScope ? (connection.watch == nil ? 15 * 60 : 6 * 60 * 60) : 60
            if connection.requiresReconciliation || (root.warning != nil && age > retryInterval) {
                connect(root, in: store, force: true)
            } else if (try? RootLocation(path: root.path))?.inode != connection.location.inode {
                connect(root, in: store, force: true)
            }
        }
    }

    private func removeExpiredIndexLogs() {
        do {
            try IndexFileLog.removeExpired(in: logDirectory)
        } catch {
            onLogError("无法清理索引日志：\(error.localizedDescription)")
        }
    }

    private func publish(_ store: IndexStore, working: String? = nil, changed: Bool = false) {
        guard let roots = try? store.roots() else { return }
        if changed { revision &+= 1 }
        onUpdate(IndexUpdate(
            roots: roots.filter { rootIsInScope($0.path) }.map {
                let ignored = isIgnored($0.path)
                return RootStatus(id: $0.id, path: $0.path, available: !ignored && ($0.available || isCovered($0.path, in: store)),
                                  warning: ignored ? "此目录已被忽略。" : $0.warning)
            },
            workingPath: scanProgress?.currentPath ?? working, revision: revision, progress: scanProgress,
            ignoreRules: ignoreRules, recentFilePaths: recentFiles.newestFirst
        ))
    }
}

extension FileIndex {
    /// Explicit opt-in only. Persist a digest of the share source so a different volume cannot replace it.
    public func addNetworkRoot(_ url: URL) async throws {
        let path = try canonicalPath(url.path)
        let location = try RootLocation(path: path, network: true)
        guard let identity = location.shareIdentity else { throw IndexFailure("无法识别共享卷。") }
        try await perform {
            let store = try self.requireStore()
            guard self.configurationExclusions.exclusionRule(for: path, isDirectory: true, mountedShare: true) == nil,
                  !self.ignoredPaths.contains(path) else { throw IndexFailure("此目录被忽略规则排除。") }
            guard !self.shares.keys.contains(where: { containsPath($0, path) || containsPath(path, $0) }) else {
                throw IndexFailure("此网络目录与已添加的共享范围重叠。")
            }
            let id = try store.database.transaction {
                let id = try store.insertRoot(path)
                try store.updateRoot(id, volume: identity, inode: location.inode, event: nil,
                                     available: false, warning: "正在读取网络目录…")
                return id
            }
            self.shares[path] = identity
            self.publish(store)
            if let root = try store.roots().first(where: { $0.id == id }) { self.poll(root, identity: identity) }
        }
    }

    private func refreshShares() {
        guard !shares.isEmpty, let store, let roots = try? store.roots() else { return }
        for root in roots where !isIgnored(root.path) {
            if let identity = shares[root.path] { poll(root, identity: identity) }
        }
    }

    private func poll(_ root: IndexedRoot, identity: String) {
        guard polling[root.id] == nil else { return }
        let token = UUID()
        polling[root.id] = token
        let config = configurationExclusions
        let ignored = ignoredPaths
        // Network reads can stall. Never hold a SQLite transaction or block the local event queue during I/O.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let reader = self?.readShare else { return }
            let snapshot = Result { try reader(root.path, identity, config, ignored) }
            self?.queue.async { [weak self] in
                guard let self, polling[root.id] == token, let store else { return }
                polling[root.id] = nil
                guard shares[root.path] == identity, !isIgnored(root.path) else { return }
                do {
                    let result = try snapshot.get()
                    try store.database.transaction {
                        let scanner = DirectoryReconciler(store: store, root: root.id, location: result.location,
                            excluded: self.excludedDirectory, ignored: self.ignoredPaths, configuration: self.configurationExclusions,
                            snapshot: result.rows)
                        try scanner.reconcile(IndexedDirectory(id: store.rootEntry(root.id), path: root.path,
                                                               recursive: true, hidden: false))
                        let partial = try store.hasBlockedEntries(in: root.id)
                        try store.updateRoot(root.id, volume: identity, inode: result.location.inode, event: nil,
                            available: true, warning: partial ? "网络共享部分目录不可访问" : nil)
                    }
                    publish(store, changed: true)
                } catch {
                    fail(root, in: store, error: IndexFailure("共享暂不可用，将定期重试。\(error.localizedDescription)"))
                }
            }
        }
    }
}
