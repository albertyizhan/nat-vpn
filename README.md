# Linux Xray 安装器与节点管理器

两个独立脚本，用于在 Linux 服务器上部署和维护 Xray 节点：

- `xray-installer.sh`：首次安装 Xray，并创建节点。
- `xray-manager.sh`：按节点名称查看、修改、启停和删除已有入站。

支持 Alpine（OpenRC）以及 Debian、Ubuntu、Rocky、AlmaLinux、Fedora（systemd）。需要 root、可用的软件包仓库和正在运行的 systemd/OpenRC；不支持 Windows、macOS 或没有服务管理器的精简容器。脚本不会配置云防火墙、安全组或 NAT 映射。

## 快速开始

在服务器 root 终端安装下载工具，然后下载脚本：

```sh
# Alpine
apk add --no-cache ca-certificates wget
# Debian / Ubuntu
apt-get update && apt-get install -y ca-certificates wget
# Rocky / AlmaLinux / Fedora
dnf install -y ca-certificates wget
```

```sh
wget -O /root/xray-installer.sh \
  https://raw.githubusercontent.com/albertyizhan/nat-vpn/main/xray-installer.sh
chmod 700 /root/xray-installer.sh
sh /root/xray-installer.sh
```

管理已有节点：

```sh
wget -O /root/xray-manager.sh \
  https://raw.githubusercontent.com/albertyizhan/nat-vpn/main/xray-manager.sh
chmod 700 /root/xray-manager.sh
sh /root/xray-manager.sh
```

下载后可先用 `less`、`sed` 或 `sha256sum` 检查脚本。安装器从 GitHub 获取 Xray 版本及同版本、同架构 `.dgst` 文件并校验 SHA-256；官方元数据或校验失败会停止，不会执行未经验证的压缩包。

## 节点类型

先选择直连、中转或落地，再选择传输：

| 角色 | 入站 | 出站 |
| --- | --- | --- |
| 直连 | VLESS + TCP/Reality/Vision、XHTTP/Reality、gRPC/Reality 或 XHTTP/TLS | 服务器直连 |
| 中转 | 同上 | 用户指定的 Shadowsocks 或 SOCKS5 落地 |
| 落地 | Shadowsocks（TCP） | 服务器直连 |

想免域名、免证书搭建 XHTTP：选择直连 → `2. XHTTP + Reality`，填写端口、通过检查的 SNI 和客户端连接地址即可。脚本自动生成 UUID、Reality 密钥、shortId、随机路径、回落过滤、服务端配置、导入链接和 Xray 客户端 JSON。中转也可选择同一传输。

- **TCP + Reality + Vision**：保留原默认选项，适合已有客户端。
- **XHTTP + Reality**：不需要自己的域名或证书。默认 `auto`，也可选择 `packet-up`、`stream-up`、`stream-one`；不设置 Vision flow。
- **gRPC + Reality**：供现有 gRPC 客户端使用；新建 HTTP 传输优先选择 XHTTP。内核可能提示 gRPC 已弃用。
- **XHTTP + TLS**：填写自己持有的证书域名、完整链和私钥路径。安装时检查到期时间、域名及公私钥匹配；支持 ACME `live/` 证书文件链接，但不代为申请证书或设置 DNS。保留已有续期任务，续期后重启 Xray。
- **Shadowsocks**：支持 `aes-128-gcm`、`chacha20-ietf-poly1305`、`2022-blake3-aes-128-gcm`、`2022-blake3-aes-256-gcm`。SS2022 自动生成对应长度的 Base64 密钥；中转端必须使用与落地相同的加密方式和密码。
- **SOCKS5 落地出口**：中转可连接已有 SOCKS5 服务，支持用户名/密码认证、无认证和 IPv4/IPv6/域名地址。它是中转的出口选项，客户端仍使用中转的 VLESS 节点。

可创建多个节点，但名称和内部监听端口不能冲突（包括停用节点）。默认内部端口为 Reality `443`、Shadowsocks `8388`。NAT 环境需填写内部端口和服务商/路由器映射的外部端口；映射本身由你配置。

