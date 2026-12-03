#!/usr/bin/env bash
# =================================================================================
# High-Performance SOCKS5 Proxy Management Matrix (Hardened & Secured Edition)
# =================================================================================
# 项目地址: https://github.com/4kercc/socks5-manager
# 架构规范: 生产级安全加固版，具备极高稳定性、全系统兼容性与极致视觉体验
# 功能说明: 基于 Gost 官方原版构建高性能、高并发、安全可控的 SOCKS5 代理运维管理系统
# 修改说明: 本文件基于原仓库提交 4045e6a 的 s5_secured.sh 修改，改动如下：
#   1. 内核由 Gost v2.11.5 (ginuerzh/gost) 升级为官方 v3.3.3 (go-gost/gost)
#   2. 移除「从原仓库 main 分支在线更新脚本」功能，菜单 [8] 改为重新下载内核并重建服务
#   3. 改用 Gost 配置文件 (/etc/socks5_gost.yaml) 启动，账号密码不再出现在进程命令行；
#      服务以专用低权限账户 (s5gost) 运行
#   4. 开启 SOCKS5 UDP 转发 (ENABLE_UDP)，转发端口固定在一段范围内并自动放行；
#      公网 IP 不在本机网卡上 (NAT 型云主机) 时，向客户端通告公网 IP
#   5. 账号/密码/IP 增加字符校验；重新配置时默认保留当前值；依赖按发行版的包名安装
#   6. 防火墙规则不再重复添加，改端口/卸载时清理旧规则，服务启动时自动恢复 iptables 规则。
#      如需自行管理防火墙 (例如只允许指定来源 IP)，请在 /etc/socks5_gost.conf 中设置
#      FIREWALL_MANAGED="false"，脚本将不再改动任何防火墙规则
# =================================================================================

export TERM=${TERM:-xterm-256color}
export DEBIAN_FRONTEND=noninteractive
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# Gost 内核版本。下方 download_core 中的 SHA256 与此版本一一对应，改版本号必须同时更新哈希。
GOST_VERSION="3.3.3"
# 是否开启 SOCKS5 UDP 转发 (UDP ASSOCIATE)。改为 "false" 则只代理 TCP。
ENABLE_UDP="true"
# UDP 转发端口范围的默认值 (安装时可修改)。客户端的 UDP 数据发往这一段端口，
# 系统防火墙由脚本放行，云厂商安全组需要自行放行。
DEFAULT_UDP_PORT_MIN=40000
DEFAULT_UDP_PORT_MAX=40099
# 字符范围匹配 ([A-Za-z] 等) 固定按 ASCII 处理，避免受系统语言环境影响
export LC_COLLATE=C
CONFIG_FILE="/etc/socks5_gost.conf"
# Gost 自身的配置文件 (由脚本生成)。注意不要命名为 /etc/gost/gost.*，那是 Gost 的默认搜索路径
GOST_CONFIG="/etc/socks5_gost.yaml"
# 运行代理服务的专用低权限账户
SERVICE_USER="s5gost"
# 服务账户的专属目录。Gost 启动时会在 HOME 下保存自动生成的证书，
# 没有可写的 HOME 时每次启动都会记录一条警告
SERVICE_HOME="/var/lib/s5gost"
INSTALLED_SCRIPT="/usr/local/share/socks5_matrix.sh"
SHORTCUT_BIN="/usr/local/bin/S5"
SHORTCUT_LOWER_BIN="/usr/local/bin/s5"
UI_WIDTH=68

ESC=$(printf '\033')
BOLD="${ESC}[1m"
FAINT="${ESC}[2m"
RESET="${ESC}[0m"

COLOR_MAIN="${ESC}[1;38;5;51m"   # 亮青色
COLOR_SEC="${ESC}[1;38;5;141m"  # 亮紫色
COLOR_SUC="${ESC}[1;38;5;46m"   # 亮绿色
COLOR_ERR="${ESC}[1;38;5;196m"  # 亮红色
COLOR_WAR="${ESC}[1;38;5;226m"  # 亮黄色
COLOR_TXT="${ESC}[1;38;5;231m"  # 纯白色
COLOR_DIM="${ESC}[1;38;5;250m"  # 亮灰色
COLOR_INF="${ESC}[1;38;5;39m"   # 亮蓝色

ICON_OK="${COLOR_SUC}✔${RESET}"
ICON_ERR="${COLOR_ERR}✖${RESET}"
ICON_WARN="${COLOR_WAR}⚠${RESET}"
ICON_INFO="${COLOR_INF}ℹ${RESET}"
ICON_STEP="${COLOR_MAIN}⚡${RESET}"
ICON_NOTE="${COLOR_SEC}💡${RESET}"

OS_TYPE=""
UDP_PORT_MIN=""
UDP_PORT_MAX=""
FIREWALL_MANAGED=""
RUN_USER="root"
RUN_GROUP=""
SERVER_IP=""
SOCKS_PORT=""
SOCKS_USER=""
SOCKS_PASS=""

