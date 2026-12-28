#!/bin/sh
set -eu
export LC_ALL=C
MAIN_PID=$$
umask 077

XRAY_DIR="${XRAY_DIR:-/etc/xray}"
XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
CONFIG="${CONFIG:-$XRAY_DIR/config.json}"
STATE="${STATE:-$XRAY_DIR/manager-state.json}"
SERVICE="${SERVICE:-xray}"
SERVER_NAME="${SERVER_NAME:-www.nvidia.com}"
LOG_DIR="${LOG_DIR:-$XRAY_DIR/logs}"
RUNNER="$XRAY_DIR/manager.sh"
SELF="$(readlink -f "$0")"
TX=""
LOCK=""
APPLY_STARTED=0
APPLY_DONE=0
STATE_WAS_PRESENT=0

die() { printf '错误: %s\n' "$*" >&2; exit 1; }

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
        # Permit a protected root-owned child beneath a sticky temporary directory.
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
# Reads happen in command substitutions; propagate EOF to the main shell so its
# EXIT trap releases the transaction lock instead of leaving the menu running.
ask() {
  printf '%s: ' "$1" >&2
  if ! IFS= read -r answer; then
    kill -TERM "$MAIN_PID" 2>/dev/null || true
    exit 143
  fi
  printf '%s' "${answer:-${2:-}}"
}
confirm() { case "$(ask "$1 [y/N]")" in y|Y|yes|YES) return 0 ;; *) echo "已取消。"; return 1 ;; esac; }
# Empty input cancels an edit; zero remains a valid value for limits.
edit_value() { ask "$1；留空取消"; }
has_value() { [ -n "$1" ] || { echo "已取消。"; return 1; }; }
valid_name() { printf '%s\n' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9]*$'; }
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

valid_sni() { sni_valid "$1"; }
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

rollback_apply() {
  echo '正在恢复原配置与状态。' >&2
  cp -p "$TX/old-config.json" "$CONFIG"
  if [ "$STATE_WAS_PRESENT" -eq 1 ]; then cp -p "$TX/old-state.json" "$STATE";
  else rm -f "$STATE"; fi
  if service_action "$SERVICE" restart && sleep 1 && service_action "$SERVICE" status >/dev/null 2>&1; then
    echo '本次修改未生效；原配置与状态已恢复，Xray 服务已恢复运行。' >&2
  else
    service_diagnostics
    echo '原配置与状态已恢复，但 Xray 服务仍未恢复运行，请按上方提示排查。' >&2
  fi
}
cleanup() {
  local result=$?
  trap - EXIT
  set +e
  if [ "$APPLY_STARTED" -eq 1 ] && [ "$APPLY_DONE" -ne 1 ]; then rollback_apply; fi
  if [ -n "$TX" ]; then
    rm -f "$TX/config.json"
    rm -f "$TX/state.json"
    rm -f "$TX/old-config.json"
    rm -f "$TX/old-state.json"
    rm -f "$TX/stats.json"
    rm -f "$TX/access.txt"
    rm -f "$TX/next.json"
    rm -f "$TX/connections.txt"
    rm -f "$TX/selected-node"
    rm -f "$TX/runner.sh"
    rm -f "$TX/client-export.json"
    rm -f "$TX/sni-probe.txt"
    rm -f "$TX/sni-probe-1.txt"
    rm -f "$TX/sni-probe-2.txt"
    rm -f "$TX/sni-probe-3.txt"
    rm -f "$TX/sni-probe-4.txt"
    rm -f "$TX/sni-probe-5.txt"
    rm -f "$TX/sni-probe-6.txt"
    rm -f "$TX/sni-results.tsv"
    rm -f "$TX/sni-ranked.tsv"
    rmdir "$TX" 2>/dev/null || true
  fi
  [ -z "$LOCK" ] || rmdir "$LOCK" 2>/dev/null || true
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

need_tools() {
  [ "$(id -u)" -eq 0 ] || die "请使用 root 运行。"
  detect_platform
  case "$SERVICE" in
    ''|[!A-Za-z]*|*[!A-Za-z0-9_-]*)
      die "服务名称只能以字母开头，包含字母、数字、下划线或连字符。" ;;
  esac
  for path in "$XRAY_DIR" "$LOG_DIR"; do
    trusted_path "$path" dir
  done
  for path in "$XRAY_BIN" "$CONFIG" "$STATE" "$RUNNER" "$LOG_DIR/access.log"; do
    trusted_path "$path" file
  done
  if [ -n "${MENU_RESULT:-}" ]; then
    case "$MENU_RESULT" in
      "$XRAY_DIR"/.menu-result.*) ;;
      *) die "菜单返回文件必须为当前配置目录中的临时文件。" ;;
    esac
    trusted_path "$MENU_RESULT" file
    [ -f "$MENU_RESULT" ] || die "菜单返回文件不存在。"
  fi
  command -v jq >/dev/null 2>&1 || die "缺少 jq，请使用系统包管理器安装 jq。"
  [ -x "$XRAY_BIN" ] || die "找不到 Xray: $XRAY_BIN"
  [ -r "$CONFIG" ] || die "找不到配置: $CONFIG"
  jq -e 'type=="object" and (.inbounds | type=="array")' "$CONFIG" >/dev/null ||
    die "配置格式不正确。"
  [ ! -e "$STATE" ] || jq -e 'type=="object" and ((.nodes // {}) | type=="object")' "$STATE" >/dev/null ||
    die "状态文件损坏，未覆盖: $STATE"

}

