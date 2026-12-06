#!/usr/bin/env bash
# PocketDesk 中继服务：在一台 Linux 服务器（systemd）上一键安装，装好后用 pocketdesk-relay 命令管理。
#
#   安装：curl -fsSL https://www.lifedever.com/PocketDesk/relay/install.sh | sudo bash
#   管理：sudo pocketdesk-relay help（命令、选项见 cmd_help）
#
# 一套中继服务 = 控制服务（登记设备、介绍设备互相认识）+ 中继（打不通直连时转发）。
# 用的是开源的 Headscale（BSD-3）和 Tailscale 的 derper（BSD-3），不改它们的代码，致谢和许可见 README.md。
# 安装过程、命令输出、服务名、程序文件名都不出现它们的名字（用户 2026-12-06 定）。
#
# 这个文件既是安装脚本，也是装到 /usr/local/bin/pocketdesk-relay 的命令；Docker 镜像里的 pocketdesk-relay（docker/relay.sh）
# 设 PD_RELAY_LIB=1 引用它（只定义函数，不执行命令）。改了要改 RELAY_SCRIPT_VERSION（也是镜像的版本号）；
# 官网的 relay/install.sh 由 marketing/site/build.mjs 从这里拷过去，发布后 pocketdesk-relay update 才拿得到
set -euo pipefail

RELAY_SCRIPT_VERSION="2026.12.06.2"
HEADSCALE_VERSION="0.29.8"
DERPER_VERSION="1.104.5"    # 和 PocketDesk 两端用的 Tailscale 同一个版本
GO_VERSION="1.27.4"         # 编 derper 用，编完删掉
SCRIPT_URL="${PD_RELAY_SCRIPT_URL:-https://www.lifedever.com/PocketDesk/relay/install.sh}"   # 环境变量只给自测用（指向本地文件测 update）

PREFIX=/opt/pocketdesk-relay
CONF=/etc/pocketdesk-relay
DATA=/var/lib/pocketdesk-relay
RUN=/run/pocketdesk-relay
SVC_USER=pocketdesk-relay
ENV_FILE=$CONF/relay.env
KEY_FILE=$CONF/authkey          # 2026-12-06 以前的共用入网钥匙：升级时作废
APIKEY_FILE=$CONF/apikey        # 管理钥匙：电脑拿它给每台手机开入网钥匙、看和移除设备
FIREWALL_FILE=$CONF/firewall    # 安装时在 ufw / firewalld 里加的规则（原来就放开的不算），卸载时删掉
QR_MARK=$CONF/.qrencode-installed  # qrencode 是安装时装的
CLI=/usr/local/bin/pocketdesk-relay
CLI_LINK=/usr/bin/pocketdesk-relay  # sudo 的 secure_path 里没有 /usr/local/bin 的系统（CentOS 这类）再放一个链接
UNIT_RELAY=pocketdesk-relay
UNIT_CTRL=pocketdesk-relay-control
BIN_RELAY=$PREFIX/bin/relay-server
BIN_CTRL=$PREFIX/bin/control-server
RELAY_VERSION_FILE=$PREFIX/bin/.relay-version
# 2026-12-06 以前的名字：重新安装时迁移，卸载时一起删
OLD_UNIT_RELAY=pocketdesk-relay-derper
OLD_BIN_CTRL=$PREFIX/bin/headscale
OLD_BIN_RELAY=$PREFIX/bin/derper

# 提示里写的命令：Docker 版换成 docker exec …
CLI_CMD="sudo pocketdesk-relay"
ADDRESS=""
ADDRESS_CONFIRMED=0   # 换地址已经问过（address 命令、重新安装时问的），安装时不再提醒一遍
CONTROL_PORT=50080
RELAY_PORT=50443
STUN_PORT=3478
MIRROR=""
WORK=""

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
step() { printf '\033[1;34m▸\033[0m %s\n' "$*"; }
ok() { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; exit 1; }

need_root() { [ "$(id -u)" = 0 ] || die "要用 root 运行，在命令前加 sudo"; }
need_systemd() { [ -d /run/systemd/system ] && command -v systemctl >/dev/null || die "这台机器没有 systemd，暂不支持"; }
hs() {
    local bin=$BIN_CTRL
    [ -x "$bin" ] || bin=$OLD_BIN_CTRL    # 旧版装的、还没重新安装
    "$bin" --config "$CONF/config.yaml" "$@"
}

load_env() {
    # 上次安装时的设置；命令行没写的沿用
    if [ -f "$ENV_FILE" ]; then
        # shellcheck disable=SC1090
        . "$ENV_FILE"
    fi
}