# =================================================================================
# 界面渲染与辅助计算模块
# =================================================================================
get_visual_len() {
    local clean_str
    clean_str=$(echo -e "$1" | sed 's/\x1b\[[0-9;]*m//g')
    local char_len=${#clean_str}
    local byte_len=$(printf "%s" "$clean_str" | wc -c)
    echo $(( (char_len + byte_len) / 2 ))
}

draw_line() {
    local color="${1:-$COLOR_MAIN}"
    echo -e "${color}════════════════════════════════════════════════════════════════════${RESET}"
}

draw_dash() {
    local color="${1:-$COLOR_SEC}"
    echo -e "${color}────────────────────────────────────────────────────────────────────${RESET}"
}

print_center() {
    local text="$1"
    local color="${2:-$COLOR_TXT}"
    local text_len
    text_len=$(get_visual_len "$text")
    local pad=$(( (UI_WIDTH - text_len) / 2 ))
    [ $pad -lt 0 ] && pad=0
    printf "%${pad}s" ""
    echo -e "${color}${text}${RESET}"
}

print_banner() {
    clear
    echo -e "${COLOR_MAIN}${BOLD}"
    echo "  ╔════════════════════════════════════════════════════════════╗"
    echo "  ║                                                           ︎ ║"
    echo "  ║   ███████╗  ██████╗   ██████╗  ██╗  ██╗  ███████╗  ███████ ║"
    echo "  ║   ██╔════╝ ██╔═══██╗ ██╔════╝  ██║ ██╔╝  ██╔════╝  ██╔════ ║"
    echo "  ║   ███████╗ ██║   ██║ ██║       █████╔╝   ███████╗  ███████ ║"
    echo "  ║   ╚════██║ ██║   ██║ ██║       ██╔═██╗   ╚════██║       ██ ║"
    echo "  ║   ███████║ ╚██████╔╝ ╚██████╗  ██║  ██╗  ███████║  ███████ ║"
    echo "  ║                                                          ︎  ║"
    echo "  ╚════════════════════════════════════════════════════════════╝"
    echo -e "${RESET}"
    draw_line "$COLOR_MAIN"
    print_center "PRODUCTION GRADE PROXY MANAGEMENT MATRIX (SECURED)" "$COLOR_INF"
    draw_line "$COLOR_MAIN"
    echo ""
}

print_step() { echo -e "${ICON_STEP} ${COLOR_TXT}$1${RESET}"; }
print_info() { echo -e "   ${ICON_INFO} ${COLOR_TXT}$1${RESET}"; }
print_warn() { echo -e "   ${ICON_WARN} ${COLOR_WAR}$1${RESET}"; }
print_ok()   { echo -e "   ${ICON_OK} ${COLOR_SUC}$1${RESET}"; }
print_err()  { echo -e "   ${ICON_ERR} ${COLOR_ERR}$1${RESET}"; }
print_note() { echo -e "   ${ICON_NOTE} ${COLOR_SEC}[提示]: ${COLOR_TXT}$1${RESET}"; }

# =================================================================================
# 随机安全凭据生成模块
# =================================================================================
generate_random_user() {
    local prefix="usr"
    local rand_suffix
    if command -v openssl >/dev/null 2>&1; then
        rand_suffix=$(openssl rand -hex 3 2>/dev/null)
    elif [ -r /dev/urandom ]; then
        rand_suffix=$(tr -dc 'a-z0-9' < /dev/urandom | head -c 6 2>/dev/null)
    else
        rand_suffix=$((RANDOM % 900000 + 100000))
    fi
    echo "${prefix}_${rand_suffix}"
}

generate_random_pass() {
    local pass=""
    if command -v openssl >/dev/null 2>&1; then
        pass=$(openssl rand -base64 12 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 16)
    fi
    if [ -z "$pass" ] || [ ${#pass} -lt 12 ]; then
        if [ -r /dev/urandom ]; then
            pass=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 16 2>/dev/null)
        else
            pass="Pass_$(date +%s%N | sha256sum | head -c 12)"
        fi
    fi
    echo "$pass"
}

# =================================================================================
# 输入校验与格式化辅助模块
# =================================================================================
is_valid_ipv4() {
    local ip="$1" oct
    local re='^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'
    [[ "$ip" =~ $re ]] || return 1
    local IFS='.'
    for oct in $ip; do
        [ "$((10#$oct))" -le 255 ] || return 1
    done
    return 0
}

# 账号与密码仅允许字母、数字以及 . _ - ~
# (这些字符在配置文件与 socks5:// 链接中都无需转义)
is_safe_token() {
    local re='^[A-Za-z0-9._~-]+$'
    [[ -n "$1" && "$1" =~ $re ]]
}

# IP 地址或域名
is_safe_host() {
    local re='^[A-Za-z0-9.:-]+$'
    [[ -n "$1" && "$1" =~ $re ]]
}

# 解析 "起始端口-结束端口"，成功时写入 UDP_PORT_MIN / UDP_PORT_MAX
parse_udp_range() {
    local lo hi
    local re='^([0-9]{1,5})-([0-9]{1,5})$'
    [[ "$1" =~ $re ]] || return 1
    lo=$((10#${BASH_REMATCH[1]}))
    hi=$((10#${BASH_REMATCH[2]}))
    [ "$lo" -ge 1024 ] && [ "$hi" -le 65535 ] && [ "$hi" -ge "$lo" ] || return 1
    UDP_PORT_MIN=$lo
    UDP_PORT_MAX=$hi
    return 0
}

# 输出 YAML 单引号字符串 (内部的单引号写成两个)
yaml_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

# 判断某个 IPv4 地址是否直接配置在本机网卡上
is_local_ip() {
    command -v ip >/dev/null 2>&1 || return 1
    ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -qxF "$1"
}

# =================================================================================
# 安全本地快捷方式持久化管理 (支持大小写 S5 / s5 自动识别)
# =================================================================================
install_shortcut() {
    mkdir -p /usr/local/bin /usr/local/share 2>/dev/null
    local current_script
    current_script=$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || echo "$0")
    
    # 将脚本固化到 /usr/local/share/socks5_matrix.sh
    if [ -f "$current_script" ] && [ "$current_script" != "$INSTALLED_SCRIPT" ]; then
        cp -f "$current_script" "$INSTALLED_SCRIPT" 2>/dev/null
        chmod 700 "$INSTALLED_SCRIPT" 2>/dev/null
    fi

    cat << 'EOF_S5' > "$SHORTCUT_BIN"
#!/usr/bin/env bash
if [ -f /usr/local/share/socks5_matrix.sh ]; then
    exec bash /usr/local/share/socks5_matrix.sh "$@"
else
    echo -e "\033[31m[✖] 未找到本地控制台程序，请重新安装。\033[0m"
    exit 1
fi
EOF_S5
    chmod 755 "$SHORTCUT_BIN" 2>/dev/null

    # 兼容小写指令 s5
    cp -f "$SHORTCUT_BIN" "$SHORTCUT_LOWER_BIN" 2>/dev/null
    chmod 755 "$SHORTCUT_LOWER_BIN" 2>/dev/null
}

save_config() {
    print_note "正在持久化保存配置参数到本地存储..."
    # 用 %q 写入，任何字符都能被 source 原样读回；umask 保证文件创建时即为仅 root 可读
    (
        umask 077
        {
            printf 'SERVER_IP=%q\n' "$SERVER_IP"
            printf 'SOCKS_PORT=%q\n' "$SOCKS_PORT"
            printf 'SOCKS_USER=%q\n' "$SOCKS_USER"
            printf 'SOCKS_PASS=%q\n' "$SOCKS_PASS"
            printf 'UDP_PORT_MIN=%q\n' "$UDP_PORT_MIN"
            printf 'UDP_PORT_MAX=%q\n' "$UDP_PORT_MAX"
            printf 'FIREWALL_MANAGED=%q\n' "$FIREWALL_MANAGED"
        } > "$CONFIG_FILE"
    )
    chmod 600 "$CONFIG_FILE"
    print_ok "配置已通过严格权限控制持久化保存 [/etc/socks5_gost.conf]"
}

# 补齐旧版本配置文件中没有的键，并纠正无效值
apply_config_defaults() {
    case "$UDP_PORT_MIN" in ''|*[!0-9]*) UDP_PORT_MIN="" ;; esac
    case "$UDP_PORT_MAX" in ''|*[!0-9]*) UDP_PORT_MAX="" ;; esac
    if [ -z "$UDP_PORT_MIN" ] || [ -z "$UDP_PORT_MAX" ] || ! parse_udp_range "${UDP_PORT_MIN}-${UDP_PORT_MAX}"; then
        UDP_PORT_MIN=$DEFAULT_UDP_PORT_MIN
        UDP_PORT_MAX=$DEFAULT_UDP_PORT_MAX
    fi
    # 只有明确写成 "false" 才视为由用户自行管理防火墙
    [ "$FIREWALL_MANAGED" = "false" ] || FIREWALL_MANAGED="true"
}

load_config() {
    if [ -f "$CONFIG_FILE" ]; then
        # 这几个键在旧版本生成的配置文件里不存在，先清空，避免沿用进程中残留的值
        UDP_PORT_MIN=""
        UDP_PORT_MAX=""
        FIREWALL_MANAGED=""
        # shellcheck disable=SC1090
        source "$CONFIG_FILE"
        apply_config_defaults
        return 0
    fi
    return 1
}

# =================================================================================
# 环境检测与依赖组件初始化
# =================================================================================
detect_os() {
    if grep -qi "alpine" /etc/os-release 2>/dev/null; then
        OS_TYPE="alpine"
    elif grep -qiE "debian|ubuntu" /etc/os-release 2>/dev/null; then
        OS_TYPE="debian"
    elif grep -qiE "centos|rhel|fedora|rocky|almalinux" /etc/os-release 2>/dev/null; then
        OS_TYPE="rhel"
    else
        OS_TYPE="generic"
    fi
}

# 命令名 -> 当前发行版中提供该命令的软件包名
pkg_for_cmd() {
    case "${OS_TYPE}:$1" in
        debian:ping)                             echo "iputils-ping" ;;
        alpine:ping|rhel:ping)                   echo "iputils" ;;
        debian:ip|debian:ss|alpine:ip|alpine:ss) echo "iproute2" ;;
        rhel:ip|rhel:ss)                         echo "iproute" ;;
        *:sha256sum|*:mktemp)                    echo "coreutils" ;;
        *)                                       echo "$1" ;;
    esac
}

