#!/usr/bin/env bash
# PocketDesk 中继服务 Docker 镜像的入口，也是容器里的 pocketdesk-relay 管理命令。
#
#   pocketdesk-relay run      容器主进程（默认）：生成配置，起控制服务和中继两个程序，收到 HUP 重新加载
#   其余命令和装在服务器上的一样（status、info、devices、address…），在宿主机上用 docker exec -it pocketdesk-relay pocketdesk-relay <命令>
#
# 配置、证书、钥匙、设备登记都在 /data（数据卷）；删容器重建、换新镜像，服务器信息都不变。
# 和 install.sh 共用一份逻辑：镜像里拷成 /opt/pocketdesk-relay/lib/relay.sh，这里设 PD_RELAY_LIB=1 引用，只覆盖和 systemd 有关的部分。
#
# 环境变量（都可以不写；写了每次启动都按它）：
#   PD_ADDRESS        电脑、手机访问这台服务器用的 IP，默认自动检测（写了就不能用 address 命令改）
#   PD_CONTROL_PORT   控制服务 TCP 端口，默认 50080
#   PD_RELAY_PORT     中继 TCP 端口，默认 50443
#   PD_STUN_PORT      打洞探测 UDP 端口，默认 3478
#   PD_CONTAINER_NAME 提示里写的容器名，默认 pocketdesk-relay

# install.sh 里的同名变量引用时会被重置，先记下来
ENV_ADDRESS=${PD_ADDRESS:-}
ENV_CONTROL_PORT=${PD_CONTROL_PORT:-}
ENV_RELAY_PORT=${PD_RELAY_PORT:-}
ENV_STUN_PORT=${PD_STUN_PORT:-}
NAME=${PD_CONTAINER_NAME:-pocketdesk-relay}

PD_RELAY_LIB=1
# shellcheck source=../install.sh
. /opt/pocketdesk-relay/lib/relay.sh

IMAGE="ghcr.io/lifedever/pocketdesk-relay"
CLI_CMD="docker exec -it $NAME pocketdesk-relay"
# 都放在数据卷里
CONF=/data/etc
DATA=/data/lib
RUN=/run/pocketdesk-relay
ENV_FILE=$CONF/relay.env
KEY_FILE=$CONF/authkey
APIKEY_FILE=$CONF/apikey
PIDFILE=$RUN/supervisor.pid
# 主进程启动完成后才有；每次（重新）加载时先删掉。管理命令等它出现再动手：
# 主进程启动时要读、写设置，管理命令这时改设置会被盖掉
READY=$RUN/ready
CTRL_PID=""
RELAY_PID=""

# ---------------------------------------------------------------- 主进程

