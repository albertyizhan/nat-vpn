#!/bin/sh
set -eu
export LC_ALL=C
MAIN_PID=$$

# Interactive Linux Xray installer.
# Modes:
#   1 direct  - VLESS+Reality -> freedom
#   2 relay   - relay (VLESS -> SS/SOCKS5) or landing (SS -> freedom)

XRAY_DIR="${XRAY_DIR:-/etc/xray}"
XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
SERVICE_NAME="xray"
WORK_DIR=""
GENERATED_CONFIG=""
CANDIDATE_CONFIG=""
STAGE_DIR=""
CANDIDATE_STATE=""
PREVIOUS_CONFIG=""
CREATION_LOCK=""
PREVIOUS_SERVICE=""
SERVICE_FILE=""
SERVICE_WAS_PRESENT=0
XRAY_WAS_PRESENT=0
XRAY_INSTALLED=0
INSTALL_COMMIT=0
INSTALL_OK=0
STATE_WAS_PRESENT=0
SERVICE_WAS_ACTIVE=0
SERVICE_ENABLED_BY_INSTALL=0
CLIENT_EXPORT_STARTED=0
XRAY_VERSION="${XRAY_VERSION:-}"
PUBLIC_PORT="${PUBLIC_PORT:-}"
LISTEN_PORT="${LISTEN_PORT:-}"
SERVER_NAME="${SERVER_NAME:-www.nvidia.com}"
PUBLIC_HOST=""
NODE_NAME=""

die() { echo "错误: $*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "请使用 root 运行"; }

# Keep platform helpers in both scripts so each remains independently runnable.
detect_platform() {
  [ "$(uname -s)" = Linux ] || die "仅支持 Linux。"
  [ -r /etc/os-release ] || die "缺少 /etc/os-release，无法识别发行版。"
  . /etc/os-release
  case "$ID" in
    alpine) PKG=apk; TIME_SERVICE=chronyd; CRON_SERVICE=crond ;;
    debian|ubuntu) PKG=apt; TIME_SERVICE=chrony; CRON_SERVICE=cron ;;
    rocky|almalinux|fedora) PKG=dnf; TIME_SERVICE=chronyd; CRON_SERVICE=crond ;;
    *) die "不支持的发行版: $ID（支持 Alpine、Debian、Ubuntu、Rocky、AlmaLinux、Fedora）。" ;;
  esac
  if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    INIT=systemd
  elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
    INIT=openrc
  else
    die "需要运行中的 systemd 或 OpenRC；不支持无服务管理器的容器。"
  fi
}
install_packages() {
  case "$PKG" in
    apk) apk add --no-cache "$@" ;;
    apt) apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" ;;
    dnf) dnf install -y "$@" ;;
  esac
}
service_action() {
  if [ "$INIT" = systemd ]; then
    case "$2" in
      status) systemctl is-active --quiet "$1" ;;
      *) systemctl "$2" "$1" ;;
    esac
  else
    rc-service "$1" "$2"
  fi
}
service_enable() {
  if [ "$INIT" = systemd ]; then systemctl enable "$1"; else rc-update add "$1" default; fi
}
ensure_cron() {
  case "$PKG" in
    apk) command -v crontab >/dev/null 2>&1 || install_packages busybox ;;
    apt) install_packages cron ;;
    dnf) install_packages cronie ;;
  esac
  service_enable "$CRON_SERVICE"
  service_action "$CRON_SERVICE" status >/dev/null 2>&1 || service_action "$CRON_SERVICE" start
}

enable_bbr() {
  local available old_qdisc old_cc
  echo "检测 BBR 支持..."
  if ! command -v sysctl >/dev/null 2>&1; then
    echo "警告: 缺少 sysctl，跳过 BBR。" >&2
    return 0
  fi
  # A supported module may not yet be loaded, so try it before checking.
  if command -v modprobe >/dev/null 2>&1; then
    modprobe tcp_bbr >/dev/null 2>&1 || :
  fi
  available="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)" || available=""
  case " $available " in
    *" bbr "*) ;;
    *) echo "警告: 当前内核不提供 BBR，跳过；不会自动更换内核。" >&2; return 0 ;;
  esac
  old_qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null)" || old_qdisc=""
  old_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" || old_cc=""
  if [ -n "$old_qdisc" ]; then
    sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 ||
      echo "警告: 无法设置 fq，继续尝试开启 BBR。" >&2
  else
    echo "提示: 当前环境未暴露 default_qdisc，跳过 fq 设置。"
  fi
  if ! sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 ||
     [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" != bbr ]; then
    [ -z "$old_qdisc" ] || sysctl -w "net.core.default_qdisc=$old_qdisc" >/dev/null 2>&1 || :
    [ -z "$old_cc" ] || sysctl -w "net.ipv4.tcp_congestion_control=$old_cc" >/dev/null 2>&1 || :
    echo "警告: 无法开启 BBR（容器可能需要宿主机配置），未写入持久化配置。" >&2
    return 0
  fi
  trusted_path /etc/sysctl.d dir
  trusted_path /etc/sysctl.d/99-xray-bbr.conf file
  if ! mkdir -p /etc/sysctl.d || ! (
    umask 022
    {
      if [ "$(sysctl -n net.core.default_qdisc 2>/dev/null)" = fq ]; then
        printf '%s\n' 'net.core.default_qdisc = fq'
      fi
      printf '%s\n' 'net.ipv4.tcp_congestion_control = bbr'
    } > /etc/sysctl.d/99-xray-bbr.conf
  ); then
    echo "警告: BBR 已开启，但持久化配置写入失败。" >&2
    return 0
  fi
  echo "BBR 已开启并验证，持久化配置: /etc/sysctl.d/99-xray-bbr.conf"
}