install_pkg() {
    case "$OS_TYPE" in
        alpine)
            apk add --no-cache "$1" >/dev/null 2>&1 ;;
        debian)
            apt-get install -yqq --no-install-recommends "$1" >/dev/null 2>&1 ;;
        rhel)
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y -q "$1" >/dev/null 2>&1
            else
                yum install -y -q "$1" >/dev/null 2>&1
            fi ;;
        *)
            return 1 ;;
    esac
}

check_environment_and_deps() {
    print_banner
    print_step "[1/5] 正在初始化系统环境与依赖组件"

    detect_os
    print_info "检测到操作系统发行版：${COLOR_TXT}${OS_TYPE}${RESET}"

    local NEED_INSTALL=()
    local cmd pkg
    for cmd in curl iptables gzip tar ping ip ss sha256sum mktemp openssl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            NEED_INSTALL+=("$cmd")
        fi
    done

    if [ ${#NEED_INSTALL[@]} -ne 0 ]; then
        print_note "正在安装缺失的必要组件：[ ${NEED_INSTALL[*]} ]..."
        [ "$OS_TYPE" = "debian" ] && apt-get update -qq >/dev/null 2>&1
        # 逐个安装：命令名先换算成包名，同一个包只装一次，单个失败不影响其它
        local done_pkgs=" "
        for cmd in "${NEED_INSTALL[@]}"; do
            pkg=$(pkg_for_cmd "$cmd")
            case "$done_pkgs" in *" ${pkg} "*) continue ;; esac
            done_pkgs="${done_pkgs}${pkg} "
            if ! install_pkg "$pkg"; then
                print_warn "软件包 ${pkg} 安装失败 (用于提供命令 ${cmd})。"
            fi
        done
    fi

    # 下载与校验内核所必需的命令，缺任何一个都无法继续
    local MISSING=()
    for cmd in curl tar gzip sha256sum mktemp; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            MISSING+=("$cmd")
        fi
    done
    if [ ${#MISSING[@]} -ne 0 ]; then
        print_err "致命错误：缺少必需命令 [ ${MISSING[*]} ]，请手动安装后重试。"
        exit 1
    fi

    if ping -c 1 -W 2 8.8.8.8 >/dev/null 2>&1 || curl -s4m 2 https://8.8.8.8 >/dev/null 2>&1; then
        print_ok "主网络路由检查通过 [8.8.8.8]"
    elif ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || curl -s4m 2 https://1.1.1.1 >/dev/null 2>&1; then
        print_warn "主路由响应稍慢，备用网络路由连通 [1.1.1.1]"
    else
        print_err "致命错误：外网连通性检查失败，请检查 VPS 网络设置。"
        exit 1
    fi
}

# =================================================================================
# 公网 IP 智能探测与参数交互配置模块
# =================================================================================
collect_parameters() {
    print_banner
    print_step "[2/5] 正在配置运行时参数与网络绑定"
    draw_dash "$COLOR_SEC"

    apply_config_defaults

    # 已有安装时以当前配置作为默认值 (直接回车即保留)；首次安装则使用随机值
    local CUR_IP="$SERVER_IP" CUR_PORT="$SOCKS_PORT" CUR_USER="$SOCKS_USER" CUR_PASS="$SOCKS_PASS"
    local DEF_PORT DEF_USER DEF_PASS HINT_PORT HINT_USER HINT_PASS
    local INPUT_IP INPUT_PORT INPUT_USER INPUT_PASS INPUT_RANGE api

    case "$CUR_PORT" in ''|*[!0-9]*) CUR_PORT="" ;; esac
    if [ -n "$CUR_PORT" ]; then
        DEF_PORT="$CUR_PORT";                     HINT_PORT="回车保留当前"
    else
        DEF_PORT=$((RANDOM % 50000 + 10000));     HINT_PORT="回车默认随机"
    fi
    if is_safe_token "$CUR_USER"; then
        DEF_USER="$CUR_USER";                     HINT_USER="回车保留当前"
    else
        DEF_USER=$(generate_random_user);         HINT_USER="回车默认高强度随机"
    fi
    if is_safe_token "$CUR_PASS"; then
        DEF_PASS="$CUR_PASS";                     HINT_PASS="回车保留当前"
    else
        DEF_PASS=$(generate_random_pass);         HINT_PASS="回车默认高强度随机"
    fi

    AUTO_IP=""
    if [ -n "$CUR_IP" ] && is_safe_host "$CUR_IP"; then
        AUTO_IP="$CUR_IP"
    else
        print_info "正在通过官方多源 API 探测公网 IPv4 地址..."
        for api in "https://api.ipify.org" "https://ifconfig.me" "https://ip.sb" "https://icanhazip.com" "https://ipinfo.io/ip"; do
            AUTO_IP=$(curl -4sSL --connect-timeout 2 --max-time 3 "$api" 2>/dev/null | tr -d ' \t\r\n')
            if is_valid_ipv4 "$AUTO_IP"; then
                break
            fi
            # 接口返回的不是 IP (例如错误页面) 时丢弃，不拿来当默认值
            AUTO_IP=""
        done
    fi

    echo ""
    while true; do
        if [ -n "$AUTO_IP" ]; then
            printf "   ${COLOR_INF}🌐 确认公网 IP [默认: ${COLOR_SUC}%s${RESET}${COLOR_INF}]: ${RESET}" "$AUTO_IP"
            read -r INPUT_IP < /dev/tty 2>/dev/null || read -r INPUT_IP
            SERVER_IP=${INPUT_IP:-$AUTO_IP}
        else
            printf "   ${COLOR_INF}🌐 自动探测失败，请输入服务器公网 IP: ${RESET}"
            read -r SERVER_IP < /dev/tty 2>/dev/null || read -r SERVER_IP
        fi
        SERVER_IP=$(echo "$SERVER_IP" | tr -d ' \t\r\n')
        if [ -z "$SERVER_IP" ]; then
            print_warn "公网 IP 不能为空。"
        elif ! is_safe_host "$SERVER_IP"; then
            print_warn "格式无效：请输入 IP 地址或域名。"
        else
            break
        fi
    done
    print_info "已绑定服务器 IP：${COLOR_TXT}${SERVER_IP}${RESET}"

    echo ""
    while true; do
        printf "   ${COLOR_INF}🔌 设置监听端口 [${HINT_PORT}: ${COLOR_SUC}%s${RESET}${COLOR_INF}]: ${RESET}" "$DEF_PORT"
        read -r INPUT_PORT < /dev/tty 2>/dev/null || read -r INPUT_PORT
        SOCKS_PORT=${INPUT_PORT:-$DEF_PORT}
        SOCKS_PORT=$(echo "$SOCKS_PORT" | tr -d ' \t\r\n')

        case "$SOCKS_PORT" in
            ''|*[!0-9]*) print_warn "格式无效：端口必须仅由纯数字组成。" ;;
            *)
                if [ "$SOCKS_PORT" -ge 1024 ] && [ "$SOCKS_PORT" -le 65535 ]; then
                    local port_busy=0
                    # 当前服务自己正在监听的端口不算冲突，允许原样保留
                    if [ "$SOCKS_PORT" != "$CUR_PORT" ]; then
                        command -v ss >/dev/null 2>&1 && ss -tuln 2>/dev/null | grep -qE "[:.]$SOCKS_PORT([[:space:]]|$)" && port_busy=1
                        command -v netstat >/dev/null 2>&1 && netstat -tuln 2>/dev/null | grep -qE "[:.]$SOCKS_PORT([[:space:]]|$)" && port_busy=1
                    fi
                    [ "$port_busy" -eq 1 ] && print_warn "端口冲突：指定端口已被占用，请更换。" || break
                else
                    print_warn "范围错误：端口必须在 1024 到 65535 之间。"
                fi
                ;;
        esac
    done
    print_info "已锁定监听端口：${COLOR_TXT}${SOCKS_PORT}${RESET}"

    echo ""
    while true; do
        printf "   ${COLOR_INF}👤 设置代理用户名 [${HINT_USER}: ${COLOR_SUC}%s${RESET}${COLOR_INF}]: ${RESET}" "$DEF_USER"
        read -r INPUT_USER < /dev/tty 2>/dev/null || read -r INPUT_USER
        SOCKS_USER=${INPUT_USER:-$DEF_USER}
        SOCKS_USER=$(echo "$SOCKS_USER" | tr -d ' \t\r\n')
        if [ -z "$SOCKS_USER" ]; then
            print_warn "用户名不能为空。"
        elif ! is_safe_token "$SOCKS_USER"; then
            print_warn "用户名只能包含字母、数字以及 . _ - ~ 这几个符号。"
        else
            break
        fi
    done
    print_info "已锁定代理用户名：${COLOR_TXT}${SOCKS_USER}${RESET}"

    echo ""
    while true; do
        printf "   ${COLOR_INF}🔑 设置代理密码 [${HINT_PASS}: ${COLOR_SUC}%s${RESET}${COLOR_INF}]: ${RESET}" "$DEF_PASS"
        read -r INPUT_PASS < /dev/tty 2>/dev/null || read -r INPUT_PASS
        SOCKS_PASS=${INPUT_PASS:-$DEF_PASS}
        SOCKS_PASS=$(echo "$SOCKS_PASS" | tr -d ' \t\r\n')
        if [ -z "$SOCKS_PASS" ]; then
            print_warn "密码不能为空。"
        elif ! is_safe_token "$SOCKS_PASS"; then
            print_warn "密码只能包含字母、数字以及 . _ - ~ 这几个符号。"
        else
            break
        fi
    done
    print_info "已锁定代理密码：${COLOR_TXT}${SOCKS_PASS}${RESET}"

    if [ "$ENABLE_UDP" = "true" ]; then
        echo ""
        local DEF_RANGE="${UDP_PORT_MIN}-${UDP_PORT_MAX}"
        while true; do
            printf "   ${COLOR_INF}📡 设置 UDP 转发端口范围 [回车默认: ${COLOR_SUC}%s${RESET}${COLOR_INF}]: ${RESET}" "$DEF_RANGE"
            read -r INPUT_RANGE < /dev/tty 2>/dev/null || read -r INPUT_RANGE
            INPUT_RANGE=$(echo "${INPUT_RANGE:-$DEF_RANGE}" | tr -d ' \t\r\n')
            if parse_udp_range "$INPUT_RANGE"; then
                break
            fi
            print_warn "格式无效：请输入「起始端口-结束端口」，例如 40000-40099，取值 1024 到 65535。"
        done
        print_info "已锁定 UDP 转发端口范围：${COLOR_TXT}${UDP_PORT_MIN}-${UDP_PORT_MAX}${RESET}"
    fi
    echo ""
    save_config
}

