# 全局检查与验收记录

截至 2026-11-28，已在本地完成 SNI 选择、Reality 回落、配置事务、XHTTP 自动搭建、客户端格式扩展，以及中转连接 SOCKS5 落地。改动尚未提交、推送或部署；验收不连接生产服务器。

## 已完成的行为

- **SNI 选择**：两个脚本使用相同的域名与 TLS 1.3 / X25519 / H2 / 证书检查。当前 6 个候选并行探测，各测量三次；Apple、iCloud、Microsoft、Bing、`.cn` / `.ru` / `.ir` 与 Cloudflare 不进入自动候选。Xray-core 明确警告 Apple、iCloud、Microsoft 及这些后缀；Bing 另按微软旗下目标排除，虽然没有命中源码字面规则。OpenSSL 检查请求 OCSP stapling，并以 16384 字节筛选 Certificate 握手消息；当前 REALITY 17 KiB 缓冲区可处理大于旧 8192 字节限制的目标记录。HTTP 异常响应淘汰，2xx 优先于 3xx，同类按平均建连时间排序；排序不判断 ASN/CDN。`--check-sni`、`--select-sni` 可单独运行。
- **Reality 回落**：独立的本机入口初始目标为回环地址；只有精确 SNI、TLS、TCP、443 同时匹配才能转发。未知 SNI、无 SNI、明文被阻断。分配端口时避开配置端口范围及停用节点。
- **VLESS 传输**：保留 TCP / Reality / Vision；新增自动生成密钥、随机路径的 XHTTP / Reality、gRPC / Reality，以及直接加载自有证书的 XHTTP / TLS。XHTTP、gRPC 不设置 Vision flow；管理器可修改传输参数。
- **落地与出口**：SS 支持 AES-GCM、ChaCha20 与两种 SS2022 密钥长度。VLESS 中转可接 SS 或已有 SOCKS5 落地，支持认证/无认证、IPv6、UDP ASSOCIATE。管理器可双向切换 SS / SOCKS5，修改 SS 加密方式、地址、端口和凭据；禁用或改名后保留出口关联。兼容 SOCKS 的旧 `servers[]` 与新版扁平配置。
- **导出**：URI、Base64 订阅、完整 Xray 客户端 JSON，以及兼容节点的 sing-box / Mihomo JSON。XHTTP 在这两个转换格式中明确拒绝，不伪装成 TCP。Mihomo Reality 配置显式启用 `support-x25519mlkem768`；落地凭据、Reality 私钥、TLS 私钥不进入下游客户端导出。
- **提交与恢复**：JSON 生成使用 jq；校验文件保留 `.json` 扩展名。真实 TCP 监听预检、注册/写入/启动失败回滚、原本不存在的状态文件恢复为不存在。重启后复查存活；已有不兼容的服务文件不会被覆盖。
- **管理与统计**：IPv6 分享地址、NAT 内外端口、日志分流、配额与恢复、统计 API 超时。交互提示等待期间产生的流量在配置重启前再次采样，不因统计内核重置而丢失这一段计数。

## 验收方法与环境

验收内核为官方 Xray **26.11.9**、sing-box **1.14.6**、Mihomo **1.19.34**。SNI 探测使用 OpenSSL 3 与支持 TLS 1.3 的 curl 8.17.0。产物中保存版本输出。

真实运行 Xray 服务端、客户端、SOCKS5 落地、HTTP 上传下载目标与 UDP echo 目标。只有本机不具备的 root 路径检查、包管理、init、cron 安装接口由隔离适配器替代；配置校验、服务进程、认证、TLS、过滤、统计 API 和网络请求均真实执行。平台适配器也保留真实启动失败和恢复过程。

新版 Xray 默认限制回环目标。测试仅在运行副本的普通 freedom 出口允许 `127.0.0.1/32`，用于连接本机 HTTP/UDP 目标；部署配置保留原策略，Reality 回落出口不放宽。证书链测试使用只供测试客户端信任的临时 CA。