Reality 默认先检查 `www.nvidia.com`，不合格则测试其他候选。Cloudflare、Apple、iCloud、Microsoft、Bing 和 `.cn` / `.ru` / `.ir` 域名不进入自动候选：Xray-core 会对 Apple、iCloud、Microsoft 及这些后缀发出封锁风险警告；共享 Cloudflare CDN 目标还可能让异常回落流量进入 CDN 边缘。Bing 虽不命中源码中的字面警告规则，仍是微软旗下目标，因此不作默认推荐，手动检查会显示提示。为兼容已有配置，手动检查仍可测试 `speed.cloudflare.com`，但会显示风险提示；其他 Cloudflare 域名仍拒绝。默认候选不是通用白名单，以当前服务器上的真实探测为准。

安装器和管理器使用相同的 SNI 检查：TLS 1.3、X25519、HTTP/2、证书域名与信任链，以及不超过 16384 字节的 Certificate 握手消息；OpenSSL 会请求 OCSP stapling，以便检查可能变化的目标握手记录。6 个候选并行检查：`www.amazon.com`、`www.yahoo.com`、`www.samsung.com`、`www.nvidia.com`、`www.mozilla.org`、`www.wikipedia.org`。每个通过的目标再测量三次 HTTPS 建连时间。任一次返回 4xx/5xx 等异常状态就淘汰；HTTP 2xx 目标优先于 3xx 重定向目标，同类按平均建连时间排序。排序只比较当前服务器上的基础 TLS / HTTP 条件和建连时间，不检查目标 ASN、CDN 托管情况，也不代表客户端到节点的实际速度。REALITY 官方建议目标 IP 尽量靠近服务器；当前 Xray 26.11.9 所用 REALITY 实现的目标握手缓冲区为 17 KiB，16384 字节筛选线留有余量。官方 [RealiTLScanner](https://github.com/XTLS/RealiTLScanner) 建议在本地设备运行扫描，而非在云 VPS 上扫描，以免 VPS 被标记。对自选域名还应核实其实际 IP / ASN 和是否经 CDN 代理。

只检查一个目标，不安装、不重启服务：

```sh
sh xray-installer.sh --check-sni www.nvidia.com
# 管理器也支持同一参数
sh xray-manager.sh --check-sni www.nvidia.com
```

客户端与服务器时间都必须准确，脚本会检查时间同步；NAT 需要允许出站 UDP 123，无法由容器修改时钟则应由宿主机校时。SNI 检查需要带 TLS 1.3 支持的 OpenSSL 和 curl；遇到验证失败时修复时间、CA 或网络，不要关闭证书验证。

安装器会安装所需依赖、注册 Xray 服务并尝试启用 BBR。内核不支持或容器无权修改时仅提示并继续，不会替换内核。

安装器及管理器先校验配置，再提交文件和重启；重启后还检查服务状态。首次安装未完成时清理本次新建的部署文件与程序；已有安装失败时恢复原配置、状态和服务文件，并尝试恢复原来运行的服务。已有服务文件与本次程序/配置路径不符时停止，避免覆盖其他安装。注册服务、保存文件或中断等提交阶段错误也会执行回滚。

临时配置使用 `.json` 扩展名，兼容按扩展名加载配置的内核。安装前和修改内部端口前会检查真实 TCP 监听器；同一个 Xray 进程的启停仍会影响其所有节点。平台命令成功且进程存活不等于公网可达，首次部署还需客户端确认防火墙和 NAT。

## 中转连接 SOCKS5 落地

已有 SOCKS5 落地时，在中转服务器运行安装器：选择“中转模式”→“中转”→所需 VLESS 传输；填写入站参数后，在“落地协议”中选择 `2. SOCKS5`，再填落地地址、外部端口和认证方式。IPv6 地址不加方括号。用户名和密码各为 1–255 字节，允许空格、中文和特殊符号，不允许控制字符。

修改已有中转：管理器选择节点 → `8. 修改节点配置` → `7. 中转落地协议（SS / SOCKS5）、地址、端口和认证`。可切换 SS / SOCKS5、认证/无认证以及落地地址；入站 UUID、SNI、XHTTP 路径等参数保持不变，客户端无需重新导入。配置应用会重启同一 Xray 进程。节点概览显示落地协议、地址、端口与认证类型，不显示落地账号密码。支持已有 SOCKS5 的 `servers[]` 与新版扁平配置；多落地或多认证用户的自定义配置需手动管理。

SOCKS5 不加密中转到落地的流量和认证信息，优先通过可信专网或已有加密隧道连接。需要 UDP 时，落地还必须支持 SOCKS5 `UDP ASSOCIATE` 并放行其实际 UDP 转发端口；仅开放 TCP 认证端口不够。这里接入已有 SOCKS5 服务，“落地”安装角色仍创建 Shadowsocks 服务。

导出给客户端的 VLESS 链接、订阅与 JSON 只包含连接中转所需的凭据，不包含落地 SOCKS5 账号密码。安装及应用时的 Xray 校验检查配置结构；落地服务是否可达、凭据是否正确还需通过实际代理请求确认。

## 管理器功能

管理器以入站 `tag` 作为节点名称，不提供独立用户账号。主菜单选择 `1` 后，输入列表中的节点编号或节点名称即可进入。每次操作后会回到当前节点菜单，改名后继续管理新名称，输入 `0` 返回节点列表。

节点页显示当前启停状态、停用原因、内部/外部端口、客户端地址、Reality SNI、统计与日志开关及限制设置。已启用节点显示“停用节点”，已停用节点显示“启用节点”。修改值时留空取消，限制中的 `0` 仍表示不限；UUID 和密码不会在概览中显示。

- 显示与实际传输一致的 VLESS/SS 导入链接，IPv6 地址自动加方括号。
- 修改名称、内部/外部端口、客户端地址、SNI、UUID/密码和中转 SS / SOCKS5 出口；可切换落地协议和认证方式。
- 修改 XHTTP 路径/模式或 gRPC serviceName；修改 SNI 时输入 `auto` 可重新测试候选。
- 导出 Xray JSON、兼容节点的 sing-box JSON / Mihomo JSON（可作为 YAML 加载）及 Base64 订阅。
- 检查当前配置、服务、SNI 或 TLS 证书；开关节点流量统计。
- 开启/关闭连接日志与字节统计。
- 设置最大连接数（`0` 为不限）和月流量上限（`0` 为不限）。
- 停用、启用或删除节点。

配置变更会先运行 `xray run -test -format json`，通过后才重启服务，并检查服务运行状态；启动失败会显示服务诊断、恢复原配置与状态并尝试重启。结果会明确提示原服务已恢复运行，或文件已恢复但服务仍未运行。systemd 环境会同时显示最近 20 条服务日志；OpenRC 环境会提示检查服务脚本中的日志路径。重启会中断同一 Xray 进程中所有节点的现有连接。

## 验收客户端链路

节点要交给别人用，或换了端口、落地之后，在管理器选择该节点 → **16. 验收客户端链路**。首版覆盖安装器创建的单凭据 **TCP / Reality / Vision** 节点，支持直连和单 SOCKS5 落地。

1. 准备一个你控制的 HTTPS URL：有效证书，不重定向，返回 HTTP 200，正文只包含请求来源 IPv4 或 IPv6。使用服务端看到的地址；不要回显客户端可自行填写的请求头。菜单会核对实际 Xray 监听；中转节点还会实测当前 SOCKS5 设置，并尝试取得中转机直出基准。此操作不修改配置、不重启 Xray。
2. 用菜单 **13** 导出准备交付的 Xray JSON。在独立网络的客户端上放好它和 `xray-verify-client.py`，安装 Python 3、curl 和 Xray，再执行菜单给出的命令。命令默认使用 PATH 中的 `xray`；也可在客户端设置 `XRAY_BIN` 指向该二进制。文件名不是 `client.json` 时替换命令里的文件名；如果导出的本地 SOCKS 端口已被占用，先关闭占用它的客户端。
3. 根据结果行动：**外部 TCP 不通**，查客户端地址、端口映射和防火墙；**TCP 通但代理请求失败**，核对客户端配置、回显服务和服务器端的 SOCKS5 结果；**代理请求通过**，表示这份 Xray JSON 在当前客户端网络上实际完成了 HTTPS 请求。

中转节点还需比对出口：只有客户端请求来源与 SOCKS5 基准一致、且区别于中转机直出，才报告出口比对通过。两端共用出口 IP、无法取得基准或没有从外部跑客户端时，相应环节标为**未验证**。比对的是出口 IP，无法区分共享同一出口的设备。客户端退出码：`0` 通过、`1` 失败、`2` 请求通过但中转出口未验证。回显服务只接收测试请求，不接收客户端配置或落地凭据。

## 导出客户端配置

安装成功后，`/etc/xray/client-节点名称.json` 是当时参数的 Xray 客户端快照，默认 SOCKS5 监听 `127.0.0.1:10808`。节点改名或修改参数后，用管理器菜单 `13` 重新导出；安装时的快照不会自动更新。删除节点时会删除与它关联的安装器快照，已有连接日志保留。

也可直接导出；输入 `y` 确认显示凭据后，标准输出只包含配置，适合重定向：

```sh
umask 077
sh /root/xray-manager.sh --export xray MyNode > client.json
sh /root/xray-manager.sh --export singbox MyNode > sing-box.json
sh /root/xray-manager.sh --export mihomo MyNode > mihomo.json
sh /root/xray-manager.sh --export subscription MyNode > subscription.txt
```

| 格式 | TCP/Reality/Vision | gRPC/Reality | XHTTP/Reality 或 XHTTP/TLS | 单密码 SS / SS2022 |
| --- | --- | --- | --- | --- |
| 分享链接、Base64 订阅、Xray JSON | 支持 | 支持 | 支持，包含路径与模式 | 支持 |
| sing-box JSON、Mihomo JSON | 支持 | 支持 | 本工具暂不转换，请使用 Xray JSON/分享链接 | 支持 |

导出不包含服务端 Reality 私钥或 TLS 私钥。Xray JSON 会再通过当前内核校验；客户端仍需支持选中的传输。多凭据入站不会被错误导出为单一节点；未知传输会明确拒绝。XHTTP 不会降级导出成 TCP。

Mihomo 的 Reality 导出包含 `support-x25519mlkem768: true`，用于与当前 Xray 的混合密钥交换兼容；Xray 26.11.9、sing-box 1.14.6、Mihomo 1.19.34 已完成原生客户端链路验收。使用其他内核版本时，以其配置校验与实际连接结果为准。

## 统计、日志与限制

StatsService 记录每个入站的累计上行/下行字节，不是抓包计费，也不是每个 HTTP 请求的精确数量。启用统计、日志、月流量或连接限制后，管理器会安装每分钟运行的 root crontab 采样任务，并按发行版启用 `cron`/`crond`。

- **月流量**：按 UTC 周期、上行加下行计算 GiB；达到上限后停用整个节点，最多可能多出一个采样间隔的流量。重置日为 `1–31`，不存在的日期按月末处理。新周期只自动恢复因月流量超限停用的节点。
- **最大连接数**：仅适用于 TCP 节点，是每分钟检查的软限制；统计本机 `ESTABLISHED` 连接，包含本地连接，不代表人数。超限后停用节点，不会即时拒绝第 N+1 条连接；UDP、Mux 和共享端口节点不接受非零限制。
- **连接日志**：节点日志只保存目标（域名/IP:端口）和状态，不保存 URL、查询参数或正文。原始 access log 仍可能包含来源地址；日志默认权限为目录 `700`、文件 `600`，不会自动轮转，请自行管理磁盘空间。

统计 API 仅绑定本机回环地址，不对公网开放。每分钟采样前异常退出、重启或掉电可能造成少量统计丢失，不适合作为零误差账单。

## 文件与服务

- 配置：`/etc/xray/config.json`
- 管理状态：`/etc/xray/manager-state.json`
- 原始访问日志：`/etc/xray/logs/access.log`
- 节点日志：`/etc/xray/logs/<节点名>-connections.log`
- 管理器采样副本：`/etc/xray/manager.sh`
- 安装时客户端快照：`/etc/xray/client-<节点名称>.json`（凭据文件，权限 `600`）

Alpine：

```sh
rc-service xray status
rc-service xray restart
```

systemd：

```sh
systemctl status xray
systemctl restart xray
journalctl -u xray
```

请自行放行实际监听端口（Reality/SS 为 TCP）及 NAT 映射端口。RPM 系统遇到权限拒绝时，应检查 `journalctl -u xray` 和 SELinux 审计日志，不要直接关闭 SELinux。

## Reality 回落过滤

受管理的 Reality 节点会生成仅监听 `127.0.0.1` 的独立回落入口，并将未匹配的回落导向 `blackhole`，避免借共享 CDN 回落访问其他域名。允许回落必须同时满足精确 SNI、目标端口 `443` 和 TLS 嗅探协议；无 SNI、未知 SNI、明文 TCP 或其他端口都会被黑洞丢弃。初始目标使用回环 IP，只有通过 TLS 嗅探与允许规则后才按 SNI 改写目标，防止没有嗅探结果时误中默认域名。过滤端口从 `20000–65535` 自动分配，避开已有配置（包括端口范围）和停用节点保留端口；请勿手动使用 `reality-filter-` 标签前缀。

该措施不是全局限速或 DDoS 防护，也不会阻止访问允许的目标。已有节点需更新管理脚本并执行一次应用配置的操作（例如修改 SNI）后才会生效；仅替换脚本不会立即改变正在运行的服务。

## 已移除 HY2

当前版本创建和管理上述 VLESS、Shadowsocks 组合，以及连接已有 SOCKS5 落地的中转出口。更新脚本不会自动删除服务器已有的 HY2 入站、证书、Cloudflare 凭据或旧续期任务；如需清理，请先备份并手动处理关联配置，避免影响现有 VLESS 节点。

## 独立环境验收

```sh
XRAY_BIN=/absolute/path/to/xray python3 lab/runtime_e2e.py --output /private/tmp/vpn-nat-acceptance
```

流程运行真实 Xray 服务端与客户端，覆盖大文件上传下载、并发、XHTTP 各模式、SS2022 中转、错误凭据/路径、回落过滤、管理操作、失败恢复、统计、配额及日志。输出目录保留步骤、配置、日志、结果和复现命令；内含随机测试凭据，目录权限 `700`。`E2E_SNI` 可指定当前网络可用目标，macOS 可通过 `E2E_CURL` 指向支持 TLS 1.3 的 curl。

测试只替换本机不具备的 root、包管理、服务与 cron 接口；服务适配器仍启动真实 Xray。新版内核默认拒绝访问回环目标，因此仅在运行副本中允许本地 HTTP 验收目标，部署文件保留原策略。完整 Linux 包安装、systemd/OpenRC 注册及公网 NAT 仍须在相应环境验收。

SOCKS5 中转验收使用真实 Xray SOCKS5 落地、VLESS 服务端/客户端、HTTP 大文件与 UDP 目标；覆盖认证、无认证、IPv6、SS2022 切换、错误凭据、失败恢复和交互期间流量统计：

```sh
XRAY_BIN=/absolute/path/to/xray python3 lab/socks_relay_e2e.py --output /private/tmp/vpn-nat-socks-acceptance
```

客户端格式验收从主流程的产物目录读取节点，另起独立端口，用真实 sing-box / Mihomo 检查导出并上传、下载、并发请求：

```sh
XRAY_BIN=/absolute/path/to/xray \
SINGBOX_BIN=/absolute/path/to/sing-box MIHOMO_BIN=/absolute/path/to/mihomo \
python3 lab/client_formats_e2e.py \
  --source /private/tmp/vpn-nat-acceptance --output /private/tmp/vpn-nat-client-acceptance
```

需要只验证一种客户端时加 `--clients singbox` 或 `--clients mihomo`。各次输出目录必须是新目录，保留复现说明、步骤、配置、运行日志和 `results.json`；完整范围及本次证据见 `AUDIT.md`。

链路验收菜单与客户端检查可在隔离环境运行（验收脚本需要支持 TLS 1.3 的 Python，用于启动本地回显和 Reality 目标）：

```sh
XRAY_BIN=/absolute/path/to/xray python3 lab/node_verification_e2e.py \
  --output /private/tmp/vpn-nat-node-verification
```

本地流程使用 HTTPS 回显、真实 Xray 与本地 TCP 转发验证内外端口、错误客户端参数及 SOCKS5 认证。指定测试主机拥有的另一个本地 IP（`E2E_LANDING_SOURCE`）可额外覆盖落地和直出地址不同、流量走错出口的场景。

公网验收在带真实映射的隔离 Linux 主机上进行，用不同网络的客户端复测：正常节点应通过；错误外部端口应停在 TCP；错误客户端 UUID 应停在代理请求；错误 SOCKS5 密码应在服务器端报认证失败，且客户端请求不得通过。用相同四个场景对照旧诊断与新流程，记录操作者从开始到确认正确故障环节的用时。
