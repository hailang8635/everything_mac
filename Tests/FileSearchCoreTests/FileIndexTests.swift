import Darwin
import Foundation
import os
import Testing
@testable import FileSearchCore

@Suite(.serialized)
struct FileIndexTests {
    private let files = FileManager.default

    @Test func testMigratesLegacyDataDirectoryAfterItsWriterCloses() async throws {
        let fixture = try Fixture()
        let support = try fixture.directory("Application Support", under: fixture.base)
        let legacy = try fixture.directory("FileLens", under: support)
        let oldDatabase = legacy.appendingPathComponent(IndexDataDirectory.databaseName)
        let configFilename = "index-config.json"
        let config = Data(#"{"indexWholeDisk":false,"priorityFolders":[],"ignoredPaths":["node_modules"]}"#.utf8)
        try config.write(to: legacy.appendingPathComponent(configFilename))
        try Data("Migration body marker".utf8).write(to: fixture.root.appendingPathComponent("migrated.txt"))

        let running = FileIndex(database: oldDatabase)
        try await running.start(defaultRoots: [fixture.root])
        try await running.indexContents()
        #expect(throws: IndexFailure.self) { try IndexDataDirectory.prepare(in: support) }
        #expect(files.fileExists(atPath: oldDatabase.path))
        await running.stop()

        let moved = try IndexDataDirectory.prepare(in: support)
        #expect(moved.lastPathComponent == "everything_mac")
        #expect(!files.fileExists(atPath: legacy.path))
        #expect(try Data(contentsOf: moved.appendingPathComponent(configFilename)) == config)
        #expect(try IndexDataDirectory.prepare(in: support) == moved)
        let restarted = FileIndex(database: moved.appendingPathComponent(IndexDataDirectory.databaseName))
        try await restarted.start()
        #expect(try restarted.search("migrated").results.map(\.name) == ["migrated.txt"])
        #expect(try restarted.search("migration body marker", searchContents: true).results.map(\.name) == ["migrated.txt"])
        await restarted.stop()
    }

    @Test func testExistingDataDirectoryTakesPrecedenceOverLegacy() throws {
        let fixture = try Fixture()
        let legacy = try fixture.directory("FileLens")
        let current = try fixture.directory("everything_mac")
        let filename = "index-config.json"
        try Data("old".utf8).write(to: legacy.appendingPathComponent(filename))
        try Data("new".utf8).write(to: current.appendingPathComponent(filename))
        #expect(try IndexDataDirectory.prepare(in: fixture.root) == current)
        #expect(try String(contentsOf: current.appendingPathComponent(filename), encoding: .utf8) == "new")
        #expect(try String(contentsOf: legacy.appendingPathComponent(filename), encoding: .utf8) == "old")
    }

    @Test func testNamesPathsLinksAndPagination() async throws {
        let fixture = try Fixture()
        let folder = try fixture.directory("项目 A")
        try fixture.write("年度报表.PDF", in: folder)
        try fixture.write("报表.txt")
        try fixture.write(".hidden")
        try fixture.write("Cafe\u{301}-notes.txt")
        let alias = fixture.root.appendingPathComponent("报表-copy.PDF")
        try files.linkItem(at: folder.appendingPathComponent("年度报表.PDF"), to: alias)
        let target = try fixture.directory("outside", under: fixture.base)
        try fixture.write("outside-marker.txt", in: target)
        try files.createSymbolicLink(at: fixture.root.appendingPathComponent("linked-folder"), withDestinationURL: target)

        let index = FileIndex(database: fixture.database)
        try await index.start()
        try await index.addRoot(fixture.root)

        #expect(Set(try index.search("报表 ext:pdf").results.map(\.name)) == ["年度报表.PDF", "报表-copy.PDF"])
        #expect(try index.search("度报表").results.map(\.name) == ["年度报表.PDF"])
        #expect(try index.search(".hidden").results.isEmpty)
        #expect(try index.search(".hidden", showHidden: true).results.map(\.name) == [".hidden"])
        #expect(try index.search("CAFÉ").results.count == 1)
        #expect(try index.search("path:\"\(folder.path)\" ext:pdf").results.map(\.name) == ["年度报表.PDF"])
        #expect(try index.search("linked-folder").results.first?.kind == .symlink)
        #expect(try index.search("outside-marker").results.isEmpty)

        let all = try index.search("").results
        var page = try index.search("", limit: 2)
        var pageIDs = page.results.map(\.id)
        while let cursor = page.next {
            page = try index.search("", after: cursor, limit: 2)
            pageIDs.append(contentsOf: page.results.map(\.id))
        }
        #expect(pageIDs == all.map(\.id))
    }

    @Test func testEventsConvergeAfterAddMoveAndDelete() async throws {
        let fixture = try Fixture()
        let source = try fixture.directory("source")
        let destination = try fixture.directory("destination")
        let index = FileIndex(database: fixture.database)
        try await index.start()
        try await index.addRoot(fixture.root)

        let created = source.appendingPathComponent("created-dir")
        try fixture.run("/bin/mkdir", created.path)
        try fixture.run("/usr/bin/touch", created.appendingPathComponent("change-probe.txt").path)
        let original = try canonicalPath(created.path) + "/change-probe.txt"
        try await eventually("新增子目录应自动入索引") {
            try index.search("change-probe").results.map(\.path) == [original]
        }

        let moved = destination.appendingPathComponent("renamed-dir")
        try fixture.run("/bin/mv", created.path, moved.path)
        let current = try canonicalPath(moved.path) + "/change-probe.txt"
        try await eventually("移动后应只返回新路径") {
            try index.search("change-probe").results.map(\.path) == [current]
        }

        try fixture.run("/bin/rm", "-r", moved.path)
        try await eventually("删除后索引应去掉整个子树") {
            try index.search("change-probe").results.isEmpty
        }
    }

    @Test func testSearchesFullPathsAndPathFragments() async throws {
        let fixture = try Fixture()
        let documents = try fixture.directory("工作 项目")
        let nested = try fixture.directory("年度报表", under: documents)
        try fixture.write("源数据 2026.csv", in: nested)
        try fixture.write("源数据 2026.csv")
        try fixture.write("notes.txt", in: nested)
        let report = nested.appendingPathComponent("源数据 2026.csv")
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root])

        #expect(try index.search(report.path).results.map(\.path) == [try canonicalPath(report.path)])
        #expect(try index.search("path:\"工作 项目/年度报表\" ext:csv").results.map(\.path) == [try canonicalPath(report.path)])
        #expect(try index.search("年度报表/NOTES").results.map(\.name) == ["notes.txt"])
        #expect(try index.search("path:\"\(documents.path)\" path:年度报表 ext:csv").results.count == 1)

