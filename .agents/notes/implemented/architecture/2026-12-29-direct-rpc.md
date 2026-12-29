# Agent Note: 公网短消息使用已验证的 WebRTC 直连

Status: implemented

## Problem

手机通过公网隧道发送时，每次往返慢。用 Remote 独立 SDK 对照时，Windows 的原生候选地址在新进程首帧出现非法媒体行号，信令被拒绝。修正后同一手机 Chrome 的 17 轮首连成功，移动数据下握手中位数 1450 毫秒，已连接的心跳往返中位数 27.3 毫秒。原线路分别是 776.1 和 321.4 毫秒。用户从扫码到首次操作的等待和已连接后的响应需要分别测量。

## Decision

- [控制器](../../../../apps/android/lib/services/bridge_controller.dart)在已配对的公网 HTTPS 主机通过 E2EE v2 的 WebSocket 声明 `rtcRpc` 后，异步启动[手机数据通道](../../../../apps/android/android/app/src/main/kotlin/com/agentbridge/agent_bridge_android/RtcRpc.kt)。现有线路立即可用。局域网 HTTP、回环、数字地址和旧 Hub 跳过协商。设置可关闭公网消息直连。
- 双方沿原加密连接交换会话描述和候选地址。[Hub](../../../../crates/bridge-hub/src/server/rtc.rs)只接受一个数据段和唯一的媒体标识。双方按该段建立绑定，不传递原生库提供的行号。协商限定在当前连接，断线或换主机时释放。
- [手机](../../../../apps/android/lib/services/direct_rpc.dart)先核对独立加密探测的回执。通道空闲且已就绪时，新建会话和短文本请求可通过该通道发送。上限为 12 KiB 的封装帧。原 RPC 加解密、设备撤销和防重放检查不变。较大回执可经原加密连接返回。发送结果未知时提示核对原对话，不自动补发。

## Alternatives considered

- 先打洞再打开主机，会让所有用户承担超时。重复提交到两条线路还可能重复执行写操作。保留 WebSocket 订阅和大请求原路径，代价是不能省去隧道。
- 共享信令和额外配对会把寻址信息交给第三方。复用现有密文连接，未引入 Remote 账号或独立信令服务。

## Consequences

Android 同时保留 WebRTC 和 JNI Zero 的入口类。[整包保留的构建](https://github.com/aik4o/RoamAgent/actions/runs/52469724318)因 SDK 缺少可选的类加载器后端而失败。按 AAR 字节码只保留 JniZero 的私有静态回调和 CommonApis，保留 R8 缺类报错。仅捕获加载异常无法处理原生进程中止。签名后核对类定义，沿用原有公网真机门禁。见[故障复盘](../../../../docs/postmortem/0018-webrtc-jni.md)。

能否打洞取决于两端网络。默认开启时会向 Cloudflare 和 Google 的 STUN 服务发探测，服务可见来源地址，已配对的对端可见候选地址。参见 [WebRTC 地址隐私](https://www.rfc-editor.org/rfc/rfc8828.html)。维持直连会增加流量和耗电。未连上时无需重扫。对端已接收但手机未收到回执时仍需人工确认。

## Verification

[手机测试](../../../../apps/android/test/direct_rpc_test.dart)核对适用路由、身份探测、过期回调、超大请求与未确认发送。[Hub 测试](../../../../crates/bridge-hub/src/server/rtc.rs)核对单段约束、序号、设备撤销和跨线路重放。Chrome 数字只代表对照实验。正式包按[候选验收](../../../../docs/release-verification.md)另验。
