# AGENTS.md — 文档编写与治理标准

本文件定义 RoamAgent 的文档分层、唯一真源规则、反废话检查单与字数预算门禁。所有文档修改完成后必须运行 `python scripts/verify_docs.py`。

## 文档分层：每条事实只有一个真源（One Home Per Fact）

同一条规则或事实只写在最合适的层级，其他地方一律用相对链接引用，禁止复制粘贴。

| 层级 | 路径 | 职责 | 严禁放入的内容 |
|---|---|---|---|
| 根级宪章 | [`AGENTS.md`](../AGENTS.md) | 每次会话必读的常驻红线、布局与验证命令（每条 1–3 行 + 外链） | 故事、长篇教程、重复下级文档细则 |
| 文档标准 | [`docs/AGENTS.md`](AGENTS.md) | 文档分层、写法规范、反废话清单与门禁说明 | 业务代码规范、版本日志 |
| 架构总图 | [`docs/architecture.md`](architecture.md) | 当前生效的系统拓扑、模块边界、数据流与协议总览 | 历史演变流水账、“已实现/未来计划”状态标签 |
| 术语表 | [`docs/glossary.md`](glossary.md) | 每个核心概念的唯一规范称谓、锚点与禁用别名 | 具体实现代码与配置细节 |
| 防御性模式 | [`docs/defensive-patterns.md`](defensive-patterns.md) | 按改动面整理的 Code Review 必查防坑清单 | 单次业务需求说明、历史故事 |
| 事故复盘 | [`docs/postmortem/`](postmortem/README.md) | 隐蔽、高代价或系统性 Bug 的完整复盘与新增护栏 | 正常设计选型、普通拼写错误 |
| 决策记录 | [`.agents/notes/`](../.agents/notes/README.md) | 为什么这样改、否决了哪些替代方案、代价与收益 | 机械改动、局部 UI 微调、已上线后的未来时计划 |
| 版本记录 | [`CHANGELOG.md`](../CHANGELOG.md) | 面向用户的可见变更（新增/修改/修复/破坏性变化） | 内部重构推导过程 |

**归属速查**：故障根因 → `docs/postmortem/`；设计权衡与否决方案 → `.agents/notes/`；现行结构 → `docs/architecture.md`；统一称谓 → `docs/glossary.md`；通用防错检查 → `docs/defensive-patterns.md`；用户可见变化 → `CHANGELOG.md`。

## 写作铁律

- **现行文档只写当前状态**：架构图、术语表、代码注释只描述“现在系统是如何工作的”，不写“以前是 X、这次改成 Y”（历史归 `CHANGELOG.md`、`.agents/notes/` 与 `docs/postmortem/`）。
- **术语严格一致**：正文提及领域概念时必须使用 [`docs/glossary.md`](glossary.md) 中的规范词，避免同义词漂移导致 AI 检索漏检。
- **使用相对路径链接且不带行号**：跨文档引用统一使用相对 Markdown 链接（如 `[术语表](glossary.md)`），禁止附加 `#L12-L34` 行号锚点（行号极易随代码修改失效），门禁脚本会自动拦截断链与行号锚点。
- **代码注释只写契约与非显而易见的动机**：说明前置条件、并发/生命周期约束、失败语义与外部边界；禁止写调试流水账、复述代码逻辑或“AI 推理过程”。

## 反“AI 废话”检查单（The Slop Checklist）

提交任何文档前，必须对照以下清单自查并删除废话：

- **重复规则**：检索关键词，如果同一规则在两处展开书写，删掉副本改为链接。
- **越层夹带历史**：在 `architecture.md` 或注释里写“之前因为 XX 所以重构了”，应移入 `.agents/notes/` 并只留当前事实。
- **过时状态标签**：在架构文档或图表中标注“已完成！”“待实现：…”，状态会迅速腐烂。
- **推导过程流水账**：记录“我先试了 A 发现报错，又试了 B……”；保留结论、最终契约和有价值的淘汰方案即可。
- **重点通胀**：满屏加粗、感叹号或“极其重要/关键”会让真正改变行为的红线失去警示力。
- **已上线笔记残留未来时**：`.agents/notes/implemented/` 内严禁出现 `## Proposal`、`## Plan`、`## Migration plan` 或“应该实现”等提案口吻。

## 字数预算门禁

[`scripts/doc-budgets.manifest.json`](../scripts/doc-budgets.manifest.json) 维护常驻核心文档的字符数预算（`target` 目标值 / `ceiling` 硬上限）。当 `python scripts/verify_docs.py` 报超限时，按以下顺序处理：

1. **迁移**：把属于下级文档或 Agent Note 的细节迁回其真源，原处只留一行链接。
2. **压缩**：删掉冗余修饰与重复说明。
3. **调高上限**：仅在确实承载不可削减的核心事实时调整 `ceiling`，并在提交说明中写明理由。