trusted_path() {
  local path="$1" kind="${2:-any}" part owner mode child=0
  case "$path" in
    /*) ;;
    *) die "路径必须为绝对路径: $path" ;;
  esac
  if [ -e "$path" ]; then
    case "$kind" in
      file) [ -f "$path" ] || die "需要普通文件路径: $path" ;;
      dir) [ -d "$path" ] || die "需要目录路径: $path" ;;
    esac
  fi
  case "$path" in
    *[!A-Za-z0-9_./-]*|*//*|*/../*|*/./*|*/..|*/.|*/)
      die "路径仅允许字母、数字、下划线、点、连字符和单个斜杠: $path" ;;
  esac
  part="$path"
  while :; do
    [ ! -L "$part" ] || die "不能使用符号链接路径: $part"
    if [ -e "$part" ]; then
      [ -d "$part" ] || [ -f "$part" ] || die "路径不是普通文件或目录: $part"
      owner="$(stat -c %u "$part")"
      mode="$(stat -c %a "$part")"
      [ "$owner" = 0 ] || die "路径必须属于 root: $part"
      if [ "$((0$mode & 022))" -ne 0 ]; then
        # A root-owned child under a sticky temporary directory cannot be replaced by other users.
        [ "$child" = 1 ] && [ -d "$part" ] && [ "$((0$mode & 01000))" -ne 0 ] ||
          die "路径不能允许组或其他用户写入: $part"
      fi
      if [ -f "$part" ]; then
        [ "$(stat -c %h "$part")" = 1 ] || die "不能写入硬链接文件: $part"
      fi
      child=1
    else
      child=0
    fi
    [ "$part" != / ] || break
    part="${part%/*}"
    [ -n "$part" ] || part=/
  done
}
validate_reality_server_name() {
  sni_valid "$SERVER_NAME" || die "Reality SNI 格式无效；Cloudflare 仅允许 speed.cloudflare.com。"
}
valid_number() {
  case "$1" in ''|*[!0-9]*|0[0-9]*) return 1 ;; esac
  [ "${#1}" -le 9 ]
}
valid_port() { valid_number "$1" && [ "$1" -gt 0 ] && [ "$1" -le 65535 ]; }
socks_credential_valid() {
  [ "${#1}" -ge 1 ] && [ "${#1}" -le 255 ] &&
    ! printf '%s' "$1" | grep -q '[[:cntrl:]]'
}
# Reject an already-listening port before interrupting any working node.
port_in_use() {
  local listeners
  if command -v ss >/dev/null 2>&1; then
    listeners="$(ss -Hlnt "sport = :$1")" || die '无法读取系统 TCP 监听端口。'
    [ -n "$listeners" ]
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$1" -sTCP:LISTEN -t >/dev/null 2>&1
  else
    die '缺少 ss，请安装 iproute2（Alpine: iproute2-ss；RPM: iproute）。'
  fi
}
ask() {
  prompt="$1"
  default="${2:-}"
  if [ -n "$default" ]; then
    printf "%s（默认 %s，回车使用默认值）: " "$prompt" "$default" >&2
  else
    printf "%s: " "$prompt" >&2
  fi
  if ! IFS= read -r answer; then
    # ask() is commonly executed in $(...), so signal the parent shell too.
    kill -TERM "$MAIN_PID" 2>/dev/null || true
    exit 143
  fi
  printf "%s" "${answer:-$default}"
}
ask_port() {
  local value
  while :; do
    value="$(ask "$1" "${2:-}")"
    case "$value" in
      ''|*[!0-9]*) echo "请输入 1–65535 的端口号。" >&2; continue ;;
    esac
    if valid_port "$value"; then
      printf "%s" "$value"
      return
    fi
    echo "请输入 1–65535 的端口号。" >&2
  done
}
ask_node_name() {
  local value
  while :; do
    value="$(ask "节点名称（英文字母开头，只能包含英文字母和数字）")"
    printf '%s\n' "$value" | grep -Eq '^[A-Za-z][A-Za-z0-9]*$' &&
      { printf '%s' "$value"; return; }
    echo "名称无效：必须以英文字母开头，后续只能使用英文字母和数字。" >&2
  done
}
ask_endpoint() {
  local value
  while :; do
    value="$(ask "$1" "${2:-}")"
    valid_host "$value" &&
      { printf '%s' "$value"; return; }
    echo "请输入有效 IPv4、IPv6（不加方括号）或完整域名。" >&2
  done
}
ask_secret() {
  local value
  while :; do
    value="$(ask "$1")"
    printf '%s\n' "$value" | grep -Eq '^[A-Za-z0-9._~+/=-]+$' &&
      { printf '%s' "$value"; return; }
    echo "密钥包含不安全字符，请使用字母、数字和常见密码字符。" >&2
  done
}
fetch_to() {
  local output="$1" url="$2"
  timeout 180 wget --timeout=15 --tries=2 -O "$output" "$url"
}
fetch_text() {
  output="$1"; url="$2"
  fetch_to "$output" "$url"
  tr -d '\r' < "$output"
}
rand_hex() { openssl rand -hex "$1"; }
rand_password() { openssl rand -base64 24 | tr -d '=+/'; }
domain_valid() {
  [ "${#1}" -le 253 ] || return 1
  printf '%s\n' "$1" | LC_ALL=C grep -Eq '^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$' || return 1
  printf '%s\n' "$1" | awk -F. '{for(i=1;i<=NF;i++) if(length($i)>63) exit 1}'
}
sni_valid() {
  domain_valid "$1" || return 1
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    speed.cloudflare.com) return 0 ;;
    *cloudflare*) return 1 ;;
  esac
}
is_sni_discouraged() {
  local host
  host="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$host" in
    *cloudflare*|*apple*|*icloud*|*microsoft*|bing.com|*.bing.com|*.cn|*.ru|*.ir) return 0 ;;
  esac
  return 1
}
warn_sni_risk() {
  local host
  host="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$host" in
    *cloudflare*) echo "$host: 风险提示：Cloudflare 是共享 CDN 目标，异常回落可能转发到 CDN 边缘；不作为自动候选。" >&2 ;;
    bing.com|*.bing.com) echo "$host: 风险提示：Bing 属于 Microsoft；虽未命中 Xray-core 的字面警告规则，仍不作为自动候选。" >&2 ;;
    *apple*|*icloud*|*microsoft*|*.cn|*.ru|*.ir)
      echo "$host: Xray-core 会对此 SNI 输出增加 IP 封锁风险的警告；不作为自动候选。" >&2 ;;
  esac
}
probe_sni() {
  local host log cert_hex cert_bytes sample timings elapsed total=0 ip code priority=0
  host="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  warn_sni_risk "$host"
  sni_valid "$host" || { echo "$host: 域名无效；Cloudflare 仅允许 speed.cloudflare.com。" >&2; return 1; }
  log="${SNI_PROBE_LOG:-$WORK_DIR/sni-probe.txt}"
  for tool in timeout openssl curl; do
    command -v "$tool" >/dev/null 2>&1 || { echo "缺少 SNI 检查依赖: $tool" >&2; return 1; }
  done
  timeout 10 openssl s_client -connect "$host:443" -servername "$host" \
    -tls1_3 -groups X25519 -alpn h2 -status -verify_hostname "$host" \
    -verify_return_error -msg < /dev/null > "$log" 2>&1 || true
  if ! grep -q 'ALPN protocol: h2' "$log" ||
     ! grep -q 'Verify return code: 0 (ok)' "$log" ||
     ! grep -Eq '^<<< .*Finished' "$log"; then
    echo "$host: TLS 1.3 / X25519 / H2 / 证书检查失败或超时。" >&2
    echo "OpenSSL: $(openssl version)" >&2
    grep -E 'verify error|Verification error|error:|errno=|unknown option|Unknown option' "$log" | head -n 2 >&2 || true
    return 1
  fi
  cert_hex="$(awk '/^<<< .*], Certificate$/ {
    for (i=1;i<=NF;i++) if ($i=="[length") {
      v=$(i+1); gsub(/[^0-9a-fA-F]/,"",v); print v; exit
    }
  }' "$log")"
  case "$cert_hex" in
    ''|*[!0-9a-fA-F]*)
      echo "$host: 无法判断证书消息大小；$(openssl version)。未放宽验证。" >&2
      return 1 ;;
  esac
  cert_bytes="$(printf '%d' "0x$cert_hex")"
  [ "$cert_bytes" -le 16384 ] || {
    echo "$host: Certificate 握手消息 ${cert_bytes} 字节，超过筛选上限 16384。" >&2; return 1;
  }
  sample=0
  while [ "$sample" -lt 3 ]; do
    timings="$(curl --noproxy '*' --connect-timeout 5 --max-time 8 \
      --tlsv1.3 --tls-max 1.3 -sS -o /dev/null \
      -w '%{time_appconnect}\t%{remote_ip}\t%{http_code}' "https://$host/" 2>>"$log")" || {
      echo "$host: 第 $((sample+1)) 次 HTTPS 测量失败。" >&2; tail -n 2 "$log" >&2; return 1;
    }
    code="$(printf '%s\n' "$timings" | cut -f3)"
    case "$code" in
      2[0-9][0-9]) ;;
      3[0-9][0-9]) priority=1 ;;
      *) echo "$host: HTTPS 返回 $code，目标异常或拒绝访问，不推荐使用。" >&2; return 1 ;;
    esac
    elapsed="$(printf '%s\n' "$timings" | cut -f1)"
    printf '%s\n' "$elapsed" | grep -Eq '^[0-9]+\.[0-9]+$' || return 1
    total="$(awk -v a="$total" -v b="$elapsed" 'BEGIN {printf "%.6f",a+b}')"
    sample=$((sample+1))
  done
  elapsed="$(awk -v n="$total" 'BEGIN {printf "%.6f",n/3}')"
  ip="$(printf '%s\n' "$timings" | cut -f2)"
  code="$(printf '%s\n' "$timings" | cut -f3)"
  echo "$host: 通过；三次平均 TLS 建连 ${elapsed}s；IP $ip；HTTP $code；证书 ${cert_bytes} 字节。" >&2
  printf '%s\t%s\t%s\n' "$elapsed" "$host" "$priority"
}
choose_reality_sni() {
  local mode host selected choice recommended index jobs
  SERVER_NAME="$(printf '%s' "$SERVER_NAME" | tr '[:upper:]' '[:lower:]')"
  echo "Reality 目标/SNI：默认 $SERVER_NAME；Cloudflare 与 Xray-core 风险域名不进入自动候选。"
  mode="$(ask '1. 检查默认目标  2. 并行测试候选并推荐  3. 手动输入 SNI' 1)"
  case "$mode" in
    1)
      if is_sni_discouraged "$SERVER_NAME"; then
        warn_sni_risk "$SERVER_NAME"
        echo "当前目标不作为默认选择，开始测试非风险候选。"
      elif probe_sni "$SERVER_NAME" > "$WORK_DIR/sni-results.tsv"; then return
      else echo "默认目标未通过检查，开始测试其他候选。"; fi ;;
    2|3) ;;
    *) die "SNI 模式只能是 1、2 或 3。" ;;
  esac
  case "$mode" in
    1|2)
      : > "$WORK_DIR/sni-results.tsv"
      echo "正在并行检查 6 个候选，每个测量三次；最多约 40 秒。"
      index=0; jobs=""
      for host in www.amazon.com www.yahoo.com www.samsung.com www.nvidia.com www.mozilla.org www.wikipedia.org; do
        index=$((index+1))
        (SNI_PROBE_LOG="$WORK_DIR/sni-probe-$index.txt"; probe_sni "$host" >> "$WORK_DIR/sni-results.tsv") &
        jobs="$jobs $!"
      done
      for index in $jobs; do wait "$index" || true; done
      LC_ALL=C sort -k3,3n -k1,1n "$WORK_DIR/sni-results.tsv" > "$WORK_DIR/sni-ranked.tsv"
      if [ -s "$WORK_DIR/sni-ranked.tsv" ]; then
        recommended="$(awk 'NR==1 {print $2}' "$WORK_DIR/sni-ranked.tsv")"
        echo "按当前网络排序第一: $recommended（优先 HTTP 正常响应，再比较三次平均 TLS 时间；排序不检查目标 ASN/CDN，也不代表客户端端到端速度）。"
        awk '{printf "  %d. %s (%ss, %s)\n",NR,$2,$1,($3==0?"正常响应":"重定向")}' "$WORK_DIR/sni-ranked.tsv"
        echo "  0. 手动输入"
        while :; do
          choice="$(ask '选择候选编号' 1)"
          case "$choice" in
            0) break ;;
            ''|*[!0-9]*) echo "请输入列表中的编号。" ;;
            *)
              selected="$(awk -v n="$choice" 'NR==n {print $2}' "$WORK_DIR/sni-ranked.tsv")"
              if [ -n "$selected" ]; then SERVER_NAME="$selected"; return; fi
              echo "编号无效。" ;;
          esac
        done
      else
        echo "没有候选通过检查，请手动输入其他目标。"
      fi ;;
  esac
  while :; do
    host="$(ask '自定义 SNI 域名（目标同为此域名:443）' "$SERVER_NAME" | tr '[:upper:]' '[:lower:]')"
    if probe_sni "$host" > "$WORK_DIR/sni-results.tsv"; then SERVER_NAME="$host"; return; fi
    echo "目标未通过检查，请换一个域名。"
  done
}