# =================================================================================
# 官方原版直连下载与 SHA256 完整性哈希校验模块
# =================================================================================
download_core() {
    print_step "[3/5] 直连 GitHub 官方仓库下载核心并校验完整性"
    
    ARCH=$(uname -m)
    local DL_FILE=""
    local EXPECTED_HASH=""

    case "$ARCH" in
        # 以下 SHA256 取自 go-gost/gost v3.3.3 官方发布页 (checksums.txt 与 GitHub 资产 digest 一致)
        x86_64|amd64)
            DL_FILE="gost_${GOST_VERSION}_linux_amd64.tar.gz"
            EXPECTED_HASH="f4c1255dc892a7014c0ad6e5f1c3573108f7bea4403f04f21873406ab58aa666"
            ;;
        aarch64|arm64)
            DL_FILE="gost_${GOST_VERSION}_linux_arm64.tar.gz"
            EXPECTED_HASH="4c704c92df6eeea8a3b08d0de4fd3c44343095a20136b3b6cf334f98d2f174ab"
            ;;
        armv7l|armv7)
            DL_FILE="gost_${GOST_VERSION}_linux_armv7.tar.gz"
            EXPECTED_HASH="721343061accae0003c380eec61188dda75f5d324ce9ffdd733c4251cb9d2210"
            ;;
        i386|i686)
            DL_FILE="gost_${GOST_VERSION}_linux_386.tar.gz"
            EXPECTED_HASH="e7f6c18813cf6a1be78e563affa5e481622f1bd8d5916f3c15c54fed6b857813"
            ;;
        *)
            print_err "不支持的 CPU 架构：${ARCH}"
            exit 1
            ;;
    esac

    local OFFICIAL_URL="https://github.com/go-gost/gost/releases/download/v${GOST_VERSION}/${DL_FILE}"
    print_info "正在从 GitHub 官方直连下载: ${COLOR_INF}${OFFICIAL_URL}${RESET}"

    # 使用独立的临时目录存放下载包；优先用 /var/tmp (通常在磁盘上)，/tmp 可能位于内存中
    local WORK_DIR
    WORK_DIR=$(mktemp -d /var/tmp/gost_dl.XXXXXX 2>/dev/null || mktemp -d /tmp/gost_dl.XXXXXX 2>/dev/null)
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        print_err "致命错误：无法创建临时目录。"
        exit 1
    fi
    local PKG_FILE="${WORK_DIR}/${DL_FILE}"

    local max_retries=3
    local retry_count=0
    local dl_success=0

    while [ $retry_count -lt $max_retries ]; do
        ((retry_count++))
        # v3 发布包约 17 MB，适当放宽超时
        if curl -fL --progress-bar --connect-timeout 10 --max-time 600 "$OFFICIAL_URL" -o "$PKG_FILE"; then
            if [ -s "$PKG_FILE" ]; then
                dl_success=1
                break
            fi
        fi
        print_warn "GitHub 直连下载第 ${retry_count}/${max_retries} 次失败，2 秒后重试..."
        sleep 2
    done

    if [ "$dl_success" -ne 1 ]; then
        print_err "致命错误：无法连接到 GitHub 官方服务器，请检查服务器网络。"
        rm -rf "$WORK_DIR"
        exit 1
    fi

    # SHA256 完整性哈希校验 (先校验，后解压)
    print_info "正在进行二进制包 SHA256 完整性哈希校验..."
    local ACTUAL_HASH
    ACTUAL_HASH=$(sha256sum "$PKG_FILE" | awk '{print $1}')

    if [ "$ACTUAL_HASH" != "$EXPECTED_HASH" ]; then
        print_err "安全拦截：SHA256 哈希校验失败！"
        print_err "预期哈希: ${EXPECTED_HASH}"
        print_err "实际哈希: ${ACTUAL_HASH}"
        rm -rf "$WORK_DIR"
        exit 1
    fi
    print_ok "SHA256 校验通过！[完整性与安全性验证无误]"

    print_info "正在解压并部署 Gost 二进制文件..."
    # 只提取 gost 这一个文件，直接写到目标目录 (约 50 MB 的解压结果不在临时目录落地)，
    # 再原子替换，旧内核正在运行时也能安全覆盖
    mkdir -p /usr/local/bin 2>/dev/null
    if ! tar -xzOf "$PKG_FILE" gost > /usr/local/bin/gost.new 2>/dev/null || [ ! -s /usr/local/bin/gost.new ]; then
        print_err "致命错误：解压失败，压缩包内未找到 gost 二进制文件，或无法写入 /usr/local/bin。"
        rm -f /usr/local/bin/gost.new
        rm -rf "$WORK_DIR"
        exit 1
    fi
    chmod 755 /usr/local/bin/gost.new
    mv -f /usr/local/bin/gost.new /usr/local/bin/gost
    rm -rf "$WORK_DIR"
    print_ok "Gost v${GOST_VERSION} 官方核心代理引擎部署成功 [/usr/local/bin/gost]"
    echo ""
}

