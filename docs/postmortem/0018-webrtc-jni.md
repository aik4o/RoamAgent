# 事故复盘 0018　公网连接触发 Android 原生库加载失败

## 30 秒摘要

[候选构建 52467730198](https://github.com/aik4o/RoamAgent/actions/runs/52467730198) 在 Android 10 真机上经 USB 正常打开。切换到公网主机时进程退出。崩溃栈显示 WebRTC 原生库加载期间，ART 在空类引用上查找静态方法并终止进程。此构建停止发布。

## 根因

WebRTC 的 AAR 同时包含 `org.webrtc` 和 `org.jni_zero`。原有保留规则只覆盖前者。原生库包含按名称引用的 `org.jni_zero.JniZero`，本地 R8 删除清单列出了该类和 `CommonApis`。从签名 APK 解出 DEX 后，`dexdump` 能找到 `PeerConnectionFactory`，找不到这两个入口类。进程在加载阶段已中止，外层 Kotlin 异常捕获无法恢复。

## 漏检原因

USB 不启动公网直连。浏览器试验、Flutter 通道模拟和对原生库文件的存在检查，都没有执行精简后的 Android 类加载路径。

## 修复与护栏

[保留规则](../../apps/android/android/app/webrtc-rules.pro)覆盖两个包。[原生入口](../../apps/android/android/app/src/main/kotlin/com/agentbridge/agent_bridge_android/RtcRpc.kt)先用应用类加载器检查引导类，缺失时终止可选直连。[候选构建](../../.github/workflows/android-auto-release.yml)在签名后从各 DEX 的类定义核对入口，缺失即失败。此检查不能验证全部原生方法签名，仍需真机首连和回执。