uri() { jq -rn --arg v "$1" '$v | @uri'; }
valid_host() {
  case "$1" in
    *:*) printf '%s\n' "$1" | awk -F: '
      /[^0-9a-fA-F:]/ || /:::/ {exit 1}
      {n=split($0,a,"::"); if(n>2 || NF<3 || NF>9) exit 1;
       groups=0; for(i=1;i<=NF;i++) {if(length($i)>4) exit 1; if($i!="") groups++}
       if(n==1 && groups!=8) exit 1; if(n==2 && groups>=8) exit 1;
       if(n==1 && ($1=="" || $NF=="")) exit 1;
       if(n==2 && substr($0,1,1)==":" && substr($0,1,2)!="::") exit 1;
       if(n==2 && substr($0,length($0),1)==":" && substr($0,length($0)-1)!="::") exit 1; }' ;;
    *[!0-9.]* ) [ "$1" = localhost ] || domain_valid "$1" ;;
    *) printf '%s\n' "$1" | awk -F. 'NF!=4 {exit 1} {for(i=1;i<=NF;i++) if($i=="" || $i>255 || (length($i)>1 && substr($i,1,1)=="0")) exit 1}' ;;
  esac
}

# Build an outbound from one server inbound; never export private keys or server-only fields.
client_outbound() {
  local inbound="$1" host="$2" port="$3" public="" private security network
  valid_host "$host" || die "客户端地址无效。"
  valid_port "$port" || die "客户端端口无效。"
  security="$(printf '%s' "$inbound" | jq -r '.streamSettings.security // "none"')"
  network="$(printf '%s' "$inbound" | jq -r '.streamSettings.network // "raw"')"
  case "$network" in raw|tcp|xhttp|grpc) ;; *) die "不支持导出此传输: $network；未转换成 TCP。" ;; esac
  if [ "$security" = reality ]; then
    private="$(printf '%s' "$inbound" | jq -er '.streamSettings.realitySettings.privateKey')"
    public="$("$XRAY_BIN" x25519 -i "$private" | awk -F: '
      {key=tolower($1);gsub(/[[:space:]()]/,"",key)}
      key=="publickey" || key=="passwordpublickey" || key=="password" {
        gsub(/[[:space:]]/,"",$2);print $2;exit}')"
    printf '%s\n' "$public" | grep -Eq '^[A-Za-z0-9_-]{43}$' || die "无法推导有效 Reality 公钥。"
  fi
  printf '%s\n' "$inbound" | jq -e --arg host "$host" --argjson port "$port" --arg public "$public" '
    if .protocol=="shadowsocks" then
      if (.settings.method // "")=="" or (.settings.password // "")=="" then error("Not a single-password SS node") else
      {tag:"proxy",protocol,settings:{servers:[{address:$host,port:$port,method:.settings.method,password:.settings.password}]}} end
    elif .protocol=="vless" then
      if (.settings.clients|length)!=1 then error("Select a single-credential node") else . end |
      . as $i | (.streamSettings // {}) as $s |
      {tag:"proxy",protocol:"vless",settings:{vnext:[{address:$host,port:$port,
        users:[{id:$i.settings.clients[0].id,encryption:"none"} +
          (if ($i.settings.clients[0].flow // "")!="" then {flow:$i.settings.clients[0].flow} else {} end)]}]},
       streamSettings:({network:($s.network // "raw"),security:($s.security // "none")} +
        (if $s.security=="reality" then {realitySettings:{serverName:$s.realitySettings.serverNames[0],
          fingerprint:"chrome",publicKey:$public,shortId:($s.realitySettings.shortIds[0] // "")}}
         elif $s.security=="tls" then {tlsSettings:{serverName:$s.tlsSettings.serverName,fingerprint:"chrome",alpn:($s.tlsSettings.alpn // ["h2","http/1.1"])}}
         else error("Refusing unencrypted VLESS export") end) +
        (if $s.network=="xhttp" then {xhttpSettings:($s.xhttpSettings // {path:"/",mode:"auto"})}
         elif $s.network=="grpc" then {grpcSettings:($s.grpcSettings // {})} else {} end))}
    else error("Unsupported protocol") end'
}
client_link() {
  local outbound="$1" name="$2" host port id flow security sni public sid network query method password userinfo
  host="$(printf '%s' "$outbound" | jq -r '(.settings.vnext // .settings.servers)[0].address')"
  port="$(printf '%s' "$outbound" | jq -r '(.settings.vnext // .settings.servers)[0].port')"
  case "$host" in *:*) host="[$host]" ;; esac
  if [ "$(printf '%s' "$outbound" | jq -r '.protocol')" = shadowsocks ]; then
    method="$(printf '%s' "$outbound" | jq -r '.settings.servers[0].method')"
    password="$(printf '%s' "$outbound" | jq -r '.settings.servers[0].password')"
    case "$method" in
      2022-*) userinfo="$(uri "$method"):$(uri "$password")" ;;
      *) userinfo="$(printf '%s' "$method:$password" | base64 | tr '+/' '-_' | tr -d '\n=')" ;;
    esac
    printf 'ss://%s@%s:%s#%s\n' "$userinfo" "$host" "$port" "$(uri "$name")"
    return
  fi
  id="$(printf '%s' "$outbound" | jq -r '.settings.vnext[0].users[0].id')"
  flow="$(printf '%s' "$outbound" | jq -r '.settings.vnext[0].users[0].flow // ""')"
  security="$(printf '%s' "$outbound" | jq -r '.streamSettings.security')"
  network="$(printf '%s' "$outbound" | jq -r '.streamSettings.network')"
  [ "$network" != raw ] || network=tcp
  query="encryption=none&security=$security&type=$network&fp=chrome"
  [ -z "$flow" ] || query="$query&flow=$(uri "$flow")"
  if [ "$security" = reality ]; then
    sni="$(printf '%s' "$outbound" | jq -r '.streamSettings.realitySettings.serverName')"
    public="$(printf '%s' "$outbound" | jq -r '.streamSettings.realitySettings.publicKey')"
    sid="$(printf '%s' "$outbound" | jq -r '.streamSettings.realitySettings.shortId')"
    query="$query&sni=$(uri "$sni")&pbk=$(uri "$public")&sid=$(uri "$sid")"
  else
    sni="$(printf '%s' "$outbound" | jq -r '.streamSettings.tlsSettings.serverName')"
    query="$query&sni=$(uri "$sni")&alpn=h2%2Chttp%2F1.1"
  fi
  case "$network" in
    xhttp)
      query="$query&path=$(uri "$(printf '%s' "$outbound" | jq -r '.streamSettings.xhttpSettings.path // "/"')")&mode=$(uri "$(printf '%s' "$outbound" | jq -r '.streamSettings.xhttpSettings.mode // "auto"')")"
      host="$(printf '%s' "$outbound" | jq -r '.streamSettings.xhttpSettings.host // ""')"
      [ -z "$host" ] || query="$query&host=$(uri "$host")"
      if printf '%s' "$outbound" | jq -e '.streamSettings.xhttpSettings.extra!=null' >/dev/null; then
        query="$query&extra=$(uri "$(printf '%s' "$outbound" | jq -c '.streamSettings.xhttpSettings.extra')")"
      fi ;;
    grpc) query="$query&serviceName=$(uri "$(printf '%s' "$outbound" | jq -r '.streamSettings.grpcSettings.serviceName // ""')")" ;;
  esac
  host="$(printf '%s' "$outbound" | jq -r '.settings.vnext[0].address')"
  case "$host" in *:*) host="[$host]" ;; esac
  printf 'vless://%s@%s:%s?%s#%s\n' "$(uri "$id")" "$host" "$port" "$query" "$(uri "$name")"
}
render_client() {
  local format="$1" outbound="$2" name="$3"
  case "$format" in
    uri) client_link "$outbound" "$name" ;;
    subscription) client_link "$outbound" "$name" | base64 | tr -d '\n'; printf '\n' ;;
    xray)
      printf '%s\n' "$outbound" | jq '{log:{loglevel:"warning"},inbounds:[{tag:"local",listen:"127.0.0.1",port:10808,protocol:"socks",settings:{auth:"noauth",udp:true}}],outbounds:[.]}' ;;
    singbox|mihomo)
      printf '%s\n' "$outbound" | jq -e --arg format "$format" --arg name "$name" '
        . as $o | (.settings.vnext // .settings.servers)[0] as $v |
        (.streamSettings // {}) as $s |
        if $s.network=="xhttp" then error("XHTTP: use Xray JSON or URI; conversion to TCP is forbidden") else . end |
        if $format=="singbox" then
          (if .protocol=="shadowsocks" then {type:"shadowsocks",tag:"proxy",server:$v.address,server_port:$v.port,method:$v.method,password:$v.password}
           else {type:"vless",tag:"proxy",server:$v.address,server_port:$v.port,uuid:$v.users[0].id} +
            (if ($v.users[0].flow // "")!="" then {flow:$v.users[0].flow} else {} end) +
            {tls:({enabled:true,server_name:($s.realitySettings.serverName // $s.tlsSettings.serverName),utls:{enabled:true,fingerprint:"chrome"}} +
              (if $s.security=="reality" then {reality:{enabled:true,public_key:$s.realitySettings.publicKey,short_id:$s.realitySettings.shortId}} else {} end))} +
            (if $s.network=="grpc" then {transport:{type:"grpc",service_name:($s.grpcSettings.serviceName // "")}} else {} end) end) as $proxy |
          {log:{level:"warn"},inbounds:[{type:"mixed",tag:"local",listen:"127.0.0.1",listen_port:10808}],outbounds:[$proxy],route:{final:"proxy"}}
        else
          (if .protocol=="shadowsocks" then {name:$name,type:"ss",server:$v.address,port:$v.port,cipher:$v.method,password:$v.password,udp:true}
           else {name:$name,type:"vless",server:$v.address,port:$v.port,uuid:$v.users[0].id,udp:true,tls:true,
             servername:($s.realitySettings.serverName // $s.tlsSettings.serverName),"client-fingerprint":"chrome",network:(if $s.network=="grpc" then "grpc" else "tcp" end)} +
             (if ($v.users[0].flow // "")!="" then {flow:$v.users[0].flow} else {} end) +
             (if $s.security=="reality" then {"reality-opts":{"public-key":$s.realitySettings.publicKey,"short-id":$s.realitySettings.shortId,"support-x25519mlkem768":true}} else {} end) +
             (if $s.network=="grpc" then {"grpc-opts":{"grpc-service-name":($s.grpcSettings.serviceName // "")}} else {} end) end) as $proxy |
          {"mixed-port":10808,"allow-lan":false,mode:"rule",proxies:[$proxy],"proxy-groups":[{name:"PROXY",type:"select",proxies:[$name]}],rules:["MATCH,PROXY"]}
        end' ;;
    *) die "格式无效，可用 uri / subscription / xray / singbox / mihomo。" ;;
  esac
}

reality_key_field() {
  awk -F ':' -v field="$1" '
    {
      label = tolower($1)
      gsub(/[[:space:]()]/, "", label)
      if ((field == "private" && label == "privatekey") ||
          (field == "public" && (label == "publickey" ||
                                label == "passwordpublickey" || label == "password"))) {
        value = $2
        gsub(/[[:space:]]/, "", value)
        print value
        exit
      }
    }
  '
}
detect_public_host() {
  public_host=""
  for endpoint in https://api.ipify.org https://ifconfig.me/ip; do
    public_host="$(fetch_text "$WORK_DIR/public-ip" "$endpoint" 2>/dev/null | tr -d '[:space:]' || true)"
    [ -n "$public_host" ] && break
  done
  printf "%s" "$public_host"
}

rollback_install() {
  if [ "$CLIENT_EXPORT_STARTED" -eq 1 ]; then rm -f "$XRAY_DIR/client-${NODE_NAME}.json"; fi
  echo '安装未完成，正在恢复配置、状态与服务。' >&2
  service_action "$SERVICE_NAME" stop >/dev/null 2>&1 || true
  if [ -n "$PREVIOUS_CONFIG" ]; then cp -p "$PREVIOUS_CONFIG" "$XRAY_DIR/config.json";
  else rm -f "$XRAY_DIR/config.json"; fi
  if [ "$STATE_WAS_PRESENT" -eq 1 ]; then cp -p "$WORK_DIR/previous-state" "$XRAY_DIR/manager-state.json";
  else rm -f "$XRAY_DIR/manager-state.json"; fi
  if [ "$SERVICE_WAS_PRESENT" -eq 1 ]; then cp -p "$PREVIOUS_SERVICE" "$SERVICE_FILE";
  else
    if [ "$SERVICE_ENABLED_BY_INSTALL" -eq 1 ]; then
      if [ "$INIT" = systemd ]; then systemctl disable "$SERVICE_NAME" >/dev/null 2>&1;
      else rc-update del "$SERVICE_NAME" default >/dev/null 2>&1; fi
    fi
    rm -f "$SERVICE_FILE"
  fi
  [ "$INIT" != systemd ] || systemctl daemon-reload
  if [ "$SERVICE_WAS_ACTIVE" -eq 1 ]; then
    if service_action "$SERVICE_NAME" restart && sleep 1 && service_action "$SERVICE_NAME" status >/dev/null 2>&1; then
      echo '原配置与状态已恢复，原服务已恢复运行。' >&2
    else echo '原文件已恢复，但服务仍未恢复运行，请检查服务日志。' >&2; fi
  else echo '原文件与原服务停止状态已恢复。' >&2; fi
}
cleanup() {
  local result=$?
  trap - EXIT
  set +e
  if [ "$INSTALL_COMMIT" -eq 1 ] && [ "$INSTALL_OK" -ne 1 ]; then rollback_install; fi
  if [ "$XRAY_INSTALLED" -eq 1 ] && [ "$INSTALL_OK" -ne 1 ]; then
    [ "$XRAY_WAS_PRESENT" -eq 1 ] || rm -f "$XRAY_BIN"
  fi
  if [ -n "$WORK_DIR" ]; then
    rm -f "$WORK_DIR/release.json"
    rm -f "$WORK_DIR/xray.zip"
    rm -f "$WORK_DIR/xray.zip.dgst"
    rm -f "$WORK_DIR/xray"
    rm -f "$WORK_DIR/node.json"
    rm -f "$WORK_DIR/node-state.json"
    rm -f "$WORK_DIR/time-probe.conf"
    rm -f "$WORK_DIR/time-probe.log"
    rm -f "$WORK_DIR/sni-probe.txt"
    rm -f "$WORK_DIR/sni-probe-1.txt"
    rm -f "$WORK_DIR/sni-probe-2.txt"
    rm -f "$WORK_DIR/sni-probe-3.txt"
    rm -f "$WORK_DIR/sni-probe-4.txt"
    rm -f "$WORK_DIR/sni-probe-5.txt"
    rm -f "$WORK_DIR/sni-probe-6.txt"
    rm -f "$WORK_DIR/sni-results.tsv"
    rm -f "$WORK_DIR/sni-ranked.tsv"
    rm -f "$WORK_DIR/filter-state.json"
    rm -f "$WORK_DIR/filtered-config.json"
    rm -f "$WORK_DIR/public-ip"
    rm -f "$WORK_DIR/previous-service"
    rm -f "$WORK_DIR/previous-state"
    rm -f "$WORK_DIR/cert-public.pem"
    rm -f "$WORK_DIR/key-public.pem"
    rm -f "$WORK_DIR/client.json"
    rmdir "$WORK_DIR" 2>/dev/null || true
  fi
  [ -z "$CANDIDATE_CONFIG" ] || rm -f "$CANDIDATE_CONFIG"
  [ -z "$CANDIDATE_STATE" ] || rm -f "$CANDIDATE_STATE"
  [ -z "$STAGE_DIR" ] || rmdir "$STAGE_DIR" 2>/dev/null || true
  [ -z "$PREVIOUS_CONFIG" ] || rm -f "$PREVIOUS_CONFIG"
  [ -z "$CREATION_LOCK" ] || rmdir "$CREATION_LOCK" 2>/dev/null || true
  exit "$result"
}
trap cleanup EXIT
# Convert interrupts into a normal shell exit so the EXIT cleanup removes the
# transaction files and lock directory even while waiting for interactive input.
trap 'exit 130' INT
trap 'exit 143' TERM

install_deps() {
  echo "[1/6] 准备基础依赖..."
  detect_platform
  check_system_time
  mkdir -p "$XRAY_DIR"
  case "$PKG" in
    apk) install_packages ca-certificates wget curl unzip openssl jq libstdc++ libgcc coreutils iproute2-ss ;;
    apt) install_packages ca-certificates wget curl unzip openssl jq libstdc++6 libgcc-s1 coreutils procps iproute2 ;;
    dnf) install_packages ca-certificates wget curl unzip openssl jq libstdc++ libgcc coreutils procps-ng iproute ;;
  esac
  if command -v update-ca-certificates >/dev/null 2>&1; then update-ca-certificates; else update-ca-trust; fi
  PUBLIC_HOST="$(detect_public_host)"
  if [ -n "$PUBLIC_HOST" ]; then
    echo "探测到公网地址: ${PUBLIC_HOST}"
  else
    echo "未能自动探测公网地址，稍后手动输入。"
  fi
}

check_system_time() {
  local attempt peers
  # Container capabilities may only apply inside a user namespace, not to the host clock.
  if [ -e /.dockerenv ] || [ -e /run/.containerenv ] ||
     { [ -d /proc/vz ] && [ ! -d /proc/bc ]; } ||
     { command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet; } ||
     { [ -r /proc/1/environ ] && tr '\000' '\n' < /proc/1/environ 2>/dev/null | grep -q '^container=.'; } ||
     { [ -r /proc/self/uid_map ] && awk '
         NF==3 {rows++; if ($1!=0 || $2!=0 || $3!=4294967295) remapped=1}
         END {exit !(rows>0 && remapped)}' /proc/self/uid_map; }; then
    return 0
  fi
  # CAP_SYS_TIME is bit 25; inspect its hex digit without 64-bit arithmetic.
  if [ -r /proc/self/status ] && awk '
    /^CapEff:/ {
      digit=tolower(substr($2, length($2)-6, 1))
      value=index("0123456789abcdef", digit)-1
      if (value>=0 && int(value/2)%2==0) missing=1
    }
    END {exit !missing}' /proc/self/status; then
    return 0
  fi
  echo "检查系统时间（当前 UTC: $(date -u '+%Y-%m-%d %H:%M:%S')）..."
  if [ "$INIT" = systemd ] && systemctl is-active --quiet systemd-timesyncd; then
    echo "复用 systemd-timesyncd，等待同步（最多约 30 秒）。"
    attempt=0
    while [ "$attempt" -lt 15 ]; do
      if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ]; then
        echo "已有服务报告系统时间已同步。"
        return
      fi
      sleep 2
      attempt=$((attempt + 1))
    done
  elif { command -v pidof >/dev/null 2>&1 && pidof ntpd >/dev/null 2>&1; } ||
       { [ "$INIT" = systemd ] && { systemctl is-active --quiet ntp || systemctl is-active --quiet ntpd || systemctl is-active --quiet ntpsec; }; }; then
    echo "复用已有 ntpd，不安装或替换校时服务。"
    if command -v ntpq >/dev/null 2>&1; then
      attempt=0
      while [ "$attempt" -lt 15 ]; do
        peers="$(ntpq -pn 2>/dev/null || true)"
        if printf '%s\n' "$peers" | awk '
          /^\*/ && NF>=10 {v=$9; if(v<0)v=-v; if(v<=1000) ok=1}
          END {exit !ok}'; then
          echo "ntpd 已选择同步源，时间偏差不超过 1 秒。"
          return
        fi
        sleep 2
        attempt=$((attempt + 1))
      done
    else
      echo "缺少 ntpq，无法确认已有 ntpd 的同步状态。"
    fi
  else
    # Do not install chrony while another time service is active.
    if ! command -v chronyc >/dev/null 2>&1 || ! command -v chronyd >/dev/null 2>&1; then
      install_packages chrony ||
        die "无法安装校时工具。若系统时间错误导致 HTTPS 失败，请先从宿主机或控制台修正时间，再重试；不会关闭 TLS 校验。"
    fi
    if [ "$PKG" = apk ]; then
      [ -x /etc/init.d/chronyd ] || install_packages chrony-openrc
    fi
    echo "使用 chronyd 持续校时，等待 NTP 同步（最多约 30 秒）。"
    service_enable "$TIME_SERVICE"
    if service_action "$TIME_SERVICE" status >/dev/null 2>&1 || service_action "$TIME_SERVICE" start; then
      if chronyc waitsync 15 1 0 2; then
        echo "系统时间已同步，剩余校正不超过 1 秒。"
        chronyc tracking
        return
      fi
      echo "同步未达标；如果主机允许校时，可立即校正已选定的 NTP 偏差。"
      chronyc tracking || true
      case "$(ask '允许 chronyc makestep 立即跳变系统时间？可能影响本机其他服务 [y/N]' N)" in
        y|Y)
          if chronyc makestep && chronyc waitsync 5 1 0 2; then
            echo "校时完成（UTC: $(date -u '+%Y-%m-%d %H:%M:%S')）。"
            return
          fi
          ;;
      esac
    fi
  fi
  echo "未能确认系统时间准确。NAT 需允许出站 UDP 123；容器可能只能由宿主机校时。"
  echo "客户端也需要准确时间；修改时区不能修正系统时钟偏差。"
  case "$(ask '尚未校时成功，仍继续安装？[y/N]' N)" in
    y|Y) echo "按你的选择继续，请在使用节点前修复主机时间。" ;;
    *) die "已停止，请校准宿主机时间或恢复 NTP 后再运行。" ;;
  esac
}

arch_name() {
  case "$(uname -m)" in
    x86_64) echo 64 ;;
    aarch64) echo arm64-v8a ;;
    armv7|armhf) echo arm32-v7a ;;
    i386|i686) echo 32 ;;
    *) die "不支持的 CPU 架构: $(uname -m)" ;;
  esac
}

resolve_latest_version() {
  echo "查询 GitHub 官方最新正式发布..."
  if fetch_to "$WORK_DIR/release.json" \
    "https://api.github.com/repos/XTLS/Xray-core/releases/latest"; then
    XRAY_VERSION="$(jq -er \
      'select(.draft == false and .prerelease == false) | .tag_name | select(type == "string" and length > 0)' \
      "$WORK_DIR/release.json" 2>/dev/null || true)"
  fi
  [ -n "$XRAY_VERSION" ] ||
    die "无法确认官方最新版；已停止，不会使用写死版本或镜像旧版。请恢复 GitHub 访问后重试。"
}

verify_xray_archive() {
  local expected actual
  expected="$(awk -F= '
    $1 ~ /^[[:space:]]*SHA(2-)?256[[:space:]]*$/ {
      value=$2; gsub(/[[:space:]\r]/, "", value); print tolower(value)
    }' "$WORK_DIR/xray.zip.dgst")"
  printf '%s\n' "$expected" | grep -Eq '^[0-9a-f]{64}$' &&
    [ "${#expected}" -eq 64 ] || die "官方 SHA256 校验文件格式无效，未安装。"
  actual="$(sha256sum "$WORK_DIR/xray.zip")"
  actual="${actual%% *}"
  [ "$actual" = "$expected" ] || die "Xray 下载包 SHA256 不匹配，未解压或执行。"
  echo "官方 SHA256 校验通过。"
}

download_xray() {
  echo "[2/6] 检查 Xray 下载源..."
  mkdir -p "$WORK_DIR"
  machine="$(arch_name)"
  if [ -z "$XRAY_VERSION" ]; then
    resolve_latest_version
    echo "官方最新正式版本: ${XRAY_VERSION}"
  else
    echo "使用用户明确指定的版本: ${XRAY_VERSION}"
  fi
  case "$XRAY_VERSION" in v*) ;; *) XRAY_VERSION="v${XRAY_VERSION}" ;; esac
  printf '%s\n' "$XRAY_VERSION" | grep -Eq '^v[0-9][A-Za-z0-9._-]*$' ||
    die "版本标签格式无效: ${XRAY_VERSION}"

  github_url="https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/Xray-linux-${machine}.zip"
  mirror_url="https://sourceforge.net/projects/xray-core.mirror/files/${XRAY_VERSION}/Xray-linux-${machine}.zip/download"
  echo "目标版本: ${XRAY_VERSION}"
  echo "获取 GitHub 官方同版本、同架构校验文件..."
  fetch_to "$WORK_DIR/xray.zip.dgst" "$github_url.dgst" ||
    die "无法取得官方校验文件，已停止；不会使用镜像提供的校验值。"
  if fetch_to "$WORK_DIR/xray.zip" "$github_url"; then
    echo "Xray 下载成功: GitHub"
  else
    echo "GitHub 下载失败，尝试 SourceForge 的同一版本 ${XRAY_VERSION}..."
    rm -f "$WORK_DIR/xray.zip"
    fetch_to "$WORK_DIR/xray.zip" "$mirror_url" ||
      die "无法下载 ${XRAY_VERSION}，镜像可能尚未同步；已停止，不自动降级。"
  fi
  verify_xray_archive
  unzip -oq "$WORK_DIR/xray.zip" xray -d "$WORK_DIR"
  mkdir -p "${XRAY_BIN%/*}"
  XRAY_INSTALLED=1
  install -m 0755 "$WORK_DIR/xray" "$XRAY_BIN"
  "$XRAY_BIN" version | head -n1
}

service_file_path() {
  if [ "$INIT" = systemd ]; then SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service";
  else SERVICE_FILE="/etc/init.d/${SERVICE_NAME}"; fi
}
write_service() {
  if [ "$SERVICE_WAS_PRESENT" -eq 1 ]; then
    grep -F "$XRAY_BIN" "$SERVICE_FILE" >/dev/null && grep -F "$XRAY_DIR/config.json" "$SERVICE_FILE" >/dev/null ||
      die '已有 Xray 服务使用其他程序/配置路径，未自动覆盖。'
    echo '复用已有服务文件。'
    return
  fi
  if [ "$INIT" = systemd ]; then
    SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
    trusted_path "$SERVICE_FILE" file
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Xray proxy service
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
ExecStart=${XRAY_BIN} run -config ${XRAY_DIR}/config.json
Restart=on-failure
RestartSec=3
UMask=0077
[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$SERVICE_FILE"
    systemctl daemon-reload
    return
  fi
  SERVICE_FILE="/etc/init.d/${SERVICE_NAME}"
  trusted_path "$SERVICE_FILE" file
  cat > "$SERVICE_FILE" <<EOF
#!/sbin/openrc-run
command="${XRAY_BIN}"
command_args="run -config ${XRAY_DIR}/config.json"
command_background="yes"
pidfile="/run/${SERVICE_NAME}.pid"
output_log="/dev/null"
error_log="/dev/null"
depend() { need net; }
EOF
  chmod 0755 "$SERVICE_FILE"
}

choose_transport() {
  local choice
  choice="$(ask '传输: 1. TCP + Reality + Vision  2. XHTTP + Reality  3. gRPC + Reality  4. XHTTP + TLS（自有证书）' 1)"
  SECURITY=reality; TRANSPORT=raw; FLOW=xtls-rprx-vision
  case "$choice" in
    1) protocol_name='VLESS + Reality (TCP / Vision)' ;;
    2) TRANSPORT=xhttp; FLOW=''; protocol_name='VLESS + XHTTP + Reality' ;;
    3) TRANSPORT=grpc; FLOW=''; protocol_name='VLESS + gRPC + Reality' ;;
    4) TRANSPORT=xhttp; FLOW=''; SECURITY=tls; protocol_name='VLESS + XHTTP + TLS' ;;
    *) die "传输只能选择 1–4。" ;;
  esac
}
configure_transport() {
  XHTTP_PATH=''; XHTTP_MODE=auto; GRPC_SERVICE=''
  case "$TRANSPORT" in
    xhttp)
      while :; do
        XHTTP_PATH="$(ask 'XHTTP 路径（以 / 开头，建议保留随机默认值）' "/$(rand_hex 12)")"
        printf '%s\n' "$XHTTP_PATH" | grep -Eq '^/[A-Za-z0-9/_-]+$' && break
        echo '路径只允许 /、字母、数字、下划线和连字符。'
      done
      XHTTP_MODE="$(ask 'XHTTP 模式: auto / packet-up / stream-up / stream-one' auto)"
      case "$XHTTP_MODE" in auto|packet-up|stream-up|stream-one) ;; *) die 'XHTTP 模式无效。' ;; esac
      echo 'XHTTP 使用自身复用；不启用 Vision flow。' ;;
    grpc)
      GRPC_SERVICE="$(ask 'gRPC serviceName' "grpc$(rand_hex 6)")"
      printf '%s\n' "$GRPC_SERVICE" | grep -Eq '^[A-Za-z][A-Za-z0-9_-]*$' || die 'gRPC serviceName 无效。' ;;
  esac
}
configure_tls() {
  local resolved
  while :; do
    SERVER_NAME="$(ask '你持有证书的域名（客户端 TLS SNI）' | tr '[:upper:]' '[:lower:]')"
    domain_valid "$SERVER_NAME" && break
    echo '请输入完整域名，不能使用 IP 或通配符。'
  done
  TLS_CERT="$(ask '完整证书链文件绝对路径（PEM）')"
  TLS_KEY="$(ask '证书私钥文件绝对路径（PEM，无密码）')"
  for resolved in "$TLS_CERT" "$TLS_KEY"; do
    case "$resolved" in /*) ;; *) die '证书和私钥必须是绝对路径。' ;; esac
    # ACME live/ symlinks are valid for renewal; validate their root-owned target and parent.
    trusted_path "${resolved%/*}" dir
    trusted_path "$(readlink -f "$resolved")" file
    [ -r "$resolved" ] || die "无法读取证书文件: $resolved"
  done
  openssl x509 -in "$TLS_CERT" -noout -checkend 0 >/dev/null || die '证书已过期或不是有效 PEM。'
  openssl x509 -in "$TLS_CERT" -noout -checkhost "$SERVER_NAME" | grep -q 'does match certificate' || die '证书不匹配所填域名。'
  openssl x509 -in "$TLS_CERT" -pubkey -noout > "$WORK_DIR/cert-public.pem"
  openssl pkey -in "$TLS_KEY" -passin pass: -pubout > "$WORK_DIR/key-public.pem" 2>/dev/null || die '私钥无效或需要密码。'
  cmp -s "$WORK_DIR/cert-public.pem" "$WORK_DIR/key-public.pem" || die '证书和私钥不匹配。'
  echo '使用已有证书；请保留证书续期任务，并在续期后重启 Xray。'
}
choose_ss_method() {
  SS_METHOD="$(ask 'SS 加密方式: aes-128-gcm / chacha20-ietf-poly1305 / 2022-blake3-aes-128-gcm / 2022-blake3-aes-256-gcm' aes-128-gcm)"
  case "$SS_METHOD" in
    aes-128-gcm|chacha20-ietf-poly1305|2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm) ;;
    *) die '不支持此 SS 加密方式。' ;;
  esac
}
configure_relay_outbound() {
  local protocol address port password user='' auth
  protocol="$(ask '落地协议: 1. Shadowsocks  2. SOCKS5' 1)"
  case "$protocol" in 1|2) ;; *) die '落地协议只能选择 1 或 2。' ;; esac
  address="$(ask_endpoint '落地节点公网 IP/域名（IPv6 不加方括号）')"
  port="$(ask_port '落地外部端口（NAT 时填写映射端口）')"
  if [ "$protocol" = 1 ]; then
    choose_ss_method
    password="$(ask '落地 SS 密码/密钥')"
    [ -n "$password" ] || die 'SS 密码不能为空。'
    RELAY_OUTBOUND="$(jq -cn --arg host "$address" --argjson port "$port" --arg method "$SS_METHOD" --arg password "$password" '
      {protocol:"shadowsocks",settings:{servers:[{address:$host,port:$port,method:$method,password:$password}]}}')"
  else
    echo 'SOCKS5 不加密中转到落地的连接；请使用可信专网或已有加密隧道。'
    auth="$(ask 'SOCKS5 认证: 1. 用户名/密码  2. 无认证' 1)"
    case "$auth" in
      1)
        user="$(ask '落地 SOCKS5 用户名')"
        password="$(ask '落地 SOCKS5 密码')"
        socks_credential_valid "$user" && socks_credential_valid "$password" ||
          die 'SOCKS5 用户名和密码各需 1–255 字节，不能包含控制字符。' ;;
      2) password='' ;;
      *) die '认证方式只能选择 1 或 2。' ;;
    esac
    RELAY_OUTBOUND="$(jq -cn --arg host "$address" --argjson port "$port" --arg user "$user" --arg password "$password" '
      {protocol:"socks",settings:{servers:[({address:$host,port:$port} +
        (if $user!="" then {users:[{user:$user,pass:$password}]} else {} end))]}}')"
  fi
}
make_vless_config() {
  local role="$1" uuid keys private='' public='' short_id=''
  uuid="$("$XRAY_BIN" uuid)"
  if [ "${SECURITY:-reality}" = reality ]; then
    keys="$("$XRAY_BIN" x25519)"
    private="$(printf '%s\n' "$keys" | reality_key_field private)"
    public="$(printf '%s\n' "$keys" | reality_key_field public)"
    printf '%s\n' "$private" | grep -Eq '^[A-Za-z0-9_-]{43}$' || die '无法提取 Reality 私钥。'
    printf '%s\n' "$public" | grep -Eq '^[A-Za-z0-9_-]{43}$' || die '无法提取 Reality 公钥。'
    short_id="$(rand_hex 8)"
  fi
  RELAY_OUTBOUND='{"protocol":"freedom"}'
  if [ "$role" = relay ]; then configure_relay_outbound; fi
  jq -n --arg name "$NODE_NAME" --argjson port "$LISTEN_PORT" --arg uuid "$uuid" \
    --arg network "${TRANSPORT:-raw}" --arg security "${SECURITY:-reality}" --arg flow "${FLOW-xtls-rprx-vision}" \
    --arg sni "$SERVER_NAME" --arg private "$private" --arg sid "$short_id" \
    --arg path "${XHTTP_PATH:-}" --arg mode "${XHTTP_MODE:-auto}" --arg service "${GRPC_SERVICE:-}" \
    --arg cert "${TLS_CERT:-}" --arg key "${TLS_KEY:-}" --argjson relay "$RELAY_OUTBOUND" '
    {log:{loglevel:"warning"},inbounds:[{tag:$name,listen:"0.0.0.0",port:$port,protocol:"vless",
      settings:{clients:[({id:$uuid} + (if $flow!="" then {flow:$flow} else {} end))],decryption:"none"},
      streamSettings:({network:$network,security:$security} +
        (if $security=="reality" then {realitySettings:{show:false,dest:($sni+":443"),xver:0,serverNames:[$sni],privateKey:$private,shortIds:[$sid]}}
         else {tlsSettings:{serverName:$sni,minVersion:"1.2",alpn:["h2","http/1.1"],certificates:[{certificateFile:$cert,keyFile:$key}]}} end) +
        (if $network=="xhttp" then {xhttpSettings:{path:$path,mode:$mode}}
         elif $network=="grpc" then {grpcSettings:{serviceName:$service}} else {} end))}],
      outbounds:[$relay]}' > "$GENERATED_CONFIG"
  CLIENT_HOST="$(ask_endpoint '客户端连接地址（公网 IP/域名）' "$PUBLIC_HOST")"
  CLIENT_OUTBOUND="$(client_outbound "$(jq -c '.inbounds[0]' "$GENERATED_CONFIG")" "$CLIENT_HOST" "$PUBLIC_PORT")"
  LINK="$(client_link "$CLIENT_OUTBOUND" "$NODE_NAME")"
}
make_landing_config() {
  local password
  choose_ss_method
  case "$SS_METHOD" in
    2022-blake3-aes-128-gcm) password="$(openssl rand -base64 16)" ;;
    2022-blake3-aes-256-gcm) password="$(openssl rand -base64 32)" ;;
    *) password="$(rand_password)" ;;
  esac
  jq -n --arg name "$NODE_NAME" --argjson port "$LISTEN_PORT" --arg method "$SS_METHOD" --arg password "$password" '
    {log:{loglevel:"warning"},inbounds:[{tag:$name,listen:"0.0.0.0",port:$port,protocol:"shadowsocks",
      settings:{method:$method,password:$password,network:"tcp"}}],outbounds:[{protocol:"freedom"}]}' > "$GENERATED_CONFIG"
  CLIENT_HOST="$(ask_endpoint '客户端连接地址（公网 IP/域名）' "$PUBLIC_HOST")"
  CLIENT_OUTBOUND="$(client_outbound "$(jq -c '.inbounds[0]' "$GENERATED_CONFIG")" "$CLIENT_HOST" "$PUBLIC_PORT")"
  LINK="$(client_link "$CLIENT_OUTBOUND" "$NODE_NAME")"
}

check_existing_config() {
  [ -e "$XRAY_DIR/config.json" ] || return 0
  jq -e '
    type == "object" and
    ((.inbounds // []) | type == "array") and
    ((.outbounds // []) | type == "array")
  ' "$XRAY_DIR/config.json" >/dev/null ||
    die "已有配置不是可解析的 JSON 对象，已停止，不会覆盖。"
}

name_available() {
  [ ! -e "$XRAY_DIR/client-${1}.json" ] || return 1
  if [ -e "$XRAY_DIR/manager-state.json" ]; then
    jq -e --arg name "$1" '
      .nodes[$name] == null and .nodes[$name+"Out"] == null and
      ([.nodes[]?.inbound.tag] | any(. == $name or . == ($name+"Out")) | not)
    ' "$XRAY_DIR/manager-state.json" >/dev/null || return 1
  fi
  [ -e "$XRAY_DIR/config.json" ] || return 0
  jq -e --arg name "$1" '
    ([.inbounds[]?.tag, .outbounds[]?.tag] |
      any(. == $name or . == ($name + "Out"))) | not
  ' "$XRAY_DIR/config.json" >/dev/null
}

port_available() {
  if port_in_use "$1"; then return 1; fi
  if [ -e "$XRAY_DIR/manager-state.json" ]; then
    jq -e --argjson port "$1" '
      [.nodes[]?.inbound.port | . != $port] | all
    ' "$XRAY_DIR/manager-state.json" >/dev/null || return 1
  fi
  [ -e "$XRAY_DIR/config.json" ] || return 0
  # Conservatively reserve an internal port across all transports/listeners.
  jq -e --argjson port "$1" '
    [.inbounds[]?.port |
      if type == "number" then . != $port
      elif type == "string" then
        split(",") | all(
          split("-") | map(tonumber) |
          if length == 1 then .[0] != $port
          else ($port < .[0] or $port > .[1]) end)
      else false end] | all
  ' "$XRAY_DIR/config.json" >/dev/null
}

merge_node_config() {
  local existing="$1" node="$2" candidate="$3"
  jq --arg name "$NODE_NAME" --slurpfile node "$node" '
    $node[0] as $new |
    .inbounds = ((.inbounds // []) + $new.inbounds) |
    .outbounds = ((.outbounds // []) +
      ($new.outbounds | map(.tag = ($name + "Out")))) |
    .routing = (.routing // {}) |
    .routing.rules = [{
      type: "field", inboundTag: [$name], outboundTag: ($name + "Out")
    }] + (.routing.rules // [])
  ' "$existing" > "$candidate"
}

# Rebuild private fallback listeners and exact-SNI routes from active REALITY nodes.
sync_reality_filters() {
  local config="$1" state="$2" output="$3"
  jq --slurpfile state "$state" '
    def owned: startswith("reality-filter-");
    .inbounds = [(.inbounds // [])[] | select(((.tag // "") | owned) | not)] |
    .outbounds = [(.outbounds // [])[] | select(((.tag // "") | owned) | not)] |
    .routing.rules = [(.routing.rules // [])[] |
      select((any(.inboundTag[]?; owned) or ((.outboundTag // "") | owned)) | not)] |
    .routing.domainStrategy = (.routing.domainStrategy // "AsIs") |
    def ports:
      if type=="number" then .
      elif type=="string" then split(",")[] | split("-") | map(tonumber) |
        if length==1 then .[0] else range(.[0];.[1]+1) end
      else empty end;
    ([.inbounds[].port, $state[0].nodes[]?.inbound.port] | map(ports)) as $reserved |
    [.inbounds[] | select(.protocol=="vless" and .streamSettings.security=="reality" and
      ((.tag // "") | test("^[A-Za-z][A-Za-z0-9]*$")))] as $nodes |
    reduce $nodes[] as $node ({config:., used:$reserved};
      ([range(20000;65536)] - .used | .[0]) as $port |
      if $port==null then error("No free fallback port") else . end |
      ("reality-filter-"+$node.tag) as $tag |
      ($node.streamSettings.realitySettings.serverNames) as $names |
      if ($names | type)!="array" or ($names | length)==0 or any($names[]; .=="")
      then error("REALITY requires nonempty serverNames") else . end |
      .used += [$port] |
      .config.inbounds |= map(if .tag==$node.tag then
        .streamSettings.realitySettings.dest=("127.0.0.1:"+($port|tostring)) |
        del(.streamSettings.realitySettings.target) else . end) |
      .config.inbounds += [{tag:$tag,listen:"127.0.0.1",port:$port,protocol:"dokodemo-door",
        settings:{address:"127.0.0.1",port:443,network:"tcp",followRedirect:false},
        sniffing:{enabled:true,destOverride:["tls"],routeOnly:false}}] |
      .config.routing.rules = [
        {type:"field",inboundTag:[$tag],domain:($names|map("full:"+.)),protocol:["tls"],network:"tcp",port:"443",outboundTag:"reality-filter-direct"},
        {type:"field",inboundTag:[$tag],outboundTag:"reality-filter-block"}
      ] + .config.routing.rules
    ) | .config |
    if ($nodes|length)>0 then .outbounds += [
      {tag:"reality-filter-direct",protocol:"freedom"},
      {tag:"reality-filter-block",protocol:"blackhole"}
    ] else . end
  ' "$config" > "$output"
}

stage_node_config() {
  STAGE_DIR="$(mktemp -d "$XRAY_DIR/.install.XXXXXX")"
  CANDIDATE_CONFIG="$STAGE_DIR/config.json"
  if [ -e "$XRAY_DIR/config.json" ]; then
    merge_node_config "$XRAY_DIR/config.json" "$GENERATED_CONFIG" "$CANDIDATE_CONFIG"
  else
    # The generated config is also the base for a first install.
    jq --arg name "$NODE_NAME" '
      .outbounds |= map(.tag = ($name + "Out")) |
      .routing = {rules:[{
        type:"field", inboundTag:[$name], outboundTag:($name + "Out")
      }]}
    ' "$GENERATED_CONFIG" > "$CANDIDATE_CONFIG"
  fi
}

stage_node_state() {
  CANDIDATE_STATE="$STAGE_DIR/state.json"
  if [ -e "$XRAY_DIR/manager-state.json" ]; then
    cp "$XRAY_DIR/manager-state.json" "$CANDIDATE_STATE"
  else
    printf '{"nodes":{}}\n' > "$CANDIDATE_STATE"
  fi
  jq --arg name "$NODE_NAME" --arg host "$CLIENT_HOST" --argjson port "$PUBLIC_PORT" \
    --arg sni "$SERVER_NAME" --slurpfile node "$CANDIDATE_CONFIG" '
    .nodes = (.nodes // {}) |
    .nodes[$name] = {inbound:($node[0].inbounds[] | select(.tag==$name)), disabled:false,
      public_host:$host, public_port:$port, sni:$sni, export_name:$name, max_connections:0}
  ' "$CANDIDATE_STATE" > "$WORK_DIR/node-state.json"
  mv "$WORK_DIR/node-state.json" "$CANDIDATE_STATE"
}

main() {
  case "${1:-}" in
    -h|--help)
      printf '%s\n' 'Xray 节点工具：无参数运行交互菜单。' '只检查 Reality SNI: --check-sni 域名' '交互式优选 SNI: --select-sni'
      exit 0 ;;
    --select-sni)
      [ "$#" -eq 1 ] || die '用法: --select-sni'
      WORK_DIR="$(mktemp -d /tmp/xray-sni.XXXXXX)"
      choose_reality_sni
      printf '已选 SNI: %s\n' "$SERVER_NAME"
      exit 0 ;;
    --check-sni)
      [ "$#" -eq 2 ] || die '用法: --check-sni 域名'
      WORK_DIR="$(mktemp -d /tmp/xray-sni.XXXXXX)"
      probe_sni "$2"
      exit $? ;;
  esac
  [ "$#" -eq 0 ] || die '未知参数，请使用 --help。'
  need_root
  umask 077
  trusted_path "$XRAY_DIR" dir
  trusted_path "$XRAY_BIN" file
  trusted_path "$XRAY_DIR/config.json" file
  trusted_path "$XRAY_DIR/manager-state.json" file
  mkdir -p "$XRAY_DIR"
  mkdir "$XRAY_DIR/.manager.lock" 2>/dev/null ||
    die "另一个安装/管理任务正在运行，或上次异常退出留下了 $XRAY_DIR/.manager.lock；确认无人运行后手动处理。"
  CREATION_LOCK="$XRAY_DIR/.manager.lock"
  WORK_DIR="$(mktemp -d /tmp/xray-installer.XXXXXX)"
  GENERATED_CONFIG="$WORK_DIR/node.json"
  install_deps
  enable_bbr
  if [ -e "$XRAY_DIR/manager-state.json" ]; then
    jq -e 'type=="object" and ((.nodes // {}) | type=="object")' "$XRAY_DIR/manager-state.json" >/dev/null ||
      die "管理器状态文件损坏，未覆盖。请检查 $XRAY_DIR/manager-state.json"
  fi
  check_existing_config
  if [ -x "$XRAY_BIN" ]; then
    XRAY_WAS_PRESENT=1
    echo "[2/6] 复用已安装的 Xray，不自动替换正在使用的程序。"
    "$XRAY_BIN" version | head -n1
  else
    [ ! -e "$XRAY_BIN" ] || die "已有程序不可执行，未覆盖: $XRAY_BIN"
    download_xray
  fi
  echo "[3/6] 选择部署模式"
  echo "允许多个同协议节点；每个节点使用独立名称和内部端口。"
  while :; do
    NODE_NAME="$(ask_node_name)"
    name_available "$NODE_NAME" && break
    echo "名称、出口标签或客户端导出文件已存在，请使用其他名称。"
  done
  mode="$(ask '1. 直连模式  2. 中转模式' 1)"
  case "$mode" in 1|2) ;; *) die "模式只能是 1 或 2" ;; esac
  if [ "$mode" = 1 ]; then
    protocol=1
    role="direct"
  else
    role_choice="$(ask '选择角色: 1. 中转  2. 落地' 1)"
    case "$role_choice" in
      1) role="relay"; protocol=1 ;;
      2) role="landing"; protocol="ss" ;;
      *) die "角色只能是 1 或 2" ;;
    esac
  fi
  case "$protocol" in
    1) choose_transport; transport="TCP"; default_listen=443 ;;
    ss) protocol_name="Shadowsocks (aes-128-gcm)"; transport="TCP"; default_listen=8388 ;;
    *) die "协议选择无效" ;;
  esac
  case "$role" in
    direct) role_name="直连"; route_name="本机直连公网" ;;
    relay) role_name="中转"; route_name="转发到用户指定的 Shadowsocks / SOCKS5 落地节点" ;;
    landing) role_name="落地"; route_name="本机直连公网" ;;
  esac
  echo "已选角色: ${role_name}；协议: ${protocol_name}；传输: ${transport}"
  echo "默认监听端口: ${default_listen}；出口: ${route_name}"
  echo "NAT：需已有端口映射；非 NAT：公网地址直接位于本机。"
  network_mode="$(ask '网络类型: 1. NAT  2. 非 NAT' 2)"
  case "$network_mode" in
    1)
      echo "请按服务商或路由器的实际映射填写；脚本不会创建 NAT 映射。"
      LISTEN_PORT="$(ask_port '内部监听端口' "$default_listen")"
      PUBLIC_PORT="$(ask_port '外部访问/映射端口（必填）')"
      ;;
    2)
      LISTEN_PORT="$(ask_port '监听/公网端口' "$default_listen")"
      PUBLIC_PORT="$LISTEN_PORT"
      ;;
    *) die "网络类型只能是 1 或 2" ;;
  esac
  while ! port_available "$LISTEN_PORT"; do
    echo "内部端口 ${LISTEN_PORT} 已被现有监听器占用或被其他节点保留，请换一个端口。"
    LISTEN_PORT="$(ask_port '新的内部监听端口')"
    if [ "$network_mode" = 2 ]; then PUBLIC_PORT="$LISTEN_PORT"; fi
  done
  echo "部署参数: ${role_name} / ${protocol_name}"
  echo "本机监听 ${transport} ${LISTEN_PORT}；对外访问 ${transport} ${PUBLIC_PORT}"
  case "$protocol:$role" in
    1:direct|1:relay)
      if [ "$SECURITY" = reality ]; then choose_reality_sni; else configure_tls; fi
      configure_transport
      make_vless_config "$role" ;;
    ss:landing) make_landing_config ;;
    *) die "无效的协议选择" ;;
  esac
  echo "[4/6] 检查配置..."
  stage_node_config
  if [ -e "$XRAY_DIR/manager-state.json" ]; then
    cp "$XRAY_DIR/manager-state.json" "$WORK_DIR/filter-state.json"
  else
    printf '{"nodes":{}}\n' > "$WORK_DIR/filter-state.json"
  fi
  sync_reality_filters "$CANDIDATE_CONFIG" "$WORK_DIR/filter-state.json" "$WORK_DIR/filtered-config.json"
  mv "$WORK_DIR/filtered-config.json" "$CANDIDATE_CONFIG"
  "$XRAY_BIN" run -test -format json -config "$CANDIDATE_CONFIG"
  render_client xray "$CLIENT_OUTBOUND" "$NODE_NAME" > "$WORK_DIR/client.json"
  "$XRAY_BIN" run -test -format json -config "$WORK_DIR/client.json"
  stage_node_state
  trusted_path "$XRAY_DIR/client-${NODE_NAME}.json" file
  [ ! -e "$XRAY_DIR/client-${NODE_NAME}.json" ] || die '该节点客户端导出文件已存在，请先更换名称或妥善保存旧文件。'
  if [ -e "$XRAY_DIR/config.json" ]; then
    PREVIOUS_CONFIG="$(mktemp "$XRAY_DIR/.previous-config.XXXXXX")"
    cp -p "$XRAY_DIR/config.json" "$PREVIOUS_CONFIG"
  fi
  if [ -e "$XRAY_DIR/manager-state.json" ]; then
    cp -p "$XRAY_DIR/manager-state.json" "$WORK_DIR/previous-state"; STATE_WAS_PRESENT=1
  fi
  service_file_path
  trusted_path "$SERVICE_FILE" file
  if [ -e "$SERVICE_FILE" ]; then
    PREVIOUS_SERVICE="$WORK_DIR/previous-service"
    cp -p "$SERVICE_FILE" "$PREVIOUS_SERVICE"; SERVICE_WAS_PRESENT=1
  fi
  if service_action "$SERVICE_NAME" status >/dev/null 2>&1; then SERVICE_WAS_ACTIVE=1; fi
  INSTALL_COMMIT=1
  mv "$CANDIDATE_CONFIG" "$XRAY_DIR/config.json"; CANDIDATE_CONFIG=''
  mv "$CANDIDATE_STATE" "$XRAY_DIR/manager-state.json"; CANDIDATE_STATE=''
  echo "[5/6] 注册 $INIT 服务..."
  write_service
  if ! service_action "$SERVICE_NAME" restart; then
    die 'Xray 启动失败，请检查监听端口占用和服务日志。'
  fi
  sleep 1
  service_action "$SERVICE_NAME" status >/dev/null 2>&1 || die 'Xray 启动后退出，请检查端口、证书权限与服务日志。'
  if [ "$SERVICE_WAS_PRESENT" -eq 0 ]; then SERVICE_ENABLED_BY_INSTALL=1; service_enable "$SERVICE_NAME"; fi
  CLIENT_EXPORT_STARTED=1
  install -m 600 "$WORK_DIR/client.json" "$XRAY_DIR/client-${NODE_NAME}.json"
  INSTALL_OK=1
  echo "[6/6] 完成"
  echo "Xray 客户端配置: $XRAY_DIR/client-${NODE_NAME}.json（SOCKS5 127.0.0.1:10808，内含凭据）"
  echo
  echo "节点名称: ${NODE_NAME}"
  echo "角色: ${role_name}；协议: ${protocol_name}"
  echo "监听端口: ${transport} ${LISTEN_PORT}"
  if [ "$network_mode" = 1 ]; then
    echo "请确认 NAT 映射: 公网 ${transport} ${PUBLIC_PORT} -> 本机 ${transport} ${LISTEN_PORT}"
  else
    echo "公网访问端口: ${transport} ${PUBLIC_PORT}"
  fi
  echo "导入链接:"
  echo "$LINK"

}

main "$@"
