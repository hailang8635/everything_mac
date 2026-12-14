---
title: "everything_mac 技术设计"
type: synthesis
tags: [macos, 文件搜索, 技术设计]
sources: []
last_updated: 2026-12-14
---

# everything_mac 技术设计

本文面向维护者，依据当前工作区的源码及 0.2.0 打包配置。everything_mac 是一个本地 macOS 文件搜索应用，支持按名称、路径、扩展名和正文查询。最低系统版本为 macOS 14。文件名索引默认覆盖可读取的本机 APFS 数据范围，正文索引由用户手动启动。

## 架构

```mermaid
flowchart LR
    UI["SwiftUI / AppKit"] --> Model["SearchModel"]
    Model --> Reader["SearchReader"]
    Model --> Index["FileIndex 串行写入队列"]
    Monitor["FSEvents"] --> Index
    Index --> Scanner["C / Swift 文件系统扫描"]
    Index --> Content["PDFKit 与文本提取"]
    Index --> DB[("SQLite WAL")]
    Reader --> DB
    Index --> Log["本地 JSONL 索引日志"]
```

- **界面**由 SwiftUI 表格、菜单栏和进度窗口组成。AppKit 负责目录选择、Finder 操作和废纸篓。Quick Look 提供预览，Carbon 注册全局搜索快捷键。
- **写入**由 `FileIndex` 串行调度。同一数据库通过文件锁限制为一个写入进程。SQLite 使用 WAL，搜索走只读连接及独立读事务。
- **扫描**由 C 层的 `getattrlistbulk` 批量读取目录条目和元数据，必要时回退到逐条枚举。应用按本机 APFS 卷限制遍历范围。符号链接作为条目保存，扫描器不会递归进入链接目标。
- **查询**由 `SearchReader` 解析名称词、路径和扩展名，生成参数化查询。按条件使用 FTS5 三元组缩小候选集，再用子串条件校验。可用的索引或查询词长度不满足三元组条件时，使用子串查询。

## 索引范围与调度

启动时先读取 `index-config.json`。自动范围来自本机可写 APFS Data 卷，受忽略规则和系统访问权限约束。优先目录按配置顺序处理，随后处理其余索引根，同一目录树采用深度遍历。已有索引会优先恢复可用快照，父范围覆盖子范围后由父范围承接查询，减少重复结果。

1. **首次扫描或手动重建**。目录任务保存在 `pending_directories`。单个事务最多处理 128 个目录，并在目录之间检查约 2 秒的批次预算。目录条目和待办队列在同一事务提交。重启后可复用已完成快照并续跑未完成任务。
2. **增量更新**。FSEvents 按卷监听文件变更。同一根目录内的事件按受影响目录合并，按 folderIntervals 最长路径匹配，未匹配时使用全局间隔。每批重读涉及的目录并校正新增、修改、移动和删除。同一根目录的慢批次仍待处理时暂缓推进事件检查点，最后一批与检查点一同提交。事件历史丢失、根目录变化或监听失效时，由恢复逻辑重新校验。
3. **后台维护**。默认每 300 秒检查不可用根目录、监听状态和待恢复范围。实际重试取决于根目录状态和冷却时间。
4. **正文索引**。用户可手工处理全部可用索引范围或指定文件夹。程序按批提取 UTF-8、带 BOM 的 UTF-16 文本及 PDF 文字层，支持多种源码扩展名。文本最大 8 MiB，PDF 文件最大 64 MiB，提取文本最多 8 MiB。正文提交前复核文件身份、大小及时间戳。修改或删除文件时，SQLite 触发器使旧正文失效，下一次手动正文任务可重新提取。

## 存储与查询

- `roots` 存储根目录、卷身份、事件检查点和可用状态。`entries` 按父条目关联文件树，并保存类型、大小、隐藏状态及时间元数据。`folder_paths` 支持路径片段检索。
- `entry_names` 和 `entry_body_fts` 支持文件名及正文三元组检索。`entry_contents` 保存本地提取的正文和处理状态。锁文件、SQLite 主库及其 WAL、SHM 文件都在应用数据目录内。
- 搜索框留空时，仅列出高优先目录里的文件，初始按最近访问时间倒序。用户可以改按名称、大小、修改时间或最近访问排序。结果分页使用排序值和条目 ID 作为游标。
- 目录读取失败时，保留已有记录并标记不可用，查询屏蔽该目录及其后代。搜索区默认隐藏带隐藏标志的条目。当前用户的 `~/Library` 保留自身隐藏状态，其隐藏标记不传给普通子项。`.DS_Store` 文件在扫描时直接跳过。
- 后台界面刷新默认合并至约 500 毫秒，索引无实际变化时跳过结果刷新。刷新尽量保留已经加载的结果范围和仍匹配的选中项。