## 可复现证据

下列绝对路径为本机本轮产物；目录内含随机测试凭据，保留在权限 `700` 的目录中。重跑入口、环境变量及适配范围见各目录的 `REPRODUCE.md`，每次重跑使用新目录。

| 范围 | 结果 | 证据 |
| --- | --- | --- |
| 主链路：TCP/Vision、XHTTP 四种模式、gRPC、四种 SS、SS2022 中转、2 MiB 双向与八路并发、错误 UUID/路径、回落、日志、配额、IPv6、失败恢复 | 24 项通过 | `/private/tmp/vpn-nat-e2e-10/results.json`；其中沿用的既有通过结果标有 `evidence_source`，对应 `e2e-08`、`e2e-09` |
| sing-box 原生客户端：Raw、gRPC、AES-GCM、ChaCha、SS2022 AES128/AES256 | 六项配置校验及双向/并发传输通过 | `/private/tmp/vpn-nat-native-clients-01/results.json` 与 `singbox-*` 日志 |
| Mihomo 原生客户端：同六种格式 | 六项配置校验及双向/并发传输通过 | `/private/tmp/vpn-nat-native-clients-02/results.json` |
| SOCKS5：认证/无认证、特殊字符与中文凭据、TCP/Vision / XHTTP / gRPC 中转、真实 UDP、IPv6、格式导出、错误认证不直出、取消/无效输入、SS2022 切换、禁用/改名、真实启动失败恢复、SS 安装回归、交互期间统计 | 15 项通过 | `/private/tmp/vpn-nat-socks-e2e-02/results.json`、`udp-evidence.json`、`stats-during-prompt.json` 及逐步命令日志 |
| 旧版 SNI 并行选择（风险规则调整前） | 六候选版本均选中 HTTP 200 的 Bing，排除 Amazon 503 / Yahoo 429，将 301/307 放在正常响应之后；后续新增及移除的候选不包含在该次记录中 | `/private/tmp/vpn-nat-audit/sni-selection-final.json`、`xray-installer.sh-sni-final.log`、`xray-manager.sh-sni-final.log` |

这些 SNI 状态是本机当次网络观察，其他服务器仍需重新探测；旧版测试中的 Cloudflare 目标未协商 H2。Cloudflare 已从默认值和自动候选移除。

## SNI 选择依据（2026-11-28）

