#!/bin/bash
# =================================================================================
# AWS EC2 一键部署：SOCKS5 (含 UDP) + HTTP 代理，公网 IP 变化后自动更正
#
# 用法 (root 身份)：
#   bash s5_aws.sh [SOCKS5端口] [用户名] [密码] [HTTP端口] [UDP端口范围]
#   例：curl -fsSL <本文件的下载地址> | sudo bash -s -- 8000 用户名 密码
#
#   SOCKS5端口   默认 8000
#   用户名/密码  留空则随机生成；只能用字母、数字和 . _ - ~
#   HTTP端口     默认 SOCKS5端口+1
#   UDP端口范围  默认 40000-40099
#
# 做了什么：
#   1. 机器上还没装代理时，下载 s5_secured_v3.sh (固定版本，核对 SHA256) 并自动完成安装；
#      机器上是旧版 s5_secured.sh 装的代理 (Gost v2) 时，自动升级到新版，端口和账号密码不变
#   2. 安装 /usr/local/bin/s5-ensure 和一个每分钟运行一次的 systemd 定时器，负责：
#        - 公网 IP 变了 (换弹性 IP、停机再开机)：更新配置并重启代理
#        - 配置里没有 HTTP 代理 (例如用菜单 [5]/[8] 重新生成过配置)：自动补回
#   3. 用菜单 [9] 卸载代理后，s5-ensure 会在下一次运行时把自己和定时器一并清理掉
#
# 查看连接地址：sudo s5-ensure --show
# 说明：HTTP 端口不写入本机 iptables (EC2 镜像默认放行，由安全组控制)。
# =================================================================================

MAIN_URL="https://raw.githubusercontent.com/awscfo/socks5-manager/6d76e388cf7e31c6dfe9722656ee41a98191e2c8/s5_secured_v3.sh"
MAIN_SHA256="70816d1457c82bfc710d85a3da23d4277b28cda1aae88cc76473e6bce13f0747"

CONF=/etc/socks5_gost.conf
YAML=/etc/socks5_gost.yaml
EXTRA=/etc/socks5_http.conf
ENSURE=/usr/local/bin/s5-ensure
LOG=/root/s5.log
MAIN_FILE=/root/s5_secured_v3.sh

say()  { echo "[s5] $*"; }
fail() { echo "[s5] 失败：$*"; exit 1; }

is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

is_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && [ "$((10#$1))" -ge 1024 ] && [ "$((10#$1))" -le 65535 ]
}

