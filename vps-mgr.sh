#!/bin/bash
# ==============================================================================
# Server & VPS Manager (统一版)
# https://github.com/Bud668/vps-mgr
# ==============================================================================

set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"
export DEBIAN_FRONTEND=noninteractive

# ── 手动配置区（升级时只改这里）──────────────────────────────────
readonly SNELL_VERSION_OVERRIDE="v5.0.1"
readonly SNELL_BETA_VERSION="v6.0.0"


# ==============================================================================
# SECTION 1: 全局常量
# ==============================================================================

readonly SCRIPT_VERSION="2.0.7"
readonly SELF_REPO="Bud668/vps-mgr"
readonly TZ_DEFAULT="Asia/Shanghai"
readonly WORK_DIR="/opt/proxy-manager"
readonly SELF_AUTOUPDATE_FLAG="$WORK_DIR/self-autoupdate.enabled"
readonly CACHE_FILE="$WORK_DIR/server_info.cache"
readonly CACHE_TTL=86400
readonly LOCK_FILE="/run/server-manager.lock"
readonly UPDATE_CHECK_CACHE="$WORK_DIR/update_check.cache"
readonly UPDATE_CHECK_INTERVAL=86400
# 入站监听口自动分配段（55000-65535）。与出站临时端口段（sysctl ip_local_port_range
# = 10000 54999）刻意错开，避免监听口与内核出站源端口在同一台机上撞号（bind 竞态）。
readonly RAND_PORT_MIN=55000
readonly RAND_PORT_MAX=65535
readonly ULIMIT_NOFILE=51200

# 变量初始化
SERVER_IP="127.0.0.1"
SERVER_COUNTRY_CODE="UN"
SERVER_COUNTRY_NAME="Unknown"
SERVER_CITY="Unknown"
_G_BBR_VER=""


# Snell/Realm 服务路径（SS/SOCKS5/Hy2 见 sing-box 区块 SBX_*）
readonly SNELL_USER="snellproxy"
readonly SNELL_BIN="/usr/local/bin/snell-server"
readonly SNELL_CONFIG_DIR="/etc/snell"
readonly SNELL_SERVICE_FILE="/etc/systemd/system/snell@.service"
# 优先读取程序 --version，安装记录仅供旧版本兼容。
readonly SNELL_VERSION_FILE="/etc/snell/.version"
# Snell 无 GitHub 仓库，版本从 Surge 官方 KB 页面抓取
readonly SNELL_KB_URL="https://kb.nssurge.com/surge-knowledge-base/release-notes/snell"

# Realm 相关
readonly REALM_USER="realmproxy"
readonly REALM_BIN="/usr/local/bin/realm"
readonly REALM_CONFIG_DIR="/etc/realm"
readonly REALM_CONFIG_FILE="${REALM_CONFIG_DIR}/config.json"
readonly REALM_META_FILE="${REALM_CONFIG_DIR}/metadata.json"
readonly REALM_SERVICE_FILE="/etc/systemd/system/realm.service"

# sing-box 统一代理（SS/SS2022；后续 SOCKS5/Hysteria2）。每节点一个 env 小文件，
# sbx_render 据此重建 config.json。函数统一 sbx_/_sbx_ 前缀，与旧模块零冲突。
readonly SBX_BIN="/usr/local/bin/sing-box"
readonly SBX_ETC="/etc/sing-box"
readonly SBX_CONF="${SBX_ETC}/config.json"
readonly SBX_ST="/etc/sb-server"
readonly SBX_ACL="${SBX_ST}/acl-domains.txt"
readonly SBX_SVC="sing-box"
readonly SBX_USER="singboxproxy"


TCPING_SERVICE_NAME="tcping-monitor"
TCPING_CONFIG_FILE="/etc/tcping-monitor.conf"

SSH_TG_SERVICE="ssh-tg-monitor"
SSH_TG_CONF="/etc/ssh-tg-monitor.conf"
SSH_TG_SCRIPT="/usr/local/bin/ssh-tg-monitor.sh"
F2B_WHITELIST="/etc/fail2ban/f2b-whitelist.conf"
F2B_FED_CONF="/etc/vps-mgr-federation.conf"
F2B_FED_HELPER="/usr/local/lib/vps-mgr-federation.py"
F2B_FED_REPO="Bud668/vps-fail2ban-state"


# ==============================================================================
# SECTION 2: 颜色变量（统一 C_* 命名 + iptables 模块兼容别名）
# ==============================================================================

readonly C_RESET='\033[0m'
readonly C_RED='\033[1;31m'
readonly C_GREEN='\033[1;32m'
readonly C_YELLOW='\033[1;33m'
# 保留旧颜色变量名，原蓝色标题/提示统一用黑底更清楚的亮青色。
readonly C_BLUE='\033[1;96m'
readonly C_PURPLE='\033[1;35m'
readonly C_CYAN='\033[1;36m'
readonly C_WHITE='\033[1;37m'
readonly C_DIM='\033[2m'

# 兼容 iptables 模块中大量使用的旧名字（不影响功能）
RED=$C_RED; GREEN=$C_GREEN; YELLOW=$C_YELLOW; BLUE=$C_BLUE
CYAN=$C_CYAN; WHITE=$C_WHITE; NC=$C_RESET
L_GREEN=$C_GREEN; L_YELLOW=$C_YELLOW; L_BLUE=$C_BLUE
L_PURPLE=$C_PURPLE; L_CYAN=$C_CYAN


# ==============================================================================
# SECTION 3: 日志与核心工具函数
# ==============================================================================

readonly LOG_FILE="/var/log/proxy-manager.log"
readonly LOG_LEVEL="${LOG_LEVEL:-INFO}"

log_message() {
    local level=$1
    shift
    local message="$*"
    local timestamp
    timestamp=$(TZ="$TZ_DEFAULT" date '+%Y-%m-%d %H:%M:%S')
    case "$LOG_LEVEL" in
        DEBUG) ;;
        INFO) [[ "$level" == "DEBUG" ]] && return ;;
        WARN) [[ "$level" == "DEBUG" || "$level" == "INFO" ]] && return ;;
        ERROR) [[ "$level" != "ERROR" ]] && return ;;
    esac
    if [[ ! -f "$LOG_FILE" ]]; then
        install -m 600 /dev/null "$LOG_FILE" 2>/dev/null || true
    fi
    echo "[$timestamp] [$level] $message" >> "$LOG_FILE"
}

# 基础 msg 只做输出，不自己写日志 (避免包装函数重复写入)
msg() { printf '%b\n' "$@"; }
msg_info()    { msg "${C_GREEN}[信息]${C_RESET} $1"; log_message "INFO"  "$1"; }
msg_warn()    { msg "${C_YELLOW}[警告]${C_RESET} $1"; log_message "WARN"  "$1"; }
msg_error()   { msg "${C_RED}[错误]${C_RESET} $1" >&2; log_message "ERROR" "$1"; }
msg_step()    { msg "${C_BLUE}[步骤]${C_RESET} $1"; log_message "INFO"  "$1"; }
msg_success() { msg "${C_GREEN}[成功]${C_RESET} $1"; log_message "INFO"  "$1"; }
cleanup() {
    rm -f "$LOCK_FILE" 2>/dev/null || true
}
# 注意: cleanup 的 EXIT trap 仅在 acquire_lock 成功拿锁后注册，
# 避免 daemon/quota-check 等子命令(从不持锁)退出时误删交互实例的锁文件。

die() {
    msg_error "$1"
    exit 1
}

acquire_lock() {
    local _pid
    _pid=$(cat "$LOCK_FILE" 2>/dev/null || echo "")
    # 用追加模式打开：未拿到锁时不会截断正在运行实例写入的 PID
    exec 9>>"$LOCK_FILE"
    if ! flock -n 9 2>/dev/null; then
        if [[ "$_pid" =~ ^[0-9]+$ ]] && kill -0 "$_pid" >/dev/null 2>&1; then
            echo -e "${C_RED}错误: 脚本已在运行 (PID: ${_pid})。${C_RESET}" >&2
        else
            echo -e "${C_RED}错误: 无法获取锁文件 ${LOCK_FILE}。${C_RESET}" >&2
        fi
        exit 1
    fi
    : > "$LOCK_FILE"
    echo $$ >&9
    chmod 600 "$LOCK_FILE" 2>/dev/null || true
    # 仅持锁者注册清理，避免子命令退出删除他人锁文件
    trap cleanup EXIT
}

get_flag_emoji() {
    local LC_ALL=C.UTF-8  # 最小化镜像常用 C locale，Bash 的 Unicode 转义需要 UTF-8。
    # 由国家码算 Unicode 国旗（区域指示符），支持任意国家，不再靠写死列表。
    # UN = 脚本内部"未知"哨兵、空值、非两位字母 → 一律地球。纯 bash，无需 python。
    local cc="${1:-}"
    [[ "$cc" =~ ^[A-Za-z]{2}$ ]] || { printf '🌐'; return; }
    cc="${cc^^}"
    [[ "$cc" == "UN" ]] && { printf '🌐'; return; }
    local a b
    a=$(( 0x1F1E6 + $(printf '%d' "'${cc:0:1}") - 65 ))
    b=$(( 0x1F1E6 + $(printf '%d' "'${cc:1:1}") - 65 ))
    printf "\\U$(printf '%08x' "$a")\\U$(printf '%08x' "$b")"
}

# 渲染服务器展示名。纯 ASCII 名（如 Bread_LA）补国旗；已含 emoji 的（如自动生成的
# "🇺🇸 United States, Los Angeles"）原样返回，避免重复加旗。
# $2 非空时再加 # 前缀 —— 那是 Telegram 话题标签，可点击筛选某台机器的消息，
# 仅用于推送，终端显示不加。
# 注：SSH 监控脚本内有一份等价的 _srv_display，因其独立运行无法共用。
_srv_render() {
    local _n="$1" _tag="${2:-}" _cc="${3:-${SERVER_COUNTRY_CODE:-}}"
    if [[ "$_n" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        local _f; _f=$(get_flag_emoji "$_cc")
        printf '%s%s%s' "${_f:+${_f} }" "${_tag:+#}" "${_n//-/_}"
    else
        printf '%s' "$_n"
    fi
}

# 返回供配额和 DDNS 共用的本机标识。默认输出 Telegram 标签；传 plain 时
# 输出终端展示名。优先使用用户设置的 SERVER_NAME，没有时回退到国家码和
# 公网 IPv4 末段。该函数必须留在共享工具区，不能随某个业务模块一起删除。
get_node_id() {
    local _mode="${1:-tag}" _tag="tag"
    local _name="" _cc="" _ip="" _last=""
    [[ "$_mode" == "plain" ]] && _tag=""

    _name=$(_tg_cfg_get "$TG_CONF" SERVER_NAME)
    _cc=$(_read_cache_value "SERVER_COUNTRY_CODE" "$CACHE_FILE")
    if [[ -n "$_name" ]]; then
        _srv_render "$_name" "$_tag" "${_cc:-${SERVER_COUNTRY_CODE:-UN}}"
        return 0
    fi

    _ip=$(_read_cache_value "SERVER_IP" "$CACHE_FILE")
    if [[ ! "$_ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        _ip=$(get_public_ip 2>/dev/null || true)
    fi
    [[ "$_ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && _last="${_ip##*.}"

    _cc="${_cc:-${SERVER_COUNTRY_CODE:-UN}}"
    [[ "$_cc" =~ ^[A-Za-z]{2}$ ]] || _cc="UN"
    _cc="${_cc^^}"
    if [[ -n "$_last" ]]; then
        printf '%s%s_%s' "${_tag:+#}" "$_cc" "$_last"
    else
        printf '%s%s' "${_tag:+#}" "$_cc"
    fi
}

get_latest_github_release() {
    local latest fallback=${2:-}
    latest=$(curl -fsSL --connect-timeout 5 --max-time 15 --retry 1 \
        "https://api.github.com/repos/$1/releases/latest" |
        jq -er 'select(.draft == false and .prerelease == false) | .tag_name' 2>/dev/null) || latest=""
    if [[ $latest =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.+-][A-Za-z0-9.-]+)?$ ]]; then
        printf '%s\n' "$latest"; return
    fi
    [[ $fallback =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
        msg_error "无法查询 GitHub 版本，请稍后重试"; return 1;
    }
    msg_warn "无法查询 GitHub，使用保底版本 $fallback" >&2
    printf '%s\n' "$fallback"
}


# ------------------------------------------------------------------------------
# 系统与环境检查
# ------------------------------------------------------------------------------

check_root() {
    if [[ $EUID -ne 0 ]]; then
        die "此脚本需要root权限运行。请使用: sudo $0"
    fi
    return 0
}

# ==============================================================================
# SECTION 4: 系统工具函数（共享）
# ==============================================================================

detect_arch() {
    case "$(uname -m)" in
        x86_64 | amd64) echo "amd64" ;;
        aarch64 | arm64) echo "aarch64" ;;
        armv7l) echo "armv7l" ;;
        *) echo "unsupported" ;;
    esac
}

SNELL_ARCH=$(detect_arch)
SS_ARCH=$SNELL_ARCH
# Snell 官方提供 i386；不要把其他代理核心的架构支持一起扩大。
case "$(uname -m)" in i386|i486|i586|i686) SNELL_ARCH=i386 ;; esac

_valid_ipv4() {
    [[ ${1:-} =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    local octet
    local -a octets
    IFS=. read -r -a octets <<< "$1"
    for octet in "${octets[@]}"; do (( 10#$octet <= 255 )) || return 1; done
}

get_public_ip() {
    local ip url
    for url in "https://api.ipify.org" "https://ip.sb" "https://ifconfig.me" "https://ipv4.icanhazip.com"; do
        ip=$(curl -4 -s --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]')
        if _valid_ipv4 "$ip"; then
            printf '%s' "$ip"; return 0
        fi
    done
    echo "<获取失败，请手动填写>"
}


show_spinner() {
    local pid=$1
    local message=$2
    local spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
    local i=0

    tput civis 2>/dev/null
    while kill -0 "$pid" 2>/dev/null; do
        i=$(((i + 1) % ${#spin}))
        printf "\r${YELLOW}%s %s${NC}" "$message" "${spin:$i:1}"
        sleep 0.1
    done
    tput cnorm 2>/dev/null
    printf "\r%s\r" "$(tput el)"
}

# 初始化的 APT 输出保存在私有日志；成功不刷屏，失败保留原始原因。
_apt_quiet() {
    local label=$1; shift
    local logfile="$WORK_DIR/apt-install.log" pid status=0
    mkdir -p "$WORK_DIR" || return 1
    (umask 077; touch "$logfile") && chmod 600 "$logfile" || return 1
    printf '\n[%s] %s\n' "$(date -Is)" "$label" >> "$logfile" || return 1
    (DEBIAN_FRONTEND=noninteractive apt-get "$@" < /dev/null >> "$logfile" 2>&1) &
    pid=$!
    if [[ -t 1 ]]; then show_spinner "$pid" "  $label" || true; fi
    wait "$pid" || status=$?
    if (( status )); then
        msg_error "$label 失败（退出码 $status）；日志：$logfile"
        tail -n 20 "$logfile" >&2
    fi
    return "$status"
}

_confirm_reboot() {
    local answer
    while :; do
        printf '  立即重启？[Y/n]: '
        if ! read -r answer < /dev/tty; then
            printf '\n'; msg_info "未读取到确认，暂不重启"; return 1
        fi
        case ${answer,,} in
            ''|y|yes) return 0 ;;
            n|no|q) return 1 ;;
            *) printf '  请输入 Y 或 N（回车默认 Y，q 取消）\n' ;;
        esac
    done
}

check_package_manager_lock() {
    local lock_files=(
        "/var/lib/dpkg/lock-frontend"
        "/var/lib/dpkg/lock"
        "/var/lib/apt/lists/lock"
    )
    for lock_file in "${lock_files[@]}"; do
        if fuser "$lock_file" >/dev/null 2>&1; then
            echo -e "${RED}错误: 包管理器被占用 ($lock_file)。${NC}"
            return 1
        fi
    done
    return 0
}

pause() {
    echo
    printf "${C_BLUE}按任意键返回主菜单...${C_RESET}\n"
    read -rsn1
}

open_firewall_port() {
    _valid_port "$1" || { msg_error "无效端口: $1"; return 1; }
    _firewall_open_port tcp "$1" && _firewall_open_port udp "$1"
}

close_firewall_port() {
    _valid_port "$1" || return 1
    _fw_element delete tcp_ports "$1" && _fw_element delete udp_ports "$1"
}


# ==============================================================================
# SECTION 5: 统一 Telegram 基础设施
# ==============================================================================

readonly TG_CONF="/etc/ssh-tg-monitor.conf"

# 发送话题群消息时的 message_thread_id；空 = 普通群/主话题
TG_THREAD_ID=""

# 读取 key=value 配置项（剥离引号）；$1=文件 $2=键名
_tg_cfg_get() {
    [[ -f "$1" ]] || return 0
    grep -E "^$2=" "$1" 2>/dev/null | head -1 | cut -d= -f2- | sed "s/^['\"]//;s/['\"]$//" || true
}

# 密钥经 stdin 传给 curl，不放入其他本机用户可见的进程参数。
_tg_api() {
    local token=$1 method=$2; shift 2
    [[ $token =~ ^[0-9]+:[A-Za-z0-9_-]+$ && $method =~ ^[A-Za-z]+$ ]] || return 1
    printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$token" "$method" | curl --config - "$@"
}

_cf_curl() {
    local token=$1; shift
    [[ $token =~ ^[A-Za-z0-9_-]+$ ]] || return 1
    printf 'header = "Authorization: Bearer %s"\n' "$token" | curl --config - "$@"
}

# 解析通知通道，设置 TG_BOT_TOKEN / TG_CHAT_ID / TG_THREAD_ID
# $1 = ssh | quota | ddns | update —— 共用话题群(TG_CHAT_HUB)，各占一个话题。
_tg_resolve_channel() {
    local _key
    TG_BOT_TOKEN=""; TG_CHAT_ID=""; TG_THREAD_ID=""
    case "$1" in
        ssh)     _key=TG_THREAD_SSH     ;;
        quota)   _key=TG_THREAD_QUOTA   ;;
        ddns)    _key=TG_THREAD_DDNS    ;;
        update)  _key=TG_THREAD_UPDATE  ;;
        *)       return 0 ;;
    esac
    TG_BOT_TOKEN=$(_tg_cfg_get "$TG_CONF" TG_BOT_TOKEN)
    TG_CHAT_ID=$(_tg_cfg_get   "$TG_CONF" TG_CHAT_HUB)
    TG_THREAD_ID=$(_tg_cfg_get "$TG_CONF" "$_key")
    return 0
}

_tg_config_valid() {
    local token hub thread key
    token=$(_tg_cfg_get "$TG_CONF" TG_BOT_TOKEN)
    hub=$(_tg_cfg_get "$TG_CONF" TG_CHAT_HUB)
    [[ $token =~ ^[0-9]+:[A-Za-z0-9_-]+$ && $hub =~ ^-?[0-9]+$ &&
       $(_tg_cfg_get "$TG_CONF" TG_CHAT_ID) == "$hub" ]] || return 1
    for key in TG_THREAD_SSH TG_THREAD_QUOTA TG_THREAD_DDNS TG_THREAD_UPDATE; do
        thread=$(_tg_cfg_get "$TG_CONF" "$key")
        [[ $thread =~ ^[0-9]*$ ]] || return 1
    done
}

# 写入统一 TG 配置：话题群 + SSH/配额/DDNS/程序更新四个话题ID
# 全部通知统一发到话题群，各占一个话题。TG_CHAT_ID 保留并等于话题群 ID：
# SSH 监控脚本沿用它作 chat_id，配合 TG_THREAD_SSH 投递到 SSH 话题。
_write_tg_conf() {
    local _tok="$1" _hub="$2" _srv="$3"
    local _th_ssh="${4:-}" _th_qt="${5:-}" _th_dd="${6:-}" _th_up="${7:-}"
    [[ $_tok =~ ^[0-9]+:[A-Za-z0-9_-]+$ && $_hub =~ ^-?[0-9]+$ &&
       $_th_ssh =~ ^[0-9]*$ && $_th_qt =~ ^[0-9]*$ && $_th_dd =~ ^[0-9]*$ && $_th_up =~ ^[0-9]*$ &&
       $_srv != *$'\n'* && $_srv != *$'\r'* ]] || { msg_error "TG 配置格式无效"; return 1; }
    local tmp; tmp=$(mktemp "$(dirname "$TG_CONF")/.tg-conf.XXXXXX") || return 1
    {
        printf "TG_BOT_TOKEN='%s'\nTG_CHAT_ID='%s'\nTG_CHAT_HUB='%s'\n" "$_tok" "$_hub" "$_hub" &&
        printf 'SERVER_NAME="%s"\n' "$_srv" &&
        printf "TG_THREAD_SSH='%s'\nTG_THREAD_QUOTA='%s'\nTG_THREAD_DDNS='%s'\nTG_THREAD_UPDATE='%s'\n" "$_th_ssh" "$_th_qt" "$_th_dd" "$_th_up"
    } > "$tmp" || { rm -f "$tmp"; return 1; }
    chmod 600 "$tmp" && mv "$tmp" "$TG_CONF" || { rm -f "$tmp"; return 1; }
    _tg_permissions
}

_tg_clean_input_line() {
    local -n _tg_line=$1
    # 普通 read 不解析终端的 bracketed-paste 包装，只去掉这两个控制标记。
    _tg_line=${_tg_line//$'\e[200~'/}
    _tg_line=${_tg_line//$'\e[201~'/}
    _tg_line="${_tg_line#"${_tg_line%%[![:space:]]*}"}"
    _tg_line="${_tg_line%"${_tg_line##*[![:space:]]}"}"
}

_tg_read_input_line() {
    local -n _line_ref=$1 _paste_ref=$2 _end_ref=$3
    local _fd=$4 _auto=$5 _masked=$6 _char _escape _rc _view _echo=0 _i
    local -a _timeout
    [[ ! -t $_fd ]] || _echo=1
    _line_ref=""; _end_ref=0
    while :; do
        _timeout=()
        # shortcut: 无粘贴标记时以末项 0.5 秒空闲判定结束；精确边界需终端支持 bracketed paste。
        if (( _auto && ! _paste_ref )) && [[ -n $_line_ref ]]; then _timeout=(-t 0.5); fi
        _rc=0
        IFS= read -rs -N 1 -u "$_fd" "${_timeout[@]}" _char || _rc=$?
        if (( _rc )); then
            (( _rc > 128 && ${#_timeout[@]} )) && return 0
            return 1
        fi
        _view=""
        case $_char in
            $'\e')
                _escape=""
                IFS= read -rs -N 5 -t 1 -u "$_fd" _escape || true
                case $_escape in
                    '[200~') _paste_ref=1 ;;
                    '[201~') _paste_ref=0; _end_ref=1; return 0 ;;
                    *) _line_ref+="$_char$_escape"; _view="*${_escape//?/*}" ;;
                esac ;;
            $'\n'|$'\r') return 0 ;;
            $'\177'|$'\b')
                if [[ -n $_line_ref ]]; then
                    (( ! _echo )) || printf '\b \b'
                    _line_ref=${_line_ref%?}
                fi ;;
            $'\025')
                if (( _echo )); then
                    for (( _i=0; _i<${#_line_ref}; _i++ )); do printf '\b \b'; done
                fi
                _line_ref="" ;;
            $'\004') return 1 ;;
            *)
                _line_ref+=$_char
                # 数字字段也不回显字母和控制码，避免误粘 Token 时泄露密钥。
                _view='*'
                if (( _masked == 0 )) && [[ $_char =~ ^[0-9-]$ ]]; then _view=$_char
                elif (( _masked == 2 )) && [[ $_line_ref =~ ^([Yy]([Ee][Ss]?)?|[Nn][Oo]?|[Qq])$ ]]; then _view=$_char; fi ;;
        esac
        (( ! _echo )) || printf '%s' "$_view"
    done
}

_tg_pending_input_empty() {
    local _fd=$1 _chunk _pending="" _line
    [[ -t $_fd ]] || return 0
    while IFS= read -rs -N 4096 -t 0.05 -u "$_fd" _chunk || [[ -n $_chunk ]]; do
        _pending+=$_chunk
    done
    while IFS= read -r _line; do
        _tg_clean_input_line _line
        [[ -z $_line || $_line == \#* ]] || return 1
    done <<< "$_pending"
}

_tg_input_tokens() (
    local _srv="${1:-}" _ask="${2:-}" _first="" _first_end=0 _failed=0
    local _vals _vline _blank _new_tok _hub _th_ssh _th_qt _th_dd _th_up
    local _resp _bot _gf _bad_field
    local _tty_fd _tty_state="" _pasting=0 _paste_end=0 _auto=0 _burst=0 _cancel=0
    local -a _fields=(Token 'Chat ID' 'SSH 话题' '配额话题' 'DDNS 话题' '更新话题')
    local _expected=${#_fields[@]} _extended=0
    exec {_tty_fd}< /dev/tty || { msg_warn "未读取到终端，未保存 TG 配置"; return 1; }
    if [[ -t $_tty_fd ]]; then
        _tty_state=$(stty -g <&"$_tty_fd") || return 1
        trap 'stty "$_tty_state" <&"$_tty_fd"; printf "\033[?2004l"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
    fi
    while :; do
        if [[ -n $_tty_state ]]; then
            stty -echo -icanon min 1 time 0 <&"$_tty_fd" || return 1
            printf '\033[?2004h'
        fi
        if [[ $_ask == ask ]]; then
            printf '  是否现在配置 TG 推送？[Y/n，可直接粘贴配置，Token 显示星号]: '
            if ! _tg_read_input_line _vline _pasting _paste_end "$_tty_fd" 0 2; then
                printf '\n'; msg_warn "输入已结束，跳过 TG 配置"; return 1
            fi
            printf '\n'
            _tg_clean_input_line _vline
            case ${_vline,,} in
                ''|y|yes) _ask="" ;;
                n|no|q)
                    while (( _pasting )); do
                        _tg_read_input_line _vline _pasting _paste_end "$_tty_fd" 0 1 || break
                    done
                    _tg_pending_input_empty "$_tty_fd" || true
                    msg_info "已跳过 TG 配置（可后续从菜单 3 配置）"; return 1 ;;
                *)
                    if [[ $_vline =~ ^[0-9]+:[A-Za-z0-9_-]+$ || $_vline == \#* || $_vline == FEDERATION ]]; then
                        _first=$_vline; _first_end=$_paste_end; _ask=""
                    else
                        printf '  请输入 Y/N，或直接粘贴 TG 配置\n'; continue
                    fi ;;
            esac
        fi
        printf "  粘贴配置，支持 # 注释行和空行分隔，自动跳过:\n"
        printf "  顺序: Bot Token → 话题群 Chat ID\n"
        printf "        → SSH 话题ID → 配额 话题ID → DDNS 话题ID → 更新话题ID\n"
        printf "  ${C_CYAN}提示: 话题ID = 在 TG 里右键话题「复制链接」，末尾那个数字${C_RESET}\n"
        printf "  ${C_CYAN}      所有机器填同一组 ID 即可共用话题群${C_RESET}\n"
        printf "  ${C_YELLOW}Token 显示星号，群和话题 ID 显示数字；Bot 验证通过后自动保存，无需确认${C_RESET}\n"
        printf "  要同时加入 SSH 联防，第一行单独写 FEDERATION，六项末尾追加联防话题 ID、仓库 Token、管理员数字 ID（多个用逗号）、角色 node/controller；未使用的旧话题填 -。\n"
        _fields=(Token 'Chat ID' 'SSH 话题' '配额话题' 'DDNS 话题' '更新话题'); _expected=6; _extended=0
        printf "  整段粘贴 %s 项自动验证，无需补回车；逐行输入按回车，2–%s 项连按两次回车；q 跳过\n>>> \n" "$_expected" "$((_expected - 1))"
        _vals=(); _blank=0; _burst=0; _cancel=0
        while :; do
            _paste_end=0; _auto=0
            if [[ -n $_tty_state ]] && (( _burst && ${#_vals[@]} == _expected - 1 )); then _auto=1; fi
            if [[ -n $_first ]]; then
                _vline=$_first; _first=""; _paste_end=$_first_end
            else
                printf '  %s > ' "${_fields[${#_vals[@]}]:-多余输入}"
                if ! _tg_read_input_line _vline _pasting _paste_end "$_tty_fd" "$_auto" "$(( ${#_vals[@]} == 0 || ( _extended && ${#_vals[@]} == 7 ) ))"; then
                    printf '\n'; msg_warn "输入已结束，未保存 TG 配置"; return 1
                fi
                printf '\n'
            fi
            _tg_clean_input_line _vline
            if [[ $_vline == FEDERATION && ${#_vals[@]} == 0 && $_extended == 0 ]]; then
                _extended=1; _expected=10; _fields+=('联防话题' '仓库 Token' '管理员 ID' '角色'); continue
            fi
            [[ ${_vline,,} != q ]] || _cancel=1
            if (( _cancel && ! _pasting )); then printf '\n'; msg_info "已放弃 TG 配置"; return 1; fi
            if [[ -z "$_vline" ]]; then
                # 已够主频道(≥2行) 时，连续两个空行结束；否则空行仅作分隔忽略
                if [[ ${#_vals[@]} -ge 2 ]]; then
                    _blank=$((_blank + 1))
                    (( ! _pasting && ( _blank >= 2 || _paste_end ) )) && break
                fi
            else
                _blank=0
                if [[ $_vline != \#* ]]; then
                    if (( _extended && ${#_vals[@]} >= 2 && ${#_vals[@]} < 6 )) && [[ $_vline == - ]]; then _vline=""; fi
                    _vals+=("$_vline")
                    if (( ${#_vals[@]} <= _expected )); then
                        printf '  已接收 %s/%s 项（%s）\n' "${#_vals[@]}" "$_expected" "${_fields[${#_vals[@]}-1]}"
                    fi
                fi
            fi
            if (( ! _pasting && ( ${#_vals[@]} >= _expected || (_paste_end && ${#_vals[@]} >= 2) ) )); then break; fi
            # 同一批仍有输入才启用无标记粘贴兼容；逐行手输保留回车和编辑能力。
            if [[ -n $_tty_state ]] && IFS= read -r -t 0 -u "$_tty_fd"; then _burst=1; fi
        done
        printf '\n'
        if ! _tg_pending_input_empty "$_tty_fd" || (( ${#_vals[@]} > _expected )); then
            printf '  ✗ 配置超过 %s 项或含多余输入，未保存；请重新粘贴（q 放弃）\n' "$_expected"
            continue
        fi
        _new_tok="${_vals[0]:-}" _hub="${_vals[1]:-}"
        _th_ssh="${_vals[2]:-}" _th_qt="${_vals[3]:-}" _th_dd="${_vals[4]:-}" _th_up="${_vals[5]:-}"
        _bad_field=""
        if [[ ! $_new_tok =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then _bad_field="第 1 行 Token"
        elif [[ ! $_hub =~ ^-?[0-9]+$ ]]; then _bad_field="第 2 行 Chat ID"
        elif [[ ! $_th_ssh =~ ^[0-9]*$ || ! $_th_qt =~ ^[0-9]*$ || ! $_th_dd =~ ^[0-9]*$ || ! $_th_up =~ ^[0-9]*$ ]]; then
            _bad_field="第 3–6 行话题 ID"
        elif (( _extended )) && ! _federation_fields_valid "${_vals[6]:-}" "${_vals[7]:-}" "${_vals[8]:-}" "${_vals[9]:-}"; then
            _bad_field="联防话题、仓库 Token、管理员数字 ID 或角色"
        fi
        if [[ -n $_bad_field ]]; then
            printf "  ${C_RED}✗ %s 格式不正确，请从 Token 开始重新粘贴（q 放弃）${C_RESET}\n" "$_bad_field"; continue
        fi
        printf "  正在验证 Bot..."
        _resp=$(_tg_api "$_new_tok" getMe -s --max-time 8 2>/dev/null || true)
        if ! echo "$_resp" | grep -q '"ok":true'; then
            printf " ${C_RED}✗ 连接失败（token 错误或网络问题），请重新粘贴（q 放弃）${C_RESET}\n"; continue
        fi
        _bot=$(echo "$_resp" | grep -oP '"username":"\K[^"]+' || echo "?")
        printf " ${C_GREEN}✓ @%s${C_RESET}\n" "$_bot"
        if ! _tg_pending_input_empty "$_tty_fd"; then
            msg_warn "验证期间收到多余输入，未保存；请重新粘贴（q 放弃）"; continue
        fi
        if [[ -z "$_srv" ]]; then
            _gf=$(get_flag_emoji "${SERVER_COUNTRY_CODE:-UN}")
            _srv="${_gf} ${SERVER_COUNTRY_NAME:-Unknown}, ${SERVER_CITY:-Unknown}"
        fi
        printf "  ${C_CYAN}── 配置摘要 ──${C_RESET}\n"
        printf "  Token   : 已验证（隐藏）\n"
        printf "  话题群  : %s\n" "$_hub"
        printf "    ├ SSH 登录 : 话题 %s\n" "${_th_ssh:-未设置}"
        printf "    ├ 流量配额 : 话题 %s\n" "${_th_qt:-未设置}"
        printf "    ├ DDNS     : 话题 %s\n" "${_th_dd:-未设置}"
        printf "    └ 程序更新 : 话题 %s\n" "${_th_up:-未设置（仅记录日志）}"
        if [[ -n $_tty_state ]]; then
            stty "$_tty_state" <&"$_tty_fd" || return 1
            printf '\033[?2004l'
        fi
        break
    done
    _write_tg_conf "$_new_tok" "$_hub" "$_srv" "$_th_ssh" "$_th_qt" "$_th_dd" "$_th_up" || {
        msg_error "TG 配置保存失败，未启动监控；请检查磁盘空间和文件权限"; return 1;
    }
    printf "  ${C_GREEN}✓ 已保存${C_RESET}\n"
    printf "  ${C_CYAN}正在启动各监控服务...${C_RESET}\n"
    _setup_ssh_tg_monitor || { msg_error "TG 配置已保存，但 SSH 监控未就绪"; _failed=1; }
    if (( _extended )); then
        _federation_configure "${_vals[6]}" "${_vals[7]}" "${_vals[8]}" "${_vals[9]}" || _failed=1
    elif [[ -s $F2B_FED_CONF ]] && systemctl is-enabled --quiet vps-mgr-federation-tg.service; then
        systemctl restart vps-mgr-federation-tg.service || _failed=1
    fi
    # 先发确认：服务未装时也能立刻验证话题 ID 是否正确
    printf "  ${C_CYAN}正在验证话题群各通道...${C_RESET}\n"
    _tg_notify_configured "$_srv" || _failed=1
    if [[ -n "$_th_qt" ]] && grep -q '^[0-9]' "$QUOTA_CONFIG" 2>/dev/null; then
        install_quota_services || _failed=1
    fi
    return "$_failed"
)

# 配置保存后逐通道发确认，当场暴露话题 ID 填错——否则要等对应服务真触发才发现
_tg_notify_configured() {
    local _srv="$1" _entry _ch _label _msg _ts _failed=0
    _ts=$(TZ="$TZ_DEFAULT" date '+%Y-%m-%d %H:%M:%S')
    for _entry in "ssh:SSH 登录" "quota:流量配额" "ddns:DDNS" "update:程序更新"; do
        _ch="${_entry%%:*}"; _label="${_entry#*:}"
        _tg_resolve_channel "$_ch"
        [[ -z "$TG_BOT_TOKEN" || -z "$TG_CHAT_ID" || -z "$TG_THREAD_ID" ]] && continue
        printf "  %s: " "$_label"
        _msg="✅ <b>${_label} 通道配置成功</b>
👤 主机: $(_srv_render "$_srv" tag)
🕒 时间: ${_ts}"
        if send_telegram "$_msg" 2>/dev/null; then
            printf "${C_GREEN}✓ 已送达话题 %s${C_RESET}\n" "$TG_THREAD_ID"
        else
            printf "${C_RED}✗ 失败（检查话题 ID 是否正确）${C_RESET}\n"
            _failed=1
        fi
    done
    return "$_failed"
}

# 测试单个推送目标；$1=标签 $2=token $3=chat $4=话题ID(可空) $5=时间戳
_tg_test_one() {
    local _label="$1" _tk="$2" _ch="$3" _th="$4" _ts="$5"
    printf "  %-6s: " "$_label"
    if [[ -z "$_tk" || -z "$_ch" ]]; then
        printf "${C_YELLOW}未配置${C_RESET}\n"; return
    fi
    local _cfg _um _resp
    _um=$(umask); umask 177; _cfg=$(mktemp); umask "$_um"
    printf 'max-time = 8\nurl = "https://api.telegram.org/bot%s/sendMessage"\ndata = "chat_id=%s"\ndata = "text=🔔 %s 测试推送 %s"\n' \
        "$_tk" "$_ch" "$_label" "$_ts" > "$_cfg"
    [[ -n "$_th" ]] && printf 'data = "message_thread_id=%s"\n' "$_th" >> "$_cfg"
    _resp=$(curl -K "$_cfg" -s 2>/dev/null || true); rm -f "$_cfg"
    if printf '%s' "$_resp" | grep -q '"ok":true'; then
        printf "${C_GREEN}✓ 成功${C_RESET}%b\n" "${_th:+  ${C_DIM}(话题 ${_th})${C_RESET}}"
    else
        printf "${C_RED}✗ 失败${C_RESET}  ${C_DIM}%s${C_RESET}\n" \
            "$(printf '%s' "$_resp" | grep -oP '"description":"\K[^"]+' || echo '无响应')"
    fi
}

# 中央 TG 推送配置菜单
_do_tg_config() {
    while true; do
        clear
        printf "${C_CYAN}:: TG 推送配置 ::${C_RESET}\n\n"

        local _tok="" _srv="" _hub="" _th_ssh="" _th_qt="" _th_dd="" _th_up=""
        _tok=$(_tg_cfg_get    "$TG_CONF" TG_BOT_TOKEN)
        _srv=$(_tg_cfg_get    "$TG_CONF" SERVER_NAME)
        _hub=$(_tg_cfg_get    "$TG_CONF" TG_CHAT_HUB)
        _th_ssh=$(_tg_cfg_get "$TG_CONF" TG_THREAD_SSH)
        _th_qt=$(_tg_cfg_get  "$TG_CONF" TG_THREAD_QUOTA)
        _th_dd=$(_tg_cfg_get  "$TG_CONF" TG_THREAD_DDNS)
        _th_up=$(_tg_cfg_get  "$TG_CONF" TG_THREAD_UPDATE)

        local _ssh_tg_st _quota_st _ddns_st _update_st
        systemctl is-active --quiet "$SSH_TG_SERVICE" 2>/dev/null \
            && _ssh_tg_st="${C_GREEN}运行中${C_RESET}" || _ssh_tg_st="[-]"
        systemctl is-active --quiet quota-check.timer 2>/dev/null \
            && _quota_st="${C_GREEN}运行中${C_RESET}" || _quota_st="[-]"
        systemctl is-active --quiet "${DDNS_SERVICE_NAME}.timer" 2>/dev/null \
            && _ddns_st="${C_GREEN}运行中${C_RESET}" || _ddns_st="[-]"
        systemctl is-active --quiet vps-mgr-autoupdate.timer 2>/dev/null \
            && _update_st="${C_GREEN}每日检查${C_RESET}" || _update_st="[-]"

        local _d
        _d="${_tok:+已配置（隐藏）}"; printf "  Token : %s\n\n" "${_d:-未设置}"
        printf "  ${C_BLUE}[ 话题群 ]${C_RESET}  %b\n" "${_hub:-${C_YELLOW}未设置${C_RESET}}"
        printf "    ├ SSH 登录 %b  话题 %b\n" "$_ssh_tg_st"  "${_th_ssh:-${C_YELLOW}未设置${C_RESET}}"
        printf "    ├ 流量配额 %b  话题 %b\n" "$_quota_st" "${_th_qt:-${C_YELLOW}未设置${C_RESET}}"
        printf "    ├ DDNS     %b  话题 %b\n" "$_ddns_st" "${_th_dd:-${C_YELLOW}未设置${C_RESET}}"
        printf "    └ 程序更新 %b  话题 %b\n" "$_update_st" "${_th_up:-${C_YELLOW}未设置（仅记录日志）${C_RESET}}"

        printf "\n  ${C_GREEN}1.${C_RESET} 设置 Token & Chat ID\n"
        printf "  ${C_GREEN}2.${C_RESET} SSH 监控\n"
        printf "  ${C_GREEN}3.${C_RESET} 配额 监控\n"
        printf "  ${C_GREEN}4.${C_RESET} 测试推送\n"
        printf "  ${C_GREEN}0.${C_RESET} 返回\n"
        printf "\n${C_CYAN}请选择 [0-4]: ${C_RESET}"
        local _tg_ch; read -r _tg_ch < /dev/tty

        case "$_tg_ch" in
            1)  printf "\n"; _tg_input_tokens "$_srv" || true; pause ;;
            2)  # SSH 监控 sub-menu
                while true; do
                    clear
                    printf "${C_CYAN}:: SSH 监控 ::${C_RESET}\n\n"
                    local _ss_st
                    systemctl is-active --quiet "$SSH_TG_SERVICE" 2>/dev/null \
                        && _ss_st="${C_GREEN}运行中${C_RESET}" || _ss_st="${C_RED}未运行${C_RESET}"
                    printf "  状态    : %b\n" "$_ss_st"
                    printf "  推送目标: ${C_CYAN}%s${C_RESET} 话题 ${C_CYAN}%s${C_RESET}\n" \
                        "${_hub:-未设置}" "${_th_ssh:-未设置}"
                    printf "\n  ${C_GREEN}1.${C_RESET} 配置并启动服务\n"
                    printf "  ${C_GREEN}2.${C_RESET} 查看日志\n"
                    printf "  ${C_GREEN}3.${C_RESET} 停止并卸载\n"
                    printf "  ${C_GREEN}0.${C_RESET} 返回\n"
                    printf "\n${C_CYAN}请选择 [0-3]: ${C_RESET}"
                    local _ssh_sub; read -r _ssh_sub < /dev/tty; printf "\n"
                    case $_ssh_sub in
                        1)  _setup_ssh_tg_monitor; pause ;;
                        2)  clear
                            printf "${C_YELLOW}--- SSH 推送最近日志 (50条) ---${C_RESET}\n"
                            journalctl -u "$SSH_TG_SERVICE" --no-pager -n 50 2>/dev/null \
                                || printf "${C_YELLOW}暂无日志${C_RESET}\n"
                            pause ;;
                        3)  systemctl stop    "$SSH_TG_SERVICE" 2>/dev/null || true
                            systemctl disable "$SSH_TG_SERVICE" 2>/dev/null || true
                            rm -f "/etc/systemd/system/${SSH_TG_SERVICE}.service" \
                                  "$SSH_TG_SCRIPT"
                            systemctl daemon-reload 2>/dev/null || true
                            printf "${C_GREEN}✓ SSH 推送服务已停止并移除${C_RESET}\n"
                            pause; break ;;
                        0|"") break ;;
                        *) msg_warn "无效选项"; printf "\n${C_GREEN}按任意键返回...${C_RESET}"; read -rsn1 ;;
                    esac
                done ;;
            3)  # 配额 监控
                while true; do
                    clear
                    printf "${C_CYAN}:: 配额 监控 ::${C_RESET}\n\n"
                    printf "  推送目标: ${C_CYAN}%s${C_RESET} 话题 ${C_CYAN}%s${C_RESET}\n" \
                        "${_hub:-未设置}" "${_th_qt:-未设置}"
                    printf "\n  ${C_GREEN}1.${C_RESET} 配置并启动服务\n"
                    printf "  ${C_GREEN}2.${C_RESET} 立即推送配额日报\n"
                    printf "  ${C_GREEN}0.${C_RESET} 返回\n"
                    printf "\n${C_CYAN}请选择 [0-2]: ${C_RESET}"
                    local _quota_sub; read -r _quota_sub < /dev/tty; printf "\n"
                    case $_quota_sub in
                        1)  if grep -q '^[0-9]' "$QUOTA_CONFIG" 2>/dev/null; then
                                printf "  ${C_CYAN}正在启动配额监控服务...${C_RESET}\n"
                                install_quota_services || true
                            else
                                printf "  ${C_YELLOW}未配置流量配额，跳过启动${C_RESET}\n"
                            fi
                            pause ;;
                        2)  quota_daily_report || true; pause ;;
                        0|"") break ;;
                        *) msg_warn "无效选项"; printf "\n${C_GREEN}按任意键返回...${C_RESET}"; read -rsn1 ;;
                    esac
                done ;;
            4)  # 测试已配置的推送通道
                local _ts; _ts=$(TZ="$TZ_DEFAULT" date '+%H:%M:%S')
                _tg_test_one "SSH"  "$_tok" "$_hub" "$_th_ssh" "$_ts"
                _tg_test_one "配额" "$_tok" "$_hub" "$_th_qt"  "$_ts"
                _tg_test_one "DDNS" "$_tok" "$_hub" "$_th_dd"  "$_ts"
                [[ -z $_th_up ]] || _tg_test_one "更新" "$_tok" "$_hub" "$_th_up" "$_ts"
                pause ;;
            0|"") return ;;
            *) continue ;;
        esac
    done
}

_TG_LAST_MSG_ID=""

_tg_send_chunk() {
    local text="$1" mode=${2:-HTML}
    _TG_LAST_MSG_ID=""
    local _cfg _old_umask
    _old_umask=$(umask)
    umask 177
    _cfg=$(mktemp)
    umask "$_old_umask"
    trap "rm -f '$_cfg'" RETURN
    printf 'max-time = 15\nurl = "https://api.telegram.org/bot%s/sendMessage"\ndata = "chat_id=%s"\n' \
        "$TG_BOT_TOKEN" "$TG_CHAT_ID" > "$_cfg"
    [[ $mode != HTML ]] || printf 'data = "parse_mode=HTML"\n' >> "$_cfg"
    [[ -n "${TG_THREAD_ID:-}" ]] && printf 'data = "message_thread_id=%s"\n' "$TG_THREAD_ID" >> "$_cfg"

    local attempt resp
    for attempt in 1 2 3; do
        resp=$(printf '%s' "$text" | curl -K "$_cfg" --data-urlencode "text@-" -s 2>/dev/null)
        if printf '%s' "$resp" | grep -q '"ok":true'; then
            _TG_LAST_MSG_ID=$(printf '%s' "$resp" | grep -o '"message_id":[0-9]*' | grep -o '[0-9]*')
            rm -f "$_cfg"
            return 0
        fi
        # 话题不存在是配置错误，重试无意义（否则每次通知白等 15 秒）
        if printf '%s' "$resp" | grep -q 'message thread not found'; then
            rm -f "$_cfg"
            msg_warn "Telegram 话题 ID ${TG_THREAD_ID} 不存在，请在 TG 推送配置中检查"
            return 1
        fi
        [[ $attempt -lt 3 ]] && sleep 5
    done
    rm -f "$_cfg"
    msg_warn "Telegram 推送失败（已重试 3 次），请检查网络或 Bot 配置"
    return 1
}

_tg_edit_keyboard() {
    local msg_id="$1" keyboard_json="$2"
    local _attempt _cfg _old_umask
    _old_umask=$(umask); umask 177
    _cfg=$(mktemp); umask "$_old_umask"
    trap "rm -f '$_cfg'" RETURN
    printf 'max-time = 8\nurl = "https://api.telegram.org/bot%s/editMessageReplyMarkup"\nheader = "Content-Type: application/json"\n' \
        "$TG_BOT_TOKEN" > "$_cfg"
    for _attempt in 1 2; do
        printf '{"chat_id":"%s","message_id":%s,"reply_markup":{"inline_keyboard":%s}}' \
            "$TG_CHAT_ID" "$msg_id" "$keyboard_json" | \
            curl -K "$_cfg" --data @- -s 2>/dev/null | grep -q '"ok":true' && return 0
        [[ $_attempt -lt 2 ]] && sleep 3
    done
    return 0
}

send_telegram() {
    local LC_ALL=C.UTF-8  # 分页按字符而非字节，不能截断中文或 emoji。
    local text="$1" mode=${3:-HTML}
    local server_label="${2:-}"
    [[ -z "${TG_BOT_TOKEN:-}" || -z "${TG_CHAT_ID:-}" ]] && return 0

    # 消息不超限直接发送
    if [[ ${#text} -le 1800 ]]; then
        _tg_send_chunk "$text" "$mode"
        return
    fi

    # 长 HTML 转成纯文本再分页，避免切断标签/实体；1800 字符也容得下双 UTF-16 emoji。
    if [[ $mode == HTML ]]; then
        text=$(printf '%s' "$text" | python3 -c '
import sys
from html.parser import HTMLParser
class Text(HTMLParser):
    def handle_data(self, data): sys.stdout.write(data)
    def handle_starttag(self, tag, attrs):
        if tag == "br": sys.stdout.write("\n")
Text().feed(sys.stdin.read())') || return 1
        mode=plain
    fi
    local limit=1800 chunk="" line block="" piece
    local -a chunks=() blocks=()
    while IFS= read -r line; do
        if [[ $line =~ ^[╌━] && -n $block ]]; then
            blocks+=("$block"); block=""
        fi
        block+="${block:+$'\n'}$line"
    done <<< "$text"
    [[ -z $block ]] || blocks+=("$block")
    for block in "${blocks[@]}"; do
        if (( ${#chunk} + ${#block} + 1 > limit )) && [[ -n $chunk ]]; then
            chunks+=("$chunk"); chunk=""
        fi
        while (( ${#block} > limit )); do
            piece=${block:0:limit}
            [[ $piece != *$'\n'* ]] || piece=${piece%$'\n'*}
            [[ -n $piece ]] || piece=${block:0:limit}
            chunks+=("$piece"); block=${block:${#piece}}; block=${block#$'\n'}
        done
        [[ -z $block ]] || chunk+="${chunk:+$'\n'}$block"
    done
    [[ -n "$chunk" ]] && chunks+=("$chunk")

    local total=${#chunks[@]}
    # 只有一段（无可用切割点）直接发送
    if [[ $total -eq 1 ]]; then
        _tg_send_chunk "${chunks[0]}" "$mode"
        return
    fi

    # 标题仅作有界页眉，不从正文中删除，长首行也不会丢内容。
    local title_line1 title_line2
    title_line1=${text%%$'\n'*}; title_line1=${title_line1:0:120}
    title_line2=$(printf '%s' "$text" | sed -n '2p')
    [[ "$title_line2" != 🕐* ]] && title_line2=""
    title_line2=${title_line2:0:60}

    local -a msg_ids=()
    local i j
    for (( i=0; i<total; i++ )); do
        local part="${chunks[$i]}"
        local label="$((i+1))/${total}"
        if (( i == 0 )); then part="(${label})"$'\n'"${part}"
        else part="${title_line1} (${label})"$'\n'"${title_line2:+${title_line2}$'\n'}${part}"; fi
        _tg_send_chunk "$part" "$mode" || return 1
        msg_ids+=("$_TG_LAST_MSG_ID")
    done

    # 添加翻页按钮（仅限频道，且成功获取到 message_id 时）
    if [[ -n "${msg_ids[0]:-}" && "${TG_CHAT_ID}" == -100* ]]; then
        local channel_num="${TG_CHAT_ID#-100}"
        local base_url="https://t.me/c/${channel_num}"
        local prefix="${server_label:+${server_label} · }"
        for (( i=0; i<total; i++ )); do
            [[ -z "${msg_ids[$i]:-}" ]] && continue
            local kb="[" row="" col=0
            for (( j=0; j<total; j++ )); do
                local btn_label
                [[ $j -eq $i ]] \
                    && btn_label="${prefix}▶ $((j+1))/${total}" \
                    || btn_label="${prefix}$((j+1))/${total}"
                [[ $col -gt 0 ]] && row+=","
                row+="{\"text\":\"${btn_label}\",\"url\":\"${base_url}/${msg_ids[$j]}\"}"
                col=$(( col + 1 ))
                if [[ $col -eq 2 ]]; then
                    [[ "$kb" != "[" ]] && kb+=","
                    kb+="[${row}]"
                    row=""; col=0
                fi
            done
            [[ -n "$row" ]] && { [[ "$kb" != "[" ]] && kb+=","; kb+="[${row}]"; }
            kb+="]"
            _tg_edit_keyboard "${msg_ids[$i]}" "$kb"
        done
    fi
    return 0
}


# 名称与 TG 启用状态无关；保留同一文件里的 Token、话题和访问权限。
_save_server_name() {
    local name=$1 tmp
    [[ -n $name && $name != *$'\n'* && $name != *$'\r'* ]] || return 1
    [[ $(_tg_cfg_get "$TG_CONF" SERVER_NAME) != "$name" ]] || return 0
    tmp=$(mktemp "$(dirname "$TG_CONF")/.server-name.XXXXXX") || return 1
    if [[ -f $TG_CONF ]]; then
        awk '!/^SERVER_NAME=/' "$TG_CONF" > "$tmp" || { rm -f "$tmp"; return 1; }
    fi
    if ! printf 'SERVER_NAME="%s"\n' "$name" >> "$tmp" ||
        ! chmod 600 "$tmp" || ! mv "$tmp" "$TG_CONF"; then
        rm -f "$tmp"; return 1
    fi
    _tg_permissions || return 1
    if systemctl is-active --quiet "$SSH_TG_SERVICE" 2>/dev/null; then
        systemctl restart "$SSH_TG_SERVICE" && systemctl is-active --quiet "$SSH_TG_SERVICE" || {
            msg_error "名称已保存，但 SSH TG 服务重启失败"; return 1;
        }
    fi
}

# 设置/修改服务器名称（统一入口，写入 TG_CONF）
_set_server_name() {
    local _cur_name
    _cur_name=$(_tg_cfg_get "$TG_CONF" SERVER_NAME)
    echo -e "  当前名称: ${C_YELLOW}${_cur_name:-（未设置）}${C_RESET}"
    echo -ne "  输入服务器名称 (格式如 🇭🇰SR_HK_Std，回车跳过): "
    local _new_name
    read -r _new_name < /dev/tty || return 1
    [[ -z "$_new_name" ]] && return 0
    _save_server_name "$_new_name" || { msg_error "名称设置未完成"; return 1; }
    echo -e "  ${C_GREEN}✓ 服务器名称已设为: ${_new_name}${C_RESET}"
}


# ==============================================================================
# SECTION 6: 系统管理模块（来自 iptables+rely.sh）
# ==============================================================================

# Native nftables only: this script owns exactly one inet table.
readonly FW_TABLE="vps_mgr"
readonly FW_CONF="/etc/nftables.d/vps-mgr.nft"
readonly FW_PENDING="/run/vps-mgr-firewall.pending"
readonly FW_LOCK="/run/vps-mgr-state.lock"
readonly FW_SERVICE="vps-mgr-firewall"

# ponytail: one reentrant lock for firewall/quota; split only if contention matters.
_state_locked() {
    if [[ ${_STATE_LOCKED:-0} == 1 ]]; then "$@"; return; fi
    (
        flock -w 30 9 || { msg_error "状态正在更新，请稍后重试"; return 1; }
        _STATE_LOCKED=1
        "$@"
    ) 9>"$FW_LOCK"
}

_valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }

_fw_require() {
    command -v nft >/dev/null && command -v jq >/dev/null || {
        msg_error "请先安装 nftables 和 jq（菜单 1 一键初始化）"; return 1;
    }
    nft list tables >/dev/null 2>&1 || {
        msg_error "无法访问 nftables：检查内核支持和容器 CAP_NET_ADMIN 权限"; return 1;
    }
}

# Persist configuration, not stale counters or temporary test openings.
# Keep stripping test_ping elements from saved rules made by older versions.
_fw_persist() {
    local tmp
    mkdir -p "$(dirname "$FW_CONF")" || return 1
    tmp=$(mktemp "$(dirname "$FW_CONF")/.vps-mgr.XXXXXX") || return 1
    chmod 600 "$tmp"
    if ! nft -s list table inet "$FW_TABLE" | awk '
        /^[ \t]*set (test_tcp|test_udp|test_ping) \{/ { transient=1 }
        transient && /^[ \t]*elements =/ { skip=1 }
        skip && /}/ { skip=0; next }
        skip { next }
        transient && /^[ \t]*}/ { transient=0 }
        { print }
    ' > "$tmp" || ! nft -c -f <(printf 'delete table inet %s\n' "$FW_TABLE"; cat "$tmp"); then
        rm -f "$tmp"; return 1
    fi
    mv -f "$tmp" "$FW_CONF"
}

_quota_reset_baselines() {
    [[ -s "$QUOTA_DATA" ]] || return 0
    local tmp
    tmp=$(mktemp "$QUOTA_DIR/.data.XXXXXX") || return 1
    awk 'BEGIN { FS=OFS="|" } { $3=0; $4=0; print }' "$QUOTA_DATA" > "$tmp" &&
        chmod 600 "$tmp" && mv -f "$tmp" "$QUOTA_DATA"
}

_fw_restore() {
    _fw_require || return 1
    [[ ! -e "$FW_PENDING" ]] || { msg_error "防火墙初始化未完成，请用菜单 5 → 1 重试"; return 1; }
    nft list table inet "$FW_TABLE" >/dev/null 2>&1 && return 0
    _fw_load_config
}

_fw_load_config() {
    [[ -s "$FW_CONF" ]] || { msg_error "请先初始化 nftables 防火墙"; return 1; }
    local tmp ports=""
    # 开机恢复早于 /tmp 挂载时，默认临时文件会被新挂载遮住。
    tmp=$(mktemp /run/vps-mgr-restore.XXXXXX) || return 1
    chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
    if [[ -f "$QUOTA_DATA" ]]; then
        ports=$(awk -F'|' '$7==1 && $1~/^[0-9]+$/ && $1>0 && $1<=65535 {print $1+0}' "$QUOTA_DATA" | sort -nu | paste -sd, -)
    fi
    # Render paused intent inside the new table, avoiding a create+flush of the
    # same set in one batch (some nft releases crash while evaluating that).
    awk -v ports="$ports" '
        /^[ \t]*set paused_ports \{/ {
            print; print "\t\ttype inet_service"
            if (ports != "") print "\t\telements = { " ports " }"
            skip=1; next
        }
        skip && /^[ \t]*}[ \t]*$/ {skip=0; print; next}
        skip {next}
        {print}
    ' "$FW_CONF" > "$tmp"
    if ! nft -c -f "$tmp" || ! nft -f "$tmp"; then rm -f "$tmp"; return 1; fi
    rm -f "$tmp"
    _quota_reset_baselines
}
_fw_ensure() { _state_locked _fw_restore; }

# Validated batch on stdin. Update, persistence and rollback share one lock.
_fw_apply() { _state_locked _fw_apply_locked; }
_fw_apply_locked() {
    _fw_restore || return 1
    local batch snapshot rc=0
    batch=$(mktemp) || return 1
    snapshot=$(mktemp) || { rm -f "$batch"; return 1; }
    chmod 600 "$batch" "$snapshot"
    cat > "$batch"
    { printf 'delete table inet %s\n' "$FW_TABLE"; nft list table inet "$FW_TABLE"; } > "$snapshot" || rc=1
    if (( rc == 0 )); then
        if ! nft -c -f "$batch" || ! nft -f "$batch"; then
            rc=1
        elif ! _fw_persist; then
            msg_error "保存失败，恢复本脚本上一份规则"
            nft -f "$snapshot" || msg_error "恢复失败，请保持 SSH 会话并检查 nftables"
            rc=1
        fi
    fi
    rm -f "$batch" "$snapshot"
    return "$rc"
}

_fw_has_element() {
    nft get element inet "$FW_TABLE" "$1" "{ $2 }" >/dev/null 2>&1
}
_fw_element() { _state_locked _fw_element_locked "$@"; }
_fw_element_locked() {
    local action=$1 set=$2 value=$3
    [[ $action == add || $action == delete ]] || return 1
    [[ $set =~ ^(tcp_ports|udp_ports|ssh_ports|paused_ports|cn_ports|tcping_ports|allow[46]|block[46]|ssh_allow[46])$ ]] || return 1
    case "$set" in
        *4|*6) validate_ip_cidr "$value" || return 1 ;;
        *) _valid_port "$value" || return 1; value=$((10#$value)) ;;
    esac
    _fw_restore || return 1
    if _fw_has_element "$set" "$value"; then
        [[ $action == add ]] && return 0
    else
        [[ $action == delete ]] && return 0
    fi
    printf '%s element inet %s %s { %s }\n' "$action" "$FW_TABLE" "$set" "$value" | _fw_apply
}

_fw_base_rules() {
    local ssh_ports=$1
    cat <<EOF
table inet $FW_TABLE {
    set ssh_ports { type inet_service; elements = { $ssh_ports }; }
    set tcp_ports { type inet_service; }
    set udp_ports { type inet_service; }
    set paused_ports { type inet_service; }
    set cn_ports { type inet_service; }
    set tcping_ports { type inet_service; }
    set ssh_rate4 { type ipv4_addr; size 65535; flags dynamic,timeout; }
    set ssh_rate6 { type ipv6_addr; size 65535; flags dynamic,timeout; }
    set tcping4 { type ipv4_addr; size 65535; flags dynamic; }
    set tcping6 { type ipv6_addr; size 65535; flags dynamic; }
    set ssh_allow4 { type ipv4_addr; flags interval; auto-merge; }
    set ssh_allow6 { type ipv6_addr; flags interval; auto-merge; }
    set allow4 { type ipv4_addr; flags interval; auto-merge; }
    set allow6 { type ipv6_addr; flags interval; auto-merge; }
    set block4 { type ipv4_addr; flags interval; auto-merge; }
    set block6 { type ipv6_addr; flags interval; auto-merge; }
    set cn4 { type ipv4_addr; flags interval; auto-merge; }
    set cn6 { type ipv6_addr; flags interval; auto-merge; }
    set test_tcp { type inet_service; flags timeout; timeout 2h; }
    set test_udp { type inet_service; flags timeout; timeout 2h; }
    chain socks_acl {}
    chain quota_in {}
    chain quota_out {}
    chain input {
        type filter hook input priority filter; policy drop;
        iifname "lo" counter accept
        ct state invalid counter drop
        tcp dport @ssh_ports ip saddr @ssh_allow4 counter accept
        tcp dport @ssh_ports ip6 saddr @ssh_allow6 counter accept
        ip saddr @block4 counter drop
        ip6 saddr @block6 counter drop
        meta l4proto { tcp, udp } th dport @paused_ports counter drop
        meta l4proto { tcp, udp } th dport @cn_ports ip saddr @cn4 counter drop
        meta l4proto { tcp, udp } th dport @cn_ports ip6 saddr @cn6 counter drop
        counter jump socks_acl
        counter jump quota_in
        tcp dport 5201 tcp dport != @test_tcp tcp dport != @tcp_ports counter drop
        udp dport 5201 udp dport != @test_udp udp dport != @udp_ports counter drop
        ct state established,related counter accept
        tcp dport @ssh_ports ct state new update @ssh_rate4 { ip saddr timeout 1m limit rate over 15/minute burst 15 packets } counter jump ssh_brute
        tcp dport @ssh_ports ct state new update @ssh_rate6 { ip6 saddr timeout 1m limit rate over 15/minute burst 15 packets } counter jump ssh_brute
        tcp dport @ssh_ports counter accept
        tcp dport @tcping_ports ct state new add @tcping4 { ip saddr ct count over 3 } counter drop
        tcp dport @tcping_ports ct state new add @tcping6 { ip6 saddr ct count over 3 } counter drop
        tcp dport @tcping_ports counter accept
        tcp dport @tcp_ports counter accept
        udp dport @udp_ports counter accept
        tcp dport @test_tcp counter accept
        udp dport @test_udp counter accept
        ip protocol icmp icmp type { destination-unreachable, time-exceeded, parameter-problem } counter accept
        ip protocol icmp icmp type echo-request counter accept
        meta l4proto ipv6-icmp icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } counter accept
        meta l4proto ipv6-icmp icmpv6 type echo-request counter accept
        udp sport 67 udp dport 68 counter accept
        ip6 saddr fe80::/10 udp sport 547 udp dport 546 counter accept
        ip saddr @allow4 counter accept
        ip6 saddr @allow6 counter accept
        limit rate 5/minute burst 10 packets counter log prefix "VPS-DROP: " comment "default-drop-log"
    }
    chain ssh_brute {
        limit rate 5/minute burst 10 packets counter log prefix "SSH-BRUTE: "
        counter drop
    }
    chain output {
        type filter hook output priority filter; policy accept;
        oifname "lo" counter accept
        meta l4proto { tcp, udp } th sport @paused_ports counter drop
        counter jump quota_out
    }
    chain forward {
        type filter hook forward priority filter; policy drop;
        ct state established,related counter accept
    }
}
EOF
}

_fw_install_unit() {
    local script
    script=$(realpath "$0")
    [[ $script != *$'\n'* && $script != *'"'* && $script != *'%'* ]] || return 1
    cat > "/etc/systemd/system/$FW_SERVICE.service" <<EOF
[Unit]
Description=VPS Manager native nftables rules
DefaultDependencies=no
Wants=network-pre.target
After=local-fs.target
Before=network-pre.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash "$script" firewall-restore
# No ExecStop: stopping this unit does not remove protection.

[Install]
WantedBy=sysinit.target
EOF
    systemctl daemon-reload
}

_fw_finish_init() {
    local ports port
    ports=$(get_current_ssh_port)
    [[ -n $ports ]] || { msg_error "无法确认本机 SSH 监听端口，未完成初始化"; return 1; }
    for port in ${ports//,/ }; do
        _fw_has_element ssh_ports "$port" || { msg_error "SSH 端口 $port 未放行，未完成初始化"; return 1; }
    done
    _fw_persist && systemctl enable "$FW_SERVICE.service" --quiet >/dev/null &&
        systemctl is-enabled --quiet "$FW_SERVICE.service" || {
        msg_error "防火墙保存或开机恢复启用失败，不能视为初始化完成"; return 1;
    }
    rm -f "$FW_PENDING" || return 1
    systemctl stop --no-block vps-mgr-firewall-revert.timer >/dev/null 2>&1 || true
    msg_success "nftables 已生效；SSH $ports 已放行；规则已保存，开机恢复已启用（无需重连或重启）"
}
_fw_rollback() { _state_locked _fw_rollback_locked; }
_fw_rollback_locked() {
    [[ -e "$FW_PENDING" ]] || return 0
    _fw_require || return 1
    local mode
    read -r mode < "$FW_PENDING" || mode=""
    if nft list table inet "$FW_TABLE" >/dev/null 2>&1; then
        nft delete table inet "$FW_TABLE" || return 1
    fi
    # A restore attempt must never delete the previously saved configuration.
    [[ $mode == restore ]] || rm -f "$FW_CONF" || return 1
    rm -f "$FW_PENDING" || return 1
    systemctl disable "$FW_SERVICE.service" >/dev/null 2>&1 || true
    systemctl stop --no-block vps-mgr-firewall-revert.timer >/dev/null 2>&1 || true
    msg_warn "初始化未完成，已撤回本次加载的规则并关闭开机加载；其他表未修改"
}

_fw_show_status() {
    local fw_json policy rules ssh paused color port ssh_color ssh_mark ssh_current ssh_sep="" cn
    if ! command -v nft >/dev/null; then
        printf '   nftables 未安装（菜单 1 初始化）\n'
    elif ! command -v jq >/dev/null; then
        printf '   防火墙状态缺少 jq（菜单 1 安装依赖）\n'
    elif ! nft list tables >/dev/null 2>&1; then
        printf '   nftables 无法读取：检查 root / CAP_NET_ADMIN / 内核支持\n'
    elif fw_json=$(nft -j list table inet "$FW_TABLE" 2>/dev/null); then
        read -r policy rules ssh paused < <(jq -r '
            def ports($name): [.nftables[].set? | select(.name==$name) | .elem[]? | tostring] |
                if length == 0 then "-" else join(",") end;
            [([.nftables[].chain? | select(.name=="input") | .policy][0] // "unknown" | ascii_upcase),
             ([.nftables[].rule? | select(. != null)] | length),
             ports("ssh_ports"), ports("paused_ports")] | @tsv
        ' <<< "$fw_json")
        color=$C_GREEN; [[ $policy == DROP ]] || color=$C_RED
        printf '   %b防火墙%b    nftables %b运行中%b · 策略 %b%s%b · %s 条规则\n' \
            "$C_WHITE" "$C_RESET" "$C_GREEN" "$C_RESET" "$color" "$policy" "$C_RESET" "$rules"
        if [[ -e "$FW_PENDING" ]]; then
            printf '   %b持久化%b    %b初始化未完成，回滚保护中（菜单 5 → 1 重试）%b\n' "$C_WHITE" "$C_RESET" "$C_YELLOW" "$C_RESET"
        elif [[ -s "$FW_CONF" ]] && systemctl is-enabled --quiet "$FW_SERVICE.service"; then
            printf '   %b持久化%b    %b已保存 · 开机恢复已启用%b\n' "$C_WHITE" "$C_RESET" "$C_GREEN" "$C_RESET"
        else
            printf '   %b持久化%b    %b仅运行时生效，开机恢复未就绪（菜单 5 → 1 修复）%b\n' "$C_WHITE" "$C_RESET" "$C_YELLOW" "$C_RESET"
        fi
        cn=$(jq -r '[.nftables[].set? | select(.name=="cn_ports") | .elem[]? | tostring] | join(",")' <<< "$fw_json")
        if [[ -n $cn ]]; then
            printf '   %b防护%b      CN 屏蔽 %b已开启 [%s]%b' "$C_WHITE" "$C_RESET" "$C_GREEN" "$cn" "$C_RESET"
        else
            printf '   %b防护%b      CN 屏蔽 %b已关闭%b' "$C_WHITE" "$C_RESET" "$C_YELLOW" "$C_RESET"
        fi
        printf ' · 域名 ACL %b\n' "$(_sbx_acl_status)"
        ssh_current=$(get_current_ssh_port) || ssh_current=""
        [[ -n $ssh_current ]] || ssh_current=$ssh
        printf '   %bSSH%b       ' "$C_WHITE" "$C_RESET"
        for port in ${ssh_current//,/ }; do
            ssh_color=$C_RED; ssh_mark=○
            if [[ $port != - && ( $policy == ACCEPT || ,$ssh, == *,"$port",* ) ]]; then
                ssh_color=$C_GREEN; ssh_mark=●
            fi
            printf '%s%b%s %s%b' "$ssh_sep" "$ssh_color" "$ssh_mark" "$port" "$C_RESET"
            ssh_sep="  "
        done
        printf '\n'
        _fw_port_summary "$fw_json" "$ssh_current"
        [[ $policy != ACCEPT ]] || printf '             %b默认放行（ACCEPT；封禁/ACL 仍有效）%b\n' "$C_YELLOW" "$C_RESET"
        [[ $paused == - ]] || printf '   %b已暂停%b    %s\n' "$C_YELLOW" "$C_RESET" "$paused"
    elif [[ -s "$FW_CONF" ]]; then
        printf '   已有保存配置，但规则未加载（菜单 5 → 1 恢复，不必重跑整套初始化）\n'
    else
        printf '   nftables 尚未初始化（菜单 1 或菜单 5 → 1）\n'
    fi
    return 0
}

_fw_port_summary() {
    local port proto note token token_width proto_color width=${COLUMNS:-80} used=13 col=0
    [[ $width =~ ^[0-9]+$ ]] || width=80
    (( width >= 48 )) || width=48
    (( width <= 120 )) || width=120
    printf '   %b开放端口%b  ' "$C_WHITE" "$C_RESET"
    while IFS=$'\t' read -r port proto note; do
        token="${port}(${proto})${note:+[$note]}"
        token_width=${#token}
        [[ $note != *测试* ]] || token_width=$((token_width + 2))
        if (( col > 0 )); then
            if (( col == 4 || used + token_width + 2 > width )); then printf '\n             '; used=13; col=0
            else printf '  '; used=$((used + 2)); fi
        fi
        case $proto in
            t) proto_color="${C_CYAN}t" ;;
            u) proto_color="${C_PURPLE}u" ;;
            t/u) proto_color="${C_CYAN}t${C_WHITE}/${C_PURPLE}u" ;;
        esac
        printf '%b%s%b(%b%b)%b%s%b' "$C_GREEN" "$port" "$C_WHITE" "$proto_color" "$C_WHITE" "$C_DIM" "${note:+[$note]}" "$C_RESET"
        used=$((used + token_width))
        col=$((col + 1))
    done < <(jq -r --arg ssh "${2:-}" '
        [.nftables[].set? | select(.name == "ssh_ports" or .name == "tcp_ports" or .name == "udp_ports" or
            .name == "tcping_ports" or .name == "test_tcp" or .name == "test_udp") |
            .name as $s | .elem[]? | {port:(if type=="object" then .elem.val else . end),
            proto:(if $s=="udp_ports" or $s=="test_udp" then "u" else "t" end),
            note:(if $s=="tcping_ports" then "TCPing" elif ($s|startswith("test_")) then "测试" else "" end)}] |
        sort_by(.port) | group_by(.port)[] | .[0].port as $port |
        select(($ssh | split(",") | index($port | tostring)) == null) |
        [$port, ([.[].proto]|unique|join("/")), ([.[].note|select(.!="")]|unique|join("+"))] | @tsv' <<< "$1")
    (( col > 0 )) || printf '%b无额外放行%b' "$C_DIM" "$C_RESET"
    printf '\n'
    return 0
}

_fw_test_mode() {
    _fw_ensure || return 1
    local state
    state=$(nft -j list set inet "$FW_TABLE" test_tcp | jq '[.nftables[].set?.elem[]?] | length') || return 1
    {
        printf 'flush set inet %s test_tcp\nflush set inet %s test_udp\n' "$FW_TABLE" "$FW_TABLE"
        # Revoke a legacy broad ICMP opening when toggling the new speed test.
        if nft list set inet "$FW_TABLE" test_ping >/dev/null 2>&1; then
            printf 'flush set inet %s test_ping\n' "$FW_TABLE"
        fi
        if [[ $state == 0 ]]; then
            printf 'add element inet %s test_tcp { 5201 timeout 2h }\n' "$FW_TABLE"
            printf 'add element inet %s test_udp { 5201 timeout 2h }\n' "$FW_TABLE"
        fi
    } | _fw_apply || return 1
    if [[ $state == 0 ]]; then
        msg_success "测速模式已开启，2 小时后自动关闭（$(_fw_test_deadline)）"
        printf '  iperf3：临时开放 TCP/UDP 5201\n  本机：iperf3 -s\n  对端：iperf3 -c %s -p 5201 -P 1 -t 20 -R\n' "$SERVER_IP"
        msg_info "iperf3 须手动启动；再次按 4 可提前关闭。NAT 机器还需供应商映射 5201"
    else
        msg_success "测速模式已关闭；Ping、普通业务端口和其他规则不变"
    fi
}

_fw_test_deadline() {
    command -v nft >/dev/null && command -v jq >/dev/null || return 1
    local seconds
    seconds=$(nft -j list set inet "$FW_TABLE" test_tcp 2>/dev/null |
        jq -r '[.nftables[].set?.elem[]? | .elem.expires? // 0] | max // 0') || return 1
    [[ $seconds =~ ^[0-9]+$ ]] && (( seconds > 0 )) || return 1
    TZ="$TZ_DEFAULT" date -d "+$seconds seconds" '+%H:%M:%S %Z'
}

# 重建本脚本基础链，保留业务集合、ACL/配额链和计数器，不接管其他表。
_fw_rebuild() { _state_locked _fw_rebuild_locked; }
_fw_rebuild_locked() {
    _fw_restore || return 1
    local ports chain
    ports=$(get_current_ssh_port)
    [[ -n $ports ]] || { msg_error "无法确认 SSH 端口，未重建"; return 1; }
    {
        for chain in input output forward ssh_brute; do
            if nft list chain inet "$FW_TABLE" "$chain" >/dev/null 2>&1; then
                printf 'flush chain inet %s %s\n' "$FW_TABLE" "$chain"
            fi
        done
        # Named dynamic sets can be reused; inline meters collide on nft 1.0.x.
        _fw_base_rules "$ports"
    } | _fw_apply || return 1
    msg_success "基础策略已重建为安全模式；业务端口、黑白名单、ACL、配额与其他表均保留"
}

_fw_set_policy() { _state_locked _fw_set_policy_locked "$@"; }
_fw_set_policy_locked() {
    local policy=$1 handles handle
    [[ $policy == drop || $policy == accept ]] || return 1
    _fw_restore || return 1
    handles=$(nft -j list chain inet "$FW_TABLE" input |
        jq -r '.nftables[].rule? | select(.comment == "default-drop-log") | .handle') || return 1
    {
        printf 'add chain inet %s input { policy %s; }\nadd chain inet %s forward { policy %s; }\n' "$FW_TABLE" "$policy" "$FW_TABLE" "$policy"
        for handle in $handles; do
            printf 'delete rule inet %s input handle %s\n' "$FW_TABLE" "$handle"
        done
        if [[ $policy == drop ]]; then
            printf 'add rule inet %s input limit rate 5/minute burst 10 packets counter log prefix "VPS-DROP: " comment "default-drop-log"\n' "$FW_TABLE"
        fi
    } | _fw_apply || return 1
    msg_success "默认策略已设为 ${policy^^}；显式封禁、配额和 ACL 仍然有效，其他表未改动"
}

_fw_delete_rule() { _state_locked _fw_delete_rule_locked "$@"; }
_fw_delete_rule_locked() {
    local chain=$1 handle=$2 rule
    [[ $chain =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ && $handle =~ ^[0-9]{1,10}$ ]] || return 1
    _fw_restore || return 1
    rule=$(nft -j list chain inet "$FW_TABLE" "$chain" |
        jq -ce --argjson h "$handle" '.nftables[].rule? | select(.handle == $h)') || return 1
    if [[ $chain == input ]] && jq -e '
        any(.expr[]; has("accept")) and
        any(.expr[]; .match.right? == "@ssh_ports" or .match.left.ct.key? == "state" or .match.left.meta.key? == "iifname")
        ' <<< "$rule" >/dev/null; then
        msg_error "此规则保护 SSH/已建立连接/回环，不能直接删除；SSH 放行端口请用专用菜单管理"; return 1
    fi
    printf 'delete rule inet %s %s handle %s\n' "$FW_TABLE" "$chain" "$handle" | _fw_apply
}

_fw_remove_port() { _state_locked _fw_remove_port_locked "$@"; }
_fw_remove_port_locked() {
    local port=$1 set chain handle rules
    _valid_port "$port" || return 1
    port=$((10#$port))
    if [[ ,$(get_current_ssh_port), == *,"$port",* ]]; then
        msg_error "不能清理正在使用的 SSH 端口 $port"; return 1
    fi
    _fw_restore || return 1
    # 先撤回所有放行，再清理 ACL/配额，避免删除防护后仍保留普通放行。
    {
        for set in tcp_ports udp_ports ssh_ports tcping_ports test_tcp test_udp cn_ports; do
            if _fw_has_element "$set" "$port"; then
                printf 'delete element inet %s %s { %s }\n' "$FW_TABLE" "$set" "$port"
            fi
        done
    } | _fw_apply || return 1
    _sbx_socks_fw_clear "$port" && _quota_forget "$port" || return 1
    rules=$(nft -j list table inet "$FW_TABLE") || return 1
    # ponytail: 批量只删精确单端口匹配，多端口/范围规则用 handle 避免误删其他端口。
    while read -r chain handle; do
        printf 'delete rule inet %s %s handle %s\n' "$FW_TABLE" "$chain" "$handle"
    done < <(jq -r --argjson p "$port" '.nftables[].rule? | select(. != null) |
        select(any(.expr[]; .match.op? == "==" and
            (.match.left.payload.field? == "dport" or .match.left.payload.field? == "sport") and .match.right? == $p)) |
        [.chain,.handle] | @tsv' <<< "$rules") | _fw_apply || return 1
    msg_success "端口 $port 的放行、专用集合、ACL 和配额已清理；代理程序未卸载"
    msg_warn "范围/多端口规则未拆分，请按 handle 检查；重新配置代理可能重新生成规则"
}

_fw_manage_ssh_port() {
    local action port
    printf '自动检测本机 SSH 端口：%s\n' "$(get_current_ssh_port)"
    nft list set inet "$FW_TABLE" ssh_ports || return 1
    read -rp '操作 add/delete [add]：' action; action=${action:-add}
    [[ $action == add || $action == delete ]] || return 1
    read -rp '防火墙 SSH 放行端口（不修改 sshd；不是 NAT 外部端口）：' port
    _valid_port "$port" || return 1
    port=$((10#$port))
    if [[ $action == delete && ,$(get_current_ssh_port), == *,"$port",* ]]; then
        msg_error "不能删除正在使用的 SSH 端口"; return 1
    fi
    _fw_element "$action" ssh_ports "$port"
}

# ==============================================================================
# 共享工具函数 (供多个核心功能复用)
# ==============================================================================

# 写入 IPv6 禁用配置并同步清理 /etc/sysctl.conf 残留条目
# 注释掉 /etc/network/interfaces 里的 IPv6 stanza。
# 不做的话：开机 ifup 去配 IPv6 地址、撞上 disable_ipv6=1 而失败，networking.service
# 永久 failed（IPv4 排在前面仍能起来，但故障列表被这条噪音长期占据）。
# 用标记前缀而非删除 —— 重新启用时要靠这些行读回静态地址。
# 同时处理常用 interfaces.d 配置；无 IPv6 stanza 时无需改动。
_ipv6_ifaces_off() {
    local f t
    for f in /etc/network/interfaces /etc/network/interfaces.d/*; do
        [[ -f "$f" ]] || continue
        grep -qE '^[[:space:]]*iface[[:space:]]+[^[:space:]]+[[:space:]]+inet6' "$f" || continue
        t=$(mktemp) || return 1
        if ! awk '
        /^[[:space:]]*iface[[:space:]]+[^[:space:]]+[[:space:]]+inet6/ { blk=1; print "#V6OFF# " $0; next }
        blk && /^[[:space:]]+[^[:space:]]/                            { print "#V6OFF# " $0; next }
        { blk=0; print }
        ' "$f" > "$t" || ! cat "$t" > "$f"; then
            rm -f "$t"; return 1
        fi
        rm -f "$t"
    done
}

_ipv6_ifaces_on() {
    local f
    for f in /etc/network/interfaces /etc/network/interfaces.d/*; do
        [[ -f "$f" ]] || continue
        sed -i 's/^#V6OFF# //' "$f" || return 1
    done
}

# 用 Exim4 原生主选项关闭 IPv6 监听；不卸载邮件程序，不删除邮件或自定义配置。
_exim_ipv6_compat() {
    local mode=${1:-disable} file split active=0 changed=0 backup
    local single=/etc/exim4/exim4.conf.localmacros multi=/etc/exim4/conf.d/main/00_vps_mgr_ipv4
    [[ -f /etc/exim4/update-exim4.conf.conf ]] && command -v update-exim4.conf >/dev/null || return 0
    [[ $mode == disable || $mode == enable ]] || return 1
    split=$(_tg_cfg_get /etc/exim4/update-exim4.conf.conf dc_use_split_config)
    file=$single; [[ $split == true ]] && file=$multi
    if [[ $mode == disable ]] && [[ -f $file ]] && grep -qE '^[[:space:]]*disable_ipv6[[:space:]]*=' "$file" &&
        ! grep -q '^# VPS-MGR IPv4 BEGIN$' "$file"; then
        [[ $(exim4 -bP disable_ipv6 2>/dev/null) == disable_ipv6 ]] && return 0
        msg_warn "Exim4 已有自定义 disable_ipv6，但当前未关闭 IPv6；保留原设置，请手动检查"; return 1
    fi
    backup=$(mktemp -d) || return 1
    for file in "$single" "$multi"; do
        if [[ -f $file ]]; then cp -p "$file" "$backup/${file##*/}" || { rm -rf "$backup"; return 1; }; fi
    done
    if [[ $mode == enable ]]; then
        for file in "$single" "$multi"; do
            if [[ -f $file ]] && grep -q '^# VPS-MGR IPv4 BEGIN$' "$file"; then
                sed -i '/^# VPS-MGR IPv4 BEGIN$/,/^# VPS-MGR IPv4 END$/d' "$file" || { rm -rf "$backup"; return 1; }
                grep -q '[^[:space:]]' "$file" || rm -f "$file"
                changed=1
            fi
        done
    else
        file=$single; [[ $split == true ]] && file=$multi
        if ! grep -q '^# VPS-MGR IPv4 BEGIN$' "$file" 2>/dev/null; then
            printf '\n# VPS-MGR IPv4 BEGIN\ndisable_ipv6 = true\n# VPS-MGR IPv4 END\n' >> "$file" || { rm -rf "$backup"; return 1; }
            changed=1
        fi
    fi
    if (( changed == 0 )); then rm -rf "$backup"; return 0; fi
    systemctl is-active --quiet exim4 && active=1
    if update-exim4.conf && exim4 -bV >/dev/null 2>&1 &&
        { if (( active )) || systemctl is-failed --quiet exim4; then systemctl restart exim4; else true; fi; }; then
        rm -rf "$backup"
        msg_success "Exim4 IPv6 兼容配置已更新（保留邮件服务）"
    else
        for file in "$single" "$multi"; do
            if [[ -f $backup/${file##*/} ]]; then cp -p "$backup/${file##*/}" "$file"; else rm -f "$file"; fi
        done
        update-exim4.conf || true
        (( active == 0 )) || systemctl restart exim4 || true
        rm -rf "$backup"
        msg_error "Exim4 校验/重启失败，邮件配置已还原，请检查 journalctl -u exim4"; return 1
    fi
}

_write_disable_ipv6_conf() {
    if [[ ${SSH_CONNECTION:-} == *:* ]]; then
        msg_error "当前 SSH 使用 IPv6，未禁用；请通过 IPv4 SSH 或控制台操作"
        return 1
    fi
    # 先验证内核权限；失败不留下下次开机才生效的禁用配置。
    sysctl -w net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 \
        net.ipv6.conf.lo.disable_ipv6=1 >/dev/null || {
        msg_error "IPv6 未能完全禁用，请检查内核支持或容器 sysctl 权限"; return 1;
    }
    _ipv6_ifaces_off || { msg_error "IPv6 接口配置处理失败"; return 1; }
    cat > /etc/sysctl.d/99-disable-ipv6.conf <<'IPVCEOF' || return 1
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
IPVCEOF
    if [ -f "/etc/sysctl.conf" ]; then
        sed -i '/net\.ipv6\.conf\.\(all\|default\|lo\)\.disable_ipv6/d' /etc/sysctl.conf || return 1
    fi
    msg_success "IPv6 已禁用并保存，重启后保持关闭；测试时可在菜单 6 → 3 开启"
    _exim_ipv6_compat || msg_warn "IPv6 已关闭，但 Exim4 兼容处理未完成"
}

# Swap 检测与自动创建（未启用时按磁盘剩余空间动态分配）
_ensure_swap() {
    _is_container && { msg_warn "容器跳过 Swap 创建"; return 0; }
    local free_mb size_mb swap_kb tmp
    swap_kb=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo) || return 1
    if (( ${swap_kb:-0} > 0 )); then
        printf '  ✓ 已有 Swap %sMB，保持不变\n' "$((swap_kb / 1024))"
        return 0
    fi
    if [[ -e /swapfile || -L /swapfile ]]; then
        msg_warn "发现未启用的 /swapfile，保留原文件，请手动检查后再试"; return 1
    fi
    free_mb=$(df -Pm / | awk 'NR==2 {print $4}') || return 1
    [[ $free_mb =~ ^[0-9]+$ ]] || return 1
    if (( free_mb >= 3072 )); then size_mb=1024
    elif (( free_mb >= 2560 )); then size_mb=512
    else msg_warn "磁盘仅剩 ${free_mb}MB，跳过 Swap（创建后须保留至少 2GB）"; return 0; fi
    printf '  创建 Swap %sMB（当前可用 %sMB）...\n' "$size_mb" "$free_mb"
    tmp=$(mktemp /swapfile.XXXXXX) || return 1
    if ! { fallocate -l "${size_mb}M" "$tmp" 2>/dev/null ||
        dd if=/dev/zero of="$tmp" bs=1M count="$size_mb" status=none; } ||
        ! chmod 600 "$tmp" || ! mkswap "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"; msg_error "Swap 分配或格式化失败，未修改 fstab"; return 1
    fi
    # 不覆盖并发创建的文件；只清理本次分配的文件。
    if ! mv -n "$tmp" /swapfile || [[ -e $tmp ]]; then
        rm -f "$tmp"; msg_error "/swapfile 已存在或移动失败，未覆盖"; return 1
    fi
    if ! swapon /swapfile; then
        rm -f /swapfile; msg_error "Swap 启用失败，已移除本次文件"; return 1
    fi
    if ! grep -qE '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab; then
        printf '/swapfile none swap sw 0 0\n' >> /etc/fstab || {
            msg_error "Swap 已启用但 fstab 保存失败，文件保留，请检查磁盘/权限"; return 1;
        }
    fi
    printf '  ✓ /swapfile (%sMB) 已启用并保存\n' "$size_mb"
}

_xanmod_cpu_level() {
    # 按每个 vCPU 的完整 flags 取最低等级；AVX2 单项不能证明支持 x86-64-v3。
    awk '
        function has_all(required, a,n,i) {
            n=split(required,a," "); for(i=1;i<=n;i++) if(!index(flags," "a[i]" ")) return 0
            return 1
        }
        /^flags[[:space:]]*:/ {
            sub(/^[^:]*:[[:space:]]*/,""); flags=" "$0" "; level=0
            if(has_all("lm cmov cx8 fpu fxsr mmx syscall sse2")) level=1
            if(level==1 && has_all("cx16 lahf_lm popcnt pni ssse3 sse4_1 sse4_2")) level=2
            if(level==2 && has_all("avx avx2 bmi1 bmi2 f16c fma abm movbe xsave")) level=3
            if(!seen++ || level<lowest) lowest=level
        }
        END {print lowest+0}
    ' /proc/cpuinfo
}

# 8 线程并发测速 → Cloudflare，结果写入全局 _BW_MBPS
# 调用前先 printf "测速中..." 提示，本函数用 \r 覆盖同一行打印结果
_measure_bandwidth() {
    local _default=${1:-1000}
    _BW_MBPS=$_default
    local _tmpdir _threads=8 _i _pid _pids=()
    _tmpdir=$(mktemp -d) || { _BW_MBPS=$_default; return 0; }
    for _i in $(seq 1 $_threads); do
        curl -4 -o /dev/null -s --max-time 15 \
            -w "%{speed_download}" \
            "https://speed.cloudflare.com/__down?bytes=10485760" \
            > "${_tmpdir}/spd_${_i}" 2>/dev/null &
        _pids+=($!)
    done
    # 注册信号处理：Ctrl+C 时杀掉全部 curl 子进程，避免孤儿进程继续占用带宽
    trap 'kill "${_pids[@]}" 2>/dev/null; rm -rf "$_tmpdir"; trap - INT TERM' INT TERM
    for _pid in "${_pids[@]}"; do wait "$_pid" 2>/dev/null || true; done
    trap - INT TERM
    local _total_bytes=0 _v
    for _i in $(seq 1 $_threads); do
        _v=$(cat "${_tmpdir}/spd_${_i}" 2>/dev/null)
        _v=${_v%%.*}
        [[ "${_v:-0}" =~ ^[0-9]+$ ]] && _total_bytes=$(( _total_bytes + _v ))
    done
    rm -rf "$_tmpdir"
    if [[ $(( _total_bytes / 1048576 )) -gt 0 ]]; then
        _BW_MBPS=$(( _total_bytes * 8 / 1000000 ))
        [ "$_BW_MBPS" -lt 1 ] && _BW_MBPS=1
        echo -e "\r  实测下行: ${GREEN}${_BW_MBPS} Mbps${NC}                              "
    else
        echo -e "\r  ${YELLOW}⚠ 测速失败，使用默认值 ${_default} Mbps${NC}              "
    fi
}

# 根据物理内存和带宽计算 sysctl 动态参数，结果写入全局 _P_* 变量
_calc_sysctl_params() {
    local _pmem=$1 _bw=$2 _role=${3:-transit}
    local page_size; page_size=$(getconf PAGESIZE)
    local _rmem_ram_cap=$(( _pmem * 1048576 / 10 ))  # 10% RAM 上限
    # tcp_mem 全局池 (单位: 系统内存页) — 硬上限 ≈ 14% RAM
    # 内核默认约 8% RAM；中转高并发(实测 .197 晚高峰 200+ 连接)易在旧默认(920M机=74MB)撞墙，
    # 进内存压力模式后内核强收每连接缓冲拖垮吞吐。抬到 ~14% RAM，实测 93MB 峰值稳在压力线下。
    _P_TCP_MEM_MAX=$(( _pmem * 1048576 / page_size * 14 / 100 ))         # 硬上限 ≈ 14% RAM
    _P_TCP_MEM_PRESSURE=$(( _P_TCP_MEM_MAX * 3 / 4 ))    # 压力档 = 75% 硬上限
    _P_TCP_MEM_LOW=$(( _P_TCP_MEM_MAX / 2 ))             # 压力起 = 50% 硬上限
    # rmem_max = BDP @ 200ms RTT (代理中继最远链路基准)
    # 旧值 bw*50000 = BDP@400ms, BBR 探测窗口是实际 BDP 的 4× → 拥塞路径(HK-SEA/Chicago)重传爆表
    # cap=64MB: 覆盖高带宽落地(HKT 2.5Gbps × 129ms BDP=25.8MB，adv_win_scale=1时需socket≥51MB)
    _P_RMEM_MAX=$(( _bw * 25000 ))
    [ "$_P_RMEM_MAX" -lt 8388608  ] && _P_RMEM_MAX=8388608    # min 8MB
    [ "$_P_RMEM_MAX" -gt 67108864 ] && _P_RMEM_MAX=67108864   # max 64MB
    [ "$_P_RMEM_MAX" -gt "$_rmem_ram_cap" ] && _P_RMEM_MAX=$_rmem_ram_cap
    # per-socket 上限再受 tcp_mem 全局池约束，防单连接吃爆池(旧配置 25MB > 池 74MB，3 条即爆)。
    # 并发数无法从带宽/内存推出，故按机器角色分档:
    #   优化线路(transit,高并发,百+连接) → 池/16：.197 1000M口=8MB(6天实测验证)
    #   落地(edge,低并发,≤10条中转规则也算)→ 池/4 ：单连接放宽到跑满 BDP，不被池子枷锁
    _P_ROLE="$_role"
    local _pool_div=16; [ "$_role" = "edge" ] && _pool_div=4
    local _pool_cap=$(( _P_TCP_MEM_MAX * page_size / _pool_div ))
    [ "$_P_RMEM_MAX" -gt "$_pool_cap" ] && _P_RMEM_MAX=$_pool_cap
    # tcp_rmem middle / rmem_default = BDP @ 20ms RTT (国内/日韩典型延迟)
    # TCP 自动调优会从此值按需增长到 rmem_max，无需把 default 设得很大
    # 封顶 8MB：避免大量连接时虚拟内存过度占用，高延迟路径由自动调优覆盖
    _P_TCP_RMEM_MID=4194304
    (( _P_TCP_RMEM_MID <= _P_RMEM_MAX )) || _P_TCP_RMEM_MID=$_P_RMEM_MAX
    _P_CONNTRACK_MAX=$(( _pmem * 256 ))
    [ "$_P_CONNTRACK_MAX" -gt 4194304 ] && _P_CONNTRACK_MAX=4194304
    [ "$_P_CONNTRACK_MAX" -lt 4096 ] && _P_CONNTRACK_MAX=4096
    _P_SOMAXCONN=$(( _pmem * 16 ))
    [ "$_P_SOMAXCONN" -gt 65535 ] && _P_SOMAXCONN=65535
    [ "$_P_SOMAXCONN" -lt 1024  ] && _P_SOMAXCONN=1024
    _P_TW_BUCKETS=$(( _pmem * 128 ))
    [ "$_P_TW_BUCKETS" -lt 4096 ] && _P_TW_BUCKETS=4096
    _P_NETDEV_BACKLOG=$(( _pmem * 8 ))
    [ "$_P_NETDEV_BACKLOG" -gt 32768 ] && _P_NETDEV_BACKLOG=32768
    [ "$_P_NETDEV_BACKLOG" -lt 1000  ] && _P_NETDEV_BACKLOG=1000
    # 带宽 ≥ 1Gbps 时下限提升至 16384，避免 3G/5G 高速端口 softirq 丢包
    [ "$_bw" -ge 1000 ] && [ "$_P_NETDEV_BACKLOG" -lt 16384 ] && _P_NETDEV_BACKLOG=16384
    _P_FS_FILE_MAX=$(( _pmem * 256 ))
    [ "$_P_FS_FILE_MAX" -lt 1000000 ] && _P_FS_FILE_MAX=1000000
    # net.ipv4.udp_mem 单位是系统内存页数，需先换算: MB → 字节 → 页数
    _P_UDP_MEM_MAX=$(( _pmem * 1048576 / page_size / 10 ))
    _P_UDP_MEM_PRESSURE=$(( _P_UDP_MEM_MAX * 3 / 4 ))
    _P_UDP_MEM_LOW=$(( _P_UDP_MEM_MAX / 2 ))
    return 0
}

# 只加载本脚本配置，并核对实际值；新内核尚未启动时只允许 BBR 一项待重启。
_apply_tuning_sysctl() {
    local allow_pending=${1:-0} config=/etc/sysctl.d/99-custom-tuning.conf tmp key value live rc=0
    _TUNING_PENDING_BBR=0
    printf 'nf_conntrack\n' > /etc/modules-load.d/nf_conntrack.conf || return 1
    modprobe nf_conntrack 2>/dev/null || true
    if [[ $allow_pending == 1 ]] && ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
        _TUNING_PENDING_BBR=1
    fi
    tmp=$(mktemp -d) || return 1
    if ! awk -v pending="$_TUNING_PENDING_BBR" '
        pending && /^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=/ {next} {print}
        ' "$config" > "$tmp/apply.conf" || ! sysctl -p "$tmp/apply.conf" > "$tmp/output" 2>&1; then
        [[ ! -f $tmp/output ]] || cat "$tmp/output" >&2
        rm -rf "$tmp"; msg_error "sysctl 应用失败，配置已保存但未完全生效"; return 1
    fi
    while IFS='=' read -r key value; do
        [[ $key != \#* && -n $value ]] || continue
        key=${key//[[:space:]]/}
        value=$(awk '{$1=$1; print}' <<< "$value")
        live=$(sysctl -n "$key" 2>/dev/null | awk '{$1=$1; print}') || live=""
        if [[ $live != "$value" ]]; then msg_warn "$key 未生效（期望 $value，实际 ${live:-不可读}）"; rc=1; fi
    done < "$tmp/apply.conf"
    rm -rf "$tmp"
    (( _TUNING_PENDING_BBR == 0 )) || msg_info "其他 sysctl 已生效；BBR 配置已保存，待重启加载新内核"
    return "$rc"
}

# 设置 /etc/security/limits.conf nofile 上限为 512000
_apply_nofile_limits() {
    # limits.conf: '*' does NOT match root, so we set both wildcard and root explicitly
    local _lc=/etc/security/limits.conf
    for _u in "*" "root"; do
        # '*' is a regex metachar; use [*] in patterns to match the literal asterisk
        local _pat; [ "$_u" = "*" ] && _pat='[*]' || _pat="$_u"
        if grep -q "^${_pat} soft nofile" "$_lc" 2>/dev/null; then
            sed -i "s|^${_pat} soft nofile.*|${_u} soft nofile 512000|" "$_lc"
        else
            echo "${_u} soft nofile 512000" >> "$_lc"
        fi
        if grep -q "^${_pat} hard nofile" "$_lc" 2>/dev/null; then
            sed -i "s|^${_pat} hard nofile.*|${_u} hard nofile 512000|" "$_lc"
        else
            echo "${_u} hard nofile 512000" >> "$_lc"
        fi
    done
    # systemd: DefaultLimitNOFILE covers system services (including sshd)
    mkdir -p /etc/systemd/system.conf.d /etc/systemd/user.conf.d
    printf '[Manager]\nDefaultLimitNOFILE=512000\n' > /etc/systemd/system.conf.d/nofile-limits.conf
    printf '[Manager]\nDefaultLimitNOFILE=512000\n' > /etc/systemd/user.conf.d/nofile-limits.conf
    systemctl daemon-reload 2>/dev/null || true
    # profile.d fallback: catches any shell not covered by PAM/systemd
    printf 'ulimit -n 512000 2>/dev/null || true\n' > /etc/profile.d/nofile-limits.sh
    chmod 644 /etc/profile.d/nofile-limits.sh
}

_apply_journald_limits() {
    local conf="/etc/systemd/journald.conf"
    [ -f "$conf" ] || return
    local changed=0
    _jd_set() {
        local key="$1" val="$2"
        if grep -qE "^#?${key}=" "$conf"; then
            sed -i "s|^#\?${key}=.*|${key}=${val}|" "$conf" && changed=1
        else
            printf '%s=%s\n' "$key" "$val" >> "$conf" && changed=1
        fi
    }
    _jd_set SystemMaxUse      100M
    _jd_set SystemMaxFileSize  20M
    _jd_set RuntimeMaxUse      20M
    _jd_set MaxRetentionSec    7day
    [ "$changed" -eq 1 ] && systemctl restart systemd-journald 2>/dev/null || true
}

# 写入 sysctl 配置文件（唯一入口，避免双份不一致）
# 调用前必须已运行 _calc_sysctl_params，_P_* 全局变量已就绪
# 用法: _write_sysctl_conf <bw_mbps> <phys_mem_mb> <cc>
_write_sysctl_conf() {
    local bw_mbps="$1" phys_mem_mb="$2" cc="$3"
    # H-01 断言：确保在调用前已运行 _calc_sysctl_params，避免关键参数为 0 导致写入无效配置
    if [[ "${_P_SOMAXCONN:-0}" -eq 0 || "${_P_RMEM_MAX:-0}" -eq 0 ]]; then
        echo -e "${RED}BUG: _write_sysctl_conf 被调用前未初始化 _P_* 参数，已中止${NC}" >&2
        return 1
    fi
    local _sw_val=10
    [ "$phys_mem_mb" -ge 400 ] && _sw_val=5
    local _min_free_kb=$(( phys_mem_mb * 1024 * 6 / 100 ))
    [ "$_min_free_kb" -lt 32768  ] && _min_free_kb=32768   # 下限 32MB
    [ "$_min_free_kb" -gt 131072 ] && _min_free_kb=131072  # 上限 128MB
    local tmp
    tmp=$(mktemp /etc/sysctl.d/.vps-tuning.XXXXXX) || return 1
    if ! cat > "$tmp" <<EOF
# ============================================================
# 动态调优 | 带宽: ${bw_mbps}Mbps | RAM: ${phys_mem_mb}MB | RTT基准: 200ms
# 生成时间: $(TZ="$TZ_DEFAULT" date '+%Y-%m-%d %H:%M:%S')
# ============================================================

# --- 拥塞控制 & 队列调度 ---
# default_qdisc=fq: 内核级 sysctl 对新建接口生效；
# 已有接口须由 do_quick_init 末尾的 tc 命令显式更新
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = ${cc}

# --- 基础协议标志 ---
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_adv_win_scale = 2
net.ipv4.tcp_sack = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.ip_forward = 1
# 本地 DNAT 如确有需要，应由业务仅在指定接口开启，通用调优不全局开放 127/8。
net.ipv4.conf.all.route_localnet = 0

# --- 重传 & 乱序优化 (实测调优，适合代理中转场景) ---
# frto=2: F-RTO 检测伪超时重传，对 HK→LA(143ms)/JP→LA(97ms) 等长RTT路径有效
# ecn=2:  仅在对端支持时启用 ECN，通过拥塞信号替代丢包，减少不必要重传
# mtu_probing=1: 防 MTU 黑洞（LA节点 MTU=1350），避免静默超时
# reordering=6: 乱序容忍度提高，减少 Fast-Retransmit 误触发
# notsent_lowat=16384: 更早唤醒发送端补充数据，降低代理实时延迟
net.ipv4.tcp_frto = 2
net.ipv4.tcp_ecn = 2
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_reordering = 6
net.ipv4.tcp_notsent_lowat = 16384

# --- 超时 & 故障检测 ---
net.ipv4.tcp_fin_timeout = 20
net.ipv4.tcp_keepalive_time = 500
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
# 出站临时端口段，与入站监听口段（脚本 RAND_PORT_MIN/MAX = 55000-65535）错开，
# 避免同机"监听口 vs 出站源端口"撞号。45000 个口，足够高并发出站不耗尽
net.ipv4.ip_local_port_range = 10000 54999
net.ipv4.tcp_syn_retries = 3
# 已建立连接容忍短暂抖动；快速失败仍由各服务的建连/读写超时控制。
net.ipv4.tcp_retries2 = 8
net.ipv4.tcp_orphan_retries = 1

# --- Conntrack 超时 ---
net.netfilter.nf_conntrack_tcp_timeout_established = 3600
net.netfilter.nf_conntrack_tcp_timeout_time_wait   = 30
net.netfilter.nf_conntrack_tcp_timeout_fin_wait    = 30
net.netfilter.nf_conntrack_tcp_timeout_close_wait  = 15

# --- 系统调度 & 内存管理 ---
kernel.sched_autogroup_enabled = 0
vm.swappiness = ${_sw_val}
vm.min_free_kbytes = ${_min_free_kb}
vm.vfs_cache_pressure = 50

# --- 容量类 动态计算 (RAM: ${phys_mem_mb}MB) ---
fs.file-max = ${_P_FS_FILE_MAX}
net.core.somaxconn = ${_P_SOMAXCONN}
net.ipv4.tcp_max_syn_backlog = $(( _P_SOMAXCONN * 4 ))
net.ipv4.tcp_max_tw_buckets = ${_P_TW_BUCKETS}
net.core.netdev_max_backlog = ${_P_NETDEV_BACKLOG}
net.netfilter.nf_conntrack_max = ${_P_CONNTRACK_MAX}

# --- Buffer 类 动态计算 (${bw_mbps}Mbps | 角色:${_P_ROLE:-transit} | rmem_max=min(BDP@200ms,池/N) | tcp_mem≈14%RAM | default=4MB) ---
net.ipv4.tcp_mem = ${_P_TCP_MEM_LOW} ${_P_TCP_MEM_PRESSURE} ${_P_TCP_MEM_MAX}
net.core.rmem_max = ${_P_RMEM_MAX}
net.core.wmem_max = ${_P_RMEM_MAX}
net.ipv4.tcp_rmem = 4096 ${_P_TCP_RMEM_MID} ${_P_RMEM_MAX}
net.ipv4.tcp_wmem = 4096 ${_P_TCP_RMEM_MID} ${_P_RMEM_MAX}
net.core.rmem_default = ${_P_TCP_RMEM_MID}
net.core.wmem_default = ${_P_TCP_RMEM_MID}

# --- UDP 动态计算 (单位: 实际系统内存页) ---
net.ipv4.udp_mem = ${_P_UDP_MEM_LOW} ${_P_UDP_MEM_PRESSURE} ${_P_UDP_MEM_MAX}
EOF
    then rm -f "$tmp"; return 1; fi
    chmod 644 "$tmp" && mv "$tmp" /etc/sysctl.d/99-custom-tuning.conf || { rm -f "$tmp"; return 1; }
}


# ==============================================================================
# 核心功能 1: 端口/IP 验证工具 (validate_ip_cidr / get_current_ssh_port)
# 核心功能 2: 防火墙初始化
# ==============================================================================

validate_ip_cidr() {
    [[ ${1:-} =~ ^[0-9a-fA-F:./]+$ ]] || return 1
    python3 -c 'import ipaddress,sys
try: ipaddress.ip_network(sys.argv[1], strict=False)
except ValueError: sys.exit(1)' "$1" 2>/dev/null
}

get_current_ssh_port() {
    local ports main_pids
    main_pids=$(systemctl show --property=MainPID --value ssh.service sshd.service 2>/dev/null || true)
    ports=$({
        sshd -T 2>/dev/null | awk '$1=="port" {print $2}' || true
        # Only the service listener counts; ssh clients and sshd sessions can forward ports.
        ss -H -ltnp 2>/dev/null | awk -v pids="$main_pids" '
            BEGIN { split(pids, ids, /[[:space:]]+/) }
            {
                for (i in ids) {
                    if (ids[i] ~ /^[1-9][0-9]*$/ && index($0, "\"sshd\",pid=" ids[i] ",")) {
                        n=split($4, address, ":"); print address[n]; break
                    }
                }
            }' || true
        systemctl show --property=ActiveState,Listen ssh.socket sshd.socket 2>/dev/null | awk '
            BEGIN { RS=""; FS="\n" }
            {
                active=0; listen=""
                for (i=1; i<=NF; i++) {
                    if ($i == "ActiveState=active") active=1
                    if ($i ~ /^Listen=/) listen=listen " " substr($i, 8)
                }
                if (!active) next
                count=split(listen, endpoints, /[[:space:]]+/)
                for (i=2; i<=count; i++) {
                    if (endpoints[i] != "(Stream)" || endpoints[i-1] ~ /^[/@]/) continue
                    n=split(endpoints[i-1], address, ":"); print address[n]
                }
            }' || true
        if [[ -n ${SSH_CONNECTION:-} ]]; then awk '{print $4}' <<< "$SSH_CONNECTION"; fi
    } | awk '$0 ~ /^[0-9]+$/ && $0>0 && $0<=65535 {print $0+0}' | sort -nu | paste -sd, -)
    printf '%s\n' "$ports"
}


_harden_sshd() {
    local file=/etc/ssh/sshd_config.d/20-vps-mgr.conf tmp
    [[ -f /etc/ssh/sshd_config ]] || return 1
    # Do not rewrite the distribution's main SSH configuration.
    grep -qiE '^[[:space:]]*Include[[:space:]]+.*/sshd_config.d/' /etc/ssh/sshd_config ||
        { msg_warn "主配置未包含 sshd_config.d，跳过 SSH 参数加固"; return 0; }
    mkdir -p /etc/ssh/sshd_config.d || return 1
    tmp=$(mktemp -d) || return 1
    if [[ -f $file ]]; then cp -p "$file" "$tmp/previous" || { rm -rf "$tmp"; return 1; }; fi
    printf 'MaxAuthTries 3\nLoginGraceTime 30\n' > "$file"
    chmod 600 "$file"
    if sshd -t && { systemctl reload ssh.service || systemctl reload sshd.service; }; then
        rm -rf "$tmp"; return 0
    fi
    if [[ -f "$tmp/previous" ]]; then cp -p "$tmp/previous" "$file"; else rm -f "$file"; fi
    rm -rf "$tmp"; msg_error "SSH 参数校验/重载失败，已恢复原设置"; return 1
}

# 0=空配置，可以初始化；1=已有策略，完整保留；2=读取失败，禁止修改。
_firewall_init_state() {
    local rules
    _fw_require || return 2
    rules=$(nft list tables) || return 2
    [[ -z "$rules" ]] || return 1
    local manager
    for manager in ufw firewalld netfilter-persistent nftables; do
        systemctl is-active --quiet "$manager" 2>/dev/null && return 1
    done
    return 0
}

do_init_firewall() { _state_locked _fw_init_locked; }
_fw_init_locked() {
    _fw_require || return 1
    if nft list table inet "$FW_TABLE" >/dev/null 2>&1; then
        msg_info "保留现有 nftables 规则，检查保存和开机恢复"
        _fw_install_unit && _fw_finish_init
        return
    fi
    # Finish cleanup of an interrupted attempt before starting a new transaction.
    [[ ! -e "$FW_PENDING" ]] || _fw_rollback_locked || return 1
    local state=0 mode=new
    if [[ -s "$FW_CONF" ]]; then
        mode=restore
        msg_info "恢复本脚本已保存的配置；保留业务端口、白名单和其他表"
    else
        _firewall_init_state || state=$?
        case "$state" in
            0) ;;
            1) msg_warn "检测到已有防火墙；本版仅初始化干净系统，不接管或清空其他规则"; return 1 ;;
            *) msg_error "无法读取防火墙状态，未修改规则"; return 1 ;;
        esac
    fi
    local ports tmp script failed=0
    ports=$(get_current_ssh_port)
    [[ -n "$ports" ]] || { msg_error "无法确认 SSH 监听端口"; return 1; }
    tmp=$(mktemp) || return 1
    chmod 600 "$tmp"
    _fw_base_rules "$ports" > "$tmp"
    nft -c -f "$tmp" || { rm -f "$tmp"; return 1; }
    script=$(realpath "$0")
    _fw_install_unit || { rm -f "$tmp"; return 1; }
    (umask 077; printf '%s\n' "$mode" > "$FW_PENDING") || { rm -f "$tmp"; return 1; }
    if ! systemd-run --quiet --collect --unit=vps-mgr-firewall-revert --on-active=180s \
        /bin/bash "$script" firewall-rollback ||
        ! systemctl is-active --quiet vps-mgr-firewall-revert.timer; then
        rm -f "$tmp" "$FW_PENDING"; msg_error "无法启动回滚定时器，未应用规则"; return 1
    fi
    if [[ $mode == restore ]]; then _fw_load_config || failed=1
    else nft -f "$tmp" || failed=1; fi
    if (( failed )) || ! _fw_finish_init; then
        rm -f "$tmp"; _fw_rollback_locked; return 1
    fi
    rm -f "$tmp"
}


# ==============================================================================
# UI 显示 (仪表盘)
# ==============================================================================

# policy 和 ir 由 show_menu 在调用前设置


toggle_ipv6() {
    clear
    echo -e "${L_BLUE}:: IPv6 管理 ::${NC}"
    
    local is_disabled=0
    if [ -f "/etc/sysctl.d/99-disable-ipv6.conf" ]; then
        is_disabled=1
    fi
    
    if [ "$is_disabled" -eq 1 ]; then
        echo -e "当前状态: ${RED}已禁用${NC}"
        echo -e "${GREEN}正在开启 IPv6...${NC}"
        
        # 1. 删除禁用配置（先解开 interfaces 里的 IPv6 stanza，下面第 4 步要从中读回静态地址）
        _ipv6_ifaces_on || return 1
        rm -f /etc/sysctl.d/99-disable-ipv6.conf
        if [ -f "/etc/sysctl.conf" ]; then
            sed -i '/net.ipv6.conf.all.disable_ipv6/d' /etc/sysctl.conf
            sed -i '/net.ipv6.conf.default.disable_ipv6/d' /etc/sysctl.conf
            sed -i '/net.ipv6.conf.lo.disable_ipv6/d' /etc/sysctl.conf
        fi
        
        # 2. 内核层面应用 (sysctl)
        sysctl --system >/dev/null 2>&1 || true
        
        # 3. 暴力强制开启 (即使 sysctl 没立即生效)
        # 直接修改运行时的 procfs 参数，无需重启
        echo -e "${CYAN}正在激活网卡 IPv6 协议栈...${NC}"
        for i in /proc/sys/net/ipv6/conf/*/disable_ipv6; do 
            echo 0 > "$i" 2>/dev/null
        done
        _exim_ipv6_compat enable || msg_warn "IPv6 已开启，但 Exim4 配置恢复未完成"
        
        # 4. 尝试获取地址：优先静态配置，fallback DHCPv6
        local ifaces
        ifaces=$(ip -o link show | awk -F': ' '{print $2}' | grep -v "lo" || true)

        local _v6_applied=0
        for iface in $ifaces; do
            # 从 /etc/network/interfaces 读取静态 IPv6 配置
            local _v6_addr _v6_gw _v6_dns
            _v6_addr=$(awk "/iface ${iface} inet6 static/{f=1} f && /^[[:space:]]*address/{print \$2; exit}" \
                       /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null || true)
            _v6_gw=$(awk  "/iface ${iface} inet6 static/{f=1} f && /^[[:space:]]*gateway/{print \$2; exit}" \
                       /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null || true)
            if [ -n "$_v6_addr" ]; then
                echo -e "${CYAN}正在应用静态 IPv6 配置 ($iface)...${NC}"
                ip -6 addr add "$_v6_addr" dev "$iface" 2>/dev/null || true
                # 网关可能在不同子网(路由型/64,如 Swiftnode)——普通 add 会因"不在链路"失败，
                # 回退加 onlink 标志强制视为直连。on-link 网关走前一条即可。
                if [ -n "$_v6_gw" ]; then
                    ip -6 route add default via "$_v6_gw" dev "$iface" 2>/dev/null \
                        || ip -6 route add default via "$_v6_gw" dev "$iface" onlink 2>/dev/null || true
                fi
                _v6_applied=1
            fi
        done

        # 无静态配置时 fallback DHCPv6
        if [ "$_v6_applied" -eq 0 ]; then
            echo -e "${CYAN}未检测到静态 IPv6 配置，尝试 DHCPv6...${NC}"
            if command -v dhclient >/dev/null 2>&1; then
                for iface in $ifaces; do
                    timeout 8 dhclient -6 -1 -nw "$iface" >/dev/null 2>&1 || true
                done
            else
                echo -e "${YELLOW}! dhclient 未安装，跳过 DHCPv6 请求${NC}"
            fi
        fi

        # 5. 最终检测：DAD 地址检测与路由收敛需数秒，以【真实出网】为准、多试几次，
        # 避免地址还在 tentative 就误判失败（旧逻辑只 grep 一次 global，脆而不准）。
        local _v6ip=""
        for _i6w in $(seq 1 10); do
            if ping -6 -c1 -W2 2606:4700:4700::1111 >/dev/null 2>&1 \
               || ping -6 -c1 -W2 2001:4860:4860::8888 >/dev/null 2>&1; then
                _v6ip=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/{print $2; exit}')
                break
            fi
            sleep 1
        done
        if [ -n "$_v6ip" ]; then
            echo -e "${GREEN}✓ IPv6 已开启并可出网：${_v6ip}${NC}"
        elif ip -6 addr show scope global 2>/dev/null | grep -q inet6; then
            _v6ip=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/{print $2; exit}')
            echo -e "${YELLOW}✓ 已配置全局地址 ${_v6ip}，出网暂不通（供应商未就绪/需重启，或该网络无 IPv6 出口）${NC}"
        elif ip -6 addr | grep -q inet6; then
            echo -e "${YELLOW}✓ IPv6 协议栈已开启（仅本地链路，未获取公网地址）${NC}"
        else
            echo -e "${RED}! IPv6 开启失败。可能需要重启服务器。${NC}"
        fi
        
    else
        echo -e "当前状态: ${GREEN}已开启${NC}"
        echo -ne "${YELLOW}确认禁用 IPv6？默认禁用 [Y/n]: ${NC}"
        read -r _ipv6_confirm
        _ipv6_confirm="${_ipv6_confirm:-Y}"
        if [[ "${_ipv6_confirm,,}" != "y" ]]; then
            echo -e "${CYAN}已取消，IPv6 保持开启状态。${NC}"
            return
        fi
        echo -e "${YELLOW}正在禁用 IPv6...${NC}"
        _write_disable_ipv6_conf || return 1
    fi
}


# ==============================================================================
# TCPing 监控端口管理
# ==============================================================================

# 获取本机公网 IPv4，依次尝试多个源，校验格式后返回


# 查找从 start_port 开始的第一个未占用端口
# 仅依据 ss 实际监听状态判断，不受防火墙规则影响
find_available_port() {
    _valid_port "${1:-9999}" || return 1
    ss -H -ltun | awk -v start="$((10#${1:-9999}))" '
        { n=split($5,a,":"); used[a[n]+0]=1 }
        END { for(p=start;p<=65535;p++) if(!used[p]) {print p; exit} exit 1 }'
}

_tcping_listening() {
    local port=${1:-} pid
    _valid_port "$port" && systemctl is-active --quiet "$TCPING_SERVICE_NAME" || return 1
    pid=$(systemctl show "$TCPING_SERVICE_NAME" -p MainPID --value) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    ss -H -4 -ltnp "sport = :$port" | grep -q "pid=$pid,"
}

_tcping_wait_listening() {
    local attempt
    for attempt in {1..20}; do
        _tcping_listening "$1" && return 0
        sleep 0.1
    done
    msg_error "TCPing 未监听端口 $1；请检查 journalctl -u $TCPING_SERVICE_NAME -b --no-pager"
    return 1
}

# 静默启用 TCPing 监控（用于一键初始化，不询问用户）
_tcping_setup_silent() {
    _fw_ensure || return 1
    local monitor_port=${1:-} old_port active=0 enabled=0 backup rc=0 recovered=1
    old_port=$(_tg_cfg_get "$TCPING_CONFIG_FILE" PORT)
    systemctl is-active --quiet "$TCPING_SERVICE_NAME" && active=1
    systemctl is-enabled --quiet "$TCPING_SERVICE_NAME" && enabled=1
    if [[ -z $monitor_port ]] && _tcping_listening "$old_port"; then
        systemctl enable "$TCPING_SERVICE_NAME" --quiet && systemctl is-enabled --quiet "$TCPING_SERVICE_NAME" || {
            msg_error "TCPing 开机启动未启用，请检查 systemd 配置"; return 1;
        }
        printf 'flush set inet %s tcping_ports\nadd element inet %s tcping_ports { %s }\n' \
            "$FW_TABLE" "$FW_TABLE" "$old_port" | _fw_apply || return 1
        msg_info "TCPing 已运行，保留端口 $old_port（开机启动已启用）"
        _tcping_target "$old_port"
        return 0
    fi
    if [[ -z $monitor_port ]] && _valid_port "$old_port"; then monitor_port=$old_port; fi
    [[ -n $monitor_port ]] || monitor_port=$(find_available_port 9999) || {
        msg_error "找不到空闲 TCPing 端口"; return 1;
    }
    _valid_port "$monitor_port" || return 1
    monitor_port=$((10#$monitor_port))
    if [[ $monitor_port != "$old_port" || $active == 0 ]] &&
        ss -H -ltun "sport = :$monitor_port" | grep -q .; then
        msg_error "端口 $monitor_port 已占用，保留原 TCPing 配置"; return 1
    fi
    command -v socat >/dev/null || apt-get install -y -qq socat || return 1
    id tcping >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin tcping || return 1
    backup=$(mktemp -d) || return 1
    local unit="/etc/systemd/system/$TCPING_SERVICE_NAME.service"
    if [[ -f $unit ]]; then cp -p "$unit" "$backup/unit" || { rmdir "$backup"; return 1; }; fi
    if [[ -f $TCPING_CONFIG_FILE ]]; then cp -p "$TCPING_CONFIG_FILE" "$backup/config" || { rm -rf "$backup"; return 1; }; fi
    printf 'PORT=%s\n' "$monitor_port" > "$TCPING_CONFIG_FILE" || rc=1
    cat > "/etc/systemd/system/$TCPING_SERVICE_NAME.service" <<EOF || rc=1
[Unit]
Description=TCPing Monitor
After=network.target $FW_SERVICE.service
Requires=$FW_SERVICE.service
[Service]
Type=exec
User=tcping
NoNewPrivileges=true
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ExecStart=/usr/bin/socat TCP4-LISTEN:$monitor_port,reuseaddr,fork,max-children=100 EXEC:/bin/true
Restart=on-failure
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
    if (( rc == 0 )) && systemctl daemon-reload &&
        systemctl enable "$TCPING_SERVICE_NAME" --quiet &&
        systemctl is-enabled --quiet "$TCPING_SERVICE_NAME" &&
        systemctl restart "$TCPING_SERVICE_NAME" && _tcping_wait_listening "$monitor_port" &&
        printf 'flush set inet %s tcping_ports\nadd element inet %s tcping_ports { %s }\n' \
            "$FW_TABLE" "$FW_TABLE" "$monitor_port" | _fw_apply; then
        rm -rf "$backup"
        msg_success "TCPing 已启用：端口 $monitor_port（监听正常、开机启动已启用）"
        _tcping_target "$monitor_port"
    else
        systemctl stop "$TCPING_SERVICE_NAME" || recovered=0
        (( enabled )) || systemctl disable "$TCPING_SERVICE_NAME" || recovered=0
        if [[ -f $backup/unit ]]; then cp -p "$backup/unit" "$unit" || recovered=0; else rm -f "$unit" || recovered=0; fi
        if [[ -f $backup/config ]]; then cp -p "$backup/config" "$TCPING_CONFIG_FILE" || recovered=0; else rm -f "$TCPING_CONFIG_FILE" || recovered=0; fi
        systemctl daemon-reload || recovered=0
        (( active == 0 )) || systemctl restart "$TCPING_SERVICE_NAME" || recovered=0
        if (( recovered )); then
            rm -rf "$backup"
            msg_error "TCPing 配置失败，已撤回本次更改"
        else
            msg_error "TCPing 配置失败且恢复未完成，原配置备份保留在 $backup"
        fi
        return 1
    fi
}

_tcping_target() {
    printf '  哪吒 TCPing 目标：%s:%s（可复制到 Dashboard）\n' "$SERVER_IP" "$1"
    msg_info "NAT 机器需使用供应商分配的外部映射端口；本机放行不会新增公网端口"
}

do_tcping_monitor() {
    local choice port
    printf '\n=== TCPing 监控（供哪吒探测，不是哪吒 Agent）===\n'
    port=$(_tg_cfg_get "$TCPING_CONFIG_FILE" PORT)
    if _tcping_listening "$port"; then
        printf '状态：运行中\n'; _tcping_target "$port"
    elif [[ -f $TCPING_CONFIG_FILE || -f /etc/systemd/system/$TCPING_SERVICE_NAME.service ]]; then
        printf '状态：已安装但未运行或未监听（选择 1 修复，选择 3 查看日志）\n'
    else printf '状态：未安装（初始化会自动安装，也可选择 1）\n'; fi
    systemctl is-enabled --quiet "$TCPING_SERVICE_NAME" && printf '开机启动：已启用\n' || printf '开机启动：未启用\n'
    printf '\n1. 自动安装/修复（新装从 9999 选择空闲端口；已有配置保留原端口）\n2. 停止并卸载\n3. 查看状态\n4. 手动指定端口\n0. 返回\n'
    read -rp '选择: ' choice
    case "$choice" in
        1) _tcping_setup_silent ;;
        4) read -rp '本机监听端口（NAT 须与供应商的映射对应）: ' port
           _valid_port "$port" || { msg_error "无效端口"; return 1; }
           _tcping_setup_silent "$port" ;;
        2) systemctl disable --now "$TCPING_SERVICE_NAME" || return 1
           printf 'flush set inet %s tcping_ports\n' "$FW_TABLE" | _fw_apply || return 1
           rm -f "/etc/systemd/system/$TCPING_SERVICE_NAME.service" "$TCPING_CONFIG_FILE"
           systemctl daemon-reload ;;
        3) systemctl status "$TCPING_SERVICE_NAME" --no-pager || true
           journalctl -u "$TCPING_SERVICE_NAME" -b -n 20 --no-pager || true
           nft list set inet "$FW_TABLE" tcping_ports ;;
    esac
}


# ==============================================================================
# 一键参数检测
# ==============================================================================

# 只读检查：配置、常驻服务、定时器与最近执行结果分别判断。
_check_runtime_services() {
    local port unit started result state
    if _tg_config_valid; then
        if systemctl is-active --quiet "$SSH_TG_SERVICE" && systemctl is-enabled --quiet "$SSH_TG_SERVICE"; then
            _ck_pass "TG 配置有效，SSH 通知运行中且开机启用（未发送测试消息）"
        else _ck_fail "TG 已配置，但 SSH 通知未运行或未开机启用（菜单 3）"; fi
    elif [[ -n $(_tg_cfg_get "$TG_CONF" TG_BOT_TOKEN) ]]; then
        _ck_fail "TG 配置不完整或格式错误（菜单 3）"
    else _ck_warn "TG 尚未配置（可选，菜单 3）"; fi

    if [[ -f /etc/fail2ban/jail.d/sshd.conf ]]; then
        if systemctl is-active --quiet fail2ban && systemctl is-enabled --quiet fail2ban &&
            fail2ban-client status sshd >/dev/null 2>&1; then
            _ck_pass "Fail2Ban 运行中、开机启用，sshd jail 可用"
        else _ck_fail "Fail2Ban 服务或 sshd jail 未就绪（菜单 2 → 3）"; fi
    else _ck_warn "Fail2Ban SSH 防护尚未配置（菜单 2 → 3）"; fi

    port=$(_tg_cfg_get "$TCPING_CONFIG_FILE" PORT)
    if [[ -f $TCPING_CONFIG_FILE ]]; then
        if _tcping_listening "$port" && systemctl is-enabled --quiet "$TCPING_SERVICE_NAME" &&
            _fw_has_element tcping_ports "$port"; then
            _ck_pass "TCPing $port：服务、开机启动、监听和防火墙放行正常（未验证公网映射）"
        else _ck_fail "TCPing 服务/端口/开机启动/防火墙不一致（菜单 6 → 7）"; fi
    else _ck_warn "TCPing 尚未配置（菜单 6 → 7）"; fi

    if _is_container; then
        _ck_warn "容器时间由宿主机管理，跳过宿主 NTP 检查"
    elif [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]]; then
        _ck_pass "NTP 时间已同步"
    else _ck_warn "NTP 尚未同步，请检查时间同步服务"; fi

    local -a timers=(sync-timezone.timer vps-mgr-autoupdate.timer)
    if grep -q '^[0-9]' "$QUOTA_CONFIG" 2>/dev/null; then
        if [[ -f $QUOTA_DIR/.timer_disabled ]]; then _ck_warn "配额巡检已手动停用"
        else timers+=(quota-check.timer quota-daily.timer); fi
    fi
    if [[ -f /etc/apt/apt.conf.d/99vps-mgr-security-updates ]]; then
        if command -v unattended-upgrade >/dev/null && _security_updates_policy_ok; then
            _ck_pass "安全补丁策略正确：仅官方安全源，APT 不自行重启"
        else _ck_fail "安全补丁组件缺失、已停用或策略被覆盖（菜单 6 → 8）"; fi
        timers+=(apt-daily.timer apt-daily-upgrade.timer)
        if _security_updates_policy_ok && _security_reboot_enabled; then
            _ck_pass "按需重启已开启：上海时间 04:00，有待重启标记且包管理空闲时执行"
        else _ck_warn "按需重启未开启（菜单 6 → 8 → 1 启用）"; fi
        for unit in apt-daily.service apt-daily-upgrade.service; do
            state=$(systemctl show "$unit" -p ActiveState --value 2>/dev/null) || state=unknown
            started=$(systemctl show "$unit" -p ExecMainStartTimestamp --value 2>/dev/null) || started=""
            result=$(systemctl show "$unit" -p Result --value 2>/dev/null) || result=unknown
            if [[ $state == active || $state == activating ]]; then
                _ck_warn "$unit 正在执行，尚无本次完成结果"
            elif [[ $state == failed || $result != success ]]; then
                _ck_fail "$unit 最近任务失败或结果不可读（Result=$result）"
            elif [[ -z $started ]]; then
                _ck_warn "$unit 本次开机尚未执行，暂未验证实际自动更新"
            else
                _ck_pass "$unit 最近任务退出成功：$started（不等于已安装新补丁，详见 APT 日志）"
            fi
        done
    else _ck_warn "自动安全补丁尚未配置（菜单 6 → 8）"; fi
    for unit in "${timers[@]}"; do
        if systemctl is-active --quiet "$unit" && systemctl is-enabled --quiet "$unit"; then
            _ck_pass "$unit 已调度且开机启用"
        else _ck_fail "$unit 未运行或未开机启用"; fi
    done
    if [[ -f /etc/systemd/system/vps-mgr-fq.service ]]; then
        started=$(systemctl show vps-mgr-fq.service -p ExecMainStartTimestamp --value 2>/dev/null) || started=""
        result=$(systemctl show vps-mgr-fq.service -p Result --value 2>/dev/null) || result=unknown
        if [[ -n $started && $result == success ]] && systemctl is-enabled --quiet vps-mgr-fq.service; then
            _ck_pass "fq 开机恢复已成功执行（一次性任务结束后 inactive 正常）"
        else _ck_warn "fq 开机任务未执行成功或未启用；当前队列以上方实际检测为准"; fi
    fi
    if [[ -f /var/run/reboot-required ]]; then
        if _security_updates_policy_ok && _security_reboot_enabled; then _ck_warn "系统有待重启更新，上海时间 04:00 检查并按需重启"
        else _ck_warn "系统有待重启更新，请自行安排维护时间"; fi
    fi
}

do_check_all() {
    clear
    echo -e "${L_PURPLE}================================================${NC}"
    echo -e "${L_CYAN}         一键参数检测${NC}"
    echo -e "${L_PURPLE}================================================${NC}"

    local _ok=0 _warn=0 _fail=0

    _ck_pass() { echo -e "   ${GREEN}✓${NC}  $1"; _ok=$((_ok + 1)); }
    _ck_warn() { echo -e "   ${YELLOW}!${NC}  $1"; _warn=$((_warn + 1)); }
    _ck_fail() { echo -e "   ${RED}✗${NC}  $1"; _fail=$((_fail + 1)); }

    _ck_sysctl() {
        local key=$1 expect=$2 op=${3:-eq} label=${4:-$1}
        local val
        val=$(sysctl -n "$key" 2>/dev/null)
        if [ -z "$val" ]; then
            _ck_warn "${label}  →  无法读取（模块未加载?）"
            return
        fi
        local hit=0
        case $op in
            eq) [ "$val"  =  "$expect" ] && hit=1 ;;
            ge) [ "$val" -ge "$expect" ] && hit=1 ;;
            le) [ "$val" -le "$expect" ] && hit=1 ;;
        esac
        if [ $hit -eq 1 ]; then
            _ck_pass "${label}  =  ${val}"
        else
            _ck_fail "${label}  =  ${val}  （期望 ${op} ${expect}）"
        fi
    }

    # ── 1-5. sysctl 参数（依赖配置文件）────────────────────
    local _sysctl_conf="/etc/sysctl.d/99-custom-tuning.conf"
    if [ ! -f "$_sysctl_conf" ]; then
        echo -e "\n${L_BLUE}[ sysctl 配置 ]${NC}"
        _ck_fail "99-custom-tuning.conf 不存在，TCP/缓冲区/Conntrack 参数均未配置（请运行选项 1）"
    else
        _ck_pass_file() {
            # 同时验证配置文件内容 + 内核实际值，两者都对才算通过
            local key=$1 expect=$2 op=${3:-eq} label=${4:-$1}
            local live file_val hit_live=0 hit_file=0
            live=$(sysctl -n "$key" 2>/dev/null)
            file_val=$(awk -F'=' "/^[[:space:]]*${key//./\\.}[[:space:]]*=/{gsub(/ /,\"\",\$2); print \$2; exit}" "$_sysctl_conf" 2>/dev/null)

            # 检查配置文件中是否有此项
            if [ -z "$file_val" ]; then
                _ck_warn "${label}  →  配置文件中无此项（使用内核默认值 ${live:-?}）"
                return
            fi
            # 检查实际生效值
            if [ -z "$live" ]; then
                _ck_warn "${label}  →  无法读取内核值（模块未加载?）"
                return
            fi
            case $op in
                eq) [ "$live" = "$expect"  ] && hit_live=1; [ "$file_val" = "$expect"  ] && hit_file=1 ;;
                ge) [ "$live" -ge "$expect" ] && hit_live=1; [ "$file_val" -ge "$expect" ] && hit_file=1 ;;
                le) [ "$live" -le "$expect" ] && hit_live=1; [ "$file_val" -le "$expect" ] && hit_file=1 ;;
            esac
            if [ $hit_live -eq 1 ] && [ $hit_file -eq 1 ]; then
                _ck_pass "${label}  =  ${live}"
            elif [ $hit_file -eq 1 ] && [ $hit_live -eq 0 ]; then
                _ck_warn "${label}  →  配置文件正确(${file_val})，但内核实际值 ${live} 不符（需重载 sysctl）"
            else
                _ck_fail "${label}  =  ${live}  （配置值 ${file_val}，期望 ${op} ${expect}）"
            fi
        }

        echo -e "\n${L_BLUE}[ TCP 内核调优 ]${NC}"
        _ck_pass_file net.ipv4.tcp_congestion_control     bbr      eq  "拥塞控制"
        _ck_pass_file net.core.default_qdisc              fq       eq  "队列调度"
        _ck_pass_file net.ipv4.tcp_timestamps             1        eq  "tcp_timestamps"
        _ck_pass_file net.ipv4.tcp_tw_reuse               1        eq  "TIME_WAIT 复用"
        _ck_pass_file net.ipv4.tcp_syncookies             1        eq  "SYN Cookies"
        _ck_pass_file net.ipv4.ip_forward                 1        eq  "IP 转发"
        _ck_pass_file net.ipv4.tcp_slow_start_after_idle  0        eq  "慢启动(空闲后)"
        _ck_pass_file net.ipv4.tcp_ecn                    2        eq  "ECN (仅对端支持时启用)"
        _ck_pass_file net.ipv4.tcp_no_metrics_save        1        eq  "路由指标缓存"
        _ck_pass_file fs.file-max                         1000000  ge  "文件句柄上限"

        echo -e "\n${L_BLUE}[ Keepalive ]${NC}"
        _ck_pass_file net.ipv4.tcp_keepalive_time    600   le  "Keepalive 启动(s)"
        _ck_pass_file net.ipv4.tcp_keepalive_intvl   30    le  "Keepalive 间隔(s)"
        _ck_pass_file net.ipv4.tcp_keepalive_probes  5     le  "Keepalive 探测次数"

        echo -e "\n${L_BLUE}[ 故障检测 ]${NC}"
        _ck_pass_file net.ipv4.tcp_syn_retries     3   le  "SYN 重试次数"
        _ck_pass_file net.ipv4.tcp_retries2        8   ge  "数据重传容错下限"
        _ck_pass_file net.ipv4.tcp_orphan_retries  1   eq  "孤儿连接重试"
        _ck_pass_file net.ipv4.tcp_fin_timeout     20  le  "FIN 超时(s)"

        echo -e "\n${L_BLUE}[ 缓冲区 ]${NC}"
        _ck_pass_file net.core.rmem_max  8388608  ge  "最大读缓冲"
        _ck_pass_file net.core.wmem_max  8388608  ge  "最大写缓冲"

        echo -e "\n${L_BLUE}[ Conntrack ]${NC}"
        local _expected_ct
        _expected_ct=$(awk -F'=' '/nf_conntrack_max/{gsub(/ /,"",$2); print $2}' "$_sysctl_conf" 2>/dev/null)
        _expected_ct=${_expected_ct:-131072}
        _ck_pass_file net.netfilter.nf_conntrack_max                     "$_expected_ct"  ge  "Conntrack 上限"
        _ck_pass_file net.netfilter.nf_conntrack_tcp_timeout_established  3600  le  "ESTABLISHED 超时"
        _ck_pass_file net.netfilter.nf_conntrack_tcp_timeout_time_wait    30    le  "TIME_WAIT 超时"
        _ck_pass_file net.netfilter.nf_conntrack_tcp_timeout_fin_wait     30    le  "FIN_WAIT 超时"
        _ck_pass_file net.netfilter.nf_conntrack_tcp_timeout_close_wait   15    le  "CLOSE_WAIT 超时"
    fi

    # ── 6. BBR 模块 & XanMod 内核 ───────────────────────
    echo -e "\n${L_BLUE}[ BBR 模块 & 内核 ]${NC}"
    local _avail_cc _active_cc
    _avail_cc=$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || echo "")
    _active_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")
    # XanMod 内核检测
    if uname -r | grep -qi "xanmod"; then
        _ck_pass "XanMod 内核已运行 ($(uname -r | sed 's/-x64v.*//'))"
    else
        _ck_warn "未运行 XanMod 内核，x86_64 建议安装 XanMod 6.13+ 以获取 BBR v3（当前: $(uname -r)）"
    fi
    if echo "$_avail_cc" | grep -q "bbr"; then
        _ck_pass "BBR 在内核可用列表"
    else
        _ck_fail "BBR 不在内核可用列表（内核版本过低或模块未加载）"
    fi
    if [ "$_active_cc" = "bbr" ]; then
        local _bbr_ver_label=""
        [[ "$(_get_bbr_version)" == "v3" ]] && _bbr_ver_label=" (v3)" || _bbr_ver_label=" (v1)"
        _ck_pass "BBR${_bbr_ver_label} 当前激活"
    else
        _ck_fail "BBR 未激活（当前使用 ${_active_cc:-?}）"
    fi

    # ── 6.5. tc qdisc ─────────────────────────────────────
    echo -e "\n${L_BLUE}[ tc qdisc ]${NC}"
    local _def_if_ck _qdisc_info
    _def_if_ck=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
    if [ -n "$_def_if_ck" ] && command -v tc >/dev/null 2>&1; then
        _qdisc_info=$(tc qdisc show dev "$_def_if_ck" 2>/dev/null || true)
        if echo "$_qdisc_info" | grep -q '^qdisc fq '; then
            local _mr
            _mr=$(echo "$_qdisc_info" | grep '^qdisc fq ' | grep -oP 'maxrate \K[^ ]+' | sort -u | paste -sd, - || true)
            if tc -j qdisc show dev "$_def_if_ck" | jq -e '
                [.[] | select(.kind != "ingress" and .kind != "clsact")] |
                any(.kind == "fq") and all(.kind == "mq" or
                    (.kind == "fq" and .options.flow_limit == 250 and (.options.maxrate // 0) > 0))' >/dev/null; then
                _ck_pass "qdisc fq 已生效（含多队列叶子）→ ${_def_if_ck}  maxrate=${_mr}"
            else
                _ck_warn "已有 fq，但部分队列或 maxrate/flow_limit 未完整配置（菜单 6 → 2）"
            fi
        else
            _ck_warn "qdisc 未使用 fq（当前: ${_qdisc_info:-未知}），BBR 重传优化可能未生效"
        fi
    else
        _ck_warn "无法检测 tc qdisc（tc 未安装或无默认路由）"
    fi

    # ── 7. IPv6 ──────────────────────────────────────────
    echo -e "\n${L_BLUE}[ IPv6 ]${NC}"
    if [ -f "/etc/sysctl.d/99-disable-ipv6.conf" ]; then
        _ck_sysctl net.ipv6.conf.all.disable_ipv6 1 eq "IPv6 已禁用"
    else
        _ck_warn "IPv6 未禁用（若需禁用请在菜单 6 → 3 切换）"
    fi

    # ── 8. Swap ──────────────────────────────────────────
    echo -e "\n${L_BLUE}[ Swap ]${NC}"
    local _swap_kb
    _swap_kb=$(grep SwapTotal /proc/meminfo | awk '{print $2}')
    if [ "${_swap_kb:-0}" -gt 0 ]; then
        _ck_pass "Swap 已启用 $((_swap_kb / 1024)) MB"
    else
        _ck_warn "未启用 Swap（物理内存充足时可忽略）"
    fi

    # ── 9. 文件描述符 ────────────────────────────────────
    echo -e "\n${L_BLUE}[ 文件描述符 ]${NC}"
    # '*' 在 limits.conf 中不匹配 root，需同时检测 root 专属条目
    local _fd_val=""
    _fd_val=$(grep -rE '^(root|\*)\s+soft\s+nofile' \
        /etc/security/limits.conf /etc/security/limits.d/ 2>/dev/null \
        | awk '{print $NF}' | sort -n | tail -1 || true)
    if [ -n "$_fd_val" ]; then
        if [ "${_fd_val:-0}" -ge 512000 ]; then
            _ck_pass "limits.conf soft nofile = ${_fd_val}"
        else
            _ck_fail "limits.conf soft nofile = ${_fd_val}（期望 >= 512000，请重新运行选项 1 一键初始化）"
        fi
    else
        _ck_fail "limits.conf 未配置 nofile（请重新运行选项 1 一键初始化）"
    fi
    # 检查当前会话实际生效值
    local _ulimit_cur
    _ulimit_cur=$(ulimit -Sn 2>/dev/null || echo "unknown")
    if [[ "$_ulimit_cur" == "unlimited" ]] || { [[ "$_ulimit_cur" =~ ^[0-9]+$ ]] && [ "$_ulimit_cur" -ge 512000 ]; }; then
        _ck_pass "当前会话 ulimit -n = ${_ulimit_cur}"
    else
        _ck_warn "当前会话 ulimit -n = ${_ulimit_cur}（重新登录后自动生效）"
    fi

    # ── 10. DNS ──────────────────────────────────────────
    echo -e "\n${L_BLUE}[ DNS ]${NC}"
    local _dns_servers
    _dns_servers=$(awk '$1 == "nameserver" {print $2}' /etc/resolv.conf 2>/dev/null | sort -u | paste -sd' ' -) || _dns_servers=""
    case $_dns_servers in
        '8.8.4.4 8.8.8.8') _ck_pass "DNS 已配置（Google: 8.8.8.8 / 8.8.4.4）" ;;
        '1.0.0.1 1.1.1.1') _ck_pass "DNS 已配置（Cloudflare: 1.1.1.1 / 1.0.0.1）" ;;
        '1.1.1.1 8.8.8.8 94.140.14.14') _ck_pass "DNS 已配置（旧版混合 DNS）" ;;
        *) _ck_fail "DNS 配置未匹配 Google / Cloudflare，请检查 /etc/resolv.conf" ;;
    esac
    if [ -L /etc/resolv.conf ]; then
        _ck_warn "resolv.conf 是符号链接，chattr +i 无效（请运行选项 1 重新初始化）"
    else
        local _res_attrs
        _res_attrs=$(lsattr /etc/resolv.conf 2>/dev/null | awk '{print $1}')
        if echo "$_res_attrs" | grep -q "i"; then
            _ck_pass "resolv.conf 已锁定（chattr +i）"
        else
            _ck_warn "resolv.conf 未锁定，可能被 DHCP/cloud-init 覆盖"
        fi
    fi

    # ── 11. 防火墙 ───────────────────────────────────────
    echo -e "\n${L_BLUE}[ 防火墙 ]${NC}"
    local fw_json
    if fw_json=$(nft -j list table inet "$FW_TABLE" 2>/dev/null); then
        if jq -e '.nftables[].chain? | select(.name=="input" and .policy=="drop")' <<< "$fw_json" >/dev/null; then
            _ck_pass "nftables IPv4/IPv6 INPUT 默认 DROP"
        else
            _ck_fail "nftables INPUT 策略异常"
        fi
        local port
        while read -r port; do
            if _fw_has_element ssh_ports "$port"; then _ck_pass "SSH $port 已放行"
            else _ck_fail "SSH $port 未放行"; fi
        done < <(get_current_ssh_port | tr ',' '\n')
        if [[ -s "$FW_CONF" ]] && systemctl is-enabled --quiet "$FW_SERVICE"; then
            _ck_pass "本脚本防火墙开机恢复已启用"
        else
            _ck_fail "防火墙保存/开机恢复未就绪（菜单 5 → 1 修复）"
        fi
    else
        _ck_fail "无法读取本脚本 nftables 表（未初始化或无权限）"
    fi

    # ── 12. 代理服务 ─────────────────────────────────────
    echo -e "\n${L_BLUE}[ 代理服务 ]${NC}"
    local _proxy_found=0
    if [ -f "/usr/local/bin/snell-server" ]; then
        _proxy_found=1
        if systemctl list-units --type=service --state=active 'snell@*' --no-legend 2>/dev/null | grep -q 'snell@'; then
            _ck_pass "Snell 运行中"
        else
            _ck_warn "Snell 已安装但未运行"
        fi
    fi
    if [ -x "/usr/local/bin/sing-box" ]; then
        _proxy_found=1
        if systemctl is-active --quiet sing-box 2>/dev/null; then
            _ck_pass "sing-box 运行中"
        else
            _ck_warn "sing-box 已安装但未运行"
        fi
    fi
    if [ -f "/usr/local/bin/realm" ]; then
        _proxy_found=1
        if systemctl is-active --quiet realm 2>/dev/null; then
            _ck_pass "Realm 运行中"
        else
            _ck_warn "Realm 已安装但未运行"
        fi
    fi
    [ $_proxy_found -eq 0 ] && _ck_warn "未检测到代理服务（Snell/SS/Realm）"

    echo -e "\n${L_BLUE}[ 监控、定时任务 & 安全补丁 ]${NC}"
    _check_runtime_services

    # ── 汇总 ─────────────────────────────────────────────
    local _total
    _total=$((_ok + _warn + _fail))
    echo -e "\n${L_PURPLE}================================================${NC}"
    printf "  检测项目: ${WHITE}%-4s${NC}  ${GREEN}通过: %-4s${NC}  ${YELLOW}警告: %-4s${NC}  ${RED}失败: %-4s${NC}\n" \
        "$_total" "$_ok" "$_warn" "$_fail"
    if [ $_fail -eq 0 ] && [ $_warn -eq 0 ]; then
        echo -e "  ${GREEN}所有参数均已正确配置！${NC}"
    elif [ $_fail -eq 0 ]; then
        echo -e "  ${YELLOW}存在 ${_warn} 个警告项，核心配置正常。${NC}"
    else
        echo -e "  ${RED}存在 ${_fail} 个失败项，请按提示重新运行对应选项修复。${NC}"
    fi
    echo -e "${L_PURPLE}================================================${NC}"
    # N-02: 清理内嵌函数，避免其串漏到全局命名空间后引用已销毁的局部计数器
    unset -f _ck_pass _ck_warn _ck_fail _ck_sysctl _ck_pass_file
}


# 开放单个协议端口（幂等：已存在则不重复添加）
_firewall_open_port() {
    [[ $1 == tcp || $1 == udp ]] || return 1
    _fw_element add "${1}_ports" "$2"
}


# ==============================================================================
# 一键初始化 & 系统更新
# ==============================================================================

# fq maxrate 限制单流，不是整机总带宽；小带宽不得被抬高到 100Mbps。
_fq_maxrate_mbps() {
    [[ "${1:-}" =~ ^[0-9]+$ ]] || return 1
    local bw_mbps=$((10#$1))
    (( bw_mbps > 0 )) || return 1
    if (( bw_mbps > 1200 )); then
        printf '%s\n' "$(( bw_mbps * 98 / 100 ))"
    else
        printf '%s\n' "$bw_mbps"
    fi
}

do_retune_bandwidth() {
    _is_container && { msg_warn "容器不执行宿主网络调优"; return 1; }
    clear
    echo -e "${L_BLUE}=== 带宽重调 (sysctl + tc) ===${NC}"
    echo
    local _def_if
    _def_if=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
    local _cur_rmem; _cur_rmem=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
    local _cur_maxrate="?"
    [ -n "$_def_if" ] && _cur_maxrate=$(tc qdisc show dev "$_def_if" 2>/dev/null | grep -oP 'maxrate \K[^ ]+' || echo "?")
    local _cur_bw_est
    # 复用已确认的带宽，不从单流 maxrate 倒推（旧版的小带宽下限会产生误差）。
    _cur_bw_est=$(sed -nE 's/^# 动态调优 \| 带宽: ([0-9]+)Mbps \|.*$/\1/p' \
        /etc/sysctl.d/99-custom-tuning.conf 2>/dev/null) || _cur_bw_est=""
    local _bw_default="1000"
    [[ "$_cur_bw_est" =~ ^[0-9]+$ ]] && _bw_default="$_cur_bw_est"
    echo -e "  当前 rmem_max  : ${CYAN}$(( _cur_rmem / 1048576 )) MB${NC}"
    echo -e "  当前单流上限  : ${CYAN}${_cur_maxrate}${NC}  (已配置带宽 ${CYAN}${_cur_bw_est:-未知} Mbps${NC})"
    echo
    echo -e "  填入实际物理端口带宽，重算缓冲区和 fq 单流上限；不限制整机聚合带宽"
    echo -ne "${L_PURPLE}输入新带宽 Mbps [${_bw_default}]: ${NC}"
    local bw_mbps; read -r bw_mbps
    bw_mbps="${bw_mbps:-${_bw_default}}"
    if ! [[ "$bw_mbps" =~ ^[0-9]+$ ]] || [ "$bw_mbps" -lt 10 ]; then
        echo -e "${RED}✗ 无效输入（需为正整数 Mbps）${NC}"; return 1
    fi
    local _pmem_mb; _pmem_mb=$(_effective_mem_mb)
    local _cc; _cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo bbr)
    echo -e "${L_PURPLE}请选择机器角色:${NC}"
    echo -e "  ${L_PURPLE}[1]${NC} 优化线路 (中转/高并发, 池均分防单连接吃爆)"
    echo -e "  ${L_PURPLE}[2]${NC} 落地     (低并发/单连接给满 BDP)  ${GREEN}[默认]${NC}"
    echo -ne "${L_PURPLE}请选择 [2]: ${NC}"
    local _role_in; read -r _role_in
    local _role="edge"; [ "$(echo "$_role_in" | tr -d '[:space:]')" = "1" ] && _role="transit"

    echo -e "\n${L_BLUE}[ 1/3 ] 重新计算 sysctl 参数 (角色: ${_role})${NC}"
    _calc_sysctl_params "$_pmem_mb" "$bw_mbps" "$_role"
    _write_sysctl_conf "$bw_mbps" "$_pmem_mb" "$_cc" && _apply_tuning_sysctl || return 1
    echo -e "  ${GREEN}✓ sysctl 已更新并验证生效${NC}"
    echo -e "    rmem_max     = ${CYAN}$(( _P_RMEM_MAX / 1048576 )) MB${NC}"
    echo -e "    tcp_rmem mid = ${CYAN}$(( _P_TCP_RMEM_MID / 1048576 )) MB${NC}"

    echo -e "\n${L_BLUE}[ 2/3 ] 更新 tc qdisc${NC}"
    local _fq_maxrate
    _fq_maxrate=$(_fq_maxrate_mbps "$bw_mbps") || return 1
    _apply_fq "$_def_if" "$_fq_maxrate" || return 1
    _persist_fq "$_fq_maxrate" || return 1
    echo -e "  ${GREEN}✓ fq 开机配置已更新${NC}"
    echo
    echo -e "${GREEN}✓ 带宽重调完成${NC}  新带宽: ${CYAN}${bw_mbps} Mbps${NC}  tc maxrate: ${CYAN}${_fq_maxrate}Mbit${NC}  rmem_max: ${CYAN}$(( _P_RMEM_MAX / 1048576 ))MB${NC}"
}

_is_container() { systemd-detect-virt --container --quiet 2>/dev/null; }

_effective_mem_mb() {
    local bytes limit file
    bytes=$(awk '/^MemTotal:/ {printf "%.0f", $2*1024}' /proc/meminfo)
    for file in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
        [[ -r $file ]] || continue
        read -r limit < "$file"
        if [[ $limit =~ ^[0-9]+$ && ${#limit} -lt 19 ]] && (( limit > 0 && limit < bytes )); then bytes=$limit; fi
    done
    printf '%s\n' "$((bytes / 1048576))"
}

do_quick_init() { _do_full_init; }

_apply_fq() {
    local iface=$1 rate=$2 kind data root parent
    [[ -n $iface && $rate =~ ^[0-9]+$ ]] && ((rate > 0)) || return 1
    _is_container && { msg_warn "容器不自动调整 qdisc"; return 1; }
    data=$(tc -j qdisc show dev "$iface") || return 1
    kind=$(jq -r '.[] | select(.root == true) | .kind' <<< "$data") || return 1
    case "$kind" in
        # 内核默认队列的 handle 为 0:，change 无法修改；replace 同时支持创建和原位更新。
        ""|noqueue|fq|fq_codel) tc qdisc replace dev "$iface" root fq maxrate "${rate}mbit" flow_limit 250 ;;
        mq)
            root=$(jq -r '.[] | select(.root == true) | .handle' <<< "$data")
            # 保留多队列根，只调整其直接叶子；先检查全部叶子，避免碰到自定义调度时只改一半。
            # tc 将默认 mq 的 0:1 简写为 :1，匹配时补回主句柄 0。
            jq -e --arg root "$root" '
                [.[] | select(.parent? | strings | sub("^:"; "0:") | startswith($root))] |
                length > 0 and all(.kind == "fq" or .kind == "fq_codel")' <<< "$data" >/dev/null || {
                msg_warn "mq 含自定义/未知叶子队列，未修改；请手动检查 tc qdisc"; return 1;
            }
            # 默认 mq 0: 未注册可寻址句柄；仅重建全为隐式叶子的默认根，仍保留 mq。
            if [[ $root == "0:" ]]; then
                jq -e '[.[] | select(.parent? | strings | test("^0?:"))] | all(.handle == "0:")' <<< "$data" >/dev/null || {
                    msg_warn "默认 mq 含已配置的叶子句柄，未修改；请手动检查 tc qdisc"; return 1;
                }
                tc qdisc replace dev "$iface" root mq || return 1
                tc -j qdisc show dev "$iface" | jq -e 'any(.root == true and .kind == "mq" and .handle != "0:")' >/dev/null || return 1
                _apply_fq "$iface" "$rate"
                return
            fi
            while read -r parent; do
                tc qdisc replace dev "$iface" parent "$parent" fq maxrate "${rate}mbit" flow_limit 250 || return 1
            done < <(jq -r --arg root "$root" '.[] | select(.parent? | strings | sub("^:"; "0:") | startswith($root)) | .parent' <<< "$data") ;;
        *) msg_warn "保留已有 qdisc=$kind；未替换"; return 1 ;;
    esac
}

_persist_fq() {
    local script; script=$(realpath "$0")
    [[ $script != *$'\n'* && $script != *'"'* && $script != *'%'* ]] || return 1
    [[ $1 =~ ^[0-9]+$ ]] && (( $1 > 0 )) || return 1
    cat > /etc/systemd/system/vps-mgr-fq.service <<EOF
[Unit]
Description=VPS Manager fq tuning
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
ExecStart=/bin/bash "$script" apply-fq "$1"
[Install]
WantedBy=multi-user.target
EOF
    # 开机和网络重新上线共用同一个 oneshot，不覆盖管理员的其他网络钩子。
    local hook
    for hook in /etc/network/if-up.d/vps-mgr-fq /etc/networkd-dispatcher/routable.d/vps-mgr-fq /etc/NetworkManager/dispatcher.d/90-vps-mgr-fq; do
        [[ -d ${hook%/*} ]] || continue
        printf '%s\n' '#!/bin/sh' 'case "${2:-up}" in up|dhcp4-change|connectivity-change) systemctl start --no-block vps-mgr-fq.service ;; esac' > "$hook" || return 1
        chmod 755 "$hook" || return 1
    done
    systemctl daemon-reload && systemctl enable vps-mgr-fq.service --quiet
}

do_system_update() {
    clear
    echo -e "${L_BLUE}=== 系统更新 ===${NC}"
    echo

    local _kernel_before
    _kernel_before=$(uname -r)

    echo -e "${L_BLUE}[ 1/2 ] apt update${NC}"
    apt-get update || { echo -e "${RED}✗ apt update 失败${NC}"; return 1; }

    echo -e "\n${L_BLUE}[ 2/2 ] apt upgrade${NC}"
    # 内核元包每次升级依赖新的 image/header 包；允许新增依赖，但不允许自动移除包。
    DEBIAN_FRONTEND=noninteractive apt-get upgrade --with-new-pkgs -y || { echo -e "${RED}✗ apt upgrade 失败${NC}"; return 1; }
    echo -e "\n${GREEN}✓ 系统更新完成${NC}"

    # 检测是否有新内核
    local _need_reboot=0 _new_kernel=""
    [ -f /var/run/reboot-required ] && _need_reboot=1
    _new_kernel=$(dpkg -l 'linux-image-*' 2>/dev/null \
        | awk '/^ii/{print $2}' | sed 's/linux-image-//' \
        | grep -v 'dbg\|devel' | grep -E '^[0-9]' | sort -V | tail -1 || true)
    [ -n "$_new_kernel" ] && [ "$_new_kernel" != "$_kernel_before" ] && _need_reboot=1

    if [ $_need_reboot -eq 1 ]; then
        echo
        echo -e "${YELLOW}━━ 系统有待生效更新，需要重启 ━━${NC}"
        echo -e "  当前运行: ${CYAN}${_kernel_before}${NC}"
        [ -n "$_new_kernel" ] && [ "$_new_kernel" != "$_kernel_before" ] && \
            echo -e "  已安装:   ${GREEN}${_new_kernel}${NC}"
        [ -f /var/run/reboot-required.pkgs ] && \
            echo -e "  相关包:   ${WHITE}$(tr '\n' ' ' < /var/run/reboot-required.pkgs)${NC}"
        if _confirm_reboot; then
            for _i in 3 2 1; do printf "\r${GREEN}%d 秒后重启...${NC}" $_i; sleep 1; done
            echo; reboot || return 1
        fi
    else
        echo -e "  ${GREEN}未检测到待重启的更新${NC}"
    fi
}

_security_updates_policy_ok() {
    local policy
    policy=$(apt-config dump) || return 1
    grep -Fqx 'Unattended-Upgrade::Origins-Pattern:: "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";' <<< "$policy" &&
        grep -Fqx 'Unattended-Upgrade::Origins-Pattern:: "origin=Ubuntu,archive=${distro_codename}-security,label=Ubuntu";' <<< "$policy" &&
        [[ $(grep -Ec '^Unattended-Upgrade::(Allowed-Origins|Origins-Pattern)::' <<< "$policy") == 2 ]] &&
        grep -Fqx 'Unattended-Upgrade::Automatic-Reboot "false";' <<< "$policy" &&
        grep -Fqx 'APT::Periodic::Unattended-Upgrade "1";' <<< "$policy" &&
        grep -Fqx 'APT::Periodic::Update-Package-Lists "1";' <<< "$policy" &&
        grep -Fqx 'APT::Periodic::Verbose "1";' <<< "$policy" &&
        grep -Fqx 'APT::Periodic::Enable "1";' <<< "$policy"
}

_security_reboot_enabled() {
    systemctl is-enabled --quiet vps-mgr-security-reboot.timer &&
        systemctl is-active --quiet vps-mgr-security-reboot.timer
}

_security_updates_reboot() {
    [[ -f /var/run/reboot-required ]] || return 0
    _security_updates_policy_ok && _security_reboot_enabled || return 0
    [[ $(TZ="$TZ_DEFAULT" date +%H:%M) == 04:00 ]] || return 0
    local unit state
    for unit in apt-daily.service apt-daily-upgrade.service; do
        state=$(systemctl show "$unit" --property=ActiveState --value) || return 1
        if [[ $state != inactive ]]; then
            msg_warn "$unit 状态为 $state，跳过本次重启，下一次上海时间 04:00 再检查"
            return 0
        fi
    done
    # APT/dpkg use POSIX locks, while apt.systemd.daily uses flock; hold both through reboot submission.
    python3 - <<'SECURITY_REBOOT_PY'
import contextlib
import fcntl
import os
import subprocess
import sys

locks = [
    ("/var/lib/apt/daily_lock", fcntl.flock),
    ("/var/lib/dpkg/lock-frontend", fcntl.lockf),
    ("/var/lib/dpkg/lock", fcntl.lockf),
    ("/var/lib/apt/lists/lock", fcntl.lockf),
    ("/var/cache/apt/archives/lock", fcntl.lockf),
    ("/var/run/unattended-upgrades.lock", fcntl.lockf),
]
with contextlib.ExitStack() as stack:
    for path, lock in locks:
        try:
            fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o640)
            stack.callback(os.close, fd)
            lock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("包管理正在运行，跳过重启；下一次上海时间 04:00 再检查")
            sys.exit(0)
        except OSError as error:
            print(f"无法确认包管理锁，取消重启：{error}", file=sys.stderr)
            sys.exit(1)
    audit = subprocess.run(["dpkg", "--audit"], capture_output=True, text=True, timeout=30)
    if audit.returncode or audit.stdout.strip() or audit.stderr.strip():
        print("软件包安装状态不完整或无法确认，跳过重启；请检查 dpkg --audit")
        sys.exit(0)
    if os.path.isfile("/var/run/reboot-required"):
        print("系统更新待重启，提交上海时间 04:00 的按需重启", flush=True)
        subprocess.run(["systemctl", "reboot"], check=True)
SECURITY_REBOOT_PY
}

_install_security_updates() {
    local distro script config=/etc/apt/apt.conf.d/99vps-mgr-security-updates tmp
    distro=$(_tg_cfg_get /etc/os-release ID)
    [[ $distro == debian || $distro == ubuntu ]] || { msg_error "自动安全更新仅支持 Debian/Ubuntu"; return 1; }
    if [[ ! -r /usr/share/zoneinfo/Asia/Shanghai ]]; then
        _apt_quiet "安装上海时区数据" install -y -qq tzdata || return 1
        [[ -r /usr/share/zoneinfo/Asia/Shanghai ]] || { msg_error "缺少上海时区数据，未启用安全更新定时器"; return 1; }
    fi
    script=$(realpath "$0") || return 1
    [[ $script != *$'\n'* && $script != *'"'* && $script != *'%'* && $script != *'\'* && $script != *'$'* ]] || return 1
    # 先原子写入限制策略，再安装/启用，避免首次启用时短暂使用发行版的宽泛默认策略。
    tmp=$(mktemp -d /etc/apt/apt.conf.d/.vps-security.XXXXXX) || return 1
    [[ ! -f $config ]] || cp -p "$config" "$tmp/previous" || { rm -rf "$tmp"; return 1; }
    if ! cat > "$tmp/config" <<'SECURITY_APT'
// Managed by vps-mgr: official security pockets only; reboot is handled by a separate Shanghai timer.
#clear Unattended-Upgrade::Allowed-Origins;
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Origins-Pattern {
    "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
    "origin=Ubuntu,archive=${distro_codename}-security,label=Ubuntu";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "false";
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::Verbose "1";
SECURITY_APT
    then rm -rf "$tmp"; return 1; fi
    if ! { chmod 644 "$tmp/config" && mv "$tmp/config" "$config"; } || ! _security_updates_policy_ok; then
        if [[ -f $tmp/previous ]]; then cp -p "$tmp/previous" "$config" || return 1
        else rm -f "$config"; fi
        rm -rf "$tmp"; msg_error "安全更新配置未通过校验，已撤回；请检查其他 APT 配置是否覆盖策略"; return 1
    fi
    rm -rf "$tmp"
    command -v unattended-upgrade >/dev/null || _apt_quiet "安装安全补丁组件" install -y -qq unattended-upgrades || return 1
    _security_updates_policy_ok || { msg_error "软件包安装后安全更新策略不一致，请检查 APT 配置"; return 1; }
    mkdir -p /etc/systemd/system/apt-daily.service.d /etc/systemd/system/apt-daily-upgrade.service.d || return 1
    cat > /etc/systemd/system/vps-mgr-security-update-alert.service <<EOF || return 1
[Unit]
Description=Notify about APT security update failures
[Service]
Type=oneshot
ExecStart=/bin/bash "$script" security-update-notify failed
EOF
    cat > /etc/systemd/system/apt-daily.service.d/vps-mgr-notify.conf <<EOF || return 1
[Unit]
OnFailure=vps-mgr-security-update-alert.service
[Service]
ExecStartPost=-/bin/bash "$script" security-update-notify download
EOF
    cat > /etc/systemd/system/apt-daily-upgrade.service.d/vps-mgr-notify.conf <<EOF || return 1
[Unit]
OnFailure=vps-mgr-security-update-alert.service
[Service]
ExecStartPre=-/usr/bin/touch /run/vps-mgr-security-update.started
ExecStartPost=-/bin/bash "$script" security-update-notify completed
EOF
    cat > /etc/systemd/system/vps-mgr-security-reboot.service <<EOF || return 1
[Unit]
Description=Reboot for pending system updates at 04:00 Asia/Shanghai
ConditionPathExists=/var/run/reboot-required
[Service]
Type=oneshot
ExecStart=/bin/bash "$script" security-update-reboot
EOF
    cat > /etc/systemd/system/vps-mgr-security-reboot.timer <<EOF || return 1
[Unit]
Description=Check pending system reboot daily at 04:00 Asia/Shanghai
[Timer]
OnCalendar=*-*-* 04:00:00 Asia/Shanghai
AccuracySec=1s
RandomizedDelaySec=0
Persistent=false
Unit=vps-mgr-security-reboot.service
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload && systemctl enable --now apt-daily.timer apt-daily-upgrade.timer --quiet &&
        systemctl is-active --quiet apt-daily.timer && systemctl is-active --quiet apt-daily-upgrade.timer &&
        systemctl is-enabled --quiet apt-daily.timer && systemctl is-enabled --quiet apt-daily-upgrade.timer || return 1
    if ! systemctl enable --now vps-mgr-security-reboot.timer --quiet || ! _security_reboot_enabled; then
        systemctl disable --now vps-mgr-security-reboot.timer >/dev/null 2>&1 || true
        return 1
    fi
    msg_success "系统安全更新已启用（官方安全补丁；待重启时上海时间 04:00 自动重启，包管理忙则顺延；更新可能重启服务）"
}

_security_updates_notify() {
    local mode=${1:-completed} failed=0 reboot_needed=0 scheduled=0 started since key notice node
    [[ $mode == completed || $mode == download || $mode == failed ]] || return 1
    [[ $mode != failed ]] || failed=1
    # 原生 APT 日任务会吞掉部分失败退出码；只看当前 systemd invocation 的摘要。
    if [[ -n ${INVOCATION_ID:-} ]] && journalctl --no-pager -o cat "_SYSTEMD_INVOCATION_ID=$INVOCATION_ID" 2>/dev/null |
        grep -E '\(error\)|error encountered in cron job' >/dev/null; then failed=1; fi
    started=$(stat -c %Y /run/vps-mgr-security-update.started 2>/dev/null) || started=0
    # apt.systemd.daily 有时吞掉 unattended-upgrade 的退出码，因此也检查本次日志错误。
    if [[ $mode == completed ]] && (( started > 0 )) && [[ -f /var/log/unattended-upgrades/unattended-upgrades.log ]]; then
        since=$(date -d "@$started" '+%Y-%m-%d %H:%M:%S') || return 1
        if awk -v since="$since" '
            /^[0-9][0-9][0-9][0-9]-/ {stamp=substr($0,1,19)}
            stamp>=since && /ERROR|Traceback/ {bad=1} END {exit !bad}' \
            /var/log/unattended-upgrades/unattended-upgrades.log; then failed=1; fi
    fi
    [[ ! -f /var/run/reboot-required ]] || reboot_needed=1
    (( failed || reboot_needed )) || return 0
    _tg_resolve_channel update
    if _security_updates_policy_ok && _security_reboot_enabled; then scheduled=1; fi
    key="$(TZ="$TZ_DEFAULT" date +%F):${TG_CHAT_ID}:${TG_THREAD_ID}:$scheduled:$failed:$reboot_needed"
    [[ ! -f $WORK_DIR/security-update.notice || $(cat "$WORK_DIR/security-update.notice") != "$key" ]] || return 0
    node=$(get_node_id)
    notice="🔧 #系统安全更新 ${node}"
    (( failed == 0 )) || notice+=$'\n⚠️ APT/安全补丁安装失败，请检查 apt-daily、apt-daily-upgrade 日志及 /var/log/unattended-upgrades/'
    if (( reboot_needed )); then
        if (( scheduled )); then
            notice+=$'\n⟳ 系统更新待重启生效，已安排上海时间 04:00 检查并自动重启；包管理忙或异常则顺延，关机期间错过不补执行。'
        else notice+=$'\n⟳ 系统更新待重启生效；定时重启未启用，请自行安排维护，或在菜单 6 → 8 → 1 启用。'; fi
    fi
    log_message WARN "$notice"
    [[ -n $TG_BOT_TOKEN && -n $TG_CHAT_ID && $TG_THREAD_ID =~ ^[1-9][0-9]*$ ]] || return 0
    send_telegram "$notice" "" plain || return 1
    mkdir -p "$WORK_DIR" && (umask 077; printf '%s\n' "$key" > "$WORK_DIR/security-update.notice")
}

_security_updates_menu() {
    local choice config=/etc/apt/apt.conf.d/99vps-mgr-security-updates
    printf '\n=== 系统安全补丁 ===\n'
    if _security_updates_policy_ok && systemctl is-active --quiet apt-daily.timer &&
        systemctl is-active --quiet apt-daily-upgrade.timer && systemctl is-enabled --quiet apt-daily.timer &&
        systemctl is-enabled --quiet apt-daily-upgrade.timer; then
        printf '状态：官方安全更新已启用\n'
    else printf '状态：未启用或策略/定时器不完整\n'; fi
    if _security_updates_policy_ok && _security_reboot_enabled; then
        printf '按需重启：上海时间 04:00，仅有待重启标记且包管理空闲时执行\n'
    else printf '按需重启：未启用\n'; fi
    [[ ! -f /var/run/reboot-required ]] || msg_warn "系统存在待重启更新"
    printf '1. 启用 / 修复（含上海时间 04:00 按需重启）\n2. 停止后续自动安装和定时重启（保留软件源更新）\n0. 返回\n'
    read -rp '选择: ' choice || return 0
    case $choice in
        1) _install_security_updates ;;
        2) [[ -f $config ]] || { msg_warn "没有本脚本的安全更新配置，未修改其他配置"; return 1; }
           sed -i 's/APT::Periodic::Unattended-Upgrade "1";/APT::Periodic::Unattended-Upgrade "0";/' "$config" || return 1
           apt-config dump | grep -Fx 'APT::Periodic::Unattended-Upgrade "0";' >/dev/null || {
               msg_error "停用策略被其他 APT 配置覆盖，请检查 apt-config dump"; return 1;
           }
           systemctl disable --now vps-mgr-security-reboot.timer >/dev/null 2>&1 || {
               if systemctl cat vps-mgr-security-reboot.timer >/dev/null 2>&1; then return 1; fi
           }
           msg_info "已停止后续自动安装和定时重启；正在进行的 APT 任务不会被中断" ;;
    esac
}

_install_dhcp_dns_hook() {
    local dir=/etc/dhcp/dhclient-enter-hooks.d tmp
    mkdir -p "$dir" || return 1
    tmp=$(mktemp "$dir/.vps-mgr-dns.XXXXXX") || return 1
    if ! cat > "$tmp" <<'EOF'
#!/bin/sh
# 只跳过本脚本已锁定 DNS 的写入，不改 DHCP 地址、路由或续租流程。
if [ -f /etc/resolv.conf ] && [ ! -L /etc/resolv.conf ] &&
    grep -qxF '# Managed by vps-mgr DNS' /etc/resolv.conf &&
    lsattr -d /etc/resolv.conf 2>/dev/null | grep -qE '^[^[:space:]]*i'; then
    make_resolv_conf() { :; }
fi
EOF
    then rm -f "$tmp"; return 1; fi
    chmod 644 "$tmp" && mv -T "$tmp" "$dir/zz-vps-mgr-dns" || { rm -f "$tmp"; return 1; }
}

_do_full_init() {
    check_system || return 1
    local _container=0 _ok_ipv6=0 _ok_tcping=0 _ok_update=0 _ok_swap=1 _ok_security=0
    _is_container && _container=1
    clear
    echo -e "${L_PURPLE}══════════════════════ 一键初始化 ══════════════════════${NC}"
    if (( _container )); then
        msg_info "检测到共享内核容器：保留完整用户态功能，跳过换内核、Swap 和宿主网络调优"
    fi

    local _ok_sys=0 _ok_net=0 _ok_f2b=0 _ok_tg=0 _ok_name=1
    local _net_bw=0 _rmem_mb=0 _cc="cubic"
    local _xanmod_done=0 _xanmod_pkg="" _xanmod_avx="" _cpu_level
    local _init_srv_name=""

    echo -e "\n${L_BLUE}── [1/8] 默认关闭 IPv6 ─────────────────────────────────${NC}"
    if _write_disable_ipv6_conf; then _ok_ipv6=1
    elif (( _container )); then msg_warn "IPv6 未禁用（权限或 IPv6 SSH 限制），继续安装其他功能"
    else return 1; fi

    # ── [2/8] 系统更新 & 依赖安装 ───────────────────────────
    echo -e "\n${L_BLUE}── [2/8] 系统更新 & 依赖安装 ──────────────────────────${NC}"

    if ! check_package_manager_lock; then return 1; fi

    local _dns_pkg="dnsutils"
    apt-cache show bind9-dnsutils >/dev/null 2>&1 && _dns_pkg="bind9-dnsutils"
    local _qi_deps=(
        curl wget ca-certificates apt-transport-https openssl
        unzip zip tar gzip xz-utils jq gnupg gnupg2 lsb-release
        bc net-tools iproute2 iputils-ping "$_dns_pkg" vim nano htop tree lsof
        screen psmisc bsdmainutils nftables python3 util-linux logrotate
        mtr-tiny iperf3 isc-dhcp-client conntrack procps systemd-timesyncd
        socat netcat-openbsd fail2ban python3-systemd tzdata
    )


    local _step_ok=1
    _apt_quiet "更新软件源" update -qq && echo -e "  ${GREEN}✓ 更新软件源${NC}" || _step_ok=0

    _apt_quiet "升级系统组件" upgrade --with-new-pkgs -y -qq && echo -e "  ${GREEN}✓ 升级系统组件${NC}" || _step_ok=0

    local _to_install=() _pkg _qi_installed=0 _qi_notfound=0
    if apt-cache show software-properties-common >/dev/null 2>&1; then
        if ! dpkg-query -W -f='${Status}' "software-properties-common" 2>/dev/null | grep -q "ok installed"; then
            _to_install+=("software-properties-common")
        fi
    fi
    for _pkg in "${_qi_deps[@]}"; do
        if dpkg-query -W -f='${Status}' "$_pkg" 2>/dev/null | grep -q "ok installed"; then
            (( _qi_installed++ )) || true
        elif apt-cache show "$_pkg" >/dev/null 2>&1; then
            _to_install+=("$_pkg")
        else
            (( _qi_notfound++ )) || true
        fi
    done
    local _qi_total=$(( _qi_installed + ${#_to_install[@]} + _qi_notfound ))

    if (( _qi_notfound )); then _step_ok=0; msg_warn "软件源中有 ${_qi_notfound} 个依赖不可用，请检查源和系统版本"; fi
    if [ ${#_to_install[@]} -eq 0 ]; then
        echo -e "  ${GREEN}✓ 依赖: ${_qi_installed}/${_qi_total} 已安装${NC}"
    else
        echo -e "  ${CYAN}⟳ 依赖: ${_qi_installed} 已安装，${#_to_install[@]} 待安装${NC}"
        _apt_quiet "安装依赖" install -y -qq "${_to_install[@]}" || _step_ok=0

        local _install_fail=0  # H-02: 改名以区分 do_check_all 中的 _fail
        for _pkg in "${_to_install[@]}"; do
            dpkg-query -W -f='${Status}' "$_pkg" 2>/dev/null | grep -q "ok installed" || \
                _install_fail=$(( _install_fail + 1 ))
        done
        local _install_ok=$(( ${#_to_install[@]} - _install_fail ))
        if [ $_install_fail -eq 0 ]; then
            echo -e "  ${GREEN}✓ 安装完成 (${_install_ok}/${#_to_install[@]})${NC}"
        else
            _step_ok=0
            echo -e "  ${RED}✗ 安装完成 ${_install_ok}/${#_to_install[@]}，${_install_fail} 个失败${NC}"
            echo -e "  ${YELLOW}  建议手动: apt-get install -y ${_to_install[*]}${NC}"
        fi
    fi

    for _pkg in curl jq nft python3 openssl ip sysctl; do
        command -v "$_pkg" >/dev/null || { msg_error "缺少关键命令 $_pkg，停止初始化，请修复依赖后重试"; return 1; }
    done

    # 某些镜像/依赖带来 Exim4；保留邮件配置，只处理关闭 IPv6 后的监听兼容性。
    (( _ok_ipv6 == 0 )) || _exim_ipv6_compat || _step_ok=0

    # 依赖装完后获取服务器 IP 和地理信息并写缓存，后续启动直接读缓存无需 curl
    if command -v curl &>/dev/null; then
        local _ip
        _ip=$(get_public_ip 2>/dev/null || true)
        if [[ "$_ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
            SERVER_IP="$_ip"
            get_geo_info "$_ip" || true
            local _flag; _flag=$(get_flag_emoji "$SERVER_COUNTRY_CODE")
            echo -e "  ${GREEN}✓ 公网IP: ${CYAN}${SERVER_IP}${NC}  ${_flag} ${SERVER_COUNTRY_NAME}${SERVER_CITY:+ · ${SERVER_CITY}}"
            mkdir -p "$WORK_DIR"
            {
                printf 'SERVER_IP=%s\n'           "$SERVER_IP"
                printf 'SERVER_COUNTRY_CODE=%s\n' "$SERVER_COUNTRY_CODE"
                printf 'SERVER_COUNTRY_NAME=%s\n' "$SERVER_COUNTRY_NAME"
                printf 'SERVER_CITY=%s\n'         "$SERVER_CITY"
            } > "$CACHE_FILE"
            chmod 600 "$CACHE_FILE"
            _tg_permissions
        fi
    fi

    setup_log_rotation || return 1

    # iperf3 服务设为手动模式（避免随机自启监听 5201，需要时手动 iperf3 -s）
    if systemctl list-unit-files iperf3.service &>/dev/null; then
        systemctl stop iperf3 >/dev/null 2>&1 || true
        systemctl disable iperf3 >/dev/null 2>&1 || true
        echo -e "  ${GREEN}✓ iperf3 服务已禁用 (手动运行模式)${NC}"
    fi

    # 自动时区设置（根据 IP 地理位置）
    local _tz=""
    for _tz_url in "https://ipinfo.io/timezone" "https://ipapi.co/timezone"; do
        _tz=$(curl -s --max-time 5 "$_tz_url" 2>/dev/null | tr -d '[:space:]')
        [[ "$_tz" =~ ^[A-Za-z]+/[A-Za-z_]+ ]] && break
        _tz=""
    done
    if [[ -n "$_tz" ]]; then
        timedatectl set-timezone "$_tz" >/dev/null 2>&1 && \
            echo -e "  ${GREEN}✓ 时区: ${_tz}${NC}" || \
            echo -e "  ${YELLOW}⚠ 时区设置失败: ${_tz}${NC}"
    else
        echo -e "  ${YELLOW}⚠ 时区自动检测失败，当前保持: $(timedatectl show -p Timezone --value 2>/dev/null)${NC}"
    fi

    # 写入时区自动同步脚本，每 24 小时检测一次（应对 IP 位置库延迟更新）
    cat > /usr/local/bin/sync-timezone.sh << 'EOF'
#!/usr/bin/env bash
_tz=""
for _url in "https://ipinfo.io/timezone" "https://ipapi.co/timezone"; do
    _tz=$(curl -s --max-time 5 "$_url" 2>/dev/null | tr -d '[:space:]')
    [[ "$_tz" =~ ^[A-Za-z]+/[A-Za-z_]+ ]] && break
    _tz=""
done
[ -z "$_tz" ] && exit 0
_cur=$(timedatectl show -p Timezone --value 2>/dev/null)
[ "$_tz" = "$_cur" ] && exit 0
timedatectl set-timezone "$_tz" && logger "sync-timezone: updated $_cur -> $_tz"
EOF
    chmod +x /usr/local/bin/sync-timezone.sh
    # 旧版用 cron，改用 systemd 定时器（精准可控、日志走 journal、无 MTA 邮件噪音）。
    # 先清掉旧 cron 条目，避免和定时器重复执行。
    if crontab -l 2>/dev/null | grep -q "sync-timezone"; then
        crontab -l 2>/dev/null | grep -v "sync-timezone" | crontab - 2>/dev/null || true
    fi
    cat > /etc/systemd/system/sync-timezone.service <<'EOF'
[Unit]
Description=Sync system timezone from geo-IP
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sync-timezone.sh
EOF
    cat > /etc/systemd/system/sync-timezone.timer <<'EOF'
[Unit]
Description=Daily timezone sync (Shanghai 03:00)

[Timer]
OnCalendar=*-*-* 03:00:00 Asia/Shanghai
RandomizedDelaySec=1800
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload 2>/dev/null || true
    if systemctl enable --now sync-timezone.timer --quiet &&
        systemctl is-active --quiet sync-timezone.timer && systemctl is-enabled --quiet sync-timezone.timer; then
        echo -e "  ${GREEN}✓ 时区自动同步: systemd 每天 03:00（上海时区）${NC}"
    else _step_ok=0; msg_warn "时区自动同步未启用，请检查 sync-timezone.timer"; fi

    # NTP 时间同步
    if (( _container )); then
        msg_info "容器时间由宿主同步，保留时区设置，不修改共享系统时钟"
    elif timedatectl show 2>/dev/null | grep -q "NTPSynchronized=yes"; then
        echo -e "  ${GREEN}✓ NTP 时间同步: 已同步${NC}"
    else
        if systemctl enable --now systemd-timesyncd >/dev/null 2>&1 && \
           timedatectl set-ntp true >/dev/null 2>&1; then
            echo -e "  ${GREEN}✓ NTP 时间同步: 已启用${NC}"
        else
            echo -e "  ${YELLOW}⚠ NTP 时间同步启用失败，请手动检查 systemd-timesyncd${NC}"
        fi
    fi

    _ok_sys=$_step_ok

    # ── 服务器名称 ────────────────────────────────────────────
    echo -e "\n${L_BLUE}── 服务器名称 ───────────────────────────────────────────${NC}"
    echo -ne "  名称 (如 🇯🇵SR_JP_Std，回车自动填): "
    read -r _init_srv_name < /dev/tty || true
    [[ -n $_init_srv_name ]] || _init_srv_name=$(_tg_cfg_get "$TG_CONF" SERVER_NAME)
    [[ -n $_init_srv_name ]] || _init_srv_name="$(get_flag_emoji "$SERVER_COUNTRY_CODE") ${SERVER_COUNTRY_NAME}, ${SERVER_CITY}"
    _save_server_name "$_init_srv_name" || { _ok_name=0; msg_warn "服务器名称保存或监控同步未完成"; }

    # ── [3/8] XanMod 内核安装 ──────────────────────────────
    echo -e "\n${L_BLUE}── [3/8] XanMod 内核 ───────────────────────────────────${NC}"
    if (( _container )); then
        msg_info "容器共用宿主内核，跳过 XanMod 安装"
    elif [ "$(uname -m)" != "x86_64" ]; then
        echo -e "  ${YELLOW}⚠ 跳过（XanMod 仅支持 x86_64，当前架构: $(uname -m)）${NC}"
        local _arm_bv; _arm_bv=$(_get_bbr_version)
        if [ "$_arm_bv" = "v3" ]; then
            echo -e "  ${GREEN}✓ 当前内核 $(uname -r) 已支持 BBR v3，无需 XanMod${NC}"
        else
            echo -e "  ${YELLOW}⚠ 当前内核 $(uname -r) 支持 BBR ${_arm_bv}，BBR v3 需主线内核 ≥ 6.9${NC}"
        fi
        _xanmod_done=2
    elif uname -r | grep -qi "xanmod"; then
        echo -e "  ${GREEN}✓ 已运行 XanMod ($(uname -r))，无需重新安装${NC}"
        _xanmod_done=2
    elif _cpu_level=$(_xanmod_cpu_level) && (( _cpu_level < 2 )); then
        msg_warn "CPU 不满足 XanMod x86-64-v2 指令集要求，保留发行版内核"
        _xanmod_done=2
    else
        [[ ${_cpu_level:-} == 2 || ${_cpu_level:-} == 3 ]] || { msg_error "CPU 指令集检测失败，未安装内核"; return 1; }
        _xanmod_pkg="linux-xanmod-x64v${_cpu_level}"; _xanmod_avx="x64v${_cpu_level}（完整指令集已检查）"
        echo -e "  CPU: ${CYAN}${_xanmod_avx}${NC} → 将安装 ${CYAN}${_xanmod_pkg}${NC}"
        local _pre_mem_mb _pre_swap_mb
        _pre_mem_mb=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 1024)
        _pre_swap_mb=$(awk '/SwapTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
        if [ "$_pre_mem_mb" -lt 400 ]; then
            echo -e "  ${RED}✗ 跳过（物理内存 ${_pre_mem_mb}MB < 400MB，XanMod 启动时会 OOM Panic）${NC}"
            echo -e "  ${CYAN}提示: 升级内存至 512MB+ 后可手动安装${NC}"
        else
            local _xm_ok=1
            # 低内存安装也走同一磁盘安全检查，后续保留已创建的 Swap，不拆除重建。
            if [ "$_pre_mem_mb" -lt 512 ] && [ "$_pre_swap_mb" -eq 0 ]; then
                _ensure_swap || _xm_ok=0
                _pre_swap_mb=$(awk '/SwapTotal/{printf "%d", $2/1024}' /proc/meminfo) || _xm_ok=0
                if (( ${_pre_swap_mb:-0} == 0 )); then
                    msg_warn "低内存且没有可用 Swap，跳过 XanMod 安装以避免 OOM"; _xm_ok=0
                fi
            fi
            # Debian 13 默认无 gpg 命令，须先装 gnupg2
            if ! command -v gpg >/dev/null 2>&1; then
                _apt_quiet "安装 GPG 工具" install -y -qq gnupg2 || _xm_ok=0
            fi
            # 导入 GPG Key
            if (( _xm_ok )) && [ ! -f /usr/share/keyrings/xanmod-archive-keyring.gpg ]; then
                (curl -fsSL https://dl.xanmod.org/archive.key | \
                    gpg --dearmor -o /usr/share/keyrings/xanmod-archive-keyring.gpg 2>/dev/null) &
                local _gpg_pid=$!
                show_spinner $_gpg_pid "  导入 XanMod GPG key"
                wait $_gpg_pid || { echo -e "  ${RED}✗ GPG key 导入失败${NC}"; _xm_ok=0; }
            fi
            if [ "$_xm_ok" -eq 1 ]; then
                # 写入仓库源
                local _xm_codename; _xm_codename=$(lsb_release -sc 2>/dev/null || grep -oP 'VERSION_CODENAME=\K\S+' /etc/os-release)
                echo "deb [signed-by=/usr/share/keyrings/xanmod-archive-keyring.gpg] http://deb.xanmod.org ${_xm_codename} main" \
                    > /etc/apt/sources.list.d/xanmod-release.list
                # 安装元包，让后续 apt 更新继续跟踪新的 image/header 包名。
                if _apt_quiet "更新软件源 (含 XanMod)" update -qq &&
                    _apt_quiet "安装 ${_xanmod_pkg}" install -y -qq "$_xanmod_pkg"; then
                    if sed -i 's|^GRUB_DEFAULT=.*|GRUB_DEFAULT=0|' /etc/default/grub && update-grub >/dev/null 2>&1; then
                        echo -e "  ${GREEN}✓ 内核元包安装完成，GRUB 已更新${NC}"
                        _xanmod_done=1
                    else msg_warn "内核已安装，但 GRUB 更新失败；请检查引导配置，暂不自动提示重启"; fi
                else
                    echo -e "  ${RED}✗ 安装失败，请手动: apt-get install -y ${_xanmod_pkg}${NC}"
                fi
            fi
        fi
    fi

    # ── [4/8] 网络优化 (DNS + Swap + sysctl) ────────────────
    echo -e "\n${L_BLUE}── [4/8] 网络优化 (DNS + Swap + sysctl) ───────────────${NC}"
    local phys_mem_mb
    phys_mem_mb=$(_effective_mem_mb)

    # DNS：挂载/只读的容器 DNS 由宿主管理，不覆盖它。
    if (( _container )) && { mountpoint -q /etc/resolv.conf || [[ ! -w /etc/resolv.conf ]]; }; then
        msg_info "容器 DNS 文件由宿主管理，保持现有配置"
    else
    local _dns_choice="" _dns_primary="1.1.1.1" _dns_secondary="1.0.0.1" _dns_provider="Cloudflare"
    printf '  DNS: [1] Cloudflare  1.1.1.1 / 1.0.0.1（默认）\n'
    printf '       [2] Google      8.8.8.8 / 8.8.4.4\n'
    printf '  请选择 [1/2，回车或 3 秒超时默认 1]: '
    read -r -t 3 _dns_choice 2>/dev/null < /dev/tty || _dns_choice=1
    printf '\n'
    case $_dns_choice in
        2) _dns_primary="8.8.8.8"; _dns_secondary="8.8.4.4"; _dns_provider="Google" ;;
        ''|1) ;;
        *) msg_warn "无效选择，使用默认 Cloudflare DNS" ;;
    esac
    _install_dhcp_dns_hook || { msg_error "DHCP DNS 保护安装失败，未修改 DNS"; return 1; }
    # 若 /etc/resolv.conf 是符号链接（systemd-resolved 系统），先删除再创建真实文件
    # 否则 chattr +i 对 tmpfs 目标静默失败，重启后 DNS 被 systemd-resolved 覆盖
    if [ -L /etc/resolv.conf ]; then
        rm -f /etc/resolv.conf
    fi
    if [ -f /etc/resolv.conf ] || [ ! -e /etc/resolv.conf ]; then
        chattr -i /etc/resolv.conf 2>/dev/null || true
        if ! printf '# Managed by vps-mgr DNS\nnameserver %s\nnameserver %s\noptions timeout:2 attempts:2\n' \
            "$_dns_primary" "$_dns_secondary" > /etc/resolv.conf; then
            msg_error "DNS 写入失败，请检查 /etc/resolv.conf 权限"; return 1
        fi
        if chattr +i /etc/resolv.conf 2>/dev/null; then
            echo -e "  ${GREEN}✓ DNS: ${_dns_provider} · ${_dns_primary} / ${_dns_secondary}（已锁定）${NC}"
        else
            msg_warn "DNS 已设置为 ${_dns_provider}（${_dns_primary} / ${_dns_secondary}），但文件未锁定，可能被 DHCP 覆盖"
        fi
    fi
    fi

    # Swap（幂等，已存在则跳过）
    _ensure_swap || _ok_swap=0

    if (( _container )); then
        _ok_net=2
        msg_info "容器保留宿主网络参数，不执行带宽/sysctl/qdisc 调优"
    else
    # 带宽测速 + 端口速度（单一确认，同时用于 sysctl buffer 和 tc maxrate）
    printf "  测速中 (curl 8线程→Cloudflare)..."
    _measure_bandwidth 1000
    local bw_mbps=$_BW_MBPS
    echo -ne "  ${BLUE}端口速度 Mbps (回车用测速值，低于实际口速可手填) [${bw_mbps}]: ${NC}"
    local _port_input; read -r _port_input < /dev/tty || true
    _port_input=$(echo "$_port_input" | tr -d '[:space:]')
    [[ "$_port_input" =~ ^[0-9]+$ ]] && [ "$_port_input" -gt 0 ] && bw_mbps=$_port_input
    echo -e "  ${BLUE}请选择机器角色:${NC}"
    echo -e "    ${BLUE}[1]${NC} 优化线路 (中转/高并发)"
    echo -e "    ${BLUE}[2]${NC} 落地     (低并发/单连接给满 BDP)  ${GREEN}[默认]${NC}"
    echo -ne "  ${BLUE}请选择 [2]: ${NC}"
    local _role_in; read -r _role_in < /dev/tty || true
    local _role="edge"; [ "$(echo "$_role_in" | tr -d '[:space:]')" = "1" ] && _role="transit"

    # BBR / 拥塞控制
    if [ "$_xanmod_done" -eq 1 ]; then
        # XanMod 已安装但未重启；预写 sysctl，重启后 BBR v3 自动生效
        _cc="bbr"
        modprobe tcp_bbr 2>/dev/null || true
    else
        modprobe tcp_bbr 2>/dev/null || true
        if grep -q "bbr" /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
            _cc="bbr"
        else
            echo -e "  ${YELLOW}⚠ BBR 模块不可用，将使用默认拥塞控制 (${_cc})${NC}"
        fi
    fi

    # 动态参数计算 & sysctl 写入
    _calc_sysctl_params "$phys_mem_mb" "$bw_mbps" "$_role"
    local _sysctl_ok=0
    if _write_sysctl_conf "$bw_mbps" "$phys_mem_mb" "$_cc" && _apply_tuning_sysctl "$_xanmod_done"; then _sysctl_ok=1; fi
    _net_bw=$bw_mbps; _rmem_mb=$(( _P_RMEM_MAX / 1048576 ))

    local _def_if _fq_maxrate
    _def_if=$(ip route show default | awk '{print $5; exit}')
    _fq_maxrate=$(_fq_maxrate_mbps "$bw_mbps") || return 1
    if _apply_fq "$_def_if" "$_fq_maxrate" && _persist_fq "$_fq_maxrate"; then
        if (( _sysctl_ok )); then
            _ok_net=1
            echo -e "  ${GREEN}✓ 网络: ${_net_bw}Mbps · $([ "$_role" = edge ] && echo '落地' || echo '中转') · rmem ${_rmem_mb}MB · CC: ${_cc}$([[ ${_TUNING_PENDING_BBR:-0} == 1 ]] && printf '（待重启）') · fq 已保存${NC}"
        else msg_warn "fq 已保存，但 sysctl 未完全生效；请根据上方错误用菜单 6 → 2 重试"; fi
    else
        msg_warn "sysctl 已写入，但 fq 调优或持久化未完成；请检查后用菜单 6 → 2 重试"
    fi
    fi
    _apply_nofile_limits
    _apply_journald_limits

    # ── [5/8] 防火墙初始化 ──────────────────────────────────
    echo -e "\n${L_BLUE}── [5/8] 防火墙初始化 ──────────────────────────────────${NC}"
    do_init_firewall || return 1

    # TG 推送配置
    echo -e "\n${L_BLUE}── [6/8] TG 推送 ───────────────────────────────────────${NC}"
    if _tg_config_valid; then
        if systemctl is-active --quiet "$SSH_TG_SERVICE" && systemctl is-enabled --quiet "$SSH_TG_SERVICE"; then
            echo -e "  ${GREEN}✓ 已配置，SSH 通知运行中（跳过）${NC}"
            _ok_tg=1
        else
            _setup_ssh_tg_monitor && _ok_tg=1 || msg_warn "TG 已配置，但 SSH 监控未就绪"
        fi
    else
        _tg_input_tokens "$_init_srv_name" ask && _ok_tg=1 || true
    fi

    # Fail2Ban 规则配置
    echo -e "\n${L_BLUE}── [7/8] Fail2Ban ──────────────────────────────────────${NC}"
    if [[ -f /etc/fail2ban/jail.d/sshd.conf ]] && fail2ban-client status sshd >/dev/null 2>&1; then
        if systemctl enable fail2ban --quiet && systemctl is-enabled --quiet fail2ban; then
            echo -e "  ${GREEN}✓ 已配置，开机启动已启用（跳过重装）${NC}"
            _ok_f2b=1
        else msg_warn "Fail2Ban 开机启动未启用，可从菜单 2 → 3 修复"; fi
    else
        _install_fail2ban && _ok_f2b=1 || true
    fi

    echo -e "\n${L_BLUE}── [8/8] TCPing / 每日检查 / 安全补丁 ───────────────────${NC}"
    _tcping_setup_silent && _ok_tcping=1 || msg_warn "TCPing 安装未完成，可从菜单 6 → 7 重试"
    install_autoupdate && _ok_update=1 || msg_warn "每日检查未启用，可从菜单 16 → 6 重试"
    if (( _ok_update )); then
        echo -e "  ${GREEN}✓ 每日检查已启用（Realm/sing-box 仅提醒；脚本自动更新默认关闭，菜单 16 → 7 手动开启）${NC}"
    fi
    _install_security_updates && _ok_security=1 || msg_warn "系统安全补丁自动更新未完成，可从菜单 6 → 8 修复"

    # 成功结果已在各步骤显示，末尾只集中提醒未完成或主动跳过的项目。
    echo
    echo -e "${L_PURPLE}─────────────────── 初始化结束 ─────────────────────────${NC}"
    local _pending=() _tcping_port
    _tcping_port=$(_tg_cfg_get "$TCPING_CONFIG_FILE" PORT)
    (( _ok_ipv6 )) || _pending+=("IPv6")
    (( _ok_sys )) || _pending+=("系统依赖")
    (( _ok_name )) || _pending+=("服务器名称")
    (( _container || _xanmod_done > 0 )) || _pending+=("XanMod")
    (( _ok_net )) || _pending+=("网络调优")
    (( _ok_swap )) || _pending+=("Swap")
    (( _ok_tg )) && _tg_config_valid && systemctl is-active --quiet "$SSH_TG_SERVICE" &&
        systemctl is-enabled --quiet "$SSH_TG_SERVICE" || _pending+=("TG 推送")
    (( _ok_f2b )) && systemctl is-active --quiet fail2ban && systemctl is-enabled --quiet fail2ban &&
        fail2ban-client status sshd >/dev/null 2>&1 || _pending+=("Fail2Ban")
    (( _ok_tcping )) && _tcping_listening "$_tcping_port" && systemctl is-enabled --quiet "$TCPING_SERVICE_NAME" &&
        _fw_has_element tcping_ports "$_tcping_port" || _pending+=("TCPing")
    (( _ok_update )) || _pending+=("每日检查")
    (( _ok_security )) || _pending+=("系统安全补丁")
    if (( ${#_pending[@]} )); then
        msg_warn "未完成 / 已跳过：${_pending[*]}（见上方提示，可从对应菜单单独处理）"
    fi
    msg_info "代理任选：菜单 7 Snell · 8 Realm · 9 SS/SS2022、SOCKS5、Hysteria2"
    # 新安装内核后给出重启提示
    if [ "$_xanmod_done" -eq 1 ]; then
        echo
        echo -e "  ${L_PURPLE}★ 请重启服务器以加载 XanMod 内核，BBR v3 方可生效${NC}"
        if _confirm_reboot; then reboot || { msg_error "重启命令失败，请手动检查"; return 1; }; fi
    fi
}


# ==============================================================================
# BBR 状态检测
# ==============================================================================

_get_bbr_version() {
    # M-02: 使用会话级缓存，内核内 BBR 版本在一次运行期间不会改变
    [ -n "$_G_BBR_VER" ] && { echo "$_G_BBR_VER"; return; }
    if ! grep -q "bbr" /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        _G_BBR_VER="none"; echo "none"; return
    fi
    # 通过模块版本号检测：modinfo tcp_bbr | version 字段，v3 补丁内核（XanMod 等）输出 3
    local _bmod
    _bmod=$(modinfo tcp_bbr 2>/dev/null | awk '/^version:/{print $2}')
    if [ "$_bmod" = "3" ]; then
        _G_BBR_VER="v3"; echo "v3"
    else
        _G_BBR_VER="v1"; echo "v1"
    fi
}


# ==============================================================================
# 主菜单
# ==============================================================================

# 全局日志辅助函数（定义在全局，避免在循环内重复定义污染命名空间）
_filter_fw_logs() {
    # L-04 修复: 匹配包含 DROP/REJECT/BLOCK 的内核日志行（包含 INPUT 方向 OUT= 为空的情况）
    grep -E --line-buffered 'VPS-DROP:|SSH-BRUTE:|IN=[^ ]+.*\b(DROP|REJECT|BLOCK)\b' || true
}
_run_live_log() {
    if command -v journalctl &>/dev/null; then
        journalctl -k -f
    elif [ -f /var/log/kern.log ]; then
        tail -f /var/log/kern.log
    else
        dmesg -w
    fi
}
_run_static_log() {
    if command -v journalctl &>/dev/null; then
        journalctl -k -n 100 --no-pager
    elif [ -f /var/log/kern.log ]; then
        tail -n 100 /var/log/kern.log
    else
        dmesg | tail -n 100
    fi
}

_fw_logs_menu() {
    local choice pid
    printf '\n1. 拦截日志（最近 100 条内核记录）\n2. 实时拦截日志\n3. 实时完整内核日志\n0. 返回\n'
    read -rp '选择：' choice
    case "$choice" in
        1) _run_static_log | _filter_fw_logs ;;
        2|3)
            # 独立会话拥有日志管道，退出只终止自己的进程组，不影响主菜单/SSH。
            export -f _run_live_log _filter_fw_logs
            if [[ $choice == 2 ]]; then
                setsid bash -c '_run_live_log | _filter_fw_logs' &
            else
                setsid bash -c '_run_live_log' &
            fi
            pid=$!
            read -rsn1 -p '按任意键停止日志并返回…' || true
            kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            printf '\n' ;;
    esac
}

# 两列菜单行输出函数：内部直接读取 COLUMNS，不依赖任何外部变量（H-03 修复）
write_federation_helper() {
    cat <<'FEDERATION_PY'
#!/usr/bin/env python3
import base64
import fcntl
import ipaddress
import json
import os
import random
import re
import socket
import sqlite3
import subprocess
import time
import sys
import urllib.error
import urllib.request
import uuid
from contextlib import closing
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, build_opener, HTTPRedirectHandler


class _NoGithubRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def _github(path, payload=None):
    repo = os.environ['F2B_REPO']
    if not re.fullmatch(r'[A-Za-z0-9-]+/[A-Za-z0-9_.-]+', repo):
        raise ValueError('Invalid GitHub repository name')
    req = Request('https://api.github.com/repos/' + repo + '/' + path, headers={
        'Authorization': 'Bearer ' + os.environ['F2B_REPO_TOKEN'],
        'Accept': 'application/vnd.github+json', 'Content-Type': 'application/json',
        'User-Agent': 'vps-mgr-federation', 'Cache-Control': 'no-cache',
    }, method='PUT' if payload else 'GET', data=json.dumps(payload).encode() if payload else None)
    with build_opener(_NoGithubRedirect).open(req, timeout=20) as response:
        return json.load(response)


def _ip(value):
    if not isinstance(value, str) or '%' in value:
        raise ValueError('Invalid federation IP')
    return str(ipaddress.ip_address(value))


def _validate_state(state):
    if state.get('version') != 1 or not isinstance(state.get('records'), dict):
        raise ValueError('Invalid federation list format')
    history = state.get('history', {})
    if not isinstance(history, dict):
        raise ValueError('Invalid federation history')
    seen = set()
    def check(ip, entry):
        if (_ip(ip) != ip or not re.fullmatch('[0-9a-f]{32}', entry['id'])
                or entry['id'] in seen or type(entry['at']) is not int or entry['at'] <= 0
                or type(entry['released_at']) is not int or entry['released_at'] < 0
                or type(entry['failures']) is not int or entry['failures'] < 1
                or not isinstance(entry['source'], str) or not isinstance(entry['released_by'], str)):
            raise ValueError('Invalid federation record')
        seen.add(entry['id'])
    for ip, entry in state['records'].items():
        check(ip, entry)
    for event, entry in history.items():
        check(entry['ip'], entry)
        if event != entry['id'] or not entry['released_at']:
            raise ValueError('Invalid archived record')


def repo_read():
    obj = _github('contents/bans.json')
    sha = obj['sha']
    if not re.fullmatch('[0-9a-f]{40}', sha):
        raise ValueError('Invalid Git blob identifier')
    if obj.get('encoding') == 'none':  # Contents API omits inline data above 1 MiB.
        obj = _github('git/blobs/' + sha)
    if obj.get('encoding') != 'base64':
        raise ValueError('Invalid GitHub contents response')
    state = json.loads(base64.b64decode(obj['content']))
    _validate_state(state)
    return state, sha


def repo_mutate(mutator):
    for attempt in range(5):
        state, sha = repo_read()
        changed, result = mutator(state)
        if not changed:
            return result
        content = (json.dumps(state, ensure_ascii=False, sort_keys=True, indent=2) + '\n').encode()
        try:
            _github('contents/bans.json', {'message': 'Update SSH federation list', 'sha': sha,
                                           'content': base64.b64encode(content).decode()})
            return result
        except HTTPError as err:
            if err.code != 409 or attempt == 4:
                raise
            time.sleep(random.uniform(0.15, 0.5) * (attempt + 1))


def release(event_id, actor):
    def update(state):
        for ip, record in state['records'].items():
            if record['id'] == event_id:
                if record['released_at']:
                    return False, (False, ip)
                now = time.time()
                record.update(released_at=int(now), released_precise=now, released_by=str(actor))
                return True, (True, ip)
        archived = state.get('history', {}).get(event_id)
        return False, (False, archived['ip'] if archived else None)
    return repo_mutate(update)


def _state_dir():
    folder = Path(os.environ.get('F2B_STATE_DIR', '/var/lib/vps-mgr-federation'))
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    return folder


def _ticket_db():
    db = sqlite3.connect(str(_state_dir() / 'tickets.sqlite3'), timeout=10)
    db.execute('CREATE TABLE IF NOT EXISTS tickets (ip TEXT PRIMARY KEY, at REAL NOT NULL, '
               'failures INTEGER NOT NULL, event TEXT)')
    return db


def report(ip, failures, timestamp=None):
    ip, failures = _ip(ip), int(failures)
    if failures < 1:  # fail2ban-client set sshd banip is a manual ban, not an SSH failure.
        return
    stamp = float(timestamp) if timestamp is not None else time.time()
    if not 0 < stamp < 2**40:
        raise ValueError('Invalid Fail2Ban ticket time')
    with closing(_ticket_db()) as db, db:
        db.execute('INSERT INTO tickets VALUES (?, ?, ?, NULL) ON CONFLICT(ip) DO UPDATE '
                   'SET at=excluded.at, failures=excluded.failures, event=NULL WHERE excluded.at > tickets.at',
                   (ip, stamp, failures))


def _publish(state, tickets):
    records = state['records']
    changed = False
    bindings = {}
    source = os.environ.get('F2B_NODE_NAME') or socket.gethostname()
    # An offline reporter may submit a ticket from before a completed release.
    last_closed = {ip: rec for ip, rec in records.items() if rec['released_at']}
    for rec in state.get('history', {}).values():
        old = last_closed.get(rec['ip'])
        if not old or rec.get('released_precise', rec['released_at']) > old.get('released_precise', old['released_at']):
            last_closed[rec['ip']] = rec
    for ip, at, failures in tickets:
        rec = records.get(ip)
        closed = last_closed.get(ip)
        if closed and at <= closed.get('released_precise', closed['released_at']):
            event = closed['id']
        elif rec and not rec['released_at']:
            event = rec['id']
        else:
            if rec:
                state.setdefault('history', {})[rec['id']] = dict(rec, ip=ip)
            event = uuid.uuid4().hex
            records[ip] = dict(id=event, at=int(at), source=source, failures=failures,
                               released_at=0, released_by='')
            changed = True
        bindings[(ip, at)] = event
    return changed, (state, bindings)


def _f2b(*args):
    return subprocess.check_output(['fail2ban-client', *args], text=True, timeout=30).strip()


def _allowed_networks():
    networks = [ipaddress.ip_network('127.0.0.0/8'), ipaddress.ip_network('::1/128')]
    path = Path('/etc/fail2ban/f2b-whitelist.conf')
    if path.exists():
        for line in path.read_text().splitlines():
            for part in line.partition('#')[0].split():
                networks.append(ipaddress.ip_network(part, strict=False))
    # Explicit banip bypasses the jail's ignoreself check.
    links = subprocess.check_output(['ip', '-j', 'address', 'show'], text=True, timeout=10)
    for link in json.loads(links):
        for addr in link.get('addr_info', []):
            networks.append(ipaddress.ip_network(addr['local'], strict=False))
    return networks


def _sync_locked(db):
    tickets = db.execute('SELECT ip,at,failures FROM tickets WHERE event IS NULL').fetchall()
    state, bindings = repo_mutate(lambda s: _publish(s, tickets)) if tickets else (repo_read()[0], {})
    with db:
        for (ip, stamp), event in bindings.items():
            db.execute('UPDATE tickets SET event=? WHERE ip=? AND at=?', (event, ip, stamp))
    records = state['records']
    networks = _allowed_networks()
    def allowed(ip):
        addr = ipaddress.ip_address(ip)
        return any(addr in network for network in networks)
    wanted = {ip for ip, rec in records.items() if not rec['released_at'] and not allowed(ip)}
    jail = 'vps-mgr-federation'
    imported = {_ip(ip) for ip in _f2b('get', jail, 'banip').split()}
    for verb, ips in [('unbanip', imported - wanted), ('banip', wanted - imported)]:
        ips = sorted(ips)
        for i in range(0, len(ips), 64):
            _f2b('set', jail, verb, *ips[i:i+64])

    closed = {rec['id'] for rec in records.values() if rec['released_at']} | set(state.get('history', {}))
    to_release = [(ip, stamp, event) for ip, stamp, event in db.execute('SELECT ip,at,event FROM tickets')
                  if event and (event in closed or allowed(ip))]
    if to_release:
        # Only release the original SSH ticket, never a later local/manual ban for the same address.
        times = {}
        for line in _f2b('get', 'sshd', 'banip', '--with-time').splitlines():
            fields = line.split()
            if len(fields) < 4 or fields[3] != '+':
                raise ValueError('Cannot determine source SSH ticket time')
            times[_ip(fields[0])] = ' '.join(fields[1:3])
        for ip, stamp, event in to_release:
            if times.get(ip) == time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(stamp)):
                _f2b('set', 'sshd', 'unbanip', ip)
            with db:
                db.execute('DELETE FROM tickets WHERE ip=? AND at=? AND event=?', (ip, stamp, event))


def sync():
    with (_state_dir() / 'sync.lock').open('a') as lock, closing(_ticket_db()) as db:
        fcntl.flock(lock, fcntl.LOCK_EX)
        _sync_locked(db)


class TelegramError(RuntimeError):
    def __init__(self, method, code, description, retry_after=0):
        super().__init__(f'Telegram {method} ({code}): {description}')
        self.code = code
        self.description = description.lower()
        self.retry_after = retry_after


def tg_request(token, method, fields):
    url = f'https://api.telegram.org/bot{token}/{method}'
    req = urllib.request.Request(url, data=json.dumps(fields).encode(),
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=20) as response:
            result = json.load(response)
    except urllib.error.HTTPError as exc:
        try:
            result = json.loads(exc.read())
        except (ValueError, UnicodeError):
            raise TelegramError(method, exc.code, 'HTTP error') from None
        finally:
            exc.close()
    except (OSError, ValueError) as exc:
        # Request URLs contain the bot token. Never print a transport exception.
        raise RuntimeError(f'Telegram {method}: {type(exc).__name__}') from None
    if not result.get('ok'):
        raise TelegramError(method, result.get('error_code'), result.get('description', 'error'),
                            result.get('parameters', {}).get('retry_after', 0))
    return result['result']


def tg_text(ip, record):
    source = ' '.join(record['source'].split())[:128]
    text = f"🔒 SSH 联防封禁 · {ip}\n来源 {source} · SSH 登录失败 {record['failures']} 次"
    if record.get('released_at'):
        text += f"\n🔓 已由 TG 用户 {record['released_by']} 从名单移除，等待各 VPS 同步"
    return text


class FederationTelegram:
    def __init__(self, db, token, chat, thread, admins):
        self.db, self.token = db, token
        self.chat, self.thread, self.admins = chat, thread, admins
        # A changed bot/chat/topic must get fresh messages and its own cursor.
        self.scope = f'{token.split(":", 1)[0]}/{chat}/{thread}'
        db.execute('CREATE TABLE IF NOT EXISTS notices (scope TEXT, event TEXT, msg INTEGER, '
                   'closed INTEGER, PRIMARY KEY(scope,event))')
        db.execute('CREATE TABLE IF NOT EXISTS cursors (scope TEXT PRIMARY KEY, pos INTEGER, seen INTEGER)')
        db.commit()

    def api(self, method, **fields):
        return tg_request(self.token, method, fields)

    def notify(self, ip, record):
        event = record['id']
        closed = bool(record.get('released_at'))
        entry = self.db.execute('SELECT msg,closed FROM notices WHERE scope=? AND event=?',
                                (self.scope, event)).fetchone()
        if entry and bool(entry[1]) == closed:
            return
        text = tg_text(ip, record)
        if entry:
            try:
                self.api('editMessageText', chat_id=self.chat, message_id=entry[0], text=text,
                         reply_markup={'inline_keyboard': []})
                message_id = entry[0]
            except TelegramError as exc:
                if exc.code == 400 and 'message is not modified' in exc.description:
                    message_id = entry[0]
                elif exc.code == 400 and ('message to edit not found' in exc.description or
                                          "message can't be edited" in exc.description):
                    entry = None
                else:
                    raise
        if not entry:
            keyboard = [] if closed else [[{'text': '🔓 全网解封', 'callback_data': 'f2b:' + event}]]
            sent = self.api('sendMessage', chat_id=self.chat, message_thread_id=self.thread,
                            text=text, reply_markup={'inline_keyboard': keyboard})
            message_id = sent['message_id']
        with self.db:
            self.db.execute('INSERT OR REPLACE INTO notices VALUES (?,?,?,?)',
                            (self.scope, event, message_id, closed))

    def answer(self, query, text):
        try:
            self.api('answerCallbackQuery', callback_query_id=query['id'], text=text)
        except TelegramError as exc:
            if exc.code != 400 or not ('query is too old' in exc.description or
                                       'query id is invalid' in exc.description):
                raise

    def callback(self, query):
        data = query.get('data', '')
        if not isinstance(data, str) or not data.startswith('f2b:'):
            return
        user = query.get('from', {}).get('id')
        message = query.get('message', {})
        if (user not in self.admins or message.get('chat', {}).get('id') != self.chat or
                message.get('message_thread_id') != self.thread):
            self.answer(query, '仅指定管理员可在联防话题中操作')
            return
        event = data[4:]
        entry = self.db.execute('SELECT msg,closed FROM notices WHERE scope=? AND event=?',
                                (self.scope, event)).fetchone()
        if not entry or entry[0] != message.get('message_id') or entry[1]:
            self.answer(query, '此按钮已失效')
            return
        changed, _ = release(event, str(user))
        # The repository transaction validates the event ID even for repeated callbacks.
        self.answer(query, '已从名单移除，等待各 VPS 同步' if changed else '此封禁记录已失效')
        return changed

    def poll(self):
        previous = self.db.execute('SELECT pos,seen FROM cursors WHERE scope=?', (self.scope,)).fetchone()
        # Telegram may choose a random update ID after a week without updates.
        offset = previous[0] if previous and time.time() - previous[1] < 6 * 86400 else 0
        updates = self.api('getUpdates', offset=offset, limit=50, timeout=3,
                           allowed_updates=['callback_query'])
        changed = False
        for update in updates:
            if update.get('callback_query'):
                changed = self.callback(update['callback_query']) or changed
            with self.db:
                self.db.execute('INSERT OR REPLACE INTO cursors VALUES (?,?,?)',
                                (self.scope, update['update_id'] + 1, int(time.time())))
        return changed


def telegram_loop():
    if os.environ.get('F2B_ROLE') != 'controller':
        raise RuntimeError('TG 按钮只在 controller 节点启用')
    token = os.environ['TG_BOT_TOKEN']
    chat, thread = int(os.environ['TG_CHAT_HUB']), int(os.environ['F2B_TG_THREAD'])
    admin_ids = set(re.split(r'[,\s]+', os.environ['F2B_TG_ADMINS'].strip()))
    if (not re.fullmatch(r'[0-9]+:[A-Za-z0-9_-]+', token) or chat >= 0 or thread <= 0 or
            not all(re.fullmatch(r'[1-9][0-9]*', value) for value in admin_ids)):
        raise ValueError('联防 TG 配置无效')
    if tg_request(token, 'getWebhookInfo', {}).get('url'):
        raise RuntimeError('此 TG 机器人已配置 webhook，无法接收联防按钮回调')
    directory = _state_dir()
    with closing(sqlite3.connect(str(directory / 'telegram.sqlite3'))) as db:
        worker = FederationTelegram(db, token, chat, thread, {int(value) for value in admin_ids})
        next_scan = 0
        while True:
            if time.monotonic() >= next_scan:
                next_scan = time.monotonic() + 45
                try:
                    state, _ = repo_read()
                    for record in state.get('history', {}).values():
                        worker.notify(record['ip'], record)
                    for ip, record in state['records'].items():
                        worker.notify(ip, record)
                except TelegramError as exc:
                    print(str(exc), file=sys.stderr, flush=True)
                    time.sleep(max(1, exc.retry_after))
                except Exception as exc:
                    print(f'联防通知同步失败 ({type(exc).__name__})', file=sys.stderr, flush=True)
            try:
                if worker.poll():
                    next_scan = 0
            except TelegramError as exc:
                print(str(exc), file=sys.stderr, flush=True)
                time.sleep(max(5, exc.retry_after))
            except Exception as exc:
                print(f'联防按钮处理失败 ({type(exc).__name__})', file=sys.stderr, flush=True)
                time.sleep(5)


def main(args):
    if len(args) == 4 and args[0] == 'report':
        report(*args[1:])
    elif args == ['check']:
        repo_read()
    elif args == ['sync']:
        sync()
    elif args == ['telegram']:
        telegram_loop()
    else:
        raise SystemExit('Usage: report IP FAILURES TIME | sync | telegram | check')


if __name__ == '__main__':
    main(sys.argv[1:])
FEDERATION_PY
}

_f2b_nft_accept() {
    local action=$1 family=4
    [[ $2 == *:* ]] && family=6
    [[ $action == del ]] && action=delete
    _fw_element "$action" "ssh_allow$family" "$2"
}

_f2b_apply_all_nft() {
    [ -f "$F2B_WHITELIST" ] || return 0
    while IFS= read -r _line; do
        [[ -z "$_line" || "$_line" == \#* ]] && continue
        if ! validate_ip_cidr "$_line"; then
            echo -e "${YELLOW}⚠ 白名单中无效条目，已跳过: ${_line}${NC}" >&2
            continue
        fi
        _f2b_nft_accept add "$_line"
    done < "$F2B_WHITELIST"
    _fw_persist
}

_f2b_build_ignoreip() {
    local _ips="127.0.0.1/8 ::1"
    if [ -f "$F2B_WHITELIST" ]; then
        while IFS= read -r _line; do
            [[ -z "$_line" || "$_line" == \#* ]] && continue
            _ips="$_ips $_line"
        done < "$F2B_WHITELIST"
    fi
    echo "$_ips"
}

_f2b_reload_whitelist() {
    local _ignoreip
    _ignoreip=$(_f2b_build_ignoreip)
    if [ -f /etc/fail2ban/jail.d/sshd.conf ]; then
        local _f2b_tmp; _f2b_tmp=$(mktemp)
        if grep -q "^ignoreip" /etc/fail2ban/jail.d/sshd.conf; then
            awk -v val="${_ignoreip}" \
                '/^ignoreip/{printf "ignoreip = %s\n", val; next} {print}' \
                /etc/fail2ban/jail.d/sshd.conf > "$_f2b_tmp" \
                && mv "$_f2b_tmp" /etc/fail2ban/jail.d/sshd.conf \
                || rm -f "$_f2b_tmp"
        else
            awk -v val="${_ignoreip}" \
                '/^\[sshd\]/{print; printf "ignoreip = %s\n", val; next} {print}' \
                /etc/fail2ban/jail.d/sshd.conf > "$_f2b_tmp" \
                && mv "$_f2b_tmp" /etc/fail2ban/jail.d/sshd.conf \
                || rm -f "$_f2b_tmp"
        fi
    fi
    systemctl is-active --quiet fail2ban 2>/dev/null && \
        fail2ban-client reload sshd >/dev/null 2>&1 || true
    _tg_permissions
}

_install_fail2ban() {
    _fw_ensure || return 1
    if ! command -v fail2ban-client &>/dev/null; then
        echo -e "\n${L_CYAN}安装 Fail2Ban...${NC}"
        if ! command -v apt-get &>/dev/null; then
            echo -e "${RED}仅支持 apt 系统${NC}"; return 1
        fi
        apt-get update -qq || { echo -e "${RED}✗ apt-get update 失败${NC}"; return 1; }
        if ! apt-get install -y fail2ban python3-systemd >/dev/null 2>&1; then
            echo -e "${RED}✗ Fail2Ban 安装失败，请检查 apt 源${NC}"; return 1
        fi
        command -v fail2ban-client &>/dev/null || { echo -e "${RED}✗ 安装后未找到 fail2ban-client${NC}"; return 1; }
    fi

    local _ssh_port
    _ssh_port=$(get_current_ssh_port)
    local _ban_action=nftables-multiport
    if [[ ! -f /etc/fail2ban/action.d/nftables-multiport.conf ]]; then
        [[ -f /etc/fail2ban/action.d/nftables.conf ]] || { msg_error "Fail2Ban 缺少 nftables action"; return 1; }
        _ban_action='nftables[type=multiport]'
    fi
    local _f2b_action="%(action_)s"
    [ -f /etc/fail2ban/action.d/tg-notify.conf ] && \
        _f2b_action="${_f2b_action}
           tg-notify"
    cat > /etc/fail2ban/jail.d/sshd.conf <<EOF
[sshd]
enabled  = true
port     = ${_ssh_port}
maxretry = 3
bantime  = -1
findtime = 24h
backend  = systemd
banaction = ${_ban_action}
ignoreip = $(_f2b_build_ignoreip)
action   = ${_f2b_action}
EOF
    _f2b_apply_all_nft
    systemctl enable fail2ban --quiet && systemctl is-enabled --quiet fail2ban || {
        msg_error "Fail2Ban 开机启动未启用，请检查 systemd 配置"; return 1;
    }
    fail2ban-client -t || return 1
    _harden_sshd || return 1
    systemctl restart fail2ban || return 1
    sleep 2
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        local _fb_banned
        _fb_banned=$(fail2ban-client status sshd 2>/dev/null | awk '/Currently banned:/{print $NF}') || _fb_banned="?"
        echo -e "${GREEN}✓ Fail2Ban 已启动（已封禁 ${_fb_banned:-?} IP）${NC}"
        echo -e "  SSH 配置: 24小时内失败 3 次 → 永久封禁  端口: ${_ssh_port}"
    else
        echo -e "${RED}✗ fail2ban 启动失败，请检查: journalctl -u fail2ban${NC}"
        return 1
    fi
}

_setup_ssh_tg_monitor() {
    _tg_config_valid ||
        { msg_error "请先配置 Telegram"; return 1; }
    id ssh-tg-monitor >/dev/null 2>&1 ||
        useradd --system --no-create-home --shell /usr/sbin/nologin ssh-tg-monitor || return 1
    mkdir -p /usr/local/lib /etc/fail2ban/action.d || return 1
    _tg_permissions || return 1
    # Embed the same pure-Bash rendering/parser helpers; no source of user data.
    {
        printf '#!/bin/bash\n'
        declare -f get_flag_emoji _srv_render _tg_cfg_get _html_escape _tg_api
        cat <<'NOTIFY_EOF'
CONF=/etc/ssh-tg-monitor.conf
TG_BOT_TOKEN=$(_tg_cfg_get "$CONF" TG_BOT_TOKEN)
TG_CHAT_ID=$(_tg_cfg_get "$CONF" TG_CHAT_ID)
TG_THREAD_SSH=$(_tg_cfg_get "$CONF" TG_THREAD_SSH)
SERVER_NAME=$(_tg_cfg_get "$CONF" SERVER_NAME)
SERVER_NAME=${SERVER_NAME:-$(hostname)}
_srv_display() {
    local cc
    if [[ -r /opt/proxy-manager/server_info.cache ]]; then
        cc=$(_tg_cfg_get /opt/proxy-manager/server_info.cache SERVER_COUNTRY_CODE)
    else
        printf 'Cannot read server country cache\n' >&2
        cc=UN
    fi
    _srv_render "$SERVER_NAME" tag "$cc"
}
send_tg() {
    local response
    local -a args=(--data-urlencode "chat_id=$TG_CHAT_ID" --data-urlencode "text=$1" --data-urlencode 'parse_mode=HTML')
    [[ -z "$TG_THREAD_SSH" ]] || args+=(--data-urlencode "message_thread_id=$TG_THREAD_SSH")
    if ! response=$(_tg_api "$TG_BOT_TOKEN" sendMessage -fsS --connect-timeout 5 --max-time 10 \
        "${args[@]}" 2>/dev/null) ||
        ! jq -e '.ok == true' <<< "$response" >/dev/null 2>&1; then
        printf 'Telegram notification failed (transport or API); credentials omitted\n' >&2
        return 1
    fi
}
NOTIFY_EOF
    } > /usr/local/lib/vps-mgr-notify.sh || return 1
    chmod 644 /usr/local/lib/vps-mgr-notify.sh || return 1
    cat > "$SSH_TG_SCRIPT" <<'MONITOR_EOF' || return 1
#!/bin/bash
set -uo pipefail
source /usr/local/lib/vps-mgr-notify.sh
journalctl -u ssh.service -u sshd.service --follow --lines=0 --output=cat |
while IFS= read -r line; do
    if [[ $line =~ Accepted[[:space:]]+(password|publickey)[[:space:]]+for[[:space:]]+([^[:space:]]+)[[:space:]]+from[[:space:]]+([^[:space:]]+) ]]; then
        method=${BASH_REMATCH[1]}; user=${BASH_REMATCH[2]}; ip=${BASH_REMATCH[3]}
        title="✅ #SSH登录成功"
    elif [[ $line =~ Failed[[:space:]]+(password|publickey)[[:space:]]+for[[:space:]]+(invalid[[:space:]]+user[[:space:]]+)?([^[:space:]]+)[[:space:]]+from[[:space:]]+([^[:space:]]+) ]]; then
        method=${BASH_REMATCH[1]}; user=${BASH_REMATCH[3]}; ip=${BASH_REMATCH[4]}
        title="⚠️ #SSH登录失败"
    else
        continue
    fi
    remark=""
    if [[ -r /etc/fail2ban/f2b-whitelist.conf ]] && grep -qxF "$ip" /etc/fail2ban/f2b-whitelist.conf; then remark=" → #管理IP"; fi
    send_tg "$title
服务器: $(_html_escape "$(_srv_display)")
用户: $(_html_escape "$user")  来源: <code>$(_html_escape "$ip")</code>$remark
方式: $method  时间: $(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')" || true
done
MONITOR_EOF
    chmod 755 "$SSH_TG_SCRIPT" || return 1
    cat > /usr/local/bin/fail2ban-tg-notify.sh <<'F2B_EOF' || return 1
#!/bin/bash
source /usr/local/lib/vps-mgr-notify.sh
send_tg "🚫 #IP已封禁
服务器: $(_html_escape "$(_srv_display)")
封禁IP: <code>$(_html_escape "$1")</code>
原因: 登录失败$(_html_escape "$3")次 ($(_html_escape "$2"))
时间: $(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"
F2B_EOF
    chmod 755 /usr/local/bin/fail2ban-tg-notify.sh || return 1
    cat > /etc/fail2ban/action.d/tg-notify.conf <<'F2B_ACT' || return 1
[Definition]
actionban = /usr/local/bin/fail2ban-tg-notify.sh <ip> <name> <failures>
actionunban =
F2B_ACT
    cat > "/etc/systemd/system/$SSH_TG_SERVICE.service" <<EOF || return 1
[Unit]
Description=SSH Login Telegram Notifier
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=ssh-tg-monitor
SupplementaryGroups=systemd-journal
ExecStart=$SSH_TG_SCRIPT
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload && systemctl enable "$SSH_TG_SERVICE" --quiet &&
        systemctl restart "$SSH_TG_SERVICE" || return 1
    systemctl is-active --quiet "$SSH_TG_SERVICE" && systemctl is-enabled --quiet "$SSH_TG_SERVICE" || return 1
    msg_success "SSH 通知已启用（独立低权限用户、双栈来源地址）"
    # 在监听已经启动后测试推送；Telegram 超时不会延迟开始读取 SSH 日志。
    bash -c 'source /usr/local/lib/vps-mgr-notify.sh
send_tg "✅ #SSH监控已启动
服务器: $(_html_escape "$(_srv_display)")
监控: SSH 登录成功 / 失败 / 密码 / 公钥
时间: $(TZ=Asia/Shanghai date "+%Y-%m-%d %H:%M:%S")"' || msg_warn "SSH 监控已运行，但启动测试推送失败，请检查 Telegram 配置"
}

_federation_fields_valid() {
    [[ $1 =~ ^[1-9][0-9]*$ && $2 =~ ^[A-Za-z0-9_]+$ && $3 =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ &&
       ( $4 == controller || $4 == node ) ]]
}

# 使用同目录临时文件，避免守护进程看到半写入的配置或脚本。
_federation_write() (
    local target=$1 mode=$2 tmp
    tmp=$(mktemp "${target}.XXXXXX") || return 1
    trap 'rm -f "$tmp"' EXIT
    cat > "$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$target"
)

_federation_configure() {
    local topic=$1 token=$2 admins=$3 role=$4
    _federation_fields_valid "$topic" "$token" "$admins" "$role" || { msg_error "联防输入格式错误"; return 1; }
    _tg_config_valid || { msg_error "请先配置 TG 群和机器人"; return 1; }
    command -v python3 >/dev/null || { msg_error "联防需要 python3"; return 1; }
    mkdir -p /usr/local/lib || return 1
    write_federation_helper | _federation_write "$F2B_FED_HELPER" 0755 || return 1
    if ! F2B_REPO="$F2B_FED_REPO" F2B_REPO_TOKEN="$token" python3 "$F2B_FED_HELPER" check; then
        msg_error "无法读取 $F2B_FED_REPO 的名单，请检查仓库 Token 和网络"; return 1
    fi
    {
        printf 'F2B_REPO=%s\nF2B_REPO_TOKEN=%s\n' "$F2B_FED_REPO" "$token"
        printf 'F2B_TG_THREAD=%s\nF2B_TG_ADMINS=%s\nF2B_ROLE=%s\n' "$topic" "$admins" "$role"
    } | _federation_write "$F2B_FED_CONF" 0600 || return 1
    _federation_install
}

_federation_verify_jails() {
    # 部分版本在 reload 返回后才完成挂载。仍缺少动作时重启并检查实际运行状态。
    local attempt
    for attempt in 1 2 3 4; do
        if fail2ban-client get sshd actions | grep -qw vps-mgr-report &&
            fail2ban-client status vps-mgr-federation >/dev/null; then return 0; fi
        if (( attempt == 3 )); then systemctl restart fail2ban || return 1; fi
        sleep 1
    done
    return 1
}

_federation_install() {
    if [[ ! -s $F2B_FED_CONF ]]; then msg_error "请先通过 TG 配置粘贴 FEDERATION 配置"; return 1; fi
    local role jail='/etc/fail2ban/jail.d/zz-vps-mgr-federation.local' backup
    role=$(_tg_cfg_get "$F2B_FED_CONF" F2B_ROLE)
    [[ $role == node || $role == controller ]] || { msg_error "联防角色配置无效"; return 1; }
    if ! fail2ban-client status sshd >/dev/null 2>&1; then _install_fail2ban || return 1; fi
    install -d -m 0700 /var/lib/vps-mgr-federation || return 1
    touch /var/lib/vps-mgr-federation/empty.log || return 1
    write_federation_helper | _federation_write "$F2B_FED_HELPER" 0755 || return 1
    _federation_write /etc/fail2ban/action.d/vps-mgr-report.conf 0644 <<EOF || return 1
[Definition]
actionban = /usr/bin/python3 $F2B_FED_HELPER report <ip> <failures> <time>
norestored = 1
EOF
    _federation_write /etc/fail2ban/filter.d/vps-mgr-federation.conf 0644 <<'EOF' || return 1
[Definition]
failregex = ^(?!)<HOST>$
EOF
    backup=$(mktemp) || return 1
    if [[ -f $jail ]]; then cp "$jail" "$backup" || { rm -f "$backup"; return 1; }; fi
    _federation_write "$jail" 0644 <<'EOF' || { rm -f "$backup"; return 1; }
[sshd]
action = %(known/action)s
         vps-mgr-report

[vps-mgr-federation]
enabled = true
backend = polling
logpath = /var/lib/vps-mgr-federation/empty.log
filter = vps-mgr-federation
port = %(sshd/port)s
banaction = %(sshd/banaction)s
action = %(action_)s
bantime = -1
EOF
    if ! fail2ban-client -t || ! fail2ban-client reload || ! _federation_verify_jails; then
        if [[ -s $backup ]]; then install -m 0644 "$backup" "$jail"; else rm -f "$jail"; fi
        rm -f "$backup"; fail2ban-client reload || true; msg_error "联防 jail 加载失败，已恢复原配置"; return 1
    fi
    rm -f "$backup"
    _federation_write /etc/systemd/system/vps-mgr-federation.service 0644 <<EOF || return 1
[Unit]
Description=Reconcile the Fail2Ban SSH federation
After=network-online.target fail2ban.service
Wants=network-online.target fail2ban.service
[Service]
Type=oneshot
UMask=0077
EnvironmentFile=$F2B_FED_CONF
ExecStart=/usr/bin/python3 $F2B_FED_HELPER sync
EOF
    _federation_write /etc/systemd/system/vps-mgr-federation.timer 0644 <<'EOF' || return 1
[Unit]
Description=Refresh the shared Fail2Ban SSH blacklist
[Timer]
OnBootSec=15s
OnUnitInactiveSec=60s
AccuracySec=5s
[Install]
WantedBy=timers.target
EOF
    _federation_write /etc/systemd/system/vps-mgr-federation-tg.service 0644 <<EOF || return 1
[Unit]
Description=Fail2Ban federation Telegram controller
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
UMask=0077
EnvironmentFile=$TG_CONF
EnvironmentFile=$F2B_FED_CONF
ExecStart=/usr/bin/python3 $F2B_FED_HELPER telegram
Restart=on-failure
RestartSec=15s
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload || return 1
    if [[ $role == controller ]]; then
        systemctl enable vps-mgr-federation-tg.service --quiet && systemctl restart vps-mgr-federation-tg.service || return 1
    else
        systemctl disable --now vps-mgr-federation-tg.service --quiet || return 1
    fi
    systemctl enable --now vps-mgr-federation.timer --quiet || return 1
    systemctl start vps-mgr-federation.service || { msg_error "首次同步失败，定时器将重试。可查看 journalctl -u vps-mgr-federation"; return 1; }
    msg_success "联防已启用，角色 $role，约每分钟同步一次"
}

_federation_disable() {
    local unit
    for unit in vps-mgr-federation.timer vps-mgr-federation-tg.service; do
        if [[ -f /etc/systemd/system/$unit ]]; then systemctl disable --now "$unit" || return 1; fi
    done
    if [[ -f /etc/systemd/system/vps-mgr-federation.service ]]; then systemctl stop vps-mgr-federation.service || return 1; fi
    rm -f /etc/fail2ban/jail.d/zz-vps-mgr-federation.local || return 1
    if systemctl is-active --quiet fail2ban; then fail2ban-client reload || return 1; fi
    rm -f /etc/fail2ban/action.d/vps-mgr-report.conf /etc/fail2ban/filter.d/vps-mgr-federation.conf \
        /etc/systemd/system/vps-mgr-federation{.service,.timer,-tg.service} "$F2B_FED_CONF" "$F2B_FED_HELPER" || return 1
    systemctl daemon-reload && msg_success "本机联防已关闭，已移除凭据，保留本地同步记录"
}

_federation_menu() {
    local choice
    if [[ -s $F2B_FED_CONF ]]; then
        printf '本机角色 %s，仓库 %s，联防话题 %s\n' "$(_tg_cfg_get "$F2B_FED_CONF" F2B_ROLE)" \
            "$(_tg_cfg_get "$F2B_FED_CONF" F2B_REPO)" "$(_tg_cfg_get "$F2B_FED_CONF" F2B_TG_THREAD)"
        systemctl --no-pager list-timers --all vps-mgr-federation.timer || true
    fi
    printf '1. 粘贴 TG 和联防配置\n2. 恢复服务并立即同步\n3. 退出本机联防（删除凭据及本机联防 jail）\n0. 返回\n'
    read -rp '请选择: ' choice < /dev/tty || return 1
    case $choice in
        1) _tg_input_tokens "$(_tg_cfg_get "$TG_CONF" SERVER_NAME)" ;;
        2) _federation_install ;;
        3) _federation_disable ;;
    esac
}

do_ssh_security() {
    while true; do
        clear
        echo -e "${L_BLUE}:: Fail2Ban ::${NC}\n"

        local _fb_st
        if systemctl is-active --quiet fail2ban 2>/dev/null; then
            local _banned
            _banned=$(fail2ban-client status sshd 2>/dev/null \
                      | grep "Currently banned" | awk '{print $NF}' || echo "?")
            _fb_st="${GREEN}运行中 (已封禁: ${_banned})${NC}"
        elif command -v fail2ban-client &>/dev/null; then
            _fb_st="${YELLOW}已安装未运行${NC}"
        else
            _fb_st="${RED}未安装${NC}"
        fi

        echo -e "  Fail2Ban : $_fb_st\n"
        local _wl_count
        _wl_count=$(awk '!/^#|^[[:space:]]*$/{c++} END{print c+0}' "$F2B_WHITELIST" 2>/dev/null || echo 0)
        echo -e "  1. 白名单管理  [${_wl_count} 个 IP]"
        echo -e "  2. 查看封禁 IP 列表"
        echo -e "  3. 安装 / 修复 Fail2Ban 与 SSH 加固"
        echo -e "  4. 自动联防与 TG 解封"
        echo -e "  0. 返回\n"
        echo -ne "${BLUE}请选择 [0-4]: ${NC}"; read -r _sec_ch
        case "$_sec_ch" in
            1)
                clear
                echo -e "${L_BLUE}--- Fail2Ban 白名单 ---${NC}\n"
                echo -e "  当前白名单:"
                if [ -f "$F2B_WHITELIST" ] && grep -qv "^#\|^[[:space:]]*$" "$F2B_WHITELIST" 2>/dev/null; then
                    grep -v "^#\|^[[:space:]]*$" "$F2B_WHITELIST" | awk '{print $1}' | nl -ba | \
                        while IFS= read -r _l; do echo -e "    ${CYAN}${_l}${NC}"; done
                else
                    echo -e "    ${YELLOW}（空）${NC}"
                fi
                echo
                echo -ne "${L_PURPLE}输入要添加的 IP/CIDR (回车跳过): ${NC}"; read -r _wl_add < /dev/tty || true
                if [[ -n "$_wl_add" ]]; then
                    if validate_ip_cidr "$_wl_add"; then
                        echo "${_wl_add}" >> "$F2B_WHITELIST"
                        _f2b_reload_whitelist
                        _f2b_nft_accept add "$_wl_add"
                        _fw_persist
                        fail2ban-client set sshd unbanip "$_wl_add" >/dev/null 2>&1 || true
                        echo -e "${GREEN}✓ ${_wl_add} 已加入白名单${NC}"
                    else
                        echo -e "${RED}✗ IP 格式无效${NC}"
                    fi
                fi
                echo -ne "${L_PURPLE}输入要删除的 IP (回车跳过): ${NC}"; read -r _wl_del < /dev/tty || true
                if [[ -n "$_wl_del" ]]; then
                    if grep -qxF "$_wl_del" "$F2B_WHITELIST" 2>/dev/null; then
                        local _wl_tmp; _wl_tmp=$(mktemp)
                        if ! awk -v ip="$_wl_del" '$0 != ip' "$F2B_WHITELIST" > "$_wl_tmp" ||
                            ! mv "$_wl_tmp" "$F2B_WHITELIST"; then
                            rm -f "$_wl_tmp"; msg_error "白名单删除失败"; return 1
                        fi
                        _f2b_reload_whitelist
                        _f2b_nft_accept del "$_wl_del"
                        _fw_persist
                        echo -e "${GREEN}✓ ${_wl_del} 已从白名单移除${NC}"
                    else
                        echo -e "${RED}✗ 未在白名单中找到该 IP${NC}"
                    fi
                fi
                pause
                ;;
            2)
                clear
                echo -e "${L_YELLOW}--- Fail2Ban 封禁 IP 列表 ---${NC}\n"
                if ! command -v fail2ban-client &>/dev/null; then
                    echo -e "${RED}Fail2Ban 未安装${NC}"; pause; continue
                fi
                if [[ -s $F2B_FED_CONF ]]; then
                    fail2ban-client status vps-mgr-federation || true
                    msg_info "联防名单中的 IP 请在 TG 话题点全网解封。此菜单只解除本机 sshd 封禁。"
                fi
                fail2ban-client status sshd 2>/dev/null || echo -e "${YELLOW}fail2ban 未运行${NC}"
                echo
                echo -ne "${L_PURPLE}输入要解封的 IP (直接回车跳过): ${NC}"; read -r _unban_ip
                if [[ -n "$_unban_ip" ]]; then
                    if fail2ban-client set sshd unbanip "$_unban_ip" 2>/dev/null; then
                        echo -e "${GREEN}✓ ${_unban_ip} 已解封${NC}"
                    else
                        echo -e "${RED}✗ 解封失败，请确认 IP 是否在封禁列表中${NC}"
                    fi
                    pause
                fi
                ;;
            3) _install_fail2ban || true; pause ;;
            4) _federation_menu || true; pause ;;
            0|"") return ;;
            *) continue ;;
        esac
    done
}


# ==============================================================================
# 系统管理子菜单包装函数
# ==============================================================================

# 子菜单 5：系统维护 & 诊断
sys_maintenance_menu() {
    while true; do
        clear
        printf "${C_CYAN}=== 系统维护 & 诊断 ===${C_RESET}\n\n"
        printf " ${C_GREEN}1.${C_RESET} 系统更新\n"
        printf " ${C_GREEN}2.${C_RESET} 带宽重调 (sysctl+tc)\n"
        printf " ${C_GREEN}3.${C_RESET} IPv6 管理\n"
        printf " ${C_GREEN}4.${C_RESET} 一键参数检测\n"
        printf " ${C_GREEN}5.${C_RESET} 查看系统详情\n"
        printf " ${C_GREEN}6.${C_RESET} 修改服务器名称\n"
        printf " ${C_GREEN}7.${C_RESET} TCPing 监控\n"
        printf " ${C_GREEN}8.${C_RESET} 系统安全补丁（自动更新）\n"
        printf " ${C_GREEN}0.${C_RESET} 返回主菜单\n"
        printf "\n${C_CYAN}请选择 [0-8]: ${C_RESET}"
        read -r _msub
        case "$_msub" in
            1) do_system_update || true; pause ;;
            2) do_retune_bandwidth || true; pause ;;
            3) toggle_ipv6 || true; pause ;;
            4) do_check_all; pause ;;
            6) _set_server_name; pause ;;
            7) do_tcping_monitor || true; pause ;;
            8) _security_updates_menu || true; pause ;;
            5)
                clear
                echo -e "${L_GREEN}--- 系统深度信息 ---${NC}"
                echo -e "${L_CYAN}Kernel:${NC} $(uname -r)"
                echo -e "${L_CYAN}Uptime:${NC} $(uptime -p)"
                echo -e "${L_CYAN}CPU Model:${NC} $(grep 'model name' /proc/cpuinfo | head -1 | awk -F: '{print $2}' | sed 's/^[ \t]*//')"
                echo -e "${L_CYAN}Load Avg:${NC} $(uptime | awk -F'load average:' '{print $2}')"
                echo
                free -h
                echo
                echo -e "${L_BLUE}[ 网络连接 ]${NC}"
                if command -v ss &>/dev/null; then
                    echo -e "TCP: $(ss -s | grep TCP | head -1 | awk '{print $2}')   UDP: $(ss -s | grep UDP | head -1 | awk '{print $2}')"
                else
                    echo "TCP/UDP info unavailable (ss missing)"
                fi
                echo -e "\n${L_BLUE}[ 流量统计 (主要接口) ]${NC}"
                local DEF_IF; DEF_IF=$(ip route show default 2>/dev/null | head -1 | awk '{print $5}')
                if [ -n "$DEF_IF" ]; then
                    echo -e "接口: ${GREEN}$DEF_IF${NC}"
                    ip -s link show "$DEF_IF" | awk '/RX:/{getline; print "RX: " $1 " bytes (" $2 " pkts)"} /TX:/{getline; print "TX: " $1 " bytes (" $2 " pkts)"}'
                else
                    echo "Default interface not found."
                fi
                echo -e "\n${L_BLUE}[ 磁盘使用 ]${NC}"
                df -hT | grep -E "^/dev|^Filesystem" | head -5
                pause
                ;;
            0|"") return ;;
            *) msg_warn "无效选项"; sleep 1 ;;
        esac
    done
}

# 子菜单 6：防火墙 & 规则
sys_firewall_menu() {
    local choice p proto action addr family set mode chain handle confirm
    while true; do
        printf '\n=== nftables 防火墙（仅本脚本表）===\n1. 初始化 / 恢复开机加载\n2. 开放端口\n3. 关闭端口 / 删除规则\n4. IP 黑白名单\n5. 查看详细规则（handle、包数和字节数）\n6. 查看监听\n7. 系统 / 拦截日志\n8. 安全 / 开放模式\n9. 重建基础防火墙策略\n10. 确认 / 管理 SSH 放行端口\n0. 返回\n'
        read -rp '选择: ' choice
        case "$choice" in
            1) do_init_firewall || true ;;
            2)
                read -rp '本机监听端口（NAT 外部映射需另行配置）: ' p
                _valid_port "$p" || { msg_warn "无效端口"; continue; }
                read -rp '协议 tcp/udp/all [tcp]: ' proto; proto=${proto:-tcp}
                [[ $proto == tcp || $proto == udp || $proto == all ]] || continue
                action=add
                if [[ $proto == all ]]; then
                    _fw_element "$action" tcp_ports "$p" && _fw_element "$action" udp_ports "$p" || true
                else
                    _fw_element "$action" "${proto}_ports" "$p" || true
                fi ;;
            3)
                printf '1. 关闭普通 TCP/UDP 放行\n2. 按链和 handle 删除规则\n3. 按端口批量清理关联规则\n0. 返回\n'
                read -rp '选择：' mode
                case "$mode" in
                    1)
                        read -rp '端口：' p; _valid_port "$p" || continue
                        read -rp '协议 tcp/udp/all [all]：' proto; proto=${proto:-all}
                        case "$proto" in
                            tcp|udp) _fw_element delete "${proto}_ports" "$p" || true ;;
                            all) close_firewall_port "$p" || true ;;
                        esac
                        msg_info "只移除普通放行；SSH/TCPing/临时端口请用对应菜单或批量清理；开放模式下不等于封禁" ;;
                    2)
                        nft -j list table inet "$FW_TABLE" | jq -r '.nftables[].chain? | select(.name != null) | .name'
                        read -rp '链 [input]：' chain; chain=${chain:-input}
                        [[ $chain =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || continue
                        while true; do
                            nft -a list chain inet "$FW_TABLE" "$chain" || break
                            read -rp '删除的 handle（0 返回）：' handle
                            [[ -n $handle && $handle != 0 ]] || break
                            read -rp '确认删除此规则？可能影响封禁/ACL/计量 [y/N]：' confirm
                            [[ $confirm == [yY] ]] && { _fw_delete_rule "$chain" "$handle" || true; }
                        done ;;
                    3)
                        read -rp '端口（TCP+UDP）：' p; _valid_port "$p" || continue
                        read -rp '清理该端口放行、ACL、CN 和配额配置（不卸载代理）？[y/N]：' confirm
                        [[ $confirm == [yY] ]] && { _fw_remove_port "$p" || true; } ;;
                esac ;;
            4)
                read -rp '类型 block/allow（白名单不绕过配额或代理 ACL）: ' set
                [[ $set == block || $set == allow ]] || continue
                read -rp '操作 add/delete: ' action
                read -rp 'IPv4/IPv6 或 CIDR: ' addr
                validate_ip_cidr "$addr" || { msg_warn "无效地址"; continue; }
                family=4; [[ $addr == *:* ]] && family=6
                _fw_element "$action" "$set$family" "$addr" || true ;;
            5) nft -a list table inet "$FW_TABLE" || true ;;
            6) ss -tulpn ;;
            7) _fw_logs_menu ;;
            8)
                read -rp '1 安全模式 DROP（默认） / 2 开放模式 ACCEPT：' mode
                case "$mode" in
                    1) _fw_set_policy drop || true ;;
                    2)
                        msg_warn "未显式拦截的监听端口将对外开放；黑名单、配额、ACL 和其他表仍有效"
                        read -rp '确认切换开放模式？[y/N]：' confirm
                        [[ $confirm == [yY] ]] && { _fw_set_policy accept || true; } ;;
                esac ;;
            9)
                read -rp '重建基础链为 DROP？保留业务集合/配额，移除基础链手工编辑 [y/N]：' confirm
                [[ $confirm == [yY] ]] && { _fw_rebuild || true; } ;;
            10) _fw_manage_ssh_port || true ;;
            0|"") return ;;
        esac
    done
}


# ==============================================================================
# SECTION 7: 代理服务模块（来自 Snell+Realm+SS.sh）
# ==============================================================================


get_country_code_for_ip() {
    local ip=$1
    local code=""
    code=$(curl -s --max-time 3 "https://ipapi.co/${ip}/country/" | tr -d '[:space:]')
    if [[ -z "$code" || ${#code} -ne 2 ]]; then
        code=$(curl -s --max-time 3 "https://ipinfo.io/${ip}/country" | tr -d '[:space:]')
    fi
    if [[ -z "$code" || ${#code} -ne 2 ]]; then
        code=$(curl -s --max-time 3 "https://ip-api.com/json/${ip}" | jq -r '.countryCode // empty' 2>/dev/null || true)
    fi
    if [[ -z "$code" || ${#code} -ne 2 ]]; then
        echo "UN"
    else
        echo "${code^^}"
    fi
}

# Give the journal reader traversal, never access to proxy/quota secrets.
_tg_permissions() {
    if id ssh-tg-monitor >/dev/null 2>&1; then
        chown root:ssh-tg-monitor "$WORK_DIR" || return 1
        chmod 710 "$WORK_DIR" || return 1
        local f
        for f in "$TG_CONF" "$CACHE_FILE" "$F2B_WHITELIST"; do
            [[ -f $f ]] || continue
            chown root:ssh-tg-monitor "$f" && chmod 640 "$f" || return 1
        done
    else
        chmod 700 "$WORK_DIR" || return 1
        [[ ! -f "$CACHE_FILE" ]] || chmod 600 "$CACHE_FILE"
    fi
}

check_system() {
    [[ -d /run/systemd/system && $(cat /proc/1/comm) == systemd ]] || {
        msg_error "需要以 systemd 为 PID 1 的系统；普通 Docker 容器不支持"; return 1;
    }
    command -v apt-get >/dev/null || { msg_error "仅支持 Debian 11+/Ubuntu 20.04+"; return 1; }
    mkdir -p "$WORK_DIR" || return 1
    _tg_permissions
}

setup_log_rotation() {
    if command -v logrotate &>/dev/null; then
        # 总是覆盖写入最新的日志轮转配置，确保旧版本升级后能生效
        cat > /etc/logrotate.d/proxy-manager <<'EOF' || { msg_warn "logrotate 配置写入失败"; return 1; }
/var/log/proxy-manager.log {
    daily
    rotate 7
    compress
    missingok
    notifempty
    create 600 root root
}
EOF
        chmod 644 /etc/logrotate.d/proxy-manager
    fi
}

# ------------------------------------------------------------------------------
# 配置文件验证
# ------------------------------------------------------------------------------
validate_realm_config() {
    local config_file=$1
    [[ ! -f "$config_file" ]] && return 1
    # 校验 JSON 有效 + endpoints 为数组 + 每个 endpoint 含 listen/remote 字符串字段
    jq -e '
        (.endpoints | type == "array") and
        ([.endpoints[] | select((.listen | type) != "string" or (.remote | type) != "string")] | length == 0) and
        (([.endpoints[].listen] | length) == ([.endpoints[].listen] | unique | length))
    ' "$config_file" >/dev/null 2>&1
}

# 创建 snell 模板服务文件 (snell@.service，%i = 端口号)
create_snell_template_service() {
    cat > "$SNELL_SERVICE_FILE" <<EOF
[Unit]
Description=Snell Proxy Service (port %i)
After=network.target $FW_SERVICE.service
Requires=$FW_SERVICE.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=${SNELL_USER}
Group=${SNELL_USER}
AmbientCapabilities=CAP_NET_BIND_SERVICE
ExecStart="${SNELL_BIN}" -c "${SNELL_CONFIG_DIR}/snell-%i.conf"
Restart=on-failure
RestartSec=2
LimitNOFILE=${ULIMIT_NOFILE}
LimitNPROC=${ULIMIT_NOFILE}
OOMScoreAdjust=-200
NoNewPrivileges=yes
ProtectSystem=strict
PrivateTmp=true
PrivateDevices=true
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF
}

# ------------------------------------------------------------------------------
# 网络与服务器信息
# ------------------------------------------------------------------------------




get_geo_info() {
    local ip=$1 data _parsed country_code="" country_name="" city=""
    local sources=(
        "https://ipapi.co/${ip}/json/"
        "https://ipinfo.io/${ip}/json"
        "https://ip-api.com/json/${ip}"
    )
    for api in "${sources[@]}"; do
        data=$(curl -sf --max-time 8 "$api" 2>/dev/null) || continue
        _parsed=$(printf '%s' "$data" | jq -r '
            if .country_code then
                [.country_code, (.country_name // .country // ""), (.city // "")]
            elif .countryCode then
                [.countryCode, (.country // ""), (.city // "")]
            elif .country then
                [.country, .country, (.city // "")]
            else empty
            end | @tsv' 2>/dev/null) || continue
        [[ -z "$_parsed" ]] && continue
        IFS=$'\t' read -r country_code country_name city <<< "$_parsed"
        country_code="${country_code^^}"
        [[ -n "$country_code" ]] && { SERVER_COUNTRY_CODE=$country_code; SERVER_COUNTRY_NAME=${country_name:-$country_code}; SERVER_CITY=${city:-Unknown}; return 0; }
    done
    return 1
}

# 安全解析缓存文件（仅提取白名单字段，不使用 source 以防代码注入）
_read_cache_value() {
    # $1: key, $2: file — awk 逐字段精确匹配，无正则注入风险
    local _val
    _val=$(awk -F= -v k="$1" \
        '$1 == k { v = substr($0, length(k)+2); gsub(/^["'"'"']|["'"'"']$/, "", v); print v; exit }' \
        "$2" 2>/dev/null || true)
    printf '%s' "$_val"
}

get_server_info() {
    local _ip _cc _cn _city
    if [[ -f "$CACHE_FILE" ]] && [[ $(($(date +%s) - $(stat -c %Y "$CACHE_FILE"))) -lt $CACHE_TTL ]]; then
        _ip=$(_read_cache_value   "SERVER_IP"           "$CACHE_FILE")
        _cc=$(_read_cache_value   "SERVER_COUNTRY_CODE" "$CACHE_FILE")
        _cn=$(_read_cache_value   "SERVER_COUNTRY_NAME" "$CACHE_FILE")
        _city=$(_read_cache_value "SERVER_CITY"         "$CACHE_FILE")
        if _valid_ipv4 "$_ip"; then
            SERVER_IP="$_ip"
            [[ $_cc =~ ^[A-Za-z]{2}$ ]] || _cc=UN
            SERVER_COUNTRY_CODE="${_cc^^}"
            SERVER_COUNTRY_NAME="${_cn:-Unknown}"
            SERVER_CITY="${_city:-Unknown}"
            return 0
        fi
    fi
    _ip=$(get_public_ip 2>/dev/null || true)
    if _valid_ipv4 "$_ip"; then
        SERVER_IP="$_ip"
        SERVER_COUNTRY_CODE=UN; SERVER_COUNTRY_NAME=Unknown; SERVER_CITY=Unknown
        get_geo_info "$_ip" || true
        mkdir -p "$WORK_DIR"
        {
            printf 'SERVER_IP=%s\n'           "$SERVER_IP"
            printf 'SERVER_COUNTRY_CODE=%s\n' "$SERVER_COUNTRY_CODE"
            printf 'SERVER_COUNTRY_NAME=%s\n' "$SERVER_COUNTRY_NAME"
            printf 'SERVER_CITY=%s\n'         "$SERVER_CITY"
        } > "$CACHE_FILE"
        chmod 600 "$CACHE_FILE"
        _tg_permissions
    fi
}


# ------------------------------------------------------------------------------
# 核心服务管理逻辑
# ------------------------------------------------------------------------------

_snell_version_valid() {
    [[ ${1:-} =~ ^v[0-9]+\.[0-9]+\.[0-9]+(b[0-9]+)?$ ]]
}

_snell_binary_version() {
    local raw line
    [[ -x $1 ]] || return 1
    raw=$(timeout 5 "$1" --version 2>&1) || return 1
    while IFS= read -r line; do
        if [[ $line =~ (^|[[:space:]])snell-server[[:space:]]+(v[0-9]+\.[0-9]+\.[0-9]+(b[0-9]+)?)([[:space:]]+\([^()]*\))?[[:space:]]*$ ]]; then
            printf '%s\n' "${BASH_REMATCH[2]}"; return 0
        fi
    done <<< "$raw"
    return 1
}

_snell_stable_version() {
    # 官方 v6.0.0 没有 beta 后缀但仍在测试；官方转正后再放开该大版本。
    [[ ${1:-} =~ ^v[1-5]\.[0-9]+\.[0-9]+$ ]]
}

_snell_version_lt() {
    local current=${1#v} target=${2#v}
    dpkg --compare-versions "${current/b/~b}" lt "${target/b/~b}"
}

_snell_arch_supported() {
    case "$SNELL_ARCH" in
        amd64|i386|aarch64) return 0 ;;
        armv7l) [[ ${1#v} == [1-5].* ]] && return 0 ;;
    esac
    msg_error "Snell $1 不提供当前架构 $SNELL_ARCH 的官方包；V6 支持 amd64/i386/aarch64，armv7l 请选 V5"
    return 1
}

_snell_url_version() {
    local filename=${1%%\?*}
    filename=${filename##*/}
    [[ $filename =~ ^snell-server-(v[0-9]+\.[0-9]+\.[0-9]+(b[0-9]+)?)-linux-(amd64|i386|aarch64|armv7l)\.zip$ ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

# 获取已安装的版本号
get_installed_version() {
    local service_name=$1
    local bin_path=$2
    local ver=""
    case "$service_name" in
        snell)
            if [[ -f "$bin_path" ]]; then
                ver=$(_snell_binary_version "$bin_path") || ver=""
                if [[ -z $ver && -f $SNELL_VERSION_FILE && ! -L $SNELL_VERSION_FILE ]]; then
                    local owner mode
                    owner=$(stat -c %u "$SNELL_VERSION_FILE" 2>/dev/null) || owner=""
                    mode=$(stat -c %a "$SNELL_VERSION_FILE" 2>/dev/null) || mode=""
                    if [[ $owner == 0 && $mode =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 8#022) == 0 )); then
                        ver=$(cat "$SNELL_VERSION_FILE" 2>/dev/null || true)
                        _snell_version_valid "$ver" || ver=""
                    fi
                fi
            fi
            ;;
        realm|sing-box)
            if [[ -x "$bin_path" ]]; then
                local raw
                if [[ $service_name == realm ]]; then
                    raw=$(timeout 5 "$bin_path" --version 2>&1 || timeout 5 "$bin_path" -V 2>&1) || raw=""
                else
                    raw=$(timeout 5 "$bin_path" version 2>&1) || raw=""
                fi
                # 保留预发布后缀，避免把本地 beta 误当成同版本正式版。
                ver=$(printf '%s\n' "$raw" | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?' | head -1 || true)
                [[ -n "$ver" && "$ver" != v* ]] && ver="v${ver}"
            fi
            ;;
    esac
    echo "${ver:-未知}"
}

check_service_status() {
    local service_name=$1
    local bin_path=$2

    if [[ ! -f "$bin_path" ]]; then
        printf '%b' "${C_RED}未安装${C_RESET}"
        return
    fi

    # Snell 使用模板服务 snell@.service，每个节点是独立实例
    if [[ "$service_name" == "snell" ]]; then
        if ! systemctl cat "snell@.service" &>/dev/null; then
            printf '%b' "${C_YELLOW}已安装 (模板服务丢失)${C_RESET}"
            return
        fi
        local active_cnt
        active_cnt=$(systemctl list-units --type=service --state=active 'snell@*' --no-legend 2>/dev/null | grep -c 'snell@' || echo 0)
        if [[ "$active_cnt" -gt 0 ]]; then
            printf '%b' "${C_GREEN}运行中 (${active_cnt} 实例)${C_RESET}"
        else
            printf '%b' "${C_YELLOW}已停止${C_RESET}"
        fi
        return
    fi

    if ! systemctl cat "${service_name}.service" &>/dev/null; then
        printf '%b' "${C_YELLOW}已安装 (服务丢失)${C_RESET}"
        return
    fi
    if systemctl is-active --quiet "${service_name}.service"; then
        printf '%b' "${C_GREEN}运行中${C_RESET}"
    elif systemctl is-enabled --quiet "${service_name}.service"; then
        printf '%b' "${C_YELLOW}已停止${C_RESET}"
    else
        printf '%b' "${C_RED}已禁用${C_RESET}"
    fi
}

# ------------------------------------------------------------------------------
# 版本检查与更新
# ------------------------------------------------------------------------------

# V6 尚为 beta，不能仅按下载文件有没有 b 后缀判断稳定版。
_snell_latest_stable() {
    local _html _ver
    _html=$(curl -fsSL --max-time 12 "$SNELL_KB_URL" 2>/dev/null) \
        || { echo "$SNELL_VERSION_OVERRIDE"; return; }
    _ver=$(printf '%s' "$_html" \
        | grep -oE 'snell-server-v[1-5]\.[0-9]+\.[0-9]+-linux' \
        | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' \
        | sort -V | tail -1) || _ver=""
    # 新页面可能仅保留 V6 和旧 V4 下载链接，不能因此把 V5 误判为过期。
    if _snell_stable_version "$_ver" && ! _snell_version_lt "$_ver" "$SNELL_VERSION_OVERRIDE"; then
        echo "$_ver"
    else echo "$SNELL_VERSION_OVERRIDE"; fi
}

# 后台空闲检查新版本 (每24小时一次)，结果写入缓存
check_updates_background() {
    # 如果缓存文件存在且未超期，跳过
    if [[ -f "$UPDATE_CHECK_CACHE" ]] && \
       [[ $(( $(date +%s) - $(stat -c %Y "$UPDATE_CHECK_CACHE" 2>/dev/null || echo 0) )) -lt $UPDATE_CHECK_INTERVAL ]]; then
        return 0
    fi

    # 在后台执行，不阻塞启动（子 shell 继承函数作用域，变量天然隔离）
    (
        results=""
        NL=$'\n'

        # 检查 Snell (从 Surge KB 抓稳定版，无 GitHub API)
        snell_installed=""
        [[ -f "$SNELL_BIN" ]] && snell_installed=$(get_installed_version snell "$SNELL_BIN")
        if [[ -n "$snell_installed" && -f "$SNELL_BIN" ]]; then
            snell_latest=$(_snell_latest_stable)
            if _snell_version_valid "$snell_installed" &&
                _snell_version_lt "$snell_installed" "$snell_latest"; then
                results+="snell:${snell_latest}${NL}"
            fi
        fi

        # 检查 Realm 最新版本
        _realm_latest_file=$(mktemp)
        trap 'rm -f "$_realm_latest_file"' EXIT
        if [[ -f "$REALM_BIN" ]]; then
            curl -s --max-time 10 "https://api.github.com/repos/zhboner/realm/releases/latest" \
                | jq -r '.tag_name // empty' > "$_realm_latest_file" 2>/dev/null &
        fi
        wait

        if [[ -f "$REALM_BIN" ]]; then
            realm_latest=$(cat "$_realm_latest_file" 2>/dev/null || true)
            rm -f "$_realm_latest_file"
            realm_installed=$(get_installed_version realm "$REALM_BIN")
            if [[ -n "$realm_latest" && -n "$realm_installed" && "$realm_latest" != "$realm_installed" && "$realm_installed" != "未知" ]]; then
                results+="realm:${realm_latest}${NL}"
            fi
        fi

        # 写入缓存 (真实换行)
        printf '%s' "$results" > "$UPDATE_CHECK_CACHE"
    ) &
    disown 2>/dev/null || true
}

# 读取缓存，返回某服务的最新版本 (如有)
get_cached_latest_version() {
    local service_name=$1
    if [[ ! -f "$UPDATE_CHECK_CACHE" ]]; then echo ""; return; fi
    local latest installed
    latest=$(grep -m1 "^${service_name}:" "$UPDATE_CHECK_CACHE" 2>/dev/null | cut -d: -f2) || latest=""
    if [[ $service_name == snell ]]; then
        _snell_stable_version "$latest" || return 0
        installed=$(get_installed_version snell "$SNELL_BIN")
        _snell_version_valid "$installed" || return 0
        _snell_version_lt "$installed" "$latest" || return 0
    fi
    printf '%s\n' "$latest"
}

# 复用每日任务，只通知已安装的代理；不调用安装、配置或服务重启入口。
_proxy_updates_notify() (
    local service bin repo label menu installed current tag latest marker key notice="" result=0 index tmp
    local -a pending_services=() pending_versions=()
    umask 077
    mkdir -p "$WORK_DIR" || return 1
    exec 9>"$WORK_DIR/proxy-updates.lock" || return 1
    flock -n 9 || return 0
    _tg_resolve_channel update
    for service in realm sing-box; do
        case $service in
            realm) bin=$REALM_BIN; repo=zhboner/realm; label=Realm; menu=3 ;;
            sing-box) bin=$SBX_BIN; repo=SagerNet/sing-box; label=sing-box; menu=2 ;;
        esac
        [[ -x $bin ]] || continue
        installed=$(get_installed_version "$service" "$bin")
        current=${installed#v}
        if [[ ! $current =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]]; then
            msg_warn "$label 本地版本无法识别，跳过本次更新检查"
            result=1; continue
        fi
        if ! tag=$(get_latest_github_release "$repo") || [[ ! $tag =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            msg_warn "$label 正式版查询失败或版本格式异常，下次每日任务重试"
            result=1; continue
        fi
        latest=${tag#v}
        current=${current%%+*}
        dpkg --compare-versions "${current/-/'~'}" lt "$latest" || continue
        marker="$WORK_DIR/proxy-update-$service.notice"
        key="$TG_CHAT_ID:$TG_THREAD_ID:$latest"
        [[ ! -f $marker || $(cat "$marker") != "$key" ]] || continue
        notice+="${notice:+$'\n\n'}$label: $installed → v$latest"
        notice+=$'\n'"更新入口：菜单 16 → $menu"
        notice+=$'\n'"https://github.com/$repo/releases/tag/$tag"
        pending_services+=("$service"); pending_versions+=("$key")
    done
    [[ -n $notice ]] || return "$result"
    notice="📦 #代理程序更新 $(get_node_id)"$'\n\n'"$notice"$'\n\n仅提醒，未下载、安装或重启代理；请先在测试机验证，再手动升级。'
    log_message INFO "$notice"
    if ! _tg_config_valid || [[ ! $TG_THREAD_ID =~ ^[1-9][0-9]*$ ]]; then
        msg_info "TG 或程序更新话题未配置，代理更新信息仅记录在本地日志（菜单 3 → 1，第 6 项）"
        return "$result"
    fi
    send_telegram "$notice" "" plain || return 1
    # 只在送达后记版本；失败/未配置 TG 时保留重试机会。
    for index in "${!pending_services[@]}"; do
        tmp=$(mktemp "$WORK_DIR/.proxy-update.XXXXXX") || return 1
        if ! { printf '%s\n' "${pending_versions[$index]}" > "$tmp" &&
            mv -fT "$tmp" "$WORK_DIR/proxy-update-${pending_services[$index]}.notice"; }; then
            rm -f "$tmp"
            msg_warn "代理更新提醒已发送，但去重记录保存失败，下次可能重复提醒"
            return 1
        fi
    done
    return "$result"
)

# 更新单个服务
update_service() {
    local service_name=$1

    case "$service_name" in
        snell)
            if [[ ! -f "$SNELL_BIN" ]]; then msg_error "Snell 未安装。"; return; fi
            local installed _latest snell_input
            installed=$(get_installed_version snell "$SNELL_BIN")
            msg_step "正在从 Surge KB 查询最新稳定版..."
            _latest=$(_snell_latest_stable)
            printf "  当前已安装: ${C_YELLOW}%s${C_RESET}\n" "$installed"
            printf "  最新稳定版: ${C_GREEN}%s${C_RESET}\n" "$_latest"
            printf '\n  1. %s（官方 beta，客户端须支持 Snell V6）\n' "$SNELL_BETA_VERSION"
            printf '  2. %s（稳定版）\n' "$_latest"
            printf '  也可输入版本号（含 bN）或完整 HTTPS 下载链接；q 返回\n'
            printf '  回车仅更新当前大版本的稳定版，不跨版本或降级\n'
            printf "${C_PURPLE}>>> ${C_RESET}"
            read -r snell_input || return 1
            snell_input="${snell_input// /}"

            local target_version snell_download_url
            if [[ $snell_input == q || $snell_input == Q ]]; then return 0
            elif [[ -z "$snell_input" ]]; then
                if ! _snell_version_valid "$installed" || [[ ${installed%%.*} != "${_latest%%.*}" ]] ||
                    ! _snell_version_lt "$installed" "$_latest"; then
                    msg_info "没有可默认安装的同大版本稳定更新；V6 beta 或切换版本请显式选择"; return 0
                fi
                target_version="$_latest"
                snell_download_url="https://dl.nssurge.com/snell/snell-server-${target_version}-linux-${SNELL_ARCH}.zip"
            elif [[ $snell_input == 1 || $snell_input == 2 ]]; then
                target_version=$SNELL_BETA_VERSION
                [[ $snell_input != 2 ]] || target_version=$_latest
                snell_download_url="https://dl.nssurge.com/snell/snell-server-${target_version}-linux-${SNELL_ARCH}.zip"
            elif [[ "$snell_input" =~ ^https:// ]]; then
                snell_download_url="$snell_input"
                target_version=$(_snell_url_version "$snell_input") || target_version="(自定义)"
            elif [[ "$snell_input" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(b[0-9]+)?$ ]]; then
                [[ "$snell_input" != v* ]] && snell_input="v${snell_input}"
                target_version="$snell_input"
                snell_download_url="https://dl.nssurge.com/snell/snell-server-${target_version}-linux-${SNELL_ARCH}.zip"
            else
                msg_error "格式无法识别，请输入 1/2、版本号或完整 HTTPS URL。"
                return 1
            fi

            if [[ $target_version != '(自定义)' ]]; then
                _snell_arch_supported "$target_version" || return 1
            fi
            if [[ "$installed" == "$target_version" ]] && _snell_stable_version "$target_version"; then
                msg_info "Snell 已是 ${target_version}，无需更新。"
                return 0
            fi
            [[ $target_version != v6.* ]] || msg_warn "V6 目前是 beta；请将 Surge 配置设为 version=6，并保持两端版本兼容"

            msg_step "正在更新 Snell -> ${target_version}..."
            printf "  下载: ${C_CYAN}%s${C_RESET}\n" "$snell_download_url"
            install_service "snell" "$SNELL_USER" "$SNELL_BIN" "$SNELL_CONFIG_DIR" "$snell_download_url" "zip" "true" || return 1
            # 同步更新 template service 文件（含 OOMScoreAdjust/RestartSec/StartLimitIntervalSec）
            create_snell_template_service && systemctl daemon-reload || return 1
            msg_success "Snell 已更新到 ${target_version}。"
            rm -f "$UPDATE_CHECK_CACHE"
            ;;
        sing-box)
            if [[ ! -x "$SBX_BIN" ]]; then msg_error "sing-box 未安装。"; return; fi
            local cur; cur=$(get_installed_version sing-box "$SBX_BIN")
            msg_step "正在更新 sing-box (当前 ${cur:-?}，重新下载最新版)..."
            if sbx_install_core force; then
                msg_success "sing-box 已更新。"
                rm -f "$UPDATE_CHECK_CACHE"
            else
                msg_error "sing-box 更新失败。"; return 1
            fi
            ;;
        realm)
            if [[ ! -f "$REALM_BIN" ]]; then msg_error "Realm 未安装。"; return; fi
            local installed
            installed=$(get_installed_version realm "$REALM_BIN")
            msg_step "正在查询 Realm 最新版本..."
            local latest
            latest=$(curl -s --max-time 15 "https://api.github.com/repos/zhboner/realm/releases/latest" | jq -r '.tag_name // empty' 2>/dev/null || true)
            if [[ -z "$latest" ]]; then msg_error "无法获取最新版本，请检查网络。"; return; fi
            printf "  已安装版本: ${C_YELLOW}%s${C_RESET}\n" "$installed"
            printf "  GitHub 最新: ${C_GREEN}%s${C_RESET}\n" "$latest"
            if [[ "$installed" == "$latest" ]]; then
                msg_info "Realm 已是最新版本，无需更新。"
                printf "\n${C_CYAN}按任意键返回...${C_RESET}"; read -rsn1; return
            fi
            msg_step "正在更新 Realm ${installed} -> ${latest}..."
            local arch_name="x86_64-unknown-linux-gnu"
            [[ "$SS_ARCH" == "aarch64" ]] && arch_name="aarch64-unknown-linux-gnu"
            [[ "$SS_ARCH" == "armv7l"  ]] && arch_name="armv7-unknown-linux-gnueabihf"
            local url="https://github.com/zhboner/realm/releases/download/${latest}/realm-${arch_name}.tar.gz"
            install_service "realm" "$REALM_USER" "$REALM_BIN" "$REALM_CONFIG_DIR" "$url" "tar" "true" || return 1
            # 同步更新 service 文件（含 OOMScoreAdjust/RestartSec/StartLimitIntervalSec）
            create_realm_service_file
            systemctl daemon-reload
            msg_success "Realm 已更新到 ${latest}。"
            rm -f "$UPDATE_CHECK_CACHE"
            ;;
        *) msg_error "未知服务: $service_name" ;;
    esac
}

install_service() {
    local service=$1 user=$2 destination=$3 config_dir=$4 url=$5 archive_type=$6 force=${7:-false}
    [[ $url == https://* ]] || { msg_error "下载地址必须使用 HTTPS"; return 1; }
    if [[ -f $destination && $force != true ]]; then
        local answer; read -rp "$service 已安装，覆盖程序并保留配置？[y/N]: " answer
        [[ $answer == y || $answer == Y ]] || return 1
    fi
    local tmp member candidate snell_version=""
    tmp=$(mktemp -d) || return 1
    candidate="$tmp/candidate"
    if ! curl -fSL --connect-timeout 10 --max-time 180 --retry 2 "$url" -o "$tmp/archive"; then
        rm -rf "$tmp"; msg_error "下载失败；原程序保持运行"; return 1
    fi
    if [[ $service == sing-box || $service == realm ]]; then
        local repo tag checksum
        repo=SagerNet/sing-box; [[ $service == realm ]] && repo=zhboner/realm
        tag=${url%/*}; tag=${tag##*/}
        checksum=$(curl -fsSL --connect-timeout 5 --max-time 20 --retry 1 \
            "https://api.github.com/repos/$repo/releases/tags/$tag" |
            jq -er --arg url "$url" '.assets[] | select(.browser_download_url == $url) | .digest') || checksum=""
        checksum=${checksum#sha256:}
        [[ $checksum =~ ^[0-9a-fA-F]{64}$ ]] &&
            printf '%s  %s\n' "$checksum" "$tmp/archive" | sha256sum -c - >/dev/null ||
            { rm -rf "$tmp"; msg_error "官方 SHA256 不可用或校验失败；未替换程序"; return 1; }
    fi
    if [[ $archive_type == zip ]]; then
        member=$(unzip -Z1 "$tmp/archive" | awk -F/ -v name="${destination##*/}" '$NF==name {print; exit}') || member=""
        [[ -n $member ]] && unzip -p "$tmp/archive" "$member" > "$candidate" ||
            { rm -rf "$tmp"; msg_error "ZIP 中没有有效程序"; return 1; }
    else
        member=$(tar -tf "$tmp/archive" | awk -F/ -v name="${destination##*/}" '$NF==name {print; exit}') || member=""
        [[ -n $member ]] && tar -xOf "$tmp/archive" "$member" > "$candidate" ||
            { rm -rf "$tmp"; msg_error "TAR 中没有有效程序"; return 1; }
    fi
    [[ $(od -An -tx1 -N4 "$candidate" | tr -d ' \n') == 7f454c46 ]] ||
        { rm -rf "$tmp"; msg_error "下载内容不是 ELF 程序"; return 1; }
    chmod 755 "$candidate"
    case "$service" in
        sing-box)
            "$candidate" version >/dev/null &&
                { [[ ! -s "$SBX_CONF" ]] || "$candidate" check -c "$SBX_CONF"; } ||
                { rm -rf "$tmp"; return 1; } ;;
        realm) "$candidate" --version >/dev/null || { rm -rf "$tmp"; return 1; } ;;
        snell)
            local status=0 expected_version
            expected_version=$(_snell_url_version "$url") || expected_version=""
            snell_version=$(_snell_binary_version "$candidate") || snell_version=""
            if [[ -n $snell_version && -n $expected_version && $snell_version != "$expected_version" ]]; then
                rm -rf "$tmp"; msg_error "Snell 程序版本与下载目标不符，未替换程序"; return 1
            fi
            if [[ -z $snell_version ]]; then
                if [[ $expected_version == v6.* ]]; then
                    rm -rf "$tmp"; msg_error "无法确认下载的 Snell V6 版本，未替换程序"; return 1
                fi
                timeout 5 "$candidate" -h > "$tmp/help" 2>&1 || status=$?
                (( status <= 1 )) && grep -qiE 'snell|usage' "$tmp/help" ||
                    { rm -rf "$tmp"; msg_error "Snell 程序验证失败"; return 1; }
                # 老程序仅能从明确的官方下载文件名恢复版本；自定义未知包不能沿用旧记录。
                [[ $url != https://dl.nssurge.com/snell/snell-server-* ]] || snell_version=$expected_version
            fi ;;
    esac
    id "$user" >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -d /nonexistent "$user" || {
        rm -rf "$tmp"; return 1;
    }
    mkdir -p "$config_dir" "$(dirname "$destination")" || { rm -rf "$tmp"; return 1; }
    if ! _replace_binary "$candidate" "$destination" "$service"; then rm -rf "$tmp"; return 1; fi
    rm -rf "$tmp"
    if [[ $service == snell ]]; then
        if [[ -n $snell_version ]]; then
            local version_tmp
            version_tmp=$(mktemp "$config_dir/.snell-version.XXXXXX") || return 1
            if ! { printf '%s\n' "$snell_version" > "$version_tmp" && chmod 600 "$version_tmp" &&
                mv -fT "$version_tmp" "$SNELL_VERSION_FILE"; }; then
                rm -f "$version_tmp"; msg_error "Snell 已替换，但版本记录保存失败"; return 1
            fi
        else
            rm -f "$SNELL_VERSION_FILE" || return 1
            msg_warn "自定义 Snell 版本无法识别，已清理旧版本记录"
        fi
    fi
    msg_success "$service 程序已安装"
}

_replace_binary() {
    local candidate=$1 destination=$2 service=$3 unit failed=0 tmp
    local -a active=()
    if [[ $service == snell ]]; then
        mapfile -t active < <(systemctl list-units --type=service --state=active 'snell@*' --no-legend | awk '{print $1}')
    elif systemctl is-active --quiet "$service"; then active=("$service"); fi
    tmp=$(mktemp -d "$(dirname "$destination")/.vps-binary.XXXXXX") || return 1
    if [[ -f $destination ]]; then cp -p "$destination" "$tmp/previous" || { rm -rf "$tmp"; return 1; }; fi
    install -m755 "$candidate" "$tmp/next" && mv -f "$tmp/next" "$destination" ||
        { rm -rf "$tmp"; return 1; }
    for unit in "${active[@]}"; do
        systemctl restart "$unit" || failed=1
        sleep 1
        systemctl is-active --quiet "$unit" || failed=1
    done
    if (( failed )); then
        if [[ -f "$tmp/previous" ]]; then
            mv -f "$tmp/previous" "$destination" || return 1
            for unit in "${active[@]}"; do systemctl restart "$unit" || msg_error "$unit 恢复失败"; done
        else
            rm -f "$destination"
        fi
        rm -rf "$tmp"; msg_error "新程序启动失败，已回退"; return 1
    fi
    rm -rf "$tmp"
}

# 根据 CPU 架构选择最优加密算法
# x86_64 有 AES-NI 硬件指令，aes-128-gcm 更快；ARM 无 AES-NI，chacha20 软件实现更快
# 为已有 SS config.json 补全全局优化参数（存量机器迁移用）
# fast_open  : TCP Fast Open，减少握手 RTT（需 sysctl tcp_fastopen=3，iptables+rely.sh 已配置）
# no_delay   : TCP_NODELAY，消除 Nagle 缓冲延迟
# mode       : tcp_and_udp，同时开启 UDP 中继（DNS/游戏加速等）
# timeout    : 连接空闲超时 300s，防止僵尸连接耗尽资源
# udp_timeout: UDP 关联超时 60s
install_realm() {
    _fw_ensure || return 1
    if [[ "$SS_ARCH" == "unsupported" ]]; then die "不支持架构"; fi
    local arch="$SS_ARCH"

    local latest_tag
    latest_tag=$(get_latest_github_release "zhboner/realm" "v2.7.0")
    local arch_name=""
    case "$arch" in
        amd64) arch_name="x86_64-unknown-linux-gnu" ;;
        aarch64) arch_name="aarch64-unknown-linux-gnu" ;; 
        armv7l) arch_name="armv7-unknown-linux-gnueabihf" ;;
        *) die "不支持 Realm 的当前架构: $arch" ;;
    esac

    local url="https://github.com/zhboner/realm/releases/download/${latest_tag}/realm-${arch_name}.tar.gz"
    
    install_service "realm" "$REALM_USER" "$REALM_BIN" "$REALM_CONFIG_DIR" "$url" "tar" || return

    # 初始化空配置
    # network 块仅使用 realm 实际支持的键（未知键 realm 会静默忽略，不会报错也不会生效）：
    # tcp_timeout 5         : 连接落地的握手超时 5s，落地失效时快速放弃而非长时间挂起
    # tcp_keepalive 15      : keepalive 探测间隔 15s，及时发现并回收已死的落地连接
    # tcp_keepalive_probe 3 : 连续 3 次探测无响应即判定断开
    # （realm 默认即开启 TCP_NODELAY 与 splice 零拷贝，无需也无法在配置里显式声明）
    # dns.cache_size 512    : 缓存远端 DNS，避免每条连接重复解析（50+ 节点必要）
    # dns.min/max_ttl       : 60-3600s 缓存窗口，max_ttl 1h 避免50+节点高频DNS重解析
    if [[ ! -f "$REALM_CONFIG_FILE" ]]; then
        cat > "$REALM_CONFIG_FILE" <<'REALM_INIT_EOF'
{
  "log": {"level": "warn"},
  "dns": {
    "mode": "ipv4_then_ipv6",
    "min_ttl": 60,
    "max_ttl": 3600,
    "cache_size": 512
  },
  "network": {
    "tcp_timeout": 5,
    "tcp_keepalive": 15,
    "tcp_keepalive_probe": 3
  },
  "endpoints": []
}
REALM_INIT_EOF
        chown "${REALM_USER}:${REALM_USER}" "$REALM_CONFIG_FILE"
        chmod 600 "$REALM_CONFIG_FILE"
    fi

    # 初始化元数据文件
    if [[ ! -f "$REALM_META_FILE" ]]; then
        echo '{}' > "$REALM_META_FILE"
        chown "${REALM_USER}:${REALM_USER}" "$REALM_META_FILE"
        chmod 600 "$REALM_META_FILE"
    fi

    create_realm_service_file
    
    systemctl daemon-reload
    manage_services "enable" "realm"
    manage_services "start" "realm"
    msg_success "Realm 安装完成。"

    # 安装后引导
    printf "\n${C_CYAN}是否立即添加转发规则?${C_RESET}\n"
    printf "   1) 智能粘贴 Snell 配置 (默认)\n"
    printf "   2) 手动输入 IP:Port\n"
    printf "   0) 暂不添加\n"
    printf "${C_PURPLE}请选择 [1]: ${C_RESET}"
    read -r guide_choice
    guide_choice=${guide_choice:-1}
    
    case $guide_choice in
        1) add_realm_forward_advanced "auto" ;;
        2) add_realm_forward "auto" ;;
        *) msg_info "已跳过配置，后续可在主菜单中管理。" ;;
    esac
}

uninstall_service() {
    local service_name=$1
    local user=$2
    local bin_path=$3
    local config_dir=$4
    local service_file_path=$5
    local config_file=$6

    printf "${C_RED}确认彻底卸载 %s 吗? [y/N]: ${C_RESET}" "$service_name"
    read -r answer
    if [[ "${answer,,}" != "y" ]]; then return; fi

    _state_locked _uninstall_service_locked "$@"
}

_uninstall_service_locked() {
    local service_name=$1 user=$2 bin_path=$3 config_dir=$4 service_file_path=$5 config_file=$6

    msg_step "正在卸载 ${service_name}..."
    if [[ "$service_name" == "snell" ]]; then
        # 停止并关闭所有 snell@ 实例
        local _sf _sp
        while IFS= read -r _sf; do
            _sp=$(grep -oP 'listen\s*=\s*[^:]+:\K\d+' "$_sf" 2>/dev/null | head -1 || true)
            if [[ -n "$_sp" ]]; then
                _snell_remove_port "$_sp" || return 1
            fi
        done < <(find "$SNELL_CONFIG_DIR" -name "snell-[0-9]*.conf" -type f 2>/dev/null)
    else
        systemctl disable --now "${service_name}.service" || return 1
    fi

    if [[ "$service_name" != "snell" ]] && [[ -f "$config_file" ]]; then
        if [[ "$service_name" == "realm" ]]; then
            local ports
            ports=$(jq -r '.endpoints[]?.listen | split(":")[-1]' "$config_file") || return 1
            for p in $ports; do close_firewall_port "$p" && _quota_forget "$p" || return 1; done
        fi
    fi

    rm -f "$bin_path" "$service_file_path" && rm -rf "$config_dir" || return 1
    if id "$user" &>/dev/null; then userdel "$user" &>/dev/null || true; fi
    systemctl daemon-reload
    msg_success "${service_name} 已成功卸载。"
}


# ------------------------------------------------------------------------------
# 防火墙管理
# ------------------------------------------------------------------------------


_snell_policy_valid() {
    case "$1:$2" in
        [1-6]:default|6:unshaped|6:unsafe-raw) return 0 ;;
        *) return 1 ;;
    esac
}

_snell_surge_line() {
    local name=$1 host=$2 port=$3 psk=$4 version=$5 mode=$6 options=""
    _snell_policy_valid "$version" "$mode" || { msg_warn "Snell 版本或模式无效，已跳过节点导出"; return 1; }
    [[ $mode == default ]] || options+=", mode=$mode"
    if (( version >= 4 )); then options+=", reuse=true"; fi
    printf '%b%s = snell, %s, %s, psk="%s", version=%s%s, tfo=true%b\n' \
        "$C_GREEN" "$name" "$host" "$port" "$psk" "$version" "$options" "$C_RESET"
}

parse_snell_nodes() {
    local f
    for f in "$SNELL_CONFIG_DIR"/snell-[0-9]*.conf; do
        [[ -f $f ]] || continue
        awk '
            function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
            /^[[:space:]]*\[/ { section = (trim($0) == "[snell-server]"); next }
            section && /=/ {
                sep = index($0, "="); key = trim(substr($0, 1, sep - 1)); val = trim(substr($0, sep + 1))
                if (key == "listen") listen = val
                else if (key == "psk") psk = val
                else if (key == "mode") mode = val
            }
            END {
                if (psk == "") exit
                n = split(listen, addrs, ",")
                for (i = 1; i <= n; i++) {
                    addr = trim(addrs[i]); if (addr !~ /:[0-9]+$/) continue
                    sub(/^.*:/, "", addr)
                    if (addr + 0 > 0 && addr + 0 <= 65535 && !seen[addr]++)
                        printf "%s\037%s\037%s\n", addr, psk, (mode == "" ? "default" : mode)
                }
            }' "$f"
    done
}

get_connection_stats() {
    local snapshot f port label count total=0
    local -a details=()
    local -A labels=() counts=()
    snapshot=$(ss -H -tn state established 2>/dev/null) || { echo '0:'; return; }
    while read -r port count; do
        [[ $port =~ ^[0-9]+$ ]] && counts[$port]=$count
    done < <(awk '{n=split($3,a,":"); counts[a[n]]++} END {for (p in counts) print p,counts[p]}' <<< "$snapshot")
    for f in "$SNELL_CONFIG_DIR"/snell-*.conf; do
        [[ -f $f ]] || continue
        port=${f##*/snell-}; port=${port%.conf}; labels[$port]=Snell
    done
    for f in "$SBX_ST"/ss-*.env "$SBX_ST"/socks-*.env; do
        [[ -f $f ]] || continue
        port=${f##*/}; label=${port%%-*}; port=${port#*-}; port=${port%.env}
        labels[$port]=$label
    done
    if [[ -f $REALM_CONFIG_FILE ]]; then
        while read -r port; do [[ $port =~ ^[0-9]+$ ]] && labels[$port]=Realm; done \
            < <(jq -r '.endpoints[]?.listen | split(":")[-1]' "$REALM_CONFIG_FILE")
    fi
    for port in "${!labels[@]}"; do
        count=${counts[$port]:-0}
        (( count > 0 )) || continue
        details+=("${labels[$port]}($port): $count"); total=$((total + count))
    done
    printf '%s:%s\n' "$total" "${details[*]}"
}

show_detailed_connections() {
    clear
    printf "${C_CYAN}=== 用户连接详情 (实时) ===${C_RESET}\n\n"
    
    if ! command -v ss &>/dev/null; then
        msg_error "系统中未找到 'ss' 命令，无法查看。"
    else
        echo "正在获取连接信息..."
        echo "------------------------------------------------------------------"
        # 直接输出所有 established 连接（ss 本身会带表头一行）
        ss -tn state established
        echo "------------------------------------------------------------------"
        printf "${C_GREEN}提示: 上方显示的是当前所有已建立的 TCP 连接。${C_RESET}\n"
    fi

    printf "\n${C_CYAN}按任意键返回主菜单...${C_RESET}"
    read -rsn1
}


# ------------------------------------------------------------------------------
# ACL 管理功能 (核心新增)
# ------------------------------------------------------------------------------

# ------------------------------------------------------------------------------
# CN IP 封禁功能 (SS 专用)
# ------------------------------------------------------------------------------


_snell_reinstall() {
    local version url
    version=$(get_installed_version snell "$SNELL_BIN")
    _snell_version_valid "$version" || {
        msg_error "已装 Snell 版本未知，未改动；请从菜单 16 → 1 明确选择版本"; return 1;
    }
    _snell_arch_supported "$version" || return 1
    url="https://dl.nssurge.com/snell/snell-server-${version}-linux-${SNELL_ARCH}.zip"
    install_service "snell" "$SNELL_USER" "$SNELL_BIN" "$SNELL_CONFIG_DIR" "$url" zip || return 1
    create_snell_template_service && systemctl daemon-reload && manage_services start snell || return 1
    rm -f "$UPDATE_CHECK_CACHE"
    msg_success "Snell $version 重新安装完成，已保留配置并重启节点"
}

_snell_manage_menu() {
    while true; do
        clear
        printf "${C_CYAN}=== Snell 节点管理 ===${C_RESET}\n\n"
        printf " ${C_GREEN}1.${C_RESET} 添加 Snell 节点\n"
        printf " ${C_GREEN}2.${C_RESET} 删除 Snell 节点\n"
        printf " ${C_GREEN}3.${C_RESET} 编辑配置文件\n"
        printf " ${C_GREEN}4.${C_RESET} 查看连接详情\n"
        printf " ${C_GREEN}5.${C_RESET} 重新安装 (保留配置)\n"
        printf " ${C_GREEN}0.${C_RESET} 返回主菜单\n\n"
        printf "${C_PURPLE}请选择: ${C_RESET}"
        read -r sub
        case "$sub" in
            1) add_snell_node            || true ;;
            2) delete_snell_node         || true ;;
            3) edit_config               || true ;;
            4) show_detailed_connections || true ;;
            5) _snell_reinstall || true ;;
            0) return ;;
            *) msg_warn "无效选项" ;;
        esac
        printf "\n${C_GREEN}按任意键继续...${C_RESET}"; read -rsn1
    done
}

manage_realm_menu() {
    if [[ ! -f "$REALM_CONFIG_FILE" ]]; then msg_error "Realm 未安装或配置文件缺失。"; return; fi
    
    while true; do
        clear
        printf "${C_CYAN}=== Realm 端口转发管理 ===${C_RESET}\n\n"
        printf "${C_BLUE}当前规则列表:${C_RESET}\n"
        if jq -e '.endpoints | length > 0' "$REALM_CONFIG_FILE" >/dev/null; then
            jq -r '.endpoints[] | "  [本地端口: \(.listen | split(":")[-1])] -> [远程: \(.remote)]"' "$REALM_CONFIG_FILE"
        else
            printf "  (暂无转发规则)\n"
        fi
        
        printf "\n"
        printf "   1) 智能粘贴 Snell 配置 (自动解析添加)\n"
        printf "   2) 手动添加转发规则 (IP:Port)\n"
        printf "   3) 删除转发规则\n"
        printf "   4) 编辑配置文件 (Snell/SS/Realm)\n"
        printf "   5) 查看连接详情 (实时)\n"
        printf "   6) 重新安装 (保留配置)\n"
        printf "   0) 返回主菜单\n\n"
        printf "${C_CYAN}请选择: ${C_RESET}"
        read -r choice

        case $choice in
            1) add_realm_forward_advanced ;;
            2) add_realm_forward ;;
            3) delete_realm_forward ;;
            4) edit_config ;;
            5) show_detailed_connections ;;
            6) install_realm || true ;;
            0) return ;;
            *) msg_warn "无效选项" ;;
        esac
    done
}

# 检测失效的 Realm 转发规则并批量删除
check_realm_dead_forwards() {
    local _dead_strict_was_on=false
    [[ $- == *e* ]] && _dead_strict_was_on=true
    set +e
    set +o pipefail
    # shellcheck disable=SC2064
    trap '{ [[ $_dead_strict_was_on == true ]] && set -eo pipefail; }; trap - RETURN' RETURN

    clear
    printf "${C_CYAN}=== 检测失效的 Realm 转发规则 ===${C_RESET}\n"
    printf "${C_YELLOW}将对每条转发规则的远端目标进行 TCP 连通性检测（连探 3 次全失败才判失效，抗瞬时抖动）。${C_RESET}\n\n"

    local total
    total=$(jq '.endpoints | length' "$REALM_CONFIG_FILE" 2>/dev/null || echo 0)
    if [[ $total -eq 0 ]]; then
        msg_info "暂无转发规则。"
        printf "\n${C_CYAN}按任意键返回...${C_RESET}"; read -rsn1
        return
    fi

    # 开始检测
    local dead_ports=()     # 按稳定端口删除，避免探测期间定时任务改变数组索引
    local dead_info=()      # 失效的显示信息
    local i=0

    while IFS= read -r line; do
        local listen remote
        listen=$(echo "$line" | jq -r '.listen')
        remote=$(echo "$line" | jq -r '.remote')
        local l_port r_host r_port alias
        l_port=$(echo "$listen" | cut -d: -f2)
        r_host=$(echo "$remote" | cut -d: -f1)
        r_port=$(echo "$remote" | cut -d: -f2)
        alias=""
        [[ -f "$REALM_META_FILE" ]] && alias=$(jq -r --arg p "$l_port" '.[$p].alias // empty' "$REALM_META_FILE" 2>/dev/null || true)
        [[ -z "$alias" ]] && alias="${l_port} → ${r_host}:${r_port}"

        printf "  [%2d/%2d] 检测: %-30s -> %s:%s " "$((i+1))" "$total" "$alias" "$r_host" "$r_port"

        # TCP 连接测试：nc 优先，socat 兜底。
        # 连续探测 3 次(失败间隔 1s)，任一成功即判可达 —— 避免链路瞬时抖动把好落地误判为"失效"。
        local reachable=false _try
        for _try in 1 2 3; do
            if command -v nc &>/dev/null; then
                nc -z -w 4 "$r_host" "$r_port" 2>/dev/null && { reachable=true; break; }
            else
                socat /dev/null "TCP4:${r_host}:${r_port},connect-timeout=4" 2>/dev/null && { reachable=true; break; }
            fi
            [[ $_try -lt 3 ]] && sleep 1
        done

        if $reachable; then
            printf "${C_GREEN}[正常]${C_RESET}\n"
        else
            printf "${C_RED}[失效]${C_RESET}\n"
            dead_ports+=("$l_port")
            dead_info+=("  本地:${l_port} -> 远端:${r_host}:${r_port}  (${alias})")
        fi

        ((i++)) || true
    done < <(jq -c '.endpoints[]' "$REALM_CONFIG_FILE" 2>/dev/null)

    printf "\n"

    if [[ ${#dead_ports[@]} -eq 0 ]]; then
        msg_success "所有转发规则连採正常，无需清理。"
        return
    fi

    # 展示失效列表让用户确认
    printf "${C_RED}以下 ${#dead_ports[@]} 条规则检测失效:${C_RESET}\n"
    for info in "${dead_info[@]}"; do
        printf "${C_RED}%s${C_RESET}\n" "$info"
    done

    printf "\n${C_YELLOW}确认删除以上 ${#dead_ports[@]} 条失效规则？ [y/N]: ${C_RESET}"
    read -r confirm
    if [[ "${confirm,,}" != "y" ]]; then
        msg_info "已取消，未做任何修改。"
        return
    fi

    _state_locked _realm_remove_ports "${dead_ports[@]}" || { msg_error "规则清理未完成，请检查后重试"; return 1; }
    msg_success "已删除 ${#dead_ports[@]} 条失效规则。"
    _realm_restart_hint

}

# 改完规则后的提示。走 msg + log_message 而非 msg_warn：要红字醒目，但日志里不能混进
# 颜色转义码（log_message 原样落盘）。
_realm_restart_hint() {
    local _m="配置已更新，需重启 Realm 才生效 —— 主菜单 [11] 重启 Realm（会断开现有连接，可挑时机）"
    msg "${C_RED}[警告] ${_m}${C_RESET}"
    log_message "WARN" "$_m"
}

# 配置文件是否比 realm 进程更新 —— 即改了规则却还没重启，转发仍按旧配置跑。
# 比对 mtime 与服务启动时间，不落状态文件：重启后自动不再成立，无残留可言。
# realm 不支持热重载（2.9.4 无 reload，上游亦无此机制），只能靠提醒兜住"改完忘重启"。
_realm_config_stale() {
    [[ -f "$REALM_CONFIG_FILE" ]] || return 1
    systemctl is-active --quiet realm 2>/dev/null || return 1
    local _cfg _svc _ts
    _cfg=$(stat -c %Y "$REALM_CONFIG_FILE" 2>/dev/null) || return 1
    _ts=$(systemctl show realm -p ActiveEnterTimestamp --value 2>/dev/null)
    [[ -n "$_ts" ]] || return 1
    _svc=$(date -d "$_ts" +%s 2>/dev/null) || return 1
    [[ -n "$_svc" && "$_cfg" -gt "$_svc" ]]
}

_realm_safe_restart() {
    validate_realm_config "$REALM_CONFIG_FILE" || { msg_error "Realm 配置校验失败"; return 1; }
    local good="$REALM_CONFIG_FILE.good"
    if manage_services restart realm; then
        cp -p "$REALM_CONFIG_FILE" "$good" || return 1
        return 0
    fi
    if [[ -f $good ]]; then
        cp -p "$good" "$REALM_CONFIG_FILE" && manage_services restart realm ||
            msg_error "Realm 恢复失败，请检查日志"
    fi
    msg_error "Realm 未能应用新配置"; return 1
}

_realm_add_endpoint() {
    local port=$1 remote=$2 psk=$3 alias=$4 cc=$5 tmp had_meta=0 had_tcp=0 had_udp=0
    local snell_version=${6:-5} snell_mode=${7:-default}
    if [[ -n $psk ]]; then
        _snell_policy_valid "$snell_version" "$snell_mode" || { msg_error "Snell 协议版本或模式无效，未添加"; return 1; }
    fi
    _check_port_available "$port" || { msg_error "端口已被监听或配置占用，未添加"; return 1; }
    if jq -e --arg r "$remote" 'any(.endpoints[]; .remote==$r)' "$REALM_CONFIG_FILE" >/dev/null; then
        msg_error "远端地址已存在"; return 1
    fi
    tmp=$(mktemp -d "$REALM_CONFIG_DIR/.change.XXXXXX") || return 1
    cp -p "$REALM_CONFIG_FILE" "$tmp/old_config" || { rm -rf "$tmp"; return 1; }
    if [[ -f $REALM_META_FILE ]]; then
        had_meta=1
        cp -p "$REALM_META_FILE" "$tmp/old_meta" || { rm -rf "$tmp"; return 1; }
    else printf '{}\n' > "$tmp/old_meta"; fi
    _fw_has_element tcp_ports "$port" && had_tcp=1
    _fw_has_element udp_ports "$port" && had_udp=1
    if jq --arg l "0.0.0.0:$port" --arg r "$remote" '.endpoints += [{listen:$l,remote:$r}]' \
        "$REALM_CONFIG_FILE" > "$tmp/config" && validate_realm_config "$tmp/config" &&
        jq --arg p "$port" --rawfile psk <(printf '%s' "$psk") --arg alias "$alias" --arg cc "$cc" \
        --arg version "$snell_version" --arg mode "$snell_mode" \
        '. + {($p): ({psk:$psk,alias:$alias,country_code:$cc} +
            (if $psk == "" then {} else {snell_version:($version|tonumber),snell_mode:$mode} end))}' "$tmp/old_meta" > "$tmp/meta" &&
        chown "$REALM_USER:$REALM_USER" "$tmp/config" "$tmp/meta" && chmod 600 "$tmp/config" "$tmp/meta" &&
        open_firewall_port "$port" && mv "$tmp/config" "$REALM_CONFIG_FILE" && mv "$tmp/meta" "$REALM_META_FILE"; then
        rm -rf "$tmp"; return 0
    fi
    cp -p "$tmp/old_config" "$REALM_CONFIG_FILE" || msg_error "Realm 配置恢复失败，备份在 $tmp"
    if (( had_meta )); then cp -p "$tmp/old_meta" "$REALM_META_FILE" || return 1
    else rm -f "$REALM_META_FILE"; fi
    (( had_tcp )) || _fw_element delete tcp_ports "$port" || true
    (( had_udp )) || _fw_element delete udp_ports "$port" || true
    msg_error "Realm 添加失败，已尝试恢复配置；检查日志后重试"
    # 失败备份留给管理员排查，不在恢复失败时删除唯一副本。
    msg_warn "原配置备份: $tmp"
    return 1
}

_realm_update_snell_policy() {
    local port=$1 remote=$2 psk=$3 version=$4 mode=$5 tmp
    if [[ -z $psk || ! -f $REALM_META_FILE ]] || ! _valid_port "$port" || ! _snell_policy_valid "$version" "$mode"; then
        msg_warn "已有 Snell 元数据或导出参数无效，未修改"; return 1
    fi
    jq -e --arg p "$port" --arg r "$remote" \
        'any(.endpoints[]; .remote == $r and (.listen | endswith(":"+$p)))' \
        "$REALM_CONFIG_FILE" >/dev/null || { msg_warn "原转发规则已变化，未修改 Snell 参数"; return 1; }
    if ! jq -e --arg p "$port" --rawfile psk <(printf '%s' "$psk") --argjson v "$version" --arg m "$mode" \
        '.[$p].psk == $psk and (((.[$p].snell_version // 5) != $v) or ((.[$p].snell_mode // "default") != $m))' \
        "$REALM_META_FILE" >/dev/null; then
        msg_warn "远端已存在，元数据无效、PSK 不匹配或导出参数未变化，未修改"; return 1
    fi
    tmp=$(mktemp "$REALM_CONFIG_DIR/.metadata.XXXXXX") || return 1
    if jq --arg p "$port" --argjson v "$version" --arg m "$mode" \
        '.[$p].snell_version = $v | .[$p].snell_mode = $m' "$REALM_META_FILE" > "$tmp" &&
        chown "$REALM_USER:$REALM_USER" "$tmp" && chmod 600 "$tmp" && mv -T "$tmp" "$REALM_META_FILE"; then
        return 0
    fi
    rm -f "$tmp"
    msg_error "Snell 导出参数保存失败，原元数据未替换"; return 1
}

_realm_remove_ports() {
    local port ports tmp restart=0
    [[ ${1:-} != --restart ]] || { restart=1; shift; }
    for port in "$@"; do _valid_port "$port" || return 1; done
    ports=$(jq -cn --args '$ARGS.positional' "$@") || return 1
    tmp=$(mktemp -d "$REALM_CONFIG_DIR/.delete.XXXXXX") || return 1
    if ! jq --argjson ports "$ports" '.endpoints |= map(select((.listen|split(":")[-1]) as $p | $ports|index($p)|not))' \
        "$REALM_CONFIG_FILE" > "$tmp/config" || ! validate_realm_config "$tmp/config"; then
        rm -rf "$tmp"; return 1
    fi
    if [[ -f $REALM_META_FILE ]]; then
        jq --argjson ports "$ports" 'delpaths($ports|map([.]))' "$REALM_META_FILE" > "$tmp/meta" || { rm -rf "$tmp"; return 1; }
    else printf '{}\n' > "$tmp/meta"; fi
    chown "$REALM_USER:$REALM_USER" "$tmp/config" "$tmp/meta" && chmod 600 "$tmp/config" "$tmp/meta" || { rm -rf "$tmp"; return 1; }
    # 自动到期删除须先确认运行配置生效，再撤掉配额暂停；重启失败仍保留原配额供重试。
    if (( restart )); then
        cp -p "$REALM_CONFIG_FILE" "$tmp/previous" && mv "$tmp/config" "$REALM_CONFIG_FILE" || { rm -rf "$tmp"; return 1; }
        if ! _realm_safe_restart; then
            cp -p "$tmp/previous" "$REALM_CONFIG_FILE" && manage_services restart realm ||
                msg_error "Realm 恢复失败，备份在 $tmp；配额暂停未清除"
            return 1
        fi
    fi
    for port in "$@"; do
        close_firewall_port "$port" && _quota_forget "$port" || { rm -rf "$tmp"; return 1; }
    done
    mv "$tmp/meta" "$REALM_META_FILE" && { (( restart )) || mv "$tmp/config" "$REALM_CONFIG_FILE"; } || {
        msg_error "Realm 文件提交失败，待提交文件保留在 $tmp"; return 1;
    }
    rm -rf "$tmp"
}

_process_realm_rule() {
    # 临时禁用严格模式，防止因解析错误导致脚本退出；RETURN 时自动恢复
    local _strict_was_on=false
    [[ $- == *e* ]] && _strict_was_on=true
    set +e
    set +o pipefail
    trap '{ [[ $_strict_was_on == true ]] && set -eo pipefail; }; trap - RETURN' RETURN

    local raw_config="$1"
    local silent_mode="${2:-false}" # true to suppress some success messages during batch

    # 提取信息：支持两类输入
    #   (A) 分享链接 URL(ss:// / hysteria2:// / hy2:// / vless:// / trojan:// / tuic://) → 取 @主机:端口(+#别名)
    #   (B) Surge Snell 配置行(name = snell, host, port, psk=..., listening=...)
    # Realm 只转发 TCP、协议对其透明，非 Snell 节点(SS/Hy2 等)只需拿到远端 host:port 即可。
    local remote_host="" remote_port="" psk="" manual_listening_port="" node_alias="" _escaped_host
    local snell_version=1 snell_mode=default _version_set=0
    if [[ "$raw_config" =~ ^(ss|ssr|vless|vmess|trojan|hysteria2|hy2|tuic)://[^[:space:]]*@ ]]; then
        # URL 分支：删 scheme → 删 userinfo(贪婪到最后一个@) → 截到 / ? # 之前 = 纯 host:port
        local _hostport
        _hostport=$(printf '%s' "$raw_config" | sed -E 's|^[A-Za-z0-9]+://||; s|^.*@||; s|[/?#].*$||')
        remote_host=$(printf '%s' "$_hostport" | sed -E 's|:[0-9]+$||; s|^\[||; s|\]$||')
        remote_port=$(printf '%s' "$_hostport" | grep -oE '[0-9]+$' || true)
        node_alias=$(printf '%s' "$raw_config" | grep -oP '#\K.+$' | head -1 || true)
        # 别名含 %XX 时做 URL 解码，保留 emoji/中文
        [[ "$node_alias" == *%* ]] && node_alias=$(printf '%b' "${node_alias//%/\\x}" 2>/dev/null || printf '%s' "$node_alias")
    else
        # Surge Snell 配置行分支
        remote_host=$(echo "$raw_config" | grep -oP 'snell,\s*\K\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}' | head -n 1 || true)
        if [[ -z "$remote_host" ]]; then
            remote_host=$(echo "$raw_config" | grep -oP 'snell,\s*\K[a-zA-Z0-9][-a-zA-Z0-9.]{0,253}' | head -n 1 || true)
        fi
        # 精准匹配 IP 之后紧跟的端口，避免误取 IP 第一段
        if [[ ! "$remote_host" =~ ^[0-9a-zA-Z._-]+$ ]]; then
            msg_warn "远端主机格式异常，跳过端口解析: $remote_host"
            return 1
        fi
        _escaped_host=$(echo "$remote_host" | sed 's/\./\\./g; s/\[/\\[/g; s/\]/\\]/g; s/+/\\+/g')
        remote_port=$(echo "$raw_config" | grep -oP "${_escaped_host},\s*\K\d+" | head -1 || true)
        local _option _key _value _mode_set=0 _psk_set=0 _listening_set=0
        local -a _snell_options=()
        IFS=, read -ra _snell_options <<< "$raw_config"
        for _option in "${_snell_options[@]:3}"; do
            if [[ $_option =~ ^[[:space:]]*(version|mode|psk|listening)[[:space:]]*=(.*)$ ]]; then
                _key=${BASH_REMATCH[1]}; _value=${BASH_REMATCH[2]}
                _value="${_value#"${_value%%[![:space:]]*}"}"
                _value="${_value%"${_value##*[![:space:]]}"}"
                case $_key in
                    version)
                        (( _version_set == 0 )) || { msg_error "Snell version 重复，未添加"; return 1; }
                        snell_version=$_value; _version_set=1 ;;
                    mode)
                        (( _mode_set == 0 )) || { msg_error "Snell mode 重复，未添加"; return 1; }
                        snell_mode=$_value; _mode_set=1 ;;
                    psk)
                        (( _psk_set == 0 )) || { msg_error "Snell psk 重复，未添加"; return 1; }
                        psk=$_value
                        if [[ $psk == \"*\" || $psk == \'*\' ]]; then psk=${psk:1:${#psk}-2}; fi
                        if [[ $psk == *,* || $psk == *\"* || $psk == *\'* || $psk == *\\* ]]; then
                            msg_error "Snell PSK 含无法安全导入的逗号、引号或反斜杠，未添加"; return 1
                        fi
                        _psk_set=1 ;;
                    listening)
                        (( _listening_set == 0 )) && _valid_port "$_value" || { msg_error "Snell listening 无效或重复，未添加"; return 1; }
                        manual_listening_port=$_value; _listening_set=1 ;;
                esac
            elif [[ $_option =~ ^[[:space:]]*(version|mode|psk|listening)([[:space:]]|$) ]]; then
                msg_error "Snell 节点参数格式无效，未添加"; return 1
            elif [[ $_option != *=* && $_option =~ [^[:space:]] ]]; then
                msg_error "Snell 节点包含不完整参数，未添加"; return 1
            fi
        done
        if (( _mode_set )) && [[ $snell_version != 6 ]]; then
            msg_error "Snell mode 仅支持 version=6，未添加"; return 1
        fi
        _snell_policy_valid "$snell_version" "$snell_mode" || { msg_error "Snell 协议版本或模式无效，未添加"; return 1; }
        node_alias=$(echo "$raw_config" | grep -oP '^[^=]+(?=\s*=)' | xargs || true)
    fi
    
    local remote_ip=""
    
    if [[ "$remote_host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        remote_ip="$remote_host"
    elif [[ -n "$remote_host" ]]; then
        remote_ip=$(getent hosts "$remote_host" 2>/dev/null | awk 'NR==1 {print $1}' || true)
        if [[ -z "$remote_ip" ]]; then
             remote_ip=$(dig +short "$remote_host" 2>/dev/null | grep -E '^[0-9]+\.' | head -1 || true)
        fi
        if [[ -z "$remote_ip" ]]; then
             remote_ip=$(nslookup "$remote_host" 2>/dev/null | awk '/^Address: / {print $2}' | head -1 || true)
        fi
        if [[ -z "$remote_ip" ]] || [[ "$remote_ip" == "0.0.0.0" ]]; then
            if [[ "$silent_mode" == "false" ]]; then msg_error "无法解析主机名 '$remote_host'，请检查 DNS 或输入 IP 地址"; fi
            return 1
        fi
    fi

    if [[ -z "$remote_ip" || -z "$remote_port" ]]; then
        if [[ "$silent_mode" == "false" ]]; then msg_error "无法解析节点的主机或端口"; fi
        return 1
    fi
    
    _valid_port "$remote_port" || { msg_error "远端端口无效"; return 1; }
    remote_port=$((10#$remote_port))
    local remote_addr="${remote_host}:${remote_port}"
    [[ $remote_host != *:* ]] || remote_addr="[${remote_host}]:${remote_port}"

    # Same-PSK Snell upgrades change client metadata only; forwarding remains untouched.
    local existing_port
    existing_port=$(jq -r --arg r "$remote_addr" '.endpoints[] | select(.remote == $r) | .listen | split(":")[-1]' "$REALM_CONFIG_FILE") || return 1
    if [[ -n $existing_port ]]; then
        if [[ -n $psk ]] && (( _version_set )) &&
            [[ -z $manual_listening_port || $((10#$manual_listening_port)) == "$existing_port" ]]; then
            _state_locked _realm_update_snell_policy "$existing_port" "$remote_addr" "$psk" "$snell_version" "$snell_mode" || return 1
            msg_success "端口 $existing_port 的 Snell 导出参数已更新（version=$snell_version，mode=$snell_mode）；沿用原转发规则"
            return 0
        fi
        if [[ "$silent_mode" == "false" ]]; then msg_warn "该远端地址已存在转发规则: ${remote_addr}，跳过。"; fi
        return 1
    fi

    local local_port

    if [[ -n "$manual_listening_port" ]]; then
        _valid_port "$manual_listening_port" && _check_port_available "$((10#$manual_listening_port))" || {
            msg_error "指定的监听端口无效或已占用，未改用随机端口"; return 1;
        }
        local_port=$((10#$manual_listening_port))
    else
        local_port=$(get_available_port) || return 1
    fi

    # Smart Naming Logic
    local new_name=""
    local remote_country_code="UN"
    local flag=""

    if [[ -n "$node_alias" && -n "$manual_listening_port" ]]; then
         # 恢复模式: 保持原名，仅查询国旗用于元数据
         new_name="$node_alias"
         remote_country_code=$(get_country_code_for_ip "$remote_ip" || echo "UN")
         flag=$(get_flag_emoji "$remote_country_code")
    else
        # 新增模式: 走完整的智能命名逻辑
        remote_country_code=$(get_country_code_for_ip "$remote_ip" || echo "UN")
        flag=$(get_flag_emoji "$remote_country_code")
        local clean_alias
        clean_alias=$(echo "$node_alias" | tr -d '"' | sed 's/->/ → /g' | sed -E 's/\[\.([0-9]+)\]/_\1/g' | sed -E 's/\[[0-9]+\.[0-9]+\.[0-9]+\.([0-9]+)\]/_\1/g')

        local local_d
        local_d=$(echo "$SERVER_IP" | cut -d. -f4)
        local local_c
        local_c=$(echo "$SERVER_IP" | cut -d. -f3)
        local local_suffix="_${local_d}"
        local remote_d
        remote_d=$(echo "$remote_ip" | cut -d. -f4)
        local remote_suffix="_${remote_d}"
        local local_iso="${SERVER_COUNTRY_CODE}"
        local current_tag="${local_iso}${local_suffix}"

        # 智能判重与命名生成
        if [[ "$clean_alias" == *"${current_tag}" ]]; then
             new_name="$clean_alias"
        elif [[ "$clean_alias" == *" → "* ]]; then
             if [[ "$clean_alias" == *"_${local_d}" ]]; then local_suffix="_${local_c}.${local_d}"; fi
             local current_tag_c="${local_iso}${local_suffix}"
             if [[ "$clean_alias" == *"${current_tag_c}" ]]; then
                 new_name="$clean_alias"
             else
                 new_name="${clean_alias} → ${current_tag_c}"
             fi
        else
             if [[ "$clean_alias" == *"_"* ]] && [[ "$clean_alias" != *" → "* ]]; then
                  if [[ "$clean_alias" == *"_${local_d}" ]]; then local_suffix="_${local_c}.${local_d}"; fi
                  new_name="${clean_alias} → ${local_iso}${local_suffix}"
             else
                  if [[ "$remote_d" == "$local_d" ]]; then local_suffix="_${local_c}.${local_d}"; fi
                  new_name="${flag}${remote_suffix} → ${local_iso}${local_suffix}"
             fi
        fi
    fi

    local safe_alias
    safe_alias=$(echo "$new_name" | tr -d '"\\')
    _state_locked _realm_add_endpoint "$local_port" "$remote_addr" "$psk" "$safe_alias" "$remote_country_code" "$snell_version" "$snell_mode" || return 1

    if [[ "$silent_mode" == "false" ]]; then
        local display_prefix="$flag"
        if [[ "$new_name" == *" → "* ]]; then display_prefix=""; fi
        msg_success "添加成功: ${new_name} (Port $local_port)"
        if [[ -n "$psk" ]]; then
             _snell_surge_line "$display_prefix$new_name" "$SERVER_IP" "$local_port" "$psk" "$snell_version" "$snell_mode" || return 1
        fi
    else
        echo "   [OK] $new_name (Port: $local_port)"
    fi
    return 0
}

add_realm_forward_advanced() {
    local _restart_mode=${1:-"ask"}  # auto=直接重启（首次安装）  ask=询问（后期添加）
    if [[ ! -f "$REALM_CONFIG_FILE" ]]; then
        msg_error "Realm 未安装，请先从主菜单安装 Realm 转发服务。"
        return
    fi
    msg_step "智能添加转发规则（支持多行批量粘贴）"
    printf "${C_YELLOW}请粘贴落地机节点，支持多行/多协议：Snell 配置行 或 ss:// / hysteria2:// 等分享链接，粘贴完成后回车空行确认:${C_RESET}\n"

    local lines=() raw_config config_before config_after
    config_before=$(sha256sum "$REALM_CONFIG_FILE") || return 1
    while IFS= read -r raw_config; do
        [[ -z "$raw_config" ]] && break
        lines+=("$raw_config")
    done

    if [[ ${#lines[@]} -eq 0 ]]; then msg_error "输入不能为空。"; return; fi

    local ok=0 fail=0
    local silent_mode="false"
    [[ ${#lines[@]} -gt 1 ]] && silent_mode="true"

    for raw_config in "${lines[@]}"; do
        if _process_realm_rule "$raw_config" "$silent_mode"; then
            (( ok++ )) || true
        else
            (( fail++ )) || true
        fi
    done

    [[ ${#lines[@]} -gt 1 ]] && printf "${C_CYAN}批量添加完成: ${C_GREEN}成功 %d${C_CYAN} / ${C_RED}失败 %d${C_RESET}\n" "$ok" "$fail"

    config_after=$(sha256sum "$REALM_CONFIG_FILE") || return 1
    if [[ $ok -gt 0 && $config_before != "$config_after" ]]; then
        if [[ "$_restart_mode" == "auto" ]]; then
            _realm_safe_restart
        else
            _realm_restart_hint
        fi
    elif [[ $ok -gt 0 ]]; then
        msg_info "仅更新 Snell 导出参数，无需重启 Realm"
    fi
}


add_realm_forward() {
    local _restart_mode=${1:-"ask"}  # auto=直接重启（首次安装）  ask=询问（后期添加）
    msg_step "添加 Realm 转发规则 (手动)"
    
    local local_port remote_addr
    local_port=$(get_port_interactive) || return 1
    
    printf "${C_CYAN}请输入目标地址 (格式 IP:Port, 例如 1.2.3.4:8080): ${C_RESET}"
    read -r remote_addr
    
    if [[ ! "$remote_addr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]] && [[ ! "$remote_addr" =~ ^\[.*\]:[0-9]+$ ]] && [[ ! "$remote_addr" =~ ^[a-zA-Z0-9.-]+:[0-9]+$ ]]; then
        msg_error "格式不正确，请确保为 IP:Port 格式。"
        return
    fi
    
    if jq -e --arg r "$remote_addr" '.endpoints[] | select(.remote == $r)' "$REALM_CONFIG_FILE" >/dev/null 2>&1; then
        msg_warn "该远端地址已存在转发规则: ${remote_addr}，跳过。"
        return
    fi

    _valid_port "${remote_addr##*:}" || { msg_error "远端端口无效"; return 1; }
    _state_locked _realm_add_endpoint "$local_port" "$remote_addr" "" "$remote_addr" UN || return 1
    msg_success "转发规则已添加: $local_port -> $remote_addr"
    if [[ "$_restart_mode" == "auto" ]]; then
        _realm_safe_restart
    else
        _realm_restart_hint
    fi
}

delete_realm_forward() {
    msg_step "删除 Realm 转发规则"

    local count
    count=$(jq '.endpoints | length' "$REALM_CONFIG_FILE")
    if [[ $count -eq 0 ]]; then msg_warn "没有规则可删除。"; return; fi

    echo "当前规则:"
    jq -r '.endpoints[] | "\(.listen | split(":")[1]) -> \(.remote)"' "$REALM_CONFIG_FILE" | cat -n

    printf "${C_CYAN}请输入要删除的本地端口号, 0 取消: ${C_RESET}"
    read -r deleted_port

    [[ "$deleted_port" == "0" ]] && return
    if [[ ! "$deleted_port" =~ ^[0-9]+$ ]]; then
        msg_error "无效端口号。"
        return
    fi

    # 按端口直接定位，避免序号与数组下标歧义
    if ! jq -e --arg p "$deleted_port" '.endpoints[] | select(.listen | endswith(":" + $p))' "$REALM_CONFIG_FILE" >/dev/null 2>&1; then
        msg_error "未找到本地端口 $deleted_port 的转发规则。"
        return
    fi

    _state_locked _realm_remove_ports "$deleted_port" || { msg_error "规则清理未完成，请检查后重试"; return 1; }
    
    msg_success "规则已删除。"
    _realm_restart_hint
}


# ------------------------------------------------------------------------------
# Snell/SS 具体实现
# ------------------------------------------------------------------------------

# 返回 0=可用, 1=已占用（含系统监听端口和所有配置文件中声明的端口）
_check_port_available() {
    local port=$1 listeners
    _valid_port "$port" || return 1
    listeners=$(ss -H -lntu "sport = :$port") || return 1
    [[ -z $listeners ]] || return 1
    [[ ! -e "$SNELL_CONFIG_DIR/snell-$port.conf" ]] || return 1
    [[ ! -e "$SBX_ST/ss-$port.env" && ! -e "$SBX_ST/socks-$port.env" && ! -e "$SBX_ST/hy2-$port.env" ]] || return 1
    if [[ -f "$REALM_CONFIG_FILE" ]]; then
        jq -e --arg p "$port" '[.endpoints[]? | select(.listen | endswith(":"+$p))] | length == 0' "$REALM_CONFIG_FILE" >/dev/null || return 1
    fi
}

get_available_port() {
    local port
    local attempts=0
    while [[ $attempts -lt 100 ]]; do
        if command -v shuf >/dev/null 2>&1; then
            port=$(shuf -i "${RAND_PORT_MIN}-${RAND_PORT_MAX}" -n 1)
        else
            # RANDOM 范围是 0-32767，两次组合扩展到 0-1073741823 再取模覆盖完整端口段
            port=$(( (RANDOM * 32768 + RANDOM) % (RAND_PORT_MAX - RAND_PORT_MIN + 1) + RAND_PORT_MIN ))
        fi
        if _check_port_available "$port"; then
            echo "$port"
            return 0
        fi
        attempts=$(( attempts + 1 ))
    done
    die "无法找到可用端口。"
}

get_port_interactive() {
    local input
    while true; do
        read -rp '本机监听端口（NAT 请填已映射端口；回车随机分配）: ' input || return 1
        if [[ -z $input ]]; then get_available_port; return; fi
        if _valid_port "$input" && _check_port_available "$((10#$input))"; then
            printf '%s\n' "$((10#$input))"; return
        fi
        msg_warn "端口无效或已占用，请重填；不会擅自改用其他端口" >&2
    done
}

create_realm_service_file() {
    cat > "$REALM_SERVICE_FILE" <<EOF
[Unit]
Description=Realm Forwarding Service
After=network-online.target $FW_SERVICE.service
Requires=$FW_SERVICE.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${REALM_USER}
Group=${REALM_USER}
AmbientCapabilities=CAP_NET_BIND_SERVICE
ExecStart="${REALM_BIN}" -c "${REALM_CONFIG_FILE}"
Restart=always
RestartSec=3
TimeoutStopSec=15
LimitNOFILE=262144
LimitNPROC=262144
OOMScoreAdjust=-200
NoNewPrivileges=yes
ProtectSystem=strict
PrivateTmp=true
PrivateDevices=true
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF
}


install_snell() {
    _fw_ensure || return 1
    local choice snell_version
    printf '\n  1. Snell %s（官方 beta，默认；客户端须支持 V6）\n' "$SNELL_BETA_VERSION"
    printf '  2. Snell %s（稳定版）\n' "$SNELL_VERSION_OVERRIDE"
    printf '  V6 beta 期间请保持客户端与服务端版本兼容；q 返回\n'
    while :; do
        read -rp '  请选择 [1/2，回车默认 1]: ' choice || return 1
        case "$choice" in
            ''|1) snell_version=$SNELL_BETA_VERSION; break ;;
            2) snell_version=$SNELL_VERSION_OVERRIDE; break ;;
            q|Q) return 0 ;;
            *) msg_warn "请输入 1、2 或 q" ;;
        esac
    done
    _snell_arch_supported "$snell_version" || return 1
    local snell_download_url="https://dl.nssurge.com/snell/snell-server-${snell_version}-linux-${SNELL_ARCH}.zip"

    install_service "snell" "$SNELL_USER" "$SNELL_BIN" "$SNELL_CONFIG_DIR" "$snell_download_url" "zip" || return 1

    # 创建/更新模板服务文件
    create_snell_template_service && systemctl daemon-reload || return 1

    msg_step "生成首个 Snell 节点配置..."
    local port
    port=$(get_port_interactive) || return 1
    _state_locked _snell_add_node "$port" || return 1
    msg_success "Snell 安装完成，端口: ${port}"
}

add_snell_node() {
    _fw_ensure || return 1
    if [[ ! -f "$SNELL_BIN" ]]; then msg_error "Snell 未安装，请先安装。"; return; fi
    msg_step "添加新 Snell 节点..."
    local port
    port=$(get_port_interactive) || return 1
    _state_locked _snell_add_node "$port" || return 1
    msg_success "Snell 节点已添加，端口: ${port}"
}

_snell_add_node() {
    local port=$1 psk version network_config had_tcp=0 had_udp=0
    local -a open_port=(open_firewall_port "$port")
    _check_port_available "$port" || { msg_error "端口已占用，未创建节点"; return 1; }
    version=$(get_installed_version snell "$SNELL_BIN")
    [[ $version =~ ^v[1-6]\. ]] || { msg_error "无法确定 Snell 协议版本，请先用菜单 16 → 1 核对服务端版本"; return 1; }
    if [[ $version == v6.* ]]; then
        network_config=$'mode = default\ndns-ip-preference = ipv4-only\n# vps-mgr: firewall=tcp'
        open_port=(_firewall_open_port tcp "$port")
    else
        network_config='ipv6 = false'
        _fw_has_element udp_ports "$port" && had_udp=1
    fi
    psk=$(openssl rand -base64 32) || return 1
    local node_conf="${SNELL_CONFIG_DIR}/snell-${port}.conf"
    _fw_has_element tcp_ports "$port" && had_tcp=1
    (umask 077
     printf '[snell-server]\nlisten = 0.0.0.0:%s\npsk = %s\n%s\n' "$port" "$psk" "$network_config" > "$node_conf"
    ) || { rm -f "$node_conf"; return 1; }
    if chown "${SNELL_USER}:${SNELL_USER}" "$node_conf" && chmod 600 "$node_conf" &&
        systemctl enable --now "snell@${port}.service" && sleep 1 &&
        systemctl is-active --quiet "snell@${port}.service" && "${open_port[@]}"; then
        return 0
    fi
    msg_error "Snell 启动或防火墙配置失败，未完成安装；请检查 journalctl -u snell@${port}"
    (( had_tcp )) || _fw_element delete tcp_ports "$port" || true
    [[ $version == v6.* ]] || (( had_udp )) || _fw_element delete udp_ports "$port" || true
    if systemctl disable --now "snell@${port}.service"; then rm -f "$node_conf"
    else msg_warn "服务停止失败，保留配置 $node_conf 供排查"; fi
    return 1
}

_snell_remove_port() {
    local port=$1 conf="$SNELL_CONFIG_DIR/snell-$1.conf"
    _valid_port "$port" || return 1
    systemctl disable --now "snell@${port}.service" || return 1
    # 删除时按建节点时放行的协议处理，升级程序不会改变防火墙规则的归属。
    if grep -qxF '# vps-mgr: firewall=tcp' "$conf" 2>/dev/null; then
        _fw_element delete tcp_ports "$port" || return 1
    else
        close_firewall_port "$port" || return 1
    fi
    _quota_forget "$port" && rm -f "$conf"
}

delete_snell_node() {
    local configs=()
    mapfile -t configs < <(find "$SNELL_CONFIG_DIR" -name "snell-[0-9]*.conf" -type f 2>/dev/null | sort)
    local count=${#configs[@]}

    if [[ $count -eq 0 ]]; then
        msg_error "没有找到 Snell 节点配置。"
        return
    fi
    if [[ $count -eq 1 ]]; then
        msg_warn "当前只有一个节点，如需移除请卸载 Snell 服务（选项 17）。"
        return
    fi

    printf "${C_CYAN}当前 Snell 节点:${C_RESET}\n"
    local ports=()
    local i=1
    for f in "${configs[@]}"; do
        local p
        p=$(grep -oP 'listen\s*=\s*[^:]+:\K\d+' "$f" 2>/dev/null | head -1 || true)
        ports+=("$p")
        printf "  ${C_GREEN}%d.${C_RESET} 端口 %s\n" "$i" "$p"
        i=$((i + 1))
    done

    printf "\n${C_YELLOW}请输入要删除的节点编号 (0=取消): ${C_RESET}"
    read -r choice

    [[ "$choice" == "0" || -z "$choice" ]] && return
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [[ "$choice" -lt 1 || "$choice" -gt $count ]]; then
        msg_error "无效选项。"
        return
    fi

    local target_port="${ports[$((choice - 1))]}"
    _state_locked _snell_remove_port "$target_port" || { msg_error "删除未完成，已保留配置供重试"; return 1; }
    msg_success "Snell 节点已删除，端口: ${target_port}"
}

# ------------------------------------------------------------------------------
# 主菜单与交互
# ------------------------------------------------------------------------------

manage_services() {
    local action=$1
    local service_param=$2
    case "${action}" in
        start|stop|restart|reload|enable|disable|status) ;;
        *) msg_warn "无效的操作: ${action}"; return 1 ;;
    esac
    case "${service_param}" in
        all|snell|sing-box|realm) ;;
        *) msg_warn "无效的服务名: ${service_param}"; return 1 ;;
    esac
    local services_to_manage=()
    if [[ "$service_param" == "all" || "$service_param" == "snell" ]]; then services_to_manage+=("snell"); fi
    if [[ "$service_param" == "all" || "$service_param" == "sing-box" ]]; then services_to_manage+=("sing-box"); fi
    if [[ "$service_param" == "all" || "$service_param" == "realm" ]]; then services_to_manage+=("realm"); fi

    local failed=0 service
    for service in "${services_to_manage[@]}"; do
        # Snell 使用模板服务，对所有节点实例逐一操作
        if [[ "$service" == "snell" ]]; then
            local _snell_insts=()
            local _sf _sp
            while IFS= read -r _sf; do
                _sp=$(grep -oP 'listen\s*=\s*[^:]+:\K\d+' "$_sf" 2>/dev/null | head -1 || true)
                [[ -n "$_sp" ]] && _snell_insts+=("snell@${_sp}.service")
            done < <(find "$SNELL_CONFIG_DIR" -name "snell-[0-9]*.conf" -type f 2>/dev/null | sort)

            if [[ ${#_snell_insts[@]} -eq 0 ]]; then
                msg_warn "未找到 Snell 节点配置，跳过。"
                continue
            fi
            for _inst in "${_snell_insts[@]}"; do
                if [[ "$action" == "enable" ]]; then
                    if systemctl enable "$_inst" &>/dev/null; then
                        msg_info "已启用 ${_inst}。"
                    else
                        msg_warn "启用 ${_inst} 失败。"
                        failed=1
                    fi
                else
                    msg_info "正在 ${action} ${_inst}..."
                    if ! systemctl "$action" "$_inst"; then
                        msg_warn "${action} ${_inst} 失败。"
                        failed=1
                    else
                        msg_success "${_inst} 已成功 ${action}。"
                    fi
                fi
            done
            continue
        fi

        if [[ "$action" == "enable" ]]; then
            if systemctl enable "${service}.service" &>/dev/null; then
                msg_info "已启用 ${service} 服务。"
            else
                msg_warn "启用 ${service} 服务失败。"
                        failed=1
            fi
            continue
        fi
        msg_info "正在 ${action} ${service} 服务..."
        if ! systemctl "$action" "${service}.service"; then
            msg_warn "${action} ${service} 服务失败。"
                        failed=1
        else
            if [[ $action == start || $action == restart ]]; then
                sleep 1
                systemctl is-active --quiet "${service}.service" || { failed=1; continue; }
                [[ $service != realm ]] || cp -p "$REALM_CONFIG_FILE" "$REALM_CONFIG_FILE.good" || failed=1
            fi
            msg_success "${service} 服务已成功 ${action}。"
        fi
    done
    return "$failed"
}

edit_config() {
    clear
    printf "${C_CYAN}=== 编辑配置文件 ===${C_RESET}\n"
    printf " ${C_GREEN}1.${C_RESET} 编辑 Snell 配置\n"
    printf " ${C_GREEN}2.${C_RESET} 编辑 sing-box 配置 (config.json，增删节点会重建)\n"
    printf " ${C_GREEN}3.${C_RESET} 编辑 Realm 转发配置\n"
    printf " ${C_GREEN}0.${C_RESET} 取消\n"
    printf "\n${C_PURPLE}请选择 [0-3]: ${C_RESET}"
    read -r edit_choice
    
    local target_file=""
    local service_name=""
    
    case $edit_choice in
        1)
            # 多实例：列出所有节点配置，让用户选择
            local _snell_confs=()
            mapfile -t _snell_confs < <(find "$SNELL_CONFIG_DIR" -name "snell-[0-9]*.conf" -type f 2>/dev/null | sort)
            if [[ ${#_snell_confs[@]} -eq 0 ]]; then
                msg_error "未找到 Snell 节点配置文件。"; return
            elif [[ ${#_snell_confs[@]} -eq 1 ]]; then
                target_file="${_snell_confs[0]}"
            else
                printf "${C_CYAN}请选择要编辑的节点:${C_RESET}\n"
                local _i=1
                for _cf in "${_snell_confs[@]}"; do
                    printf "  ${C_GREEN}%d.${C_RESET} %s\n" "$_i" "$(basename "$_cf")"
                    _i=$((_i+1))
                done
                printf "${C_PURPLE}>>> ${C_RESET}"
                read -r _sel
                if [[ "$_sel" =~ ^[0-9]+$ ]] && (( _sel >= 1 && _sel <= ${#_snell_confs[@]} )); then
                    target_file="${_snell_confs[$((_sel-1))]}"
                else
                    msg_error "无效选择"; return
                fi
            fi
            service_name="snell"
            ;;
        2)
            target_file="$SBX_CONF"
            service_name="sing-box"
            ;;
        3)
            target_file="$REALM_CONFIG_FILE"
            service_name="realm"
            ;;
        0) return ;;
        *) msg_error "无效选项"; return ;;
    esac
    
    if [[ ! -f "$target_file" ]]; then
        msg_error "配置文件不存在: $target_file"
        return
    fi
    
    # Use nano or vim
    local editor
    if   command -v nano &>/dev/null; then editor="nano"
    elif command -v vim  &>/dev/null; then editor="vim"
    else editor="${VISUAL:-${EDITOR:-vi}}"
    fi
    
    "$editor" "$target_file"

    printf "${C_YELLOW}是否重启 %s 服务以应用修改? [Y/n]: ${C_RESET}" "$service_name"
    read -r restart_conf
    if [[ "${restart_conf,,}" != "n" ]]; then
        if [[ "$service_name" == "snell" ]]; then
            # 只重启修改的那个实例
            local _edit_port
            _edit_port=$(grep -oP 'listen\s*=\s*[^:]+:\K\d+' "$target_file" 2>/dev/null | head -1 || true)
            [[ -n "$_edit_port" ]] && systemctl restart "snell@${_edit_port}.service" || manage_services "restart" "snell"
        else
            manage_services "restart" "$service_name"
        fi
    fi

}

# $1=auto 时为非交互模式（systemd 定时器调用）：不提问、不 exec、日志走 stdout(journal)。
# 只跟随 /releases/latest 正式版；自动仅同大版本，手动跨大版本需二次确认。
self_update() {
    local _mode="${1:-}" latest tmp_file self_path downloaded_version
    if [[ $_mode == auto && ! -f $SELF_AUTOUPDATE_FLAG ]]; then
        echo "[auto-update] 脚本自动更新已关闭（菜单 16 → 7 可手动开启）"
        return 0
    fi
    self_path=$(realpath "${BASH_SOURCE[0]}")

    [[ "$_mode" == auto ]] || msg_step "检查脚本更新..."
    latest=$(get_latest_github_release "$SELF_REPO") || return 1
    latest="${latest#v}"
    # Debian version ordering: beta < matching stable; never downgrade to v1.
    if dpkg --compare-versions "${latest/-/'~'}" lt "${SCRIPT_VERSION/-/'~'}"; then
        msg_info "远端版本低于当前版本，跳过降级"; return 0
    fi
    if [[ $_mode == auto && ${latest%%.*} != "${SCRIPT_VERSION%%.*}" ]]; then
        msg_warn "已阻止跨大版本升级：v${SCRIPT_VERSION} → v${latest}；请先阅读发布说明，确认支持原地升级后从菜单 16 → 5 手动操作"
        return 0
    fi

    if [[ "$latest" == "$SCRIPT_VERSION" ]]; then
        [[ "$_mode" == auto ]] && echo "[auto-update] 已是最新 v${SCRIPT_VERSION}" \
                               || msg_success "已是最新版本 v${SCRIPT_VERSION}"
        return 0
    fi

    if [[ "$_mode" == auto ]]; then
        echo "[auto-update] 发现新版本 v${SCRIPT_VERSION} → v${latest}，开始更新"
    else
        printf "${C_YELLOW}发现新版本: v%s → v%s${C_RESET}\n" "$SCRIPT_VERSION" "$latest"
        local _yn
        if [[ ${latest%%.*} != "${SCRIPT_VERSION%%.*}" ]]; then
            msg_warn "跨大版本可能不兼容现有防火墙、代理或服务；本更新器仅替换脚本，不负责迁移配置。"
            msg_warn "请先备份配置并确认目标版本支持原地升级；若不支持，请取消并按发布说明迁移。"
            printf '发布说明：https://github.com/%s/releases/tag/v%s\n' "$SELF_REPO" "$latest"
            printf "${C_PURPLE}已了解风险并确认继续跨大版本更新？[y/N]: ${C_RESET}"
            read -r _yn || return 0
            [[ $_yn =~ ^[Yy]$ ]] || { msg_info "已取消跨大版本更新"; return 0; }
            printf "${C_PURPLE}二次确认：请输入完整目标版本 v%s（其他输入取消）: ${C_RESET}" "$latest"
            read -r _yn || return 0
            [[ $_yn == "v${latest}" ]] || { msg_info "确认版本不匹配，已取消跨大版本更新"; return 0; }
        else
            printf "${C_PURPLE}是否更新? [Y/n]: ${C_RESET}"
            read -r _yn || return 0
            [[ "${_yn:-Y}" =~ ^[Nn]$ ]] && return 0
        fi
    fi

    # 与脚本同目录建临时文件，确保后续 mv 是同文件系统内的原子替换
    tmp_file=$(mktemp "${self_path}.XXXXXX") || { msg_error "无法创建临时文件"; return 1; }
    trap "rm -f '$tmp_file'" RETURN

    if ! curl -fsSL --max-time 60 \
        "https://raw.githubusercontent.com/${SELF_REPO}/v${latest}/vps-mgr.sh" -o "$tmp_file"; then
        [[ "$_mode" == auto ]] && echo "[auto-update] 下载失败" >&2 || msg_error "下载失败，请检查网络"
        return 1
    fi

    # 语法校验：绝不用损坏的脚本覆盖正在使用的版本
    if ! bash -n "$tmp_file" 2>/dev/null; then
        [[ "$_mode" == auto ]] && echo "[auto-update] 语法校验失败，放弃" >&2 \
                               || msg_error "新版本语法校验失败，已放弃更新"
        return 1
    fi
    downloaded_version=$(sed -nE 's/^readonly SCRIPT_VERSION="([^"]+)"$/\1/p' "$tmp_file") || return 1
    if [[ $downloaded_version != "$latest" ]]; then
        msg_error "下载脚本版本与发布标签不一致，已放弃更新，原脚本保持不变"
        return 1
    fi

    cp -p "$self_path" "${self_path}.bak" || {
        msg_error "旧脚本备份失败，已放弃更新，原脚本保持不变"; return 1;
    }
    chmod +x "$tmp_file"
    mv "$tmp_file" "$self_path"
    trap - RETURN

    if [[ "$_mode" == auto ]]; then
        echo "[auto-update] 已更新到 v${latest}（旧版备份 ${self_path}.bak）"
        return 0   # 定时器场景不 exec —— 无交互终端，替换文件即可，下次开菜单即新版
    fi
    msg_success "已更新到 v${latest}（旧版备份: ${self_path}.bak）"
    msg_info "3 秒后重启脚本..."
    sleep 3
    exec "$self_path"
}

# 每日提醒默认开启；脚本自动更新另需显式开启，只跟随同大版本正式版。
install_autoupdate() {
    local _self; _self=$(realpath "${BASH_SOURCE[0]}")
    [[ $_self != *$'\n'* && $_self != *'"'* && $_self != *'%'* ]] || return 1
    cat > /etc/systemd/system/vps-mgr-autoupdate.service <<EOF
[Unit]
Description=vps-mgr stable self-update and proxy update notifications
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash "${_self}" auto-update
EOF
    # 固定用上海时区(而非机器本地时区)——各地机器在同一时刻统一更新，时间可预测：
    # 每天上海 05:00 起、1 小时内随机触发(05:00~06:00)。你在上海 05:00 前把新正式版测好即可。
    cat > /etc/systemd/system/vps-mgr-autoupdate.timer <<'EOF'
[Unit]
Description=Daily vps-mgr update and proxy notifications (Shanghai 05:00-06:00)

[Timer]
OnCalendar=*-*-* 05:00:00 Asia/Shanghai
RandomizedDelaySec=3600
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload && systemctl enable --now vps-mgr-autoupdate.timer --quiet &&
        systemctl is-enabled --quiet vps-mgr-autoupdate.timer && systemctl is-active --quiet vps-mgr-autoupdate.timer
}

uninstall_autoupdate() {
    systemctl disable --now vps-mgr-autoupdate.timer >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/vps-mgr-autoupdate.service /etc/systemd/system/vps-mgr-autoupdate.timer
    systemctl daemon-reload 2>/dev/null || true
}

_enable_self_autoupdate() {
    install_autoupdate || return 1
    mkdir -p "$WORK_DIR" && install -m 600 /dev/null "$SELF_AUTOUPDATE_FLAG"
}

_do_update_menu() {
    clear
    printf "${C_BLUE}=== 更新服务 ===${C_RESET}\n\n"
    local _sv _sn _ssv _ssn _rv _rn
    _sv=$(get_installed_version snell "$SNELL_BIN")
    _sn=$(get_cached_latest_version snell)
    _ssv=$(get_installed_version sing-box "$SBX_BIN")
    _ssn=""
    _rv=$(get_installed_version realm "$REALM_BIN")
    _rn=$(get_cached_latest_version realm)

    printf " ${C_GREEN}1.${C_RESET} Snell      "
    if [[ -f "$SNELL_BIN" ]]; then
        if [[ -n $_sn ]]; then
            printf "  ${C_YELLOW}%s${C_RESET}  →  ${C_GREEN}%s${C_RESET} ${C_RED}[有更新]${C_RESET}\n" "$_sv" "$_sn"
        elif [[ $_sv == v6.* ]]; then
            printf "  ${C_YELLOW}%s${C_RESET}  (beta；选择后手动更新)\n" "$_sv"
        else
            printf "  ${C_GREEN}%s${C_RESET}  (未发现稳定版更新)\n" "$_sv"
        fi
    else
        printf "  ${C_DIM}未安装${C_RESET}\n"
    fi

    printf " ${C_GREEN}2.${C_RESET} sing-box   "
    if [[ -x "$SBX_BIN" ]]; then
        printf "  ${C_GREEN}%s${C_RESET}  (选择以重新下载最新版)\n" "$_ssv"
    else
        printf "  ${C_DIM}未安装${C_RESET}\n"
    fi

    printf " ${C_GREEN}3.${C_RESET} Realm      "
    if [[ -f "$REALM_BIN" ]]; then
        [[ -n "$_rn" && "$_rn" != "$_rv" ]] \
            && printf "  ${C_YELLOW}%s${C_RESET}  →  ${C_GREEN}%s${C_RESET} ${C_RED}[有更新]${C_RESET}\n" "$_rv" "$_rn" \
            || printf "  ${C_GREEN}%s${C_RESET}  (已是最新)\n" "$_rv"
    else
        printf "  ${C_DIM}未安装${C_RESET}\n"
    fi

    printf "\n ${C_GREEN}4.${C_RESET} 一键更新全部有更新的服务\n"
    printf " ${C_GREEN}5.${C_RESET} 本脚本      ${C_GREEN}v%s${C_RESET}  (手动更新；跨大版本需二次确认)\n" "$SCRIPT_VERSION"
    local _au_st
    systemctl is-active --quiet vps-mgr-autoupdate.timer 2>/dev/null \
        && _au_st="${C_GREEN}已开启${C_RESET}" || _au_st="${C_DIM}已关闭${C_RESET}"
    printf " ${C_GREEN}6.${C_RESET} 每日任务    %b  (Realm/sing-box 仅提醒；脚本自动更新另由选项 7 开启)\n" "$_au_st"
    printf "    ${C_DIM}上海时间 05:00–06:00；新版本发到程序更新话题（菜单 3 → 1，第 6 项）${C_RESET}\n"
    local _self_au_st="${C_DIM}已关闭${C_RESET}"
    if [[ -f $SELF_AUTOUPDATE_FLAG ]]; then
        _self_au_st="${C_GREEN}已开启${C_RESET}"
        systemctl is-active --quiet vps-mgr-autoupdate.timer 2>/dev/null || _self_au_st="${C_YELLOW}已允许，但每日任务未运行${C_RESET}"
    fi
    printf " ${C_GREEN}7.${C_RESET} 脚本自动更新 %b  (默认关闭；仅同大版本正式版)\n" "$_self_au_st"
    printf " ${C_GREEN}0.${C_RESET} 返回\n"
    printf "\n${C_PURPLE}请选择: ${C_RESET}"
    read -r _upd_ch
    case "$_upd_ch" in
        1) [[ -f "$SNELL_BIN" ]] && update_service "snell" || msg_warn "Snell 未安装" ;;
        2) [[ -x "$SBX_BIN" ]] && update_service "sing-box" || msg_warn "sing-box 未安装" ;;
        3) [[ -f "$REALM_BIN" ]] && update_service "realm" || msg_warn "Realm 未安装" ;;
        4)
            local _did=0
            if [[ -f "$SNELL_BIN" && -n "$_sn" && "$_sn" != "$_sv" ]]; then
                update_service "snell"; _did=1
            fi
            if [[ -f "$REALM_BIN" && -n "$_rn" && "$_rn" != "$_rv" ]]; then
                update_service "realm"; _did=1
            fi
            [[ $_did -eq 0 ]] && printf "${C_GREEN}所有服务均已是最新版本${C_RESET}\n"
            ;;
        5) self_update ;;
        6) if systemctl is-active --quiet vps-mgr-autoupdate.timer 2>/dev/null; then
               uninstall_autoupdate; msg_info "每日任务已关闭（脚本自动更新和代理版本提醒均停止）"
           else
               if install_autoupdate; then msg_success "每日任务已开启（Realm/sing-box 仅提醒；脚本自动更新按选项 7 的设置执行）"
               else msg_error "每日任务启用失败，请检查 systemd 日志"; fi
           fi ;;
        7) if [[ -f $SELF_AUTOUPDATE_FLAG ]]; then
               if rm -f "$SELF_AUTOUPDATE_FLAG"; then msg_success "脚本自动更新已关闭；每日版本提醒保持原设置"
               else msg_error "关闭失败，请检查设置文件权限"; fi
           else
               if _enable_self_autoupdate; then msg_success "脚本自动更新已开启，每日任务已启用（仅同大版本正式版）"
               else msg_error "开启失败，请检查设置文件权限和 systemd 日志"; fi
           fi ;;
        0) return ;;
        *) msg_warn "无效选项" ;;
    esac
}

_do_uninstall_menu() {
    clear
    printf "${C_BLUE}=== 卸载服务 ===${C_RESET}\n\n"
    printf " ${C_GREEN}1.${C_RESET} 卸载 Snell\n"
    printf " ${C_GREEN}2.${C_RESET} 卸载 sing-box (SS/SOCKS5/Hy2 全部)\n"
    printf " ${C_GREEN}3.${C_RESET} 卸载 Realm\n"
    printf " ${C_GREEN}0.${C_RESET} 返回\n"
    printf "\n${C_PURPLE}请选择: ${C_RESET}"
    read -r _unin_ch
    case "$_unin_ch" in
        1) uninstall_service "snell" "$SNELL_USER" "$SNELL_BIN" "$SNELL_CONFIG_DIR" "$SNELL_SERVICE_FILE" "" ;;
        2) sbx_uninstall ;;
        3) uninstall_service "realm" "$REALM_USER" "$REALM_BIN" "$REALM_CONFIG_DIR" "$REALM_SERVICE_FILE" "$REALM_CONFIG_FILE" ;;
        0) return ;;
        *) msg_warn "取消卸载" ;;
    esac
}



# ==============================================================================
# 流量配额常量
# ==============================================================================

readonly QUOTA_DIR="${WORK_DIR}/quota"
readonly QUOTA_CONFIG="${QUOTA_DIR}/quota.conf"
readonly QUOTA_DATA="${QUOTA_DIR}/quota.data"

# ==============================================================================
# 流量配额与到期管理模块
# ==============================================================================

_qbytes_human() {
    local b=${1:-0}
    if   (( b >= 1099511627776 )); then
        awk -v b="$b" 'BEGIN{v=b/1099511627776; printf (v==int(v))?"%.0f TB":"%.2f TB",v}'
    elif (( b >= 1073741824 )); then
        awk -v b="$b" 'BEGIN{v=b/1073741824;    printf (v==int(v))?"%.0f GB":"%.2f GB",v}'
    elif (( b >= 1048576 )); then
        awk -v b="$b" 'BEGIN{v=b/1048576;       printf (v==int(v))?"%.0f MB":"%.1f MB",v}'
    elif (( b >= 1024 )); then
        awk -v b="$b" 'BEGIN{printf "%.0f KB", b/1024}'
    else
        echo "${b} B"
    fi
}

_qhuman_to_bytes() {
    local s="${1^^}" num unit multiplier=1
    [[ $s =~ ^([0-9]+([.][0-9]+)?)([KMGT]I?B?|B)?$ ]] || return 1
    num=${BASH_REMATCH[1]}; unit=${BASH_REMATCH[3]}
    case $unit in
        K*) multiplier=1024 ;; M*) multiplier=1048576 ;;
        G*) multiplier=1073741824 ;; T*) multiplier=1099511627776 ;;
    esac
    # Debian 12 的 mawk %d 只有 32 位；限制到浮点整数精确范围也避免后续统计溢出。
    awk -v n="$num" -v m="$multiplier" 'BEGIN {
        b=n*m; if (b>9007199254740991 || (n>0 && b<1)) exit 1
        printf "%.0f\n", b
    }'
}

_quota_expiry_date() {
    [[ $1 == - ]] && { printf '%s\n' -; return; }
    [[ $1 =~ ^[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}$ ]] || return 1
    TZ="$TZ_DEFAULT" date -d "$1" +%F 2>/dev/null
}

# TG notify without dying on missing config (safe for timer/non-interactive use)
_quota_tg_notify() {
    local msg="$1"
    if [[ -n ${_QUOTA_NOTIFY_QUEUE:-} ]]; then
        printf '%s\0' "$msg" >> "$_QUOTA_NOTIFY_QUEUE"
        return
    fi
    _tg_resolve_channel quota
    [[ -z "$TG_BOT_TOKEN" || -z "$TG_CHAT_ID" ]] && return 0
    send_telegram "$msg" "" plain 2>/dev/null || true
}

# Ensure counting chains exist and are linked to INPUT/OUTPUT
quota_init() { _state_locked _quota_init_locked; }
_quota_init_locked() {
    _fw_restore || return 1
    mkdir -p "$QUOTA_DIR" || return 1
    touch "$QUOTA_CONFIG" "$QUOTA_DATA"
    chmod 700 "$QUOTA_DIR"; chmod 600 "$QUOTA_CONFIG" "$QUOTA_DATA"
    local port paused reason
    while IFS='|' read -r port _; do
        _valid_port "$port" || continue
        quota_add_counting_rules "$port" || return 1
        read -r _ _ _ _ _ paused reason < <(_quota_read_data "$port")
        if [[ $paused == 1 ]]; then
            _fw_element add paused_ports "$port" || return 1
        else
            _fw_element delete paused_ports "$port" || return 1
        fi
    done < "$QUOTA_CONFIG"
    if grep -q '^[0-9]' "$QUOTA_CONFIG" &&
        ! systemctl is-active --quiet quota-check.timer &&
        [[ ! -f "$QUOTA_DIR/.timer_disabled" ]]; then
        install_quota_services || return 1
    fi
}

# Add RETURN rules in counting chains (byte counter accumulates on RETURN)
quota_add_counting_rules() { _state_locked _quota_add_rules_locked "$@"; }
_quota_add_rules_locked() {
    local port=$1 direction field batch="" rules reset_in=0 reset_out=0
    _valid_port "$port" || return 1
    for direction in in out; do
        if ! nft list counter inet "$FW_TABLE" "q${port}_$direction" >/dev/null 2>&1; then
            batch+="add counter inet $FW_TABLE q${port}_$direction"$'\n'
            if [[ $direction == in ]]; then reset_in=1; else reset_out=1; fi
        fi
        rules=$(nft -j list chain inet "$FW_TABLE" "quota_$direction") || return 1
        if ! jq -e --arg tag "quota:$port" '.nftables[] | .rule? | select(.comment == $tag)' <<< "$rules" >/dev/null; then
            field=dport; [[ $direction == out ]] && field=sport
            batch+="add rule inet $FW_TABLE quota_$direction meta l4proto { tcp, udp } th $field $port counter name q${port}_$direction comment \"quota:$port\""$'\n'
        fi
    done
    [[ -z "$batch" ]] || printf '%s' "$batch" | _fw_apply || return 1
    if (( reset_in || reset_out )); then
        local month prev_in prev_out acc_in acc_out paused reason
        read -r month prev_in prev_out acc_in acc_out paused reason < <(_quota_read_data "$port")
        (( reset_in == 0 )) || prev_in=0
        (( reset_out == 0 )) || prev_out=0
        _quota_write_data "$port" "$month" "$prev_in" "$prev_out" "$acc_in" "$acc_out" "$paused" "$reason"
    fi
}

quota_remove_counting_rules() {
    local port=$1 direction handle
    _valid_port "$port" || return 1
    _fw_ensure || return 1
    {
        for direction in in out; do
            while read -r handle; do
                [[ $handle =~ ^[0-9]+$ ]] && printf 'delete rule inet %s quota_%s handle %s\n' "$FW_TABLE" "$direction" "$handle"
            done < <(nft -j list chain inet "$FW_TABLE" "quota_$direction" |
                jq -r --arg tag "quota:$port" '.nftables[].rule? | select(.comment == $tag) | .handle')
            if nft list counter inet "$FW_TABLE" "q${port}_$direction" >/dev/null 2>&1; then
                printf 'delete counter inet %s q%s_%s\n' "$FW_TABLE" "$port" "$direction"
            fi
        done
    } | _fw_apply
}

# Read accumulated bytes from a counting chain for a specific port
# Native JSON retains full-width byte counters without parsing display abbreviations.

quota_get_port_bytes() {
    _valid_port "$1" || return 1
    local data
    data=$(nft -j list counters table inet "$FW_TABLE") || return 1
    jq -er --arg a "q${1}_in" --arg b "q${1}_out" '
        [.nftables[].counter? | select(.name == $a or .name == $b)] |
        if length != 2 then error("missing quota counter")
        else ([.[] | select(.name == $a) | .bytes][0] | tostring) + " " +
             ([.[] | select(.name == $b) | .bytes][0] | tostring) end' <<< "$data"
}

# Read port data: outputs "month kernel_in kernel_out acc_in acc_out paused pause_reason"
_quota_read_data() {
    local port="$1"
    local line
    line=$(grep -m1 "^${port}|" "$QUOTA_DATA" 2>/dev/null || true)
    if [[ -z "$line" ]]; then
        echo "$(TZ="$TZ_DEFAULT" date +%Y-%m) 0 0 0 0 0 -"
    else
        IFS='|' read -r _ month kernel_in kernel_out acc_in acc_out paused pause_reason <<< "$line"
        echo "${month:-$(TZ="$TZ_DEFAULT" date +%Y-%m)} ${kernel_in:-0} ${kernel_out:-0} ${acc_in:-0} ${acc_out:-0} ${paused:-0} ${pause_reason:--}"
    fi
}

# Write/update port data line atomically
_quota_write_data() { _state_locked _quota_write_data_locked "$@"; }
_quota_write_data_locked() {
    local port="$1" month="$2" kernel_in="$3" kernel_out="$4" \
          acc_in="$5" acc_out="$6" paused="$7" pause_reason="$8"
    local newline="${port}|${month}|${kernel_in}|${kernel_out}|${acc_in}|${acc_out}|${paused}|${pause_reason}"
    local tmpfile
    tmpfile=$(mktemp "$QUOTA_DIR/.state.XXXXXX") || return 1
    trap "rm -f '$tmpfile'" RETURN
    if [[ -f $QUOTA_DATA ]]; then
        awk -F'|' -v p="$port" '$1 != p' "$QUOTA_DATA" > "$tmpfile" || return 1
    fi
    printf '%s\n' "$newline" >> "$tmpfile" && chmod 600 "$tmpfile" && mv "$tmpfile" "$QUOTA_DATA"
}

# Commit current nftables counters into accumulated data (mutating)
_quota_commit_port() { _state_locked _quota_commit_port_locked "$@"; }
_quota_commit_port_locked() {
    local port="$1" cur_month="$2"
    read -r month kernel_in kernel_out acc_in acc_out paused pause_reason \
        < <(_quota_read_data "$port")
    local current
    current=$(quota_get_port_bytes "$port") || return 1
    read -r cur_in cur_out <<< "$current"

    # New month: reset accumulators, take new snapshot baseline
    if [[ "$month" != "$cur_month" ]]; then
        _quota_write_data "$port" "$cur_month" "$cur_in" "$cur_out" \
            0 0 "$paused" "$pause_reason"
        return
    fi

    # Reboot/counter-reset detection: if current < snapshot, old bytes are gone
    (( cur_in  < kernel_in  )) && kernel_in=0
    (( cur_out < kernel_out )) && kernel_out=0

    _quota_write_data "$port" "$cur_month" "$cur_in" "$cur_out" \
        $(( acc_in  + cur_in  - kernel_in  )) \
        $(( acc_out + cur_out - kernel_out )) \
        "$paused" "$pause_reason"
}

# Pause a port by inserting DROP rules before the counting chain
quota_pause_port() { _state_locked _quota_pause_locked "$@"; }
_quota_pause_locked() {
    local port=$1 reason=${2:-manual}
    _valid_port "$port" || return 1
    local month prev_in prev_out acc_in acc_out paused previous_reason
    read -r month prev_in prev_out acc_in acc_out paused previous_reason < <(_quota_read_data "$port")
    _quota_write_data "$port" "$month" "$prev_in" "$prev_out" "$acc_in" "$acc_out" 1 "$reason" || return 1
    if ! _fw_element add paused_ports "$port"; then
        _quota_write_data "$port" "$month" "$prev_in" "$prev_out" "$acc_in" "$acc_out" "$paused" "$previous_reason" ||
            msg_error "端口 $port 暂停失败且状态恢复失败，请检查配额文件及 nftables"
        return 1
    fi
}

# Resume a port by removing DROP rules
quota_resume_port() { _state_locked _quota_resume_locked "$@"; }
_quota_resume_locked() {
    local port=$1
    _valid_port "$port" || return 1
    local month prev_in prev_out acc_in acc_out paused reason
    read -r month prev_in prev_out acc_in acc_out paused reason < <(_quota_read_data "$port")
    _quota_write_data "$port" "$month" "$prev_in" "$prev_out" "$acc_in" "$acc_out" 0 - || return 1
    if ! _fw_element delete paused_ports "$port"; then
        _quota_write_data "$port" "$month" "$prev_in" "$prev_out" "$acc_in" "$acc_out" "$paused" "$reason" ||
            msg_error "端口 $port 恢复失败且状态恢复失败，请检查配额文件及 nftables"
        return 1
    fi
}

# Periodic check: enforce quota/expiry, auto-resume on new month (called by timer)
quota_check_all() (
    local queue status=0 notice
    queue=$(mktemp) || return 1
    trap 'rm -f "$queue"' EXIT
    local _QUOTA_NOTIFY_QUEUE=$queue
    # 锁内只修改状态和收集通知；慢速 TG 重试不能占住防火墙/配额公共锁。
    _state_locked quota_check_all_locked "$@" || status=$?
    _QUOTA_NOTIFY_QUEUE=""
    while IFS= read -r -d '' notice; do _quota_tg_notify "$notice"; done < "$queue"
    return "$status"
)
quota_check_all_locked() {
    [[ ! -f "$QUOTA_CONFIG" ]] && return 0

    quota_init || return 1
    # 清理过期告警标记：.warned_<口>_<月> / .expwarn_<口>_<到期日> 会逐月累积；
    # 超过 35 天的必属往月/已过期（当月标记最多约 31 天），删之不会误清当前有效标记
    find "$QUOTA_DIR" -maxdepth 1 -type f \( -name '.warned_*' -o -name '.expwarn_*' \) \
        -mtime +35 -delete 2>/dev/null || true
    local cur_month cur_date node_id failed=0
    cur_month=$(TZ="$TZ_DEFAULT" date +%Y-%m)
    cur_date=$(TZ="$TZ_DEFAULT" date +%Y-%m-%d)
    node_id=$(get_node_id)

    while IFS='|' read -r port alias quota_bytes expiry _bw; do
        _valid_port "$port" || continue
        if ! expiry=$(_quota_expiry_date "${expiry:--}"); then
            msg_warn "端口 $port 的到期日期无效，已跳过自动暂停/删除，请修正配额配置"
            continue
        fi

        _quota_commit_port "$port" "$cur_month" || { failed=1; continue; }
        read -r _m _ii _io acc_in acc_out paused pause_reason \
            < <(_quota_read_data "$port")
        local total
        total=$(( acc_in + acc_out ))

        # ── 新月自动恢复 (quota暂停) ─────────────────────────────────────
        if [[ "$paused" == "1" && "$pause_reason" == "quota" ]]; then
            if [[ "${quota_bytes:-0}" -eq 0 || "$total" -lt "${quota_bytes}" ]]; then
                quota_resume_port "$port" || { msg_error "端口 $port 自动恢复失败"; failed=1; continue; }
                _quota_tg_notify "🟢 流量已重置 ${node_id}
#${alias} 端口 ${port} 新月份流量已重置，自动恢复运行。"
                paused=0; pause_reason="-"
            fi
        fi

        # ── 到期7天自动删除 ──────────────────────────────────────────────
        if [[ "$paused" == "1" && "$pause_reason" == "expiry" && "$expiry" != "-" && -n "$expiry" ]]; then
            local _exp_ts _days_since
            _exp_ts=$(TZ="$TZ_DEFAULT" date -d "$expiry" +%s 2>/dev/null) || continue
            _days_since=$(( ( $(date +%s) - _exp_ts ) / 86400 ))
            if (( _days_since >= 7 )); then
                _quota_auto_delete "$port" "$alias" || { msg_error "端口 $port 到期删除失败"; failed=1; }
                continue
            fi
        fi

        [[ "$paused" == "1" ]] && continue  # already paused, skip further checks

        # ── 到期检查 ─────────────────────────────────────────────────────
        if [[ "$expiry" != "-" && -n "$expiry" && "$cur_date" > "$expiry" ]]; then
            quota_pause_port "$port" "expiry" || { msg_error "端口 $port 到期暂停失败"; failed=1; continue; }
            _quota_tg_notify "⏰ 端口已到期 ${node_id}
#${alias} 端口 ${port} 已于 ${expiry} 到期，已自动暂停。"
            continue
        fi
        # 到期前1天提醒（每个到期日只推一次）
        if [[ "$expiry" != "-" && -n "$expiry" ]]; then
            local tomorrow
            tomorrow=$(TZ="$TZ_DEFAULT" date -d "tomorrow" +%Y-%m-%d 2>/dev/null || TZ="$TZ_DEFAULT" date -v+1d +%Y-%m-%d 2>/dev/null || true)
            local _exp_warn_flag="${QUOTA_DIR}/.expwarn_${port}_${expiry}"
            if [[ "$expiry" == "$tomorrow" && ! -f "$_exp_warn_flag" ]]; then
                _quota_tg_notify "🟡 到期预警 ${node_id}
#${alias} 端口 ${port} 明天 (${expiry}) 到期，请及时处理。"
                touch "$_exp_warn_flag"
            fi
        fi

        # ── 流量超限检查 ─────────────────────────────────────────────────
        if [[ "${quota_bytes:-0}" -gt 0 && "$total" -ge "$quota_bytes" ]]; then
            quota_pause_port "$port" "quota" || { msg_error "端口 $port 超额暂停失败"; failed=1; continue; }
            local used_h limit_h
            used_h=$(_qbytes_human "$total")
            limit_h=$(_qbytes_human "$quota_bytes")
            _quota_tg_notify "🚫 流量超限 ${node_id}
#${alias} 端口 ${port} 流量已达 ${used_h}/${limit_h}，已自动暂停。"
            continue
        fi

        # ── 流量75%预警 ─────────────────────────────────────────────────
        if [[ "${quota_bytes:-0}" -gt 0 ]]; then
            local warn_threshold
            warn_threshold=$(( quota_bytes * 3 / 4 ))
            local warn_flag="${QUOTA_DIR}/.warned_${port}_$(TZ="$TZ_DEFAULT" date +%Y-%m)"
            if [[ "$total" -ge "$warn_threshold" && ! -f "$warn_flag" ]]; then
                local used_h limit_h pct
                pct=$(( total * 100 / quota_bytes ))
                used_h=$(_qbytes_human "$total")
                limit_h=$(_qbytes_human "$quota_bytes")
                _quota_tg_notify "⚠️ 流量预警 ${node_id}
#${alias} 端口 ${port} 流量已用 ${pct}%（${used_h}/${limit_h}），请注意。"
                touch "$warn_flag"
            fi
        fi

    done < <(grep -v '^[[:space:]]*#' "$QUOTA_CONFIG" 2>/dev/null)
    return "$failed"
}

# Build a visual progress bar (10 blocks)
_quota_bar() {
    local used="$1" total="$2"
    local pct=0 filled=0
    [[ "${total:-0}" -gt 0 ]] && pct=$(( used * 100 / total )) && \
        filled=$(( pct * 10 / 100 ))
    [[ $filled -gt 10 ]] && filled=10
    local bar="" i
    for (( i=0; i<filled; i++ )); do bar+="█"; done
    for (( i=filled; i<10; i++ )); do bar+="░"; done
    echo "$bar" "$pct"
}

# Daily 21:00 quota report pushed to Telegram
quota_daily_report() { quota_daily_report_locked; }
quota_daily_report_locked() {
    [[ ! -f "$QUOTA_CONFIG" ]] && return 0
    quota_init
    local cur_month cur_date node_id
    cur_month=$(TZ="$TZ_DEFAULT" date +%Y-%m)
    cur_date=$(TZ="$TZ_DEFAULT" date +%Y-%m-%d)
    node_id=$(get_node_id)

    local msg="📊 配额日报 ${cur_date} ${node_id}"$'\n'"━━━━━━━━━━━━━━━━━━"$'\n'
    local has_port=0

    while IFS='|' read -r port alias quota_bytes expiry _bw; do
        [[ "$port" =~ ^[0-9]+$ ]] || continue
        has_port=1

        _quota_commit_port "$port" "$cur_month"
        read -r _m _ii _io acc_in acc_out paused pause_reason \
            < <(_quota_read_data "$port")
        local total
        total=$(( acc_in + acc_out ))

        local icon="🟢"
        [[ "$paused" == "1" ]] && icon="🔴"
        msg+="${icon} #${alias} (端口 ${port})"$'\n'

        if [[ "${quota_bytes:-0}" -gt 0 ]]; then
            read -r bar pct < <(_quota_bar "$total" "$quota_bytes")
            local used_h limit_h remain remain_h
            used_h=$(_qbytes_human "$total")
            limit_h=$(_qbytes_human "$quota_bytes")
            remain=$(( quota_bytes - total ))
            [[ $remain -lt 0 ]] && remain=0
            remain_h=$(_qbytes_human "$remain")
            msg+="  [${bar}] ${pct}%"$'\n'
            msg+="  已用 ${used_h} / 限制 ${limit_h} / 剩余 ${remain_h}"$'\n'
        else
            local used_h
            used_h=$(_qbytes_human "$total")
            msg+="  已用 ${used_h}（无流量限制）"$'\n'
        fi

        if [[ "$expiry" != "-" && -n "$expiry" ]]; then
            local days_left _exp_ts
            _exp_ts=$(TZ="$TZ_DEFAULT" date -d "$expiry" +%s 2>/dev/null || echo 0)
            days_left=$(( ( _exp_ts - $(date +%s) ) / 86400 ))
            if (( days_left < 0 )); then
                msg+="  到期: ${expiry} 🔴 已过期"$'\n'
            else
                msg+="  到期: ${expiry}（剩余 ${days_left} 天）"$'\n'
            fi
        fi

        if [[ "$paused" == "1" ]]; then
            local reason_txt="手动暂停"
            [[ "$pause_reason" == "quota"  ]] && reason_txt="流量超限"
            [[ "$pause_reason" == "expiry" ]] && reason_txt="已到期"
            msg+="  状态: 已暂停（${reason_txt}）"$'\n'
        fi

        msg+="━━━━━━━━━━━━━━━━━━"$'\n'
    done < <(grep -v '^[[:space:]]*#' "$QUOTA_CONFIG" 2>/dev/null)

    [[ $has_port -eq 0 ]] && msg+="（暂无配置端口）"$'\n'

    _quota_tg_notify "$msg"
}

# Write/update a config entry for a port
_quota_write_config() { _state_locked _quota_write_config_locked "$@"; }
_quota_write_config_locked() {
    local port="$1" alias="$2" quota_bytes="$3" expiry="$4" bw_kbps="$5"
    _valid_port "$port" && [[ $quota_bytes =~ ^[0-9]+$ ]] || return 1
    expiry=$(_quota_expiry_date "$expiry") || return 1
    local newline="${port}|${alias}|${quota_bytes}|${expiry}|${bw_kbps}"
    local tmpfile
    tmpfile=$(mktemp "$QUOTA_DIR/.state.XXXXXX") || return 1
    trap "rm -f '$tmpfile'" RETURN
    grep -v "^${port}|" "$QUOTA_CONFIG" > "$tmpfile" 2>/dev/null || true
    echo "$newline" >> "$tmpfile"
    mv "$tmpfile" "$QUOTA_CONFIG"
}

# Interactive: add or update a port's quota settings
quota_set_port() {
    quota_init
    printf "\n${C_CYAN}=== 添加/修改端口配额 ===${C_RESET}\n\n"

    # ── 自动发现已安装服务的端口 ──────────────────────────────────────
    local -a _disc_ports=() _disc_descs=()
    local _p _desc

    # Snell（多实例，每个配置文件一个节点）
    while IFS= read -r _sf; do
        _p=$(grep -oP 'listen\s*=\s*[^:]+:\K\d+' "$_sf" 2>/dev/null | head -1 || true)
        [[ -n "$_p" ]] && _disc_ports+=("$_p") && _disc_descs+=("Snell          端口 ${_p}")
    done < <(find "$SNELL_CONFIG_DIR" -name "snell-[0-9]*.conf" -type f 2>/dev/null | sort)

    # sing-box SS (多节点多端口)
    if [[ -d "$SBX_ST" ]]; then
        local _ssf
        for _ssf in "$SBX_ST"/ss-*.env; do
            [[ -e "$_ssf" ]] || continue
            _p=$(basename "$_ssf"); _p=${_p#ss-}; _p=${_p%.env}
            [[ "$_p" =~ ^[0-9]+$ ]] || continue
            local _ss_method
            _ss_method=$(grep -oE '^S_METHOD=.*' "$_ssf" 2>/dev/null | cut -d= -f2- || true)
            _disc_ports+=("$_p")
            _disc_descs+=("sing-box SS    端口 ${_p}  (${_ss_method:-?})")
        done
    fi

    # Realm (从 metadata 取别名，无 metadata 则用 listen→remote)
    if [[ -f "$REALM_CONFIG_FILE" ]]; then
        while IFS= read -r _line; do
            local _listen _remote _lport _ralias
            _listen=$(jq -r '.listen' <<< "$_line" 2>/dev/null || true)
            _remote=$(jq -r '.remote' <<< "$_line" 2>/dev/null || true)
            _lport=$(echo "$_listen" | cut -d: -f2)
            [[ "$_lport" =~ ^[0-9]+$ ]] || continue
            _ralias=""
            [[ -f "$REALM_META_FILE" ]] && \
                _ralias=$(jq -r --arg p "$_lport" '.[$p].alias // empty' \
                    "$REALM_META_FILE" 2>/dev/null || true)
            [[ -z "$_ralias" ]] && _ralias="${_lport} → ${_remote}"
            _disc_ports+=("$_lport")
            _disc_descs+=("Realm          端口 ${_lport}  ${_ralias}")
        done < <(jq -c '.endpoints[]?' "$REALM_CONFIG_FILE" 2>/dev/null || true)
    fi

    # ── 显示选择列表 ───────────────────────────────────────────────────
    local port=""
    if [[ ${#_disc_ports[@]} -gt 0 ]]; then
        printf "${C_BLUE}检测到以下服务端口:${C_RESET}\n"
        local _i
        for _i in "${!_disc_ports[@]}"; do
            local _already=""
            grep -q "^${_disc_ports[$_i]}|" "$QUOTA_CONFIG" 2>/dev/null && \
                _already=" ${C_YELLOW}[已配置]${C_RESET}"
            printf "  ${C_GREEN}%2d.${C_RESET} %s%b\n" \
                "$(( _i + 1 ))" "${_disc_descs[$_i]}" "$_already"
        done
        printf "  ${C_GREEN}%2d.${C_RESET} 手动输入端口号\n" "$(( ${#_disc_ports[@]} + 1 ))"
        printf "\n${C_CYAN}请选择 [1-%d]: ${C_RESET}" "$(( ${#_disc_ports[@]} + 1 ))"
        read -r _sel
        if [[ "$_sel" =~ ^[0-9]+$ ]] && \
           (( _sel >= 1 && _sel <= ${#_disc_ports[@]} )); then
            port="${_disc_ports[$(( _sel - 1 ))]}"
            printf "已选择端口: ${C_CYAN}%s${C_RESET}\n\n" "$port"
        else
            printf "端口号: "; read -r port
        fi
    else
        printf "端口号: "; read -r port
    fi

    _valid_port "$port" || { msg_error "无效端口号"; return 1; }
    port=$((10#$port))

    # Pre-fill existing values if port already configured
    local old_alias="" old_quota="" old_expiry="" old_bw=""
    local existing
    existing=$(grep -m1 "^${port}|" "$QUOTA_CONFIG" 2>/dev/null || true)
    if [[ -n "$existing" ]]; then
        IFS='|' read -r _ old_alias old_quota old_expiry old_bw <<< "$existing"
    fi

    # 自动填入别名（从 Realm metadata 或服务类型）
    if [[ -z "$old_alias" ]]; then
        for _i in "${!_disc_ports[@]}"; do
            if [[ "${_disc_ports[$_i]}" == "$port" ]]; then
                # Extract: "Realm  端口 9003  HK → ..." → "HK → ..."
                # Or:      "Snell  端口 9001"            → "Snell:9001"
                local _raw="${_disc_descs[$_i]}"
                local _after_port
                _after_port=$(echo "$_raw" | sed 's/.*端口 [0-9]\+  *//')
                if [[ -n "$_after_port" && "$_after_port" != "$_raw" ]]; then
                    old_alias="$_after_port"
                else
                    # Snell/SS: no alias after port, use service type
                    old_alias=$(echo "$_raw" | awk '{print $1}')":${port}"
                fi
                break
            fi
        done
    fi

    printf "别名 [${old_alias:-Port${port}}]: "; read -r alias
    [[ -z "$alias" ]] && alias="${old_alias:-Port${port}}"
    alias="${alias//|/ }"   # 过滤管道符，防止破坏 pipe-delimited 配置文件格式

    printf "月流量限制 GB (纯数字=GB，也可加单位如 500MB，0=无限制) [${old_quota:+$(_qbytes_human "$old_quota")}]: "
    read -r quota_input
    local quota_bytes=0
    if [[ -n "$quota_input" ]]; then
        if [[ "$quota_input" == "0" ]]; then
            quota_bytes=0
        elif [[ "$quota_input" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            # 纯数字默认单位 GB
            quota_bytes=$(_qhuman_to_bytes "${quota_input}GB") || { msg_error "流量数值超出范围"; return 1; }
        else
            quota_bytes=$(_qhuman_to_bytes "$quota_input") || { msg_error "无效流量，请输入数字或如 500MB、1TB"; return 1; }
        fi
    else
        quota_bytes="${old_quota:-0}"
    fi

    printf "到期日期 (YYYY-MM-DD 或 YYYY-M-D，直接回车=无到期) [${old_expiry:--}]: "; read -r expiry
    if [[ -z "$expiry" ]]; then
        expiry="${old_expiry:--}"
    fi
    expiry=$(_quota_expiry_date "$expiry") || { msg_error "日期不存在或格式错误，示例: 2026-05-31"; return 1; }

    local bw_kbps="${old_bw:-0}"

    _state_locked _quota_save_port "$port" "$alias" "$quota_bytes" "$expiry" "$bw_kbps" || return 1

    msg_info "端口 ${port}【${alias}】配额已保存"
    [[ "$quota_bytes" -gt 0 ]] && \
        printf "  月流量限制: %s\n" "$(_qbytes_human "$quota_bytes")"
    [[ "$expiry" != "-" ]] && \
        printf "  到期日期:   %s\n" "$expiry"

    # Auto-install timers on first use
    if ! systemctl is-active --quiet quota-check.timer 2>/dev/null; then
        msg_info "首次配置配额，自动安装定时巡检服务..."
        install_quota_services
    fi
}

# Show configured quota ports as a numbered list; sets $port on selection.
# Returns 1 if no ports configured or user cancels.
_quota_pick_port() {
    local _prompt="${1:-请选择端口}"
    local -a _qports=() _qaliases=()
    local _cur_month
    _cur_month=$(TZ="$TZ_DEFAULT" date +%Y-%m)

    while IFS='|' read -r _p _a _qb _exp _bw; do
        [[ "$_p" =~ ^[0-9]+$ ]] || continue
        _qports+=("$_p")
        # Build status suffix
        local _suf="" _paused
        read -r _m _ii _io _ai _ao _paused _r < <(_quota_read_data "$_p")
        local _total
        _total=$(( _ai + _ao ))
        local _used_h
        _used_h=$(_qbytes_human "$_total")
        if [[ "$_paused" == "1" ]]; then
            _suf=" ${C_RED}[暂停]${C_RESET}"
        fi
        local _limit_str="无限制"
        [[ "${_qb:-0}" -gt 0 ]] && _limit_str="限 $(_qbytes_human "$_qb")"
        local _exp_str=""
        [[ "$_exp" != "-" && -n "$_exp" ]] && _exp_str=" 到期${_exp}"
        _qaliases+=("$(printf "端口 %-6s %-16s 已用 %-10s %s%s" \
            "$_p" "$_a" "$_used_h" "$_limit_str" "$_exp_str")")
    done < <(grep -v '^[[:space:]]*#' "$QUOTA_CONFIG" 2>/dev/null)

    if [[ ${#_qports[@]} -eq 0 ]]; then
        msg_warn "暂无已配置配额的端口"; return 1
    fi

    printf "\n"
    local _i
    for _i in "${!_qports[@]}"; do
        printf "  ${C_GREEN}%2d.${C_RESET} %b%b\n" \
            "$(( _i + 1 ))" "${_qaliases[$_i]}" ""
    done
    printf "\n${C_CYAN}%s [1-%d，0=取消]: ${C_RESET}" "$_prompt" "${#_qports[@]}"
    read -r _sel
    [[ "$_sel" == "0" || -z "$_sel" ]] && return 1
    if [[ "$_sel" =~ ^[0-9]+$ ]] && (( _sel >= 1 && _sel <= ${#_qports[@]} )); then
        port="${_qports[$(( _sel - 1 ))]}"
        return 0
    fi
    msg_error "无效选择"; return 1
}

# 非交互：到期7天自动删除（在 quota_check_all 锁内调用，不重复加锁）
_quota_auto_delete() {
    local port=$1 alias=$2 proto tmp node_id
    _valid_port "$port" || return 1
    node_id=$(get_node_id)
    for proto in ss socks hy2; do
        if [[ -f "$SBX_ST/$proto-$port.env" ]]; then
            _sbx_mutate _sbx_remove_port "$proto" "$port" || return 1
        fi
    done
    if [[ -f "$SNELL_CONFIG_DIR/snell-$port.conf" ]]; then
        _snell_remove_port "$port" || return 1
    fi
    if [[ -f "$REALM_CONFIG_FILE" ]] &&
        jq -e --arg p "$port" '.endpoints[]? | select(.listen|endswith(":"+$p))' "$REALM_CONFIG_FILE" >/dev/null; then
        _realm_remove_ports --restart "$port" || return 1
    fi
    if [[ -f "$REALM_META_FILE" ]]; then
        tmp=$(mktemp "$REALM_CONFIG_DIR/.metadata.XXXXXX") || return 1
        if ! jq --arg p "$port" 'del(.[$p])' "$REALM_META_FILE" > "$tmp" ||
            ! chown --reference="$REALM_META_FILE" "$tmp" || ! chmod 600 "$tmp" ||
            ! mv "$tmp" "$REALM_META_FILE"; then
            rm -f "$tmp"; return 1
        fi
    fi
    close_firewall_port "$port" && _quota_forget "$port" || return 1
    _quota_tg_notify "🗑️ 端口已删除 $node_id
#$alias 端口 $port 到期超过 7 天未续期，已删除。"
}

_quota_forget() {
    local port=$1 file tmp
    _valid_port "$port" || return 1
    quota_remove_counting_rules "$port" && _fw_element delete paused_ports "$port" || return 1
    for file in "$QUOTA_CONFIG" "$QUOTA_DATA"; do
        [[ -f $file ]] || continue
        tmp=$(mktemp "$QUOTA_DIR/.state.XXXXXX") || return 1
        awk -F'|' -v p="$port" '$1 != p' "$file" > "$tmp" && chmod 600 "$tmp" && mv "$tmp" "$file" || return 1
    done
    # 只清本端口标记；新租期/同月复用端口必须能够再次发出用量与到期告警。
    [[ -d $QUOTA_DIR ]] || return 0
    find "$QUOTA_DIR" -maxdepth 1 -type f \( -name ".warned_${port}_*" -o -name ".expwarn_${port}_*" \) -delete
}


# Interactive: delete a port's quota settings
quota_delete_port() { quota_delete_port_locked; }
quota_delete_port_locked() {
    local port
    _quota_pick_port "选择要删除配额的端口" || return 0
    printf "${C_YELLOW}确认删除端口 ${port} 的配额配置？[y/N]: ${C_RESET}"
    read -r _confirm
    [[ "${_confirm,,}" != "y" ]] && { msg_info "已取消"; return; }
    _state_locked _quota_forget "$port" || return 1
    msg_info "端口 ${port} 配额配置已删除"
}

quota_manual_pause() { quota_manual_pause_locked; }
quota_manual_pause_locked() {
    local port
    _quota_pick_port "选择要暂停的端口" || return 0
    quota_pause_port "$port" "manual" || { msg_error "端口 $port 暂停失败，未确认生效"; return 1; }
    msg_info "端口 ${port} 已手动暂停"
}

quota_manual_resume() { quota_manual_resume_locked; }
quota_manual_resume_locked() {
    local port
    _quota_pick_port "选择要恢复的端口" || return 0
    quota_resume_port "$port" || { msg_error "端口 $port 恢复失败，未确认生效"; return 1; }
    msg_info "端口 ${port} 已恢复"
}

# Install/reinstall quota systemd timers
install_quota_services() (
    local script_path
    script_path=$(realpath "$0") || return 1
    [[ $script_path != *$'\n'* && $script_path != *'"'* && $script_path != *'%'* &&
       $script_path != *'\'* && $script_path != *'$'* ]] || return 1
    local _unit_dir="/etc/systemd/system"
    local _tmp
    _tmp=$(mktemp -d) || return 1
    trap 'rm -rf "$_tmp"' EXIT

    cat > "${_tmp}/quota-check.service" <<EOF || return 1
[Unit]
Description=Proxy Quota Check
After=network.target $FW_SERVICE.service
Requires=$FW_SERVICE.service

[Service]
Type=oneshot
ExecStart=/bin/bash "${script_path}" quota-check
NoNewPrivileges=true
PrivateTmp=true
EOF

    cat > "${_tmp}/quota-check.timer" <<EOF || return 1
[Unit]
Description=Proxy Quota Check Timer (every 5 min)

[Timer]
OnBootSec=60
OnUnitActiveSec=300
Persistent=true

[Install]
WantedBy=timers.target
EOF

    cat > "${_tmp}/quota-daily.service" <<EOF || return 1
[Unit]
Description=Proxy Quota Daily Report (21:00)
After=$FW_SERVICE.service
Requires=$FW_SERVICE.service

[Service]
Type=oneshot
ExecStart=/bin/bash "${script_path}" quota-daily
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=${WORK_DIR} -/var/log/proxy-manager.log -$FW_LOCK
EOF

    cat > "${_tmp}/quota-daily.timer" <<EOF || return 1
[Unit]
Description=Proxy Quota Daily Report Timer (21:00)

[Timer]
OnCalendar=*-*-* 21:00:00
RandomizedDelaySec=60
Persistent=true

[Install]
WantedBy=timers.target
EOF

    local _f
    for _f in quota-check.service quota-check.timer quota-daily.service quota-daily.timer; do
        chmod 644 "${_tmp}/${_f}" && mv "${_tmp}/${_f}" "${_unit_dir}/${_f}" || return 1
    done

    systemctl daemon-reload || return 1
    for _f in quota-check.timer quota-daily.timer; do
        if ! systemctl enable --now "$_f" --quiet || ! systemctl is-enabled --quiet "$_f" ||
            ! systemctl is-active --quiet "$_f"; then
            msg_error "$_f 未就绪，配额定时器安装未完成"; return 1
        fi
    done

    rm -f "${QUOTA_DIR}/.timer_disabled" || return 1
    msg_info "配额检测定时器已启动 → quota-check.timer（每5分钟）"
    msg_info "配额日报定时器已启动 → quota-daily.timer（每日 21:00）"
    printf "\n${C_GREEN}安装完成！每5分钟自动检测，21:00 推送日报到 Telegram。${C_RESET}\n"
)

uninstall_quota_services() {
    for unit in quota-check quota-daily; do
        systemctl stop    "${unit}.timer"   2>/dev/null || true
        systemctl disable "${unit}.timer"   2>/dev/null || true
        rm -f "/etc/systemd/system/${unit}.service" \
              "/etc/systemd/system/${unit}.timer"
    done
    systemctl daemon-reload
    touch "${QUOTA_DIR}/.timer_disabled"
    msg_info "配额定时器已卸载"
}

manage_quota_menu() {
    while true; do
        clear
        printf "${C_CYAN}╔══════════════════════════════════════╗${C_RESET}\n"
        printf "${C_CYAN}║       流量配额与到期管理              ║${C_RESET}\n"
        printf "${C_CYAN}╚══════════════════════════════════════╝${C_RESET}\n\n"

        # Show current status table
        quota_init
        local cur_month cur_date
        cur_month=$(TZ="$TZ_DEFAULT" date +%Y-%m)
        cur_date=$(TZ="$TZ_DEFAULT" date +%Y-%m-%d)
        local count=0

        printf " ${C_YELLOW}端口   别名           [───进度───] 占比 已用      /配额        到期             状态${C_RESET}\n"
        printf " \033[2m%s\033[0m\n" "────────────────────────────────────────────────────────────────────────────────────"

        while IFS='|' read -r port alias quota_bytes expiry _bw; do
            [[ "$port" =~ ^[0-9]+$ ]] || continue
            count=$(( count + 1 ))
            _quota_commit_port "$port" "$cur_month"
            read -r _m _ii _io acc_in acc_out paused _r < <(_quota_read_data "$port")
            local total
            total=$(( acc_in + acc_out ))
            local used_h
            used_h=$(_qbytes_human "$total")

            local status_col="${C_GREEN}运行${C_RESET}"
            [[ "$paused" == "1" ]] && status_col="${C_RED}暂停${C_RESET}"

            if [[ "${quota_bytes:-0}" -gt 0 ]]; then
                read -r bar pct < <(_quota_bar "$total" "$quota_bytes")
                local limit_h
                limit_h=$(_qbytes_human "$quota_bytes")
                printf " %-6s %-14s [%s] %3d%% %-10s/%-10s" \
                    "$port" "$alias" "$bar" "$pct" "$used_h" "$limit_h"
            else
                printf " %-6s %-14s %-36s" "$port" "$alias" "已用: ${used_h}（无限制）"
            fi

            if [[ "$expiry" != "-" && -n "$expiry" ]]; then
                local days_left _exp_ts
                _exp_ts=$(TZ="$TZ_DEFAULT" date -d "$expiry" +%s 2>/dev/null || echo 0)
                days_left=$(( ( _exp_ts - $(date +%s) ) / 86400 ))
                printf " 到期%s(%dd)" "$expiry" "$days_left"
            fi
            printf " [%b]\n" "$status_col"
        done < <(grep -v '^[[:space:]]*#' "$QUOTA_CONFIG" 2>/dev/null)

        if [[ $count -eq 0 ]]; then
            printf " ${C_YELLOW}暂无配置端口，请先选择 1 添加${C_RESET}\n"
        fi

        local _timer_st
        if systemctl is-active --quiet quota-check.timer 2>/dev/null; then
            _timer_st="${C_GREEN}运行中${C_RESET}"
        else
            _timer_st="${C_RED}未安装${C_RESET}"
        fi

        printf "\n"
        printf " ${C_GREEN}1.${C_RESET} 添加/修改端口配额设置\n"
        printf " ${C_GREEN}2.${C_RESET} 删除端口配额设置\n"
        printf " ${C_GREEN}3.${C_RESET} 手动暂停端口\n"
        printf " ${C_GREEN}4.${C_RESET} 手动恢复端口\n"
        printf " ${C_GREEN}5.${C_RESET} 立即推送配额日报\n"
        printf " ${C_GREEN}6.${C_RESET} 安装/重装配额定时器  [定时巡检: %b]\n" "$_timer_st"
        printf " ${C_GREEN}7.${C_RESET} 卸载配额定时器\n"
        printf " ${C_GREEN}0.${C_RESET} 返回主菜单\n"
        printf "\n${C_CYAN}请选择 [0-7]: ${C_RESET}"
        read -r q_choice

        printf "\n"
        case $q_choice in
            1) quota_set_port       || true ;;
            2) quota_delete_port    || true ;;
            3) quota_manual_pause   || true ;;
            4) quota_manual_resume  || true ;;
            5) quota_daily_report || true ;;
            6) install_quota_services  || true ;;
            7) uninstall_quota_services || true ;;
            0) return ;;
            *) msg_warn "无效选项" ;;
        esac
        printf "\n${C_GREEN}按任意键继续...${C_RESET}"; read -rsn1
    done
}

# ==============================================================================
# SECTION 10: sing-box 统一代理（SS / SS2022；后续 SOCKS5 / Hysteria2）
# ==============================================================================
# 设计：每节点一个 env 小文件 (/etc/sb-server/ss-端口.env)，sbx_render 据此重建
# /etc/sing-box/config.json。ACL 域名封禁=route reject(仅作用 SS)；CN IP 封禁=
# 分端口 nftables sets(共享周更 timer)。全部按 set -euo pipefail 编写。

# ---- 基础 helper ----
# sing-box 发布包架构名(与 detect_arch 的 aarch64/armv7l 不同，单列)
_sbx_arch() {
    case "$(uname -m)" in
        x86_64 | amd64) echo "amd64" ;;
        aarch64 | arm64) echo "arm64" ;;
        armv7l) echo "armv7" ;;
        *) echo "" ;;
    esac
}

_sbx_ip() {
    if [[ -n "${SERVER_IP:-}" && "$SERVER_IP" != "127.0.0.1" ]]; then
        echo "$SERVER_IP"; return 0
    fi
    curl -fsSL --max-time 8 https://api.ipify.org 2>/dev/null || echo "127.0.0.1"
}


# 列出某协议所有节点端口(升序)
_sbx_ports_of() {
    local f p
    for f in "$SBX_ST"/"$1"-*.env; do
        [[ -e "$f" ]] || continue
        p=$(basename "$f"); p=${p#"$1"-}; echo "${p%.env}"
    done | sort -n
}
_sbx_any()   { _sbx_ports_of "$1" | grep -q .; }
_sbx_count() { _sbx_ports_of "$1" | grep -c . || true; }

# 节点后缀：ss2022(2022方法) / ss(aes-128) / hy2 / socks
_sbx_env_suffix() {
    case "$(basename "$1")" in
        hy2-*)   echo hy2 ;;
        socks-*) echo socks ;;
        ss-*)    local _m; _m=$(grep -oE '^S_METHOD=.*' "$1" 2>/dev/null | cut -d= -f2- || true)
                 [[ "$_m" == "2022-blake3-aes-256-gcm" ]] && echo ss2022 || echo ss ;;
    esac
}

# 节点显示名：优先 国旗_SERVER_NAME(主菜单选项1设置,存 TG_CONF)；否则回落 国旗_末段-后缀[-序号]
_sbx_name_for() {
    local f=$1 ip=$2 name port suffix flag
    name=$(_tg_cfg_get "$TG_CONF" SERVER_NAME)
    flag=$(get_flag_emoji "${SERVER_COUNTRY_CODE:-UN}")
    [[ -n $name ]] || name="${ip##*.}"
    # 已带国旗的名称原样保留；协议+端口后缀避免同机多节点重名。
    [[ $name == [🇦-🇿]* || $name == 🌐* ]] || name="${flag}_${name}"
    port=${f##*/}; port=${port#*-}; port=${port%.env}
    suffix=$(_sbx_env_suffix "$f")
    printf '%s-%s-%s\n' "$name" "$suffix" "$port"
}

# 选未占用端口(避开监听/Snell/Realm 已用端口)
_sbx_pick_port() { get_port_interactive; }

# 运行账户只读自身配置和证书；节点 env 始终仅 root 可读写。
_sbx_ensure_user() {
    local uid
    id "$SBX_USER" >/dev/null 2>&1 ||
        useradd --system --user-group --no-create-home --shell /usr/sbin/nologin "$SBX_USER" || return 1
    uid=$(id -u "$SBX_USER") || return 1
    [[ $uid =~ ^[0-9]+$ && $uid != 0 ]]
}

_sbx_permissions() {
    _sbx_ensure_user || return 1
    [[ ! -L $SBX_ST && ! -L $SBX_ETC ]] || return 1
    mkdir -p "$SBX_ST" "$SBX_ETC" || return 1
    chown "root:$SBX_USER" "$SBX_ST" "$SBX_ETC" && chmod 750 "$SBX_ETC" && chmod 710 "$SBX_ST" || return 1
    local f
    for f in "$SBX_ST"/*.env "$SBX_CONF" "$SBX_ST"/hy2-*.crt "$SBX_ST"/hy2-*.key; do
        [[ ! -L $f ]] || return 1
        [[ -f $f ]] || continue
        if [[ $f == *.env ]]; then
            chown root:root "$f" && chmod 600 "$f" || return 1
        else
            chown "root:$SBX_USER" "$f" && chmod 640 "$f" || return 1
        fi
    done
}

# 安装/显式启停时迁移旧 root 单元；权限与启动失败不会留下坏单元。
_sbx_configure_service() { _state_locked _sbx_configure_service_locked "${1:-apply}"; }
_sbx_configure_service_locked() (
    _sbx_permissions || return 1
    local mode=${1:-apply} unit="/etc/systemd/system/$SBX_SVC.service" tmp active=0 failed=0
    [[ $mode == apply || $mode == start || $mode == restart ]] || return 1
    tmp=$(mktemp -d /etc/systemd/system/.sing-box.XXXXXX) || return 1
    trap 'rm -rf "$tmp"' EXIT
    cat > "$tmp/next" <<EOF || return 1
[Unit]
Description=sing-box server
After=network.target nss-lookup.target $FW_SERVICE.service
Requires=$FW_SERVICE.service
[Service]
User=$SBX_USER
Group=$SBX_USER
ExecStart=$SBX_BIN run -c $SBX_CONF
Restart=on-failure
RestartSec=3
LimitNOFILE=1000000
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
[Install]
WantedBy=multi-user.target
EOF
    if cmp -s "$tmp/next" "$unit"; then
        [[ $mode != apply ]] || return 0
        systemctl "$mode" "$SBX_SVC" || return 1
        sleep 1
        systemctl is-active --quiet "$SBX_SVC"
        return
    fi
    # 实际以新用户检查旧配置，提前发现外部证书路径等权限问题。
    if [[ -s $SBX_CONF ]]; then
        runuser -u "$SBX_USER" -- "$SBX_BIN" check -c "$SBX_CONF" || return 1
    fi
    [[ ! -e $unit ]] || cp -p "$unit" "$tmp/previous" || return 1
    systemctl is-active --quiet "$SBX_SVC" && active=1
    chmod 644 "$tmp/next" && mv -fT "$tmp/next" "$unit" || return 1
    systemctl daemon-reload || failed=1
    if (( failed == 0 )) && { (( active )) || [[ $mode != apply ]]; }; then
        systemctl restart "$SBX_SVC" || failed=1
        sleep 1
        systemctl is-active --quiet "$SBX_SVC" || failed=1
    fi
    if (( failed )); then
        if [[ -f $tmp/previous ]]; then mv -fT "$tmp/previous" "$unit" || return 1
        else rm -f "$unit" || return 1; fi
        systemctl daemon-reload || msg_error "sing-box 旧单元重载失败"
        if (( active )); then systemctl restart "$SBX_SVC" || msg_error "sing-box 旧服务恢复失败"
        else systemctl stop "$SBX_SVC" || true; fi
        msg_error "sing-box 服务降权未成功，已恢复旧单元"; return 1
    fi
)

# ---- 安装 sing-box 核心二进制 ----
sbx_install_core() {
    _fw_ensure || return 1
    if [[ ! -x $SBX_BIN || ${1:-} == force ]]; then
        local arch ver url
        arch=$(_sbx_arch)
        [[ -n $arch ]] || { msg_error "不支持的架构"; return 1; }
        ver=$(get_latest_github_release SagerNet/sing-box) || return 1
        url="https://github.com/SagerNet/sing-box/releases/download/$ver/sing-box-${ver#v}-linux-$arch.tar.gz"
        install_service sing-box "$SBX_USER" "$SBX_BIN" "$SBX_ETC" "$url" tar true || return 1
    fi
    _sbx_configure_service
}

# ---- 重建 config.json 并重启 ----
sbx_render() {
    local tmp previous f ib="" route="" kind port record
    local -a tags=()
    _sbx_permissions || return 1
    tmp=$(mktemp "$SBX_ETC/.config.XXXXXX") || return 1
    chmod 600 "$tmp"
    for f in "$SBX_ST"/ss-*.env "$SBX_ST"/socks-*.env "$SBX_ST"/hy2-*.env; do
        [[ -f $f ]] || continue
        kind=${f##*/}; kind=${kind%%-*}
        case "$kind" in
            ss)
                port=$(_tg_cfg_get "$f" S_PORT)
                _valid_port "$port" || { rm -f "$tmp"; return 1; }
                tags+=("ss-$port")
                record=$(jq -cn --argjson port "$port" --rawfile pw <(printf '%s' "$(_tg_cfg_get "$f" S_PW)") \
                    --arg method "$(_tg_cfg_get "$f" S_METHOD)" \
                    '{type:"shadowsocks",tag:("ss-"+($port|tostring)),listen:"::",listen_port:$port,method:$method,password:$pw}') || return 1 ;;
            socks)
                port=$(_tg_cfg_get "$f" SK_PORT)
                _valid_port "$port" || { rm -f "$tmp"; return 1; }
                record=$(jq -cn --argjson port "$port" --rawfile pw <(printf '%s' "$(_tg_cfg_get "$f" SK_PW)") \
                    --arg user "$(_tg_cfg_get "$f" SK_USER)" \
                    '{type:"socks",tag:("socks-"+($port|tostring)),listen:"::",listen_port:$port,users:[{username:$user,password:$pw}]}') || return 1 ;;
            hy2)
                port=$(_tg_cfg_get "$f" H_PORT)
                _valid_port "$port" || { rm -f "$tmp"; return 1; }
                record=$(jq -cn --argjson port "$port" --rawfile pw <(printf '%s' "$(_tg_cfg_get "$f" H_PW)") \
                    --rawfile obfs <(printf '%s' "$(_tg_cfg_get "$f" H_OBFS)") --argjson up "$(_tg_cfg_get "$f" H_UP)" \
                    --argjson down "$(_tg_cfg_get "$f" H_DOWN)" --arg crt "$(_tg_cfg_get "$f" H_CRT)" \
                    --arg key "$(_tg_cfg_get "$f" H_KEY)" \
                    '{type:"hysteria2",tag:("hy2-"+($port|tostring)),listen:"::",listen_port:$port,up_mbps:$up,down_mbps:$down,obfs:{type:"salamander",password:$obfs},users:[{password:$pw}],tls:{enabled:true,alpn:["h3"],certificate_path:$crt,key_path:$key}}') || return 1 ;;
        esac
        ib+="$record"$'\n'
    done
    if [[ -z $ib ]]; then
        rm -f "$tmp"
        systemctl stop "$SBX_SVC" || return 1
        rm -f "$SBX_CONF"
        return 0
    fi
    if ! jq -s '{log:{level:"warn",timestamp:true},inbounds:.,outbounds:[{type:"direct",tag:"direct"}]}' <<< "$ib" > "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    if [[ ${#tags[@]} -gt 0 && -f "$SBX_ST/acl.enabled" && -s "$SBX_ACL" ]]; then
        route=$(jq -Rn '[inputs | select(test("^[[:space:]]*(#|$)")|not) | gsub("^[[:space:]]+|[[:space:]]+$";"")]' < "$SBX_ACL") || return 1
        record=$(jq --argjson domains "$route" '.route={rules:[{inbound:[.inbounds[]|select(.type=="shadowsocks")|.tag],domain_suffix:$domains,action:"reject"}]}' "$tmp") || return 1
        printf '%s\n' "$record" > "$tmp"
    fi
    if ! "$SBX_BIN" check -c "$tmp"; then
        rm -f "$tmp"; msg_error "sing-box 校验失败，现有配置未替换"; return 1
    fi
    previous=$(mktemp "$SBX_ETC/.previous.XXXXXX") || { rm -f "$tmp"; return 1; }
    [[ ! -f "$SBX_CONF" ]] || cp -p "$SBX_CONF" "$previous" || { rm -f "$tmp" "$previous"; return 1; }
    chown "root:$SBX_USER" "$tmp" && chmod 640 "$tmp" || { rm -f "$tmp" "$previous"; return 1; }
    mv -f "$tmp" "$SBX_CONF" || { rm -f "$tmp" "$previous"; return 1; }
    local failed=0
    systemctl restart "$SBX_SVC" || failed=1
    sleep 1
    systemctl is-active --quiet "$SBX_SVC" || failed=1
    if (( failed )); then
        if [[ -s $previous ]]; then
            mv -f "$previous" "$SBX_CONF"
            systemctl restart "$SBX_SVC" || msg_error "sing-box 旧配置恢复后仍启动失败"
        else
            rm -f "$SBX_CONF" "$previous"
            systemctl stop "$SBX_SVC" || true
        fi
        msg_error "sing-box 新配置未能启动，已回退"; return 1
    fi
    rm -f "$previous"
    systemctl enable "$SBX_SVC" >/dev/null || return 1
    msg_success "sing-box 配置已安全应用"
}

_sbx_mutate() { _state_locked _sbx_mutate_locked "$@"; }
_sbx_mutate_locked() {
    _fw_restore || return 1
    _sbx_permissions || return 1
    local tmp was_running=0 f rc=0
    tmp=$(mktemp -d) || return 1
    tar -cf "$tmp/state.tar" -C "$SBX_ST" . || { rm -rf "$tmp"; return 1; }
    mkdir "$tmp/quota"
    for f in "$QUOTA_CONFIG" "$QUOTA_DATA"; do
        [[ ! -f $f ]] || cp -p "$f" "$tmp/quota/" || { rm -rf "$tmp"; return 1; }
    done
    if [[ -f "$SBX_CONF" ]]; then
        cp -p "$SBX_CONF" "$tmp/config" || { rm -rf "$tmp"; return 1; }
    fi
    { printf 'delete table inet %s\n' "$FW_TABLE"; nft list table inet "$FW_TABLE"; } > "$tmp/firewall" ||
        { rm -rf "$tmp"; return 1; }
    systemctl is-active --quiet "$SBX_SVC" && was_running=1
    "$@" || rc=$?
    if (( rc )); then
        for f in "$SBX_ST"/ss-*.env "$SBX_ST"/socks-*.env "$SBX_ST"/hy2-*.env \
                 "$SBX_ST"/hy2-*.crt "$SBX_ST"/hy2-*.key "$SBX_ST/acl.enabled" "$SBX_ACL"; do
            [[ ! -f $f ]] || rm -f "$f"
        done
        tar -xf "$tmp/state.tar" -C "$SBX_ST" || msg_error "节点状态恢复失败"
        for f in "$QUOTA_CONFIG" "$QUOTA_DATA"; do
            if [[ -f "$tmp/quota/${f##*/}" ]]; then cp -p "$tmp/quota/${f##*/}" "$f"
            else rm -f "$f"; fi
        done
        if [[ -f "$tmp/config" ]]; then cp -p "$tmp/config" "$SBX_CONF"
        else rm -f "$SBX_CONF"; fi
        nft -f "$tmp/firewall" && _fw_persist || msg_error "防火墙状态恢复失败"
        _sbx_permissions || msg_error "sing-box 旧配置权限恢复失败"
        if (( was_running )); then systemctl restart "$SBX_SVC" || msg_error "旧服务恢复失败"
        else systemctl stop "$SBX_SVC" || true; fi
        msg_error "本次节点/ACL 更改失败，已尝试恢复原配置和规则"
    fi
    rm -rf "$tmp"
    return "$rc"
}

# ---- 客户端配置输出 ----
_sbx_show_one() {
    local f="$1" ip nm
    ip=$(_sbx_ip); nm=$(_sbx_name_for "$f" "$ip")
    case "$(basename "$f")" in
        ss-*)
            local S_PORT="" S_PW="" S_METHOD="" u
            S_PORT=$(_tg_cfg_get "$f" S_PORT)
            S_PW=$(_tg_cfg_get "$f" S_PW)
            S_METHOD=$(_tg_cfg_get "$f" S_METHOD)
            u=$(printf '%s:%s' "$S_METHOD" "$S_PW" | base64 -w0 2>/dev/null || true)
            printf "${C_GREEN}ss://%s@%s:%s#%s${C_RESET}\n" "$u" "$ip" "$S_PORT" "$nm"
            ;;
        socks-*)
            local SK_PORT="" SK_USER="" SK_PW="" SK_WL=""
            SK_PORT=$(_tg_cfg_get "$f" SK_PORT)
            SK_USER=$(_tg_cfg_get "$f" SK_USER)
            SK_PW=$(_tg_cfg_get "$f" SK_PW)
            SK_WL=$(_tg_cfg_get "$f" SK_WL)
            printf "${C_GREEN}socks5://%s:%s@%s:%s${C_RESET}" "$SK_USER" "$SK_PW" "$ip" "$SK_PORT"
            # 白名单为空 = 端口全拒绝：节点看着正常却连不上，唯一线索就在这里，必须提示。
            # 已配置则不显示 IP —— 占版面，要看去 sing-box 菜单的 SOCKS5 白名单管理。
            [[ -z "$SK_WL" ]] && printf "   ${C_RED}⚠ 白名单为空，端口全拒绝${C_RESET}"
            printf "\n"
            ;;
        hy2-*)
            local H_PORT="" H_PW="" H_OBFS="" H_SNI=""
            H_PORT=$(_tg_cfg_get "$f" H_PORT)
            H_PW=$(_tg_cfg_get "$f" H_PW)
            H_OBFS=$(_tg_cfg_get "$f" H_OBFS)
            H_SNI=$(_tg_cfg_get "$f" H_SNI)
            printf "${C_GREEN}hysteria2://%s@%s:%s/?sni=%s&obfs=salamander&obfs-password=%s&insecure=1#%s${C_RESET}\n" \
                "$H_PW" "$ip" "$H_PORT" "$H_SNI" "$H_OBFS" "$nm"
            ;;
    esac
}

sbx_show_ss() {
    _sbx_any ss || { msg_warn "未安装 SS 节点"; return 0; }
    local f
    for f in "$SBX_ST"/ss-*.env; do [[ -e "$f" ]] || continue; echo; _sbx_show_one "$f"; done
}

# ---- 安装一个 SS 节点 ----
sbx_install_ss() {
    sbx_install_core || return 1
    local port pw method choice
    read -rp 'SS 方法：1. SS2022（默认） 2. aes-128-gcm: ' choice || return 1
    method=2022-blake3-aes-256-gcm; pw=$(openssl rand -base64 32) || return 1
    if [[ $choice == 2 ]]; then method=aes-128-gcm; pw=$(openssl rand -base64 16) || return 1; fi
    port=$(_sbx_pick_port) || return 1
    _sbx_mutate _sbx_add_node ss "$port" "$method" "$pw" || return 1
    _sbx_show_one "$SBX_ST/ss-$port.env"
}

_sbx_add_node() {
    local kind=$1 port=$2; shift 2
    _check_port_available "$port" || { msg_error "端口已被占用"; return 1; }
    local file="$SBX_ST/$kind-$port.env"
    case "$kind" in
        ss) printf 'S_PORT=%s\nS_METHOD=%s\nS_PW=%s\n' "$port" "$1" "$2" > "$file" || return 1
            open_firewall_port "$port" || return 1 ;;
        socks)
            printf 'SK_PORT=%s\nSK_USER=%s\nSK_PW=%s\nSK_WL="%s"\n' "$port" "$1" "$2" "$3" > "$file" || return 1
            local -a sources=()
            read -ra sources <<< "$3"
            _sbx_socks_fw_apply "$port" "${sources[@]}" || return 1 ;;
        hy2)
            local crt="$SBX_ST/hy2-$port.crt" key="$SBX_ST/hy2-$port.key"
            openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
                -keyout "$key" -out "$crt" -days 3650 -subj /CN=www.bing.com 2>/dev/null || return 1
            chmod 600 "$key" "$crt" || return 1
            printf 'H_PORT=%s\nH_PW=%s\nH_OBFS=%s\nH_UP=%s\nH_DOWN=%s\nH_SNI=www.bing.com\nH_CRT=%s\nH_KEY=%s\n' \
                "$port" "$1" "$2" "$3" "$4" "$crt" "$key" > "$file" || return 1
            _firewall_open_port udp "$port" || return 1 ;;
        *) return 1 ;;
    esac
    chmod 600 "$file" && sbx_render
}

# Node selection is outside the state lock; the actual change is transactional.
_sbx_del_node() { _sbx_del_node_impl "$@"; }
_sbx_del_node_impl() {
    local proto="$1" ip f p i=0 dp n
    local -a ports=()
    ip=$(_sbx_ip)
    _sbx_any "$proto" || { msg_warn "无 $proto 节点"; return 0; }
    echo "选择要删除的 ${proto} 节点:"
    for f in "$SBX_ST"/"$proto"-*.env; do
        [[ -e "$f" ]] || continue
        i=$((i + 1)); p=$(basename "$f"); p=${p#"$proto"-}; p=${p%.env}; ports+=("$p")
        printf "  %d) %s  (端口 %s)\n" "$i" "$(_sbx_name_for "$f" "$ip")" "$p"
    done
    read -rp "序号(回车取消): " n || true
    [[ "$n" =~ ^[0-9]+$ ]] || return 0
    { [[ "$n" -ge 1 && "$n" -le ${#ports[@]} ]]; } || { msg_warn "无效序号"; return 0; }
    dp="${ports[$((n - 1))]}"
    _sbx_mutate _sbx_remove_port "$proto" "$dp" || return 1
    msg_success "已删除 ${proto} 端口 ${dp}"
}

# ---- SS 管理子菜单 ----
_sbx_remove_port() {
    local proto=$1 port=$2
    [[ $proto == ss || $proto == socks || $proto == hy2 ]] && _valid_port "$port" || return 1
    rm -f "$SBX_ST/$proto-$port.env"
    if [[ $proto == hy2 ]]; then rm -f "$SBX_ST/hy2-$port.crt" "$SBX_ST/hy2-$port.key"; fi
    if [[ $proto == socks ]]; then _sbx_socks_fw_clear "$port" || return 1; fi
    _fw_element delete cn_ports "$port" && close_firewall_port "$port" || return 1
    sbx_render && _quota_forget "$port"
}

_sbx_manage_ss() {
    while true; do
        clear
        printf "${C_GREEN}== 管理 SS (共 %s 个) ==${C_RESET}\n" "$(_sbx_count ss)"
        systemctl is-active --quiet "$SBX_SVC" 2>/dev/null && msg_success "sing-box 运行中" || msg_warn "sing-box 未运行"
        printf "   CN封禁(分端口) : %b\n" "$(_sbx_cn_summary)"
        printf "   ACL域名封禁(防泄露): %b\n" "$(_sbx_acl_status)"
        echo " 1) 查看所有节点  2) 新增节点  3) 删除某节点"
        echo " 4) 开关CN封禁  5) 更新CN库  6) 开关ACL  7) 加ACL域名  8) 看ACL列表  0) 返回"
        local c
        read -rp "选择: " c || true
        case "$c" in
            1) sbx_show_ss; pause ;;
            2) sbx_install_ss; pause ;;
            3) _sbx_del_node ss; pause ;;
            4) _sbx_cn_toggle; sleep 1.5 ;;
            5) _sbx_cn_update; sleep 1 ;;
            6) _sbx_acl_toggle; sleep 1 ;;
            7) _sbx_acl_add; sleep 1 ;;
            8) _sbx_acl_view ;;
            0|"") return ;;
            *) msg_warn "无效选项"; sleep 1 ;;
        esac
    done
}

# ==============================================================================
# SOCKS5：sing-box socks inbound（用户密码）+ nftables 双栈源 IP 白名单（强制层）
# 白名单在 socks_acl 链按端口匹配双栈 sets；空白名单=全拒绝。
# ==============================================================================
# 应用某端口的源 IP 白名单（IPv4/IPv6，TCP/UDP）。默认只开放 TCP。
# $1=端口，其余=白名单 CIDR/IP（可空）
_sbx_socks_fw_apply() { _state_locked _sbx_socks_fw_locked "$@"; }
_sbx_socks_fw_locked() {
    local p=$1; shift
    _valid_port "$p" || return 1
    _fw_restore || return 1
    local c family batch="" members4="" members6="" set
    for c in "$@"; do
        validate_ip_cidr "$c" || { msg_error "无效白名单: $c"; return 1; }
        if [[ $c == *:* ]]; then members6+="$c, "; else members4+="$c, "; fi
    done
    for family in 4 6; do
        set="sk_${p}_$family"
        if nft list set inet "$FW_TABLE" "$set" >/dev/null 2>&1; then
            batch+="flush set inet $FW_TABLE $set"$'\n'
        else
            batch+="add set inet $FW_TABLE $set { type ipv${family}_addr; flags interval; auto-merge; }"$'\n'
            c=ip; [[ $family == 6 ]] && c=ip6
            batch+="add rule inet $FW_TABLE socks_acl meta l4proto { tcp, udp } th dport $p $c saddr != @$set drop comment \"socks:$p\""$'\n'
        fi
    done
    [[ -z $members4 ]] || batch+="add element inet $FW_TABLE sk_${p}_4 { ${members4%, } }"$'\n'
    [[ -z $members6 ]] || batch+="add element inet $FW_TABLE sk_${p}_6 { ${members6%, } }"$'\n'
    batch+="add element inet $FW_TABLE tcp_ports { $p }"$'\n'
    printf '%s' "$batch" | _fw_apply
}
# 清除某端口的白名单链
_sbx_socks_fw_clear() { _state_locked _sbx_socks_clear_locked "$@"; }
_sbx_socks_clear_locked() {
    local p=$1 handle family
    _valid_port "$p" || return 1
    _fw_restore || return 1
    {
        while read -r handle; do
            [[ $handle =~ ^[0-9]+$ ]] && printf 'delete rule inet %s socks_acl handle %s\n' "$FW_TABLE" "$handle"
        done < <(nft -j list chain inet "$FW_TABLE" socks_acl |
            jq -r --arg tag "socks:$p" '.nftables[].rule? | select(.comment == $tag) | .handle')
        for family in 4 6; do
            if nft list set inet "$FW_TABLE" "sk_${p}_$family" >/dev/null 2>&1; then
                printf 'delete set inet %s sk_%s_%s\n' "$FW_TABLE" "$p" "$family"
            fi
        done
        if _fw_has_element tcp_ports "$p"; then
            printf 'delete element inet %s tcp_ports { %s }\n' "$FW_TABLE" "$p"
        fi
    } | _fw_apply
}

# ---- 安装一个 SOCKS5 节点 ----
sbx_install_socks() {
    sbx_install_core || return 1
    local port user pw wl cidr answer
    read -rp 'SOCKS5 来源白名单（空格/逗号分隔 IPv4/IPv6/CIDR；留空拒绝所有）: ' wl || return 1
    wl=${wl//,/ }
    for cidr in $wl; do validate_ip_cidr "$cidr" || { msg_error "无效来源地址"; return 1; }; done
    if [[ -z ${wl// /} ]]; then
        read -rp '空白名单会拒绝所有连接，继续？[y/N]: ' answer || return 1
        [[ $answer == y || $answer == Y ]] || return 0
    fi
    port=$(_sbx_pick_port) || return 1
    user="u$(openssl rand -hex 3)"; pw=$(openssl rand -hex 12) || return 1
    _sbx_mutate _sbx_add_node socks "$port" "$user" "$pw" "$wl" || return 1
    _sbx_show_one "$SBX_ST/socks-$port.env"
}

sbx_show_socks() {
    _sbx_any socks || { msg_warn "未安装 SOCKS5 节点"; return 0; }
    local f
    for f in "$SBX_ST"/socks-*.env; do [[ -e "$f" ]] || continue; echo; _sbx_show_one "$f"; done
}

# ---- 修改某 SOCKS5 节点的白名单 ----
_sbx_socks_edit_wl() { _sbx_socks_edit_wl_impl; }
_sbx_socks_edit_wl_impl() {
    _sbx_any socks || { msg_warn "无 SOCKS5 节点"; return 0; }
    local f i=0 p n wl; local -a ports=()
    echo "选择要改白名单的 SOCKS5 节点:"
    for f in "$SBX_ST"/socks-*.env; do
        [[ -e "$f" ]] || continue
        i=$((i + 1)); p=$(basename "$f"); p=${p#socks-}; p=${p%.env}; ports+=("$p")
        local SK_WL=""
        SK_WL=$(_tg_cfg_get "$f" SK_WL)
        printf "  %d) 端口 %s  白名单: %s\n" "$i" "$p" "${SK_WL:-（空,全拒绝）}"
    done
    read -rp "序号(回车取消): " n || true
    [[ "$n" =~ ^[0-9]+$ ]] || return 0
    { [[ "$n" -ge 1 && "$n" -le ${#ports[@]} ]]; } || { msg_warn "无效序号"; return 0; }
    p="${ports[$((n - 1))]}"
    echo "当前白名单将被覆盖。多个用空格/逗号分隔，留空=该端口拒绝所有。"
    read -rp "新白名单: " wl || true
    wl=${wl//,/ }
    local cidr
    for cidr in $wl; do validate_ip_cidr "$cidr" || { msg_error "无效来源地址"; return 1; }; done
    _sbx_mutate _sbx_save_socks_wl "$p" "$wl" || return 1
    msg_success "已更新端口 ${p} 白名单"
}

# ---- SOCKS5 管理子菜单 ----
_sbx_manage_socks() {
    while true; do
        clear
        printf "${C_GREEN}== 管理 SOCKS5 (共 %s 个) ==${C_RESET}\n" "$(_sbx_count socks)"
        systemctl is-active --quiet "$SBX_SVC" 2>/dev/null && msg_success "sing-box 运行中" || msg_warn "sing-box 未运行"
        echo " 1) 查看所有节点  2) 新增节点  3) 删除某节点  4) 改白名单  0) 返回"
        local c
        read -rp "选择: " c || true
        case "$c" in
            1) sbx_show_socks; pause ;;
            2) sbx_install_socks; pause ;;
            3) _sbx_del_node socks; pause ;;
            4) _sbx_socks_edit_wl; pause ;;
            0|"") return ;;
            *) msg_warn "无效选项"; sleep 1 ;;
        esac
    done
}

# ==============================================================================
# Hysteria2：sing-box hysteria2 inbound（自签 EC 证书 + salamander 混淆，无需域名）
# ==============================================================================
# ---- 安装一个 Hysteria2 节点 ----
sbx_install_hy2() {
    sbx_install_core || return 1
    local port pw obfs up down
    read -rp '上行 Mbps [50]: ' up || return 1
    read -rp '下行 Mbps [200]: ' down || return 1
    up=${up:-50}; down=${down:-200}
    [[ $up =~ ^[1-9][0-9]*$ && $down =~ ^[1-9][0-9]*$ ]] || { msg_error "带宽必须为正整数"; return 1; }
    port=$(_sbx_pick_port) || return 1
    pw=$(openssl rand -base64 16); obfs=$(openssl rand -base64 12) || return 1
    _sbx_mutate _sbx_add_node hy2 "$port" "$pw" "$obfs" "$up" "$down" || return 1
    _sbx_show_one "$SBX_ST/hy2-$port.env"
}

sbx_show_hy2() {
    _sbx_any hy2 || { msg_warn "未安装 Hysteria2 节点"; return 0; }
    local f
    for f in "$SBX_ST"/hy2-*.env; do [[ -e "$f" ]] || continue; echo; _sbx_show_one "$f"; done
}

# ---- Hysteria2 管理子菜单 ----
_sbx_manage_hy2() {
    while true; do
        clear
        printf "${C_GREEN}== 管理 Hysteria2 (共 %s 个) ==${C_RESET}\n" "$(_sbx_count hy2)"
        systemctl is-active --quiet "$SBX_SVC" 2>/dev/null && msg_success "sing-box 运行中" || msg_warn "sing-box 未运行"
        echo " 1) 查看所有节点  2) 新增节点  3) 删除某节点  0) 返回"
        local c
        read -rp "选择: " c || true
        case "$c" in
            1) sbx_show_hy2; pause ;;
            2) sbx_install_hy2; pause ;;
            3) _sbx_del_node hy2; pause ;;
            0|"") return ;;
            *) msg_warn "无效选项"; sleep 1 ;;
        esac
    done
}

# ---- 卸载 sing-box（全部协议 + 服务 + 二进制）----
sbx_uninstall() { _state_locked _sbx_uninstall_locked; }
_sbx_uninstall_locked() {
    systemctl disable --now "$SBX_SVC" || return 1
    local _f _p
    for _f in "$SBX_ST"/ss-*.env "$SBX_ST"/socks-*.env "$SBX_ST"/hy2-*.env; do
        [[ -e "$_f" ]] || continue
        _p=$(basename "$_f"); _p=${_p#*-}; _p=${_p%.env}
        if [[ "$(basename "$_f")" == socks-* ]]; then _sbx_socks_fw_clear "$_p" || return 1; fi
        _fw_element delete cn_ports "$_p" && close_firewall_port "$_p" && _quota_forget "$_p" || return 1
    done
    if ! _sbx_cn_any; then systemctl disable --now ss-cn-update.timer >/dev/null 2>&1 || true; fi
    rm -rf "$SBX_ETC" "$SBX_ST" || return 1
    rm -f "$SBX_BIN" "/etc/systemd/system/${SBX_SVC}.service" || return 1
    systemctl daemon-reload
    msg_success "sing-box 已卸载（服务/配置/节点/二进制已清除）。"
}

# ---- sing-box 顶层入口(主菜单 9) ----
sbx_proxy_menu() {
    if [[ ! -x "$SBX_BIN" ]]; then
        sbx_install_core || { pause; return; }
    fi
    while true; do
        clear
        printf "${C_CYAN}=== sing-box 统一代理 ===${C_RESET}\n"
        systemctl is-active --quiet "$SBX_SVC" 2>/dev/null && msg_success "sing-box 运行中" || msg_warn "sing-box 未运行"
        printf "\n"
        printf " ${C_GREEN}1.${C_RESET} SS / SS2022   (%s 个)\n" "$(_sbx_count ss)"
        printf " ${C_GREEN}2.${C_RESET} SOCKS5        (%s 个)\n" "$(_sbx_count socks)"
        printf " ${C_GREEN}3.${C_RESET} Hysteria2     (%s 个)\n" "$(_sbx_count hy2)"
        printf " ${C_PURPLE}--------------------------------${C_RESET}\n"
        printf " ${C_GREEN}4.${C_RESET} 启停 sing-box\n"
        printf " ${C_GREEN}5.${C_RESET} 查看全部节点配置\n"
        printf " ${C_GREEN}0.${C_RESET} 返回主菜单\n"
        local c
        read -rp $'\n选择: ' c || true
        case "$c" in
            1) _sbx_manage_ss ;;
            2) _sbx_manage_socks ;;
            3) _sbx_manage_hy2 ;;
            4)
                local s
                read -rp "1)启动 2)停止 3)重启 : " s || true
                case "$s" in
                    1) _sbx_configure_service start && msg_success "已启动" || msg_error "启动失败" ;;
                    2) systemctl stop "$SBX_SVC"  && msg_success "已停止" || msg_error "停止失败" ;;
                    3) _sbx_configure_service restart && msg_success "已重启" || msg_error "重启失败" ;;
                esac
                pause ;;
            5)
                if _sbx_any ss || _sbx_any socks || _sbx_any hy2; then
                    _sbx_any ss && sbx_show_ss
                    _sbx_any socks && sbx_show_socks
                    _sbx_any hy2 && sbx_show_hy2
                else
                    msg_warn "暂无节点"
                fi
                pause ;;
            0|"") return ;;
            *) msg_warn "无效选项"; sleep 1 ;;
        esac
    done
}

# ==============================================================================
# ACL 域名封禁（route reject，仅作用于 SS 入站）—— 替换旧 .acl 版
# ==============================================================================
_sbx_acl_status() {
    if [[ -f "$SBX_ST/acl.enabled" ]]; then
        printf "${C_GREEN}已开启${C_RESET}"
    else
        printf "${C_YELLOW}已关闭${C_RESET}"
    fi
}

_sbx_acl_defaults() {
    cat <<'EOF'
ip138.com
whoer.net
ipinfo.io
ifconfig.me
ifconfig.co
ip-api.com
ipip.net
myip.com
myip.la
ip.sb
ipleak.net
browserleaks.com
dnsleak.com
showmyip.com
whatismyip.com
ping0.cc
ipaddress.com
EOF
}

_sbx_acl_ensure() {
    if [[ ! -f "$SBX_ACL" ]]; then
        mkdir -p "$SBX_ST" 2>/dev/null || true
        _sbx_acl_defaults > "$SBX_ACL"
        chmod 600 "$SBX_ACL"
    fi
}

_sbx_acl_toggle() { _sbx_mutate _sbx_acl_toggle_impl "$@"; }
_sbx_acl_toggle_impl() {
    if ! _sbx_any ss; then msg_error "未安装 sing-box SS 入站，域名封禁仅作用于 SS。"; return 0; fi
    _sbx_acl_ensure
    if [[ -f "$SBX_ST/acl.enabled" ]]; then
        rm -f "$SBX_ST/acl.enabled"; msg_success "已关闭防检测功能（域名封禁）。"
    else
        : > "$SBX_ST/acl.enabled"; msg_success "已开启防检测功能（域名封禁）。"
    fi
    sbx_render || return 1
}

_sbx_acl_add() { _sbx_acl_add_impl; }
_sbx_acl_add_impl() {
    printf "${C_CYAN}请输入要屏蔽的域名 (例如 whoer.net；匹配该域名及其子域): ${C_RESET}"
    local entry
    read -r entry || true
    if [[ -z "${entry:-}" ]]; then msg_error "输入不能为空。"; return 0; fi
    [[ $entry =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || { msg_error "无效域名"; return 1; }
    _sbx_mutate _sbx_save_acl "$entry"
}

_quota_save_port() {
    _quota_write_config "$@" && quota_add_counting_rules "$1"
}

_sbx_save_socks_wl() {
    local port=$1 wl=$2 user pw file="$SBX_ST/socks-$1.env"
    [[ -f $file ]] || return 1
    user=$(_tg_cfg_get "$file" SK_USER); pw=$(_tg_cfg_get "$file" SK_PW)
    local -a sources=()
    read -ra sources <<< "$wl"
    _sbx_socks_fw_apply "$port" "${sources[@]}" || return 1
    printf 'SK_PORT=%s\nSK_USER=%s\nSK_PW=%s\nSK_WL="%s"\n' "$port" "$user" "$pw" "$wl" > "$file" &&
        chmod 600 "$file"
}

_sbx_save_acl() {
    local entry=$1
    _sbx_acl_ensure || return 1
    grep -qxF "$entry" "$SBX_ACL" && return 0
    printf '%s\n' "$entry" >> "$SBX_ACL" || return 1
    if [[ -f "$SBX_ST/acl.enabled" ]]; then sbx_render; fi
}

_sbx_acl_view() {
    _sbx_acl_ensure
    echo "=== 当前屏蔽域名列表 ==="
    cat "$SBX_ACL"
    echo "===================="
    printf "${C_CYAN}按任意键返回...${C_RESET}"
    read -rsn1 || true
}

# ==============================================================================
# CN IP 封禁（分端口 nftables sets；周更 timer 为内联 ExecStart，无需子命令）
# ==============================================================================
_sbx_cn_port_on() { _valid_port "$1" && _fw_has_element cn_ports "$1"; }
_sbx_cn_blocked() { nft -j list set inet "$FW_TABLE" cn_ports 2>/dev/null | jq -r '.nftables[].set?.elem[]?' || true; }
_sbx_cn_any() { [[ -n "$(_sbx_cn_blocked)" ]]; }
_sbx_cn_save() { _state_locked _fw_persist; }
_sbx_cn_enable() {
    _valid_port "$1" || return 1
    _fw_ensure || return 1
    if [[ $(nft -j list set inet "$FW_TABLE" cn4 | jq '[.nftables[].set?.elem[]?] | length') == 0 ]]; then
        _sbx_cn_update || return 1
    fi
    _fw_element add cn_ports "$1" && _sbx_cn_timer
}
_sbx_cn_disable() {
    _fw_element delete cn_ports "$1" || return 1
    if ! _sbx_cn_any; then
        systemctl disable --now ss-cn-update.timer || return 1
    fi
}
_sbx_cn_summary() {
    local f p sfx out=""
    for f in "$SBX_ST"/ss-*.env; do
        [[ -e "$f" ]] || continue
        p=$(basename "$f"); p=${p#ss-}; p=${p%.env}; sfx=$(_sbx_env_suffix "$f")
        if _sbx_cn_port_on "$p"; then out+="${C_GREEN}${sfx}:${p}开${C_RESET} "; else out+="${C_YELLOW}${sfx}:${p}关${C_RESET} "; fi
    done
    [[ -z "$out" ]] && out="${C_YELLOW}无SS节点${C_RESET}"
    printf '%b' "$out"
}

_sbx_cn_toggle() {
    _sbx_any ss || { msg_error "未安装 sing-box SS 入站，无法应用 CN 封禁。"; return 0; }
    local ip f p i=0 nm n tp
    local -a ports=()
    ip=$(_sbx_ip)
    echo "SS 节点 CN封禁状态(开=屏蔽中国大陆源IP直连该端口):"
    for f in "$SBX_ST"/ss-*.env; do
        [[ -e "$f" ]] || continue
        p=$(basename "$f"); p=${p#ss-}; p=${p%.env}
        i=$((i + 1)); ports+=("$p"); nm=$(_sbx_name_for "$f" "$ip")
        if _sbx_cn_port_on "$p"; then printf "  %d) %-22s 端口 %-6s ${C_GREEN}[已开·屏蔽国内]${C_RESET}\n" "$i" "$nm" "$p"
        else printf "  %d) %-22s 端口 %-6s ${C_YELLOW}[已关·国内可连]${C_RESET}\n" "$i" "$nm" "$p"; fi
    done
    read -rp "选要【切换】的节点序号(回车取消): " n || true
    [[ "$n" =~ ^[0-9]+$ ]] || return 0
    { [[ "$n" -ge 1 && "$n" -le ${#ports[@]} ]]; } || { msg_error "无效序号"; return 0; }
    tp="${ports[$((n - 1))]}"
    if _sbx_cn_port_on "$tp"; then
        _sbx_cn_disable "$tp"; msg_success "端口 ${tp}: 已【关闭】CN封禁(国内现可直连)"
    else
        _sbx_cn_enable "$tp" || return 0; msg_success "端口 ${tp}: 已【开启】CN封禁(已屏蔽国内源IP)"
    fi
    _sbx_cn_save
}

_sbx_cn_update() {
    _fw_ensure || return 1
    local tmp family list batch=""
    tmp=$(mktemp -d) || return 1
    for family in 4 6; do
        list=china; [[ $family == 6 ]] && list=china6
        if ! curl -fSL --connect-timeout 10 --max-time 90 --retry 2 \
            "https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/$list.txt" -o "$tmp/$family" ||
            [[ ! -s "$tmp/$family" ]] ||
            ! awk 'NF && $0 !~ /^[0-9a-fA-F:.]+\/[0-9]+$/ {bad=1} END {exit bad}' "$tmp/$family"; then
            rm -rf "$tmp"; msg_error "CN 地址库下载/格式校验失败，保留现有规则"; return 1
        fi
        batch+="flush set inet $FW_TABLE cn$family"$'\n'
        batch+="add element inet $FW_TABLE cn$family { $(paste -sd, "$tmp/$family") }"$'\n'
    done
    rm -rf "$tmp"
    printf '%s' "$batch" | _fw_apply || return 1
    msg_success "IPv4/IPv6 CN 地址库已原子更新并保存"
}

_sbx_cn_timer() {
    local script; script=$(realpath "$0")
    cat > /etc/systemd/system/ss-cn-update.service <<EOF
[Unit]
Description=Update native nftables CN IPv4/IPv6 sets
After=network-online.target $FW_SERVICE.service
Wants=network-online.target
Requires=$FW_SERVICE.service
[Service]
Type=oneshot
ExecStart=/bin/bash "$script" cn-update
TimeoutStartSec=5min
EOF
    cat > /etc/systemd/system/ss-cn-update.timer <<'EOF'
[Unit]
Description=Weekly CN address update
[Timer]
OnCalendar=weekly
Persistent=true
RandomizedDelaySec=3600
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload && systemctl enable --now ss-cn-update.timer
}



# ==============================================================================
# SECTION 9: Cloudflare DDNS 模块（来自 DDNS.sh，已适配统一框架）
# ==============================================================================
# 说明：
#   - Cloudflare 专属配置存于 DDNS_CONFIG_FILE，安全 grep 解析（不 source）。
#   - Telegram 通知复用统一基础设施（send_telegram + TG_CONF，菜单选项 3 配置），
#     不再单独保存 Token；机器标识取自 get_node_id（SERVER_NAME / 缓存）。
#   - 全部函数按 set -euo pipefail 编写；systemd 通过子命令 `ddns-run` 调用。

readonly DDNS_STATE_DIR="/var/lib/cf-ddns"
readonly DDNS_CONFIG_FILE="/etc/cf-ddns.conf"
readonly DDNS_LOG_FILE="${DDNS_STATE_DIR}/cf-ddns.log"
readonly DDNS_SOURCE_FILE="${DDNS_STATE_DIR}/last_source.txt"
readonly DDNS_SERVICE_NAME="cf-ddns"
readonly DDNS_SERVICE_FILE="/etc/systemd/system/cf-ddns.service"
readonly DDNS_TIMER_FILE="/etc/systemd/system/cf-ddns.timer"
readonly DDNS_LOG_MAX_LINES=1000
readonly DDNS_LOG_CHECK_INTERVAL=86400

# Cloudflare 配置（由 ddns_load_config 填充）
DDNS_AUTH_TOKEN=""
DDNS_ZONE_NAME=""
DDNS_RECORD_NAME=""
DDNS_INTERVAL_SEC="10"
DDNS_HEALTH_HOUR="20"

ddns_load_config() {
    DDNS_AUTH_TOKEN=""; DDNS_ZONE_NAME=""; DDNS_RECORD_NAME=""
    DDNS_INTERVAL_SEC="10"; DDNS_HEALTH_HOUR="20"
    [[ -f "$DDNS_CONFIG_FILE" ]] || return 0
    local _k _v
    while IFS='=' read -r _k _v; do
        _v="${_v%\"}"; _v="${_v#\"}"   # 去掉可能的成对引号
        case "$_k" in
            auth_token)         DDNS_AUTH_TOKEN="$_v" ;;
            zone_name)          DDNS_ZONE_NAME="$_v" ;;
            record_name)        DDNS_RECORD_NAME="$_v" ;;
            check_interval_sec) [[ "$_v" =~ ^[0-9]+$ ]] && DDNS_INTERVAL_SEC="$_v" ;;
            health_check_hour)  [[ "$_v" =~ ^[0-9]+$ ]] && DDNS_HEALTH_HOUR="$_v" ;;
        esac
    done < "$DDNS_CONFIG_FILE"
    return 0
}

ddns_save_config() (
    # 同目录原子替换同时收紧旧文件权限；任何一步失败均保留旧配置。
    local tmp value
    for value in "$DDNS_AUTH_TOKEN" "$DDNS_ZONE_NAME" "$DDNS_RECORD_NAME" "$DDNS_INTERVAL_SEC" "$DDNS_HEALTH_HOUR"; do
        [[ $value != *$'\n'* && $value != *$'\r'* && $value != *'"'* ]] || return 1
    done
    umask 177
    tmp=$(mktemp "$(dirname "$DDNS_CONFIG_FILE")/.cf-ddns.XXXXXX") || return 1
    trap 'rm -f "$tmp"' EXIT
    cat > "$tmp" <<EOF || return 1
auth_token="$DDNS_AUTH_TOKEN"
zone_name="$DDNS_ZONE_NAME"
record_name="$DDNS_RECORD_NAME"
check_interval_sec="$DDNS_INTERVAL_SEC"
health_check_hour="$DDNS_HEALTH_HOUR"
EOF
    chmod 600 "$tmp" && mv -fT "$tmp" "$DDNS_CONFIG_FILE"
)

ddns_config_complete() {
    [[ -n "$DDNS_AUTH_TOKEN" && -n "$DDNS_ZONE_NAME" && -n "$DDNS_RECORD_NAME" ]]
}

# 载入 DDNS 通知频道，供 send_telegram 使用（无配置则静默不推送）
ddns_load_tg() {
    _tg_resolve_channel ddns
    return 0
}

ddns_ensure_state_dir() {
    mkdir -p "$DDNS_STATE_DIR" 2>/dev/null || { msg_error "无法创建状态目录 $DDNS_STATE_DIR（需 root 权限）"; return 1; }
    chmod 700 "$DDNS_STATE_DIR" 2>/dev/null || true
    return 0
}

ddns_log() {
    local _m; _m="$(date '+%Y-%m-%d %H:%M:%S') $1"
    if [[ -t 1 ]]; then
        echo -e "$_m" | tee -a "$DDNS_LOG_FILE"
    else
        echo -e "$_m" >> "$DDNS_LOG_FILE"
    fi
}

# HTML 转义：CF 接口返回/日志可能含 < > &，HTML 模式下不转义会导致整条消息发不出
_html_escape() {
    local s="$1"
    # 用 \& 转义：bash 5.2+ 默认开启 patsub_replacement，替换串中的 & 会被当作匹配文本
    s="${s//&/\&amp;}"; s="${s//</\&lt;}"; s="${s//>/\&gt;}"
    printf '%s' "$s"
}

ddns_rotate_logs() {
    local _marker="$DDNS_STATE_DIR/last_rotate_time" _now _last=0 _val
    _now=$(date +%s)
    if [[ -f "$_marker" ]]; then
        _val=$(cat "$_marker" 2>/dev/null || true)
        [[ "$_val" =~ ^[0-9]+$ ]] && _last="$_val"
    fi
    if (( _now - _last > DDNS_LOG_CHECK_INTERVAL )); then
        if [[ -f "$DDNS_LOG_FILE" ]]; then
            local _lines; _lines=$(wc -l < "$DDNS_LOG_FILE" 2>/dev/null || echo 0)
            if (( _lines > DDNS_LOG_MAX_LINES )); then
                local _tmp; _tmp=$(mktemp) || return 0
                tail -n "$DDNS_LOG_MAX_LINES" "$DDNS_LOG_FILE" > "$_tmp"
                mv "$_tmp" "$DDNS_LOG_FILE"
                echo "$(date '+%Y-%m-%d %H:%M:%S') ✂️ [自动清理] 日志已修剪，保留最近 $DDNS_LOG_MAX_LINES 条。" >> "$DDNS_LOG_FILE"
            fi
        fi
        echo "$_now" > "$_marker"
    fi
    return 0
}

# 获取公网 IPv4（多源兜底，快的排前面）
ddns_get_ip() {
    local ip url
    for url in https://api.ipify.org https://ipv4.icanhazip.com https://checkip.amazonaws.com; do
        ip=$(curl -4 -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]') || continue
        if [[ $ip == *.* && $ip != */* && $ip != *:* ]] && validate_ip_cidr "$ip"; then
            printf '%s\n' "$url" > "$DDNS_SOURCE_FILE"
            printf '%s\n' "$ip"; return 0
        fi
    done
    return 1
}

# 每种通知只保留一条最新待发消息；失败后至少间隔 5 分钟再尝试。
_ddns_queue_notification() {
    local kind=$1 message=$2 file tmp next=0
    [[ $kind == change || $kind == health || $kind == error ]] || return 1
    if [[ -z ${TG_BOT_TOKEN:-} || -z ${TG_CHAT_ID:-} ]]; then
        ddns_log "ℹ️ 未配置 Telegram，跳过通知。"; return 0
    fi
    file="$DDNS_STATE_DIR/notify-$kind.json"
    if [[ -f $file ]]; then next=$(jq -er '.next_attempt | numbers' "$file") || return 1; fi
    tmp=$(mktemp "$DDNS_STATE_DIR/.notify.XXXXXX") || return 1
    if ! jq -cn --arg record "$DDNS_RECORD_NAME" --arg day "$(TZ="$TZ_DEFAULT" date +%Y%m%d)" \
        --argjson next "$next" --rawfile message <(printf '%s' "$message") \
        '{record:$record,day:$day,next_attempt:$next,message:$message}' > "$tmp" ||
        ! chmod 600 "$tmp" || ! mv -fT "$tmp" "$file"; then
        rm -f "$tmp"; return 1
    fi
}

_ddns_flush_notifications() {
    local kind file now next day record message tmp
    for kind in change health error; do
        file="$DDNS_STATE_DIR/notify-$kind.json"
        [[ -s $file ]] || continue
        record=$(jq -er '.record | strings' "$file") || return 1
        day=$(jq -er '.day | select(test("^[0-9]{8}$"))' "$file") || return 1
        # 换域名后不投递旧记录通知，过期健康提醒也不补发。
        if [[ $record != "$DDNS_RECORD_NAME" || ( $kind == health && $day != "$(TZ="$TZ_DEFAULT" date +%Y%m%d)" ) ]]; then
            rm -f "$file" || return 1; continue
        fi
        [[ -n ${TG_BOT_TOKEN:-} && -n ${TG_CHAT_ID:-} ]] || continue
        now=$(date +%s)
        next=$(jq -er '.next_attempt | numbers' "$file") || return 1
        (( now >= next || next > now + 300 )) || continue
        message=$(jq -er '.message | strings' "$file") || return 1
        # 先写下次尝试时间，发送进程中断也不会在每 10 秒巡检时刷群。
        tmp=$(mktemp "$DDNS_STATE_DIR/.notify.XXXXXX") || return 1
        if ! jq --argjson next "$((now + 300))" '.next_attempt=$next' "$file" > "$tmp" ||
            ! chmod 600 "$tmp" || ! mv -fT "$tmp" "$file"; then
            rm -f "$tmp"; return 1
        fi
        if send_telegram "$message"; then
            case $kind in
                error) printf '%s\n' "$now" > "$DDNS_STATE_DIR/last_error_time" || return 1 ;;
                health) touch "$DDNS_STATE_DIR/health_$day.tag" || return 1 ;;
            esac
            rm -f "$file" || return 1
            ddns_log "📨 Telegram 通知已发送（$kind）。"
        else
            ddns_log "⚠️ Telegram 通知发送失败（$kind），已保留，5 分钟后重试。"
        fi
    done
}

_ddns_maybe_health() {
    local interactive=$1 ip=$2 hour day
    [[ $interactive == false ]] || return 0
    hour=$(TZ="$TZ_DEFAULT" date +%H); day=$(TZ="$TZ_DEFAULT" date +%Y%m%d)
    if (( 10#$hour == 10#$DDNS_HEALTH_HOUR )) &&
        [[ ! -f "$DDNS_STATE_DIR/health_$day.tag" && ! -f "$DDNS_STATE_DIR/notify-health.json" ]]; then
        ddns_notify_health "$ip" || ddns_log "⚠️ 健康通知保存失败，将在下次巡检重试。"
    fi
    return 0
}

ddns_notify_change() {
    local _old="$1" _new="$2"
    local _title="📢 <b>DDNS IP 变更通知</b>"
    if [[ "$_old" == "FirstRun" ]]; then
        _title="🎉 <b>DDNS 首次配置成功</b>"; _old="无 (首次安装)"
    fi
    local _src="未知"; [[ -f "$DDNS_SOURCE_FILE" ]] && _src=$(cat "$DDNS_SOURCE_FILE" 2>/dev/null || echo "未知")
    local _node; _node=$(get_node_id)
    local _msg
    _msg="${_title}
👤 主机: ${_node}
🌍 域名: <code>${DDNS_RECORD_NAME}</code>
📡 来源: <code>${_src}</code>
🔴 旧 IP: <code>${_old}</code>
🟢 新 IP: <code>${_new}</code>
🕒 时间: $(date '+%Y-%m-%d %H:%M:%S')"
    _ddns_queue_notification change "$_msg"
}

ddns_notify_health() {
    local _ip="$1"
    local _src="未知"; [[ -f "$DDNS_SOURCE_FILE" ]] && _src=$(cat "$DDNS_SOURCE_FILE" 2>/dev/null || echo "未知")
    local _logs="暂无日志"
    [[ -f "$DDNS_LOG_FILE" ]] && _logs=$(_html_escape "$(tail -n 5 "$DDNS_LOG_FILE" 2>/dev/null || true)")
    local _node; _node=$(get_node_id)
    local _msg
    _msg="🟢 <b>DDNS 每日健康检查</b>
👤 主机: ${_node}
✅ 状态: 运行正常
🌍 域名: <code>${DDNS_RECORD_NAME}</code>
📡 来源: <code>${_src}</code>
🔵 当前IP: <code>${_ip}</code>
🕒 时间: $(date '+%Y-%m-%d %H:%M:%S')

📜 <b>近期日志:</b>
<pre>${_logs}</pre>"
    _ddns_queue_notification health "$_msg"
}

# 异常告警（30 分钟冷却，避免单次抖动刷屏）
ddns_notify_error() {
    local _err="$1" _now _last=0 _val
    local _f="$DDNS_STATE_DIR/last_error_time"
    _now=$(date +%s)
    if [[ -f "$_f" ]]; then
        _val=$(cat "$_f" 2>/dev/null || true)
        [[ "$_val" =~ ^[0-9]+$ ]] && _last="$_val"
    fi
    if (( _now - _last > 1800 )); then
        local _node; _node=$(get_node_id)
        local _msg
        _msg="❌ <b>DDNS 运行异常告警</b>
👤 主机: ${_node}
🌍 域名: <code>${DDNS_RECORD_NAME}</code>
⚠️ 错误: $(_html_escape "$_err")
🕒 时间: $(date '+%Y-%m-%d %H:%M:%S')"
        _ddns_queue_notification error "$_msg" || return 1
    else
        ddns_log "⚠️ [异常告警] 错误已记录，跳过通知 (30分钟冷却中)。"
    fi
    return 0
}

# 菜单与 timer 共用锁，避免并发 DNS 更新、重复通知与状态文件覆盖。
# 先完成 DNS 工作，再尝试通知；Telegram 故障不改变 DNS 更新结果。
ddns_run_check() (
    local rc=0
    flock -n 8 || { ddns_log "ℹ️ 已有 DDNS 检测运行，跳过本次。"; return 0; }
    _ddns_run_check "$@" || rc=$?
    _ddns_flush_notifications || ddns_log "⚠️ 通知状态处理失败，保留待发记录。"
    return "$rc"
) 8>"$DDNS_STATE_DIR/check.lock"

# 核心检测：$1 = true(交互)/false(systemd)
_ddns_run_check() {
    local _interactive="$1"
    ddns_rotate_logs

    local _ip=""
    _ip=$(ddns_get_ip || true)

    # 连续失败计数：单次抖动不告警，连续达阈值才推送
    local _fail_file="$DDNS_STATE_DIR/fail_count" _threshold=3
    if [[ -z "$_ip" ]]; then
        local _fc=0
        [[ -f "$_fail_file" ]] && { read -r _fc < "$_fail_file" || true; }
        [[ "$_fc" =~ ^[0-9]+$ ]] || _fc=0
        _fc=$((_fc + 1))
        echo "$_fc" > "$_fail_file"
        local _err="无法获取本机公网 IP，请检查网络连接。"
        ddns_log "❌ 错误：$_err (连续失败 ${_fc}/${_threshold})"
        if (( _fc >= _threshold )); then ddns_notify_error "$_err (已连续失败 ${_fc} 次)" || true; fi
        [[ "$_interactive" == "true" ]] && pause
        return 1
    fi
    [[ -f "$_fail_file" ]] && rm -f "$_fail_file"

    local _cache
    _cache="$DDNS_STATE_DIR/$(printf '%s' "$DDNS_RECORD_NAME" | md5sum | awk '{print $1}').cache"
    local _c_zone="" _c_record="" _c_ip="" _last_check=0 _force_interval=86400
    # 安全解析缓存：逐行 key=value，不 source，避免任意代码以 root 执行
    if [[ -f "$_cache" ]]; then
        local _k _v
        while IFS='=' read -r _k _v; do
            case "$_k" in
                cached_zone_id)   _c_zone="$_v" ;;
                cached_record_id) _c_record="$_v" ;;
                cached_ip)        _c_ip="$_v" ;;
                last_check_time)  [[ "$_v" =~ ^[0-9]+$ ]] && _last_check="$_v" ;;
            esac
        done < "$_cache"
    fi

    local _now; _now=$(date +%s)
    if [[ "$_ip" == "$_c_ip" ]] && (( _now - _last_check < _force_interval )); then
        ddns_log "🔍 [巡检] IP 无变化: $_ip"
        _ddns_maybe_health "$_interactive" "$_ip"
        [[ "$_interactive" == "true" ]] && pause
        return 0
    fi
    ddns_log "🔍 [状态变化] Old: ${_c_ip:-None} -> New: $_ip"

    local _zone_id="$_c_zone"
    if [[ -z "$_zone_id" || ${#_zone_id} -le 10 ]]; then
        _zone_id=$(_cf_curl "$DDNS_AUTH_TOKEN" -fsS --connect-timeout 5 --max-time 20 -X GET "https://api.cloudflare.com/client/v4/zones?name=${DDNS_ZONE_NAME}&status=active" \
            -H "Content-Type: application/json" 2>/dev/null \
            | jq -r '.result[0].id // empty' 2>/dev/null || true)
        if [[ -z "$_zone_id" || "$_zone_id" == "null" ]]; then
            local _err="无法获取 Zone ID。请检查域名配置或 Token 权限。"
            ddns_log "❌ 错误：$_err"; ddns_notify_error "$_err" || true
            [[ "$_interactive" == "true" ]] && pause
            return 1
        fi
    fi

    local _record_id="$_c_record"
    if [[ -z "$_record_id" || ${#_record_id} -le 10 ]]; then
        _record_id=$(_cf_curl "$DDNS_AUTH_TOKEN" -fsS --connect-timeout 5 --max-time 20 -X GET "https://api.cloudflare.com/client/v4/zones/${_zone_id}/dns_records?type=A&name=${DDNS_RECORD_NAME}" \
            -H "Content-Type: application/json" 2>/dev/null \
            | jq -r '.result[0].id // empty' 2>/dev/null || true)
        if [[ -z "$_record_id" || "$_record_id" == "null" ]]; then
            local _err="无法获取 Record ID。请确保 Cloudflare 上已存在该 DNS 记录。"
            ddns_log "❌ 错误：$_err"; ddns_notify_error "$_err" || true
            [[ "$_interactive" == "true" ]] && pause
            return 1
        fi
    fi

    local _resp
    _resp=$(_cf_curl "$DDNS_AUTH_TOKEN" -fsS --connect-timeout 5 --max-time 20 -X PUT "https://api.cloudflare.com/client/v4/zones/${_zone_id}/dns_records/${_record_id}" \
        -H "Content-Type: application/json" \
        --data "{\"type\":\"A\",\"name\":\"${DDNS_RECORD_NAME}\",\"content\":\"${_ip}\",\"ttl\":60,\"proxied\":false}" 2>/dev/null || true)

    if printf '%s' "$_resp" | jq -e '.success' >/dev/null 2>&1; then
        ddns_log "🎉 DDNS 更新成功: $_ip"
        if [[ "$_ip" != "$_c_ip" ]]; then
            local _old_display="${_c_ip:-FirstRun}"
            ddns_notify_change "$_old_display" "$_ip" || ddns_log "⚠️ IP 变更通知保存失败。"
        fi
        {
            echo "cached_zone_id=$_zone_id"
            echo "cached_record_id=$_record_id"
            echo "cached_ip=$_ip"
            echo "last_check_time=$(date +%s)"
        } > "$_cache" || return 1
        _ddns_maybe_health "$_interactive" "$_ip"
    else
        ddns_log "❌ 更新失败！${_resp:0:200}"
        ddns_notify_error "更新请求失败，Cloudflare 返回: ${_resp:0:100}..." || true
        # 保留 cached_ip（避免下次成功误报"首次配置"），仅清空可能失效的 ID 以便重取
        {
            echo "cached_zone_id="
            echo "cached_record_id="
            echo "cached_ip=$_c_ip"
            echo "last_check_time=$_last_check"
        } > "$_cache"
        return 1
    fi
    [[ "$_interactive" == "true" ]] && pause
    return 0
}

ddns_install_systemd() {
    local _self; _self=$(realpath "$0")
    cat > "$DDNS_SERVICE_FILE" <<EOF
[Unit]
Description=Cloudflare DDNS Updater
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $_self ddns-run
StandardOutput=append:$DDNS_LOG_FILE
StandardError=append:$DDNS_LOG_FILE
EOF
    cat > "$DDNS_TIMER_FILE" <<EOF
[Unit]
Description=Cloudflare DDNS Updater Timer

[Timer]
OnBootSec=10s
OnUnitActiveSec=${DDNS_INTERVAL_SEC}s
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable "${DDNS_SERVICE_NAME}.timer" 2>/dev/null || true
    if systemctl restart "${DDNS_SERVICE_NAME}.timer"; then
        msg_success "systemd timer 已启动 (每 ${DDNS_INTERVAL_SEC} 秒检测一次)"
    else
        msg_error "启动 systemd timer 失败，请检查: journalctl -u ${DDNS_SERVICE_NAME}.timer"
        return 1
    fi
}

ddns_stop_service() {
    systemctl disable --now "${DDNS_SERVICE_NAME}.timer" 2>/dev/null || true
    msg_success "systemd timer 已停止并禁用。"
}

ddns_uninstall() {
    systemctl disable --now "${DDNS_SERVICE_NAME}.timer"   2>/dev/null || true
    systemctl disable --now "${DDNS_SERVICE_NAME}.service" 2>/dev/null || true
    rm -f "$DDNS_SERVICE_FILE" "$DDNS_TIMER_FILE"
    systemctl daemon-reload
    rm -f "$DDNS_CONFIG_FILE"
    rm -rf "$DDNS_STATE_DIR"
    msg_success "DDNS 服务、配置、日志与缓存已全部清除。"
}

ddns_service_status() {
    if systemctl is-active --quiet "${DDNS_SERVICE_NAME}.timer" 2>/dev/null; then
        printf "${C_GREEN}运行中${C_RESET} (每 %ss)" "$DDNS_INTERVAL_SEC"
    else
        printf "${C_RED}未运行${C_RESET}"
    fi
}

ddns_prompt() {
    local _var="$1" _text="$2" _cur="$3" _in
    if [[ -n "$_cur" ]]; then
        read -rp "   $_text [当前: $_cur]: " _in || true
        printf -v "$_var" '%s' "${_in:-$_cur}"
    else
        read -rp "   $_text: " _in || true
        printf -v "$_var" '%s' "$_in"
    fi
}

# 粘贴式快速配置：3 行(子域名 / 主域名 / CF Token，顺序随意)自动识别 + 确认。
# 间隔固定 10s、健康推送固定每日 20 点。成功写入返回 0；放弃返回 1（调用方可回落手动）。
ddns_paste_setup() {
    local _l _tok _zone _sub _rec _blank _cf _zid _d1 _d2
    local -a _lines
    while :; do
        _tok=""; _zone=""; _sub=""; _rec=""
        printf "  ${C_CYAN}📋 粘贴 3 行（顺序随意，自动识别）：${C_RESET}\n"
        printf "     • 子域名        （如 jp1）\n"
        printf "     • 主域名        （如 example.com）\n"
        printf "     • CF API Token  （权限：该 zone 的 DNS→Edit）\n"
        printf "  ${C_YELLOW}支持 # 注释与空行；贴完连按两次回车结束；输入 q 放弃${C_RESET}\n>>> "
        _lines=(); _blank=0
        while [[ ${#_lines[@]} -lt 3 ]]; do
            read -r _l < /dev/tty || break
            _l="${_l#"${_l%%[![:space:]]*}"}"; _l="${_l%"${_l##*[![:space:]]}"}"
            if [[ -z "$_l" ]]; then
                [[ ${#_lines[@]} -ge 1 ]] && { _blank=$((_blank + 1)); [[ $_blank -ge 2 ]] && break; }
                continue
            fi
            _blank=0
            [[ "$_l" =~ ^# ]] && continue
            [[ "$_l" == "q" || "$_l" == "Q" ]] && { printf "  ${C_YELLOW}⚠ 已放弃${C_RESET}\n"; return 1; }
            _lines+=("$_l")
        done
        # 自动识别：无点长串=Token；带点=主域名或完整记录；无点短串=子域名
        for _l in "${_lines[@]:-}"; do
            [[ -z "$_l" ]] && continue
            if [[ "$_l" != *.* && "$_l" =~ ^[A-Za-z0-9_-]{30,}$ ]]; then
                _tok="$_l"
            elif [[ "$_l" == *.* ]]; then
                if [[ -z "$_zone" ]]; then
                    _zone="$_l"
                else
                    # 两个带点行：点更少的是主域名，另一个当完整记录
                    _d1="${_l//[^.]/}"; _d2="${_zone//[^.]/}"
                    if [[ ${#_d1} -lt ${#_d2} ]]; then _rec="$_zone"; _zone="$_l"; else _rec="$_l"; fi
                fi
            else
                _sub="$_l"
            fi
        done
        [[ -z "$_rec" && -n "$_sub" && -n "$_zone" ]] && _rec="${_sub}.${_zone}"
        [[ -n "$_rec" && -z "$_sub" ]] && _sub="${_rec%%.*}"
        if [[ -z "$_tok" || -z "$_zone" || -z "$_rec" ]]; then
            printf "  ${C_RED}✗ 识别失败：需 子域名 + 主域名 + Token 三项 (tok:%s zone:%s 记录:%s)。请重贴（q 放弃）${C_RESET}\n" \
                "${_tok:+有}" "${_zone:-无}" "${_rec:-无}"; continue
        fi
        # 用 Token 查 zone_id，一并验证 Token 有效 + 对该 zone 有权限
        printf "  正在用 Token 验证主域名 %s ..." "$_zone"
        _zid=$(_cf_curl "$_tok" -s --max-time 10 "https://api.cloudflare.com/client/v4/zones?name=${_zone}&status=active" \
            -H "Content-Type: application/json" 2>/dev/null \
            | jq -r '.result[0].id // empty' 2>/dev/null || true)
        if [[ -z "$_zid" ]]; then
            printf " ${C_RED}✗ 失败（Token 无效 / 无该 zone 权限 / 主域名拼写错误）。请重贴（q 放弃）${C_RESET}\n"; continue
        fi
        printf " ${C_GREEN}✓ zone 验证通过${C_RESET}\n"
        printf "  ${C_CYAN}── 待写入内容（请核对）──${C_RESET}\n"
        printf "  子域名   : ${C_GREEN}%s${C_RESET}\n" "$_sub"
        printf "  完整记录 : ${C_GREEN}%s${C_RESET}  (A/IPv4)\n" "$_rec"
        printf "  主域名   : %s  ${C_GREEN}✓CF验证通过${C_RESET}\n" "$_zone"
        printf "  Token    : %s…（末4 %s）\n" "${_tok:0:8}" "${_tok: -4}"
        printf "  间隔/健康: ${C_CYAN}10s${C_RESET} / 每日 ${C_CYAN}20${C_RESET} 点\n"
        printf "  记录不存在: ${C_CYAN}自动创建${C_RESET}（指向本机当前公网 IP）\n"
        printf "  ${C_YELLOW}确认写入？[y=写入 / q=放弃 / 回车=重新粘贴]: ${C_RESET}"
        read -r _cf < /dev/tty || _cf="q"
        case "$_cf" in
            [Yy]) break ;;
            [Qq]) printf "  ${C_YELLOW}⚠ 已放弃，未写入${C_RESET}\n"; return 1 ;;
            *)    printf "  ${C_CYAN}↻ 重新粘贴${C_RESET}\n"; continue ;;
        esac
    done
    DDNS_AUTH_TOKEN="$_tok"; DDNS_ZONE_NAME="$_zone"; DDNS_RECORD_NAME="$_rec"
    DDNS_INTERVAL_SEC="10"; DDNS_HEALTH_HOUR="20"
    ddns_save_config || { msg_error "DDNS 配置保存失败，原配置未替换"; return 1; }
    msg_success "配置已保存: $DDNS_CONFIG_FILE"

    # 记录不存在则用 API 自动创建（指向本机当前公网 IP），省去去 CF 手动建
    printf "  正在检查 Cloudflare 上是否已有该 A 记录..."
    local _rid _myip _crt _cferr
    _rid=$(_cf_curl "$_tok" -s --max-time 10 "https://api.cloudflare.com/client/v4/zones/${_zid}/dns_records?type=A&name=${_rec}" \
        -H "Content-Type: application/json" 2>/dev/null \
        | jq -r '.result[0].id // empty' 2>/dev/null || true)
    if [[ -n "$_rid" ]]; then
        printf " ${C_GREEN}✓ 已存在，DDNS 将直接接管更新${C_RESET}\n"
    else
        printf " 不存在，正在创建...\n"
        _myip=$(ddns_get_ip || true)
        if [[ ! "$_myip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            msg_warn "无法获取本机公网 IP，跳过自动创建；首次检测会重试，或请手动在 CF 建记录。"
        else
            _crt=$(_cf_curl "$_tok" -s --max-time 10 -X POST "https://api.cloudflare.com/client/v4/zones/${_zid}/dns_records" \
                -H "Content-Type: application/json" \
                --data "{\"type\":\"A\",\"name\":\"${_rec}\",\"content\":\"${_myip}\",\"ttl\":60,\"proxied\":false}" 2>/dev/null || true)
            if printf '%s' "$_crt" | jq -e '.success == true' >/dev/null 2>&1; then
                msg_success "已在 Cloudflare 创建 A 记录: ${_rec} → ${_myip}"
            else
                _cferr=$(printf '%s' "$_crt" | jq -r '.errors[0].message // "未知错误"' 2>/dev/null || echo "未知错误")
                msg_warn "自动创建失败（${_cferr}）；DDNS 首次检测会再次尝试，或请手动在 CF 建记录。"
            fi
        fi
    fi
    return 0
}

ddns_setup_wizard() {
    clear
    printf "${C_PURPLE}==============================================${C_RESET}\n"
    printf "${C_CYAN}        Cloudflare DDNS 配置向导${C_RESET}\n"
    printf "${C_PURPLE}==============================================${C_RESET}\n"
    printf "  直接回车 = 保留当前值 / 跳过可选项\n\n"

    printf "${C_BLUE}配置方式：${C_RESET}\n"
    printf "  ${C_GREEN}1.${C_RESET} 📋 粘贴快速配置（子域名/主域名/Token 三行，自动识别）${C_GREEN}[默认]${C_RESET}\n"
    printf "  ${C_GREEN}2.${C_RESET} ⌨️  逐项手动输入\n"
    local _setup_mode; read -rp "  请选择 [1]: " _setup_mode < /dev/tty || true
    if [[ "${_setup_mode:-1}" != "2" ]]; then
        ddns_paste_setup && return
        printf "  ${C_CYAN}↩ 转为逐项手动输入${C_RESET}\n\n"
    fi

    printf "${C_BLUE}【Cloudflare 设置】${C_RESET}\n"
    printf "   API Token: 控制台 -> My Profile -> API Tokens\n"
    ddns_prompt DDNS_AUTH_TOKEN "API Token (必填)" "$DDNS_AUTH_TOKEN"
    printf "\n   主域名 (Zone)，例如: example.com\n"
    ddns_prompt DDNS_ZONE_NAME "主域名 (必填)" "$DDNS_ZONE_NAME"
    printf "\n   DNS 记录全名，例如: ddns.example.com\n"
    ddns_prompt DDNS_RECORD_NAME "DNS 记录名 (必填)" "$DDNS_RECORD_NAME"

    printf "\n${C_BLUE}【检测间隔】${C_RESET} 单位秒，IP 变化时约等于最大断网时长，推荐 10，最小 5\n"
    local _sec="$DDNS_INTERVAL_SEC"
    ddns_prompt _sec "检测间隔 (秒)" "$DDNS_INTERVAL_SEC"
    if [[ "$_sec" =~ ^[0-9]+$ ]] && (( _sec >= 5 )); then
        DDNS_INTERVAL_SEC="$_sec"
    else
        printf "   ${C_YELLOW}⚠️  输入无效（需 ≥ 5），保留原值: ${DDNS_INTERVAL_SEC}s${C_RESET}\n"
    fi

    printf "\n${C_DIM}提示: Telegram 通知复用统一配置（主菜单选项 3），机器名取自 SERVER_NAME。${C_RESET}\n"

    printf "\n${C_PURPLE}==============================================${C_RESET}\n"
    printf "配置摘要:\n"
    printf "  CF Token : %s...\n" "${DDNS_AUTH_TOKEN:0:12}"
    printf "  主域名   : %s\n" "$DDNS_ZONE_NAME"
    printf "  DNS 记录 : %s (A/IPv4)\n" "$DDNS_RECORD_NAME"
    printf "  检测间隔 : %s 秒\n" "$DDNS_INTERVAL_SEC"
    printf "${C_PURPLE}==============================================${C_RESET}\n\n"
    local _c
    read -rp "✅ 确认保存配置? [Y/n]: " _c || true
    if [[ "${_c,,}" != "n" ]]; then
        ddns_save_config || { msg_error "DDNS 配置保存失败，原配置未替换"; return 1; }
        msg_success "配置已保存: $DDNS_CONFIG_FILE"
    else
        msg_warn "已取消，配置未保存。"
    fi
}

ddns_show_menu() {
    clear
    local _logn=0
    [[ -f "$DDNS_LOG_FILE" ]] && _logn=$(wc -l < "$DDNS_LOG_FILE" 2>/dev/null || echo 0)
    printf "${C_PURPLE}==============================================${C_RESET}\n"
    printf "${C_CYAN}         Cloudflare DDNS 管理面板${C_RESET}\n"
    printf "${C_PURPLE}==============================================${C_RESET}\n"
    printf "  机器名称 : %s\n" "$(get_node_id plain)"
    printf "  DNS 记录 : %s (A/IPv4)\n" "${DDNS_RECORD_NAME:-未配置}"
    printf "  服务状态 : %b\n" "$(ddns_service_status)"
    printf "  日志行数 : %s / %s\n" "$_logn" "$DDNS_LOG_MAX_LINES"
    printf "${C_PURPLE}==============================================${C_RESET}\n\n"
    printf " ${C_GREEN}1.${C_RESET} 🚀 启动/重启服务\n"
    printf " ${C_GREEN}2.${C_RESET} 🔄 立即运行检测\n"
    printf " ${C_GREEN}3.${C_RESET} 📜 查看实时日志\n"
    printf " ${C_GREEN}4.${C_RESET} ⚙️  重新配置\n"
    printf " ${C_GREEN}5.${C_RESET} ⏸️  停止服务\n"
    printf " ${C_GREEN}6.${C_RESET} 🗑️  卸载/清除配置\n"
    printf " ${C_GREEN}0.${C_RESET} 返回主菜单\n\n"
    printf "${C_CYAN}请选择 [0-6]: ${C_RESET}"
}

# DDNS 交互入口（由主菜单调用，0 返回主菜单）
ddns_menu() {
    ddns_load_config
    ddns_ensure_state_dir || { pause; return; }
    ddns_load_tg

    # 未配置 → 引导：向导 → 首次检测 → 启动服务（顺序不可颠倒，避免与 timer 并发重复推送）
    if ! ddns_config_complete; then
        printf "\n${C_YELLOW}未检测到有效 DDNS 配置，进入配置向导...${C_RESET}\n"
        sleep 1
        ddns_setup_wizard || { pause; return 1; }
        ddns_load_config
        if ! ddns_config_complete; then
            msg_warn "配置未完成。"; pause; return
        fi
        printf "\n🚀 正在运行首次检测...\n"
        ddns_run_check "true"
        printf "🚀 正在启动 DDNS 服务...\n"
        ddns_install_systemd || pause
    fi

    while true; do
        ddns_show_menu
        local _choice
        read -r _choice || true
        printf "\n"
        case "$_choice" in
            "") continue ;;
            1) if ddns_install_systemd; then ddns_run_check "true"; else pause; fi ;;
            2) printf "🚀 正在强制运行检测...\n"; ddns_run_check "true" ;;
            3)
                [[ -f "$DDNS_LOG_FILE" ]] || touch "$DDNS_LOG_FILE"
                printf -- "--- 实时日志 (%s) ---\n" "$DDNS_LOG_FILE"
                printf "${C_YELLOW}按任意键停止监视并返回...${C_RESET}\n"
                tail -f -n 20 "$DDNS_LOG_FILE" &
                local _tp=$!
                read -rsn1
                kill "$_tp" 2>/dev/null || true
                wait "$_tp" 2>/dev/null || true
                ;;
            4)
                ddns_setup_wizard || { pause; continue; }
                ddns_load_config
                if systemctl is-active --quiet "${DDNS_SERVICE_NAME}.timer" 2>/dev/null; then
                    ddns_install_systemd && msg_success "服务已按新配置重启。"
                fi
                pause
                ;;
            5) ddns_stop_service; pause ;;
            6)
                local _cc
                read -rp "⚠️  确认卸载并清除所有 DDNS 配置? [y/N]: " _cc || true
                if [[ "${_cc,,}" == "y" ]]; then
                    ddns_uninstall; pause; return
                else
                    printf "已取消。\n"; sleep 1
                fi
                ;;
            0) return ;;
            *) msg_warn "无效选项"; sleep 1 ;;
        esac
    done
}


# ==============================================================================
# SECTION 8: 统一主菜单 + 主循环
# ==============================================================================

show_menu() {
    local flag
    flag=$(get_flag_emoji "$SERVER_COUNTRY_CODE")
    local _CFG_SEP="${C_PURPLE}----------------------------------------------------------------${C_RESET}"

    clear
    printf '%b\n' "${C_PURPLE}================================================================${C_RESET}"
    printf '%b\n' "${C_CYAN}    System Guardian  ${C_BLUE}&${C_CYAN} VPS Manager  ${C_YELLOW}v${SCRIPT_VERSION}${C_RESET}"
    printf '%b\n' "${C_PURPLE}================================================================${C_RESET}"

    local _srv_name=""
    [[ -f "${TG_CONF:-}" ]] && _srv_name=$(grep -E '^SERVER_NAME=' "$TG_CONF" 2>/dev/null | head -1 | cut -d= -f2- | sed "s/^['\"]//;s/['\"]$//" || true)
    printf "${C_BLUE}:: 服务器信息 ::${C_RESET}\n"
    if [[ -n "$_srv_name" ]]; then
        printf "   服务器: %s\n" "$(_srv_render "$_srv_name")"
    else
        printf "   服务器: %s %s, %s\n" "$flag" "$SERVER_COUNTRY_NAME" "$SERVER_CITY"
    fi
    printf "   IP    : %s\n" "$SERVER_IP"
    printf "${C_BLUE}:: 服务状态 ::${C_RESET}\n"
    # ---------- 版本信息与升级提示 ----------
    local snell_status snell_ver snell_new ss_status ss_ver ss_new realm_status realm_ver realm_new
    snell_status=$(check_service_status snell "$SNELL_BIN")
    ss_status=$(check_service_status sing-box "$SBX_BIN")
    realm_status=$(check_service_status realm "$REALM_BIN")

    # 版本号 (仅已安装时读取)
    if [[ -f "$SNELL_BIN" ]]; then
        snell_ver=$(get_installed_version snell "$SNELL_BIN")
        snell_new=$(get_cached_latest_version snell)
    else
        snell_ver="-"; snell_new=""
    fi
    if [[ -x "$SBX_BIN" ]]; then
        ss_ver=$("$SBX_BIN" version 2>/dev/null | grep -oE '[0-9]+\.[0-9.]+' | head -1 || true)
        [[ -z "$ss_ver" ]] && ss_ver="-"
        ss_new=""
    else
        ss_ver="-"; ss_new=""
    fi
    if [[ -f "$REALM_BIN" ]]; then
        realm_ver=$(get_installed_version realm "$REALM_BIN")
        realm_new=$(get_cached_latest_version realm)
    else
        realm_ver="-"; realm_new=""
    fi

    # 输出行 (含版本号与可选升级提示)
    local snell_ver_str ss_ver_str realm_ver_str
    if [[ -n "$snell_new" && "$snell_new" != "$snell_ver" ]]; then
        snell_ver_str="${C_YELLOW}${snell_ver}${C_RESET} ${C_RED}→ 可升级 ${snell_new}${C_RESET}"
    else
        snell_ver_str="${C_CYAN}${snell_ver}${C_RESET}"
    fi
    if [[ -n "$ss_new" && "$ss_new" != "$ss_ver" ]]; then
        ss_ver_str="${C_YELLOW}${ss_ver}${C_RESET} ${C_RED}→ 可升级 ${ss_new}${C_RESET}"
    else
        ss_ver_str="${C_CYAN}${ss_ver}${C_RESET}"
    fi
    if [[ -n "$realm_new" && "$realm_new" != "$realm_ver" ]]; then
        realm_ver_str="${C_YELLOW}${realm_ver}${C_RESET} ${C_RED}→ 可升级 ${realm_new}${C_RESET}"
    else
        realm_ver_str="${C_CYAN}${realm_ver}${C_RESET}"
    fi


    # Fail2Ban
    if systemctl is-active --quiet fail2ban 2>/dev/null && [[ -f /etc/fail2ban/jail.d/sshd.conf ]]; then
        local _fb_banned; _fb_banned=$(fail2ban-client status sshd 2>/dev/null | grep "Currently banned" | awk '{print $NF}' || echo "?")
        printf "   Fail2Ban         : %b  [%b]\n" "${C_GREEN}运行中${C_RESET}" "${C_CYAN}封禁 ${_fb_banned}${C_RESET}"
    else
        printf "   Fail2Ban         : [-]\n"
    fi
    # TG 推送
    if [[ -f "$TG_CONF" ]] && grep -q "^TG_BOT_TOKEN=" "$TG_CONF" 2>/dev/null; then
        local _tg_srv; _tg_srv=$(grep "^SERVER_NAME=" "$TG_CONF" 2>/dev/null | cut -d= -f2- | sed 's/^"//;s/"$//' || true)
        printf "   TG 推送          : %b  [%b]\n" "${C_GREEN}已配置${C_RESET}" "${C_CYAN}${_tg_srv:-主频道}${C_RESET}"
    else
        printf "   TG 推送          : [-]\n"
    fi
    # TCPing Monitor
    if systemctl is-active --quiet "$TCPING_SERVICE_NAME" 2>/dev/null; then
        local _tp_port; _tp_port=$(grep "^PORT=" "$TCPING_CONFIG_FILE" 2>/dev/null | cut -d= -f2 || echo "?")
        printf "   TCPing Monitor   : %b  [%b]\n" "${C_GREEN}运行中${C_RESET}" "${C_CYAN}${SERVER_IP}:${_tp_port}${C_RESET}"
    else
        printf "   TCPing Monitor   : [-]\n"
    fi
    # Cloudflare DDNS
    if systemctl is-active --quiet "${DDNS_SERVICE_NAME}.timer" 2>/dev/null; then
        local _ddns_rec; _ddns_rec=$(grep -E '^record_name=' "$DDNS_CONFIG_FILE" 2>/dev/null | head -1 | cut -d= -f2- | sed "s/^['\"]//;s/['\"]$//" || echo "")
        printf "   Cloudflare DDNS  : %b  [%b]\n" "${C_GREEN}运行中${C_RESET}" "${C_CYAN}${_ddns_rec:-?}${C_RESET}"
    else
        printf "   Cloudflare DDNS  : [-]\n"
    fi
    # 代理服务
    if [[ -f "$SNELL_BIN" ]]; then
        printf "   Snell            : %b  [%b]\n" "$snell_status" "$snell_ver_str"
    else
        printf "   Snell            : [-]\n"
    fi
    if [[ -x "$SBX_BIN" ]]; then
        printf "   sing-box 代理     : %b  [%b]\n" "$ss_status" "$ss_ver_str"
        printf "        节点         : ${C_CYAN}SS:%s SOCKS5:%s Hy2:%s${C_RESET}\n" "$(_sbx_count ss)" "$(_sbx_count socks)" "$(_sbx_count hy2)"
    else
        printf "   sing-box 代理     : [-]\n"
    fi
    if [[ -f "$REALM_BIN" ]]; then
        printf "   Realm Forwarding : %b  [%b]" "$realm_status" "$realm_ver_str"
        _realm_config_stale && printf "  ${C_RED}⚠ 配置已改，未重启生效${C_RESET}"
        printf "\n"
    else
        printf "   Realm Forwarding : [-]\n"
    fi

    # ---------- 内核、网络与防火墙状态 ----------
    printf "${C_BLUE}:: 内核 & 防火墙 ::${C_RESET}\n"
    local bbr_label bbr_color
    bbr_label=$(_get_bbr_version)
    case "$bbr_label" in
        v3) bbr_label='BBR v3'; bbr_color=$C_GREEN ;;
        v1) bbr_label='BBR v1'; bbr_color=$C_YELLOW ;;
        *) bbr_label='BBR 不可用'; bbr_color=$C_DIM ;;
    esac
    printf '   %b内核%b      %b%s%b   %b%s%b\n' \
        "$C_WHITE" "$C_RESET" "$C_CYAN" "$(uname -r)" "$C_RESET" "$bbr_color" "$bbr_label" "$C_RESET"
    local ipv6_state
    ipv6_state=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null) || ipv6_state=unknown
    case "$ipv6_state" in
        1) printf '   %bIPv6%b      %b已禁用%b\n' "$C_WHITE" "$C_RESET" "$C_GREEN" "$C_RESET" ;;
        0) printf '   %bIPv6%b      %b已开启%b（菜单 6 → 3 切换）\n' "$C_WHITE" "$C_RESET" "$C_YELLOW" "$C_RESET" ;;
        *) printf '   %bIPv6%b      无法读取 / 内核不支持\n' "$C_WHITE" "$C_RESET" ;;
    esac
    _fw_show_status

    local connection_stats
    connection_stats=$(get_connection_stats)
    local total_conns=${connection_stats%%:*}
    local conn_details=${connection_stats#*:}
    
    if [[ $total_conns -gt 0 ]]; then
        printf "   ${C_WHITE}代理连接${C_RESET}  ${C_GREEN}%d${C_RESET} (TCP)\n" "$total_conns"
        if [[ -n "$conn_details" ]]; then
            printf "   ${C_WHITE}连接详情${C_RESET}  ${C_YELLOW}%s${C_RESET}\n" "$conn_details"
        fi
    else
        printf "   ${C_WHITE}代理连接${C_RESET}  ${C_DIM}0 (TCP)${C_RESET}\n"
    fi
    if find "$SNELL_CONFIG_DIR" -name "snell-[0-9]*.conf" -type f -print -quit 2>/dev/null | grep -q .; then
        local short_suffix
        short_suffix="_$(echo "$SERVER_IP" | cut -d. -f4)"
        local _node_idx=0 s_port s_psk s_mode protocol=${snell_ver#v}
        protocol=${protocol%%.*}
        if [[ ! $protocol =~ ^[1-6]$ ]]; then
            msg_warn "无法确定本机 Snell 协议版本，暂不导出客户端配置"
        else
            while IFS=$'\x1f' read -r s_port s_psk s_mode; do
                [[ -z "$s_port" || -z "$s_psk" ]] && continue
                if [[ $_node_idx -eq 0 ]]; then
                    printf "${C_PURPLE}================================================================${C_RESET}\n"
                    printf "${C_BLUE}:: Snell 配置 ::${C_RESET}\n"
                fi
                _node_idx=$((_node_idx + 1))
                local _sfx="${short_suffix}"
                [[ $_node_idx -gt 1 ]] && _sfx="${short_suffix}-${_node_idx}"
                _snell_surge_line "$flag$_sfx" "$SERVER_IP" "$s_port" "$s_psk" "$protocol" "$s_mode" || continue
            done < <(parse_snell_nodes)
        fi
    fi

    if _sbx_any ss || _sbx_any socks || _sbx_any hy2; then
        printf "%b\n" "$_CFG_SEP"
        printf "${C_BLUE}:: sing-box 节点配置 ::${C_RESET}\n"
        local _sbf
        for _sbf in "$SBX_ST"/ss-*.env "$SBX_ST"/socks-*.env "$SBX_ST"/hy2-*.env; do
            [[ -e "$_sbf" ]] || continue
            _sbx_show_one "$_sbf"
        done
    fi

    if [[ -f "$REALM_CONFIG_FILE" ]] && validate_realm_config "$REALM_CONFIG_FILE"; then
         if jq -e '.endpoints | length > 0' "$REALM_CONFIG_FILE" >/dev/null; then
            printf "%b\n" "$_CFG_SEP"
            printf "${C_BLUE}:: Realm 转发配置 (Smart) ::${C_RESET}\n"
            # 读取所有 listen 端口
            jq -r '.endpoints[] | "\(.listen) \(.remote)"' "$REALM_CONFIG_FILE" | while read -r listen remote; do
                local l_port
                l_port=$(echo "$listen" | cut -d: -f2)
                local r_addr="$remote"
                local psk=""
                local alias=""
                local country_code=""
                local snell_version=5 snell_mode=default
                
                # 尝试从 metadata 读取 PSK
                if [[ -f "$REALM_META_FILE" ]]; then
                    IFS=$'\x1f' read -r psk alias country_code snell_version snell_mode < <(
                        jq -r --arg p "$l_port" '[.[$p].psk // "", .[$p].alias // "", .[$p].country_code // "",
                            .[$p].snell_version // 5, .[$p].snell_mode // "default"] | join("\u001f")' "$REALM_META_FILE"
                    ) || true
                fi
                
                # 确定显示的国旗 (优先使用目标落地机的国旗)
                local display_flag=""
                if [[ -n "$country_code" ]]; then
                    display_flag=$(get_flag_emoji "$country_code")
                else
                    # 如果元数据里没有目标国别，尝试用别名里的信息猜一下? 
                    # 算了，猜不准，回退到地球仪或者不显示，别显示本地旗帜误导
                    display_flag="🌐"
                fi

                if [[ -n "$psk" ]]; then
                    # 显示为 Snell 配置格式
                    local final_name
                    local r_ip
                    r_ip=$(echo "$r_addr" | cut -d: -f1)

                    # 对于Realm链式转发，直接显示存储的完整递归别名，不再做任何画蛇添足的处理
                    final_name="${alias}"
                    
                    # 如果别名为空 (极少数情况)，兜底显示
                    if [[ -z "$final_name" ]]; then
                         final_name="Relay-${SERVER_COUNTRY_CODE}->[${r_ip}]"
                    fi
                    
                    
                    
                    # 在菜单显示时，不再强制加国旗前缀(应包含在 final_name 里了)，但为了对齐好看，如果是新格式则不加
                    # 如果 name 已经包含 emoji (判断 ->), 则 display_flag 置空，否则保留
                    if [[ "$final_name" == *"->"* ]] || [[ "$final_name" == *" → "* ]]; then
                         display_flag="" 
                    fi

                    _snell_surge_line "$display_flag$final_name" "$SERVER_IP" "$l_port" "$psk" "$snell_version" "$snell_mode" ||
                        msg_warn "Realm 端口 $l_port 的 Snell 导出参数无效，未生成节点行"
                else
                    # 无元数据，显示普通转发信息
                    printf "${C_YELLOW}Port %s -> %s${C_RESET}\n" "$l_port" "$r_addr"
                fi
            done
         fi
    fi



    # ── 系统管理区 ────────────────────────────────────────────────
    # 动态状态
    local _tm_label="切换测速模式"
    local _test_until
    if _test_until=$(_fw_test_deadline); then _tm_label="测速中（${_test_until} 关闭，再按 4 提前关闭）"; fi





    local _snell_label _realm_label _ss_label
    [[ -f "$SNELL_BIN" ]]        && _snell_label="管理 Snell"      || _snell_label="安装 Snell"
    [[ -f "$REALM_BIN" ]]        && _realm_label="管理 Realm"      || _realm_label="安装 Realm"
    [[ -x "$SBX_BIN"   ]]        && _ss_label="管理 sing-box"     || _ss_label="安装 sing-box"

    # 更新提示（Snell/Realm 走缓存版本比对；sing-box 通过更新菜单手动检查）
    local _any_upd_hint="" snell_ver realm_ver
    snell_ver=$(get_installed_version snell "$SNELL_BIN" 2>/dev/null || true)
    realm_ver=$(get_installed_version realm "$REALM_BIN" 2>/dev/null || true)
    local _upd_snell _upd_realm
    _upd_snell=$(get_cached_latest_version snell 2>/dev/null || true)
    _upd_realm=$(get_cached_latest_version realm 2>/dev/null || true)
    { [[ -n "$_upd_snell" && "$_upd_snell" != "$snell_ver" ]] || \
      [[ -n "$_upd_realm" && "$_upd_realm" != "$realm_ver" ]]; } && \
        _any_upd_hint=" ${C_RED}[有更新可用]${C_RESET}"

    printf "${C_PURPLE}================================================================${C_RESET}\n"
    printf " ${C_BLUE}[ 系统管理 ]${C_RESET}\n"
    printf " ${C_YELLOW}★${C_RESET} ${C_GREEN}1.${C_RESET} 一键初始化"; printf "\033[43G"; printf "${C_GREEN}4.${C_RESET} %b\n" "$_tm_label"
    printf "    ${C_GREEN}2.${C_RESET} Fail2Ban                           ${C_GREEN}5.${C_RESET} 防火墙规则\n"
    printf "    ${C_GREEN}3.${C_RESET} TG 推送配置                        ${C_GREEN}6.${C_RESET} 系统维护\n"
    printf "${C_PURPLE}----------------------------------------------------------------${C_RESET}\n"
    printf " ${C_BLUE}[ 代理服务 ]${C_RESET}                         ${C_BLUE}[ 规则与转发 ]${C_RESET}\n"
    printf "  ${C_GREEN}7.${C_RESET} %-38s ${C_GREEN}11.${C_RESET} 重启 Realm\n" "$_snell_label"
    printf "  ${C_GREEN}8.${C_RESET} %-38s ${C_GREEN}12.${C_RESET} 检测并删除失效规则\n" "$_realm_label"
    printf "  ${C_GREEN}9.${C_RESET} %-38s ${C_GREEN}13.${C_RESET} 流量配额与到期管理\n" "$_ss_label"
    printf " ${C_GREEN}10.${C_RESET} %-38s ${C_GREEN}14.${C_RESET} 查看运行状态日志\n" "添加转发规则"
    printf "${C_PURPLE}----------------------------------------------------------------${C_RESET}\n"
    printf " ${C_BLUE}[ 进阶控制 ]${C_RESET}\n"
    printf " ${C_GREEN}15.${C_RESET} 启停服务\n"
    printf " ${C_GREEN}16.${C_RESET} 更新服务 (Snell/sing-box/Realm)%b\n" "$_any_upd_hint"
    printf " ${C_GREEN}17.${C_RESET} 卸载服务 (Snell/sing-box/Realm)\n"
    printf " ${C_GREEN}18.${C_RESET} Cloudflare DDNS\n"
    printf "${C_PURPLE}================================================================${C_RESET}\n"
    printf " ${C_GREEN}0.${C_RESET} 退出脚本\n"
    if [[ ! -f "$UPDATE_CHECK_CACHE" ]]; then
        printf "${C_YELLOW}  ⏳ 版本检测首次运行中（后台进行），直接回车可刷新菜单查看升级提示${C_RESET}\n"
    fi
    printf "\n${C_PURPLE}请输入选项 [0-19]: ${C_RESET}"
}


main_loop() {
    while true; do
        _G_BBR_VER=""
        show_menu
        read -r choice
        printf "\n"
        case $choice in
            # ── 系统管理 ──────────────────────────────────────────
            1) do_quick_init || true; pause ;;
            2) do_ssh_security ;;
            3) _do_tg_config ;;
            4) _fw_test_mode || true ;;
            5) sys_firewall_menu ;;
            6) sys_maintenance_menu ;;
            # ── 代理服务 ──────────────────────────────────────────
            7)
                if [[ -f "$SNELL_BIN" ]]; then _snell_manage_menu
                else install_snell || true; fi
                ;;
            8)
                if [[ -f "$REALM_BIN" ]]; then manage_realm_menu
                else install_realm || true; fi
                ;;
            9) sbx_proxy_menu ;;
            10) add_realm_forward_advanced || true ;;
            11) manage_services "restart" "realm" ;;
            12) check_realm_dead_forwards || true ;;
            13) manage_quota_menu ;;
            14)
                while true; do
                    clear
                    printf "${C_CYAN}=== 查看运行状态日志 ===${C_RESET}\n\n"
                    printf " ${C_GREEN}1.${C_RESET} 静态日志 (最后50行)\n"
                    printf " ${C_GREEN}2.${C_RESET} 实时日志 (任意键退出)\n"
                    printf " ${C_GREEN}0.${C_RESET} 返回主菜单\n"
                    printf "\n${C_CYAN}请选择 [0-2]: ${C_RESET}"
                    read -r log_opt
                    printf "\n"
                    case $log_opt in
                        2)
                            journalctl -u 'snell@*.service' -u sing-box.service -u realm.service -f &
                            PID=$!
                            read -n 1 -s -r -p "按任意键退出实时日志..."
                            kill "$PID" 2>/dev/null || true
                            wait "$PID" 2>/dev/null || true ;;
                        1)
                            journalctl -u 'snell@*.service' -u sing-box.service -u realm.service -n 50 --no-pager
                            printf "\n${C_GREEN}按任意键返回子菜单...${C_RESET}"; read -rsn1 ;;
                        0|"") break ;;
                        *) msg_warn "无效选项"
                           printf "\n${C_GREEN}按任意键返回子菜单...${C_RESET}"; read -rsn1 ;;
                    esac
                done
                ;;
            15)
                while true; do
                    clear
                    printf "${C_CYAN}=== 启停服务 ===${C_RESET}\n\n"
                    printf " ${C_GREEN}1.${C_RESET} 启动所有服务\n"
                    printf " ${C_GREEN}2.${C_RESET} 停止所有服务\n"
                    printf " ${C_GREEN}3.${C_RESET} 重启所有服务\n"
                    printf " ${C_GREEN}0.${C_RESET} 返回主菜单\n"
                    printf "\n${C_CYAN}请选择 [0-3]: ${C_RESET}"
                    read -r svc_sub
                    printf "\n"
                    case $svc_sub in
                        1) manage_services "start"   "all"
                           printf "\n${C_GREEN}按任意键返回子菜单...${C_RESET}"; read -rsn1 ;;
                        2) manage_services "stop"    "all"
                           printf "\n${C_GREEN}按任意键返回子菜单...${C_RESET}"; read -rsn1 ;;
                        3) manage_services "restart" "all"
                           printf "\n${C_GREEN}按任意键返回子菜单...${C_RESET}"; read -rsn1 ;;
                        0|"") break ;;
                        *) msg_warn "无效选项"
                           printf "\n${C_GREEN}按任意键返回子菜单...${C_RESET}"; read -rsn1 ;;
                    esac
                done
                ;;
            16) _do_update_menu ;;
            17) _do_uninstall_menu ;;
            18) ddns_menu ;;
            0)  cleanup; exit 0 ;;
            "") continue ;;
            *) msg_error "无效选项，请重试。" ;;
        esac
        printf "\n${C_GREEN}按任意键返回主菜单...${C_RESET}"; read -rsn1
    done
}

main() {
    # daemon/daily/quota-* 子命令通常由 systemd 以 root 自动触发；手动以非 root 运行会在
    # iptables / 写系统文件处报错，这里提前给出友好提示而非让其半路失败。
    case "${1:-}" in
        daemon|daily|quota-check|quota-daily|ddns-run|firewall-restore|firewall-rollback|cn-update|apply-fq|security-update-notify|security-update-reboot|auto-update)
            if [[ $EUID -ne 0 ]]; then
                echo "错误: '$1' 子命令需要 root 权限（一般由 systemd 自动调用）。请用 sudo 运行。" >&2
                exit 1
            fi ;;
    esac

    case "${1:-}" in
        security-update-notify) _security_updates_notify "${2:-completed}"; return ;;
        security-update-reboot) _security_updates_reboot; return ;;
        apply-fq) _apply_fq "$(ip route show default | awk '{print $5; exit}')" "${2:-}"; return ;;
        firewall-restore) _fw_ensure; return ;;
        firewall-rollback) _fw_rollback; return ;;
        cn-update) _sbx_cn_update; return ;;
        auto-update)
            command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 \
                || { echo "auto-update 缺少依赖 (curl/jq)" >&2; exit 1; }
            local update_result=0
            _proxy_updates_notify || update_result=1
            self_update auto
            return "$update_result" ;;
        quota-check)
            _fw_ensure || return 1
            quota_check_all; return ;;
        quota-daily)
            command -v curl >/dev/null 2>&1 \
                || { echo "quota-daily 模式缺少 curl" >&2; exit 1; }
            quota_daily_report; return ;;
        ddns-run)
            command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 \
                || { echo "ddns-run 模式缺少依赖 (curl/jq)" >&2; exit 1; }
            ddns_ensure_state_dir || exit 1
            ddns_load_config
            if ! ddns_config_complete; then
                echo "$(date '+%Y-%m-%d %H:%M:%S') ❌ DDNS 配置不完整，请先在菜单选项 18 完成配置。" >> "$DDNS_LOG_FILE" 2>/dev/null || true
                exit 1
            fi
            ddns_load_tg
            ddns_run_check "false"
            return ;;
    esac

    check_root
    acquire_lock
    check_system
    get_server_info
    check_updates_background
    main_loop
    msg_info "脚本已退出。"
}

main "$@"
