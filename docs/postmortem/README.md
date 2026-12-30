# 事故复盘（Post-mortems）

本目录记录本不该漏到真实使用中的隐蔽、高代价或系统性故障。它与 [Agent Notes](../../.agents/notes/README.md) 的区别在于：Agent Notes 记录主动的设计取舍，而 Postmortem 面向已发生的事故，回答四个问题：**坏了什么 → 底层根因机制 → 为什么当时的防线没拦住 → 新增了什么硬性护栏**。

每篇复盘必须以 **30 秒摘要（Executive summary）** 开头，随后给出根因、逃逸分析与可复查的护栏链接。

| 编号 | 标题 | 核心护栏 |
|---|---|---|
| [0001](0001-windows-job-object-kills-background-hub.md) | Windows 终端 Job Object 连带杀掉后台 Rust Hub 与隧道进程 | WMI 脱离会话拉起 + [防御模式 #1](../defensive-patterns.md) |
| [0002](0002-proxy-not-propagated-breaks-rendezvous.md) | 系统代理未透传导致 `ntfy.sh` 无线寻址通道失效 | `start-hub-silent.vbs` 代理注入 + [防御模式 #2](../defensive-patterns.md) |
| [0003](0003-voice-worker-startup-timeout-loop.md) | 语音模型冷加载 29.8 秒撞上 20 秒启动超时引发反复重启死循环 | 启动即回报 `ready` + 后台预热 + [防御模式 #6](../defensive-patterns.md) |
| [0004](0004-antigravity-question-ack.md) | 手机显示已回答，反重力仍在等待 | 绑定提问步骤并核对工具完成记录 |
| [0005](0005-antigravity-first-attachment.md) | 反重力新对话首条附件下载报错 | 保留尚未出现在桌面列表中的新对话，限制等待时间 |
| [0006](0006-session-options-writer.md) | Codex 设置读取争抢写入权 | 只读查询与下一轮选项分离 |
| [0007](0007-cli-retention.md) | CLI 启动清理其他项目的历史 | 隔离配置与进程级保留参数 |
| [0008](0008-opencode-background-sync.md) | OpenCode 后台列举超时 | 区分自动代理与用户设置，验证连续同步 |
| [0010](0010-release-rate-limit.md) | GitHub 匿名 API 限流阻断查更新 | 两端按固定地址读清单并校验指定版本的安装包 |
| [0011](0011-mobile-reconnect.md) | 手机启动或恢复后反复重连 | 合并建连，分开处理心跳超时和刷新失败，隔离旧连接回调 |
| [0012](0012-project-recency.md) | 项目缺失和排序失真 | 分页核对项目和对话，按最新普通对话排序 |
| [0013](0013-notification-task.md) | 冷启动后再次点通知停留在旧页面 | 隔离临时入口任务，按启动器路径复用主页面 |
| [0014](0014-codex-side-writer.md) | 桌面持有主对话时手机无法创建侧边聊天 | 区分明确拒绝与回执丢失，校验新分支归属并测试回滚 |
| [0015](0015-late-results.md) | 旧回复中止排队刷新、识别文字写入其他草稿 | 核对新回合序号与起录时的草稿 |
| [0016](0016-public-examples.md) | 公开示例暴露部署信息 | 使用虚构示例，分别核对源码、发布说明和安装包 |
| [0017](0017-project-first-send.md) | 空白对话切换项目后首条消息发送失败 | 切换项目时同步草稿归属，检查实际提交次数 |
| [0018](0018-webrtc-jni.md) | 公网直连首次加载时 Android 进程退出 | 保留原生入口依赖，在签名包核对类定义 |
| [0019](0019-desktop-lookup.md) | 手机首发被旧 Codex 拒绝 | 直接查当前用户的应用包，分开核对传输回执、写入端版本与回复 |
| [0020](0020-antigravity-project.md) | 反重力自定义项目首发落在未分组 | 先向本地桌面确认目录和项目编号，创建后复核归属 |
| [0021](0021-codex-desktop-writer.md) | 手机先发送时电脑无法操作 Codex 对话 | 桌面在原对话接收输入，Hub 交还前核实空闲和卸载 |
