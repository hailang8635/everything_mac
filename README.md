---
title: "everything_mac 使用说明"
type: synthesis
tags: [macos, 文件搜索, 使用说明]
sources: []
last_updated: 2026-12-09
---

# everything_mac 使用说明

适用于 everything_mac 0.1.30，系统要求 macOS 14 或更高版本。首次使用先建文件名索引，平时直接搜索即可。

## 安装和首次索引

1. 将 `everything_mac.app` 放入「应用程序」，从该位置启动。更新时先��� **⌘Q** 退出旧版，再替换应用。
2. 在应用里点 **打开系统设置**，在 **隐私与安全性 → 完全磁盘访问权限** 中添加或开启实际启动的那份应用。退出并重新打开应用，按界面提示点 **开始索引**。只搜索普通目录时，可以先建立所需目录的索引，遇到系统提示再按需授权。 [Apple 隐私与安全设置说明](https://support.apple.com/zh-cn/guide/mac-help/mchl211c911f/mac)
3. 应用先处理桌面、文稿、下载、音乐、图片、影片、微信、WPS、Navicat 等默认优先目录，再扫描配置允许的其他本机目录。打开 **索引 → 索引进度…** 可查看已扫描项数、已索引文件数、近期处理的文件名与前三层目录。

只想索引少量目录时，在 **索引 → 编辑索引配置…** 将 `indexWholeDisk` 设为 `false`，按需调整 `priorityFolders`，重启应用。可在 **索引目录** 窗口移除之前手动加入的目录。

## 快速搜索

- 应用内按 **Ctrl+L** 或 **⌘F** 聚焦搜索栏。应用运行时，可在其他应用中按 **Ctrl+Option+空格** 呼出搜索窗口。
- 留空时显示优先目录中的近期文件。点击表头可按名称、最近访问、修改时间或大小排序。点 **加载更多** 查看下一页。
- 选中结果后按 **空格** 预览，按 **Return** 打开。用 **⌘** 或 **Shift** 多选。右键可在 Finder 中显示、复制路径、忽略或移到废纸篓。
- 默认隐藏带隐藏标记的条目。需要查看时勾选 **显示隐藏**。`~/Library` 下普通子项可以默认显示。

- `年度预算` 匹配文件名中包含「年度预算」的文件。`年度 预算` 匹配名称同时包含两个词的文件。
- `发票 ext:pdf,png` 查找 PDF 或 PNG 的发票。
- `path:xwechat_files 发票` 在包含该路径片段的位置查找发票。
- `path:"~/Library/Application Support" ext:sql` 在带空格的指定目录下查找 SQL 文件。

也可以直接粘贴完整目录或文件路径。有关键词时，默认搜索所有可用范围。高优先目录影响扫描顺序和空搜索的展示范围。

## 搜索文件正文

1. 在 **索引** 菜单选择 **建立指定文件夹的正文索引…** 或 **建立全部正文索引**。
2. 等待处理后勾选 **搜内容**，输入正文关键词。如需限定位置，可同时使用 `path:` 和 `ext:`。
3. 想恢复按文件名查询时取消 **搜内容**。新文件和修改后的正文可再次运行正文索引。

适用文件包括 TXT、Markdown、CSV、JSON、SQL 等文本、常见源码和有文字层的 PDF。仅图片的扫描 PDF、Office 文件、加密 PDF 等仍可按名字查找。当前正文索引没有 OCR。

## 管理目录和忽略规则

- **索引 → 优先文件夹…** 支持添加、移除和调整顺序。只移除优先项会取消它的优先状态。若某目录仍被上级索引范围覆盖，可通过忽略规则将其从搜索结果中排除。
- **索引指定文件夹…** 重新扫描选中的目录。**索引全部文件** 重扫当前已配置且可访问的文件索引范围。
- 右键选中项或其上级目录可设置忽略。忽略文件夹会写入配置，并立即从索引结果中移除该目录及其后代。到 **索引 → 管理忽略规则…** 可恢复右键加入的规则。

直接编辑 `~/Library/Application Support/everything_mac/index-config.json` 时，使用标准 JSON。以下片段示范规则写法，请把条目合并到现有数组。

```json
{
  "ignoredPaths": [
    "~/Library/Containers/*/Data/Library/games/com.netease"
  ],
  "ignoredFolderPaths": [
    "~/Downloads/临时资料"
  ],
  "ignoredDirectoryNames": [
    "node_modules",
    "site-packages",
    ".venv"
  ]
}
```

- `ignoredPaths` 匹配文件或目录，支持 `*`、`?` 等单层路径通配符。
- `ignoredFolderPaths` 填精确的文件夹路径，忽略该文件夹及其子树。
- `ignoredDirectoryNames` 只填一个目录名，可匹配任意层级。`games/com.netease` 含有两级路径，按上面的例子写入 `ignoredPaths`。
- `incrementalScanIntervalSeconds` 控制增量批次，默认 60 秒。设为 0 会按收到的事件批次处理。`maintenanceIntervalSeconds` 是后台维护间隔，默认 300 秒。

修改配置后退出并重新打开应用。两条规则同时覆盖同一路径时，需要解除所有覆盖它的规则才能恢复索引。源码中的默认模板和包内模板用于生成首次运行配置。

## 常见问题

**微信或 WPS 显示 `Operation not permitted`**  
先检查报错是否来自 **索引目录** 窗口，再确认授权项对应正在运行的应用。新包当前使用临时签名。换包后，如果完全磁盘访问仍显示开启且继续被拒绝，先退出应用，从列表移除旧项，重新添加 `/Applications/everything_mac.app`，再重开并对目标文件夹执行 **索引指定文件夹…**。如果 macOS 弹出访问其他 App 数据的提示，按实际需要授权。 [Apple 文件访问说明](https://support.apple.com/zh-cn/guide/security/secddd1d86a6/web) · [Apple 代码签名说明](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)

**新文件暂时搜不到**  
等待下一个增量批次。需要立即搜索时，可手动索引所在文件夹。还可检查目录是否被忽略、文件是否隐藏，以及 **搜内容** 是否已勾选。

**想知道这一轮扫了哪些文件**  
用 **索引 → 打开索引日志目录…**。文件扫描用 `files` 日志，正文用 `content` 日志，增量用每天一份的 `incremental.jsonl`。日志每行是一个文件路径，文件名中的日期和时间按 UTC 记录。

**配置报路径格式错误**  
检查 JSON 引号、逗号和字段类型。`priorityFolders`、`ignoredFolderPaths` 中的路径应以 `/` 或 `~/` 开头。目录名该放在 `ignoredDirectoryNames`，不要把说明文字填入数组。

## 从源码手工打包

在项目目录运行以下命令，生成 `dist/everything_mac.app`。脚本会使用 `Packaging/everything_mac.png` 生成包内图标。

```bash
CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" \
  ./scripts/build-app.sh --disable-sandbox --manifest-cache local --build-system native -j 4
```

## 关联连接

- [[everything_mac 技术设计]]
- [[index|项目文档索引]]