# Each action owns the lock; idle menus do not block the sampler.
begin() {
  mkdir -p "$XRAY_DIR"
  if ! mkdir "$XRAY_DIR/.manager.lock" 2>/dev/null; then
    [ "${1:-}" = background ] && exit 0
    die "另一个安装/管理任务正在运行，请稍后重试。"
  fi
  LOCK="$XRAY_DIR/.manager.lock"
  TX="$(mktemp -d "$XRAY_DIR/.manager.XXXXXX")"
  cp "$CONFIG" "$TX/config.json"
  cp -p "$CONFIG" "$TX/old-config.json"
  if [ -e "$STATE" ]; then STATE_WAS_PRESENT=1; cp -p "$STATE" "$TX/old-state.json"; else printf '{}\n' > "$TX/old-state.json"; fi
  jq --slurpfile config "$CONFIG" '
    .nodes = (.nodes // {}) | del(.users) |
    reduce ($config[0].inbounds[] |
      select(.protocol=="vless" or .protocol=="shadowsocks") |
      select((.tag // "") | test("^[A-Za-z][A-Za-z0-9]*$"))) as $i
      (.; .nodes[$i.tag] = ((.nodes[$i.tag] // {}) +
        {inbound:$i, disabled:false}))
  ' "$TX/old-state.json" > "$TX/state.json"
}

state_edit() {
  local filter
  filter="$1"; shift
  jq "$@" "$filter" "$TX/state.json" > "$TX/next.json"
  mv "$TX/next.json" "$TX/state.json"
}
config_edit() {
  local filter
  filter="$1"; shift
  jq "$@" "$filter" "$TX/config.json" > "$TX/next.json"
  mv "$TX/next.json" "$TX/config.json"
}
node() { jq -c --arg tag "$1" '.nodes[$tag].inbound // empty' "$TX/state.json"; }
node_value() { node "$1" | jq -r "$2"; }
state_value() { jq -r --arg tag "$1" ".nodes[\$tag] | $2" "$TX/state.json"; }

api_address() {
  jq -er '
    .api.tag as $tag |
    .inbounds[] | select(.tag==$tag and .listen=="127.0.0.1" and .protocol=="dokodemo-door") |
    select(.port | type=="number") | "127.0.0.1:" + (.port | tostring)
  ' "$TX/config.json" 2>/dev/null | head -n1
}

sample_stats() {
  local addr epoch pid
  prepare_quota_cycles
  addr="$(api_address)" || return 0
  [ -n "$addr" ] || return 0
  timeout 10 "$XRAY_BIN" api statsquery --server="$addr" -pattern 'inbound>>>' > "$TX/stats.json" 2>/dev/null ||
    { echo "统计 API 暂不可用，保留已有计数。" >&2; return 0; }
  jq -e '(.stat // []) | type=="array"' "$TX/stats.json" >/dev/null ||
    { echo "统计响应无效，保留已有计数。" >&2; return 0; }
  epoch=""
  for pid in $(pidof xray 2>/dev/null || true); do
    [ -r "/proc/$pid/stat" ] || continue
    epoch="$epoch:$pid:$(awk '{print $22}' "/proc/$pid/stat")"
  done
  [ ! -r /proc/sys/kernel/random/boot_id ] || epoch="$epoch:$(cat /proc/sys/kernel/random/boot_id)"
  state_edit '
    ($stats[0].stat // [] | map({key:.name, value:((.value // 0)|tonumber)}) | from_entries) as $c |
    .nodes |= with_entries(
      .key as $tag | if .value.statistics==true then
        ($c["inbound>>>"+$tag+">>>traffic>>>uplink"] // 0) as $up |
        ($c["inbound>>>"+$tag+">>>traffic>>>downlink"] // 0) as $down |
        (if .value.epoch==$epoch and $up >= (.value.last_up // 0)
         then $up - (.value.last_up // 0) else $up end) as $du |
        (if .value.epoch==$epoch and $down >= (.value.last_down // 0)
         then $down - (.value.last_down // 0) else $down end) as $dd |
        .value.upload_bytes=((.value.upload_bytes // 0)+$du) |
        .value.download_bytes=((.value.download_bytes // 0)+$dd) |
        .value.last_up=$up | .value.last_down=$down | .value.epoch=$epoch |
        .value.sampled_at=$time
      else . end)
  ' --slurpfile stats "$TX/stats.json" --arg epoch "$epoch" --arg time "$(date -u +%FT%TZ)"
}

sample_logs() {
  local inode offset old_inode size bytes lines tag
  [ -r "$LOG_DIR/access.log" ] || return 0
  inode="$(stat -c %i "$LOG_DIR/access.log")"
  offset="$(jq -r '.log_offset // 0' "$TX/state.json")"
  old_inode="$(jq -r '.log_inode // ""' "$TX/state.json")"
  size="$(wc -c < "$LOG_DIR/access.log" | tr -d ' ')"
  if [ "$inode" != "$old_inode" ] || [ "$size" -lt "$offset" ]; then offset=0; fi
  [ "$size" -gt "$offset" ] || return 0
  # Leave a partial trailing line for the next sample.
  tail -c "+$((offset + 1))" "$LOG_DIR/access.log" |
    head -c "$((size - offset))" > "$TX/access.txt"
  # wc -l counts complete lines; head excludes a partially written last line.
  lines="$(wc -l < "$TX/access.txt" | tr -d ' ')"
  [ "$lines" -gt 0 ] || return 0
  head -n "$lines" "$TX/access.txt" > "$TX/connections.txt"
  bytes="$(wc -c < "$TX/connections.txt" | tr -d ' ')"
  for tag in $(jq -r '.nodes | to_entries[] | select(.value.logging==true) | .key' "$TX/state.json"); do
    valid_name "$tag" || continue
    trusted_path "$LOG_DIR/$tag-connections.log" file
    touch "$LOG_DIR/$tag-connections.log"
    chmod 600 "$LOG_DIR/$tag-connections.log"
    awk -v tag="$tag" '
      index($0, "[" tag " -> ") || index($0, "[" tag " >> ") || index($0, "[" tag " ==> ") {
        for (i=1;i<NF;i++) if ($i=="accepted" || $i=="rejected") {
          print $1 " " $2 "\ttarget=" $(i+1) "\tstatus=" $i; break
        }
      }
    ' "$TX/connections.txt" >> "$LOG_DIR/$tag-connections.log"
  done
  state_edit '.log_inode=$inode | .log_offset=$offset' --arg inode "$inode" --argjson offset "$((offset + bytes))"
}

save_only() {
  cp "$TX/state.json" "$TX/next.json"
  mv "$TX/next.json" "$STATE"
  chmod 600 "$STATE"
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

service_diagnostics() {
  echo "服务诊断（最近记录）:" >&2
  if [ "$INIT" = systemd ]; then
    systemctl status "$SERVICE" --no-pager --full >&2 || true
    journalctl -u "$SERVICE" -n 20 --no-pager >&2 || true
    echo "继续排查: journalctl -u $SERVICE -n 50 --no-pager" >&2
  else
    rc-service "$SERVICE" status >&2 || true
    echo "继续排查: rc-service $SERVICE status；检查 /etc/init.d/$SERVICE 中配置的日志路径。" >&2
  fi
  echo "检查监听端口: ss -lntp；检查配置: $XRAY_BIN run -test -format json -config $CONFIG" >&2
}

apply() {
  sample_stats
  sync_reality_filters "$TX/config.json" "$TX/state.json" "$TX/next.json"
  mv "$TX/next.json" "$TX/config.json"
  state_edit '
    reduce $config[0].inbounds[] as $i (. ;
      if .nodes[$i.tag]!=null then .nodes[$i.tag].inbound=$i else . end)
  ' --slurpfile config "$TX/config.json"
  "$XRAY_BIN" run -test -format json -config "$TX/config.json" ||
    die "配置检查失败，未应用。"
  state_edit '.nodes |= with_entries(.value.epoch="" | .value.last_up=0 | .value.last_down=0)'
  cp "$TX/config.json" "$TX/next.json"
  APPLY_STARTED=1; APPLY_DONE=0
  mv "$TX/next.json" "$CONFIG"
  save_only
  chmod 600 "$CONFIG" "$STATE"
  echo "正在重启 Xray；同一进程中所有节点的现有连接会中断。"
  if ! service_action "$SERVICE" restart; then
    service_diagnostics
    die '新配置启动失败。'
  fi
  sleep 1
  if ! service_action "$SERVICE" status >/dev/null 2>&1; then
    service_diagnostics
    die '新配置启动后退出。'
  fi
  APPLY_DONE=1
  echo "配置已应用，Xray 服务正在运行。"
}

persist_node() {
  # Enabled nodes live in config; disabled ones live only in manager state.
  config_edit '
    if $state[0].nodes[$tag].disabled==true then
      .inbounds |= map(select(.tag != $tag))
    elif any(.inbounds[]; .tag==$tag and (.protocol=="vless" or .protocol=="shadowsocks")) then
      .inbounds |= map(if .tag==$tag then $state[0].nodes[$tag].inbound else . end)
    else .inbounds += [$state[0].nodes[$tag].inbound] end
  ' --arg tag "$1" --slurpfile state "$TX/state.json"
}

install_sampler() {
  ensure_cron
  trusted_path "$RUNNER" file
  if [ "$SELF" != "$RUNNER" ]; then
    cp "$SELF" "$TX/runner.sh"
    chmod 700 "$TX/runner.sh"
    mv "$TX/runner.sh" "$RUNNER"
  fi
  chmod 700 "$RUNNER"
  state_edit '.sampler=true'
  {
    crontab -l 2>/dev/null | awk '!/# xray-node-manager$/ && !/# xray-node-manager-boot$/'
    printf "* * * * * PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin XRAY_DIR='%s' CONFIG='%s' STATE='%s' XRAY_BIN='%s' LOG_DIR='%s' SERVICE='%s' '%s' --sample # xray-node-manager\n" \
      "$XRAY_DIR" "$CONFIG" "$STATE" "$XRAY_BIN" "$LOG_DIR" "$SERVICE" "$RUNNER"
  } | crontab -

}

configure_statistics() {
  local tag api_tag
  tag="$1"
  api_tag="$(jq -r '.api.tag // "NodeStatsAPI"' "$TX/config.json")"
  if jq -e '.api.tag != null' "$TX/config.json" >/dev/null; then
    [ -n "$(api_address)" ] || die "已有 API 不是本机 dokodemo-door 入站，未自动改写。"
  else
    jq -e --arg tag "$api_tag" '
      any(.inbounds[]?; .tag==$tag or .port==10085) or any(.outbounds[]?; .tag==$tag)
    ' "$TX/config.json" >/dev/null && die "统计 API 名称或端口 10085 已占用。"
    config_edit '
      .inbounds += [{tag:$tag,listen:"127.0.0.1",port:10085,
        protocol:"dokodemo-door",settings:{address:"127.0.0.1"}}] |
      .outbounds = ((.outbounds // []) + [{tag:$tag,protocol:"freedom"}]) |
      .routing.rules = [{type:"field",inboundTag:[$tag],outboundTag:$tag}] + (.routing.rules // [])
    ' --arg tag "$api_tag"
  fi
  config_edit '
    .api.tag=$tag | .api.services=((.api.services // [])+["StatsService"] | unique) |
    .stats=(.stats // {}) |
    .policy.system.statsInboundUplink=true | .policy.system.statsInboundDownlink=true
  ' --arg tag "$api_tag"
  state_edit '.nodes[$tag].statistics=true' --arg tag "$tag"
  install_sampler
}

enable_statistics() {
  configure_statistics "$1"
  apply
  echo "节点字节统计已开启；每分钟保存一次上下行累计值。"
}

enable_logging() {
  local tag existing
  tag="$1"
  echo "只记录目标域名/IP:端口和连接状态，不记录路径、正文或精确包数。"
  echo "Xray 原始访问日志是全局的；采样任务按精确入站标签分流为节点日志。"
  confirm "开启 $tag 的日志？" || return 0
  existing="$(jq -r '.log.access // ""' "$TX/config.json")"
  case "$existing" in ""|none|"$LOG_DIR/access.log") ;; *) die "已有自定义访问日志 ${existing}，未自动覆盖。";; esac
  mkdir -p "$LOG_DIR"
  chmod 700 "$LOG_DIR"
  touch "$LOG_DIR/access.log"; chmod 600 "$LOG_DIR/access.log"
  config_edit '.log.access=$path | .log.dnsLog=false' --arg path "$LOG_DIR/access.log"
  state_edit '.nodes[$tag].logging=true' --arg tag "$tag"
  install_sampler
  apply
  echo "节点日志: $LOG_DIR/$tag-connections.log"
}

show_stats() {
  local tag
  tag="$1"
  jq -r --arg tag "$tag" '
    .nodes[$tag] |
    "统计开关: \(.statistics // false)",
    "累计上行: \(.upload_bytes // 0) 字节",
    "累计下行: \(.download_bytes // 0) 字节",
    "本周期使用: \([0, ((.upload_bytes // 0)+(.download_bytes // 0)-(.quota_base_bytes // 0))] | max) 字节",
    "月流量上限: \(.quota_gib // 0) GiB (0=不限，上下行合计)",
    "重置日: 每月 \(.reset_day // 1) 日 UTC 00:00（短月份取月末）",
    "当前周期: \(.quota_cycle // "未开通")",
    "停用原因: \(.disabled_reason // "无")",
    "最近采样: \(.sampled_at // "尚未采样")",
    "连接上限: \(.max_connections // 0) (0=无限制)",
    "节点日志: \(.logging // false)"
  ' "$TX/state.json"
  if [ -r "$LOG_DIR/$tag-connections.log" ]; then
    trusted_path "$LOG_DIR/$tag-connections.log" file
    echo "最近 30 条目标连接记录:"
    tail -n 30 "$LOG_DIR/$tag-connections.log"
  fi
}

tcp_limit_supported() {
  local proto network transport port count
  proto="$(node_value "$1" '.protocol')"
  network="$(node_value "$1" '.settings.network // "tcp,udp"')"
  transport="$(node_value "$1" '.streamSettings.network // "tcp"')"
  case "$proto:$network:$transport" in
    vless:*:tcp|vless:*:raw|shadowsocks:tcp:tcp) ;;
    *) die "此版本仅支持 TCP VLESS/SS 的连接数软限制；UDP 或其他传输不接受非零上限。" ;;
  esac
  port="$(node_value "$1" '.port')"
  valid_port "$port" || die "连接限制要求单个数值监听端口。"
  count="$(jq --argjson port "$port" '[.nodes[].inbound | select(.port==$port)] | length' "$TX/state.json")"
  [ "$count" -eq 1 ] || die "多个节点共享此端口，不能可靠按节点计数。"
}

set_max_connections() {
  local tag value port
  tag="$1"
  value="$(edit_value "最大连接数，0=无限制；当前 $(state_value "$tag" '.max_connections // 0')")"
  has_value "$value" || return 0
  valid_number "$value" || die "请输入非负整数（不要加前导零）。"
  if [ "$value" -gt 0 ]; then
    tcp_limit_supported "$tag"
    port="$(node_value "$tag" '.port')"
    command -v ss >/dev/null 2>&1 || die "缺少 ss，请安装 iproute2（Alpine: iproute2-ss；RPM 系统: iproute）。"
    ss -Hnt state established "sport = :$port" > "$TX/connections.txt" ||
      die "当前环境无法读取 TCP 连接。"
    echo "每分钟检查本机该端口的 ESTABLISHED TCP 连接；超限会停用整个节点，需手动启用。"
    echo "不是按 IP 限制，不是即时拒绝新连接，不计 Mux 内部逻辑流，也不代表人数。"
    confirm "使用此软限制策略？" || return 0
    install_sampler
  fi
  state_edit '.nodes[$tag].max_connections=$value' --arg tag "$tag" --argjson value "$value"
  save_only
  echo "连接上限已保存。"
}

quota_period() {
  # Use Gregorian calendar arithmetic instead of GNU date extensions (BusyBox compatible).
  jq -nr --arg today "$(date -u +%Y-%m-%d)" --argjson day "$1" '
    def monthdays($y;$m):
      if $m==2 then
        if ($y%400==0 or ($y%4==0 and $y%100!=0)) then 29 else 28 end
      elif ([4,6,9,11] | index($m))!=null then 30 else 31 end;
    def pad: tostring | if length<2 then "0"+. else . end;
    ($today | split("-") | map(tonumber)) as $d |
    (if $d[2] >= ([$day,monthdays($d[0];$d[1])] | min) then $d[0:2]
     elif $d[1]==1 then [$d[0]-1,12] else [$d[0],$d[1]-1] end) as $p |
    ($p[0]|tostring)+"-"+($p[1]|pad)+"-"+([$day,monthdays($p[0];$p[1])] | min | pad)
  '
}

prepare_quota_cycles() {
  local tag period
  for tag in $(jq -r '.nodes | to_entries[] | select((.value.quota_gib // 0)>0) | .key' "$TX/state.json"); do
    period="$(quota_period "$(state_value "$tag" '.reset_day // 1')")"
    # A backwards clock jump must not give the node a second allowance.
    state_edit '
      .nodes[$tag] |= (
        if .quota_cycle==null or $period>.quota_cycle then
          .quota_cycle=$period |
          .quota_base_bytes=((.upload_bytes // 0)+(.download_bytes // 0)) |
          if .disabled_reason=="monthly_quota" then .quota_reset_pending=true else . end
        else . end)
    ' --arg tag "$tag" --arg period "$period"
  done
}

quota_exhausted() {
  jq -e --arg tag "$1" '.nodes[$tag] |
    (.quota_gib // 0)>0 and
    ((.upload_bytes // 0)+(.download_bytes // 0)-(.quota_base_bytes // 0)) >= (.quota_gib*1073741824)
  ' "$TX/state.json" >/dev/null
}

set_monthly_quota() {
  local tag quota day period previous_day
  tag="$1"
  quota="$(edit_value "月流量上限 GiB，0=不限；当前 $(state_value "$tag" '.quota_gib // 0')")"
  has_value "$quota" || return 0
  valid_number "$quota" || die "请输入非负整数 GiB（不要加前导零）。"
  if [ "$quota" -eq 0 ]; then
    state_edit '.nodes[$tag].quota_gib=0 |
      if .nodes[$tag].disabled_reason=="monthly_quota" then
        .nodes[$tag].quota_reset_pending=true else . end' --arg tag "$tag"
    check_limits
    echo "月流量限制已取消。"
    return
  fi
  day="$(edit_value "每月重置日 1–31，UTC 00:00；短月份取月末；当前 $(state_value "$tag" '.reset_day // 1')")"
  has_value "$day" || return 0
  valid_number "$day" && [ "$day" -ge 1 ] && [ "$day" -le 31 ] || die "重置日必须为 1–31。"
  period="$(quota_period "$day")"
  previous_day="$(state_value "$tag" '.reset_day // 1')"
  echo "上行+下行合计，每分钟检查一次；超额停用，新周期自动恢复因流量超额停用的节点。"
  echo "首次开通从现在开始计费；已有配额改上限/重置日保留本周期用量，不清零累计统计。"
  confirm "保存月流量限制？" || return 0
  state_edit '
    .nodes[$tag] |= (
      if .quota_cycle==null then
        .quota_base_bytes=((.upload_bytes // 0)+(.download_bytes // 0)) | .quota_cycle=$period
      elif $day!=$previous_day then .quota_cycle=$period else . end |
      .quota_gib=$quota | .reset_day=$day |
      if .disabled_reason=="monthly_quota" then .quota_reset_pending=true else . end)
  ' --arg tag "$tag" --argjson quota "$quota" --argjson day "$day" \
    --argjson previous_day "$previous_day" --arg period "$period"
  if [ "$(state_value "$tag" '.statistics // false')" != true ]; then
    configure_statistics "$tag"
    apply
  else
    install_sampler
  fi
  check_limits
  echo "月流量策略已保存。"
}

check_limits() {
  local changed tag port count max
  changed=0
  for tag in $(jq -r '.nodes | to_entries[] |
    select(.value.quota_reset_pending==true or
      (.value.disabled!=true and (.value.quota_gib // 0)>0)) | .key' "$TX/state.json"); do
    if [ "$(state_value "$tag" '.quota_reset_pending // false')" = true ]; then
      state_edit 'del(.nodes[$tag].quota_reset_pending)' --arg tag "$tag"
      if [ "$(state_value "$tag" '.disabled_reason // ""')" = monthly_quota ] &&
         ! quota_exhausted "$tag"; then
        state_edit '.nodes[$tag].disabled=false | .nodes[$tag].disabled_reason=null' --arg tag "$tag"
        persist_node "$tag"
        changed=1
        echo "节点 $tag 的流量配额已恢复，自动启用。" >&2
      fi
    fi
    if [ "$(state_value "$tag" '.disabled // false')" != true ] && quota_exhausted "$tag"; then
      state_edit '.nodes[$tag].disabled=true | .nodes[$tag].disabled_reason="monthly_quota"' --arg tag "$tag"
      persist_node "$tag"
      changed=1
      echo "节点 $tag 已达到月流量上限，停用。" >&2
    fi
  done
  for tag in $(jq -r '.nodes | to_entries[] |
    select(.value.disabled!=true and (.value.max_connections // 0)>0) | .key' "$TX/state.json"); do
    port="$(node_value "$tag" '.port')"
    valid_port "$port" || continue
    command -v ss >/dev/null 2>&1 || { echo "缺少 ss，未执行 $tag 的连接限制。" >&2; continue; }
    ss -Hnt state established "sport = :$port" > "$TX/connections.txt" ||
      { echo "无法读取 $tag 的连接数，未判为零。" >&2; continue; }
    count="$(wc -l < "$TX/connections.txt" | tr -d ' ')"
    max="$(state_value "$tag" '.max_connections')"
    if [ "$count" -gt "$max" ]; then
      state_edit '.nodes[$tag].disabled=true | .nodes[$tag].disabled_reason="connection_limit"' --arg tag "$tag"
      persist_node "$tag"
      changed=1
      printf '%s 节点 %s 连接数 %s > %s，停用节点。\n' "$(date -u +%FT%TZ)" "$tag" "$count" "$max" >&2
    fi
  done
  if [ "$changed" -eq 1 ]; then apply; else save_only; fi
}

export_node() {
  local tag="$1" format="${2:-}" host port
  confirm "导出内容包含节点凭据，显示 $tag 的客户端配置/链接？" || return 0
  if [ -z "$format" ]; then
    printf '%s\n' '格式: uri / xray / singbox / mihomo / subscription' >&2
    format="$(ask '导出格式' xray)"
  fi
  host="$(state_value "$tag" '.public_host // ""')"
  port="$(state_value "$tag" '.public_port // ""')"
  if [ -z "$host" ]; then
    host="$(edit_value '客户端公网地址（域名/IP；IPv6 不加方括号）')"
    has_value "$host" || return 0
  fi
  if [ -z "$port" ]; then
    port="$(edit_value '外部访问端口（NAT 填外部映射端口）')"
    has_value "$port" || return 0
  fi
  CLIENT_OUTBOUND="$(client_outbound "$(node "$tag")" "$host" "$port")"
  render_client "$format" "$CLIENT_OUTBOUND" "$tag" > "$TX/client-export.json"
  if [ "$format" = xray ]; then
    "$XRAY_BIN" run -test -format json -config "$TX/client-export.json" >&2 || die '客户端配置检查失败。'
  fi
  state_edit '.nodes[$tag].public_host=$host | .nodes[$tag].public_port=$port' \
    --arg tag "$tag" --arg host "$host" --argjson port "$port"
  save_only
  cat "$TX/client-export.json"
}
show_link() { export_node "$1" uri; }

diagnose_node() {
  local tag="$1" security host
  echo '检查当前 Xray 配置...'
  "$XRAY_BIN" run -test -format json -config "$CONFIG" || die '当前配置未通过校验。'
  service_action "$SERVICE" status || { service_diagnostics; return 1; }
  security="$(node_value "$tag" '.streamSettings.security // "none"')"
  if [ "$security" = reality ]; then
    WORK_DIR="$TX"
    host="$(node_value "$tag" '.streamSettings.realitySettings.serverNames[0]')"
    probe_sni "$host" || die '当前 SNI 不可用；请修改目标或恢复出站网络。'
  elif [ "$security" = tls ]; then
    host="$(node_value "$tag" '.streamSettings.tlsSettings.certificates[0].certificateFile')"
    openssl x509 -in "$host" -noout -subject -dates -checkend 604800 || echo '警告：证书将在 7 天内到期，或文件无法读取。'
  fi
  echo '本机检查完成。公网连通性仍需从客户端验证 NAT 映射和防火墙。'
}

verify_listener() {
  local port="$1" listeners pid binary
  command -v ss >/dev/null 2>&1 || die '缺少 ss，无法确认 Xray 的监听端口。'
  listeners="$(ss -Hlntp "sport = :$port")" || return 2
  [ -n "$listeners" ] || return 1
  binary="$(readlink -f "$XRAY_BIN")"
  for pid in $(printf '%s\n' "$listeners" | grep -oE 'pid=[0-9]+' | cut -d= -f2); do
    [ "$(readlink -f "/proc/$pid/exe" 2>/dev/null)" != "$binary" ] || return 0
  done
  return 2
}

# The SOCKS URL (including any credentials) goes to curl on stdin, never argv.
verify_egress() {
  local proxy="$1" url="$2" response status address
  response="$(printf 'proxy = "%s"\n' "$proxy" |
    curl -q --config - --noproxy '' --proto '=https' --globoff --fail --silent --show-error \
      --connect-timeout 4 --max-time 9 --max-filesize 256 --write-out '\n%{http_code}' -- "$url" 2>&1)" || {
    case "$response" in
      *'User was rejected by the SOCKS5 server'*) return 2 ;;
      *) return 1 ;;
    esac
  }
  status="$(printf '%s\n' "$response" | tail -n 1)"
  address="$(printf '%s\n' "$response" | sed '$d' | tr -d '\r')"
  case "$status" in 2[0-9][0-9]) ;; *) return 1 ;; esac
  case "$address" in ''|*[!0-9a-fA-F.:]*) return 1 ;; esac
  case "$address" in *.*|*:*) ;; *) return 1 ;; esac
  printf '%s\n' "$address"
}

verify_node() {
  local tag="$1" info port host public_port route proxy url direct='' landing=''
  info="$(node_inventory | jq -ce --arg tag "$tag" '.[] | select(.tag==$tag)')" || die '节点不存在。'
  [ "$(printf '%s' "$info" | jq -r '.disabled')" != true ] || die '节点已停用，请先启用后再验收。'
  printf '%s' "$info" | jq -e '.inbound |
    .protocol=="vless" and .streamSettings.security=="reality" and
    ((.streamSettings.network // "raw") | IN("tcp","raw")) and
    (.settings.clients | length==1 and .[0].flow=="xtls-rprx-vision")' >/dev/null ||
    die '首版链路验收仅支持单凭据 TCP / Reality / Vision 节点。'
  port="$(printf '%s' "$info" | jq -r '.inbound.port')"
  valid_port "$port" || die '首版链路验收仅支持单个内部监听端口。'
  "$XRAY_BIN" run -test -format json -config "$CONFIG" >/dev/null 2>&1 ||
    die '当前配置未通过校验，请先运行节点诊断。'
  service_action "$SERVICE" status >/dev/null 2>&1 || die 'Xray 服务未运行，请先检查服务状态。'
  if verify_listener "$port"; then
    printf '通过：Xray 正在监听内部 TCP 端口 %s。\n' "$port"
  else
    case "$?" in
      1) die "内部 TCP 端口 $port 没有监听；先检查运行中的服务是否已加载当前配置。" ;;
      *) die "无法确认内部 TCP 端口 $port 由 Xray 监听；请检查监听进程。" ;;
    esac
  fi
  echo '外部 TCP 和客户端请求：未验证。请在独立网络上的客户端完成下方步骤。'
  host="$(printf '%s' "$info" | jq -r '.public_host // empty')"
  public_port="$(printf '%s' "$info" | jq -r '.public_port // empty')"
  [ -n "$host" ] || host="$(edit_value '客户端公网地址（IPv6 不加方括号）')"
  [ -n "$host" ] || return 0
  [ -n "$public_port" ] || public_port="$(edit_value '客户端访问的外部端口')"
  [ -n "$public_port" ] || return 0
  valid_host "$host" && valid_port "$public_port" || die '客户端地址或外部端口无效。'

  route="$(jq -r --arg tag "$tag" '
    [$tag+"Out"] as $tags |
    [.outbounds[]? | select(.tag==$tags[0])] as $o |
    if ($o|length)!=1 or
      (first(.routing.rules[]? | select(((.inboundTag // [$tag]) | index($tag)) != null)) !=
        {type:"field",inboundTag:[$tag],outboundTag:$tags[0]})
      then "custom"
    else $o[0].protocol end' "$CONFIG")"
  case "$route" in freedom|socks) ;; *) die '首版仅支持安装器创建的直连或单 SOCKS5 中转路由。' ;; esac
  url="$(edit_value '你控制的 HTTPS 出口回显 URL（200，正文仅为请求来源 IP）')"
  [ -n "$url" ] || return 0
  printf '%s\n' "$url" | grep -Eq '^https://[][A-Za-z0-9.:/_~%+-]+$' ||
    die '请输入不含账号、查询参数或片段的 HTTPS URL。'
  case "${url#https://}" in /*) die 'HTTPS URL 缺少主机。' ;; esac

  if [ "$route" = socks ]; then
    # Accept the installer/manager's single endpoint, including legacy servers[].
    proxy="$(jq -er --arg tag "${tag}Out" '
      .outbounds[] | select(.tag==$tag) |
      select(.proxySettings==null and .streamSettings==null) |
      .settings |
      (if has("servers") then
         .servers | select(length==1) | .[0] | select(.user==null and .pass==null)
       else
         select(.users==null) | .users = (if (.user // "")!="" then [{user,pass}] else [] end)
       end) |
      (.users // []) as $u |
      select(($u|length)<=1 and (.address|test("^[-.a-zA-Z0-9:]+$")) and
        (.port|type=="number" and .>=1 and .<=65535)) |
      "socks5h://" +
      (if ($u|length)==1 then (($u[0].user|@uri)+":"+($u[0].pass|@uri)+"@") else "" end) +
      (if (.address|contains(":")) then "["+.address+"]" else .address end) + ":" + (.port|tostring)
    ' "$CONFIG" 2>/dev/null)" || die '无法识别单一 SOCKS5 落地；未验证中转。'
    command -v curl >/dev/null 2>&1 || die '缺少 curl，无法验证 SOCKS5 落地。'
    if landing="$(verify_egress "$proxy" "$url")"; then
      echo '通过：中转机用当前 SOCKS5 设置完成了 HTTPS 请求。'
      direct="$(verify_egress '' "$url")" || echo '中转机直出基准不可用，暂不能区分落地与直出。'
    else
      case "$?" in
        2) echo '失败：SOCKS5 落地拒绝用户名/密码。请核对中转节点的落地凭据。' ;;
        *) echo '失败：经 SOCKS5 落地未完成 HTTPS 请求。请检查落地监听、认证和到回显点的连通性。' ;;
      esac
    fi
  fi
  echo '把菜单 13 导出的 Xray JSON 保存为 client.json（或替换命令中的文件名）。'
  echo '在独立网络上的客户端运行（需要 xray、curl 和 Python 3）：'
  printf "  python3 xray-verify-client.py client.json '%s' %s '%s'" "$host" "$public_port" "$url"
  if [ "$route" = socks ]; then
    printf ' --relay'
    if [ -n "$landing" ] && [ -n "$direct" ]; then
      printf " --egress '%s' '%s'" "$landing" "$direct"
    fi
  fi
  printf '\n'
}

set_enabled() {
  local tag disabled
  tag="$1"; disabled="$2"
  if [ "$disabled" = false ] && quota_exhausted "$tag"; then
    die "本周期配额已用尽，请提高/取消月流量限制，或等待下次重置。"
  fi
  state_edit '.nodes[$tag].disabled=$disabled | .nodes[$tag].disabled_reason=
    (if $disabled then "manual" else null end)' --arg tag "$tag" --argjson disabled "$disabled"
  persist_node "$tag"
  apply
  if [ "$disabled" = true ]; then echo "节点 $tag 已停用。"; else echo "节点 $tag 已启用。"; fi
}

rename_node() {
  local tag new
  tag="$1"; new="$(edit_value "新名称（英文字母开头，后续仅字母和数字）")"
  has_value "$new" || return 0
  valid_name "$new" || die "名称无效。"
  [ "$new" != "$tag" ] || { echo "名称未改变。"; return 0; }
  trusted_path "$LOG_DIR/$tag-connections.log" file
  trusted_path "$LOG_DIR/$new-connections.log" file
  [ ! -e "$LOG_DIR/$new-connections.log" ] || die "新名称日志已存在，请先处理: $LOG_DIR/$new-connections.log"
  jq -e --arg new "$new" '
    .nodes[$new]!=null or any(.nodes[]; .inbound.tag==($new+"Out"))
  ' "$TX/state.json" >/dev/null && die "节点名称已存在。"
  jq -e --arg new "$new" 'any(.inbounds[]?; .tag==$new or .tag==($new+"Out")) or
    any(.outbounds[]?; .tag==$new or .tag==($new+"Out"))' "$TX/config.json" >/dev/null &&
    die "新名称或关联出口名称冲突。"
  config_edit '
    .inbounds |= map(if .tag==$old then .tag=$new else . end) |
    .outbounds = ((.outbounds // []) | map(if .tag==($old+"Out") then .tag=($new+"Out") else . end)) |
    walk(if type=="object" then
      (if (.inboundTag? | type)=="array" then .inboundTag |= map(if .==$old then $new else . end) else . end) |
      (if .outboundTag?==($old+"Out") then .outboundTag=($new+"Out") else . end) |
      (if .dialerProxy?==($old+"Out") then .dialerProxy=($new+"Out") else . end) |
      (if .proxySettings?.tag==($old+"Out") then .proxySettings.tag=($new+"Out") else . end)
    else . end)
  ' --arg old "$tag" --arg new "$new"
  state_edit '
    .nodes[$new]=.nodes[$old] | .nodes[$new].inbound.tag=$new | del(.nodes[$old])
  ' --arg old "$tag" --arg new "$new"
  apply
  if [ -e "$LOG_DIR/$tag-connections.log" ]; then
    mv "$LOG_DIR/$tag-connections.log" "$LOG_DIR/$new-connections.log"
  fi
  echo "已改名为 ${new}，请重新显示导入链接。"
  printf '%s\n' "$new" > "$TX/selected-node"
}

delete_node() {
  local tag export_name
  tag="$1"
  confirm "永久删除 $tag 的配置、凭据及安装器生成的客户端文件？不生成备份，已有日志保留。" || return 0
  export_name="$(state_value "$tag" '.export_name // ""')"
  if [ -n "$export_name" ]; then
    valid_name "$export_name" || die '保存的客户端导出名称无效，未删除。'
    trusted_path "$XRAY_DIR/client-${export_name}.json" file
  fi
  config_edit '
    .inbounds |= map(select(.tag!=$tag)) |
    .routing.rules = [(.routing.rules // [])[] |
      if (.inboundTag? | type)=="array" and (.inboundTag | index($tag))!=null
      then .inboundTag |= map(select(.!=$tag)) | select(.inboundTag | length>0) else . end] |
    ([.. | objects | .outboundTag?, .dialerProxy?, .proxySettings?.tag?] |
      any(.==($tag+"Out"))) as $used |
    if $used then . else .outbounds = [(.outbounds // [])[] | select(.tag!=($tag+"Out"))] end
  ' --arg tag "$tag"
  state_edit 'del(.nodes[$tag])' --arg tag "$tag"
  if ! jq -e 'any(.nodes[]; .logging==true)' "$TX/state.json" >/dev/null &&
     [ "$(jq -r '.log.access // ""' "$TX/config.json")" = "$LOG_DIR/access.log" ]; then
    config_edit '.log.access="none"'
  fi
  apply
  [ -z "$export_name" ] || rm -f "$XRAY_DIR/client-${export_name}.json"
  echo "节点已删除。"
}

edit_relay_outbound() {
  local tag="$1" current previous protocol host port password user='' auth method servers settings
  current="$(jq -c --arg tag "$tag" '[.outbounds[]? | select(.tag==($tag+"Out"))] |
    if length==1 then .[0] else empty end' "$TX/config.json")"
  previous="$(printf '%s' "$current" | jq -r '.protocol // empty')"
  case "$previous" in shadowsocks|socks) ;; *) die '没有此节点专属的 SS / SOCKS5 中转出口。' ;; esac
  # Accept both legacy servers[] and current flat SOCKS settings. Never flatten a pool.
  servers="$(printf '%s' "$current" | jq -c '.settings | if has("servers") then .servers else [.] end')"
  [ "$(printf '%s' "$servers" | jq 'length')" -eq 1 ] || die '多个落地服务器的出口不提供此快捷修改。'
  [ "$(printf '%s' "$servers" | jq '.[0].users // [] | length')" -le 1 ] || die '多个认证用户的出口不提供此快捷修改。'
  if [ "$previous" = socks ]; then protocol=2; else protocol=1; fi
  protocol="$(ask '落地协议: 1. Shadowsocks  2. SOCKS5  0. 取消' "$protocol")"
  case "$protocol" in
    0) echo '已取消。'; return 0 ;;
    1) protocol=shadowsocks ;;
    2) protocol=socks ;;
    *) die '落地协议只能选择 1 或 2。' ;;
  esac
  host="$(edit_value "落地公网地址（当前 $(printf '%s' "$servers" | jq -r '.[0].address')；IPv6 不加方括号）")"
  has_value "$host" || return 0
  valid_host "$host" || die '地址无效。'
  port="$(edit_value "落地外部端口（当前 $(printf '%s' "$servers" | jq -r '.[0].port')）")"
  has_value "$port" || return 0
  valid_port "$port" || die '端口无效。'
  if [ "$protocol" = shadowsocks ]; then
    method="$(printf '%s' "$servers" | jq -r '.[0].method // "aes-128-gcm"')"
    method="$(ask 'SS 加密方式: aes-128-gcm / chacha20-ietf-poly1305 / 2022-blake3-aes-128-gcm / 2022-blake3-aes-256-gcm' "$method")"
    case "$method" in
      aes-128-gcm|chacha20-ietf-poly1305|2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm) ;;
      *) die '不支持此 SS 加密方式。' ;;
    esac
    password="$(edit_value '落地 SS 密码/密钥')"
    has_value "$password" || return 0
    settings="$(jq -cn --arg host "$host" --argjson port "$port" --arg method "$method" --arg password "$password" '
      {address:$host,port:$port,method:$method,password:$password}')"
  else
    echo 'SOCKS5 不加密中转到落地的连接；请使用可信专网或已有加密隧道。'
    auth="$(ask 'SOCKS5 认证: 1. 用户名/密码  2. 无认证  0. 取消' 1)"
    case "$auth" in
      0) echo '已取消。'; return 0 ;;
      1)
        user="$(edit_value '落地 SOCKS5 用户名')"
        has_value "$user" || return 0
        password="$(edit_value '落地 SOCKS5 密码')"
        has_value "$password" || return 0
        socks_credential_valid "$user" && socks_credential_valid "$password" ||
          die 'SOCKS5 用户名和密码各需 1–255 字节，不能包含控制字符。' ;;
      2) password='' ;;
      *) die '认证方式只能选择 1 或 2。' ;;
    esac
    settings="$(jq -cn --arg host "$host" --argjson port "$port" --arg user "$user" --arg password "$password" '
      {address:$host,port:$port} + (if $user!="" then {users:[{user:$user,pass:$password}]} else {} end)')"
  fi
  # Keep unrelated outbound options, and compatible settings on same-protocol edits.
  config_edit '.outbounds |= map(if .tag==($tag+"Out") then
    (if .protocol==$protocol then
      if .settings | has("servers") then
        .settings.servers[0] |= (del(.users,.user,.pass) + $settings)
      else .settings |= (del(.user,.pass,.users) + ($settings | del(.users)) +
        (if $settings.users then {user:$settings.users[0].user,pass:$settings.users[0].pass} else {} end)) end
     else .protocol=$protocol | .settings={servers:[$settings]} end)
    else . end)' --arg tag "$tag" --arg protocol "$protocol" --argjson settings "$settings"
  apply
  echo '中转出口已更新；客户端入站参数不变。'
}

edit_config() {
  local tag value proto transport mode sni_checked
  tag="$1"
  node_summary "$tag" "$TX/state.json" "$TX/config.json"
  echo "1. 内部监听端口"
  echo "2. 外部访问/映射端口"
  echo "3. 客户端公网地址"
  echo "4. SNI / Reality 目标"
  echo "5. UUID / 节点密码"
  echo "6. 节点名称"
  echo "7. 中转落地协议（SS / SOCKS5）、地址、端口和认证"
  echo "8. XHTTP 路径/模式 或 gRPC serviceName"
  echo "0. 返回"
  case "$(ask "选择配置项目")" in
    1)
      value="$(edit_value "新的内部端口（当前 $(node_value "$tag" '.port')）")"
      has_value "$value" || return 0
      valid_port "$value" || die "端口无效。"
      [ "$value" != "$(node_value "$tag" '.port')" ] || { echo '端口未改变。'; return 0; }
      if port_in_use "$value"; then die '该端口已被系统监听器占用，未中断现有节点。'; fi
      jq -e --arg tag "$tag" --argjson port "$value" '
        any(.nodes | to_entries[]; .key!=$tag and .value.inbound.port==$port)
      ' "$TX/state.json" >/dev/null && die "端口已被另一节点保留。"
      jq -e --arg tag "$tag" --argjson port "$value" '
        any(.inbounds[]; .tag!=$tag and
          ((.port | type)!="number" or .port==$port))
      ' "$TX/config.json" >/dev/null && die "配置端口冲突或存在无法自动检查的端口范围。"
      state_edit '.nodes[$tag].inbound.port=$value' --arg tag "$tag" --argjson value "$value"
      persist_node "$tag"; apply
      echo "内部端口已修改，外部映射未改变；请同步服务商 NAT 映射。"
      ;;
    2)
      value="$(edit_value "新的外部端口（当前 $(state_value "$tag" '.public_port // "未设置"')）")"
      has_value "$value" || return 0
      valid_port "$value" || die "端口无效。"
      state_edit '.nodes[$tag].public_port=$value' --arg tag "$tag" --argjson value "$value"; save_only
      echo "外部端口已更新为 $value，请重新显示导入链接。"
      ;;
    3)
      value="$(edit_value "新的客户端公网地址（当前 $(state_value "$tag" '.public_host // "未设置"')）")"
      has_value "$value" || return 0
      valid_host "$value" || die "地址无效。"
      state_edit '.nodes[$tag].public_host=$value' --arg tag "$tag" --arg value "$value"; save_only
      echo "客户端公网地址已更新为 $value，请重新显示导入链接。"
      ;;
    4)
      proto="$(node_value "$tag" '.protocol')"
      value="$(edit_value "新 SNI，或输入 auto 检测候选（当前 $(node_value "$tag" '.streamSettings.realitySettings.serverNames[0] // "不适用"')）")"
      has_value "$value" || return 0
      WORK_DIR="$TX"; sni_checked=0
      if [ "$value" = auto ]; then
        SERVER_NAME="$(node_value "$tag" '.streamSettings.realitySettings.serverNames[0] // "www.nvidia.com"')"
        choose_reality_sni; value="$SERVER_NAME"; sni_checked=1
      else
        value="$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')"
      fi
      valid_sni "$value" || die "域名无效；Cloudflare 仅允许 speed.cloudflare.com。"
      case "$proto" in
        vless)
          [ "$(node_value "$tag" '.streamSettings.security')" = reality ] || die "不是 Reality 节点。"
          echo "正在检查 $value 的 Reality 兼容性..."
          if [ "$sni_checked" -ne 1 ]; then
            probe_sni "$value" || die "SNI 未通过 Reality 兼容性检查，未应用修改。"
          fi
          state_edit '.nodes[$tag].inbound.streamSettings.realitySettings |=
            (.serverNames=[$value] | .dest=($value+":443") | if has("target") then .target=($value+":443") else . end)' \
            --arg tag "$tag" --arg value "$value"
          state_edit '.nodes[$tag].sni=$value' --arg tag "$tag" --arg value "$value"
          persist_node "$tag"; apply
          echo "SNI 与目标已更新，请重新导出客户端配置。"
          ;;
        *) die "SS 没有 SNI。" ;;
      esac
      ;;
    5)
      value="$(edit_value "输入新 UUID/密码（更改后旧链接失效）")"
      has_value "$value" || return 0
      case "$(node_value "$tag" '.protocol')" in
        vless)
          printf '%s\n' "$value" | grep -Eq '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$' || die "UUID 格式无效。"
          [ "$(node_value "$tag" '.settings.clients | length')" -eq 1 ] || die "多个凭据的节点不提供此快捷修改。"
          state_edit '.nodes[$tag].inbound.settings.clients[0].id=$value' --arg tag "$tag" --arg value "$value" ;;
        shadowsocks)
          [ "$(node_value "$tag" '.settings.password // ""')" != "" ] || die "不是单密码 SS。"
          state_edit '.nodes[$tag].inbound.settings.password=$value' --arg tag "$tag" --arg value "$value" ;;

      esac
      persist_node "$tag"; apply
      echo "节点凭据已更新，旧链接失效，请重新显示导入链接。"
      ;;
    6) rename_node "$tag" ;;
    7) edit_relay_outbound "$tag" ;;
    8)
      transport="$(node_value "$tag" '.streamSettings.network // "raw"')"
      case "$transport" in
        xhttp)
          value="$(edit_value "新的 XHTTP 路径（当前 $(node_value "$tag" '.streamSettings.xhttpSettings.path // "/"')）")"
          has_value "$value" || return 0
          printf '%s\n' "$value" | grep -Eq '^/[A-Za-z0-9/_-]+$' || die '路径格式无效。'
          mode="$(edit_value 'XHTTP 模式: auto / packet-up / stream-up / stream-one')"
          has_value "$mode" || return 0
          case "$mode" in auto|packet-up|stream-up|stream-one) ;; *) die '模式无效。' ;; esac
          state_edit '.nodes[$tag].inbound.streamSettings.xhttpSettings |= (.path=$value | .mode=$mode)' \
            --arg tag "$tag" --arg value "$value" --arg mode "$mode" ;;
        grpc)
          value="$(edit_value "新的 gRPC serviceName（当前 $(node_value "$tag" '.streamSettings.grpcSettings.serviceName')）")"
          has_value "$value" || return 0
          printf '%s\n' "$value" | grep -Eq '^[A-Za-z][A-Za-z0-9_-]*$' || die 'serviceName 格式无效。'
          state_edit '.nodes[$tag].inbound.streamSettings.grpcSettings.serviceName=$value' --arg tag "$tag" --arg value "$value" ;;
        *) die '当前节点没有 XHTTP/gRPC 参数。' ;;
      esac
      persist_node "$tag"; apply
      echo '传输参数已更新，旧客户端参数失效，请重新导出。' ;;
    0) ;;
    *) echo "无效选项。" ;;
  esac
}

run_action() {
  local action tag
  action="$1"; tag="$2"
  if [ "$action" = verify ]; then
    verify_node "$tag"
    return
  fi
  begin
  [ -n "$(node "$tag")" ] || die "节点不存在。"
  sample_stats
  case "$action" in
    link) show_link "$tag" ;;
    export) export_node "$tag" "${EXPORT_FORMAT:-}" ;;
    diagnose) diagnose_node "$tag" ;;
    disable_stats)
      [ "$(state_value "$tag" '.quota_gib // 0')" -eq 0 ] || die '请先取消月流量配额，再关闭统计。'
      state_edit '.nodes[$tag].statistics=false' --arg tag "$tag"
      save_only
      echo '此节点统计已关闭；其他节点的统计保持原设置。' ;;
    stats) sample_logs; show_stats "$tag"; save_only ;;
    enable_stats) enable_statistics "$tag" ;;
    enable_logs) enable_logging "$tag" ;;
    disable_logs)
      state_edit '.nodes[$tag].logging=false' --arg tag "$tag"
      if ! jq -e 'any(.nodes[]; .logging==true)' "$TX/state.json" >/dev/null &&
         [ "$(jq -r '.log.access // ""' "$TX/config.json")" = "$LOG_DIR/access.log" ]; then
        config_edit '.log.access="none"'; apply
      else save_only; fi
      echo "已停止此节点日志分流；其他节点开启日志时，全局原始日志仍包含此节点连接。" ;;
    max) set_max_connections "$tag" ;;
    quota) set_monthly_quota "$tag" ;;
    edit) edit_config "$tag" ;;
    rename) rename_node "$tag" ;;
    enable) set_enabled "$tag" false ;;
    disable) set_enabled "$tag" true ;;
    delete) delete_node "$tag" ;;
  esac
  # Send the committed identity back to the interactive parent (no persistent alias).
  if [ -n "${MENU_RESULT:-}" ]; then
    if [ -r "$TX/selected-node" ]; then
      cp "$TX/selected-node" "$MENU_RESULT"
    elif [ -n "$(node "$tag")" ]; then
      printf '%s\n' "$tag" > "$MENU_RESULT"
    else
      printf '\n' > "$MENU_RESULT"
    fi
  fi
}

# Config takes precedence over saved state for active nodes.
node_inventory() {
  local state="${1:-$STATE}" config="${2:-$CONFIG}"
  {
    [ ! -r "$state" ] || jq -c '.nodes // {} | to_entries[] | .value + {tag:.key}' "$state"
    jq -c '.inbounds[] | select(.protocol=="vless" or .protocol=="shadowsocks") |
      {tag,inbound:.,disabled:false}' "$config"
  } | jq -s 'group_by(.tag) | map(reduce .[] as $n ({}; . + $n)) |
    map(select(.inbound.protocol=="vless" or .inbound.protocol=="shadowsocks"))'
}

list_nodes() {
  printf '%s\n' "$1" | jq -r 'if length==0 then "尚无可管理节点。" else
    to_entries[] | "\(.key+1). \(.value.tag)  [\(.value.inbound.protocol)] 内部端口=\(.value.inbound.port)  \(if .value.disabled then "停用" else "启用" end)" end'
}

node_summary() {
  node_inventory "${2:-$STATE}" "${3:-$CONFIG}" | jq -r --arg tag "$1" '
    def onoff: if . then "开启" else "关闭" end;
    def limit: if .==0 then "不限" else tostring end;
    .[] | select(.tag==$tag) |
    "节点: \(.tag)  [\(.inbound.protocol)]  \(if .disabled then "已停用" else "已启用" end)",
    (if .disabled then "停用原因: \(.disabled_reason | if .=="monthly_quota" then "月流量超限" elif .=="connection_limit" then "连接数超限" elif .=="manual" then "手动停用" else "未记录" end)" else empty end),
    "传输: \(.inbound.streamSettings.network // "tcp") / \(.inbound.streamSettings.security // "none")",
    (if .inbound.streamSettings.network=="xhttp" then "XHTTP: \(.inbound.streamSettings.xhttpSettings.path)  模式: \(.inbound.streamSettings.xhttpSettings.mode // "auto")" elif .inbound.streamSettings.network=="grpc" then "gRPC: \(.inbound.streamSettings.grpcSettings.serviceName)" else empty end),
    "内部端口: \(.inbound.port)  外部端口: \(.public_port // "未设置")",
    "客户端地址: \(.public_host // "未设置")",
    (if .inbound.streamSettings.security=="reality" then "SNI: \(.inbound.streamSettings.realitySettings.serverNames | join(", "))" else empty end),
    "字节统计: \((.statistics // false) | onoff)  连接日志: \((.logging // false) | onoff)",
    "月流量: \((.quota_gib // 0) | limit)\(if (.quota_gib // 0)>0 then " GiB；每月 \(.reset_day // 1) 日 UTC 重置" else "" end)",
    "连接上限: \((.max_connections // 0) | limit)"'
  jq -r --arg tag "$1" '.outbounds[]? | select(.tag==($tag+"Out") and (.protocol=="socks" or .protocol=="shadowsocks")) |
    .protocol as $p | (.settings.servers[0] // .settings) as $s |
    "中转落地: \(if $p=="socks" then "SOCKS5" else "Shadowsocks" end) \(if $s.address | contains(":") then "["+$s.address+"]" else $s.address end):\($s.port)；\(if $p=="shadowsocks" then $s.method elif ($s.users | length)>0 or ($s.user // "")!="" then "用户名/密码认证" else "无认证" end)"' "${3:-$CONFIG}"
}

node_exists() {
  jq -e --arg tag "$1" 'any(.inbounds[]; .tag==$tag and (.protocol=="vless" or .protocol=="shadowsocks"))' "$CONFIG" >/dev/null && return 0
  [ -r "$STATE" ] && jq -e --arg tag "$1" '(.nodes[$tag].inbound.protocol=="vless" or .nodes[$tag].inbound.protocol=="shadowsocks")' "$STATE" >/dev/null
}

node_menu() {
  local tag action result choice disabled
  tag="$1"
  while node_exists "$tag"; do
    echo
    node_summary "$tag"
    disabled="$(node_inventory | jq -r --arg tag "$tag" '.[] | select(.tag==$tag) | .disabled // false')"
    echo "1. 显示导入链接"
    echo "2. 查看流量统计与连接日志"
    echo "3. 开通节点流量统计"
    echo "4. 开启节点连接日志"
    echo "5. 关闭节点连接日志"
    echo "6. 月流量上限 / 重置日"
    echo "7. 设置最大连接数（0=无限制）"
    echo "8. 修改节点配置"
    echo "9. 改名"
    if [ "$disabled" = true ]; then echo "10. 启用节点"; else echo "11. 停用节点"; fi
    echo "12. 删除节点"
    echo "13. 导出客户端配置/订阅"
    echo "14. 关闭节点流量统计"
    echo "15. 诊断配置、服务和 SNI/证书"
    echo "16. 验收客户端链路"
    echo "0. 返回完整列表，重新选择节点"
    choice="$(ask "选择节点操作")"
    case "$choice" in
      1) action=link ;; 2) action=stats ;; 3) action=enable_stats ;;
      4) action=enable_logs ;; 5) action=disable_logs ;; 6) action=quota ;;
      7) action=max ;; 8) action=edit ;; 9) action=rename ;;
      10) action=enable ;; 11) action=disable ;; 12) action=delete ;;
      13) action=export ;; 14) action=disable_stats ;; 15) action=diagnose ;;
      16) action=verify ;;
      0) return ;;
      *) echo "无效选项。"; continue ;;
    esac
    result="$(mktemp "$XRAY_DIR/.menu-result.XXXXXX")"
    if MENU_RESULT="$result" sh "$SELF" --action "$action" "$tag"; then
      [ ! -s "$result" ] || tag="$(cat "$result")"
    else
      echo "操作未完成，请查看上面的提示。"
    fi
    rm -f "$result"
  done
}

main() {
  case "${1:-}" in
    -h|--help)
      printf '%s\n' 'Xray 节点工具：无参数运行交互菜单。' '只检查 Reality SNI: --check-sni 域名' '交互式优选 SNI: --select-sni' '导出: --export uri|xray|singbox|mihomo|subscription 节点名称'
      exit 0 ;;
    --select-sni)
      [ "$#" -eq 1 ] || die '用法: --select-sni'
      WORK_DIR="$(mktemp -d /tmp/xray-sni.XXXXXX)"
      TX="$WORK_DIR"
      choose_reality_sni
      printf '已选 SNI: %s\n' "$SERVER_NAME"
      exit 0 ;;
    --check-sni)
      [ "$#" -eq 2 ] || die '用法: --check-sni 域名'
      WORK_DIR="$(mktemp -d /tmp/xray-sni.XXXXXX)"
      TX="$WORK_DIR"
      probe_sni "$2"
      exit $? ;;
  esac
  local inventory selection tag
  need_tools
  if [ "${1:-}" = --export ]; then
    [ "$#" -eq 3 ] || die '用法: --export uri|xray|singbox|mihomo|subscription 节点名称'
    valid_name "$3" || die '节点名称无效。'
    EXPORT_FORMAT="$2"; run_action export "$3"
    exit 0
  fi
  if [ "${1:-}" = --action ]; then
    [ "$#" -eq 3 ] || die "操作参数不完整。"
    valid_name "$3" || die "节点名称无效。"
    case "$2" in
      link|export|diagnose|verify|stats|enable_stats|disable_stats|enable_logs|disable_logs|max|quota|edit|rename|enable|disable|delete)
        run_action "$2" "$3" ;;
      *) die "未知操作。" ;;
    esac
    exit 0
  fi
  if [ "${1:-}" = --sample ]; then
    begin background
    sample_stats; sample_logs; check_limits
    exit 0
  fi
  [ "$#" -eq 0 ] || die '未知参数，请使用 --help。'
  while :; do
    echo
    echo "Xray 节点管理器"
    inventory="$(node_inventory)"
    list_nodes "$inventory"
    echo "1. 选择节点"
    echo "2. 检查当前配置"
    echo "0. 退出"
    case "$(ask "选择")" in
      0) exit 0 ;;
      2)
        if "$XRAY_BIN" run -test -format json -config "$CONFIG"; then
          echo "当前配置检查通过。"
        else
          echo "当前配置检查失败，请按上方错误修正后重试。"
        fi ;;
      1)
        selection="$(ask "节点编号或名称（0 返回）")"
        [ "$selection" != 0 ] || continue
        tag="$selection"
        if valid_number "$selection"; then
          tag="$(printf '%s\n' "$inventory" | jq -r --argjson n "$selection" '.[$n-1].tag // empty')"
          [ -n "$tag" ] || { echo "编号不存在。"; continue; }
        fi
        valid_name "$tag" || { echo "名称必须以字母开头，后续仅字母和数字。"; continue; }
        node_exists "$tag" || { echo "节点不存在。"; continue; }
        node_menu "$tag"
        ;;
      *) echo "无效选项。" ;;
    esac
  done
}
main "$@"