# 当前公网 IPv4：先问 AWS 的 checkip (外部实际看到的地址)，取不到再问实例元数据服务
public_ip() {
    local ip="" t=""
    ip=$(curl -4sf --connect-timeout 4 --max-time 8 https://checkip.amazonaws.com 2>/dev/null | tr -d ' \t\r\n')
    if ! is_ipv4 "$ip"; then
        t=$(curl -s --connect-timeout 2 --max-time 3 -X PUT -H "X-aws-ec2-metadata-token-ttl-seconds: 60" \
            http://169.254.169.254/latest/api/token 2>/dev/null)
        [ -n "$t" ] && ip=$(curl -sf --connect-timeout 2 --max-time 3 -H "X-aws-ec2-metadata-token: $t" \
            http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null | tr -d ' \t\r\n')
    fi
    is_ipv4 "$ip" && printf '%s' "$ip"
}

port_busy() {
    command -v ss >/dev/null 2>&1 && ss -tuln 2>/dev/null | grep -qE "[:.]$1([[:space:]]|\$)"
}

# ---------------------------------------------------------------------------------
# /usr/local/bin/s5-ensure：定时器每分钟调用一次
# ---------------------------------------------------------------------------------
write_ensure() {
    cat > "$ENSURE" <<'ENSURE_EOF'
#!/bin/bash
# 由 s5_aws.sh 安装，s5-ensure.timer 每分钟调用一次。
#   s5-ensure          检查并修正：公网 IP 变化、HTTP 代理服务缺失
#   s5-ensure --wait   同上，但有另一个检查正在进行时等它做完而不是直接跳过
#   s5-ensure --show   先检查一次，再显示当前连接地址
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CONF=/etc/socks5_gost.conf
YAML=/etc/socks5_gost.yaml
EXTRA=/etc/socks5_http.conf
SELF=/usr/local/bin/s5-ensure

is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
is_safe_token() { local re='^[A-Za-z0-9._~-]+$'; [[ -n "$1" && "$1" =~ $re ]]; }

public_ip() {
    local ip="" t=""
    ip=$(curl -4sf --connect-timeout 4 --max-time 8 https://checkip.amazonaws.com 2>/dev/null | tr -d ' \t\r\n')
    if ! is_ipv4 "$ip"; then
        t=$(curl -s --connect-timeout 2 --max-time 3 -X PUT -H "X-aws-ec2-metadata-token-ttl-seconds: 60" \
            http://169.254.169.254/latest/api/token 2>/dev/null)
        [ -n "$t" ] && ip=$(curl -sf --connect-timeout 2 --max-time 3 -H "X-aws-ec2-metadata-token: $t" \
            http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null | tr -d ' \t\r\n')
    fi
    is_ipv4 "$ip" && printf '%s' "$ip"
}

[ "$(id -u)" -eq 0 ] || { echo "需要 root 权限：sudo s5-ensure $*"; exit 1; }

# 代理已被彻底卸载 (主脚本菜单 [9])：把自己、定时器和附加配置一并清理。
# 四样东西都不在才算卸载，避免在重新配置的瞬间误判。
if [ ! -e "$CONF" ] && [ ! -e "$YAML" ] && [ ! -e /usr/local/bin/gost ] && [ ! -e /etc/systemd/system/socks5.service ]; then
    [ "$1" = "--show" ] && { echo "代理未安装"; exit 1; }
    systemctl disable --now s5-ensure.timer >/dev/null 2>&1
    rm -f /etc/systemd/system/s5-ensure.timer /etc/systemd/system/s5-ensure.service "$EXTRA" "$SELF"
    systemctl daemon-reload >/dev/null 2>&1
    echo "代理已卸载，s5-ensure 已自行清理"
    exit 0
fi
if [ ! -f "$CONF" ] || [ ! -f "$YAML" ]; then
    # 定时器调用时不出声；人在查看时要说明原因
    [ "$1" = "--show" ] && { echo "代理的配置文件不完整 (多半是旧版脚本装的，或安装中断)。重新执行一次安装命令即可修复。"; exit 1; }
    exit 0
fi

SERVER_IP=""; SOCKS_PORT=""; SOCKS_USER=""; SOCKS_PASS=""
if ! . "$CONF" 2>/dev/null; then
    [ "$1" = "--show" ] && { echo "读取 $CONF 失败，请用 sudo s5 选 [5] 重新配置。"; exit 1; }
    exit 0
fi
HTTP_PORT=""; HTTP_FAILED=""
[ -f "$EXTRA" ] && . "$EXTRA" 2>/dev/null

http_in_yaml() { grep -q '^- name: http$' "$YAML" 2>/dev/null; }

if [ "$1" = "--show" ]; then
    # 先做一次检查 (刚换完 IP 不用等定时器)，再重新读取配置后显示
    if [ -z "$S5_NO_REFRESH" ]; then
        "$SELF" --wait >/dev/null 2>&1
        . "$CONF" 2>/dev/null || { echo "读取 $CONF 失败，请用 sudo s5 选 [5] 重新配置。"; exit 1; }
        HTTP_PORT=""; HTTP_FAILED=""
        [ -f "$EXTRA" ] && . "$EXTRA" 2>/dev/null
    fi
    systemctl is-active -q socks5 || echo "注意：代理服务当前没有运行，启动命令：sudo systemctl start socks5"
    echo "SOCKS5: socks5://$SOCKS_USER:$SOCKS_PASS@$SERVER_IP:$SOCKS_PORT"
    if [ -n "$HTTP_PORT" ] && http_in_yaml; then
        echo "HTTP:   http://$SOCKS_USER:$SOCKS_PASS@$SERVER_IP:$HTTP_PORT"
    elif [ -n "$HTTP_FAILED" ]; then
        echo "HTTP:   未启用 (端口 $HTTP_PORT 启用失败，多半是被别的程序占用；排除后重新执行安装命令)"
    elif [ -n "$HTTP_PORT" ] && { ! is_safe_token "$SOCKS_USER" || ! is_safe_token "$SOCKS_PASS"; }; then
        echo "HTTP:   未启用 (账号或密码里有特殊字符；用 sudo s5 选 [5] 改成只含字母、数字和 . _ - ~ 后会自动启用)"
    elif [ -n "$HTTP_PORT" ] && ! systemctl is-active -q socks5; then
        echo "HTTP:   未启用 (代理服务没有运行)"
    else
        echo "HTTP:   未启用"
    fi
    exit 0
fi

# 同一时刻只允许一个实例在改配置。定时器触发时遇到占用就跳过；--wait 则等对方做完
exec 9>/run/s5-ensure.lock
if command -v flock >/dev/null 2>&1; then
    if [ "$1" = "--wait" ]; then flock -w 90 9 || exit 0; else flock -n 9 || exit 0; fi
fi

# HTTP 代理自检，只看代理本身的应答，不依赖外网是否可达：
#   不带密码必须被拒 (407)；带正确密码必须不被拒 (目标是本机一个关闭的端口，正常会得到 503)
http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 8 -x "$1" http://127.0.0.1:9/ 2>/dev/null; }
check_http() {
    local i a b
    for i in 1 2 3 4 5; do
        a=$(http_code "http://127.0.0.1:$HTTP_PORT")
        if [ "$a" = "407" ]; then
            b=$(http_code "http://$SOCKS_USER:$SOCKS_PASS@127.0.0.1:$HTTP_PORT")
            [ -n "$b" ] && [ "$b" != "407" ] && [ "$b" != "000" ]
            return
        fi
        # 有应答但没要求密码：不能接受
        [ -n "$a" ] && [ "$a" != "000" ] && return 1
        # 还没开始监听：稍等再试
        sleep 2
    done
    return 1
}

changed=0
added_http=0
was_active=0
systemctl is-active -q socks5 && was_active=1

# ---- 1. 公网 IP ----
# 只处理安装时填的是 IPv4 的情况；填的是域名时不动
if is_ipv4 "$SERVER_IP"; then
    NEW_IP=$(public_ip)
    if [ -n "$NEW_IP" ] && [ "$NEW_IP" != "$SERVER_IP" ]; then
        sed -i "s/^SERVER_IP=.*/SERVER_IP=$NEW_IP/" "$CONF"
        sed -i "s/^\( *publicAddr: \).*/\1'$NEW_IP'/" "$YAML"
        echo "公网 IP 变化：$SERVER_IP -> $NEW_IP，已更新配置"
        SERVER_IP="$NEW_IP"
        changed=1
    fi
fi

# ---- 2. HTTP 代理服务 ----
# 期望的配置块固定追加在文件末尾；内容不一致 (缺失、端口或账号密码变了) 就重写
if [ -n "$HTTP_PORT" ] && [ -z "$HTTP_FAILED" ] && is_safe_token "$SOCKS_USER" && is_safe_token "$SOCKS_PASS"; then
    want=$(printf -- '- name: http\n  addr: ":%s"\n  handler:\n    type: http\n    auth:\n      username: "%s"\n      password: "%s"\n  listener:\n    type: tcp' \
        "$HTTP_PORT" "$SOCKS_USER" "$SOCKS_PASS")
    have=$(sed -n '/^- name: http$/,$p' "$YAML")
    if [ "$have" != "$want" ]; then
        cp -p "$YAML" "$YAML.bak"
        base=$(sed '/^- name: http$/,$d' "$YAML")
        # 用重定向覆盖内容，文件的属主和权限保持不变
        printf '%s\n%s\n' "$base" "$want" > "$YAML"
        added_http=1
        changed=1
    fi
fi

# 服务是被人为停掉的就只改配置，不去启动它
if [ "$changed" -eq 1 ] && [ "$was_active" -eq 1 ]; then
    systemctl restart socks5 >/dev/null 2>&1
    sleep 3
fi

# ---- 3. 刚写入 HTTP 配置时做一次自检，不通过就恢复原配置 ----
if [ "$added_http" -eq 1 ]; then
    if [ "$was_active" -eq 0 ]; then
        rm -f "$YAML.bak"
    elif check_http; then
        rm -f "$YAML.bak"
        echo "HTTP 代理已启用，端口 $HTTP_PORT"
    else
        cat "$YAML.bak" > "$YAML"
        rm -f "$YAML.bak"
        # 记下失败，之后的定时检查不再重试，避免每分钟重启一次代理
        echo "HTTP_FAILED=1" >> "$EXTRA"
        systemctl reset-failed socks5 >/dev/null 2>&1
        systemctl restart socks5 >/dev/null 2>&1
        echo "HTTP 代理未能启用 (端口 $HTTP_PORT)，已恢复原配置；排除原因后重新执行安装命令即可重试"
        exit 1
    fi
fi
exit 0
ENSURE_EOF
    chmod 755 "$ENSURE"
}

# 安装脚本自己装依赖时不会等待 apt 锁。新实例首次开机时系统的自动更新常常正占着锁，
# 所以这里先带着等待把依赖装好 (装不上也不终止：必需的命令后面安装脚本还会再检查)。
install_deps() {
    command -v apt-get >/dev/null 2>&1 || return 0
    local c need=0
    for c in iptables ping ip ss openssl tar gzip; do
        command -v "$c" >/dev/null 2>&1 || need=1
    done
    [ "$need" -eq 1 ] || return 0
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o DPkg::Lock::Timeout=300 update -qq >/dev/null 2>&1
    apt-get -o DPkg::Lock::Timeout=300 install -yqq --no-install-recommends \
        iptables iputils-ping iproute2 openssl tar gzip ca-certificates >/dev/null 2>&1
}

# 下载安装脚本 (固定版本) 并核对 SHA256
fetch_main() {
    rm -f "$MAIN_FILE"
    curl -fsSL --retry 5 --retry-delay 3 --connect-timeout 10 --max-time 120 -o "$MAIN_FILE" "$MAIN_URL" \
        || { rm -f "$MAIN_FILE"; fail "下载安装脚本失败：$MAIN_URL"; }
    local got
    got=$(sha256sum "$MAIN_FILE" | cut -d' ' -f1)
    if [ "$got" != "$MAIN_SHA256" ]; then
        rm -f "$MAIN_FILE"
        fail "安装脚本 SHA256 不一致 (实际 $got)，已删除，未执行"
    fi
}

# 把回答喂给安装脚本并运行。安装脚本会优先从终端读输入，所以用 setsid 让它脱离终端，
# 只读这里给的回答。过程输出里有密码，只写进 root 才能读的日志。
run_main() {
    : > "$LOG"; chmod 600 "$LOG"
    local detach=""
    command -v setsid >/dev/null 2>&1 && detach="setsid -w"
    printf '%s\n' "$@" | $detach timeout 900 bash "$MAIN_FILE" >"$LOG" 2>&1
    local rc=$?
    rm -f "$MAIN_FILE"
    return $rc
}

wait_listen() {
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        ss -tln 2>/dev/null | grep -qE "[:.]$1([[:space:]]|\$)" && return 0
        sleep 1
    done
    return 1
}

write_units() {
    cat > /etc/systemd/system/s5-ensure.service <<EOF
[Unit]
Description=SOCKS5/HTTP proxy self-check (public IP, HTTP service)
After=network-online.target

[Service]
Type=oneshot
ExecStart=${ENSURE}
SyslogLevel=notice
LogLevelMax=notice
EOF
    cat > /etc/systemd/system/s5-ensure.timer <<EOF
[Unit]
Description=Run s5-ensure every minute

[Timer]
OnBootSec=20s
OnUnitActiveSec=60s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
    chmod 644 /etc/systemd/system/s5-ensure.service /etc/systemd/system/s5-ensure.timer
    systemctl daemon-reload
}

main() {
    export HOME=/root
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    umask 077

    [ "$(id -u)" -eq 0 ] || fail "需要 root 权限 (在命令里用 sudo bash)"
    command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ] || fail "本脚本需要 systemd"

    local S5_PORT="${1:-8000}" S5_USER="${2:-}" S5_PASS="${3:-}" S5_HTTP="${4:-}" S5_UDP="${5:-40000-40099}"
    local token_re='^[A-Za-z0-9._~-]+$' range_re='^([0-9]{1,5})-([0-9]{1,5})$'

    # ---- 参数检查：安装脚本是问答式的，任何一项不合格都会让后面的回答错位 ----
    is_port "$S5_PORT" || fail "SOCKS5 端口必须是 1024-65535 之间的数字"
    S5_PORT=$((10#$S5_PORT))
    [ -z "$S5_USER" ] || [[ "$S5_USER" =~ $token_re ]] || fail "用户名只能包含字母、数字以及 . _ - ~"
    [ -z "$S5_PASS" ] || [[ "$S5_PASS" =~ $token_re ]] || fail "密码只能包含字母、数字以及 . _ - ~"
    [[ "$S5_UDP" =~ $range_re ]] || fail "UDP 端口范围格式应为 起始-结束，例如 40000-40099"
    local lo=$((10#${BASH_REMATCH[1]})) hi=$((10#${BASH_REMATCH[2]}))
    [ "$lo" -ge 1024 ] && [ "$hi" -le 65535 ] && [ "$hi" -ge "$lo" ] || fail "UDP 端口范围必须在 1024-65535 之间"
    S5_UDP="${lo}-${hi}"
    if [ -n "$S5_HTTP" ]; then
        is_port "$S5_HTTP" || fail "HTTP 端口必须是 1024-65535 之间的数字"
        S5_HTTP=$((10#$S5_HTTP))
        [ "$S5_HTTP" != "$S5_PORT" ] || fail "HTTP 端口不能和 SOCKS5 端口相同"
    fi

    if ! command -v curl >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get -o DPkg::Lock::Timeout=180 update -qq >/dev/null 2>&1
            apt-get -o DPkg::Lock::Timeout=180 install -yqq --no-install-recommends curl ca-certificates >/dev/null 2>&1
        elif command -v dnf >/dev/null 2>&1; then dnf install -y -q curl >/dev/null 2>&1
        elif command -v yum >/dev/null 2>&1; then yum install -y -q curl >/dev/null 2>&1
        fi
    fi
    local c
    for c in curl sha256sum timeout sed grep; do
        command -v "$c" >/dev/null 2>&1 || fail "缺少命令 $c"
    done

    # ---- 1. 三种情况：新版已装 / 旧版脚本装的 (没有 Gost 配置文件) / 还没装 ----
    local rc
    if [ -f "$CONF" ] && [ -x /usr/local/bin/gost ] && [ -f "$YAML" ]; then
        say "检测到已安装，沿用现有的 SOCKS5 端口和账号密码 (要修改请用 sudo s5 选 [5])。"
    elif [ -f "$CONF" ] && [ -x /usr/local/bin/gost ]; then
        # 旧版 s5_secured.sh：Gost v2，密码写在启动命令里，没有 UDP 和 HTTP。
        # 用安装脚本的菜单 [8] 换成新内核并重建服务，端口、账号、密码保持不变。
        local old_port
        old_port=$( . "$CONF" 2>/dev/null; echo "$SOCKS_PORT" )
        is_port "$old_port" || fail "读不到旧版配置里的 SOCKS5 端口；请先执行 sudo s5 选 [9] 卸载，再重新执行本命令"
        say "检测到旧版脚本安装的代理，正在升级 (端口和账号密码保持不变，代理会重启一次)..."
        install_deps
        # 之前执行过本脚本的话定时器已经在跑：升级期间先停掉，免得它中途插手 (后面会重新启用)
        systemctl stop s5-ensure.timer s5-ensure.service >/dev/null 2>&1
        # 旧配置里没有 UDP 范围：补上，让升级后的服务按本次指定的范围开放 UDP
        grep -q '^UDP_PORT_MIN=' "$CONF" 2>/dev/null \
            || printf 'UDP_PORT_MIN=%s\nUDP_PORT_MAX=%s\n' "$lo" "$hi" >> "$CONF"
        fetch_main
        # 菜单选 8 (重新下载内核并重建服务)，再选 10 退出
        run_main 8 10
        rc=$?
        [ -f "$YAML" ] || fail "升级没有完成 (退出码 ${rc})，过程见 ${LOG} (仅 root 可读)"
        wait_listen "$old_port" || fail "升级后 SOCKS5 端口 ${old_port} 没有进入监听状态，过程见 ${LOG}"
        say "升级完成。"
    else
        port_busy "$S5_PORT" && fail "端口 ${S5_PORT} 已被占用"
        install_deps

        local ip
        ip=$(public_ip)
        [ -n "$ip" ] || fail "取不到公网 IPv4 (实例是否有公网 IP？)"

        fetch_main
        # 按安装脚本的提问顺序回答：公网 IP、端口、用户名、密码、UDP 范围、按任意键、菜单选 10 退出
        run_main "$ip" "$S5_PORT" "$S5_USER" "$S5_PASS" "$S5_UDP" "" 10
        rc=$?

        [ -f "$CONF" ] && [ -x /usr/local/bin/gost ] && [ -f "$YAML" ] \
            || fail "安装没有完成 (退出码 ${rc})，过程见 ${LOG} (仅 root 可读)"
        local problem
        problem=$( . "$CONF" 2>/dev/null
                   [ "$SOCKS_PORT" = "$S5_PORT" ] || echo "端口与设定不符"
                   [ -z "$S5_USER" ] || [ "$SOCKS_USER" = "$S5_USER" ] || echo "用户名与设定不符"
                   [ -z "$S5_PASS" ] || [ "$SOCKS_PASS" = "$S5_PASS" ] || echo "密码与设定不符" )
        [ -z "$problem" ] || fail "$(echo "$problem" | head -n 1)，过程见 ${LOG} (仅 root 可读)"
        wait_listen "$S5_PORT" || fail "SOCKS5 端口 ${S5_PORT} 没有进入监听状态，过程见 ${LOG}"
        say "SOCKS5 安装完成。"
    fi

    # ---- 2. HTTP 端口：命令里指定了就用指定的；否则沿用上次的；再否则用 SOCKS5 端口 + 1 ----
    local cur_port prev_http=""
    cur_port=$( . "$CONF" 2>/dev/null; echo "$SOCKS_PORT" )
    is_port "$cur_port" || fail "读不到当前的 SOCKS5 端口"
    [ -f "$EXTRA" ] && prev_http=$( . "$EXTRA" 2>/dev/null; echo "$HTTP_PORT" )
    if [ -z "$S5_HTTP" ]; then
        if is_port "$prev_http"; then
            S5_HTTP="$prev_http"
        elif [ "$cur_port" -lt 65535 ]; then
            S5_HTTP=$((cur_port + 1))
        else
            S5_HTTP=$((cur_port - 1))
        fi
    fi
    [ "$S5_HTTP" != "$cur_port" ] || fail "HTTP 端口不能和 SOCKS5 端口相同"

    # 重新执行本脚本会清掉上一次的失败标记，让 HTTP 再试一次
    printf 'HTTP_PORT=%s\n' "$S5_HTTP" > "$EXTRA"
    chmod 600 "$EXTRA"

    # ---- 3. 安装自检程序与定时器，并立即执行一次 ----
    write_ensure
    write_units
    "$ENSURE" --wait
    systemctl enable --now s5-ensure.timer >/dev/null 2>&1 \
        || say "注意：定时器没有启用成功，公网 IP 变化后需要手动执行 sudo s5-ensure"

    # 连接地址里有密码：只在终端里显示，不写进开机日志
    if [ -t 1 ]; then
        S5_NO_REFRESH=1 "$ENSURE" --show || fail "没能显示连接地址，见上面的提示"
    else
        systemctl is-active -q socks5 || say "注意：代理服务当前没有运行，启动命令：sudo systemctl start socks5"
        grep -q '^- name: http$' "$YAML" 2>/dev/null || say "注意：HTTP 代理没有启用，原因见 sudo s5-ensure --show"
        say "部署完成。查看连接地址：sudo s5-ensure --show"
    fi
}

main "$@"