        // Simulate the original database without persisted folder paths.
        await index.stop()
        do {
            let db = try SQLiteConnection(url: fixture.database)
            try db.execute("DROP TRIGGER folder_paths_insert; DROP TRIGGER folder_paths_delete; DROP TABLE folder_paths;")
        }
        let restarted = FileIndex(database: fixture.database)
        try await restarted.start(defaultRoots: [fixture.root])
        #expect(try restarted.search("path:年度报表 ext:csv").results.count == 1)
    }

    @Test func testBootScopesPreferCommonFoldersAndApplyConfiguration() async throws {
        let fixture = try Fixture()
        let general = try fixture.directory("a-general", under: fixture.base)
        let preferred = try fixture.directory("z-preferred", under: fixture.base)
        let tmp = try fixture.directory("everything-ignore.abc", under: general)
        try fixture.write("disk-priority.txt", in: preferred)
        try fixture.write("disk-general.txt", in: general)
        try fixture.write("disk-config-ignored.txt", in: tmp)
        let configURL = fixture.database.deletingLastPathComponent().appendingPathComponent("index-config.json")
        let defaults = try IndexConfiguration.load(at: configURL)
        #expect(defaults.indexWholeDisk)
        #expect(defaults.maintenanceIntervalSeconds == 300)
        #expect(defaults.incrementalScanIntervalSeconds == 60)
        #expect(defaults.ignorePatterns.contains("/private/tmp/everything-ignore.*"))
        #expect(Set(["/Applications", "/opt/homebrew", "/Library/Developer/CommandLineTools", "~/.m2", "~/.cache"])
            .isSubset(of: Set(defaults.ignorePatterns)))
        #expect(Set(["node_modules/", "site-packages/", ".venv/"]).isSubset(of: Set(defaults.ignorePatterns)))
        #expect(!defaults.priorityFolders.contains("/Applications"))
        #expect(defaults.priorityFolders.contains("~/Library/Application Support/PremiumSoft CyberTech/Navicat CC/Common/Settings/"))
        let weChat = "~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/"
        #expect(defaults.priorityFolders.contains(weChat))
        let excluded = IndexExclusions(patterns: defaults.ignorePatterns)
        let weChatPath = IndexConfiguration.normalizedDirectoryPath(weChat)
        #expect(!excluded.excludes(weChatPath))
        #expect(!excluded.explicitDirectoryPaths.contains {
            containsPath($0, weChatPath)
        })
        var customized = defaults
        customized.ignorePatterns = [general.path + "/everything-ignore.*"]
        customized.maintenanceIntervalSeconds = 45
        try JSONEncoder().encode(customized).write(to: configURL)
        let config = try IndexConfiguration.load(at: configURL)
        #expect(config.maintenanceIntervalSeconds == 45)

        let progress = CapturedProgress()
        let index = FileIndex(database: fixture.database) { progress.append($0.progress) }
        try await index.start(defaultRoots: [preferred], diskRoots: [general], ignorePatterns: config.ignorePatterns,
                              maintenanceIntervalSeconds: config.maintenanceIntervalSeconds)
        #expect(progress.records.first(where: { $0.completedScopes == 1 })?.currentPath == (try canonicalPath(preferred.path)))
        #expect(Set(try index.search("disk-").results.map(\.name)) == ["disk-priority.txt", "disk-general.txt"])
        await index.stop()

        let changed = FileIndex(database: fixture.database)
        try await changed.start(defaultRoots: [preferred], diskRoots: [general], ignorePatterns: [])
        #expect(try changed.search("disk-config-ignored").results.count == 1)
        await changed.stop()

        let disabled = FileIndex(database: fixture.database)
        try await disabled.start(defaultRoots: [preferred])
        #expect(try disabled.search("disk-").results.map(\.name) == ["disk-priority.txt"])
    }

    @Test func testChangingPriorityFoldersWritesOnlyTheirSettingAndUpdatesScanOrder() async throws {
        let fixture = try Fixture()
        let first = fixture.root
        let second = try fixture.directory("second", under: fixture.base)
        let ignored = try fixture.directory("ignored", under: fixture.base)
        try fixture.write("first-priority-probe.txt", in: first)
        try fixture.write("second-priority-probe.txt", in: second)
        try fixture.write("ignored-priority-probe.txt", in: ignored)
        let configURL = fixture.base.appendingPathComponent("index-config.json")
        let original = [first.path]
        let settings: [String: Any] = [
            "indexWholeDisk": false, "ignoredPaths": [ignored.path], "priorityFolders": original,
            "unrelated": ["keep": true],
        ]
        try JSONSerialization.data(withJSONObject: settings).write(to: configURL)

        let progress = CapturedProgress()
        let index = FileIndex(database: fixture.database, configuration: configURL) { progress.append($0.progress) }
        try await index.start(defaultRoots: [first], ignoredPaths: [ignored.path])
        let updated = [second.path, ignored.path, first.path]
        try await index.setPriorityFolders(updated, replacing: original)
        let configuration = try IndexConfiguration.load(at: configURL)
        #expect(configuration.priorityFolders == updated)
        #expect(configuration.ignorePatterns.contains(ignored.path))
        let rawSettings = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        #expect((rawSettings?["unrelated"] as? [String: Bool])?["keep"] == true)
        #expect(Set(try index.search("", priorityFoldersWhenEmpty: configuration.priorityURLs()).results.map(\.name))
            == ["first-priority-probe.txt", "second-priority-probe.txt"])

        let previousCount = progress.records.count
        try await index.rebuild()
        let firstCompleted = progress.records.dropFirst(previousCount).first { $0.completedScopes == 1 }
        #expect(firstCompleted?.currentPath == (try canonicalPath(second.path)))
        await #expect(throws: IndexFailure.self) { try await index.setPriorityFolders([], replacing: original) }

        try await index.setPriorityFolders([second.path], replacing: updated)
        let reduced = try IndexConfiguration.load(at: configURL)
        #expect(try index.search("", priorityFoldersWhenEmpty: reduced.priorityURLs()).results.map(\.name)
            == ["second-priority-probe.txt"])
        #expect(try index.search("first-priority-probe").results.count == 1)
    }

    @Test func testReconcilerFinishesEachBranchBeforeTheNextSibling() throws {
        let fixture = try Fixture()
        let left = try fixture.directory("left")
        let right = try fixture.directory("right")
        let leftChild = try fixture.directory("child", under: left)
        let rightChild = try fixture.directory("child", under: right)
        try files.createDirectory(at: fixture.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = try IndexStore(url: fixture.database)
        let folder = try canonicalPath(fixture.root.path)
        let root = try store.createRoot(folder)
        let scanner = DirectoryReconciler(store: store, root: root, location: try RootLocation(path: folder),
                                          excluded: "", ignored: [], configuration: IndexExclusions())
        var scanned: [String] = []
        try scanner.reconcile(IndexedDirectory(id: store.rootEntry(root), path: folder, recursive: true, hidden: false)) {
            path, _, _ in scanned.append(path)
        }
        #expect(scanned.first == folder)
        #expect(Set(scanned.dropFirst().enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element))
            == [try canonicalPath(left.path), try canonicalPath(right.path)])
        #expect(Set(scanned.dropFirst().enumerated().filter { !$0.offset.isMultiple(of: 2) }.map(\.element))
            == [try canonicalPath(leftChild.path), try canonicalPath(rightChild.path)])
    }

    @Test func testCheckpointedScansFinishPriorityFoldersBeforeDepthFirstTraversal() async throws {
        let fixture = try Fixture()
        let priority = try fixture.directory("priority")
        let nested = try fixture.directory("nested", under: priority)
        let left = try fixture.directory("left")
        let leftChild = try fixture.directory("child", under: left)
        let right = try fixture.directory("right")
        let rightChild = try fixture.directory("child", under: right)
        let branches = try [(left, leftChild), (right, rightChild)].map {
            (try canonicalPath($0.0.path), try canonicalPath($0.1.path))
        }
        let first = try [priority, nested, fixture.root].map { try canonicalPath($0.path) }
        try files.createDirectory(at: fixture.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = try IndexStore(url: fixture.database)
        try store.database.execute("""
            CREATE TABLE test_scan_visits (path TEXT);
            CREATE TRIGGER test_scan_visit AFTER DELETE ON pending_directories
            BEGIN INSERT INTO test_scan_visits(path) VALUES (old.path); END;
            """)
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [priority], diskRoots: [fixture.root])

        func scanOrder() throws -> [String] {
            let rows = try store.database.prepare("SELECT path FROM test_scan_visits ORDER BY rowid")
            var paths: [String] = []
            while try rows.step() { paths.append(rows.text(0)) }
            return paths
        }
        for rebuilding in [false, true] {
            if rebuilding {
                try store.database.execute("DELETE FROM test_scan_visits")
                try await index.rebuild()
            }
            let paths = try scanOrder()
            #expect(Array(paths.prefix(first.count)) == first)
            for (parent, child) in branches {
                let offset = try #require(paths.firstIndex(of: parent))
                #expect(paths.dropFirst(offset + 1).first == child)
            }
        }
    }

    @Test func testIndexedFolderTreeShowsTenLevelsAndCommittedScanWork() throws {
        let fixture = try Fixture()
        try files.createDirectory(at: fixture.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = try IndexStore(url: fixture.database)
        let root = try store.createRoot("/")
        try store.updateRoot(root, volume: nil, inode: nil, event: nil, available: true, warning: nil)

        func insertFolder(_ name: String, under parent: Int64, hidden: Bool = false) throws -> Int64 {
            try store.insert(DirectoryEntry(name: name, kind: .directory, inode: 0, hidden: hidden),
                             parent: parent, root: root)
        }
        func insertFile(_ name: String, under parent: Int64, in root: Int64, hidden: Bool = false) throws {
            _ = try store.insert(DirectoryEntry(name: name, kind: .file, inode: 0, hidden: hidden),
                                 parent: parent, root: root)
        }
        let top = try insertFolder("Workspace", under: store.rootEntry(root))
        let second = try insertFolder("team", under: top)
        let third = try insertFolder("project", under: second)
        var parent = third
        var deepBranch: [String] = []
        var path = "/Workspace/team/project"
        for level in 4...11 {
            let name = "level-\(level)"
            parent = try insertFolder(name, under: parent)
            path = joinPath(path, name)
            deepBranch.append(path)
        }
        let hidden = try insertFolder(".hidden", under: top, hidden: true)
        let blocked = try insertFolder("blocked", under: top)
        try store.block(blocked, true)
        _ = try insertFolder("behind-block", under: blocked)
        try insertFile("report.txt", under: top, in: root)
        try insertFile("hidden.txt", under: hidden, in: root, hidden: true)
        try insertFile("blocked.txt", under: blocked, in: root)
        try insertFile("deep.txt", under: parent, in: root)
        _ = try store.insert(DirectoryEntry(name: "link", kind: .symlink, inode: 0, hidden: false),
                             parent: top, root: root)

        let volumeComponents = ["Volumes", "External", "Work", "Deep", "Archive", "2026", "Notes", "Local", "Project", "Reports", "Scans"]
        let deep = try store.createRoot("/" + volumeComponents.joined(separator: "/"))
        try store.updateRoot(deep, volume: nil, inode: nil, event: nil, available: true, warning: nil)
        try insertFile("external.txt", under: store.rootEntry(deep), in: deep)
        let unavailable = try store.createRoot("/Unavailable")
        try insertFile("unavailable.txt", under: store.rootEntry(unavailable), in: unavailable)
        let partial = try store.createRoot("/Scanning")
        let partialEntry = try store.rootEntry(partial)
        try store.beginScan(partial, at: IndexedDirectory(id: partialEntry, path: "/Scanning", recursive: true,
                                                         hidden: false), searchable: true)
        let pending = try store.insert(DirectoryEntry(name: "pending", kind: .directory, inode: 0, hidden: false),
                                       parent: partialEntry, root: partial)
        try store.enqueueDirectories([IndexedDirectory(id: pending, path: "/Scanning/pending", recursive: true,
                                                       hidden: false)], in: partial)
        try store.consumeDirectory(partialEntry)
        try insertFile("cached.txt", under: pending, in: partial)

        func flatten(_ folders: [IndexedFolder]) -> [IndexedFolder] {
            folders.flatMap { [$0] + flatten($0.children ?? []) }
        }
        let index = FileIndex(database: fixture.database)
        let preview = try index.indexInventory()
        #expect(preview.fileCount == 4)
        #expect(preview.folders.first(where: { $0.path == "/Scanning" })?.fileCount == 0)
        try store.updateRoot(partial, volume: nil, inode: nil, event: nil, available: true, warning: nil)

        let inventory = try index.indexInventory()
        #expect(inventory.fileCount == 5)
        let visible = flatten(inventory.folders)
        let counts = Dictionary(uniqueKeysWithValues: visible.map { ($0.path, $0.fileCount) })
        #expect(counts["/Workspace"] == 3)
        #expect(counts["/Workspace/team/project"] == 1)
        #expect(counts[deepBranch[deepBranch.count - 2]] == 1)
        #expect(counts["/Volumes"] == 1)
        #expect(counts["/Scanning"] == 1)
        #expect(counts["/Scanning/pending"] == nil)

        let withHidden = try index.indexInventory(showHidden: true)
        #expect(withHidden.fileCount == inventory.fileCount)
        let hiddenCounts = Dictionary(uniqueKeysWithValues: flatten(withHidden.folders).map { ($0.path, $0.fileCount) })
        #expect(hiddenCounts["/Workspace"] == counts["/Workspace"])
        #expect(hiddenCounts["/Workspace/.hidden"] == 1)
        let volumePaths = (1...10).map { "/" + volumeComponents.prefix($0).joined(separator: "/") }
        let expected = ["/Scanning"] + volumePaths + ["/Workspace", "/Workspace/team", "/Workspace/team/project"]
            + deepBranch.dropLast()
        #expect(visible.map(\.path) == expected)
        #expect(counts[volumePaths[9]] == 1)
        try store.consumeDirectory(pending)
        #expect(try flatten(index.indexedFolders()).first(where: { $0.path == "/Scanning/pending" })?.fileCount == 1)
    }

    @Test func testContentIndexRequiresAndHonorsExplicitRun() async throws {
        let fixture = try Fixture()
        let selected = try fixture.directory("selected")
        let elsewhere = try fixture.directory("elsewhere")
        try Data("Manual marker".utf8).write(to: selected.appendingPathComponent("first.txt"))
        try Data("Manual marker".utf8).write(to: elsewhere.appendingPathComponent("second.txt"))
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root])

        #expect(try index.search("manual marker", searchContents: true).results.isEmpty)
        try await index.indexContents(in: selected)
        #expect(try index.search("manual marker", searchContents: true).results.map(\.name) == ["first.txt"])
        try await index.indexContents()
        #expect(Set(try index.search("manual marker", searchContents: true).results.map(\.name)) == ["first.txt", "second.txt"])
    }

    @Test func testProgressReportsABoundedListOfRealFilesForBothIndexingModes() async throws {
        let fixture = try Fixture()
        let ignored = try fixture.directory("ignored")
        try Data("excluded".utf8).write(to: ignored.appendingPathComponent("excluded.txt"))
        var files: Set<String> = []
        for number in 0..<18 {
            let file = fixture.root.appendingPathComponent("activity-\(number).txt")
            try Data("indexed content".utf8).write(to: file)
            files.insert(try canonicalPath(file.path))
        }

        let metadataActivity = CapturedFileActivity()
        let index = FileIndex(database: fixture.database) { metadataActivity.append($0.recentFilePaths) }
        try await index.start(defaultRoots: [fixture.root], ignoredPaths: [ignored.path])
        let recentMetadata = try #require(metadataActivity.latest)
        #expect(recentMetadata.count == 12)
        #expect(Set(recentMetadata).isSubset(of: files))

        let contentActivity = CapturedFileActivity()
        try await index.indexContents(didUpdateFiles: { contentActivity.append($0) })
        let recentContent = try #require(contentActivity.latest)
        #expect(recentContent.count == 12)
        #expect(Set(recentContent).isSubset(of: files))
    }

    @Test func testIndexLogsRecordCommittedFilesForScanAndContentJobs() async throws {
        struct LogEntry: Decodable { let path: String }

        let fixture = try Fixture()
        let ignored = try fixture.directory("ignored")
        try fixture.write("skipped.txt", in: ignored)
        try fixture.write("empty.txt")
        let textFile = fixture.root.appendingPathComponent("with\nnewline.txt")
        try Data("Searchable body".utf8).write(to: textFile)
        let textPath = try canonicalPath(textFile.path)
        let emptyPath = try canonicalPath(fixture.root.appendingPathComponent("empty.txt").path)
        let index = FileIndex(database: fixture.database)

        func logs(_ mode: String) throws -> [URL] {
            try files.contentsOfDirectory(at: index.logDirectory, includingPropertiesForKeys: nil)
                .filter {
                    let filename = $0.deletingPathExtension().lastPathComponent
                    return $0.pathExtension == "jsonl" && (filename.contains("-\(mode)-") || filename.hasSuffix("-\(mode)"))
                }
        }

        func paths(in log: URL) throws -> Set<String> {
            let text = try String(contentsOf: log, encoding: .utf8)
            return Set(try text.split(separator: "\n").map {
                try JSONDecoder().decode(LogEntry.self, from: Data($0.utf8)).path
            })
        }

        try await index.start(defaultRoots: [fixture.root], ignoredPaths: [ignored.path])
        let first = try #require(try logs("files").first)
        #expect(try paths(in: first) == [textPath, emptyPath])
        try await index.indexFolder(fixture.root)
        #expect(try logs("files").count == 2)

        try await index.indexContents()
        let content = try #require(try logs("content").first)
        #expect(try paths(in: content) == [textPath])

        let added = fixture.root.appendingPathComponent("new-event.txt")
        try fixture.run("/usr/bin/touch", added.path)
        let addedPath = try canonicalPath(added.path)
        try await eventually("增量日志应记录新增文件的路径") {
            try logs("incremental").contains { try paths(in: $0).contains(addedPath) }
        }
        let dailyLog = try #require(try logs("incremental").first)
        #expect(try paths(in: dailyLog) == [addedPath])

        try fixture.run("/bin/sh", "-c", "printf ' more text' >> \"$1\"", "index-log-test", textFile.path)
        try await eventually("增量日志应在同一份日志中记录新一批更新") {
            try paths(in: dailyLog) == [addedPath, textPath]
        }
        #expect(try logs("incremental") == [dailyLog])
    }

    @Test func testIndexLogRetentionPrunesExpiredLogsAndPreservesOpenOrUnrelatedFiles() async throws {
        let fixture = try Fixture()
        let index = FileIndex(database: fixture.database)
        let directory = index.logDirectory
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-25 * 60 * 60)
        let uuid = "00000000-0000-4000-8000-000000000001"
        func seed(_ name: String, modified: Date = Date()) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data().write(to: url)
            try files.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return url
        }

        let expired = try ["files", "content", "incremental"].map { kind in
            try seed("2000-01-01T10-00-00Z-\(kind)-\(uuid).jsonl", modified: old)
        } + [seed("2000-01-02-incremental.jsonl", modified: old)]
        let recent = try seed("2000-01-01-incremental.jsonl")
        let unrelated = try seed("notes.jsonl", modified: old)
        let link = directory.appendingPathComponent("2000-01-03-incremental.jsonl")
        try files.createSymbolicLink(at: link, withDestinationURL: unrelated)
        let nested = directory.appendingPathComponent("2000-01-04-incremental.jsonl", isDirectory: true)
        try files.createDirectory(at: nested, withIntermediateDirectories: false)
        try files.setAttributes([.modificationDate: old], ofItemAtPath: nested.path)

        let before = Set(try files.contentsOfDirectory(atPath: directory.path))
        var active: IndexFileLog? = IndexFileLog(in: directory, kind: .content, onError: { _ in })
        active?.begin()
        let activeName = try #require(Set(try files.contentsOfDirectory(atPath: directory.path)).subtracting(before).first)
        let activeURL = directory.appendingPathComponent(activeName)
        try files.setAttributes([.modificationDate: old], ofItemAtPath: activeURL.path)

        try await index.start(maintenanceIntervalSeconds: 1)
        #expect(expired.allSatisfy { !files.fileExists(atPath: $0.path) })
        #expect([recent, unrelated, link, nested, activeURL].allSatisfy { files.fileExists(atPath: $0.path) })
        active = nil
        try await eventually("关闭的过期日志应在后台维护时清理") { !files.fileExists(atPath: activeURL.path) }
        await index.stop()
    }

    @Test func testIncrementalCheckpointsDoNotPublishUnchangedResultsOrScanProgress() async throws {
        let fixture = try Fixture()
        let root = URL(fileURLWithPath: try canonicalPath(fixture.root.path), isDirectory: true)
        let ignored = root.appendingPathComponent("ignored-event.txt")
        let updates = OSAllocatedUnfairLock(initialState: [IndexUpdate]())
        let index = FileIndex(database: fixture.database) { update in
            updates.withLock { $0.append(update) }
        }
        try await index.start(defaultRoots: [fixture.root], ignoredPaths: [ignored.path])

        let store = try IndexStore(url: fixture.database)
        let checkpoint = try store.roots().first?.event ?? 0
        let updateCount = updates.withLock { $0.count }
        try fixture.run("/usr/bin/touch", ignored.path)
        try await eventually("忽略文件的事件仍应保存检查点") {
            try (store.roots().first?.event ?? 0) > checkpoint
        }
        try await index.start()
        #expect(updates.withLock { $0.count } == updateCount)

        try fixture.run("/usr/bin/touch", fixture.root.appendingPathComponent("new-visible.txt").path)
        try await eventually("真正的新文件应通知搜索界面") {
            try updates.withLock { $0.count > updateCount } && index.search("new-visible").results.count == 1
        }
        let incremental = updates.withLock { Array($0.dropFirst(updateCount)) }
        #expect(incremental.allSatisfy { $0.workingPath == nil && $0.progress == nil })
        #expect(try index.search("new-visible").results.map(\.name) == ["new-visible.txt"])
        await index.stop()
    }

    @Test func advancedQueriesAndDuplicateContents() async throws {
        let f = try Fixture()
        let folder = try f.directory("A B")
        let first = folder.appendingPathComponent("预算1.PDF")
        try Data("a,b".utf8).write(to: first)
        try Data("a,b".utf8).write(to: f.root.appendingPathComponent("协议.docx"))
        try Data("abc".utf8).write(to: f.root.appendingPathComponent("预算2备份.pdf"))
        try files.linkItem(at: first, to: f.root.appendingPathComponent("linked.txt"))
        let index = FileIndex(database: f.database)
        try await index.start(defaultRoots: [f.root])
        #expect(try index.search("ext:pdf;docx").results.count == 3)
        #expect(try index.search("*.pdf").results.count == 2)
        #expect(try index.search("预算?.pdf").results.count == 1)
        #expect(try index.search("path:\"\(folder.path)\" *.pdf").results.count == 1)
        #expect(try index.search("!*.pdf file:").results.count == 2)
        #expect(try index.search("*.pdf | *.docx").results.count == 3)
        #expect(try index.search("!path:\"\(folder.path)\" file:").results.count == 3)
        #expect(try index.search("(预算 | 协议) !备份 size:>=3 dm:today").results.count == 2)
        #expect(try index.search("folder:\"A B\"").results.count == 1)
        #expect(try index.search("file: !path:\"A B\"").results.count == 3)
        #expect(try index.search("regex:\"^预算[0-9]\\.pdf$\"").results.count == 1)
        #expect(throws: IndexFailure.self) { try index.search("size:abc") }
        let all = try index.search("file:").results
        let matches = try DuplicateFinder.find(all, cancellation: SearchCancellation())
        #expect(matches.groups.map(\.count) == [2])
        let token = SearchCancellation()
        token.cancel()
        #expect(throws: CancellationError.self) { try DuplicateFinder.find(all, cancellation: token) }
        await index.stop()
    }

    @Test func exportAllUsesOneSnapshotBeyondFirstPage() async throws {
        let f = try Fixture()
        for i in 0..<211 { try f.write("item,\(i).txt") }
        let index = FileIndex(database: f.database)
        try await index.start(defaultRoots: [f.root])
        let request = SearchRequest(text: "*.txt", ordering: .init(field: .path))
        let file = f.base.appendingPathComponent("test.csv")
        try index.export(request, to: file, format: .csv)
        let csv = try String(contentsOf: file, encoding: .utf8)
        #expect(csv.split(whereSeparator: \.isNewline).count == 212)
        let json = f.base.appendingPathComponent("selected.json")
        let page = try index.search("*.txt", limit: 3)
        try index.export(request, selected: page.results, to: json, format: .json)
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [[String: Any]]
        #expect(rows?.count == 3)
        #expect(csv.contains("\"item,10.txt\""))
        await index.stop()
    }

    @Test func fastFolderDoesNotLosePendingSiblingOnRestart() async throws {
        let fixture = try Fixture()
        let fast = try fixture.directory("fast")
        let slow = try fixture.directory("slow")
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root], incrementalScanIntervalSeconds: 60,
                              folderIntervals: [fixture.root.path: 30, fast.path: 1])
        try fixture.run("/usr/bin/touch", slow.appendingPathComponent("pending.txt").path)
        try fixture.run("/usr/bin/touch", fast.appendingPathComponent("immediate.txt").path)
        try await eventually("快目录应先可见", timeout: 3) {
            try index.search("immediate").results.count == 1
        }
        #expect(try index.search("pending").results.isEmpty)
        await index.stop()
        try await index.start(defaultRoots: [fixture.root])
        try await eventually("重启回放慢目录") { try index.search("pending").results.count == 1 }
        await index.stop()
    }

    @Test func disconnectedShareHidesCachedResultsAndReappears() async throws {
        let fixture = try Fixture()
        let marker = fixture.base.appendingPathComponent("offline")
        try fixture.write("remote.pdf")
        let path = try canonicalPath(fixture.root.path)
        let index = FileIndex(database: fixture.database, configuration: nil, homeLibraryPath: "/unused",
            readShare: { path, _, _, _ in
                if FileManager.default.fileExists(atPath: marker.path) { throw IndexFailure("offline") }
                let location = try RootLocation(path: path)
                return ShareSnapshot(location: location, rows: [path: try readDirectory(path, on: location.device)])
            }, onLogError: { _ in }, onUpdate: { _ in })
        try await index.start()
        await index.stop()
        let db = try IndexStore(url: fixture.database)
        let id = try db.createRoot(path)
        try db.updateRoot(id, volume: "share:fixture", inode: nil, event: nil, available: false, warning: nil)
        try await index.start(networkScanIntervalSeconds: 1)
        try await eventually("共享可见") { try index.search("remote").results.count == 1 }
        try Data().write(to: marker)
        try await eventually("断线隐藏旧结果") { try index.search("remote").results.isEmpty }
        try files.removeItem(at: marker)
        try await eventually("重连恢复") { try index.search("remote").results.count == 1 }
        await index.stop()
    }

    @Test func networkRegistrationRejectsLocalDirectory() async throws {
        let fixture = try Fixture()
        let index = FileIndex(database: fixture.database)
        try await index.start()
        await #expect(throws: IndexFailure.self) { try await index.addNetworkRoot(fixture.root) }
        #expect(try index.search("").results.isEmpty)
        await index.stop()
    }

    @Test func testTimedIncrementalScanBatchesNewFilesAndCommitsTheirCheckpoint() async throws {
        let fixture = try Fixture()
        let left = try fixture.directory("left")
        let right = try fixture.directory("right")
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root], incrementalScanIntervalSeconds: 2)

        let store = try IndexStore(url: fixture.database)
        let checkpoint = try store.roots().first?.event ?? 0
        let first = left.appendingPathComponent("batch-one.txt")
        let second = right.appendingPathComponent("batch-two.txt")
        try fixture.run("/usr/bin/touch", first.path)
        try await Task.sleep(for: .milliseconds(350))
        try fixture.run("/usr/bin/touch", second.path)
        #expect(try index.search("batch-").results.isEmpty)
        #expect(try (store.roots().first?.event ?? 0) == checkpoint)

        try await eventually("到达增量间隔后，新文件与事件检查点应一起入库") {
            let names = try index.search("batch-").results.map(\.name)
            let saved = try store.roots().first?.event ?? 0
            return Set(names) == [first.lastPathComponent, second.lastPathComponent] && saved > checkpoint
        }
        await index.stop()
    }

    @Test func testSizeDateAndNameSortingAcrossPages() async throws {
        let fixture = try Fixture()
        let filesByName: [(name: String, bytes: Int, date: Double)] = [
            ("sort-a.txt", 9, 1_700_000_300), ("sort-b.txt", 2, 1_700_000_100),
            ("sort-c.txt", 2, 1_700_000_200), ("sort-d.txt", 0, 1_700_000_100),
        ]
        for file in filesByName {
            let url = fixture.root.appendingPathComponent(file.name)
            try Data(repeating: 65, count: file.bytes).write(to: url)
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: file.date)], ofItemAtPath: url.path)
        }
        for name in ["sort-dir-a", "sort-dir-b"] {
            let folder = try fixture.directory(name)
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_400)], ofItemAtPath: folder.path)
        }
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root])

        let cases: [(field: SearchOrdering.Field, ascending: Bool, names: [String])] = [
            (.name, false, ["dir-b", "dir-a", "d.txt", "c.txt", "b.txt", "a.txt"]),
            (.size, true, ["d.txt", "b.txt", "c.txt", "a.txt", "dir-a", "dir-b"]),
            (.size, false, ["a.txt", "c.txt", "b.txt", "d.txt", "dir-b", "dir-a"]),
            (.modified, true, ["b.txt", "d.txt", "c.txt", "a.txt", "dir-a", "dir-b"]),
            (.modified, false, ["dir-b", "dir-a", "a.txt", "c.txt", "d.txt", "b.txt"]),
        ]
        for item in cases {
            let ordering = SearchOrdering(field: item.field, ascending: item.ascending)
            var cursor: SearchCursor?
            var collected: [SearchResult] = []
            for _ in 0...item.names.count {
                let page = try index.search("sort-", ordering: ordering, after: cursor, limit: 1)
                collected.append(contentsOf: page.results)
                guard let next = page.next else { break }
                cursor = next
            }
            #expect(collected.map(\.name) == item.names.map { "sort-" + $0 })
            for file in filesByName {
                let match = try #require(collected.first { $0.name == file.name })
                #expect(match.sizeBytes == Int64(file.bytes))
                #expect(match.modificationDate == Date(timeIntervalSince1970: file.date))
            }
            #expect(collected.filter { $0.kind == .directory }.allSatisfy { $0.sizeBytes == nil })
        }
    }

    @Test func testExistingFileRefreshesSizeAndModificationTimeAfterAppend() async throws {
        let fixture = try Fixture()
        let url = fixture.root.appendingPathComponent("metadata-probe.txt")
        try Data("ab".utf8).write(to: url)
        let originalDate = Date(timeIntervalSince1970: 1_700_000_000)
        try files.setAttributes([.modificationDate: originalDate], ofItemAtPath: url.path)
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root])
        let entry = try #require(try index.search("metadata-probe").results.first)
        #expect(entry.sizeBytes == 2)
        #expect(entry.modificationDate == originalDate)

        try fixture.run("/bin/sh", "-c", "printf 'more' >> \"$1\"", "append", url.path)
        try await eventually("原地追加后，同一条目应显示新的字节数和修改时间") {
            let result = try index.search("metadata-probe").results.first
            return result?.id == entry.id && result?.sizeBytes == 6
                && (result?.modificationDate ?? .distantPast) > originalDate
        }
    }

    @Test func testRecentlyAccessedSortUsesAtimeAndPersistsSuccessfulOpen() async throws {
        let fixture = try Fixture()
        let olderPath = fixture.root.appendingPathComponent("recent-a.txt").path
        let newerPath = fixture.root.appendingPathComponent("recent-b.txt").path
        try fixture.write("recent-a.txt")
        try fixture.write("recent-b.txt")
        _ = try fixture.directory("recent-folder")
        try #require(utimensat(AT_FDCWD, olderPath, [
            timespec(tv_sec: 1_700_000_100, tv_nsec: 0), timespec(tv_sec: 1_700_000_400, tv_nsec: 0),
        ], 0) == 0)
        try #require(utimensat(AT_FDCWD, newerPath, [
            timespec(tv_sec: 1_700_000_200, tv_nsec: 0), timespec(tv_sec: 1_700_000_300, tv_nsec: 0),
        ], 0) == 0)

        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root])
        let initial = try index.search("recent-", limit: 1)
        #expect(initial.results.map(\.name) == ["recent-b.txt"])
        #expect(initial.results.first?.lastAccessDate == Date(timeIntervalSince1970: 1_700_000_200))
        let cursor = try #require(initial.next)
        let older = try #require(try index.search("recent-", after: cursor, limit: 1).results.first)
        #expect(older.name == "recent-a.txt")

        let openedAt = Date(timeIntervalSince1970: 1_700_010_000)
        try await index.recordOpen(older.id, at: openedAt)
        #expect(try index.search("recent-").results.map(\.name) == ["recent-a.txt", "recent-b.txt", "recent-folder"])
        try await index.rebuild()
        await index.stop()

        let restarted = FileIndex(database: fixture.database)
        try await restarted.start()
        let first = try #require(try restarted.search("recent-").results.first)
        #expect(first.id == older.id)
        #expect(first.lastAccessDate == openedAt)
    }

    @Test func testBlankSearchShowsPriorityFilesAcrossFoldersInRecentOrder() async throws {
        let fixture = try Fixture()
        let documents = try fixture.directory("documents")
        let nested = try fixture.directory("nested", under: documents)
        let downloads = try fixture.directory("downloads", under: fixture.base)
        for (folder, name, access) in [
            (documents, "older.txt", 1_700_000_100),
            (downloads, "middle.txt", 1_700_000_200),
            (nested, "recent.txt", 1_700_000_300),
            (nested, ".hidden.txt", 1_700_000_400),
            (fixture.root, "outside.txt", 1_700_000_500),
        ] {
            try fixture.write(name, in: folder)
            let path = folder.appendingPathComponent(name).path
            try #require(utimensat(AT_FDCWD, path, [
                timespec(tv_sec: access, tv_nsec: 0), timespec(tv_sec: 1_700_000_600, tv_nsec: 0),
            ], 0) == 0)
        }

        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [documents, downloads], diskRoots: [fixture.root])
        let priorities = [documents, nested, downloads]
        let first = try index.search("", priorityFoldersWhenEmpty: priorities, limit: 1)
        #expect(first.results.map(\.name) == ["recent.txt"])
        let cursor = try #require(first.next)
        let rest = try index.search("", priorityFoldersWhenEmpty: priorities, after: cursor)
        #expect(rest.results.map(\.name) == ["middle.txt", "older.txt"])
        #expect(rest.next == nil)
        #expect(try index.search(" \n", showHidden: true, priorityFoldersWhenEmpty: priorities).results.map(\.name)
            == [".hidden.txt", "recent.txt", "middle.txt", "older.txt"])
        #expect(try index.search("", priorityFoldersWhenEmpty: []).results.isEmpty)
        #expect(try index.search("outside", priorityFoldersWhenEmpty: priorities).results.map(\.name) == ["outside.txt"])
        #expect(try index.search("ext:txt", priorityFoldersWhenEmpty: priorities).results.first?.name == "outside.txt")
    }

    @Test func testQuickFiltersCombineWithSearchSyntaxAndPagination() async throws {
        let fixture = try Fixture()
        let priority = try fixture.directory("reports")
        let nested = try fixture.directory("nested", under: priority)
        try fixture.write("report-a.pdf", in: priority)
        try fixture.write("report-b.PDF", in: nested)
        try fixture.write("report-c.jpg", in: priority)
        try fixture.write("report-outside.pdf")
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root])

        let filter = SearchFilter(folders: [priority, nested], extensions: ["pdf"])
        let first = try index.search("report ext:pdf,jpg", filter: filter, limit: 1)
        let cursor = try #require(first.next)
        let second = try index.search("report ext:pdf,jpg", filter: filter, after: cursor)
        #expect(Set((first.results + second.results).map(\.name)) == ["report-a.pdf", "report-b.PDF"])
        #expect(second.next == nil)
        #expect(try index.search("report ext:jpg", filter: filter).results.isEmpty)
        #expect(try index.search("path:\(nested.path)", filter: filter).results.map(\.name) == ["report-b.PDF"])
        #expect(Set(try index.search("", priorityFoldersWhenEmpty: [priority], filter: SearchFilter(extensions: ["pdf"]))
            .results.map(\.name)) == ["report-a.pdf", "report-b.PDF", "report-outside.pdf"])
    }

    @Test func testCommonFolderModePreservesPausedDiskRootsAndManualFolders() async throws {
        let fixture = try Fixture()
        let priority = try fixture.directory("priority")
        let manual = try fixture.directory("manual", under: fixture.base)
        try fixture.write("mode-priority.txt", in: priority)
        try fixture.write("mode-manual.txt", in: manual)
        try fixture.write("mode-disk.txt")
        let full = FileIndex(database: fixture.database)
        try await full.start(defaultRoots: [priority], diskRoots: [fixture.root])
        try await full.addRoot(manual)
        let diskEntry = try #require(full.search("mode-disk.txt").results.first)
        await full.stop()

        let limited = FileIndex(database: fixture.database)
        try await limited.start(defaultRoots: [priority], diskRoots: [fixture.root], includeAutomaticDiskRoots: false)
        #expect(Set(try limited.search("mode-").results.map(\.name)) == ["mode-priority.txt", "mode-manual.txt"])
        try await limited.rebuild()
        #expect(try limited.search("mode-disk.txt").results.isEmpty)
        let supplemental = try fixture.directory("supplemental")
        try fixture.write("mode-supplemental.txt", in: supplemental)
        try await limited.addRoot(supplemental)
        #expect(try limited.search("mode-supplemental.txt").results.count == 1)
        await limited.stop()

        let resumed = FileIndex(database: fixture.database)
        try await resumed.start(defaultRoots: [priority], diskRoots: [fixture.root])
        #expect(try resumed.search("mode-disk.txt").results.first?.id == diskEntry.id)
    }

    @Test func testPathDiagnosisDistinguishesIndexedHiddenIgnoredAndMissingFiles() async throws {
        let fixture = try Fixture()
        let hidden = try fixture.directory(".hidden")
        let ignored = try fixture.directory("cache")
        let unindexed = try fixture.directory("other", under: fixture.base)
        for folder in [fixture.root, hidden, ignored, unindexed] { try fixture.write("probe.txt", in: folder) }

        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root], ignorePatterns: ["cache/"])
        #expect(try index.diagnosePath(fixture.root.appendingPathComponent("probe.txt")).status == .indexed)
        #expect(try index.diagnosePath(hidden.appendingPathComponent("probe.txt")).status == .hidden)
        #expect(try index.diagnosePath(ignored.appendingPathComponent("probe.txt")).status == .ignored("cache/"))
        let outside = unindexed.appendingPathComponent("probe.txt")
        let missingFromIndex = try index.diagnosePath(outside)
        #expect(missingFromIndex.status == .notIndexed)
        #expect(missingFromIndex.folderToIndex.path == (try canonicalPath(unindexed.path)))
        #expect(try index.diagnosePath(unindexed.appendingPathComponent("missing.txt")).status == .missing)

        let actualPath = try canonicalPath(fixture.root.appendingPathComponent("probe.txt").path)
        try await index.ignore([IndexIgnoreRule(path: actualPath, isDirectory: false)])
        #expect(try index.diagnosePath(URL(fileURLWithPath: actualPath)).status == .ignored(actualPath))

        try fixture.run("/bin/chmod", "000", hidden.path)
        defer { try? fixture.run("/bin/chmod", "700", hidden.path) }
        #expect(try index.diagnosePath(hidden).status == .accessDenied)
    }

    @Test func testOptInContentSearchIndexesTextAndPDFAndUpdatesWithFileChanges() async throws {
        let fixture = try Fixture()
        let folder = try fixture.directory("documents")
        let note = folder.appendingPathComponent("annual-note.md")
        try Data("年度预算审批通过\nRoadmap Approval".utf8).write(to: note)
        try Data("隐藏预算文档".utf8).write(to: folder.appendingPathComponent(".private.md"))
        try samplePDF().write(to: folder.appendingPathComponent("minutes.pdf"))
        try #require(utimensat(AT_FDCWD, note.path, [
            timespec(tv_sec: 1_700_000_100, tv_nsec: 0), timespec(tv_sec: 1_700_000_200, tv_nsec: 0),
        ], 0) == 0)
        let originalAccess = Date(timeIntervalSince1970: 1_700_000_100)
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root])
        #expect(try index.search("预算", searchContents: true).results.isEmpty)

        try await index.indexContents()
        #expect(try index.search("预算").results.isEmpty)
        #expect(try index.search("年度预算", searchContents: true).results.map(\.name) == ["annual-note.md"])
        #expect(try index.search("预算 path:\"\(folder.path)\" ext:md", searchContents: true).results.map(\.name) == ["annual-note.md"])
        #expect(try index.search("roadmap approval", searchContents: true).results.map(\.name) == ["annual-note.md"])
        #expect(try index.search("approved minutes ext:pdf", searchContents: true).results.map(\.name) == ["minutes.pdf"])
        #expect(try index.search("隐藏预算", showHidden: true, searchContents: true).results.isEmpty)
        try await index.indexContents(showHidden: true)
        #expect(try index.search("隐藏预算", showHidden: true, searchContents: true).results.map(\.name) == [".private.md"])
        #expect(try index.search("隐藏预算", searchContents: true).results.isEmpty)

        try await index.rebuild()
        #expect(try index.search("annual-note").results.first?.lastAccessDate == originalAccess)

        try fixture.run("/bin/sh", "-c", "printf '%s' \"$1\" > \"$2\"", "replace", "audited forecast", note.path)
        try await eventually("源文件改写后，旧正文应失效") {
            try index.search("年度预算", searchContents: true).results.isEmpty
        }
        try await index.indexContents()
        #expect(try index.search("audited forecast", searchContents: true).results.map(\.name) == ["annual-note.md"])

        try files.removeItem(at: note)
        try await index.rebuild()
        #expect(try index.search("audited forecast", searchContents: true).results.isEmpty)
        let store = try IndexStore(url: fixture.database)
        #expect(try !store.database.prepare("SELECT 1 FROM entry_contents WHERE body LIKE '%audited forecast%'").step())
    }

    @Test func testHiddenFlagsAndDescendantsCanBeShownButDSStoreIsAlwaysExcluded() async throws {
        let fixture = try Fixture()
        let dotFolder = try fixture.directory(".hidden-folder")
        let flaggedFolder = try fixture.directory("flagged-folder")
        try fixture.write("dot-probe.txt", in: dotFolder)
        try fixture.write("flagged-probe.txt", in: flaggedFolder)
        try fixture.write("finder-probe.txt")
        try fixture.write("visible-probe.txt")
        try fixture.write(".DS_Store")
        let finderFile = fixture.root.appendingPathComponent("finder-probe.txt").path
        let invisibleFinderInfo = "0000000000000000" + "4000" + String(repeating: "00", count: 22)
        try fixture.run("/usr/bin/xattr", "-wx", "com.apple.FinderInfo", invisibleFinderInfo, finderFile)
        try fixture.run("/usr/bin/chflags", "hidden", flaggedFolder.path)

        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root])
        #expect(try index.search("probe").results.map(\.name) == ["visible-probe.txt"])
        #expect(try index.search("probe", showHidden: true, ordering: SearchOrdering()).results.map(\.name) == [
            "dot-probe.txt", "finder-probe.txt", "flagged-probe.txt", "visible-probe.txt",
        ])
        #expect(try index.search(".DS_Store", showHidden: true).results.isEmpty)

        try fixture.run("/usr/bin/chflags", "nohidden", flaggedFolder.path)
        try await eventually("目录取消隐藏后，普通搜索应重新显示后代") {
            try index.search("flagged-probe").results.map(\.name) == ["flagged-probe.txt"]
        }
        try fixture.run("/usr/bin/xattr", "-d", "com.apple.FinderInfo", finderFile)
        // APFS retains UF_HIDDEN after removing the FinderInfo attribute.
        try fixture.run("/usr/bin/chflags", "nohidden", finderFile)
        try await eventually("清除 Finder 隐藏标记后，应恢复普通搜索") {
            try index.search("finder-probe").results.map(\.name) == ["finder-probe.txt"]
        }
    }

    @Test func testLegacyIndexDropsDSStoreAndRefreshesHiddenMetadata() async throws {
        let fixture = try Fixture()
        try fixture.write(".DS_Store")
        try fixture.write(".legacy-probe.txt")
        try FileManager.default.createDirectory(at: fixture.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            let legacy = try IndexStore(url: fixture.database)
            let id = try legacy.createRoot(canonicalPath(fixture.root.path))
            let rootEntry = try legacy.rootEntry(id)
            _ = try legacy.insert(DirectoryEntry(name: ".DS_Store", kind: .file, inode: 0, hidden: false),
                                  parent: rootEntry, root: id)
            try legacy.database.execute("""
                DROP TRIGGER entry_contents_invalidate;
                DROP INDEX entries_by_size;
                DROP INDEX entries_by_modified;
                DROP INDEX entries_by_accessed;
                ALTER TABLE entries DROP COLUMN size_bytes;
                ALTER TABLE entries DROP COLUMN modified_ms;
                ALTER TABLE entries DROP COLUMN accessed_ms;
                ALTER TABLE entries DROP COLUMN changed_ms;
                ALTER TABLE entries DROP COLUMN indexed_read_ms;
                ALTER TABLE entries DROP COLUMN hidden;
                """)
        }
        let index = FileIndex(database: fixture.database)
        try await index.start()
        #expect(try index.search("legacy-probe").results.isEmpty)
        let result = try #require(try index.search("legacy-probe", showHidden: true).results.first)
        #expect(result.name == ".legacy-probe.txt")
        #expect(result.sizeBytes == 0)
        #expect(result.modificationDate != nil)
        #expect(result.lastAccessDate != nil)
        let store = try IndexStore(url: fixture.database)
        #expect(try !store.database.prepare("SELECT 1 FROM entries WHERE name = '.DS_Store'").step())
    }

    @Test func testHomeLibraryVisibilityRefreshesSavedIndexAndLiveChanges() async throws {
        let fixture = try Fixture()
        let library = try fixture.directory("Library")
        let support = try fixture.directory("Application Support", under: library)
        let hidden = try fixture.directory(".hidden", under: library)
        let flagged = support.appendingPathComponent("flagged-library-probe.txt")
        try fixture.write("existing-library-probe.sql", in: support)
        try fixture.write("hidden-folder-library-probe.txt", in: hidden)
        try fixture.write("flagged-library-probe.txt", in: support)
        try fixture.run("/usr/bin/chflags", "hidden", library.path, flagged.path)

        let legacy = FileIndex(database: fixture.database, homeLibraryPath: "")
        try await legacy.start(defaultRoots: [fixture.root])
        #expect(try legacy.search("library-probe").results.isEmpty)
        let oldFile = try #require(try legacy.search("existing-library-probe", showHidden: true).results.first)
        await legacy.stop()

        let index = FileIndex(database: fixture.database, homeLibraryPath: try canonicalPath(library.path))
        try await index.start(defaultRoots: [fixture.root])
        #expect(try index.search("library-probe").results.map(\.id) == [oldFile.id])
        #expect(try index.search("library-probe", showHidden: true).results.count == 3)
        #expect(try index.search("Library").results.allSatisfy { $0.name != "Library" })

        let incoming = support.appendingPathComponent("new-library-probe.sql")
        try fixture.run("/usr/bin/touch", incoming.path)
        try await eventually("Library 下新增的普通文件应进入默认搜索结果") {
            try index.search("new-library-probe").results.map(\.name) == [incoming.lastPathComponent]
        }
        await index.stop()
    }

    @Test func testRelaunchReplaysChangesToPersistedIndex() async throws {
        let fixture = try Fixture()
        try fixture.write("before-restart.txt")
        do {
            let index = FileIndex(database: fixture.database)
            try await index.start()
            try await index.addRoot(fixture.root)
            let store = try IndexStore(url: fixture.database)
            try fixture.run("/usr/bin/touch", fixture.root.appendingPathComponent("checkpoint-marker.txt").path)
            try await eventually("普通事件应在索引事务中写入有效的检查点") {
                let root = try store.roots().first
                let indexed = try index.search("checkpoint-marker").results.count == 1
                return root?.volume != nil && (root?.event ?? 0) > 0 && indexed
            }
            await index.stop()
        }

        try fixture.run("/bin/rm", fixture.root.appendingPathComponent("before-restart.txt").path)
        try fixture.run("/usr/bin/touch", fixture.root.appendingPathComponent("after-restart.txt").path)
        let restarted = FileIndex(database: fixture.database)
        try await restarted.start()
        try await eventually("重新启动后应看到停机期间的新增和删除") {
            let names = try restarted.search("restart").results.map(\.name)
            return names == ["after-restart.txt"]
        }
    }

    @Test func testRelaunchReusesCompletedSnapshotWithoutAnEventCheckpoint() async throws {
        let fixture = try Fixture()
        try fixture.write("saved-snapshot.txt")
        let initial = FileIndex(database: fixture.database)
        try await initial.start(defaultRoots: [fixture.root])
        await initial.stop()
        let store = try IndexStore(url: fixture.database)
        let root = try #require(try store.roots().first)
        #expect(try store.savedScan(root.id)?.completedAt != nil)
        try store.updateRoot(root.id, volume: root.volume, inode: root.inode, event: nil, available: true, warning: nil)

        let progress = CapturedProgress()
        let restarted = FileIndex(database: fixture.database) { progress.append($0.progress) }
        try await restarted.start()
        #expect(try restarted.search("saved-snapshot").results.map(\.name) == ["saved-snapshot.txt"])
        #expect(progress.records.contains { $0.completedScopes == 1 })
        #expect(progress.records.allSatisfy { $0.scannedItems == 0 })
    }

    @Test func testRelaunchResumesOnlyPendingDirectories() async throws {
        let fixture = try Fixture()
        try fixture.write("saved-at-root.txt")
        let child = try fixture.directory("nested")
        try fixture.write("still-to-scan.txt", in: child)
        let path = try canonicalPath(fixture.root.path)
        let location = try RootLocation(path: path)
        let events = try VolumeEvents(location: location)
        let rootID: Int64

        do {
            try files.createDirectory(at: fixture.database.deletingLastPathComponent(), withIntermediateDirectories: true)
            let store = try IndexStore(url: fixture.database)
            try store.prepareExclusions([])
            rootID = try store.createRoot(path)
            let initial = IndexedDirectory(id: try store.rootEntry(rootID), path: path, recursive: true, hidden: false)
            let scanner = DirectoryReconciler(store: store, root: rootID, location: location, excluded: "",
                                              ignored: [], configuration: IndexExclusions())
            try store.database.transaction {
                try store.beginScan(rootID, at: initial, searchable: true)
                let result = try scanner.reconcileDirectory(initial)
                try store.enqueueDirectories(result.children, in: rootID)
                try store.consumeDirectory(initial.id)
                try store.updateRoot(rootID, volume: events.identity, inode: location.inode,
                                     event: events.lastID > 0 ? events.lastID : nil, available: true, warning: nil)
            }
        }

        let progress = CapturedProgress()
        let restarted = FileIndex(database: fixture.database) { progress.append($0.progress) }
        #expect(try restarted.search("saved-at-root").results.count == 1)
        #expect(try restarted.search("still-to-scan").results.isEmpty)
        try await restarted.start()
        #expect(try restarted.search("still-to-scan").results.count == 1)
        #expect(progress.records.last?.scannedItems == 1)
        let store = try IndexStore(url: fixture.database)
        #expect(try store.pendingDirectoryCount(in: rootID) == 0)
        #expect(try store.savedScan(rootID)?.completedAt != nil)
    }

    @Test func testDirectoryNameRuleAppliesAtAnyDepthAndToLiveUpdates() async throws {
        let fixture = try Fixture()
        let app = try fixture.directory("project")
        let packages = try fixture.directory("node_modules", under: app)
        let top = try fixture.directory("node_modules")
        let other = try fixture.directory("other")
        try fixture.write("dependency-marker.txt", in: packages)
        try fixture.write("top-dependency-marker.txt", in: top)
        try fixture.write("node_modules", in: other)

        let before = FileIndex(database: fixture.database)
        try await before.start(defaultRoots: [fixture.root])
        #expect(try before.search("dependency-marker").results.count == 2)
        await before.stop()

        let progress = CapturedProgress()
        let after = FileIndex(database: fixture.database) { progress.append($0.progress) }
        try await after.start(defaultRoots: [fixture.root], ignoredDirectoryNames: ["node_modules"])
        #expect(progress.records.allSatisfy { $0.scannedItems == 0 })
        #expect(try after.search("dependency-marker").results.isEmpty)
        let names = try after.search("node_modules").results
        #expect(names.count == 1)
        #expect(names.first?.kind == .file)
        await #expect(throws: IndexFailure.self) { try await after.indexFolder(packages) }

        let liveDirectory = other.appendingPathComponent("node_modules")
        try fixture.run("/bin/rm", liveDirectory.path)
        try fixture.run("/bin/mkdir", liveDirectory.path)
        try fixture.run("/usr/bin/touch", liveDirectory.appendingPathComponent("live-probe.txt").path,
                        other.appendingPathComponent("visible-probe.txt").path)
        try await eventually("替换后的同名目录及其后代不应出现在实时索引") {
            try after.search("node_modules").results.isEmpty && after.search("visible-probe").results.count == 1
        }
        #expect(try after.search("live-probe").results.isEmpty)
        await after.stop()
        let restored = FileIndex(database: fixture.database)
        try await restored.start(defaultRoots: [fixture.root])
        #expect(try restored.search("live-probe").results.count == 1)

        let oldConfig = fixture.base.appendingPathComponent("index-config.json")
        try Data(#"{"indexWholeDisk":false,"priorityFolders":[],"ignoredPaths":[]}"#.utf8).write(to: oldConfig)
        let legacy = try IndexConfiguration.load(at: oldConfig)
        #expect(legacy.ignorePatterns == ["node_modules/", "site-packages/", ".venv/"])
        #expect(legacy.maintenanceIntervalSeconds == 300)
        #expect(legacy.incrementalScanIntervalSeconds == 60)
    }

    @Test func testLegacyConfigurationMigratesAllThreeFields() throws {
        let fixture = try Fixture()
        let url = fixture.base.appendingPathComponent("index-config.json")
        let mixed = Data(#"{"indexWholeDisk":false,"priorityFolders":[],"ignoredPaths":["~/Downloads/cache","node_modules",".venv","/private/tmp/scratch.*"],"ignoredDirectoryNames":["node_modules","DerivedData"],"ignoredFolderPaths":["~/Archive [old]* "],"unrelated":7}"#.utf8)
        try mixed.write(to: url)
        let configuration = try IndexConfiguration.load(at: url)
        #expect(configuration.ignorePatterns == [
            "~/Downloads/cache", "/private/tmp/scratch.*", "node_modules/", "DerivedData/", ".venv/",
            #"~/Archive \[old]\* /"#,
        ])
        let migrated = try Data(contentsOf: url)
        let object = try #require(JSONSerialization.jsonObject(with: migrated) as? [String: Any])
        #expect(object["unrelated"] as? Int == 7)
        #expect(IndexConfiguration.legacyFieldNames.allSatisfy { object[$0] == nil })
        #expect(try IndexConfiguration.load(at: url).ignorePatterns == configuration.ignorePatterns)
        #expect(try Data(contentsOf: url) == migrated)

        let relative = Data(#"{"indexWholeDisk":false,"priorityFolders":[],"ignoredPaths":["folder/nested"]}"#.utf8)
        try relative.write(to: url)
        #expect(throws: IndexFailure.self) { try IndexConfiguration.load(at: url) }
    }

    @Test func testOrderedIgnorePatternsReconcileSavedIndex() async throws {
        let fixture = try Fixture()
        let scope = try fixture.directory("scope")
        let cache = try fixture.directory("cache", under: scope)
        let nested = try fixture.directory("nested", under: cache)
        try fixture.write("drop-probe.log", in: cache)
        try fixture.write("keep-probe.log", in: nested)
        let packages = try fixture.directory("node_modules")
        try fixture.write("dependency-probe.log", in: packages)
        let path = try canonicalPath(cache.path)
        let all = IgnorePattern.literal(path, directory: false) + "/**"
        let keepDirectory = "!" + IgnorePattern.literal(path, directory: false) + "/**/"
        let keepFile = "!" + IgnorePattern.literal(path, directory: false) + "/**/keep-probe.log"
        let configURL = fixture.base.appendingPathComponent("index-config.json")
        func writeRules(_ patterns: [String]) throws {
            let config: [String: Any] = ["indexWholeDisk": false, "priorityFolders": [], "ignorePatterns": patterns]
            try JSONSerialization.data(withJSONObject: config).write(to: configURL, options: .atomic)
        }

        try writeRules([all, keepDirectory, keepFile])
        let first = FileIndex(database: fixture.database, configuration: configURL)
        try await first.start(defaultRoots: [fixture.root])
        #expect(Set(try first.search("probe.log").results.map(\.name)) == ["keep-probe.log", "dependency-probe.log"])
        await first.stop()

        try writeRules([all, keepDirectory, keepFile, "node_modules/"])
        let progress = CapturedProgress()
        let second = FileIndex(database: fixture.database, configuration: configURL) { progress.append($0.progress) }
        try await second.start(defaultRoots: [fixture.root])
        #expect(progress.records.allSatisfy { $0.scannedItems == 0 })
        #expect(try second.search("probe.log").results.map(\.name) == ["keep-probe.log"])
        await second.stop()

        try writeRules([keepDirectory, keepFile, all, "node_modules/"])
        let third = FileIndex(database: fixture.database, configuration: configURL)
        try await third.start(defaultRoots: [fixture.root])
        #expect(try third.search("probe.log").results.isEmpty)
        await third.stop()
    }

    @Test func testUnreadableDirectoryHidesCachedDescendantsAndCanRecover() async throws {
        let fixture = try Fixture()
        let protectedFolder = try fixture.directory("protected")
        try fixture.write("permissions-probe.txt", in: protectedFolder)
        let index = FileIndex(database: fixture.database)
        try await index.start()
        try await index.addRoot(fixture.root)
        #expect(try index.search("permissions-probe").results.count == 1)

        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: protectedFolder.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: protectedFolder.path) }
        try await index.rebuild()
        #expect(try index.search("permissions-probe").results.isEmpty)
        let store = try IndexStore(url: fixture.database)
        let saved = try store.database.prepare("SELECT count(*) FROM entries WHERE name = 'permissions-probe.txt'")
        #expect(try saved.step())
        #expect(saved.integer(0) == 1)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: protectedFolder.path)
        try await index.rebuild()
        #expect(try index.search("permissions-probe").results.count == 1)
    }

    @Test func testRootRemovalAndSearchCancellation() async throws {
        let fixture = try Fixture()
        try fixture.write("removal-probe.txt")
        let index = FileIndex(database: fixture.database)
        try await index.start()
        try await index.addRoot(fixture.root)

        let token = SearchCancellation()
        token.cancel()
        #expect(throws: CancellationError.self) {
            try index.search("probe", cancellation: token)
        }

        let store = try IndexStore(url: fixture.database)
        let id = try #require(try store.roots().first?.id)
        try await index.removeRoot(id)
        #expect(try index.search("removal-probe").results.isEmpty)
        #expect(try store.roots().isEmpty)
    }

    @Test func testDefaultsKeepExistingScopesAndRespectRemovalOnRestart() async throws {
        let fixture = try Fixture()
        let custom = try fixture.directory("custom")
        let independent = try fixture.directory("independent", under: fixture.base)
        try fixture.write("custom-probe.txt", in: custom)
        try fixture.write("default-probe.txt")
        try fixture.write("independent-probe.txt", in: independent)

        let previous = FileIndex(database: fixture.database)
        try await previous.start()
        try await previous.addRoot(custom)
        await previous.stop()

        let defaults = [fixture.root, independent, fixture.root, fixture.base.appendingPathComponent("missing")]
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: defaults)
        let store = try IndexStore(url: fixture.database)
        #expect(try store.roots().count == 3)
        #expect(try index.search("probe", ordering: SearchOrdering()).results.map(\.name) == [
            "custom-probe.txt", "default-probe.txt", "independent-probe.txt",
        ])
        #expect(try index.search("path:\"\(custom.path)\" probe").results.map(\.name) == ["custom-probe.txt"])

        let rootPath = try canonicalPath(fixture.root.path)
        let seeded = try #require(try store.roots().first(where: { $0.path == rootPath }))
        try await index.removeRoot(seeded.id)
        #expect(try index.search("probe", ordering: SearchOrdering()).results.map(\.name) == ["custom-probe.txt", "independent-probe.txt"])
        await index.stop()

        let restarted = FileIndex(database: fixture.database)
        try await restarted.start(defaultRoots: defaults)
        #expect(try store.roots().count == 2)
        #expect(try restarted.search("probe", ordering: SearchOrdering()).results.map(\.name) == ["custom-probe.txt", "independent-probe.txt"])
    }

    @Test func testSelectedFolderAndAllIndexScopesReportProgress() async throws {
        let fixture = try Fixture()
        let selected = try fixture.directory("selected")
        let sibling = try fixture.directory("sibling")
        let otherRoot = try fixture.directory("independent", under: fixture.base)
        let progress = CapturedProgress()
        let index = FileIndex(database: fixture.database) { progress.append($0.progress) }
        try await index.start(defaultRoots: [fixture.root, otherRoot])
        #expect(progress.records.contains { $0.completedUnits == 0 && $0.discoveredUnits == 2 })
        #expect(progress.records.contains {
            $0.completedScopes == 2 && $0.completedUnits == 4 && $0.discoveredUnits == 4
        })

        try fixture.write("selected-probe.txt", in: selected)
        try fixture.write("sibling-probe.txt", in: sibling)
        try fixture.write("independent-probe.txt", in: otherRoot)
        try await index.indexFolder(selected)
        #expect(try index.search("selected-probe").results.map(\.name) == ["selected-probe.txt"])
        #expect(progress.records.contains {
            $0.totalScopes == 1 && $0.scannedItems == 1 && $0.completedUnits == 1 && $0.discoveredUnits == 1
        })
        let store = try IndexStore(url: fixture.database)
        #expect(try store.roots().count == 2)

        try await index.rebuild()
        #expect(Set(try index.search("probe").results.map(\.name)) == [
            "selected-probe.txt", "sibling-probe.txt", "independent-probe.txt",
        ])
        #expect(progress.records.contains {
            $0.completedScopes == 2 && $0.scannedItems == 5 && $0.completedUnits == 4 && $0.discoveredUnits == 4
        })

        let additional = try fixture.directory("additional", under: fixture.base)
        try fixture.write("added-scope.txt", in: additional)
        try await index.indexFolder(additional)
        #expect(try index.search("added-scope").results.count == 1)
        #expect(try store.roots().count == 3)
    }

    @Test func testIgnoreRulesExcludePathsFromSearchAndSurviveRestart() async throws {
        let fixture = try Fixture()
        let folder = try fixture.directory("ignore-folder")
        let deep = try fixture.directory("nested", under: folder)
        let sibling = try fixture.directory("ignore-folder-keep")
        let exactFile = fixture.root.appendingPathComponent("rule-file.txt")
        let nestedFile = deep.appendingPathComponent("rule-nested.txt")
        try Data("Unique ignored body".utf8).write(to: exactFile)
        try Data("Unique ignored body".utf8).write(to: nestedFile)
        try fixture.write("rule-file.txt", in: sibling)
        let fileRule = IndexIgnoreRule(path: try canonicalPath(exactFile.path), isDirectory: false)
        let folderRule = IndexIgnoreRule(path: try canonicalPath(folder.path), isDirectory: true)
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root, deep])
        try await index.indexContents()
        #expect(try index.search("unique ignored body", searchContents: true).results.count == 2)

        try await index.ignore([fileRule, folderRule])
        #expect(try index.search("rule-").results.map(\.folder) == [try canonicalPath(sibling.path)])
        #expect(try index.search("unique ignored body", searchContents: true).results.isEmpty)
        #expect(files.fileExists(atPath: exactFile.path))
        #expect(files.fileExists(atPath: nestedFile.path))
        await #expect(throws: IndexFailure.self) { try await index.indexFolder(deep) }

        try fixture.run("/usr/bin/touch", deep.appendingPathComponent("rule-new-nested.txt").path,
                        sibling.appendingPathComponent("rule-new-sibling.txt").path)
        try await eventually("The sibling updates without exposing ignored descendants") {
            try index.search("rule-new").results.map(\.name) == ["rule-new-sibling.txt"]
        }
        try await index.rebuild()
        #expect(try index.search("ignore-folder", ordering: SearchOrdering()).results.map(\.name) == ["ignore-folder-keep"])
        await index.stop()

        let restarted = FileIndex(database: fixture.database)
        try await restarted.start(defaultRoots: [fixture.root, deep])
        let store = try IndexStore(url: fixture.database)
        #expect(Set(try store.ignoreRules()) == [fileRule, folderRule])
        #expect(try restarted.search("rule-").results.count == 2)
        try await restarted.removeIgnore(folderRule)
        #expect(Set(try restarted.search("rule-").results.map(\.name)) ==
            ["rule-file.txt", "rule-nested.txt", "rule-new-nested.txt", "rule-new-sibling.txt"])
        #expect(try restarted.search("rule-").results.count == 4)
        try await restarted.removeIgnore(fileRule)
        #expect(try restarted.search("rule-").results.count == 5)
        #expect(try store.ignoreRules().isEmpty)
    }

    @Test func testFolderIgnoreUpdatesConfigurationAndSearchTogether() async throws {
        let fixture = try Fixture()
        let folder = try fixture.directory("folder [literal]*")
        let sibling = try fixture.directory("another-folder")
        try Data("Unique config body".utf8).write(to: folder.appendingPathComponent("config-probe.txt"))
        try fixture.write("config-probe.txt", in: sibling)
        let config = fixture.base.appendingPathComponent("index-config.json")
        let original = Data(#"{"indexWholeDisk":false,"priorityFolders":[],"ignoredPaths":["~/Downloads/cache"],"other":{"value":true}}"#.utf8)
        try original.write(to: config)
        let index = FileIndex(database: fixture.database, configuration: config)
        try await index.start(defaultRoots: [fixture.root])
        try await index.indexContents()
        #expect(try index.search("config-probe").results.count == 2)

        let rule = IndexIgnoreRule(path: try canonicalPath(folder.path), isDirectory: true)
        try await index.ignore([rule])
        try await index.ignore([rule])
        let savedPattern = IgnorePattern.literal(rule.path, directory: true)
        let configured = try IndexConfiguration.load(at: config).ignorePatterns
        #expect(configured.filter { $0 == savedPattern }.count == 1)
        #expect(configured.contains("~/Downloads/cache"))
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any]
        #expect((object?["other"] as? [String: Bool])?["value"] == true)
        #expect(try index.search("config-probe").results.map(\.folder) == [try canonicalPath(sibling.path)])
        #expect(try index.search("unique config body", searchContents: true).results.isEmpty)
        #expect(files.fileExists(atPath: folder.appendingPathComponent("config-probe.txt").path))

        try await index.removeIgnore(rule)
        #expect(try !IndexConfiguration.load(at: config).ignorePatterns.contains(savedPattern))
        #expect(try index.search("config-probe").results.count == 2)
        try Data("invalid JSON".utf8).write(to: config)
        await #expect(throws: IndexFailure.self) { try await index.ignore([rule]) }
        #expect(try index.search("config-probe").results.count == 2)
    }

    @Test func testIgnoreCanCommitWhileAFullScanIsRunning() async throws {
        for ignoreRoot in [false, true] {
            let fixture = try Fixture()
            let folder = try fixture.directory("skip")
            try fixture.write("ignore-during-scan.txt", in: folder)
            try fixture.write("keep-during-scan.txt")
            for number in 0..<140 { try fixture.directory("branch-\(number)") }
            let config = fixture.base.appendingPathComponent("index-config.json")
            try Data(#"{"indexWholeDisk":false,"priorityFolders":[],"ignoredPaths":[]}"#.utf8).write(to: config)
            let rootPath = try canonicalPath(fixture.root.path)
            let rule = IndexIgnoreRule(path: try canonicalPath((ignoreRoot ? fixture.root : folder).path), isDirectory: true)
            let probe = IgnoreDuringScanProbe()
            let index = FileIndex(database: fixture.database, configuration: config) {
                probe.record($0, rootPath: rootPath, rule: rule)
            }

            let scanning = Task.detached { try await index.start(defaultRoots: [fixture.root]) }
            defer { probe.resume() }
            try await eventually("扫描应该先到达首个保存点") { probe.isPaused }
            async let ignoring: Void = index.ignore([rule])
            try await Task.sleep(for: .milliseconds(50))
            probe.resume()
            try await ignoring
            try await scanning.value

            #expect(probe.appliedDuringScan)
            #expect(try IndexConfiguration.load(at: config).ignorePatterns.contains(IgnorePattern.literal(rule.path, directory: true)))
            #expect(try index.search("ignore-during-scan").results.isEmpty)
            #expect(try index.indexInventory().fileCount == (ignoreRoot ? 0 : 1))
            if ignoreRoot {
                let store = try IndexStore(url: fixture.database)
                #expect(try store.roots().map(\.available) == [false])
            }
        }
    }

    @Test func testMigrationMirrorsOldFolderRulesAndHonorsLaterTextEdits() async throws {
        let fixture = try Fixture()
        let folder = try fixture.directory("legacy-ignored")
        try fixture.write("legacy-config-probe.txt", in: folder)
        let config = fixture.base.appendingPathComponent("index-config.json")
        let original = Data(#"{"indexWholeDisk":false,"priorityFolders":[],"ignoredPaths":[]}"#.utf8)
        try original.write(to: config)

        let oldIndex = FileIndex(database: fixture.database)
        try await oldIndex.start(defaultRoots: [fixture.root])
        let rule = IndexIgnoreRule(path: try canonicalPath(folder.path), isDirectory: true)
        try await oldIndex.ignore([rule])
        await oldIndex.stop()

        let migrated = FileIndex(database: fixture.database, configuration: config)
        try await migrated.start()
        #expect(try IndexConfiguration.load(at: config).ignorePatterns.contains(IgnorePattern.literal(rule.path, directory: true)))
        #expect(try migrated.search("legacy-config-probe").results.isEmpty)
        await migrated.stop()

        try original.write(to: config, options: [.atomic])
        let restarted = FileIndex(database: fixture.database, configuration: config)
        try await restarted.start()
        #expect(try restarted.search("legacy-config-probe").results.count == 1)
        #expect(try IndexConfiguration.load(at: config).ignorePatterns == ["node_modules/", "site-packages/", ".venv/"])
    }

    @Test func testIgnoredRootRecoversButRetainsChildRule() async throws {
        let fixture = try Fixture()
        let child = try fixture.directory("ignore-this")
        try fixture.write("root-probe-child.txt", in: child)
        try fixture.write("root-probe-sibling.txt")
        let rootRule = IndexIgnoreRule(path: try canonicalPath(fixture.root.path), isDirectory: true)
        let childRule = IndexIgnoreRule(path: try canonicalPath(child.path), isDirectory: true)
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root])
        try await index.ignore([childRule, rootRule])
        #expect(try index.search("root-probe").results.isEmpty)
        let store = try IndexStore(url: fixture.database)
        #expect(try store.roots().map(\.available) == [false])

        try await index.removeIgnore(rootRule)
        #expect(try index.search("root-probe").results.map(\.name) == ["root-probe-sibling.txt"])
        #expect(try store.roots().map(\.available) == [true])
        try await index.removeIgnore(childRule)
        #expect(try index.search("root-probe").results.count == 2)
    }

    @Test func testTrashedResultsRemoveDirectoryDescendantsAndKeepRestoredPaths() async throws {
        let fixture = try Fixture()
        let folder = try fixture.directory("trash-folder")
        try fixture.write("trash-child.txt", in: folder)
        try fixture.write("trash-regular.txt")
        try fixture.write("trash-restored.txt")
        let index = FileIndex(database: fixture.database)
        try await index.start(defaultRoots: [fixture.root])
        let targets = try index.search("trash-").results.filter { $0.name != "trash-child.txt" }
        #expect(targets.count == 3)

        try files.removeItem(at: folder)
        try files.removeItem(at: fixture.root.appendingPathComponent("trash-regular.txt"))
        try await index.removeTrashedResults(targets)
        #expect(try index.search("trash-").results.map(\.name) == ["trash-restored.txt"])
        try await index.removeTrashedResults(targets)
        #expect(try index.search("trash-").results.map(\.name) == ["trash-restored.txt"])
    }

    private func eventually(
        _ message: String, timeout: TimeInterval = 10, condition: () throws -> Bool,
        location: SourceLocation = #_sourceLocation
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        Issue.record(Comment(rawValue: message), sourceLocation: location)
    }

    private func samplePDF() -> Data {
        let stream = "BT /F1 14 Tf 40 100 Td (Approved minutes) Tj ET"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 180] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream",
        ]
        var pdf = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(pdf.utf8.count)
            pdf.append("\(index + 1) 0 obj\n\(object)\nendobj\n")
        }
        let start = pdf.utf8.count
        let count = offsets.count + 1
        pdf.append("xref\n0 \(count)\n0000000000 65535 f \n")
        for offset in offsets { pdf.append(String(format: "%010d 00000 n \n", offset)) }
        pdf.append("trailer\n<< /Size \(count) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n")
        return Data(pdf.utf8)
    }
}

