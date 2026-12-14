# AGENTS.md

本项目默认用中文回答。

## 必须遵守的核心规则

- 修改文件前，先说明目的、影响范围和风险。
- 非琐碎任务先给简短计划，并等待用户确认。
- 只修改和当前请求直接相关的文件。
- 完成前必须验证，不能只凭感觉说完成。
- 所有任务先阅读 Agent 工作规范。
- 文档和知识库任务必须先阅读文档与知识库规范。
- 编码、重构、修 bug 任务必须先阅读编码、重构、修 bug 规范。
- 测试相关任务必须先阅读测试规范。

## 细则位置

> 优先使用 `obsidian-cli` 的 `skill` 来执行查找相关文档再工作，使用 `obsidian-cli` 前，必须先确认当前项目已经被 `Obsidian` 桌面端打开为 Vault；如果没有改命令则退化到 `find` 命令工作，不要阻碍查找任务。

- Agent 工作规范：`docs/lib/jet-msf/docs/rules/agents.md`
- 编码、重构、修 bug 规范：`docs/lib/jet-msf/docs/rules/codes.md`
- 文档与知识库规范：`docs/lib/jet-msf/docs/rules/docs.md`
- 测试规范：`docs/lib/jet-msf/docs/rules/tests.md`
- Timezone使用Europe/Rome