# =================================================================================
# 系统服务守护进程配置模块 (Systemd / OpenRC)
# =================================================================================
# 创建专用的低权限服务账户；创建失败时回退为以 root 运行
ensure_service_user() {
    RUN_USER="root"
    RUN_GROUP=""
    if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
        if command -v useradd >/dev/null 2>&1; then
            useradd --system --user-group --no-create-home --home-dir "$SERVICE_HOME" --shell /usr/sbin/nologin "$SERVICE_USER" >/dev/null 2>&1
        elif command -v adduser >/dev/null 2>&1; then
            # Alpine / BusyBox
            addgroup -S "$SERVICE_USER" >/dev/null 2>&1
            adduser -S -D -H -h "$SERVICE_HOME" -s /sbin/nologin -G "$SERVICE_USER" "$SERVICE_USER" >/dev/null 2>&1
        fi
    elif command -v usermod >/dev/null 2>&1; then
        # 旧版本创建的账户 HOME 指向不存在的目录，这里改到专属目录
        if [ "$(getent passwd "$SERVICE_USER" 2>/dev/null | cut -d: -f6)" != "$SERVICE_HOME" ]; then
            usermod -d "$SERVICE_HOME" "$SERVICE_USER" >/dev/null 2>&1 || true
        fi
    fi
    if id -u "$SERVICE_USER" >/dev/null 2>&1; then
        RUN_GROUP=$(id -gn "$SERVICE_USER" 2>/dev/null)
        [ -n "$RUN_GROUP" ] && RUN_USER="$SERVICE_USER"
    fi
    if [ "$RUN_USER" = "root" ]; then
        RUN_GROUP=""
        print_warn "无法创建专用服务账户 [${SERVICE_USER}]，代理服务将以 root 身份运行。"
    fi
    # 专属目录仅服务账户可访问
    mkdir -p "$SERVICE_HOME" 2>/dev/null
    chown "${RUN_USER}:${RUN_GROUP:-root}" "$SERVICE_HOME" 2>/dev/null
    chmod 700 "$SERVICE_HOME" 2>/dev/null
}

# 生成 Gost 配置文件。参数 $1 为服务账户所在的组；为空表示服务以 root 运行。
# 先写临时文件并设好权限，再原子替换，文件任何时刻都不会对其他用户可读。
write_gost_config() {
    local run_group="$1"
    local tmp="${GOST_CONFIG}.tmp"
    rm -f "$tmp"
    (
        umask 077
        {
            printf '%s\n' "# 由 SOCKS5 管理脚本自动生成；重新配置时会被覆盖，请勿手动修改"
            printf '%s\n' "services:"
            printf '%s\n' "- name: socks5"
            printf '%s\n' "  addr: $(yaml_quote ":${SOCKS_PORT}")"
            printf '%s\n' "  handler:"
            printf '%s\n' "    type: socks5"
            printf '%s\n' "    auth:"
            printf '%s\n' "      username: $(yaml_quote "$SOCKS_USER")"
            printf '%s\n' "      password: $(yaml_quote "$SOCKS_PASS")"
            if [ "$ENABLE_UDP" = "true" ]; then
                printf '%s\n' "    metadata:"
                printf '%s\n' "      udp: true"
                # UDP 转发端口固定在这一段，防火墙/安全组只需放行这一段
                printf '%s\n' "      udp.minPort: ${UDP_PORT_MIN}"
                printf '%s\n' "      udp.maxPort: ${UDP_PORT_MAX}"
                # 公网 IP 不在本机网卡上 (NAT 型云主机) 时，Gost 默认会把内网 IP 告诉客户端，
                # 这里显式指定公网 IP。公网 IP 就在网卡上时不需要设置。
                if is_valid_ipv4 "$SERVER_IP" && ! is_local_ip "$SERVER_IP"; then
                    printf '%s\n' "      publicAddr: $(yaml_quote "$SERVER_IP")"
                fi
            fi
            printf '%s\n' "  listener:"
            printf '%s\n' "    type: tcp"
        } > "$tmp"
    ) || return 1
    [ -s "$tmp" ] || return 1
    if [ -n "$run_group" ]; then
        if ! chown "root:${run_group}" "$tmp" 2>/dev/null || ! chmod 640 "$tmp"; then
            rm -f "$tmp"
            return 1
        fi
    else
        chmod 600 "$tmp"
    fi
    mv -f "$tmp" "$GOST_CONFIG"
}

# 等待代理端口进入监听状态 (最多约 6 秒)。没有 ss/netstat 时无法判断，直接视为通过。
wait_for_listen() {
    local i
    if ! command -v ss >/dev/null 2>&1 && ! command -v netstat >/dev/null 2>&1; then
        return 0
    fi
    for i in 1 2 3 4 5 6; do
        if command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE "[:.]$SOCKS_PORT([[:space:]]|$)"; then
            return 0
        fi
        if command -v netstat >/dev/null 2>&1 && netstat -tln 2>/dev/null | grep -qE "[:.]$SOCKS_PORT([[:space:]]|$)"; then
            return 0
        fi
        sleep 1
    done
    return 1
}

setup_daemon() {
    print_step "[4/5] 正在配置系统服务守护进程与开机自启策略"

    ensure_service_user
    if ! write_gost_config "$RUN_GROUP"; then
        print_err "致命错误：无法写入 Gost 配置文件 [${GOST_CONFIG}]。"
        exit 1
    fi
    print_ok "Gost 配置文件已生成 [${GOST_CONFIG}]，账号密码不再出现在进程命令行中"

    local bash_bin
    bash_bin=$(command -v bash 2>/dev/null)
    [ -n "$bash_bin" ] || bash_bin="/bin/bash"
    # 重建服务时保留用户用菜单 [4] 关闭的开机自启状态
    local keep_disabled=0

    if command -v systemctl >/dev/null 2>&1 && systemctl list-units >/dev/null 2>&1; then
        if [ -f /etc/systemd/system/socks5.service ] && ! systemctl is-enabled socks5 >/dev/null 2>&1; then
            keep_disabled=1
        fi
        # ExecStartPre 以 root 身份 (+) 在每次启动前恢复 iptables 放行规则，失败不影响启动 (-)
        cat << EOF > /etc/systemd/system/socks5.service
[Unit]
Description=Gost Socks5 Proxy Service (Secured Matrix)
After=network.target
Wants=network.target

[Service]
Type=simple
User=${RUN_USER}
Group=${RUN_GROUP:-root}
Environment=HOME=${SERVICE_HOME}
LimitNOFILE=1048576
ExecStartPre=-+${bash_bin} ${INSTALLED_SCRIPT} --apply-firewall
ExecStart=/usr/local/bin/gost -C ${GOST_CONFIG}
Restart=always
RestartSec=3s
NoNewPrivileges=yes
ProtectSystem=full
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
        chmod 644 /etc/systemd/system/socks5.service
        systemctl daemon-reload
        [ "$keep_disabled" -eq 1 ] || systemctl enable socks5 >/dev/null 2>&1
        systemctl restart socks5
        print_ok "Systemd 服务守护进程成功加载并启动！[运行身份: ${RUN_USER}]"

    elif command -v openrc-run >/dev/null 2>&1 || command -v rc-service >/dev/null 2>&1; then
        if [ -f /etc/init.d/socks5 ] && ! rc-update show default 2>/dev/null | grep -q "socks5"; then
            keep_disabled=1
        fi
        cat << EOF > /etc/init.d/socks5
#!/sbin/openrc-run
name="socks5"
description="Gost Socks5 Proxy Service"
command="/usr/local/bin/gost"
command_args="-C ${GOST_CONFIG}"
command_user="${RUN_USER}:${RUN_GROUP:-root}"
command_background="yes"
pidfile="/run/socks5.pid"
export HOME="${SERVICE_HOME}"
depend() {
    need net
}
start_pre() {
    ${bash_bin} ${INSTALLED_SCRIPT} --apply-firewall >/dev/null 2>&1 || true
}
EOF
        chmod 755 /etc/init.d/socks5
        [ "$keep_disabled" -eq 1 ] || rc-update add socks5 default >/dev/null 2>&1 || true
        rc-service socks5 restart >/dev/null 2>&1
        print_ok "OpenRC 原生服务守护进程部署成功！[运行身份: ${RUN_USER}]"
    else
        killall -9 gost >/dev/null 2>&1 || true
        nohup /usr/local/bin/gost -C "$GOST_CONFIG" >/dev/null 2>&1 &
        print_warn "后台常驻模式已启动 (无服务管理器，以 root 身份运行，重启后不会自动恢复)。"
    fi

    if wait_for_listen; then
        print_ok "端口监听检查通过 [TCP ${SOCKS_PORT}]"
    else
        print_err "服务已启动，但未检测到端口 ${SOCKS_PORT} 进入监听状态，请用菜单 [6] 查看运行日志。"
    fi
    echo ""
}

