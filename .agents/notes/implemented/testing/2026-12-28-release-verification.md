# Agent Note: 自动回归与候选包真机验收

Status: implemented

## Problem

原[发布流程](../../../../.github/workflows/android-auto-release.yml)校验编译、单元测试和包签名后直接发布。手机排队发送重复短句和语音识别期间切换对话均有[可复现的漏检](../../../../docs/postmortem/0015-late-results.md)。前者看到的是上一轮回复，后者把文字写到错误的草稿。

[Codex 侧聊](../../../../docs/postmortem/0014-codex-side-writer.md)也曾把桌面占用时拒绝新建算作符合预期。[通知跳转](../../../../docs/postmortem/0013-notification-task.md)分别验证过冷启动和连续点击，合在一起却失败。验收需要先确定用户最终看到的结果，再覆盖操作顺序。

## Decision

采用 B。开发分支和 PR 运行自动化回归。main 通过原有检查后，生成签名 APK、Windows ZIP、摘要和[按改动生成的真机清单](../../../../scripts/release_gate.py)。发布需要独立的手动操作，只下载成功运行的同一份候选包，核对来源、文件和真机记录后执行[联合发布](../process/2026-12-27-coordinated-release.md)。执行方式见[验收手册](../../../../docs/release-verification.md)。

队列按发送前的消息序号区分重复文本。语音绑定录音开始时的主机、Agent 和草稿，同主机保留可定位的原草稿，跨主机丢弃迟到结果。两处均由可控的响应顺序触发回归测试，保留正常对照。

### 参考项目

只选取核对时 GitHub 星数超过一万的项目。项目做法与本项目用法分别列出。

| 项目及约数 | 项目实际做法 | 在 RoamAgent 的用法 |
|---|---|---|
| [VS Code](https://github.com/microsoft/vscode) · 19.5 万 | [发布前验证](https://github.com/microsoft/vscode/wiki/Endgame-testing-and-verification)要求探索相邻场景。[冒烟测试](https://github.com/microsoft/vscode/blob/main/test/smoke/README.md)能指定构建产物，并用唯一标记检查模型请求 | 给隔离对话加可核对的测试标记，验证手机、原对话和模型请求，另留两轮完全相同的输入用例 |
| [Flutter](https://github.com/flutter/flutter) · 18.2 万 | [DeviceLab](https://github.com/flutter/flutter/blob/master/dev/devicelab/README.md)使用物理设备，记录性能数据，重跑才通过的用例会标记为不稳定 | 真机验证麦克风、通知和切后台，分别记录首次结果与重跑结果 |
| [Whisper](https://github.com/openai/whisper) · 11.7 万 | 用固定音频检查[采样与时长](https://github.com/openai/whisper/blob/main/tests/test_audio.py)，跨模型检查[关键短语与分段一致性](https://github.com/openai/whisper/blob/main/tests/test_transcribe.py) | 同一批非私人语音分别跑本地与选定的云端服务，核对关键词、尾句和重复段，另用真机录音覆盖采集 |
| [OkHttp](https://github.com/lysine-dev/okhttp) · 4.7 万 | [请求测试](https://github.com/lysine-dev/okhttp/blob/main/okhttp/src/jvmTest/kotlin/okhttp3/CallTest.kt)控制响应速度、取消时机并断言服务器收到的请求次数 | 模拟慢响应、断线和丢回执。检查是否产生重复消息、重复侧聊或跨对话回填 |

## Alternatives considered

- A 只在合入前人工复测，成本低，但不能保证最终签名包与测试包相同。
- C 按定时计划轮换多主机、账号、网络和系统，覆盖面更大，需要持续维护专用设备和在线服务配额。
- 仅把前缀匹配改为相等，仍会把同一句话的上轮回复当成本轮回复。切换对话就丢弃全部语音结果，会丢失仍能安全追加的原草稿内容。
- 失败后自动重跑直到通过会掩盖偶发错误。结果不明的发送还有重复写入的风险。

## Consequences

手机以主机名保存配对，单独的测试配置目录仍可能覆盖日常主机。同机多实例测试使用[启动参数](../../../../crates/bridge-hub/src/main.rs)指定独立名称，默认运行保持原名称。仅更换扫码内容会被 Hub 的回执覆盖。

本机账号能覆盖用户实际登录状态和可用模型。强制另备账号会阻塞已安装的桌面 Agent 验收。沿用本机登录态，仅隔离测试项目、对话和样本，真实调用会使用本机额度。某个 Agent 不可用时保留该项待验。

没有实体设备会阻塞发布。每轮按操作次数和实际结果登记，10 次是首轮抽检下限，无法证明长期稳定。清单按文件路径推断范围，评审人仍需核对[功能表](../../../../docs/agent-feature-matrix.md)和实际影响。运行者确认操作结果，脚本核对字段与文件，无法鉴别虚构的记录。工作流约束不覆盖有权限的人在仓库外部手工发版。

## Verification

- [Flutter 回归](../../../../docs/agent-feature-matrix.md#checks)覆盖已有消息、同前缀、完全相同的短句，以及迟到的语音结果、同编号不同 Agent、切换主机和超时。
- [离线测试](../../../../scripts/test_release_gate.py)覆盖缺测、失败后重试、产物变化、错误设备与来源。使用 v0.1.122 到 v0.1.123 的真实文件差异、虚拟文件和模拟 GitHub 响应，本地验证 9 种计划输入、旧提交拦截、生成更新清单与回下载比对。
- 本地流程演练未执行远端 Actions、签名、真实安装、在线 Agent 或麦克风测试。远端和真机结论须按候选运行编号另记。