- [Xray-core REALITY 配置源码](https://github.com/XTLS/Xray-core/blob/v26.10.21/infra/conf/transport_security.go) 对包含 `apple`、`icloud`、`microsoft` 的 SNI 以及 `.cn` / `.ru` / `.ir` 后缀发出封锁风险警告。自动候选与默认目标据此避开这些名称；手动检查保留兼容并显示提示。
- [Xray-core issue #6356](https://github.com/XTLS/Xray-core/issues/6356) 记录 Microsoft 在特定网络返回 8273 字节 TLS Certificate 记录，旧 REALITY 8192 字节解析上限会导致握手失败；[XTLS/REALITY PR #33](https://github.com/XTLS/REALITY/pull/33) 扩大缓冲区。Xray 26.11.9 锁定的 REALITY 依赖含 17 KiB 缓冲区，因此当前探测采用 16384 字节筛选线；排除 Microsoft 的依据是 Xray-core 风险警告及其在中国境内有服务器，而非旧缓冲区问题。
- [Xray-core issue #2360](https://github.com/XTLS/Xray-core/issues/2360) 讨论把 REALITY 非认证流量转发到 Cloudflare 边缘可能使 VPS 成为共享 CDN 的转发点。项目的精确 SNI 过滤会黑洞未知 SNI，但 Cloudflare 仍不作为默认或自动候选。
- [XTLS/REALITY README](https://github.com/XTLS/REALITY#readme) 建议选择支持 TLS 1.3、H2 且不跳转的目标，并优先靠近服务器的 IP；[RealiTLScanner README](https://github.com/XTLS/RealiTLScanner#usage) 建议在本地运行扫描，避免云 VPS 因扫描行为被标记。脚本的域名候选测试不判断 ASN 或 CNAME/CDN。

首次 Mihomo 测试能通过配置检查但 Reality 认证失败；新增混合密钥交换选项后，上表所列六项均已真实连接成功。`native-clients-01` 中的该旧失败仍保留，不作为最新结论。SOCKS5 首次运行因测试落地出口未设标签导致日志证据断言失败，补上测试出口标签后，`socks-e2e-02` 完整通过。

## 使用与复现入口

- 使用和参数说明：`README.md`。
- 主流程：`lab/runtime_e2e.py`。
- 原生客户端格式：`lab/client_formats_e2e.py`，可用 `--clients singbox` 或 `--clients mihomo` 只检查受影响客户端。
- SOCKS5 中转：`lab/socks_relay_e2e.py`。预先列出的失败方式包括认证错误、凭据转义和长度、UDP 关联、IPv6、协议切换、出口关联、意外直出、导出泄密、取消操作及重启失败。

## 使用条件与未覆盖范围

1. **Linux 部署验收尚未执行**：本机为 macOS，未提供 Docker/Podman/Linux VM。完整系统包安装、systemd/OpenRC 注册、时钟/BBR 修改和公网防火墙/NAT，需要在对应 Linux 隔离环境执行；本轮进程链路成功不替代这项验证。
2. **XHTTP TLS 使用已有证书**：检查证书到期、域名、公私钥匹配，支持 ACME 文件链接；不自动申请、续期或配置 DNS。免证书方案可选 XHTTP / Reality。
3. **SOCKS5 连接已有服务**：本轮没有新增公网 SOCKS5 入站安装角色。SOCKS5 本身不加密；需可信网络或加密隧道。UDP 要求落地支持并放行 UDP ASSOCIATE 的实际端口。配置检查不能证明远端凭据正确，使用方应完成一次实际代理请求。
4. **导出兼容边界**：XHTTP 仅导出 Xray JSON、URI、订阅；不支持的转换会明确拒绝。其他客户端/内核版本需自行进行对应配置及链路验证。安装器的客户端 JSON 为当时快照，修改后使用管理器重新导出。
5. **用量为采样累计**：配额按入站字节累计、定期采样；异常退出可能丢失少量尚未采样的数据，不作为零误差账单。

## 官方资料

- XHTTP 说明：https://github.com/XTLS/Xray-core/discussions/4113
- XHTTP / Reality 示例：https://github.com/XTLS/Xray-examples/tree/main/VLESS-XHTTP-Reality
- 传输配置：https://xtls.github.io/config/transport.html
- SOCKS 出口配置：https://github.com/XTLS/Xray-docs-next/blob/main/docs/config/outbounds/socks.md
- Mihomo / Reality 混合密钥交换相关讨论：https://github.com/MetaCubeX/mihomo/issues/3042

## 2026-12-28：客户端链路验收首版

用 Xray 26.11.9、实际导出的 Xray JSON、真实 HTTPS 回显与独立 SOCKS5 落地进程，从管理菜单跑通八个场景：正常直连、导出地址与验收目标不一致、错误外部端口、错误客户端 UUID、落地出口正确、实际走直出、落地与直出共用地址、落地认证失败。故障场景均未得到验收通过；共享出口仅报告代理请求通过，出口判为未验证。菜单验收前后配置、管理状态和 Xray 服务进程一致。

复现入口：`lab/node_verification_e2e.py`。本轮证据与复现参数：`/private/tmp/vpn-nat-node-verify-07/results.json`、`REPRODUCE.md`、逐场景服务端和客户端报告。macOS 上使用本地 TCP 转发代替供应商 NAT，使用实际进程和套接字核对监听。完整 Linux 服务、供应商 NAT、独立外网客户端和排障耗时对照仍待实测。
