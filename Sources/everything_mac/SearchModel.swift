import AppKit
import Darwin
import FileSearchCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SearchModel: ObservableObject {
    enum Scope: String, CaseIterable {
        case automatic = "自动"
        case all = "全部索引"
        case priority = "优先目录"
    }

    enum FileType: String, CaseIterable {
        case all = "全部类型"
        case pdf = "PDF"
        case images = "图片"
        case documents = "文档"

        var extensions: [String] {
            switch self {
            case .all: []
            case .pdf: ["pdf"]
            case .images: ["png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "svg", "tiff", "tif", "bmp", "avif", "dng", "ico"]
            case .documents: ["pdf", "doc", "docx", "wps", "rtf", "txt", "md", "pages", "odt", "xlsx", "xls", "et",
                              "csv", "numbers", "ods", "ppt", "pptx", "dps", "key", "odp"]
            }
        }
    }

    let appName = "everything_mac"

    @Published var query = "" {
        didSet {
            if oldValue != query { refresh(newQuery: true) }
        }
    }
    @Published var searchScope: Scope = .automatic {
        didSet { if oldValue != searchScope { refresh(newQuery: true) } }
    }
    @Published var fileType: FileType = .all {
        didSet { if oldValue != fileType { refresh(newQuery: true) } }
    }
    @Published var selection: Set<SearchResult.ID> = []
    @Published var previewURL: URL?
    @Published private(set) var previewURLs: [URL] = []
    @Published var showingFolders = false
    @Published var showingPathDiagnosis = false
    @Published var showingIgnoreRules = false
    @Published var showingPriorityFolders = false
    @Published var selectedPriorityFolder: Int?
    @Published private(set) var draftPriorityFolders: [String] = []
    @Published private(set) var savingPriorityFolders = false
    @Published private(set) var priorityEditorError: String?
    @Published var showingDiskAccess = false
    @Published private(set) var diskAccessCheckFailed = false
    @Published private(set) var commonFoldersOnly = false
    @Published var showHidden = false {
        didSet {
            if oldValue != showHidden {
                refresh(newQuery: true)
            }
        }
    }
    @Published var searchContents = false {
        didSet {
            if oldValue != searchContents {
                refresh(newQuery: true)
            }
        }
    }
    @Published var sortOrder = [KeyPathComparator(\SearchResult.lastAccessDate, order: .reverse)] {
        didSet {
            if oldValue.first != sortOrder.first { refresh() }
        }
    }
    @Published private(set) var roots: [RootStatus] = []
    @Published private(set) var ignoreRules: [IndexIgnoreRule] = []
    @Published private(set) var results: [SearchResult] = []
    @Published private(set) var workingPath: String?
    @Published private(set) var searching = false
    @Published private(set) var hasMore = false
    @Published private(set) var indexingContents = false
    @Published private(set) var processedContents = 0
    @Published private(set) var contentIndexSummary: String?
    @Published private(set) var indexProgress: IndexProgress?
    @Published private(set) var progressFilePaths: [String] = []
    @Published private(set) var lastIndexProgress: IndexProgress?
    @Published private(set) var indexRevision: UInt64 = 0
    @Published private(set) var indexingManually = false
    @Published private(set) var trashInProgress = false
    @Published private(set) var pendingIgnoreRules: Set<IndexIgnoreRule> = []
    @Published var errorMessage: String?
    @Published var queryError: String?
    var thumbnailAnchor: SearchResult.ID?
    @Published var thumbnails = false
    @Published var previewPane = false
    @Published var editingBookmark: SearchBookmark?
    @Published var showingDuplicates = false
    @Published var duplicates: DuplicateReport?
    @Published var job: String?
    @Published var exportPath: URL?
    private var jobToken: SearchCancellation?
    private static let libraryKey = "SearchLibrary.v1"
    @Published var library = UserDefaults.standard.data(forKey: SearchModel.libraryKey)
        .flatMap { try? JSONDecoder().decode(SearchLibrary.self, from: $0) } ?? SearchLibrary() {
        didSet {
            do { UserDefaults.standard.set(try JSONEncoder().encode(library), forKey: Self.libraryKey) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private var ready = false
    private var starting = false
    private var priorityFolders: [URL] = []
    private var originalPriorityFolders: [String] = []
    private var pageCursor: SearchCursor?
    private var searchTask: Task<Void, Never>?
    private var cancellation: SearchCancellation?
    private var indexRefreshTask: Task<Void, Never>?
    private var needsIndexRefresh = false
    private var contentToken: SearchCancellation?
    private var lastMetadataFilePaths: [String] = []
    private var hasReportedIndexLogError = false
    private var checkedDiskAccessAtLaunch = false
    private var awaitingDiskAccessSettings = false
    private let diskAccessIsAvailable: () -> Bool
    private let indexDirectoryOverride = UserDefaults.standard.string(forKey: "EverythingMacIndexDirectory")
        ?? UserDefaults.standard.string(forKey: "FileLensIndexDirectory")
    private let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    private var indexDirectory: URL {
        indexDirectoryOverride.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? applicationSupport.appendingPathComponent(IndexDataDirectory.directoryName, isDirectory: true)
    }
    private var configurationURL: URL { indexDirectory.appendingPathComponent("index-config.json") }
    private func prepareConfigurationURL() throws -> URL {
        let directory = if indexDirectoryOverride == nil {
            try IndexDataDirectory.prepare(in: applicationSupport)
        } else {
            indexDirectory
        }
        return directory.appendingPathComponent("index-config.json")
    }
    private lazy var index: FileIndex = {
        FileIndex(database: indexDirectory.appendingPathComponent(IndexDataDirectory.databaseName),
                  configuration: configurationURL, onLogError: { [weak self] message in
                      Task { @MainActor in
                          guard let self, !self.hasReportedIndexLogError else { return }
                          self.hasReportedIndexLogError = true
                          self.errorMessage = message
                      }
                  }) { [weak self] update in
            Task { @MainActor in self?.apply(update) }
        }
    }()

    init(diskAccessIsAvailable: (() -> Bool)? = nil) {
        self.diskAccessIsAvailable = diskAccessIsAvailable ?? Self.canReadProtectedDirectories
    }

    func prepareLaunch() async {
        guard !checkedDiskAccessAtLaunch else { return }
        checkedDiskAccessAtLaunch = true
        if diskAccessIsAvailable() {
            await start()
        } else {
            showingDiskAccess = true
        }
    }

    private static func canReadProtectedDirectories() -> Bool {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        var found = false
        // Check directory access without listing or reading protected files.
        for name in ["Mail", "Messages", "Safari"] {
            let path = library.appendingPathComponent(name, isDirectory: true).path
            let descriptor = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            if descriptor >= 0 {
                Darwin.close(descriptor)
                found = true
            } else if errno != ENOENT && errno != ENOTDIR {
                return false
            }
        }
        return found
    }

    func openDiskAccessSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
        let opened = NSWorkspace.shared.open(url)
        awaitingDiskAccessSettings = showingDiskAccess && opened
    }

    func recheckDiskAccessAfterActivation() async {
        guard awaitingDiskAccessSettings else { return }
        await recheckDiskAccess()
    }

    func recheckDiskAccess() async {
        guard showingDiskAccess else { return }
        awaitingDiskAccessSettings = false
        guard diskAccessIsAvailable() else {
            diskAccessCheckFailed = true
            return
        }
        await beginIndexing()
    }

    func beginIndexing(commonFoldersOnly: Bool = false) async {
        self.commonFoldersOnly = commonFoldersOnly
        awaitingDiskAccessSettings = false
        showingDiskAccess = false
        await start()
    }

    func start() async {
        guard !ready, !starting else { return }
        starting = true
        defer { starting = false }
        do {
            let config = try IndexConfiguration.load(at: prepareConfigurationURL())
            priorityFolders = config.priorityURLs()
            let diskRoots = commonFoldersOnly ? [] : try config.bootDiskRoots()
            try await index.start(defaultRoots: priorityFolders, diskRoots: diskRoots,
                                  ignorePatterns: config.ignorePatterns,
                                  maintenanceIntervalSeconds: config.maintenanceIntervalSeconds,
                                  incrementalScanIntervalSeconds: config.incrementalScanIntervalSeconds,
                                  folderIntervals: config.folderIntervals,
                                  networkScanIntervalSeconds: config.networkScanIntervalSeconds,
                                  includeAutomaticDiskRoots: !commonFoldersOnly)
            ready = true
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func editConfiguration() {
        do {
            let configurationURL = try prepareConfigurationURL()
            if !FileManager.default.fileExists(atPath: configurationURL.path) {
                _ = try IndexConfiguration.load(at: configurationURL)
            }
            if let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
                NSWorkspace.shared.open([configurationURL], withApplicationAt: editor,
                                        configuration: NSWorkspace.OpenConfiguration())
            } else {
                NSWorkspace.shared.open(configurationURL)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openIndexLogs() {
        do {
            _ = try prepareConfigurationURL()
            let directory = index.logDirectory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            NSWorkspace.shared.open(directory)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func editPriorityFolders() {
        do {
            originalPriorityFolders = try IndexConfiguration.load(at: prepareConfigurationURL()).priorityFolders
            draftPriorityFolders = originalPriorityFolders
            selectedPriorityFolder = nil
            priorityEditorError = nil
            showingPriorityFolders = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func choosePriorityFolder() {
        presentFolderPicker(title: "选择优先文件夹", prompt: "添加文件夹") { url in
            guard self.showingPriorityFolders, !self.savingPriorityFolders else { return }
            let path = IndexConfiguration.normalizedDirectoryPath(url.path)
            if let existing = self.draftPriorityFolders.firstIndex(where: { IndexConfiguration.normalizedDirectoryPath($0) == path }) {
                self.selectedPriorityFolder = existing
                return
            }
            self.draftPriorityFolders.append(path)
            self.selectedPriorityFolder = self.draftPriorityFolders.count - 1
        }
    }

    func movePriorityFolder(by offset: Int) {
        guard let current = selectedPriorityFolder, draftPriorityFolders.indices.contains(current),
              draftPriorityFolders.indices.contains(current + offset) else { return }
        draftPriorityFolders.swapAt(current, current + offset)
        selectedPriorityFolder = current + offset
    }

    func removePriorityFolder() {
        guard let current = selectedPriorityFolder, draftPriorityFolders.indices.contains(current) else { return }
        draftPriorityFolders.remove(at: current)
        selectedPriorityFolder = draftPriorityFolders.isEmpty ? nil : min(current, draftPriorityFolders.count - 1)
    }

    var hasPriorityChanges: Bool { draftPriorityFolders != originalPriorityFolders }

    func savePriorityFolders() {
        guard hasPriorityChanges, !savingPriorityFolders else { return }
        let folders = draftPriorityFolders
        let original = originalPriorityFolders
        savingPriorityFolders = true
        priorityEditorError = nil
        Task {
            defer { savingPriorityFolders = false }
            do {
                await start()
                try await index.setPriorityFolders(folders, replacing: original)
                priorityFolders = folders.map(IndexConfiguration.directoryURL)
                showingPriorityFolders = false
                refresh()
            } catch {
                priorityEditorError = error.localizedDescription
            }
        }
    }

    private func apply(_ update: IndexUpdate) {
        guard update.revision >= indexRevision else { return }
        ready = true
        if roots != update.roots { roots = update.roots }
        if ignoreRules != update.ignoreRules { ignoreRules = update.ignoreRules }
        if workingPath != update.workingPath { workingPath = update.workingPath }
        if indexProgress != update.progress { indexProgress = update.progress }
        if lastMetadataFilePaths != update.recentFilePaths {
            lastMetadataFilePaths = update.recentFilePaths
            progressFilePaths = update.recentFilePaths
        }
        if let progress = update.progress, progress.completedScopes == progress.totalScopes,
           progress.scannedItems > 0, lastIndexProgress != progress {
            lastIndexProgress = progress
        }
        if indexRevision != update.revision {
            indexRevision = update.revision
            scheduleIndexRefresh()
        }
    }

    var isIndexingFiles: Bool { indexProgress != nil || workingPath != nil }

    func loadIndexInventory() async throws -> IndexInventory? {
        guard ready else { return nil }
        let index = index
        let includeHidden = showHidden
        let token = SearchCancellation()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                try index.indexInventory(showHidden: includeHidden, cancellation: token)
            }.value
        } onCancel: {
            token.cancel()
        }
    }

    var canStartContentIndex: Bool {
        !showingDiskAccess && !starting && !indexingContents && !indexingManually
            && indexProgress == nil && roots.contains(where: \.available)
    }

    func chooseContentFolder() {
        guard canStartContentIndex else { return }
        presentFolderPicker(title: "选择要建立正文索引的文件夹", prompt: "建立正文索引") { url in
            self.buildContentIndex(in: url)
        }
    }

    func cancelContentIndex() { contentToken?.cancel() }

    func buildContentIndex(in folder: URL? = nil) {
        guard canStartContentIndex else { return }
        let token = SearchCancellation()
        contentToken = token
        indexingContents = true
        processedContents = 0
        progressFilePaths = []
        contentIndexSummary = nil
        let index = index
        let includeHidden = showHidden
        let didIndexBatch: @Sendable (Int) -> Void = { [weak self] count in
            Task { @MainActor in
                guard let self, self.contentToken === token else { return }
                self.processedContents += count
                if self.searchContents && !self.query.isEmpty { self.scheduleIndexRefresh() }
            }
        }
        let didUpdateFiles: @Sendable ([String]) -> Void = { [weak self] paths in
            Task { @MainActor in
                guard let self, self.contentToken === token, self.progressFilePaths != paths else { return }
                self.progressFilePaths = paths
            }
        }
        Task { [weak self] in
            var processed: Int?
            do {
                if let folder { try await index.indexFolder(folder) }
                processed = try await Task.detached(priority: .utility) {
                    try await index.indexContents(in: folder, showHidden: includeHidden, cancellation: token,
                                                  didIndexBatch: didIndexBatch, didUpdateFiles: didUpdateFiles)
                }.value
            } catch {
                if let self, self.contentToken === token, !(error is CancellationError) {
                    self.errorMessage = error.localizedDescription
                }
            }
            guard let self, self.contentToken === token else { return }
            self.contentToken = nil
            self.indexingContents = false
            if token.isCancelled {
                self.contentIndexSummary = "正文索引已停止"
            } else if let processed {
                self.contentIndexSummary = "正文索引完成 · 本次处理 \(processed.formatted()) 个文件"
            }
            if self.searchContents && !self.query.isEmpty { self.scheduleIndexRefresh() }
        }
    }

    func chooseFolder(reindex: Bool = false) {
        guard !showingDiskAccess else { return }
        if reindex && indexingManually { return }
        presentFolderPicker(title: reindex ? "选择要索引的文件夹" : "选择索引目录",
                            prompt: reindex ? "开始索引" : "加入索引") { url in
            if reindex {
                await self.runManualIndex { try await self.index.indexFolder(url) }
            } else {
                await self.add(url)
            }
        }
    }

    func chooseShare() {
        presentFolderPicker(title: "选择 Finder 中已挂载的网络共享目录", prompt: "添加网络目录") { url in
            await self.start()
            await self.changeIndex { try await self.index.addNetworkRoot(url) }
        }
    }

    func chooseIgnoredFolder() {
        presentFolderPicker(title: "选择要忽略的文件夹", prompt: "忽略文件夹") { url in
            self.ignoreFolder(url.path)
        }
    }

    private func presentFolderPicker(title: String, prompt: String, action: @escaping @MainActor (URL) async -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in await action(url) }
        }
    }

    func ignore(_ items: [SearchResult]) {
        let rules = items.map { IndexIgnoreRule(path: $0.path, isDirectory: $0.kind == .directory) }
        submitIgnore(rules)
    }

    func ignoreFolder(_ path: String) {
        submitIgnore([IndexIgnoreRule(path: path, isDirectory: true)])
    }

    private func submitIgnore(_ rules: [IndexIgnoreRule]) {
        let newRules = Set(rules).subtracting(pendingIgnoreRules)
        guard !newRules.isEmpty else { return }
        pendingIgnoreRules.formUnion(newRules)
        results = withoutPendingIgnores(results)
        let retained = selection.intersection(results.map(\.id))
        if selection != retained { selection = retained }
        Task {
            await changeIndex { try await index.ignore(Array(newRules)) }
            pendingIgnoreRules.subtract(newRules)
            refresh()
        }
    }

    private func withoutPendingIgnores(_ entries: [SearchResult]) -> [SearchResult] {
        guard !pendingIgnoreRules.isEmpty else { return entries }
        return entries.filter { item in
            !pendingIgnoreRules.contains { rule in
                item.path == rule.path || (rule.isDirectory && item.path.hasPrefix(rule.path == "/" ? "/" : rule.path + "/"))
            }
        }
    }

    func restore(_ rule: IndexIgnoreRule) {
        showingIgnoreRules = false
        Task { await runManualIndex { try await index.removeIgnore(rule) } }
    }

    func ancestorFolders(of result: SearchResult) -> [String] {
        let boundary = roots.map(\.path).filter { path in
            result.path == path || result.path.hasPrefix(path == "/" ? "/" : path + "/")
        }.min(by: { $0.count < $1.count })
        var folders: [String] = []
        var path = result.folder
        while !path.isEmpty && path != "/" {
            folders.append(path)
            if path == boundary { break }
            path = (path as NSString).deletingLastPathComponent
        }
        return folders
    }

    private func add(_ url: URL) async {
        await start()
        await changeIndex { try await self.index.addRoot(url) }
    }

    func rebuild() {
        Task { await runManualIndex { try await index.rebuild() } }
    }

    func remove(_ id: RootStatus.ID) {
        Task { await changeIndex { try await index.removeRoot(id) } }
    }

    private func changeIndex(_ operation: () async throws -> Void) async {
        do {
            try await operation()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func runManualIndex(_ operation: () async throws -> Void) async {
        guard !showingDiskAccess, !indexingManually else { return }
        indexingManually = true
        defer { indexingManually = false }
        await start()
        guard ready else { return }
        await changeIndex(operation)
    }

    func diagnosePath(_ url: URL) async throws -> PathDiagnosis {
        let index = index
        return try await Task.detached(priority: .userInitiated) { try index.diagnosePath(url) }.value
    }

    func searchDiagnosedPath(_ diagnosis: PathDiagnosis) {
        if diagnosis.status == .hidden { showHidden = true }
        searchContents = false
        searchScope = .all
        fileType = .all
        query = diagnosis.path
    }

    func indexDiagnosedFolder(_ folder: URL) {
        Task { await runManualIndex { try await index.indexFolder(folder) } }
    }

    func refresh(newQuery: Bool = false) {
        needsIndexRefresh = false
        indexRefreshTask?.cancel()
        indexRefreshTask = nil
        pageCursor = nil
        if hasMore { hasMore = false }
        if newQuery {
            queryError = nil
            if !results.isEmpty { results = [] }
            if !selection.isEmpty { selection.removeAll() }
        }
        request(after: nil, debounce: newQuery)
    }

    private func scheduleIndexRefresh() {
        needsIndexRefresh = true
        startPendingIndexRefresh()
    }

    private func startPendingIndexRefresh() {
        guard needsIndexRefresh, searchTask == nil, indexRefreshTask == nil else { return }
        indexRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.indexRefreshTask = nil
            guard self.searchTask == nil, self.needsIndexRefresh else { return }
            self.needsIndexRefresh = false
            self.request(after: nil, debounce: false, inBackground: true)
        }
    }

    func loadMore() {
        guard !searching, let pageCursor else { return }
        if searchTask != nil { needsIndexRefresh = true }
        request(after: pageCursor, debounce: false)
    }

    private func request(after cursor: SearchCursor?, debounce: Bool, inBackground: Bool = false) {
        guard ready else { return }
        searchTask?.cancel()
        cancellation?.cancel()
        let token = SearchCancellation()
        cancellation = token
        let request = currentRequest
        let index = index
        let targetCount = inBackground ? max(200, results.count) : 200
        if !inBackground && !searching { searching = true }
        searchTask = Task { [weak self] in
            defer {
                if let self, self.cancellation === token {
                    self.searchTask = nil
                    if self.searching { self.searching = false }
                    self.startPendingIndexRefresh()
                }
            }
            do {
                if debounce { try await Task.sleep(nanoseconds: 45_000_000) }
                let page = try await Task.detached(priority: inBackground ? .utility : .userInitiated) {
                    var entries: [SearchResult] = []
                    var seen: Set<SearchResult.ID> = []
                    var next = cursor
                    repeat {
                        let page = try index.search(request.text, showHidden: request.showHidden, searchContents: request.searchContents,
                                                    priorityFoldersWhenEmpty: request.priorityFoldersWhenEmpty, filter: request.filter,
                                                    ordering: request.ordering,
                                                    after: next, limit: targetCount - entries.count, cancellation: token)
                        entries.append(contentsOf: page.results.filter { seen.insert($0.id).inserted })
                        next = page.next
                    } while entries.count < targetCount && next != nil
                    return (results: entries, next: next)
                }.value
                guard !Task.isCancelled, let self else { return }
                queryError = nil
                let visible = withoutPendingIgnores(page.results)
                if cursor == nil {
                    if results != visible {
                        results = visible
                        let retained = selection.intersection(visible.map(\.id))
                        if selection != retained { selection = retained }
                    }
                } else {
                    let displayed = Set(results.map(\.id))
                    let additional = visible.filter { !displayed.contains($0.id) }
                    if !additional.isEmpty { results.append(contentsOf: additional) }
                }
                pageCursor = page.next
                if hasMore != (page.next != nil) { hasMore = page.next != nil }
            } catch {
                guard !Task.isCancelled, let self else { return }
                if error is IndexFailure { queryError = error.localizedDescription }
                else { errorMessage = error.localizedDescription }
            }
        }
    }

    func selectedResults(_ ids: Set<SearchResult.ID>) -> [SearchResult] {
        results.filter { ids.contains($0.id) }
    }

    func open(_ result: SearchResult?) {
        guard let result else { return }
        remember()
        if NSWorkspace.shared.open(result.url) {
            let openedAt = Date()
            Task { await changeIndex { try await index.recordOpen(result.id, at: openedAt) } }
        } else {
            errorMessage = "无法打开 \(result.name)。文件可能已移动或当前不可访问。"
            refresh()
        }
    }

    func preview(_ items: [SearchResult]) {
        guard let first = items.first else { return }
        previewURLs = items.map(\.url)
        previewURL = first.url
    }

    func reveal(_ items: [SearchResult]) {
        NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url))
    }

    func copyPaths(_ items: [SearchResult]) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(items.map(\.path).joined(separator: "\n"), forType: .string)
    }

    func moveToTrash(_ items: [SearchResult]) {
        guard !trashInProgress else { return }
        let directories = Set(items.filter { $0.kind == .directory }.map(\.path))
        let targets = items.filter { item in
            var parent = item.folder
            while !parent.isEmpty && parent != "/" {
                if directories.contains(parent) { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return true
        }
        guard !targets.isEmpty else { return }

        trashInProgress = true
        NSWorkspace.shared.recycle(targets.map(\.url)) { [weak self] moved, error in
            Task { @MainActor in
                guard let self else { return }
                defer { self.trashInProgress = false }
                let movedPaths = Set(moved.keys.map(\.path))
                let removed = targets.filter { movedPaths.contains($0.path) }
                let pending = targets.count - removed.count
                let removedIDs = Set(removed.map(\.id))
                self.selection.subtract(removedIDs)
                await self.changeIndex { try await self.index.removeTrashedResults(removed) }
                if pending > 0 {
                    let summary = "已将 \(removed.count) 项移到废纸篓，\(pending) 项未能移动。"
                    self.errorMessage = error.map { summary + "\n" + $0.localizedDescription } ?? summary
                }
            }
        }
    }
}

extension SearchModel {
    var currentRequest: SearchRequest {
        let field: SearchOrdering.Field
        switch sortOrder.first?.keyPath {
        case \SearchResult.folder: field = .path
        case \SearchResult.sizeBytes: field = .size
        case \SearchResult.modificationDate: field = .modified
        case \SearchResult.lastAccessDate: field = .accessed
        default: field = .name
        }
        let filter = SearchFilter(folders: searchScope == .priority ? priorityFolders : nil, extensions: fileType.extensions)
        return SearchRequest(text: query, showHidden: showHidden, searchContents: searchContents,
            priorityFoldersWhenEmpty: searchScope == .automatic ? priorityFolders : nil, filter: filter,
            ordering: .init(field: field, ascending: sortOrder.first?.order == .forward))
    }

    var savedSearch: SavedSearch {
        let order = currentRequest.ordering
        return SavedSearch(text: query, scope: searchScope.rawValue, fileType: fileType.rawValue, hidden: showHidden,
                           contents: searchContents, field: order.field, ascending: order.ascending)
    }

    func restoreSearch(_ value: SavedSearch) {
        searchScope = Scope(rawValue: value.scope) ?? .automatic
        fileType = FileType(rawValue: value.fileType) ?? .all
        showHidden = value.hidden
        searchContents = value.contents
        let order: SortOrder = value.ascending ? .forward : .reverse
        switch value.field {
        case .name: sortOrder = [.init(\SearchResult.name, order: order)]
        case .path: sortOrder = [.init(\SearchResult.folder, order: order)]
        case .modified: sortOrder = [.init(\SearchResult.modificationDate, order: order)]
        case .accessed: sortOrder = [.init(\SearchResult.lastAccessDate, order: order)]
        case .size: sortOrder = [.init(\SearchResult.sizeBytes, order: order)]
        }
        query = value.text
    }

    func remember() {
        if queryError == nil && library.historyEnabled { library.record(savedSearch) }
    }

    func copyFiles(_ items: [SearchResult]) {
        guard !items.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(items.map { $0.url as NSURL })
    }

    func cancelJob() { jobToken?.cancel() }

    func findDuplicates() {
        guard job == nil else { return }
        let token = SearchCancellation()
        let request = currentRequest
        let index = index
        remember()
        jobToken = token
        duplicates = nil
        job = "正在查找重复文件"
        showingDuplicates = true
        Task {
            defer { job = nil; jobToken = nil }
            do {
                duplicates = try await Task.detached(priority: .utility) {
                    var items = [SearchResult]()
                    try index.enumerate(request, cancellation: token) { item in
                        if item.kind == .file { items.append(item) }
                    }
                    return try DuplicateFinder.find(items, cancellation: token)
                }.value
            } catch {
                showingDuplicates = false
                if !(error is CancellationError) { errorMessage = error.localizedDescription }
            }
        }
    }

    func exportResults(_ format: OutputFormat, selected: Bool) {
        guard job == nil else { return }
        let items = selected ? selectedResults(selection) : nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "搜索结果." + format.rawValue
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let token = SearchCancellation()
        let request = currentRequest
        let index = index
        remember()
        exportPath = nil
        jobToken = token
        job = "正在导出"
        Task {
            defer { job = nil; jobToken = nil }
            do {
                try await Task.detached(priority: .utility) {
                    try index.export(request, selected: items, to: url, format: format, cancellation: token)
                }.value
                exportPath = url
            } catch is CancellationError {} catch { errorMessage = error.localizedDescription }
        }
    }
}