is_ipv4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
is_ipv6() { [[ $1 == *:* && $1 =~ ^[0-9a-fA-F:.]+$ ]]; }
is_private4() { [[ $1 =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]; }
# URL 里用的主机：IPv6 加方括号
url_host() { if is_ipv6 "$1"; then printf '[%s]' "$1"; else printf '%s' "$1"; fi; }
valid_port() { [[ $1 =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

# ---------------------------------------------------------------- 公网 IP

detect_address() {
    local ip url
    # 云服务器的元数据（阿里云、腾讯云），不出公网
    for url in http://100.100.100.200/latest/meta-data/eipv4 \
               http://100.100.100.200/latest/meta-data/public-ipv4 \
               http://metadata.tencentyun.com/latest/meta-data/public-ipv4; do
        ip=$(curl -fsS --max-time 2 "$url" 2>/dev/null || true)
        if is_ipv4 "$ip"; then echo "$ip"; return; fi
    done
    for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
        ip=$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if is_ipv4 "$ip"; then echo "$ip"; return; fi
    done
}

# ---------------------------------------------------------------- 程序

go_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        *) die "不支持的 CPU 架构：$(uname -m)（支持 x86_64、arm64）" ;;
    esac
}

sha256_of() { sha256sum "$1" | cut -d' ' -f1; }

install_control() {
    local arch=$1 tmp=$2
    if [ -x "$BIN_CTRL" ] && "$BIN_CTRL" version 2>/dev/null | grep -q "v$HEADSCALE_VERSION"; then
        ok "控制服务程序已是 $HEADSCALE_VERSION"
        return
    fi
    step "下载控制服务程序 $HEADSCALE_VERSION…"
    local base="${MIRROR}https://github.com/juanfont/headscale/releases/download/v$HEADSCALE_VERSION"
    local file="headscale_${HEADSCALE_VERSION}_linux_${arch}"
    if curl -fsSL --retry 2 --max-time 600 -o "$tmp/headscale" "$base/$file" &&
       curl -fsSL --retry 2 --max-time 60 -o "$tmp/checksums.txt" "$base/checksums.txt"; then
        local want got
        want=$(awk -v f="$file" '$2 == f { print $1 }' "$tmp/checksums.txt")
        got=$(sha256_of "$tmp/headscale")
        [ -n "$want" ] && [ "$want" = "$got" ] || die "控制服务程序校验不对（要 $want，下到 $got），换个网络或 --mirror 再试"
        install -m 755 "$tmp/headscale" "$BIN_CTRL"
    else
        warn "从 GitHub 下载失败，改为从源码编译"
        build_go_tool "$arch" "$tmp" "github.com/juanfont/headscale/cmd/headscale@v$HEADSCALE_VERSION" headscale "$BIN_CTRL" "控制服务程序"
    fi
    ok "控制服务程序已安装"
}

install_relay() {
    local arch=$1 tmp=$2
    if [ -x "$BIN_RELAY" ] && [ "$(cat "$RELAY_VERSION_FILE" 2>/dev/null)" = "$DERPER_VERSION" ]; then
        ok "中继程序已是 $DERPER_VERSION"
        return
    fi
    step "编译中继程序 $DERPER_VERSION（第一次要几分钟）…"
    build_go_tool "$arch" "$tmp" "tailscale.com/cmd/derper@v$DERPER_VERSION" derper "$BIN_RELAY" "中继程序"
    echo "$DERPER_VERSION" > "$RELAY_VERSION_FILE"
    ok "中继程序已安装"
}

# 临时装一个 Go 编译（goproxy.cn、golang.google.cn 国内外都能访问），编完连缓存一起删
# 参数：架构、临时目录、包、编出来的程序名、装到哪、提示里怎么称呼
build_go_tool() {
    local arch=$1 tmp=$2 pkg=$3 name=$4 dest=$5 label=$6
    local goroot="$tmp/go"
    if [ ! -x "$goroot/bin/go" ]; then
        local tarball="go${GO_VERSION}.linux-${arch}.tar.gz" sum="" host
        for host in https://golang.google.cn https://go.dev; do
            if curl -fsSL --retry 2 --max-time 900 -o "$tmp/$tarball" "$host/dl/$tarball"; then
                sum=$(curl -fsSL --max-time 30 "$host/dl/?mode=json&include=all" 2>/dev/null |
                    tr -d ' \n' | grep -o "\"filename\":\"$tarball\"[^}]*" | grep -o '"sha256":"[0-9a-f]*"' | cut -d'"' -f4 || true)
                break
            fi
        done
        [ -f "$tmp/$tarball" ] || die "下载 Go 失败"
        if [ -n "$sum" ]; then
            [ "$(sha256_of "$tmp/$tarball")" = "$sum" ] || die "Go 安装包校验不对"
        else
            warn "没取到 Go 安装包的校验值，跳过校验"
        fi
        tar -C "$tmp" -xzf "$tmp/$tarball"
        rm -f "$tmp/$tarball"
    fi
    mkdir -p "$tmp/gopath" "$tmp/gocache" "$tmp/bin"
    if ! env -i PATH="$goroot/bin:/usr/bin:/bin" HOME="$tmp" GOROOT="$goroot" GOPATH="$tmp/gopath" GOCACHE="$tmp/gocache" \
        GOBIN="$tmp/bin" GOTOOLCHAIN=local CGO_ENABLED=0 GOFLAGS=-trimpath \
        GOPROXY="https://goproxy.cn,https://proxy.golang.org,direct" GOSUMDB="sum.golang.google.cn" \
        "$goroot/bin/go" install -ldflags="-s -w" "$pkg" > "$tmp/build-$name.log" 2>&1; then
        tail -20 "$tmp/build-$name.log" >&2
        die "编译${label}失败（内存小于 1 GB 的服务器可以先加 swap 再试）"
    fi
    install -m 755 "$tmp/bin/$name" "$dest"
}

# ---------------------------------------------------------------- 证书

# 控制服务（https）和中继共用一张自签证书，名字里有公网 IP 和 127.0.0.1（中继在本机找控制服务核对设备）。
# 设备按服务器信息里的指纹核对，不看系统信任；10 年有效（中继按指纹核对时会看有效期，derper 自己生成的只有 1 年）
cert_base() { printf '%s/%s' "$DATA/relay/certs" "$(printf '%s' "$ADDRESS" | tr -cd 'a-zA-Z0-9.-')"; }
cert_path() { printf '%s.crt' "$(cert_base)"; }

ensure_cert() {
    local crt key
    crt="$(cert_base).crt"; key="$(cert_base).key"
    # 已经是这张（名字里带 127.0.0.1）就留着：换了证书，服务器信息里的指纹就变了
    if [ -s "$crt" ] && [ -s "$key" ] && openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null | grep -q "127.0.0.1"; then
        return
    fi
    command -v openssl >/dev/null || die "缺 openssl"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj "/CN=$ADDRESS" \
        -addext "subjectAltName=IP:$ADDRESS,IP:127.0.0.1,IP:::1" -addext "extendedKeyUsage=serverAuth" \
        -keyout "$key" -out "$crt" >/dev/null 2>&1 || die "生成证书失败（openssl 要 1.1.1 以上）"
    chown "$SVC_USER:$SVC_USER" "$crt" "$key"
    chmod 644 "$crt"
    chmod 600 "$key"
}

# 证书指纹：整张证书（DER）的 SHA-256，十六进制
cert_fingerprint() { openssl x509 -in "$(cert_path)" -outform der | sha256sum | cut -d' ' -f1; }

# ---------------------------------------------------------------- 配置

write_env() {
    cat > "$ENV_FILE" <<EOF
# PocketDesk 中继服务的设置（安装时写的；要改用 pocketdesk-relay install --address … 这类选项重新安装）
INSTALLED_VERSION="$RELAY_SCRIPT_VERSION"
ADDRESS="$ADDRESS"
CONTROL_PORT="$CONTROL_PORT"
RELAY_PORT="$RELAY_PORT"
STUN_PORT="$STUN_PORT"
EOF
}

write_config() {
    local server="https://$(url_host "$ADDRESS"):$CONTROL_PORT"
    cat > "$CONF/config.yaml" <<EOF
# PocketDesk 中继服务：控制服务的配置，安装时生成，重新安装会覆盖
server_url: $server
listen_addr: "[::]:$CONTROL_PORT"
tls_cert_path: $(cert_base).crt
tls_key_path: $(cert_base).key
metrics_listen_addr: 127.0.0.1:$((CONTROL_PORT + 2))
grpc_listen_addr: 127.0.0.1:$((CONTROL_PORT + 1))
grpc_allow_insecure: false
noise:
  private_key_path: $DATA/control/noise_private.key
prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
  allocation: random
derp:
  server:
    enabled: false
  urls: []
  paths:
    - $CONF/derp.yaml
  auto_update_enabled: false
  update_frequency: 24h
disable_check_updates: true
node:
  expiry: 0
  ephemeral:
    inactivity_timeout: 30m
database:
  type: sqlite
  sqlite:
    path: $DATA/control/db.sqlite
    write_ahead_log: true
log:
  level: info
  format: text
policy:
  mode: file
  path: $CONF/policy.hujson
dns:
  magic_dns: false
  override_local_dns: false
  nameservers:
    global: []
unix_socket: $RUN/control.sock
unix_socket_permission: "0770"
logtail:
  enabled: false
taildrop:
  enabled: false
EOF
    # 每台设备只能连自己账号下设备上 PocketDesk 的两个端口（7690 配对、7691 远程控制），别的一概不通
    cat > "$CONF/policy.hujson" <<'EOF'
// PocketDesk 中继服务：设备之间只放行 PocketDesk 的两个端口
{
  "grants": [
    {"src": ["autogroup:member"], "dst": ["autogroup:self"], "ip": ["tcp:7690-7691"]},
  ],
}
EOF
}

# 中继的位置；certname 是中继自签证书的指纹，设备按它核对（只用 IP、没有域名证书）
write_derp_map() {
    local certname=$1 family=ipv4
    is_ipv6 "$ADDRESS" && family=ipv6
    cat > "$CONF/derp.yaml" <<EOF
# PocketDesk 中继服务：只有这台服务器上的中继，安装时生成
regions:
  900:
    regionid: 900
    regioncode: pd
    regionname: PocketDesk
    nodes:
      - name: 900a
        regionid: 900
        hostname: "$ADDRESS"
        $family: "$ADDRESS"
        stunport: $STUN_PORT
        derpport: $RELAY_PORT
        certname: "$certname"
EOF
}

write_units() {
    local hardening="NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictSUIDSGID=true
ReadWritePaths=$DATA"
    cat > /etc/systemd/system/$UNIT_RELAY.service <<EOF
[Unit]
Description=PocketDesk relay
After=network.target

[Service]
User=$SVC_USER
Group=$SVC_USER
ExecStart=$BIN_RELAY -a=:$RELAY_PORT -http-port=-1 -stun-port=$STUN_PORT -hostname=$ADDRESS -certmode=manual -certdir=$DATA/relay/certs -c=$DATA/relay/derper.key -verify-client-url=https://127.0.0.1:$CONTROL_PORT/verify -verify-client-url-fail-open=false
# 中继找控制服务核对设备走 https，信任的就是两边共用的那张自签证书
Environment=SSL_CERT_FILE=$(cert_base).crt
Restart=always
RestartSec=5
$hardening

[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/$UNIT_CTRL.service <<EOF
[Unit]
Description=PocketDesk relay control server
After=network.target $UNIT_RELAY.service

[Service]
User=$SVC_USER
Group=$SVC_USER
ExecStart=$BIN_CTRL serve --config $CONF/config.yaml
Restart=always
RestartSec=5
RuntimeDirectory=pocketdesk-relay
RuntimeDirectoryMode=0750
$hardening

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
}

wait_health() {
    local i
    for i in $(seq 1 60); do
        curl -fsS --max-time 2 --cacert "$(cert_path)" "https://127.0.0.1:$CONTROL_PORT/health" >/dev/null 2>&1 && return 0
        sleep 0.5
    done
    return 1
}

noise_key() {
    curl -fsS --max-time 5 --cacert "$(cert_path)" "https://127.0.0.1:$CONTROL_PORT/key?v=130" | grep -o '"publicKey":"mkey:[0-9a-f]*"' | cut -d: -f3 | tr -d '"'
}

# 设备都登记在 pocketdesk 这个账号下（电脑经管理接口给每台手机开入网钥匙时用）
ensure_user() {
    hs users create pocketdesk >/dev/null 2>&1 || true
    hs users list -o json-line | tr -d ' ' | grep -q '"name":"pocketdesk"' || die "控制服务建账号失败"
}

# 管理钥匙：第一次生成（十年），之后复用。只写进服务器信息给电脑，电脑拿它给每台手机开一把入网钥匙
ensure_apikey() {
    [ -s "$APIKEY_FILE" ] && return
    local key
    key=$(hs apikeys create --expiration 87600h 2>/dev/null | tail -1 | tr -d '[:space:]')
    [ ${#key} -gt 20 ] || die "控制服务生成管理钥匙失败"
    (umask 077; printf '%s\n' "$key" > "$APIKEY_FILE")
}

# 2026-12-06 以前装的：所有设备共用一把入网钥匙（写在旧的服务器信息里）。升级后作废，已经登记的设备照常可用
retire_shared_key() {
    [ -s "$KEY_FILE" ] || return 0
    # 列表里钥匙只显示前缀（hskey-auth-<12 位>-***），按前缀找到编号再作废
    local key prefix id
    key=$(cat "$KEY_FILE")
    prefix=${key#hskey-auth-}; prefix=${prefix:0:12}
    id=$(hs preauthkeys list -o json-line 2>/dev/null | tr -d ' ' | grep -o "\"id\":[0-9]*,\"key\":\"hskey-auth-$prefix-" | grep -o '[0-9]*' | head -1)
    if [ -n "$id" ] && hs preauthkeys expire --id "$id" --force >/dev/null 2>&1; then
        rm -f "$KEY_FILE"
        ok "原来共用的入网钥匙已作废（已经加入的设备不受影响）"
    else
        warn "原来共用的入网钥匙没能作废（拿到旧服务器信息的人仍可加入设备），重新运行安装会再试"
    fi
}

port_in_use() {
    local proto=$1 port=$2 out
    if [ "$proto" = tcp ]; then out=$(ss -Hltnp "sport = :$port" 2>/dev/null || true)
    else out=$(ss -Hlunp "sport = :$port" 2>/dev/null || true); fi
    [ -n "$out" ] && ! grep -qE 'relay-server|control-server|derper|headscale' <<<"$out"
}

# 2026-12-06 以前装的：服务叫 pocketdesk-relay-derper，程序叫 headscale、derper。改名接着用，不重新下载、编译
migrate_old_names() {
    if [ -f "/etc/systemd/system/$OLD_UNIT_RELAY.service" ]; then
        systemctl disable --now "$OLD_UNIT_RELAY" 2>/dev/null || true
        rm -f "/etc/systemd/system/$OLD_UNIT_RELAY.service"
        systemctl daemon-reload
    fi
    if [ -x "$OLD_BIN_CTRL" ]; then mv -f "$OLD_BIN_CTRL" "$BIN_CTRL"; fi
    if [ -x "$OLD_BIN_RELAY" ]; then mv -f "$OLD_BIN_RELAY" "$BIN_RELAY"; fi
    if [ -f "$PREFIX/bin/.derper-version" ]; then mv -f "$PREFIX/bin/.derper-version" "$RELAY_VERSION_FILE"; fi
}

open_firewall() {
    close_firewall    # 上次安装加的先删掉（端口可能改了）
    local r added=() rules=("$CONTROL_PORT/tcp" "$RELAY_PORT/tcp" "$STUN_PORT/udp")
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        for r in "${rules[@]}"; do
            if ufw show added 2>/dev/null | grep -qx "ufw allow $r"; then continue; fi
            ufw allow "$r" >/dev/null && added+=("$r")
        done
        if [ ${#added[@]} -gt 0 ]; then echo "ufw ${added[*]}" > "$FIREWALL_FILE"; fi
        ok "已在 ufw 里放开端口"
    elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
        for r in "${rules[@]}"; do
            if firewall-cmd -q --permanent --query-port="$r" 2>/dev/null; then continue; fi
            firewall-cmd -q --permanent --add-port="$r" && added+=("$r")
        done
        firewall-cmd -q --reload
        if [ ${#added[@]} -gt 0 ]; then echo "firewalld ${added[*]}" > "$FIREWALL_FILE"; fi
        ok "已在 firewalld 里放开端口"
    fi
}

# 删掉安装时加的防火墙规则（只删记下的，原来就有的不动）
close_firewall() {
    [ -s "$FIREWALL_FILE" ] || return 0
    local kind rules r
    read -r kind rules < "$FIREWALL_FILE" || true
    case "$kind" in
        ufw)
            for r in $rules; do ufw delete allow "$r" >/dev/null 2>&1 || true; done ;;
        firewalld)
            for r in $rules; do firewall-cmd -q --permanent --remove-port="$r" 2>/dev/null || true; done
            firewall-cmd -q --reload 2>/dev/null || true ;;
    esac
    rm -f "$FIREWALL_FILE"
}

ensure_qrencode() {
    command -v qrencode >/dev/null && return
    if command -v apt-get >/dev/null; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qrencode >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null; then dnf install -y -q qrencode >/dev/null 2>&1 || true
    elif command -v yum >/dev/null; then yum install -y -q qrencode >/dev/null 2>&1 || true
    fi
    if command -v qrencode >/dev/null; then touch "$QR_MARK"; fi
}

# 把这个脚本装成 pocketdesk-relay 命令。curl | bash 时脚本不在文件里，从官网再取一份
install_cli() {
    local src="${BASH_SOURCE[0]:-}"
    mkdir -p "$(dirname "$CLI")"
    if [ -n "$src" ] && [ -f "$src" ]; then
        if [ "$(readlink -f -- "$src")" != "$(readlink -f -- "$CLI")" ]; then cp -- "$src" "$CLI.new"; fi
    elif ! { curl -fsSL --retry 2 --max-time 60 -o "$CLI.new" "$SCRIPT_URL?t=$(date +%s)" && bash -n "$CLI.new"; }; then
        rm -f "$CLI.new"
        warn "pocketdesk-relay 命令没有装上（下载失败），管理时用：curl -fsSL $SCRIPT_URL | sudo bash -s <命令>"
        return 0
    fi
    # 换成新文件（不覆盖原文件）：正在运行的旧命令照常读完
    if [ -f "$CLI.new" ]; then chmod 755 "$CLI.new" && mv -f "$CLI.new" "$CLI"; fi
    local secure
    secure=$(grep -rhsE '^[[:space:]]*Defaults[[:space:]].*secure_path' /etc/sudoers /etc/sudoers.d 2>/dev/null | tail -1 || true)
    if [ -n "$secure" ] && [[ $secure != */usr/local/bin* ]] && [ ! -e "$CLI_LINK" ]; then ln -s "$CLI" "$CLI_LINK"; fi
}

# 装好了才能用的命令先查一下；旧版本（服务名改之前）装的提示先更新
installed_or_die() {
    [ -f "$ENV_FILE" ] && [ -f "/etc/systemd/system/$UNIT_CTRL.service" ] || die "还没安装。安装：curl -fsSL $SCRIPT_URL | sudo bash"
    if [ ! -f "/etc/systemd/system/$UNIT_RELAY.service" ] && [ -f "/etc/systemd/system/$OLD_UNIT_RELAY.service" ]; then
        die "这台服务器装的是旧版本，先更新：curl -fsSL $SCRIPT_URL | sudo bash"
    fi
    load_env
}

# 问一句，回答 y 返回真；没有终端时返回假（照原样不改）
ask() {
    local ans=""
    ( exec </dev/tty ) 2>/dev/null || return 1
    printf '%s [y/N] ' "$1" >/dev/tty
    read -r ans </dev/tty || true
    [[ $ans =~ ^[Yy] ]]
}

# 危险操作要确认：没有终端时（脚本里调用）要加 -y
confirm() {
    ( exec </dev/tty ) 2>/dev/null || die "没有终端可以确认，确定要执行的话加 -y"
    ask "$1"
}

# 这台机器网卡上的地址，一行一个「v4|v6 地址」：去掉回环、容器、虚拟网桥、VPN，IPv6 只要公网的（2、3 开头），不要临时地址（会轮换）
local_addrs() {
    ip -o addr show scope global 2>/dev/null | awk '
        $2 ~ /^(lo|docker|br-|veth|virbr|tailscale|cni|flannel|cali|kube|zt|wg|tun|utun)/ { next }
        / temporary/ || / deprecated/ { next }
        $3 == "inet"  { split($4, a, "/"); print "v4", a[1] }
        $3 == "inet6" { split($4, a, "/"); if (a[1] ~ /^[23]/) print "v6", a[1] }'
}
has_local_addr() { local_addrs | awk '{ print $2 }' | grep -qixF -- "$1"; }

# 重新安装时看地址还对不对：上次是公网 IPv4 就重新检测，变了问换不换（默认不换，换了服务器信息会变）；
# 上次是 IPv6、局域网地址（自己选的）就只看这台机器上还有没有
check_address() {
    if is_ipv4 "$ADDRESS" && ! is_private4 "$ADDRESS"; then
        step "检测公网 IP…"
        local now
        now=$(detect_address || true)
        if [ -n "$now" ] && [ "$now" != "$ADDRESS" ]; then
            warn "检测到的公网 IP 是 $now，上次安装时是 $ADDRESS"
            if ask "改用 $now？改了之后服务器信息会变，已添加这个中继的电脑、手机要删掉后重新添加"; then
                ADDRESS=$now
                ADDRESS_CONFIRMED=1
            else
                echo "继续使用 $ADDRESS"
            fi
        fi
    elif ! has_local_addr "$ADDRESS"; then
        warn "这台机器上已经没有 $ADDRESS 这个地址，查看可用的地址：$CLI_CMD address"
    fi
}

state_text() {
    case "$(systemctl is-active "$1" 2>/dev/null || true)" in
        active) echo "运行中" ;;
        activating) echo "正在启动" ;;
        failed) echo "出错，查看日志：$CLI_CMD logs" ;;
        *) echo "未运行" ;;
    esac
}

# ---------------------------------------------------------------- 命令

cmd_install() {
    need_root
    need_systemd
    command -v curl >/dev/null || die "缺少 curl"
    load_env
    local old_address="$ADDRESS" old_control_port="$CONTROL_PORT" address_given=0 fresh=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --address) ADDRESS=${2:-}; address_given=1; shift 2 ;;
            --control-port) CONTROL_PORT=${2:-}; shift 2 ;;
            --relay-port) RELAY_PORT=${2:-}; shift 2 ;;
            --stun-port) STUN_PORT=${2:-}; shift 2 ;;
            --mirror) MIRROR=${2:-}; shift 2 ;;
            *) die "不认识的选项：$1（查看用法：pocketdesk-relay help）" ;;
        esac
    done
    for p in "$CONTROL_PORT" "$RELAY_PORT" "$STUN_PORT"; do valid_port "$p" || die "端口不对：$p"; done
    [ "$CONTROL_PORT" != "$RELAY_PORT" ] || die "控制服务和中继不能用同一个端口"

    if [ -z "$ADDRESS" ]; then
        fresh=1
        step "检测公网 IP…"
        ADDRESS=$(detect_address)
        [ -n "$ADDRESS" ] || die "检测不到公网 IP，用 --address <IP> 指定"
        ok "公网 IP：$ADDRESS（不对的话用 --address 重新运行）"
    elif [ $address_given = 0 ] && [ -z "${PD_UPDATING:-}" ]; then
        check_address
    fi
    is_ipv4 "$ADDRESS" || is_ipv6 "$ADDRESS" || die "--address 要写成 IP（例如 203.0.113.10），暂不支持域名"
    local info_changed=0
    if [ -n "$old_address" ] && { [ "$old_address" != "$ADDRESS" ] || [ "$old_control_port" != "$CONTROL_PORT" ]; }; then
        info_changed=1
        if [ $ADDRESS_CONFIRMED = 0 ]; then
            warn "地址或控制服务端口改了，服务器信息随之改变：已经添加过这个中继的电脑、手机要删掉后重新添加"
        fi
    fi

    systemctl stop $UNIT_CTRL $UNIT_RELAY 2>/dev/null || true
    mkdir -p "$PREFIX/bin"
    migrate_old_names
    port_in_use tcp "$CONTROL_PORT" && die "TCP 端口 $CONTROL_PORT 已被别的程序占用，换一个：--control-port"
    port_in_use tcp "$RELAY_PORT" && die "TCP 端口 $RELAY_PORT 已被别的程序占用，换一个：--relay-port"
    port_in_use udp "$STUN_PORT" && die "UDP 端口 $STUN_PORT 已被别的程序占用，换一个：--stun-port"

    local arch
    arch=$(go_arch)
    # 编译要几百 MB，不放 /tmp（有的系统 /tmp 在内存里）
    WORK=$(mktemp -d /var/tmp/pocketdesk-relay.XXXXXX)
    trap 'rm -rf "$WORK"' EXIT
    install_control "$arch" "$WORK"
    install_relay "$arch" "$WORK"

    step "写配置…"
    id -u "$SVC_USER" >/dev/null 2>&1 || useradd --system --no-create-home --home-dir "$DATA" --shell /usr/sbin/nologin "$SVC_USER"
    install -d -m 750 -o root -g "$SVC_USER" "$CONF"
    install -d -m 750 -o "$SVC_USER" -g "$SVC_USER" "$DATA" "$DATA/control" "$DATA/relay" "$DATA/relay/certs"
    write_env
    ensure_cert
    write_config
    write_derp_map "sha256-raw:$(cert_fingerprint)"
    write_units
    chgrp "$SVC_USER" "$CONF"/*.yaml "$CONF"/*.hujson "$ENV_FILE"
    chmod 640 "$CONF"/*.yaml "$CONF"/*.hujson "$ENV_FILE"

    step "启动控制服务…"
    systemctl enable -q $UNIT_CTRL
    systemctl restart $UNIT_CTRL
    wait_health || die "控制服务没有启动，查看日志：journalctl -u $UNIT_CTRL"
    ensure_user
    ensure_apikey
    retire_shared_key

    step "启动中继…"
    systemctl enable -q $UNIT_RELAY
    systemctl restart $UNIT_RELAY
    sleep 1
    systemctl is-active -q $UNIT_RELAY || die "中继没有启动，查看日志：journalctl -u $UNIT_RELAY"
    open_firewall
    ensure_qrencode
    install_cli
    ok "中继服务已启动（$RELAY_SCRIPT_VERSION）"

    # 更新（pocketdesk-relay update）且服务器信息没变：不再打印一遍
    if [ -n "${PD_UPDATING:-}" ] && [ $info_changed = 0 ]; then
        echo "服务器信息不变，已添加这个中继的电脑、手机不用重新添加"
        return
    fi
    echo
    cmd_info
    echo
    bold "还要做一件事：在云服务器的安全组（防火墙）里放开这三个端口，入方向："
    echo "  TCP $CONTROL_PORT   TCP $RELAY_PORT   UDP $STUN_PORT"
    echo
    echo "以后用 pocketdesk-relay 命令管理，例如 sudo pocketdesk-relay status；全部命令：pocketdesk-relay help"
    # 家里的网络多半在路由器后面，检测到的公网 IPv4 要做端口映射；有公网 IPv6 时往往更省事
    if [ $fresh = 1 ] && local_addrs | grep -q '^v6 '; then
        echo "这台机器还有公网 IPv6 地址，查看、切换：sudo pocketdesk-relay address"
    fi
}

cmd_info() {
    need_root
    installed_or_die
    [ -s "$APIKEY_FILE" ] || die "还没安装。安装：curl -fsSL $SCRIPT_URL | sudo bash"
    local pin tls admin host text qr
    pin=$(noise_key || true)
    [ ${#pin} = 64 ] || die "读不到控制服务的公钥，查看运行状态：$CLI_CMD status"
    tls=$(cert_fingerprint)
    admin=$(cat "$APIKEY_FILE")
    host="$(url_host "$ADDRESS"):$CONTROL_PORT"
    host=${host//\[/%5B}; host=${host//\]/%5D}
    # 完整版（电脑粘贴）：pin 控制服务的 Noise 公钥、tls 证书指纹、admin 管理钥匙（只给电脑，手机拿到的是电脑给它开的入网钥匙）
    text="pocketdesk://relay?server=https://$host&pin=$pin&tls=$tls&admin=$admin"
    # 二维码（手机扫）用短的：不带 pin（手机经按指纹核对的 https 向服务器取）、server 不写协议、十六进制大写
    # （二维码里大写十六进制按字母数字模式编码），比完整版小两圈，好扫。两端解析见 RelayServerInfo.swift
    qr="pocketdesk://relay?server=$host&tls=${tls^^}&admin=$admin"
    bold "服务器信息（在 PocketDesk 电脑端「中继 › 添加中继」里粘贴）："
    echo
    echo "$text"
    echo
    if command -v qrencode >/dev/null; then
        bold "或用手机扫码添加（PocketDesk 手机端「设置 › 中继 › 添加中继」）："
        # 白底黑块：深色终端里也扫得出
        qrencode -t ANSIUTF8 -m 2 "$qr"
    else
        echo "（安装 qrencode 后这里会显示二维码：apt install qrencode）"
    fi
    warn "服务器信息和二维码里有管理钥匙，拿到的人能管理这个中继（加入、移除设备），只发给自己"
}

cmd_status() {
    need_root
    installed_or_die
    local devices="" total online json
    if systemctl is-active -q $UNIT_CTRL; then
        json=$(hs nodes list -o json-line 2>/dev/null || true)
        total=$(grep -o '"machine_key"' <<<"$json" | wc -l || true)
        online=$(grep -o '"online":true' <<<"$json" | wc -l || true)
        devices="$((total)) 台，$((online)) 台在线"
    fi
    bold "PocketDesk 中继服务 ${INSTALLED_VERSION:-$RELAY_SCRIPT_VERSION}"
    echo "  控制服务  $(state_text $UNIT_CTRL)"
    echo "  中继      $(state_text $UNIT_RELAY)"
    echo "  地址      $ADDRESS"
    if { is_ipv6 "$ADDRESS" || is_private4 "$ADDRESS"; } && ! has_local_addr "$ADDRESS"; then
        echo "            这台机器上已经没有这个地址，查看可用的地址：$CLI_CMD address"
    fi
    echo "  端口      TCP $CONTROL_PORT、TCP $RELAY_PORT、UDP $STUN_PORT"
    if [ -n "$devices" ]; then echo "  设备      $devices"; fi
    echo
    echo "服务器信息和二维码：$CLI_CMD info"
}

# 换地址。不带参数：列出当前地址和这台机器可用的地址；带 IP：确认后换过去（重新生成证书、重启，不重新下载编译）。
# 换回原来用过的地址时沿用当时的证书，服务器信息和原来一样
cmd_address() {
    need_root
    installed_or_die
    local target="" yes=0 a
    for a in "$@"; do
        case "$a" in
            -y|--yes) yes=1 ;;
            -*) die "不认识的选项：$a（查看用法：pocketdesk-relay help）" ;;
            *) target=$a ;;
        esac
    done
    if [ -z "$target" ]; then
        show_addresses
        return
    fi
    is_ipv4 "$target" || is_ipv6 "$target" || die "地址要写成 IP（例如 203.0.113.10），暂不支持域名"
    if [ "$target" = "$ADDRESS" ]; then
        ok "已经在使用 $target"
        return
    fi
    if [ $yes = 0 ]; then
        confirm "换成 $target？服务器信息会变，已添加这个中继的电脑、手机要删掉后重新添加" || { echo "已取消"; exit 1; }
    fi
    ADDRESS_CONFIRMED=1
    apply_address "$target"
}

# 换到这个地址：重新安装（重新生成证书、重启；Docker 版改成写设置后让容器里的程序重新加载）
apply_address() { cmd_install --address "$1"; }

# 当前地址和这台机器可用的地址
show_addresses() {
        bold "当前地址：$ADDRESS"
        echo
        echo "这台服务器可用的地址："
        local pub kind addr shown=" "
        pub=$(detect_address || true)
        row() {   # 类型（按 9 列对齐，中文占 2 列） 地址 说明
            local mark=""
            [ "$2" = "$ADDRESS" ] && mark="（当前）"
            printf '  %s  %-39s %s%s\n' "$1" "$2" "$3" "$mark"
            shown="$shown$2 "
        }
        [ -n "$pub" ] && row "公网 IPv4" "$pub" "外网看到的出口地址。云服务器用它；在家里、公司要在路由器上把三个端口映射到这台机器"
        while read -r kind addr; do
            case " $shown " in *" $addr "*) continue ;; esac
            if [ "$kind" = v6 ]; then
                row "公网 IPv6" "$addr" "这台机器自己的地址，手机流量多数能连。路由器或安全组的防火墙要放行三个端口"
            elif is_private4 "$addr"; then
                row "局域网   " "$addr" "只有同一个局域网里的设备能连，测试用"
            else
                row "公网 IPv4" "$addr" "网卡上的公网地址"
            fi
        done < <(local_addrs)
        case " $shown " in *" $ADDRESS "*) ;; *) echo "  （当前地址 $ADDRESS 不在上面）" ;; esac
        echo
        echo "换地址：$CLI_CMD address <IP>"
        echo "换了之后服务器信息会变，已添加这个中继的电脑、手机要删掉后重新添加"
}

cmd_devices() {
    need_root
    installed_or_die
    systemctl is-active -q $UNIT_CTRL || die "控制服务未运行，查看日志：$CLI_CMD logs"
    local json
    json=$(hs nodes list -o json 2>/dev/null) || die "读不到设备列表，查看日志：$CLI_CMD logs"
    # 只列用得上的几列；没有 python3 的系统显示控制服务自带的表
    if ! command -v python3 >/dev/null; then hs nodes list; return; fi
    python3 -c '
import json, sys, time, unicodedata
nodes = json.loads(sys.argv[1] or "[]") or []
if not nodes:
    print("还没有设备加入"); sys.exit()
def width(s): return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in s)
def pad(s, w): return s + " " * (w - width(s))
rows = [("编号", "名称", "地址", "状态", "最后在线")]
for n in nodes:
    ip = next((a for a in n.get("ip_addresses", []) if "." in a), "")
    seen = (n.get("last_seen") or {}).get("seconds")
    rows.append((str(n.get("id", "")), n.get("given_name") or n.get("name", ""), ip,
                 "在线" if n.get("online") else "离线",
                 time.strftime("%Y-%m-%d %H:%M", time.localtime(int(seen))) if seen else "-"))
ws = [max(width(r[i]) for r in rows) for i in range(5)]
for r in rows: print("  ".join(pad(c, ws[i]) for i, c in enumerate(r)).rstrip())
' "$json"
}

# 两个程序自己打印的日志里有上游项目的名字和网址，显示前换成中性的说法（用户 2026-12-06 定：不出现那两个名字）
log_filter() {
    sed -u -E -e 's# *\([^)]*tailscale\.com[^)]*\)##g' -e 's#(https?://)?[^ ]*tailscale\.com[^ ]*##g' \
        -e 's/DERPMap/relay map/g; s/DERP/relay/g; s/derper/relay-server/g' \
        -e 's/[Hh]eadscale/control-server/g; s/[Tt]ailscale/relay/g'
}

cmd_logs() {
    need_root
    if [ "${1:-}" = "-f" ]; then
        journalctl -u $UNIT_CTRL -u $UNIT_RELAY -n 50 -f | log_filter
    else
        journalctl -u $UNIT_CTRL -u $UNIT_RELAY -n 200 --no-pager | log_filter
    fi
}

cmd_restart() {
    need_root
    installed_or_die
    step "重启中继服务…"
    systemctl restart $UNIT_CTRL
    wait_health || die "控制服务没有启动，查看日志：$CLI_CMD logs"
    systemctl restart $UNIT_RELAY
    sleep 1
    systemctl is-active -q $UNIT_RELAY || die "中继没有启动，查看日志：$CLI_CMD logs"
    ok "已重启，已连接的设备会自动重连"
}

# 从官网取最新的脚本，和装着的不一样才重新安装（设置、钥匙、设备、服务器信息都保留）
cmd_update() {
    need_root
    installed_or_die
    local force=0 a args=()
    for a in "$@"; do
        if [ "$a" = "--force" ]; then force=1; else args+=("$a"); fi
    done
    WORK=$(mktemp -d /var/tmp/pocketdesk-relay.XXXXXX)
    trap 'rm -rf "$WORK"' EXIT
    step "检查更新…"
    curl -fsSL --retry 2 --max-time 60 -o "$WORK/install.sh" "$SCRIPT_URL?t=$(date +%s)" || die "无法获取新版本：$SCRIPT_URL"
    bash -n "$WORK/install.sh" && grep -q '^RELAY_SCRIPT_VERSION=' "$WORK/install.sh" || die "下载的文件不完整，稍后再试"
    local new
    new=$(sed -n 's/^RELAY_SCRIPT_VERSION="\([^"]*\)".*/\1/p' "$WORK/install.sh" | head -1)
    if [ $force = 0 ] && [ ${#args[@]} = 0 ] && [ -f "$CLI" ] && cmp -s "$WORK/install.sh" "$CLI"; then
        ok "已是最新版本（$new）"
        return
    fi
    # 版本号是日期（2026.12.06），按字符串比；官网上的比装着的旧（缓存没刷新这类）不降级
    if [ $force = 0 ] && [ -n "${INSTALLED_VERSION:-}" ] && [[ $new < $INSTALLED_VERSION ]]; then
        ok "已是最新版本（装着的 $INSTALLED_VERSION，官网上的 $new）"
        return
    fi
    step "更新到 $new，中继服务会重启几秒，已连接的设备会自动重连"
    PD_UPDATING=1 bash "$WORK/install.sh" install ${args[@]+"${args[@]}"}
}

cmd_uninstall() {
    need_root
    local purge=0 yes=0 a
    for a in "$@"; do
        case "$a" in
            --purge) purge=1 ;;
            -y|--yes) yes=1 ;;
            *) die "不认识的选项：$a（查看用法：pocketdesk-relay help）" ;;
        esac
    done
    if [ $purge = 1 ] && [ $yes = 0 ]; then
        confirm "将删除中继服务的程序、配置和全部数据，原来的服务器信息作废，已添加这个中继的电脑、手机都要重新添加。继续？" ||
            { echo "已取消"; exit 1; }
    fi
    if [ ! -f "$ENV_FILE" ] && [ ! -d "$PREFIX" ] && [ ! -f "/etc/systemd/system/$UNIT_CTRL.service" ]; then
        ok "这台服务器没有安装中继服务"
        return
    fi
    load_env
    local qr_hint=0
    [ -f "$QR_MARK" ] && qr_hint=1
    systemctl disable --now $UNIT_CTRL $UNIT_RELAY $OLD_UNIT_RELAY 2>/dev/null || true
    rm -f "/etc/systemd/system/$UNIT_CTRL.service" "/etc/systemd/system/$UNIT_RELAY.service" "/etc/systemd/system/$OLD_UNIT_RELAY.service"
    systemctl daemon-reload
    systemctl reset-failed $UNIT_CTRL $UNIT_RELAY $OLD_UNIT_RELAY 2>/dev/null || true
    close_firewall
    rm -rf "$PREFIX" /var/tmp/pocketdesk-relay.*
    if [ -L "$CLI_LINK" ] && [ "$(readlink "$CLI_LINK")" = "$CLI" ]; then rm -f "$CLI_LINK"; fi
    rm -f "$CLI"
    if [ $purge = 1 ]; then
        rm -rf "$CONF" "$DATA" "$RUN"
        userdel "$SVC_USER" 2>/dev/null || true
        groupdel "$SVC_USER" 2>/dev/null || true
        ok "已彻底删除：程序、服务、配置、数据、系统用户 $SVC_USER、pocketdesk-relay 命令、安装时放开的防火墙端口"
    else
        ok "已卸载：程序、服务、pocketdesk-relay 命令、安装时放开的防火墙端口"
        echo "配置和数据保留在 $CONF、$DATA，重新安装后服务器信息不变"
        echo "彻底删除：curl -fsSL $SCRIPT_URL | sudo bash -s uninstall --purge"
    fi
    if [ -n "${CONTROL_PORT:-}" ]; then
        echo "云服务器安全组里放开的端口（TCP $CONTROL_PORT、TCP $RELAY_PORT、UDP $STUN_PORT）要在云服务商控制台里删除"
    fi
    if [ $qr_hint = 1 ]; then echo "qrencode 是安装时装的，不再需要可以用系统的包管理器卸载"; fi
}

