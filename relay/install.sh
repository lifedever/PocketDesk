#!/usr/bin/env bash
# PocketDesk 中继服务：在一台 Linux 服务器上一键安装、查看服务器信息、卸载。
#
#   bash install.sh                       安装（或升级、改配置后重装；已有的钥匙、设备都保留）
#   bash install.sh info                  再打印一次服务器信息和二维码
#   bash install.sh status                看运行状态
#   bash install.sh devices               看加入的设备
#   bash install.sh uninstall [--purge]   卸载（--purge 连数据一起删，之后服务器信息作废）
#
# 安装的选项（都可以不写）：
#   --address <IP>         手机、电脑访问这台服务器用的公网 IP（默认自动检测）
#   --control-port <端口>  控制服务 TCP 端口，默认 50080
#   --relay-port <端口>    中继 TCP 端口，默认 50443
#   --stun-port <端口>     打洞探测 UDP 端口，默认 3478
#   --mirror <前缀>        下载 GitHub 文件时加在网址前面的加速前缀（国内服务器连 GitHub 慢时用）
#
# 一套中继服务 = 控制服务（登记设备、介绍设备互相认识）+ 中继（打不通直连时转发）。
# 用的是开源的 Headscale（BSD-3）和 Tailscale 的 derper（BSD-3），不改它们的代码。详见 README.md
set -euo pipefail

HEADSCALE_VERSION="0.29.8"
DERPER_VERSION="1.104.5"    # 和 PocketDesk 两端用的 Tailscale 同一个版本
GO_VERSION="1.27.4"         # 编 derper 用，编完删掉

PREFIX=/opt/pocketdesk-relay
CONF=/etc/pocketdesk-relay
DATA=/var/lib/pocketdesk-relay
RUN=/run/pocketdesk-relay
SVC_USER=pocketdesk-relay
ENV_FILE=$CONF/relay.env
KEY_FILE=$CONF/authkey          # 2026-12-06 以前的共用入网钥匙：升级时作废
APIKEY_FILE=$CONF/apikey        # 管理钥匙：电脑拿它给每台手机开入网钥匙、看和移除设备
UNIT_DERP=pocketdesk-relay-derper
UNIT_CTRL=pocketdesk-relay-control

ADDRESS=""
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

need_root() { [ "$(id -u)" = 0 ] || die "要用 root 运行：sudo bash $0 $*"; }
need_systemd() { [ -d /run/systemd/system ] && command -v systemctl >/dev/null || die "这台机器没有 systemd，暂不支持"; }
hs() { "$PREFIX/bin/headscale" --config "$CONF/config.yaml" "$@"; }

load_env() {
    # 上次安装时的设置；命令行没写的沿用
    if [ -f "$ENV_FILE" ]; then
        # shellcheck disable=SC1090
        . "$ENV_FILE"
    fi
}

is_ipv4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
is_ipv6() { [[ $1 == *:* && $1 =~ ^[0-9a-fA-F:.]+$ ]]; }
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

install_headscale() {
    local arch=$1 tmp=$2
    if [ -x "$PREFIX/bin/headscale" ] && "$PREFIX/bin/headscale" version 2>/dev/null | grep -q "v$HEADSCALE_VERSION"; then
        ok "控制服务程序已是 $HEADSCALE_VERSION"
        return
    fi
    step "下载控制服务程序（Headscale $HEADSCALE_VERSION）…"
    local base="${MIRROR}https://github.com/juanfont/headscale/releases/download/v$HEADSCALE_VERSION"
    local file="headscale_${HEADSCALE_VERSION}_linux_${arch}"
    if curl -fsSL --retry 2 --max-time 600 -o "$tmp/headscale" "$base/$file" &&
       curl -fsSL --retry 2 --max-time 60 -o "$tmp/checksums.txt" "$base/checksums.txt"; then
        local want got
        want=$(awk -v f="$file" '$2 == f { print $1 }' "$tmp/checksums.txt")
        got=$(sha256_of "$tmp/headscale")
        [ -n "$want" ] && [ "$want" = "$got" ] || die "控制服务程序校验不对（要 $want，下到 $got），换个网络或 --mirror 再试"
        install -m 755 "$tmp/headscale" "$PREFIX/bin/headscale"
    else
        warn "从 GitHub 下载失败，改为从源码编译"
        build_go_tool "$arch" "$tmp" "github.com/juanfont/headscale/cmd/headscale@v$HEADSCALE_VERSION" headscale
    fi
    ok "控制服务程序已安装"
}

install_derper() {
    local arch=$1 tmp=$2
    if [ -x "$PREFIX/bin/derper" ] && [ "$(cat "$PREFIX/bin/.derper-version" 2>/dev/null)" = "$DERPER_VERSION" ]; then
        ok "中继程序已是 $DERPER_VERSION"
        return
    fi
    step "编译中继程序（Tailscale derper $DERPER_VERSION，第一次要几分钟）…"
    build_go_tool "$arch" "$tmp" "tailscale.com/cmd/derper@v$DERPER_VERSION" derper
    echo "$DERPER_VERSION" > "$PREFIX/bin/.derper-version"
    ok "中继程序已安装"
}

