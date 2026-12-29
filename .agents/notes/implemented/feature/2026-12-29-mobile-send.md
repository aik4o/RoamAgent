# Agent Note: 从 DeepSeek Harness Remote 借鉴的消息发送与刷新细节

Status: implemented

## Problem

手机输入时反复构建聊天页。Codex 长对话首次发送会等待不需要的历史，电脑持有写入权时又要分辨是否已入队。临时隧道换址后，旧 HTTPS 地址可能用完整个握手超时才触发寻址。需要分别验证输入反馈、电脑接收和网络等待。

## Decision

以下链接指向 [DeepSeek Harness Remote 源码快照](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/docs/README.zh.md)。表中的时间参数由 RoamAgent 选定。

| 对方的做法 | RoamAgent 的取舍 |
|---|---|
| [Codex RPC](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/packages/plugin/src/codex/rpc-handlers.ts) 恢复会话传 `excludeTurns: true`，[历史读取](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/packages/plugin/src/codex/history-reader.ts) 单独分页 | [适配器](../../../../crates/bridge-hub/src/codex_adapter.rs) 只在发送前恢复未加载的会话时省去返回的历史，保留模型上下文。手机刚创建且无缓存、未运行的空白 Codex 对话只订阅，其他打开动作仍读历史 |
| [输入镜像](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/packages/app-core/src/screens/chat/composer-input-mirror.ts) 在本地立即响应键入，[侧栏](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/packages/app-core/src/screens/host-sessions-drawer/use-drawer-store.ts) 隐藏时暂停订阅 | [聊天页](../../../../apps/android/lib/screens/workspace_home_screen.dart) 让 Flutter 输入控制器保有选区。仅在空与非空切换时调整输入区，展开左栏才构建项目列表 |
| [本地待发消息](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/packages/app-core/src/state/prompt-dispatch.ts) 独立于服务端记录，[DSH 队列](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/packages/app-core/src/screens/chat/messages.tsx) 紧凑展示摘要 | [输入区](../../../../apps/android/lib/screens/send_feedback.dart) 立即显示本条预览，保留空间写下一条。Codex 仅凭有效回执显示已排队，匹配到新消息或 8 秒后收起。涉及手机暂存设置的 412 在原处单次确认，沿用[原对话队列](../bug-fix/2026-12-27-codex-writer-queue.md)的授权边界 |
| [会话运行时](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/packages/app-core/src/state/session-runtime.ts) 合并高频帧，完成与审批优先 | [控制器](../../../../apps/android/lib/services/bridge_controller.dart) 按顺序写入全部正文与思考片段，首段立即通知，后续有变化时每 50 毫秒只通知当前气泡。结束、审批、已提交消息直接处理。原客户端排队后首次查收从 3 秒提前到 400 毫秒，切换时取消 |
| [路由准备](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/packages/app-core/src/state/connection-actions.ts) 并行处理网关和线路偏好，[传输层](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/packages/webrtc/src/adaptive-transport.ts) 区分快速探测与后备路径 | [客户端](../../../../apps/android/lib/services/bridge_client.dart) 给缓存线路 600 毫秒先行时间，含临时隧道且仍未连通时并行加密寻址。全部失败立即查新址。只选一个结果，关掉迟到的升级连接，保留[无线优先与 USB 兜底](../bug-fix/2026-12-28-mobile-reconnect.md)。HTTP 空闲连接最多保留一分钟，便于复用 |

## Alternatives considered

- 空白输入框切换项目也走已有的新对话流程，联动保存和恢复草稿。去掉发送时的目标检查会放过真正的中途切换。把文字随项目迁移会覆盖另一份草稿。代价是跨项目复用文字需要主动复制。见[首次发送复盘](../../../../docs/postmortem/0017-project-first-send.md)。
- 直接把预览插入正式历史会占用分页序号，同文重发也可能被错合并。预览独立展示，失败或取消时把原文放回新草稿之前。
- [对方的 Codex 接入说明](https://github.com/liguobao/ds-harness-remote/blob/28a94261b83c54f25f5ff735f94220ba6f5be456/docs/codex-remote.md)建议冲突时释放原写入端。保留已有原对话队列可让电脑继续工作。自动同意沿用电脑权限会掩盖手机与电脑的设置差异。
- 完整移植 WebRTC、TURN 与中继需要协调服务。先在已有线路并行探测，不并行发送业务消息，不改变 E2EE v2 协议。

## Consequences

空白 Codex 首发成功后，若 400 毫秒时仍缺用户消息，按当前对话回读历史，最多四次。正常事件及时到达则无需读。等待订阅确认会增加发送前的往返，重发可能重复执行。该取舍只补显示，不推断未确认的写入已经成功。见[真机复测](../../../../docs/postmortem/0017-project-first-send.md)。

已排队只代表有回执。提前查收不保证原客户端更早执行。慢网可能多一次寻址，空闲连接可能被远端提前回收。连续输出最多延后一轮局部刷新。输入区只展示最近一条发送状态，切换对话会收起。

## Verification

[公网真机复测](../../../../docs/postmortem/0019-desktop-lookup.md)发现旧 CLI 拒绝了桌面版可用的模型。保留显式配置和原有兜底顺序，先按固定包族读取系统注册的桌面路径。延长 PowerShell 超时仍会拖慢启动，自动改模型或重发还会违背用户选择。代价是 Windows 专用调用和缓冲区管理。用独立脚本连续十次调用相同系统接口并检查文件，均匹配已验证的桌面程序，耗时 1.22 至 176.79 毫秒。这个数字只覆盖路径查找。

当前对话已收到提交确认但尚无首条用户记录时，聊天页先保留原文预览。历史和队列仍只按服务器序号处理。错误按主机、Agent 和对话隔离，提示检查模型或客户端，不展示原始服务错误。预览随对话切换清除。新候选包须另做完整验收。

- 本机 Codex `0.180.0-alpha.5.1` 使用隔离目录、四份各 100 轮的合成会话，以默认、跳过、跳过、默认的顺序调用 `thread/resume`。两次默认均返回 100 轮、260071 字节，两次跳过均返回 0 轮、3200 字节。测量范围为本机 JSON 响应，未调用模型。
- 另用两个已启动的隔离 Codex 进程打开同一份合成历史。第二个进程带 `excludeTurns` 恢复时得到目标对话的写入冲突，单次 `thread/queue/add` 返回非空队列 ID 且客户端消息 ID 匹配。一次本机测量从请求恢复到回执共 96.2 毫秒，不含进程启动、手机网络、Hub 转发和模型执行。写入冲突本身不返回完整历史，不能套用上面的响应缩减比例。
- [流式与寻址测试](../../../../apps/android/test/reconnect_test.dart)在模拟时钟中连续送入 100 个片段，正文与思考顺序正确，气泡两次通知，控制器无整页通知。旧地址悬挂时 700 毫秒检查点已选中新址，旧连接迟到会关闭。快速连上时未触发寻址。
- [发送测试](../../../../apps/android/test/drawer_agent_test.dart)覆盖普通回执、就地确认、取消、切换、退出、失败与 DSH 发送。[队列测试](../../../../apps/android/test/codex_queue_test.dart)覆盖空白首发、首次查收与禁止重复提交。未测真实手机公网耗时、长期耗电和电脑实际消费队列时间。
