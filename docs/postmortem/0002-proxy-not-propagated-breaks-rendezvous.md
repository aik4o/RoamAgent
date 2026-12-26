# 事故复盘 0002：系统代理未透传导致 `ntfy.sh` 无线寻址通道失效

## 30 秒摘要（Executive summary）

桌面主机已开启系统代理（FlClash `127.0.0.1:7897`），浏览器访问外网正常，但后台无窗运行的 Rust Hub 无法发布或读取 `ntfy.sh` 寻址主题，导致手机切换公网线路时无法自动发现新端点。根因是 Rust `reqwest` 在 Windows 后台进程下不会自动读取 IE/系统注册表代理配置，而启动脚本未注入代理环境变量。现已在 [`start-hub-silent.vbs`](../../start-hub-silent.vbs) 中自动读取系统代理并透传 `HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY`，沉淀为 [防御性模式 #2](../defensive-patterns.md)。

## 根因机制

- Windows 代理软件通常只写入注册表 `Internet Settings\ProxyEnable` 与 `ProxyServer`，而不设置全局进程环境变量。
- `wscript.exe` 无窗拉起的 `agent-bridge-hub.exe` 缺少 `HTTP_PROXY` / `HTTPS_PROXY`，导致访问境外 `ntfy.sh` 超时失败；若仅设置代理而不设 `NO_PROXY=127.0.0.1,localhost`，又会导致访问本机 Agent 回环端口误入代理。

## 为什么当时没拦住

- 在本机局域网测试时直连 LAN IP 即可工作，未经过 `ntfy.sh` 公网寻址路径；手工在浏览器里打开 `ntfy.sh` 又自动走了系统代理，掩盖了原生二进制进程无代理的问题。

## 新增护栏

- **启动脚本注入**：[`start-hub-silent.vbs`](../../start-hub-silent.vbs) 启动前自动探测 Windows 系统代理并向子进程注入 `HTTP_PROXY`、`HTTPS_PROXY` 与 `NO_PROXY=127.0.0.1,localhost`。
- **双路验收**：每次部署 Hub 后同时校验本机 `http://127.0.0.1:19528/api/v1/health`（`-NoProxy`）与本机配置的公网隧道地址下的 `/api/v1/health`。
- **规则沉淀**：写入 [防御性模式清单 #2](../defensive-patterns.md)。