# 临时装一个 Go 编译（goproxy.cn、golang.google.cn 国内外都能访问），编完连缓存一起删
build_go_tool() {
    local arch=$1 tmp=$2 pkg=$3 name=$4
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
        die "编译 $name 失败（内存小于 1 GB 的服务器可以先加 swap 再试）"
    fi
    install -m 755 "$tmp/bin/$name" "$PREFIX/bin/$name"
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
# PocketDesk 中继服务的设置（install.sh 写的；改了重新运行 install.sh 生效）
ADDRESS="$ADDRESS"
CONTROL_PORT="$CONTROL_PORT"
RELAY_PORT="$RELAY_PORT"
STUN_PORT="$STUN_PORT"
EOF
}

write_config() {
    local server="https://$(url_host "$ADDRESS"):$CONTROL_PORT"
    cat > "$CONF/config.yaml" <<EOF
# PocketDesk 中继服务：控制服务（Headscale）的配置，install.sh 生成，重新安装会覆盖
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
# PocketDesk 中继服务：只有这台服务器上的中继，install.sh 生成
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
    cat > /etc/systemd/system/$UNIT_DERP.service <<EOF
[Unit]
Description=PocketDesk relay (DERP)
After=network.target

[Service]
User=$SVC_USER
Group=$SVC_USER
ExecStart=$PREFIX/bin/derper -a=:$RELAY_PORT -http-port=-1 -stun-port=$STUN_PORT -hostname=$ADDRESS -certmode=manual -certdir=$DATA/relay/certs -c=$DATA/relay/derper.key -verify-client-url=https://127.0.0.1:$CONTROL_PORT/verify -verify-client-url-fail-open=false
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
Description=PocketDesk relay (control server, Headscale)
After=network.target $UNIT_DERP.service

[Service]
User=$SVC_USER
Group=$SVC_USER
ExecStart=$PREFIX/bin/headscale serve --config $CONF/config.yaml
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
        warn "原来共用的入网钥匙没能作废：$(cat "$KEY_FILE")，可以手动 headscale preauthkeys expire"
    fi
}

port_in_use() {
    local proto=$1 port=$2 out
    if [ "$proto" = tcp ]; then out=$(ss -Hltnp "sport = :$port" 2>/dev/null || true)
    else out=$(ss -Hlunp "sport = :$port" 2>/dev/null || true); fi
    [ -n "$out" ] && ! grep -qE 'derper|headscale' <<<"$out"
}

open_firewall() {
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "$CONTROL_PORT/tcp" >/dev/null && ufw allow "$RELAY_PORT/tcp" >/dev/null && ufw allow "$STUN_PORT/udp" >/dev/null
        ok "已在 ufw 里放开端口"
    elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd -q --permanent --add-port="$CONTROL_PORT/tcp" --add-port="$RELAY_PORT/tcp" --add-port="$STUN_PORT/udp" && firewall-cmd -q --reload
        ok "已在 firewalld 里放开端口"
    fi
}

ensure_qrencode() {
    command -v qrencode >/dev/null && return
    if command -v apt-get >/dev/null; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qrencode >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null; then dnf install -y -q qrencode >/dev/null 2>&1 || true
    elif command -v yum >/dev/null; then yum install -y -q qrencode >/dev/null 2>&1 || true
    fi
}

# ---------------------------------------------------------------- 命令

cmd_install() {
    need_root "$@"
    need_systemd
    command -v curl >/dev/null || die "缺 curl"
    load_env
    local old_address="$ADDRESS"
    while [ $# -gt 0 ]; do
        case "$1" in
            --address) ADDRESS=${2:-}; shift 2 ;;
            --control-port) CONTROL_PORT=${2:-}; shift 2 ;;
            --relay-port) RELAY_PORT=${2:-}; shift 2 ;;
            --stun-port) STUN_PORT=${2:-}; shift 2 ;;
            --mirror) MIRROR=${2:-}; shift 2 ;;
            *) die "不认识的选项：$1（bash $0 help 看用法）" ;;
        esac
    done
    for p in "$CONTROL_PORT" "$RELAY_PORT" "$STUN_PORT"; do valid_port "$p" || die "端口不对：$p"; done
    [ "$CONTROL_PORT" != "$RELAY_PORT" ] || die "控制服务和中继不能用同一个端口"

    if [ -z "$ADDRESS" ]; then
        step "检测公网 IP…"
        ADDRESS=$(detect_address)
        [ -n "$ADDRESS" ] || die "检测不到公网 IP，用 --address <IP> 写上"
        ok "公网 IP：$ADDRESS（不对的话用 --address 重新运行）"
    fi
    is_ipv4 "$ADDRESS" || is_ipv6 "$ADDRESS" || die "--address 要写成 IP（例如 39.96.58.55），暂不支持域名"
    if [ -n "$old_address" ] && [ "$old_address" != "$ADDRESS" ]; then
        warn "地址从 $old_address 改成了 $ADDRESS：已经添加过这个中继的电脑、手机要删掉后重新添加"
    fi

    systemctl stop $UNIT_CTRL $UNIT_DERP 2>/dev/null || true
    port_in_use tcp "$CONTROL_PORT" && die "TCP 端口 $CONTROL_PORT 已被别的程序占用，换一个：--control-port"
    port_in_use tcp "$RELAY_PORT" && die "TCP 端口 $RELAY_PORT 已被别的程序占用，换一个：--relay-port"
    port_in_use udp "$STUN_PORT" && die "UDP 端口 $STUN_PORT 已被别的程序占用，换一个：--stun-port"

    local arch
    arch=$(go_arch)
    # 编译要几百 MB，不放 /tmp（有的系统 /tmp 在内存里）
    WORK=$(mktemp -d /var/tmp/pocketdesk-relay.XXXXXX)
    trap 'rm -rf "$WORK"' EXIT
    mkdir -p "$PREFIX/bin"
    install_headscale "$arch" "$WORK"
    install_derper "$arch" "$WORK"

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
    wait_health || die "控制服务没有启动：journalctl -u $UNIT_CTRL"
    ensure_user
    ensure_apikey
    retire_shared_key

    step "启动中继…"
    systemctl enable -q $UNIT_DERP
    systemctl restart $UNIT_DERP
    sleep 1
    systemctl is-active -q $UNIT_DERP || die "中继没有启动：journalctl -u $UNIT_DERP"
    open_firewall
    ensure_qrencode
    ok "中继服务已启动"
    echo
    cmd_info
    echo
    bold "还要做一件事：在云服务器的安全组（防火墙）里放开这三个端口，入方向："
    echo "  TCP $CONTROL_PORT   TCP $RELAY_PORT   UDP $STUN_PORT"
}