# 按环境变量和上次的设置生成配置（每次启动、重新加载都走这里）
prepare() {
    mkdir -p "$RUN"
    load_env
    local fresh=0 old_address="$ADDRESS"
    if [ -n "$ENV_ADDRESS" ]; then ADDRESS=$ENV_ADDRESS; fi
    if [ -n "$ENV_CONTROL_PORT" ]; then CONTROL_PORT=$ENV_CONTROL_PORT; fi
    if [ -n "$ENV_RELAY_PORT" ]; then RELAY_PORT=$ENV_RELAY_PORT; fi
    if [ -n "$ENV_STUN_PORT" ]; then STUN_PORT=$ENV_STUN_PORT; fi
    for p in "$CONTROL_PORT" "$RELAY_PORT" "$STUN_PORT"; do valid_port "$p" || die "端口不对：$p"; done
    [ "$CONTROL_PORT" != "$RELAY_PORT" ] || die "控制服务和中继不能用同一个端口"

    if [ -z "$ADDRESS" ]; then
        fresh=1
        step "检测公网 IP…"
        ADDRESS=$(detect_address)
        [ -n "$ADDRESS" ] || die "检测不到公网 IP，用环境变量 PD_ADDRESS 指定"
        ok "公网 IP：$ADDRESS（不对的话用 $CLI_CMD address <IP> 换）"
    elif [ -z "$ENV_ADDRESS" ] && is_ipv4 "$ADDRESS" && ! is_private4 "$ADDRESS"; then
        # 公网 IP 变了只提醒，不自己换（换了服务器信息会变）
        local now
        now=$(detect_address || true)
        if [ -n "$now" ] && [ "$now" != "$ADDRESS" ]; then
            warn "检测到的公网 IP 是 $now，现在用的是 $ADDRESS；要换：$CLI_CMD address $now"
        fi
    fi
    is_ipv4 "$ADDRESS" || is_ipv6 "$ADDRESS" || die "地址要写成 IP（例如 203.0.113.10），暂不支持域名"
    if [ -n "$old_address" ] && [ "$old_address" != "$ADDRESS" ]; then
        warn "地址从 $old_address 改成了 $ADDRESS，服务器信息随之改变：已添加这个中继的电脑、手机要删掉后重新添加"
    fi

    install -d -m 750 -o root -g "$SVC_USER" "$CONF"
    install -d -m 750 -o "$SVC_USER" -g "$SVC_USER" "$DATA" "$DATA/control" "$DATA/relay" "$DATA/relay/certs" "$RUN"
    write_env
    ensure_cert
    write_config
    write_derp_map "sha256-raw:$(cert_fingerprint)"
    chgrp "$SVC_USER" "$CONF"/*.yaml "$CONF"/*.hujson "$ENV_FILE"
    chmod 640 "$CONF"/*.yaml "$CONF"/*.hujson "$ENV_FILE"
    FRESH=$fresh
}

start_children() {
    su-exec "$SVC_USER" "$BIN_CTRL" serve --config "$CONF/config.yaml" > >(log_filter) 2>&1 &
    CTRL_PID=$!
    wait_health || { warn "控制服务没有启动"; return 1; }
    ensure_user
    ensure_apikey
    # 中继找控制服务核对设备走 https，信任两边共用的那张自签证书
    SSL_CERT_FILE="$(cert_base).crt" su-exec "$SVC_USER" "$BIN_RELAY" -a=":$RELAY_PORT" -http-port=-1 -stun-port="$STUN_PORT" \
        -hostname="$ADDRESS" -certmode=manual -certdir="$DATA/relay/certs" -c="$DATA/relay/derper.key" \
        -verify-client-url="https://127.0.0.1:$CONTROL_PORT/verify" -verify-client-url-fail-open=false > >(log_filter) 2>&1 &
    RELAY_PID=$!
    sleep 1
    kill -0 "$RELAY_PID" 2>/dev/null || { warn "中继没有启动"; return 1; }
}

stop_children() {
    local pid
    for pid in $RELAY_PID $CTRL_PID; do kill -TERM "$pid" 2>/dev/null || true; done
    for pid in $RELAY_PID $CTRL_PID; do wait "$pid" 2>/dev/null || true; done
    CTRL_PID=""
    RELAY_PID=""
}

cmd_run() {
    mkdir -p "$RUN"
    echo $$ > "$PIDFILE"
    RELOAD=0
    STOP=0
    trap 'RELOAD=1' HUP
    trap 'STOP=1' TERM INT
    while :; do
        RELOAD=0
        rm -f "$READY"
        prepare
        if ! start_children; then
            stop_children
            die "启动失败，查看上面的日志"
        fi
        touch "$READY"
        ok "中继服务已启动（$RELAY_SCRIPT_VERSION），地址 $ADDRESS，端口 TCP $CONTROL_PORT、TCP $RELAY_PORT、UDP $STUN_PORT"
        echo "服务器信息和二维码：$CLI_CMD info"
        if [ "$FRESH" = 1 ]; then
            echo "云服务器要在安全组（防火墙）里放开这三个端口，入方向"
        fi
        # 每秒看一次：HUP、TERM 在程序启动的那一两秒里到达时只记下了标记，一直等子进程退出会把它耽搁掉
        while :; do
            sleep 1 &
            wait $! 2>/dev/null || true
            if [ $STOP = 1 ]; then
                stop_children
                exit 0
            fi
            if [ $RELOAD = 1 ]; then
                step "重新加载…"
                stop_children
                continue 2
            fi
            if ! kill -0 "$CTRL_PID" 2>/dev/null || ! kill -0 "$RELAY_PID" 2>/dev/null; then
                warn "程序退出了，容器随之退出（设了重启策略会自动重启）"
                stop_children
                exit 1
            fi
        done
    done
}

# ---------------------------------------------------------------- 管理命令（覆盖 install.sh 里和 systemd 有关的）

# 等主进程启动完成（最多 90 秒）
wait_ready() {
    local i
    for i in $(seq 1 180); do
        [ -f "$READY" ] && return 0
        sleep 0.5
    done
    return 1
}

installed_or_die() {
    wait_ready || die "中继服务还没启动完成，查看日志：docker logs $NAME"
    [ -f "$ENV_FILE" ] && [ -s "$APIKEY_FILE" ] || die "中继服务还没启动完成，查看日志：docker logs $NAME"
    load_env
}

# 让主进程重新加载，等它启动完成
reload() {
    local pid
    pid=$(cat "$PIDFILE" 2>/dev/null || true)
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || die "找不到主进程，重启容器：docker restart $NAME"
    rm -f "$READY"
    kill -HUP "$pid"
    wait_ready || die "中继服务没有启动，查看日志：docker logs $NAME"
}

# 换地址：写进设置让主进程重新加载（环境变量 PD_ADDRESS 指定了地址时以它为准，不能在这里改）
apply_address() {
    [ -z "$ENV_ADDRESS" ] || die "地址由环境变量 PD_ADDRESS 指定（$ENV_ADDRESS）：改了 PD_ADDRESS 后重新创建容器"
    ADDRESS=$1
    write_env
    step "重新加载…"
    reload
    ok "已换成 $ADDRESS"
    echo
    cmd_info
}

proc_state() { if pgrep -x "$1" >/dev/null; then echo "运行中"; else echo "未运行"; fi; }

cmd_status() {
    installed_or_die
    local json devices=""
    if json=$(hs nodes list -o json 2>/dev/null); then
        # 没有设备时控制服务返回 null
        devices="$(jq '. // [] | length' <<<"$json") 台，$(jq '[(. // [])[] | select(.online)] | length' <<<"$json") 台在线"
    fi
    bold "PocketDesk 中继服务 $RELAY_SCRIPT_VERSION（Docker）"
    echo "  控制服务  $(proc_state control-server)"
    echo "  中继      $(proc_state relay-server)"
    echo "  地址      $ADDRESS"
    if [ -n "$ENV_ADDRESS" ]; then echo "            由环境变量 PD_ADDRESS 指定"; fi
    if { is_ipv6 "$ADDRESS" || is_private4 "$ADDRESS"; } && ! has_local_addr "$ADDRESS"; then
        echo "            这台机器上已经没有这个地址，查看可用的地址：$CLI_CMD address"
    fi
    echo "  端口      TCP $CONTROL_PORT、TCP $RELAY_PORT、UDP $STUN_PORT"
    if [ -n "$devices" ]; then echo "  设备      $devices"; fi
    echo
    echo "服务器信息和二维码：$CLI_CMD info"
}

# 设备列表：编号、名称、地址、状态、最后在线（名称、地址都是英文字母数字，按字节对齐就行）
cmd_devices() {
    installed_or_die
    local json
    json=$(hs nodes list -o json 2>/dev/null) || die "读不到设备列表，查看日志：docker logs $NAME"
    if [ "$(jq '. // [] | length' <<<"$json")" = 0 ]; then
        echo "还没有设备加入"
        return
    fi
    jq -r 'def ago: (now - .) as $s
             | if $s < 60 then "刚刚" elif $s < 3600 then "\($s / 60 | floor) 分钟前"
               elif $s < 86400 then "\($s / 3600 | floor) 小时前" else "\($s / 86400 | floor) 天前" end;
           (. // [])[] | [(.id | tostring), (.given_name // .name // ""),
                  ((.ip_addresses // []) | map(select(contains("."))) | .[0] // ""),
                  (if .online then "在线" else "离线" end),
                  (if .online then "-" elif .last_seen.seconds then (.last_seen.seconds | tonumber | ago) else "-" end)] | @tsv' <<<"$json" |
    # busybox awk 不认 %*s：宽度拼进格式里；表头的中文按每字 2 列补空格
    awk -F '\t' '
        function sp(n,   s) { s = ""; while (n-- > 0) s = s " "; return s }
        { for (i = 1; i <= 3; i++) if (length($i) > w[i]) w[i] = length($i); row[NR] = $0 }
        END {
            for (i = 1; i <= 3; i++) if (w[i] < 4) w[i] = 4
            print "编号" sp(w[1] - 4) "  名称" sp(w[2] - 4) "  地址" sp(w[3] - 4) "  状态  最后在线"
            fmt = "%-" w[1] "s  %-" w[2] "s  %-" w[3] "s  %s  %s\n"
            for (r = 1; r <= NR; r++) { split(row[r], f, "\t"); printf fmt, f[1], f[2], f[3], f[4], f[5] }
        }'
}

cmd_restart() {
    installed_or_die
    step "重启中继服务…"
    reload
    ok "已重启，已连接的设备会自动重连"
}

cmd_logs() { echo "在宿主机上运行：docker logs -f $NAME"; }

cmd_update() {
    cat <<EOF
在宿主机上运行（服务器信息、设备都不变；中继服务重启几秒，已连接的设备会自动重连）：

  用 docker compose 的：docker compose pull && docker compose up -d
  用 docker run 的：    docker pull $IMAGE && docker rm -f $NAME && 再运行一次原来的 docker run 命令
EOF
}

cmd_uninstall() {
    cat <<EOF
在宿主机上运行：

  卸载，保留数据（重新创建容器后服务器信息不变）：docker rm -f $NAME
  彻底删除，不留数据（服务器信息作废）：            docker rm -f $NAME && docker volume rm pocketdesk-relay && docker rmi $IMAGE

用 docker compose 的：在 compose 文件所在目录运行 docker compose down（彻底删除加 -v）
云服务器安全组里放开的端口（TCP $CONTROL_PORT、TCP $RELAY_PORT、UDP $STUN_PORT）要在云服务商控制台里删除
EOF
}

cmd_install() { die "Docker 版不用安装：改地址用 $CLI_CMD address，更新见 $CLI_CMD update"; }

cmd_version() {
    echo "PocketDesk 中继服务 $RELAY_SCRIPT_VERSION（Docker；控制服务程序 $HEADSCALE_VERSION，中继程序 $DERPER_VERSION）"
}

cmd_help() {
    cat <<EOF
PocketDesk 中继服务 $RELAY_SCRIPT_VERSION（Docker）

用法：$CLI_CMD <命令>

  status               运行状态、地址、端口、设备数
  info                 服务器信息和二维码（添加中继时用）
  devices              加入的设备
  address [IP]         查看可用的地址；带 IP 换成这个地址（服务器信息会变）
  restart              重启中继服务
  update               怎么更新到最新版本
  uninstall            怎么卸载
  version              版本
  help                 显示这段说明

日志：docker logs -f $NAME
EOF
}

# ---------------------------------------------------------------- 命令

cmd=${1:-run}
[ $# -gt 0 ] && shift
case "$cmd" in
    run) cmd_run ;;
    status) cmd_status ;;
    info) cmd_info ;;
    devices) cmd_devices ;;
    address) cmd_address "$@" ;;
    restart) cmd_restart ;;
    logs) cmd_logs ;;
    update|upgrade) cmd_update ;;
    uninstall) cmd_uninstall ;;
    install) cmd_install ;;
    version|--version|-v) cmd_version ;;
    help|-h|--help) cmd_help ;;
    *) die "不认识的命令：$cmd（查看用法：$CLI_CMD help）" ;;
esac