# =================================================================================
# 防火墙端口放行与配置模块
# =================================================================================
# 幂等地添加一条 iptables 放行规则 ($1 协议, $2 端口或 起始:结束)
fw_iptables_add() {
    iptables -C INPUT -p "$1" --dport "$2" -j ACCEPT 2>/dev/null \
        || iptables -I INPUT -p "$1" --dport "$2" -j ACCEPT 2>/dev/null \
        || true
}

# 删除某条 iptables 放行规则的所有重复副本
fw_iptables_del() {
    local n=0
    while [ "$n" -lt 50 ] && iptables -C INPUT -p "$1" --dport "$2" -j ACCEPT 2>/dev/null; do
        iptables -D INPUT -p "$1" --dport "$2" -j ACCEPT 2>/dev/null || break
        n=$((n + 1))
    done
}

# 按已保存的配置放行 iptables 规则。可重复执行；安装流程与服务启动前 (--apply-firewall) 都会调用。
apply_iptables_rules() {
    [ "$FIREWALL_MANAGED" = "true" ] || return 0
    command -v iptables >/dev/null 2>&1 || return 0
    [ -n "$SOCKS_PORT" ] || return 0
    fw_iptables_add tcp "$SOCKS_PORT"
    if [ "$ENABLE_UDP" = "true" ]; then
        fw_iptables_add udp "${UDP_PORT_MIN}:${UDP_PORT_MAX}"
    fi
    return 0
}

# 清理某组端口对应的放行规则 ($1 代理端口, $2/$3 UDP 转发端口范围)
remove_firewall_rules() {
    local port="$1" umin="$2" umax="$3"
    [ -n "$port" ] || return 0
    if command -v iptables >/dev/null 2>&1; then
        fw_iptables_del tcp "$port"
        # 旧版本脚本曾放行过与代理端口同号的 UDP 端口
        fw_iptables_del udp "$port"
        if [ -n "$umin" ] && [ -n "$umax" ]; then
            fw_iptables_del udp "${umin}:${umax}"
        fi
    fi
    if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "active"; then
        ufw delete allow "$port"/tcp >/dev/null 2>&1 || true
        ufw delete allow "$port"/udp >/dev/null 2>&1 || true
        if [ -n "$umin" ] && [ -n "$umax" ]; then
            ufw delete allow "${umin}:${umax}"/udp >/dev/null 2>&1 || true
        fi
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        firewall-cmd --zone=public --remove-port="${port}"/tcp --permanent >/dev/null 2>&1 || true
        firewall-cmd --zone=public --remove-port="${port}"/udp --permanent >/dev/null 2>&1 || true
        if [ -n "$umin" ] && [ -n "$umax" ]; then
            firewall-cmd --zone=public --remove-port="${umin}-${umax}"/udp --permanent >/dev/null 2>&1 || true
        fi
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi
    return 0
}

configure_firewall() {
    print_step "[5/5] 正在配置系统防火墙规则与端口放行"
    if [ "$FIREWALL_MANAGED" != "true" ]; then
        print_warn "已设置 FIREWALL_MANAGED=\"false\"，脚本不改动防火墙，请自行放行端口。"
    else
        apply_iptables_rules
        if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "active"; then
            ufw allow "$SOCKS_PORT"/tcp >/dev/null 2>&1 || true
            if [ "$ENABLE_UDP" = "true" ]; then
                ufw allow "${UDP_PORT_MIN}:${UDP_PORT_MAX}"/udp >/dev/null 2>&1 || true
            fi
        fi
        if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
            firewall-cmd --zone=public --add-port="${SOCKS_PORT}"/tcp --permanent >/dev/null 2>&1 || true
            if [ "$ENABLE_UDP" = "true" ]; then
                firewall-cmd --zone=public --add-port="${UDP_PORT_MIN}-${UDP_PORT_MAX}"/udp --permanent >/dev/null 2>&1 || true
            fi
            firewall-cmd --reload >/dev/null 2>&1 || true
        fi
        if [ "$ENABLE_UDP" = "true" ]; then
            print_ok "防火墙端口规则配置成功 [TCP ${SOCKS_PORT} / UDP ${UDP_PORT_MIN}-${UDP_PORT_MAX}]"
        else
            print_ok "防火墙端口规则配置成功 [端口: ${SOCKS_PORT}]"
        fi
        print_note "如需只允许指定来源 IP，请在 ${CONFIG_FILE} 中设置 FIREWALL_MANAGED=\"false\" 后自行配置。"
    fi
    if [ "$ENABLE_UDP" = "true" ]; then
        print_note "云服务器还需在安全组放行 TCP ${SOCKS_PORT} 与 UDP ${UDP_PORT_MIN}-${UDP_PORT_MAX}。"
    fi
    echo ""
    draw_line "$COLOR_MAIN"
    print_ok "全套 SOCKS5 代理服务已成功部署并加固！"
    sleep 1.5
}

# =================================================================================
# 状态查询与控制模块
# =================================================================================
get_service_status() {
    load_config >/dev/null 2>&1
    local is_running=0
    
    if [ -n "$SOCKS_PORT" ]; then
        if command -v ss >/dev/null 2>&1 && ss -tuln 2>/dev/null | grep -qE "[:.]$SOCKS_PORT([[:space:]]|$)"; then
            is_running=1
        elif command -v netstat >/dev/null 2>&1 && netstat -tuln 2>/dev/null | grep -qE "[:.]$SOCKS_PORT([[:space:]]|$)"; then
            is_running=1
        fi
    fi
    
    if [ "$is_running" -eq 0 ]; then
        if pgrep -f "gost -C $GOST_CONFIG" >/dev/null 2>&1 || pgrep -x "gost" >/dev/null 2>&1; then
            is_running=1
        fi
    fi

    if [ "$is_running" -eq 1 ]; then
        echo -e "${COLOR_SUC}🟢 运行中 (在线)${RESET}"
    else
        echo -e "${COLOR_ERR}🔴 已停止 (离线)${RESET}"
    fi
}

