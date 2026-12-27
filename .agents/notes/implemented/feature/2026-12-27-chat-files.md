# Agent Note: 对话附件的传输范围与手机快捷命令

Status: implemented

## Problem

手机无法直接打开电脑文件路径。旧版 Hub 只认识文本发送接口，直接给该接口添加文件字段会造成附件被忽略但消息显示发送成功。不同 Agent 对输入命令的理解也有差异。

## Decision

[Hub](../../../../crates/bridge-hub/src/files.rs) 在加密 RPC 中单独处理附件发送与下载。手机通过系统文件选择器取得用户选择的内容。Hub 将上传副本按 Agent、对话和随机子目录分开保存，用文件链接把路径传给桌面 Agent。Codex 和反重力同时接收原生图片输入，[DeepSeek Harness 插件](../../../../packages/dsh-bridge-plugin/src/dsh-adapter.ts) 使用图片输入和原生上传回执。

手机凭[附件引用](../../../../docs/glossary.md#attachment-reference)下载。Hub 解析消息中的本地链接，检查真实路径是否位于当前项目、当前对话的附件目录或对应生成目录，排除隐藏路径和常见密钥文件。DeepSeek Harness 原生附件按对话、事件序号和内容位置回查。

[快捷命令](../../../../apps/android/lib/screens/slash_commands.dart)在手机上调用现有操作，只处理用户选中或完整输入的已知命令。权限切换沿用确认步骤。

## Alternatives considered

- 允许客户端传任意文件路径下载会将读取范围扩大到对话以外，因此下载请求只接收 Hub 从消息中生成的引用。
- 通过普通消息接口兼容旧版 Hub 无法保证附件送达，独立接口可向手机明确返回失败。

## Consequences

电脑端和手机端需要一同升级。Hub 在内存中保留最近分配的 2048 个引用。Hub 重启或引用过期后重新打开对话即可获取新引用。上传副本保存在 `~/.agent-bridge/attachments/`，不写入项目，也不随对话删除自动清理。对话权限仍决定桌面 Agent 能否读取普通文件。