cmd_info() {
    [ -f "$ENV_FILE" ] && [ -s "$APIKEY_FILE" ] || die "还没安装：bash $0"
    load_env
    local pin text server
    pin=$(noise_key || true)
    [ ${#pin} = 64 ] || die "读不到控制服务的公钥，服务在运行吗？bash $0 status"
    server="https://$(url_host "$ADDRESS"):$CONTROL_PORT"
    server=${server//\[/%5B}; server=${server//\]/%5D}
    # pin：控制服务的 Noise 公钥；tls：证书指纹；admin：管理钥匙（只给电脑，手机拿到的是电脑给它开的入网钥匙）
    text="pocketdesk://relay?server=$server&pin=$pin&tls=$(cert_fingerprint)&admin=$(cat "$APIKEY_FILE")"
    bold "服务器信息（在 PocketDesk 电脑端「中继 › 添加中继」粘贴，或用手机扫下面的二维码）："
    echo
    echo "$text"
    echo
    if command -v qrencode >/dev/null; then
        # 白底黑块：深色终端里也扫得出
        qrencode -t ANSIUTF8 -m 2 "$text"
    else
        echo "（装了 qrencode 就会在这里显示二维码：apt install qrencode）"
    fi
    warn "服务器信息里有管理钥匙，拿到它的人能管理这个中继（加入、移除设备），只发给自己"
}

cmd_status() {
    need_root "$@"
    load_env
    local u
    for u in $UNIT_CTRL $UNIT_DERP; do
        printf '%-32s %s\n' "$u" "$(systemctl is-active $u 2>/dev/null || true)"
    done
    [ -n "$ADDRESS" ] && echo "地址：$ADDRESS  端口：TCP $CONTROL_PORT、TCP $RELAY_PORT、UDP $STUN_PORT"
    if [ -x "$PREFIX/bin/headscale" ] && systemctl is-active -q $UNIT_CTRL; then
        local online
        online=$(hs nodes list -o json-line 2>/dev/null | grep -o '"online":true' | wc -l || true)
        echo "在线设备：$online"
    fi
}

cmd_devices() {
    need_root "$@"
    hs nodes list
}

cmd_uninstall() {
    need_root "$@"
    local purge=0
    [ "${1:-}" = "--purge" ] && purge=1
    systemctl disable --now $UNIT_CTRL $UNIT_DERP 2>/dev/null || true
    rm -f /etc/systemd/system/$UNIT_CTRL.service /etc/systemd/system/$UNIT_DERP.service
    systemctl daemon-reload
    rm -rf "$PREFIX"
    if [ $purge = 1 ]; then
        rm -rf "$CONF" "$DATA"
        userdel "$SVC_USER" 2>/dev/null || true
        ok "已卸载，数据已删除（原来的服务器信息作废）"
    else
        ok "已卸载；数据留在 $CONF、$DATA，重新安装后服务器信息不变（彻底删除：bash $0 uninstall --purge）"
    fi
    echo "防火墙、安全组里放开的端口要的话自己关掉"
}

cmd_help() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

cmd=${1:-install}
[ $# -gt 0 ] && shift
case "$cmd" in
    install) cmd_install "$@" ;;
    info) need_root "$@"; cmd_info ;;
    status) cmd_status "$@" ;;
    devices) cmd_devices "$@" ;;
    uninstall) cmd_uninstall "$@" ;;
    help|-h|--help) cmd_help ;;
    --*) cmd_install "$cmd" "$@" ;;
    *) die "不认识的命令：$cmd（bash $0 help 看用法）" ;;
esac
