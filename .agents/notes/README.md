# Agent Notes（决策与变更动机记录）

本目录专门承载代码和现行文档无法承载的内容：**为什么做出这项决定、否决了哪些替代方案，以及这项取舍的代价与收益**。规范参考 [DeepSeek Harness 的 Agent Note 机制](https://github.com/deepseek-ai/deepseek-harness/blob/master/.agents/notes/README.md)，由 [`scripts/verify_docs.py`](../../scripts/verify_docs.py) 强制校验格式。

## 目录双轴编码：`{生命周期}/{类别}/YYYY-MM-DD-主题.md`

每篇 Agent Note 的状态和分类直接编码在路径中，**不建集中式 `INDEX.md`**（避免无关改动在同一个索引文件上频繁冲突）：

- **生命周期（一级目录）**：
  - `proposed/`：实施前待评审提案，尚未落地或仅落地部分。
  - `implemented/`：已上线生效的决策。内容必须用**现时态**描述实际落地现实；日后若挪动文件路径、改字段名或调整默认值，在同一次改动中原地更新事实（不改写历史决策本身）。
  - `rejected/`：已评估并否决的方案。只要其理由能阻止未来 AI 或开发者重复踩坑就保留；否则整篇删除。
  - `archived/`：历史冻结区。决策已完成且不太可能再指导未来工作，但仍有历史参考价值时移入此区；移入后严禁再编辑或当作现行依据。
- **类别（二级目录，闭集）**：
  - `architecture`：发版源码的结构决策（模块边界、通信协议、核心引擎选型）。
  - `feature`：面向用户的新能力或端到端功能设计。
  - `bug-fix`：非显而易见的缺陷根治方案或由事故复盘引出的结构修复。
  - `simplification`：在不新增能力的前提下删减代码、收敛协议或简化状态机。
  - `process`：围绕研发的工具链、脚本、发布、文档治理与安全流程。
  - `testing`：测试基础设施与验证策略。

## 什么时候必须写 / 什么时候免写

- **必须写**：涉及架构选型、协议变更、核心依赖替换、安全边界裁决、有明显取舍的交互/数据流设计。如果已有对应主题的 `implemented/` 笔记，直接更新或新增新笔记并互相链接，不重复建两份。
- **免写**：纯样式微调、文案修改和机械性重命名可免单独建篇。涉及长期行为、兼容性或故障修复的取舍，即使只改一行也要记录。
- **禁止把旧决策改写成相反结论**：推翻旧决策时新建一篇笔记并互相链接，旧笔记按需要归档或合并。

## 强制文件格式（门禁校验）

### 1. 头部固定三行，随后空一行

```markdown
# Agent Note: <简明标题>

Status: <状态值>
```

`Status:` 必须与所在一级目录严格一致：
- `proposed/` → `Status: proposed`
- `implemented/` → `Status: implemented`
- `rejected/` → `Status: rejected — <一句话否决原因>`
- `archived/` → `Status: implemented` 后紧跟一行 `Archived: YYYY-MM-DD`

### 2. 正文必备骨架

首节必须是 `## Problem`，必备章节须有正文。

- **`proposed/` 必备章节**：`## Problem`、`## Proposal`、`## Alternatives considered`、`## Acceptance criteria`、`## Risks`
- **`implemented/` 必备章节**：`## Problem`、`## Decision`、`## Alternatives considered`、`## Consequences`
  - 严禁出现提案期标题：`## Proposal`、`## Plan`、`## Migration plan`、`## Acceptance criteria`。
- **`rejected/` 必备章节**：`## Problem`、`## Proposal`、`## Alternatives considered`

### 3. 落地记录的写法

- `Problem` 单独说明原有行为、触发条件、影响和需求。根因未确认时区分现象与推测。
- `Decision` 用现在时说明采用的方法、选择理由及生效边界，链接实际实现。
- `Alternatives considered` 写明认真考虑过的其他方案和各自的淘汰理由，不补造备选项。
- `Consequences` 对照原问题写明现在能观察到的效果、代价与限制。把验收依据、实际结果和未验证范围写在这里，或单列 `Testing` / `Verification`。预期不能充当实测。

所有阶段都必须记录真实的备选方案。交付前对照需求、实现和验证结果复核正文，格式检查无法判断内容是否属实。

### 4. 生命周期流转操作

- `proposed/` → `implemented/`：移动文件、改 `Status: implemented`、将 `## Proposal` 改写为现时态 `## Decision`、将验收与风险收敛为 `## Consequences`（以及可选的 `## Verification`）。
- `proposed/` → `rejected/`：移动文件、在 `Status:` 后补充一句话否决理由并冻结正文。
- `implemented/` → `archived/`：移动文件到 `archived/{class}/`、保留 `Status: implemented` 并在其下方插入 `Archived: YYYY-MM-DD`。
