---
title: "文件查找增强计划"
type: sdd
stage: plan
last_updated: 2026-12-14
---

# 文件查找增强计划

## 执行原则和架构

沿用 [[everything_mac 技术设计]] 的 SwiftUI、AppKit、FileSearchCore、SQLite WAL 单写多读和 Quick Look。按 jet-msf agents、codes、docs、tests 规范先写用例再实现。Swift Testing 分离纯逻辑与文件集成验证，不引入外部依赖。

## 阶段、范围与验证

1. REQ-001、008 → AC-001、008。FileIndex、IndexConfiguration、DirectoryScanner、FileEvents、默认配置及目录管理界面。FSEvents 依据最具体的目录设置合并，保护事件检查点。网络挂载需明确选择，按周期校验，可重试，绝不在断开时将本机挂载点当作共享。验证临时目录事件和断连恢复。
2. REQ-002、005、007 → AC-002、005、007。扩展 SearchTypes、SearchReader 和核心服务，复用只读查询和稳定排序。按大小筛选后分块校验内容。Package.swift 增加 CLI，公用导出逻辑。验证旧查询、多页、转义、无效表达式、硬链接、查询取消。
3. REQ-003、004、006 → AC-003、004、006。更新 SearchModel、SearchView 和应用菜单。内置查询与用户本地数据分离，历史按需开启。异步缩略图、预览栏、图标、拖拽、复制、路径排序和导出。检查保存、复用、清空和键盘交互。
4. REQ-009 → AC-009。Tests、Packaging、scripts、SDD 记录、中文手册。执行全量回归、临时库 CLI 冒烟、构建和签名校验。记录实测及未覆盖项，验证通过后更新 Wiki。

## 风险及回退

- 批处理过早推进检查点会漏记。用同一事务保存完整已处理批次，覆盖中断重启。
- 共享阻塞和大量哈希会提高 I/O。按需启动、后台处理，限制处理范围，标示异常。原文件保持不变。
- 历史和导出可能含路径。默认关闭历史，本地保存，导出仅写用户选择的位置。
- 兼容已有配置和数据库，采用新增设置。交付独立本地包，不覆盖已安装版本。可继续使用原版本。

## 关联连接

[[01-spec]] · [[03-tasks]]

审批记录 2026-12-14 用户确认四个阶段依次实施。