cmd_version() {
    echo "PocketDesk 中继服务 $RELAY_SCRIPT_VERSION（控制服务程序 $HEADSCALE_VERSION，中继程序 $DERPER_VERSION）"
}

cmd_help() {
    cat <<EOF
PocketDesk 中继服务 $RELAY_SCRIPT_VERSION

用法：sudo pocketdesk-relay <命令>

  status               运行状态、地址、端口、设备数
  info                 服务器信息和二维码（添加中继时用）
  devices              加入的设备
  address [IP]         查看可用的地址；带 IP 换成这个地址（服务器信息会变）
  logs [-f]            最近的日志（-f 持续显示新日志）
  restart              重启中继服务
  update               更新到最新版本，服务器信息、设备不变
  install [选项]       重新安装，可修改端口等选项
  uninstall            卸载，保留配置和数据（重新安装后服务器信息不变）
  uninstall --purge    彻底删除，不留任何文件（服务器信息作废）
  version              版本
  help                 显示这段说明

安装选项：
  --address <IP>         电脑、手机访问这台服务器用的公网 IP，默认自动检测
  --control-port <端口>  控制服务 TCP 端口，默认 50080
  --relay-port <端口>    中继 TCP 端口，默认 50443
  --stun-port <端口>     打洞探测 UDP 端口，默认 3478
  --mirror <前缀>        下载 GitHub 文件时加在网址前的加速前缀（服务器访问 GitHub 慢时用）
  修改地址或控制服务端口后服务器信息会变，已添加的电脑、手机要重新添加

第一次安装：curl -fsSL $SCRIPT_URL | sudo bash
EOF
}

# Docker 镜像里的 pocketdesk-relay 引用这个文件时（PD_RELAY_LIB=1）只要上面的函数
[ "${PD_RELAY_LIB:-0}" = 1 ] && return 0

# 装成命令（pocketdesk-relay）时不带参数显示帮助；curl | bash、bash install.sh 不带参数是安装
if [ $# -eq 0 ]; then
    if [ "$(basename -- "$0")" = "pocketdesk-relay" ]; then set -- help; else set -- install; fi
fi
cmd=$1
shift
case "$cmd" in
    install) cmd_install "$@" ;;
    update|upgrade) cmd_update "$@" ;;
    status) cmd_status ;;
    info) cmd_info ;;
    devices) cmd_devices ;;
    address) cmd_address "$@" ;;
    logs) cmd_logs "$@" ;;
    restart) cmd_restart ;;
    uninstall) cmd_uninstall "$@" ;;
    version|--version|-v) cmd_version ;;
    help|-h|--help) cmd_help ;;
    --*) cmd_install "$cmd" "$@" ;;
    *) die "不认识的命令：$cmd（查看用法：pocketdesk-relay help）" ;;
esac
