---
title: "搜索增强验收"
type: sdd
stage: validate
last_updated: 2026-12-14
---

# 搜索增强验收

本次在本机 Apple 芯片 Mac 上验证 0.2.0。对应 [[01-spec]] 和 [[03-tasks]]。已执行的本地验收通过，真实网络环境和跨应用交互另列。

## 验收证据

| 标准 | 本地验证结果 |
|---|---|
| AC-001 | 快慢目录和重启回放、既有增删移动测试通过。独立 QA 临时目录设置 1 秒，3 个文件从写入至只读查询可见分别为 1.857、1.345、0.457 秒，未计算 P95 |
| AC-002 | 同大小不同内容、同内容、硬链接、取消用例通过。临时应用正确显示两份 17 字节文件为一组 |
| AC-003、004 | 书签编辑与编码解码、历史去重及关闭清空通过。人工核对 6 个内置菜单项 |
| AC-005 | 扩展名、通配符、排除、分组、正则、大小、日期、路径及旧查询回归通过。罗马夏令时切换日分别为 23 和 25 小时 |
| AC-006 | 隔离应用选择网格可见图片缩略图，选中后右侧预览加载。输入 `*.txt !副本` 余一条。跨应用拖放和剪贴板目标兼容性未逐一验证 |
| AC-007 | Swift 测试验证 211 条全量 CSV 和仅选中 3 条 JSON。独立临时库 253 条含换行、逗号及引号，CLI 的 CSV、JSON、NUL、限制、错误退出码和库文件不变均通过 |
| AC-008 | 拒绝本地卷、仅豁免显式挂载边界和模拟网络断线隐藏及重连恢复通过。没有真实 SMB/NFS 挂载，不能据此认定各协议均通过实机测试 |
| AC-009 | 4 个测试套件共 54 项通过。Release 包含 arm64 主程序、emac 和手册。临时签名校验通过 |

## 自动验证

```bash
CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" swift test --disable-sandbox --manifest-cache local --build-system native -j 4 -Xswiftc -F/Library/Developer/CommandLineTools/Library/Developer/Frameworks -Xlinker -F/Library/Developer/CommandLineTools/Library/Developer/Frameworks -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks
./build.sh
codesign --verify --deep --strict dist/everything_mac.app
dist/everything_mac.app/Contents/MacOS/emac --help
git diff --check
```

预期测试全部通过，签名和差异检查退出码为 0。使用本机 Command Line Tools 的 Testing.framework。FSEvents 需要在允许监听文件事件的环境运行，沙箱内 iconutil 曾失败，沙箱外重新构建成功。SwiftPM 提示 native 构建后端已弃用。未改动用户安装版本。

## 可重复人工检查

1. 在测试目录准备两个内容相同的文本文件和一张 PNG 图。添加目录，按文件类型、书签和通配符交叉查询，切换网格与预览，查看重复组。
2. 连接测试共享，明确添加子目录。在服务端增删文件并等待轮询，再卸载、重新挂载同一来源。预期断线后状态提示、旧结果隐藏，恢复后结果重新出现。此步待有真实挂载环境复核。
3. 在列表与缩略图间切换，从 Finder 拖入目录并拖出样本文件到另一个测试目录，验证复制文件及路径。外部应用接收行为待实机逐项确认。

## 关联连接

[[02-plan]] · [[everything_mac 使用说明]]