get_autostart_status() {
    if command -v systemctl >/dev/null 2>&1 && systemctl list-units >/dev/null 2>&1; then
        if systemctl is-enabled socks5 >/dev/null 2>&1; then
            echo -e "${COLOR_SUC}已启用 (Enabled)${RESET}"
        else
            echo -e "${COLOR_ERR}已禁用 (Disabled)${RESET}"
        fi
    elif command -v rc-status >/dev/null 2>&1; then
        if rc-update show default 2>/dev/null | grep -q "socks5"; then
            echo -e "${COLOR_SUC}已启用 (Enabled)${RESET}"
        else
            echo -e "${COLOR_ERR}已禁用 (Disabled)${RESET}"
        fi
    else
        echo -e "${COLOR_WAR}未托管 (Manual)${RESET}"
    fi
}

restart_service() {
    print_banner
    print_center "===== 🔄 重启 SOCKS5 代理服务 =====" "$COLOR_SEC"
    echo ""
    load_config
    if command -v systemctl >/dev/null 2>&1 && systemctl list-units >/dev/null 2>&1; then
        systemctl restart socks5
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service socks5 restart
    else
        killall -9 gost >/dev/null 2>&1 || true
        nohup /usr/local/bin/gost -C "$GOST_CONFIG" >/dev/null 2>&1 &
    fi
    sleep 1
    print_ok "SOCKS5 服务已完成平滑重启！"
    sleep 1.2
}

stop_service() {
    print_banner
    print_center "===== ⏹️ 停止 SOCKS5 代理服务 =====" "$COLOR_ERR"
    echo ""
    if command -v systemctl >/dev/null 2>&1 && systemctl list-units >/dev/null 2>&1; then
        systemctl stop socks5
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service socks5 stop
    else
        killall -9 gost >/dev/null 2>&1 || true
    fi
    sleep 1
    print_ok "SOCKS5 服务已停止。"
    sleep 1.2
}

toggle_autostart() {
    print_banner
    print_center "===== ⚙️ 切换开机自启动策略 =====" "$COLOR_SEC"
    echo ""
    if command -v systemctl >/dev/null 2>&1 && systemctl list-units >/dev/null 2>&1; then
        if systemctl is-enabled socks5 >/dev/null 2>&1; then
            systemctl disable socks5
            print_warn "开机自启已禁用。"
        else
            systemctl enable socks5
            print_ok "开机自启已启用。"
        fi
    elif command -v rc-update >/dev/null 2>&1; then
        if rc-update show default 2>/dev/null | grep -q "socks5"; then
            rc-update del socks5 default
            print_warn "开机自启已禁用。"
        else
            rc-update add socks5 default
            print_ok "开机自启已启用。"
        fi
    else
        print_warn "当前环境不支持自动化服务注册管理器。"
    fi
    sleep 1.5
}

show_credentials() {
    print_banner
    load_config
    print_center "===== 📋 SOCKS5 代理连接凭证与配置信息 =====" "$COLOR_SEC"
    echo ""
    echo -e "   ${COLOR_INF}🌐 服务器公网 IP :${RESET} ${COLOR_TXT}${SERVER_IP}${RESET}"
    echo -e "   ${COLOR_INF}🔌 代理监听端口 :${RESET} ${COLOR_SUC}${SOCKS_PORT}${RESET}"
    echo -e "   ${COLOR_INF}👤 代理认证账号 :${RESET} ${COLOR_TXT}${SOCKS_USER}${RESET}"
    echo -e "   ${COLOR_INF}🔑 代理认证密码 :${RESET} ${COLOR_TXT}${SOCKS_PASS}${RESET}"
    if [ "$ENABLE_UDP" = "true" ]; then
        echo -e "   ${COLOR_INF}📡 UDP 转发端口 :${RESET} ${COLOR_TXT}${UDP_PORT_MIN}-${UDP_PORT_MAX}${RESET} ${COLOR_DIM}(已开启，安全组需放行此范围的 UDP)${RESET}"
    fi
    echo ""
    draw_dash "$COLOR_SEC"
    echo -e "   ${COLOR_INF}🔗 标准 SOCKS5 链接 :${RESET}"
    echo -e "   ${COLOR_WAR}socks5://${SOCKS_USER}:${SOCKS_PASS}@${SERVER_IP}:${SOCKS_PORT}${RESET}"
    echo ""
    echo -e "   ${COLOR_INF}💻 TG / 客户端快速代理格式 :${RESET}"
    echo -e "   ${COLOR_TXT}IP: ${SERVER_IP} | 端口: ${SOCKS_PORT} | 用户: ${SOCKS_USER} | 密码: ${SOCKS_PASS}${RESET}"
    draw_dash "$COLOR_SEC"
    printf "\n   ${COLOR_SEC}👉 按任意键返回主控制面板...${RESET}"
    read -n 1 -s -r < /dev/tty 2>/dev/null || read -n 1 -s -r
}

view_logs() {
    print_banner
    print_center "===== 📜 SOCKS5 运行日志查看 =====" "$COLOR_SEC"
    echo ""
    if command -v journalctl >/dev/null 2>&1 && systemctl list-units >/dev/null 2>&1; then
        journalctl -u socks5 -n 25 --no-pager 2>/dev/null || echo "暂无可用的 systemd 日志记录。"
    else
        echo "当前活跃的 gost 进程："
        ps aux | grep gost | grep -v grep || echo "未检测到活跃的 gost 进程。"
    fi
    echo ""
    draw_dash "$COLOR_SEC"
    printf "\n   ${COLOR_SEC}👉 按任意键返回主控制面板...${RESET}"
    read -n 1 -s -r < /dev/tty 2>/dev/null || read -n 1 -s -r
}

test_port() {
    print_banner
    load_config
    print_note "正在执行本地端口连通性与代理隧道诊断..."
    echo ""
    if command -v nc >/dev/null 2>&1; then
        nc -zv 127.0.0.1 "$SOCKS_PORT" 2>&1 && print_ok "本地环回端口检查通过。" || print_err "本地环回端口检查失败。"
    elif command -v curl >/dev/null 2>&1; then
        curl -s --socks5 "${SOCKS_USER}:${SOCKS_PASS}@127.0.0.1:${SOCKS_PORT}" https://api.ipify.org -m 5 && print_ok "SOCKS5 代理隧道通信测试成功！" || print_err "代理隧道通信测试失败。"
    else
        print_warn "未检测到诊断工具 (nc/curl)，已跳过测试。"
    fi
    echo ""
    draw_dash "$COLOR_SEC"
    printf "\n   ${COLOR_SEC}👉 按任意键返回主控制面板...${RESET}"
    read -n 1 -s -r < /dev/tty 2>/dev/null || read -n 1 -s -r
}

upgrade_core() {
    print_banner
    print_center "===== 🔄 重新下载并校验 Gost 内核 =====" "$COLOR_SEC"
    echo ""
    load_config
    if [ -x /usr/local/bin/gost ]; then
        print_info "当前内核版本: ${COLOR_TXT}$(/usr/local/bin/gost -V 2>&1 | head -n 1)${RESET}"
    fi
    print_info "目标内核版本: ${COLOR_TXT}Gost v${GOST_VERSION} (脚本内固定版本与哈希)${RESET}"
    echo ""
    # 校验失败时 download_core 会直接退出，原有内核保持不变
    download_core
    # 按当前保存的参数重新生成 Gost 配置与服务定义并重启。
    # 旧版本脚本装出来的服务 (密码写在启动命令里、没有 UDP 设置) 也借此迁移到新的启动方式，
    # 端口、账号、密码保持不变。
    save_config
    setup_daemon
    if [ "$FIREWALL_MANAGED" = "true" ]; then
        # 先清掉旧版本可能重复添加的规则，再按当前配置放行
        remove_firewall_rules "$SOCKS_PORT" "$UDP_PORT_MIN" "$UDP_PORT_MAX"
    fi
    configure_firewall
}