private final class CapturedProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [IndexProgress] = []

    var records: [IndexProgress] { lock.withLock { values } }

    func append(_ progress: IndexProgress?) {
        if let progress { lock.withLock { values.append(progress) } }
    }
}

private final class CapturedFileActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String]?

    var latest: [String]? { lock.withLock { paths } }

    func append(_ value: [String]) {
        lock.withLock { paths = value }
    }
}

private final class IgnoreDuringScanProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var paused = false
    private var applied = false

    var isPaused: Bool { lock.withLock { paused } }
    var appliedDuringScan: Bool { lock.withLock { applied } }

    func record(_ update: IndexUpdate, rootPath: String, rule: IndexIgnoreRule) {
        let pause = lock.withLock {
            if let progress = update.progress, progress.completedScopes < progress.totalScopes,
               update.ignoreRules.contains(rule) {
                applied = true
            }
            guard !paused, update.workingPath == rootPath else { return false }
            paused = true
            return true
        }
        if pause { _ = gate.wait(timeout: .now() + 3) }
    }

    func resume() { gate.signal() }
}

private final class Fixture {
    let base: URL
    let root: URL
    let database: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("filelens-test-\(UUID())")
        root = base.appendingPathComponent("indexed")
        database = base.appendingPathComponent("support/index.sqlite")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    @discardableResult
    func directory(_ name: String, under parent: URL? = nil) throws -> URL {
        let directory = (parent ?? root).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func write(_ name: String, in directory: URL? = nil) throws {
        try Data().write(to: (directory ?? root).appendingPathComponent(name))
    }

    func run(_ executable: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