## 配置与日志

运行配置和索引默认位于 `~/Library/Application Support/everything_mac/`。数据库文件名为 `search.sqlite3`。首次启动从包内模板生成 `index-config.json`。若只有旧的 `FileLens` 数据目录，迁移会同时移动配置、SQLite 和日志目录。

- `priorityFolders` 控制优先扫描顺序及空搜索结果的范围。`indexWholeDisk` 控制是否自动加入本机磁盘范围。
- `ignoredPaths` 用于绝对路径、`~/` 路径和单层通配模式。`ignoredFolderPaths` 用于精确目录路径及其后代。`ignoredDirectoryNames` 按目录名跨层级匹配。右键忽略目录时，应用更新配置、移除索引子树并刷新结果。
- `incrementalScanIntervalSeconds` 和 `maintenanceIntervalSeconds` 分别控制增量批次和健康检查。默认值为 60、300 秒。
- `index-logs/` 保存 JSONL。文件扫描和正文任务各自生成日志，增量日志按 UTC 日期追加。每行保存一个文件路径，正文仍存放在本地索引库。增量日志只记已写入索引的文件，日志写入发生在索引事务提交之后。

## 构建与权限

Swift Package Manager 产出 Release 可执行文件。`scripts/build-app.sh` 创建应用包，从 `Packaging/everything_mac.png` 生成 ICNS，并复制 Info.plist 和默认配置。当前脚本使用临时签名。重新编译后签名可能变化，系统可能要求为新包重新授权。 [Apple 代码签名说明](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)

完全磁盘访问由 macOS 设置授权。微信、WPS 等其他应用的容器还受系统应用数据访问策略约束。索引器保留具体路径和原始系统错误，以便区分不可访问、忽略规则和查询过滤。 [Apple 应用容器保护说明](https://developer.apple.com/documentation/xcode/protecting-local-app-data-using-containers)

## 0.2.0 查询与结果

- SearchReader 对普通词沿用 FTS5 及子串校验。AdvancedQuery 编译组合条件，绑定参数，按 Europe/Rome 计算相对日期区间。路径排序使用完整折叠路径与条目 ID 作为游标。
- SearchRequest 统一桌面和 emac 的查询选项。SearchExport 在读事务中遍历所有匹配项，临时文件成功写完后才替换目标。DuplicateFinder 按大小分组后分块 SHA-256，去除同设备同 inode 的重复引用。
- SearchLibrary 将自定义书签和用户选择开启的历史保存在本机偏好设置。ResultViews 按需请求缩略图，预览栏用 QLPreviewView。
- 显式选择的共享记录来源摘要，ShareSnapshot 在后台读取完整元数据快照，校验挂载身份后由写队列合并。默认 300 秒轮询。实际共享协议兼容性见 [[docs/sdd/iterations/main/search-upgrade/04-validate|本次验证]]。

## 知识冲突

0.1.30 的目录选择仅支持本机 APFS，新版增设独立的网络共享入口。旧配置三组忽略字段迁移为 ignorePatterns。原有 60 秒全局批次仍是回退值，默认常用目录使用更短间隔。

## 源码入口

- 启动、热键和菜单见 [EverythingMacApp.swift](../../Sources/everything_mac/EverythingMacApp.swift)，查询状态见 [SearchModel.swift](../../Sources/everything_mac/SearchModel.swift)。
- 扫描与事件调度见 [FileIndex.swift](../../Sources/FileSearchCore/FileIndex.swift)、[DirectoryScan.c](../../Sources/CDirectoryScan/DirectoryScan.c) 和 [FileEvents.swift](../../Sources/FileSearchCore/FileEvents.swift)。
- SQLite 查询与正文见 [SearchReader.swift](../../Sources/FileSearchCore/SearchReader.swift) 和 [ContentIndex.swift](../../Sources/FileSearchCore/ContentIndex.swift)。
- 构建入口见 [build-app.sh](../../scripts/build-app.sh)，回归用例见 [FileIndexTests.swift](../../Tests/FileSearchCoreTests/FileIndexTests.swift)。

## 关联连接

- [[everything_mac 使用说明]]
- [[index|项目文档索引]]