reconfigure() {
    load_config
    # 记下修改前的端口，用于清理旧的防火墙规则
    local OLD_PORT="$SOCKS_PORT" OLD_UDP_MIN="$UDP_PORT_MIN" OLD_UDP_MAX="$UDP_PORT_MAX"
    collect_parameters
    if [ "$FIREWALL_MANAGED" = "true" ]; then
        remove_firewall_rules "$OLD_PORT" "$OLD_UDP_MIN" "$OLD_UDP_MAX"
    fi
    # 内核已存在时不重复下载；需要更换内核请用菜单 [8]
    [ -x /usr/local/bin/gost ] || download_core
    setup_daemon
    configure_firewall
    show_credentials
}

uninstall_socks5() {
    print_banner
    print_center "===== 🗑️ 彻底卸载 SOCKS5 服务 =====" "$COLOR_ERR"
    echo ""
    print_warn "警告：此操作将终止代理服务并彻底清理相关配置与二进制程序！"
    echo ""
    read -p "   ${ICON_STEP} 确认执行彻底卸载? [y/N]: " confirm_rm </dev/tty
    if [[ "${confirm_rm,,}" == "y" ]]; then
        print_step "正在清理系统服务与配置文件..."
        load_config
        stop_service
        if [ "$FIREWALL_MANAGED" = "true" ]; then
            remove_firewall_rules "$SOCKS_PORT" "$UDP_PORT_MIN" "$UDP_PORT_MAX"
        fi
        command -v systemctl >/dev/null 2>&1 && systemctl list-units >/dev/null 2>&1 && { 
            systemctl disable socks5 >/dev/null 2>&1
            rm -f /etc/systemd/system/socks5.service
            systemctl daemon-reload
        }
        command -v rc-service >/dev/null 2>&1 && { 
            rc-update del socks5 default >/dev/null 2>&1
            rm -f /etc/init.d/socks5
        }
        rm -f /usr/local/bin/gost "$SHORTCUT_BIN" "$SHORTCUT_LOWER_BIN" "$INSTALLED_SCRIPT" "$CONFIG_FILE" "$GOST_CONFIG"
        # 删除安装时创建的专用服务账户
        if id -u "$SERVICE_USER" >/dev/null 2>&1; then
            userdel "$SERVICE_USER" >/dev/null 2>&1 || deluser "$SERVICE_USER" >/dev/null 2>&1 || true
        fi
        # 删除服务账户的专属目录 (路径为脚本内的固定值)
        if [ "$SERVICE_HOME" = "/var/lib/s5gost" ]; then
            rm -rf "$SERVICE_HOME"
        fi
        print_ok "SOCKS5 代理系统已彻底清理并恢复！"
        exit 0
    else
        print_info "已取消卸载，返回主菜单。"
        sleep 1.2
    fi
}

# =================================================================================
# 主控制面板 UI 交互循环引擎
# =================================================================================
menu_ui() {
    while true; do
        load_config
        print_banner
        echo -e "  ${COLOR_SEC}┌────────────────────────────────────────────────────────────┐${RESET}"
        echo -e "  ${COLOR_SEC}│${RESET}  ${ICON_NOTE} ${COLOR_TXT}快捷提示:${RESET} 在终端输入 ${COLOR_SUC}s5${RESET} 或 ${COLOR_SUC}S5${RESET} 即可随时打开控制台        ${COLOR_SEC}│${RESET}"
        echo -e "  ${COLOR_SEC}└────────────────────────────────────────────────────────────┘${RESET}"
        echo ""
        echo -e "   📡 服务运行状态  : $(get_service_status)"
        echo -e "   🚀 开机自启策略  : $(get_autostart_status)"
        if [ ! -f "$GOST_CONFIG" ]; then
            print_warn "检测到由旧版脚本安装的服务，请选择 [8] 升级内核并重建服务 (参数保持不变)。"
        fi
        draw_dash "$COLOR_SEC"
        echo -e "  ${COLOR_MAIN} [1]${RESET} ${COLOR_TXT} 查看连接凭证与链接信息 ${COLOR_DIM}(展示IP/端口/密码/Socks5链接)${RESET}"
        echo -e "  ${COLOR_MAIN} [2]${RESET} ${COLOR_TXT} 启动 / 平滑重启代理服务 ${COLOR_DIM}(平滑重载配置并刷新守护进程)${RESET}"
        echo -e "  ${COLOR_MAIN} [3]${RESET} ${COLOR_TXT} 停止 / 安全终止代理服务 ${COLOR_DIM}(安全停止后台常驻代理守护进程)${RESET}"
        echo -e "  ${COLOR_MAIN} [4]${RESET} ${COLOR_TXT} 切换系统开机自启策略   ${COLOR_DIM}(开启或关闭系统开机自动运行)${RESET}"
        echo -e "  ${COLOR_MAIN} [5]${RESET} ${COLOR_TXT} 重新配置参数并重新部署 ${COLOR_DIM}(修改端口/账号密码并重新启动)${RESET}"
        echo -e "  ${COLOR_MAIN} [6]${RESET} ${COLOR_TXT} 查看系统运行日志与诊断 ${COLOR_DIM}(调取Systemd/进程运行日志)${RESET}"
        echo -e "  ${COLOR_MAIN} [7]${RESET} ${COLOR_TXT} 执行本地端口与隧道测试 ${COLOR_DIM}(测试Socks5代理通道连通性)${RESET}"
        echo -e "  ${COLOR_MAIN} [8]${RESET} ${COLOR_TXT} 重新下载内核并重建服务 ${COLOR_DIM}(官方 Gost v${GOST_VERSION}，保留现有参数)${RESET}"
        echo -e "  ${COLOR_MAIN} [9]${RESET} ${COLOR_TXT} 完全卸载并清理系统环境 ${COLOR_DIM}(删除二进制文件与服务配置)${RESET}"
        echo -e "  ${COLOR_ERR} [10]${RESET}${COLOR_ERR} 退出控制面板并返回 Shell ${COLOR_DIM}(保持后台代理服务正常运行)${RESET}"
        draw_line "$COLOR_MAIN"
        echo ""
        printf "  ${COLOR_INF}⚡ 请输入你的选择 [1-10]: ${RESET}"
        read -r CHOICE < /dev/tty 2>/dev/null || read -r CHOICE
        case "$CHOICE" in
            1) show_credentials ;;
            2) restart_service ;;
            3) stop_service ;;
            4) toggle_autostart ;;
            5) reconfigure ;;
            6) view_logs ;;
            7) test_port ;;
            8) upgrade_core ;;
            9) uninstall_socks5 ;;
            10) 
                print_ok "感谢使用 SOCKS5 Matrix 安全控制面板，再会！"
                exit 0 
                ;;
            *)
                print_err "无效的选项，请重新输入数字 [1-10]。"
                sleep 1.2
                ;;
        esac
    done
}

# =================================================================================
# 程序全局执行入口
# =================================================================================
main() {
    # 非交互入口：服务启动前由 systemd / OpenRC 调用，按已保存的配置恢复 iptables 放行规则
    if [ "$1" = "--apply-firewall" ]; then
        load_config && apply_iptables_rules
        exit 0
    fi

    [ "$(id -u)" -ne 0 ] && { print_err "权限拒绝：必须使用 Root 权限，请通过 sudo -i 运行。"; exit 1; }

    install_shortcut
    detect_os
    if [ -f "$CONFIG_FILE" ] && [ -f "/usr/local/bin/gost" ]; then
        menu_ui
    else
        check_environment_and_deps
        # 上次安装中断时留下的配置，作为本次的默认值
        load_config >/dev/null 2>&1
        collect_parameters
        download_core
        setup_daemon
        configure_firewall
        show_credentials
        menu_ui
    fi
}

main "$@"
