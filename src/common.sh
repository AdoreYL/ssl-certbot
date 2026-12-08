#!/usr/bin/env bash
# ssl-certbot common utilities
# Shared constants, logging, and helper functions

set -euo pipefail
umask 077

# ── Constants ───────────────────────────────────────────────────────
readonly SSL_CERT_BASE="${SSL_CERT_BASE:-/etc/letsencrypt/live}"
readonly SSL_LEGACY_CERT_BASE="${SSL_LEGACY_CERT_BASE:-/root/cert}"
readonly SSL_CERTBOT_CONFIG_DIR="${SSL_CERTBOT_CONFIG_DIR:-/etc/letsencrypt/ssl-certbot}"
readonly SSL_RENEW_RETRY_STATE="${SSL_RENEW_RETRY_STATE:-${SSL_CERTBOT_CONFIG_DIR}/renew-retry.state}"
readonly SSL_LOG_PRIMARY="${SSL_LOG_PRIMARY:-/var/log/ssl-certbot.log}"
readonly SSL_LOG_FALLBACK="${SSL_LOG_FALLBACK:-/root/.ssl-certbot/logs/ssl-certbot.log}"
readonly SSL_STATE_DIR="${SSL_STATE_DIR:-/run/ssl-certbot}"
readonly SSL_LOCK_FILE="${SSL_LOCK_FILE:-/run/ssl-certbot.lock}"
readonly SSL_ACME_HOME="${SSL_ACME_HOME:-/root/.acme.sh}"
readonly SSL_CRON_MARKER="${SSL_CRON_MARKER:-# ssl-certbot auto-renew}"
readonly SSL_PROJECT_TAG="${SSL_PROJECT_TAG:-ssl-certbot}"
readonly SSL_W_BIN="${SSL_W_BIN:-/usr/local/bin/w}"

# Supported listener process names. The actual systemd unit is resolved from
# the listener PID's cgroup at runtime and is never derived from this list.
readonly -a SSL_SUPPORTED_LISTENER_PROCESSES=(
    "nginx" "caddy" "apache2" "httpd" "haproxy" "traefik" "openresty" "x-ui" "3x-ui"
)

# ── Colour helpers (disabled when not a tty) ────────────────────────
if [[ -t 1 ]]; then
    C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
    C_CYAN=$'\e[36m'; C_BOLD=$'\e[1m'; C_RESET=$'\e[0m'
else
    C_RED=''; C_GREEN=''; C_YELLOW=''
    C_CYAN=''; C_BOLD=''; C_RESET=''
fi

# ── Logging ─────────────────────────────────────────────────────────
_ssl_log_file=""
readonly SSL_LOG_MAX_BYTES="${SSL_LOG_MAX_BYTES:-2097152}"
readonly SSL_LOG_KEEP_LINES="${SSL_LOG_KEEP_LINES:-1000}"

ssl_trim_log_if_needed() {
    local log_file="$1" size tmp
    [[ -f "$log_file" && ! -L "$log_file" ]] || return 0
    size=$(wc -c < "$log_file" 2>/dev/null | tr -d ' ' || echo 0)
    if [[ "$size" =~ ^[0-9]+$ && "$size" -gt "$SSL_LOG_MAX_BYTES" ]]; then
        tmp=$(mktemp "${log_file}.tmp.XXXXXX" 2>/dev/null || true)
        if [[ -n "$tmp" ]]; then
            if tail -n "$SSL_LOG_KEEP_LINES" "$log_file" > "$tmp" 2>/dev/null; then
                chmod 600 "$tmp" 2>/dev/null || true
                mv -f "$tmp" "$log_file" 2>/dev/null || rm -f "$tmp"
            else
                rm -f "$tmp"
            fi
        fi
    fi
}

ssl_init_log() {
    if [[ -w "$(dirname "$SSL_LOG_PRIMARY")" ]]; then
        _ssl_log_file="$SSL_LOG_PRIMARY"
    else
        mkdir -p "$(dirname "$SSL_LOG_FALLBACK")"
        _ssl_log_file="$SSL_LOG_FALLBACK"
    fi
    ssl_trim_log_if_needed "$_ssl_log_file"
}

ssl_log() {
    local level="$1"; shift
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    local msg="[$ts] [$level] $*"
    if [[ -n "$_ssl_log_file" ]]; then
        echo "$msg" >> "$_ssl_log_file"
    fi
    case "$level" in
        ERROR)   echo "${C_RED}${C_BOLD}[错误]${C_RESET} $*" >&2 ;;
        WARN)    echo "${C_YELLOW}[警告]${C_RESET} $*" >&2 ;;
        INFO)    echo "${C_GREEN}[信息]${C_RESET} $*" ;;
        DEBUG)   ;; # silent unless VERBOSE
    esac
}

ssl_die() {
    ssl_log ERROR "$@"
    exit 1
}

# ── Root check ──────────────────────────────────────────────────────
ssl_require_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        ssl_die "必须以 root 权限运行此工具。"
    fi
}

# ── OS detection ────────────────────────────────────────────────────
SSL_OS=""        # debian | ubuntu | alpine
SSL_OS_VER=""    # e.g. 12, 22.04, 3.19
SSL_INIT=""      # systemd | openrc | unknown
SSL_PKG=""       # apt | apk

ssl_detect_os() {
    if [[ ! -f /etc/os-release ]]; then
        ssl_die "无法识别操作系统：未找到 /etc/os-release。"
    fi
    # shellcheck disable=SC1091
    . /etc/os-release

    case "${ID:-}" in
        debian)
            SSL_OS="debian"
            SSL_OS_VER="${VERSION_ID:-unknown}"
            SSL_PKG="apt"
            ;;
        ubuntu)
            SSL_OS="ubuntu"
            SSL_OS_VER="${VERSION_ID:-unknown}"
            SSL_PKG="apt"
            ;;
        alpine)
            SSL_OS="alpine"
            SSL_OS_VER="${VERSION_ID:-unknown}"
            SSL_PKG="apk"
            ;;
        *)
            ssl_die "不支持的操作系统：${ID:-unknown}。仅支持 Debian、Ubuntu 和 Alpine Linux。"
            ;;
    esac

    # Init system
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        SSL_INIT="systemd"
    elif command -v rc-service >/dev/null 2>&1; then
        SSL_INIT="openrc"
    else
        SSL_INIT="unknown"
    fi

    ssl_log INFO "识别到系统：$SSL_OS $SSL_OS_VER，初始化系统：$SSL_INIT，包管理器：$SSL_PKG"
}

# ── Package helpers ─────────────────────────────────────────────────
ssl_pkg_installed() {
    local pkg="$1"
    case "$SSL_PKG" in
        apt) dpkg -s "$pkg" >/dev/null 2>&1 ;;
        apk) apk info -e "$pkg" >/dev/null 2>&1 ;;
    esac
}

ssl_pkg_install() {
    local pkg="$1"
    if ssl_pkg_installed "$pkg"; then
        ssl_log INFO "依赖已安装：$pkg"
        return 0
    fi
    ssl_log INFO "正在安装依赖：$pkg"
    case "$SSL_PKG" in
        apt) apt-get update -qq && apt-get install -y -qq "$pkg" ;;
        apk) apk add --no-cache "$pkg" ;;
    esac
}

# ── Dependency bootstrap ───────────────────────────────────────────
ssl_ensure_deps() {
    # Bash itself (Alpine)
    if [[ "$SSL_OS" == "alpine" ]] && ! command -v bash >/dev/null 2>&1; then
        ssl_pkg_install bash
    fi

    local -a needed=(curl openssl socat)
    for dep in "${needed[@]}"; do
        if ! command -v "$dep" >/dev/null 2>&1; then
            ssl_pkg_install "$dep"
        fi
    done

    # Port detection: need at least one of ss, netstat, lsof
    if ! command -v ss >/dev/null 2>&1 \
       && ! command -v netstat >/dev/null 2>&1 \
       && ! command -v lsof >/dev/null 2>&1; then
        ssl_log WARN "未找到端口检测工具，正在安装 iproute2/net-tools..."
        case "$SSL_PKG" in
            apt) ssl_pkg_install iproute2 ;;
            apk) ssl_pkg_install iproute2 ;;
        esac
        if ! command -v ss >/dev/null 2>&1; then
            ssl_die "无法安装端口检测工具（ss/netstat/lsof），请手动安装。"
        fi
    fi

    # flock for concurrency
    if ! command -v flock >/dev/null 2>&1; then
        case "$SSL_PKG" in
            apt) ssl_pkg_install util-linux ;;
            apk) ssl_pkg_install util-linux ;;
        esac
    fi

    ssl_log INFO "所有依赖均已满足。"
}

# ── acme.sh install ────────────────────────────────────────────────
ssl_clear_acme_account_email() {
    local account_conf

    while IFS= read -r -d '' account_conf; do
        sed -i '/^ACCOUNT_EMAIL=.*ssl-certbot@localhost/d;/^CA_EMAIL=.*ssl-certbot@localhost/d' "$account_conf"
    done < <(find "$SSL_ACME_HOME" -type f -name "*.conf" -print0)
}

ssl_ensure_acme() {
    if [[ -f "$SSL_ACME_HOME/acme.sh" ]]; then
        ssl_log INFO "acme.sh 已安装：$SSL_ACME_HOME"
    else
        ssl_log INFO "正在安装 acme.sh..."
        curl -fsSL https://get.acme.sh | sh -s --
        if [[ ! -f "$SSL_ACME_HOME/acme.sh" ]]; then
            ssl_die "acme.sh 安装失败。"
        fi
    fi

    "$SSL_ACME_HOME/acme.sh" --uninstall-cronjob >/dev/null 2>&1 || \
        ssl_log WARN "未能移除 acme.sh 自带的 cron 任务，请手动检查 crontab。"
    ssl_clear_acme_account_email

    # Default CA = Let's Encrypt
    if ! "$SSL_ACME_HOME/acme.sh" --set-default-ca --server letsencrypt; then
        ssl_die "无法将默认 CA 设置为 Let's Encrypt。"
    fi
    if ! "$SSL_ACME_HOME/acme.sh" --register-account --server letsencrypt; then
        ssl_die "Let's Encrypt 账户注册失败，请检查网络连接。"
    fi
    ssl_log INFO "acme.sh 安装完成。"
}

# ── Domain validation ──────────────────────────────────────────────
ssl_validate_domain() {
    local domain="$1"

    # No leading/trailing whitespace
    if [[ "$domain" != "$(echo "$domain" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')" ]]; then
        ssl_log ERROR "域名前后不能包含空白字符。"
        return 1
    fi

    # No internal whitespace
    if [[ "$domain" =~ [[:space:]] ]]; then
        ssl_log ERROR "域名不能包含空白字符。"
        return 1
    fi

    # No wildcard
    if [[ "$domain" == *'*'* ]]; then
        ssl_log ERROR "暂不支持通配符域名。"
        return 1
    fi

    # No URL schemes
    if [[ "$domain" =~ ^https?:// ]]; then
        ssl_log ERROR "请输入域名，不要输入 URL（请去掉 https:// 或 http://）。"
        return 1
    fi

    # No path
    if [[ "$domain" == */* ]]; then
        ssl_log ERROR "域名不能包含路径。"
        return 1
    fi

    # No port
    if [[ "$domain" == *:* ]]; then
        ssl_log ERROR "域名不能包含端口号。"
        return 1
    fi

    # No IP addresses
    if [[ "$domain" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ssl_log ERROR "不支持申请 IP 地址证书，请使用域名。"
        return 1
    fi

    # RFC-compliant label check: letters, digits, hyphens; no leading/trailing hyphens
    local label IFS_SAVE="$IFS"
    IFS='.'
    for label in $domain; do
        if [[ -z "$label" ]]; then
            ssl_log ERROR "域名包含空标签（连续的点）。"
            IFS="$IFS_SAVE"
            return 1
        fi
        if [[ ${#label} -gt 63 ]]; then
            ssl_log ERROR "域名标签 '$label' 超过 63 个字符。"
            IFS="$IFS_SAVE"
            return 1
        fi
        if ! [[ "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]; then
            ssl_log ERROR "无效的域名标签：'$label'。标签必须以字母或数字开头和结尾，且只能包含字母、数字和连字符。"
            IFS="$IFS_SAVE"
            return 1
        fi
    done
    IFS="$IFS_SAVE"

    # At least two labels (e.g. example.com)
    local dot_count
    dot_count=$(echo "$domain" | tr -cd '.' | wc -c)
    if [[ "$dot_count" -lt 1 ]]; then
        ssl_log ERROR "域名至少需要两级，例如 example.com。"
        return 1
    fi

    # Total length
    if [[ ${#domain} -gt 253 ]]; then
        ssl_log ERROR "域名长度超过 253 个字符。"
        return 1
    fi

    return 0
}

ssl_validate_dns_domain() {
    local domain="$1"
    [[ "$domain" != *'/'* && "$domain" != *'\\'* && "$domain" != *'..'* && "$domain" != *'.' ]] || return 1
    if [[ "$domain" == \*.* && "${domain#\*.}" != *'*'* ]]; then
        ssl_validate_domain "${domain#\*.}"
        return
    fi
    [[ "$domain" != *'*'* ]] && ssl_validate_domain "$domain"
}

# ── Filesystem-safe domain names ───────────────────────────────────
# A wildcard identifier starts with "*.", which is awkward inside a path.
# Certificates and their metadata use a deterministic slug instead; the real
# domain is recovered from the slug before any acme.sh call. Domain labels
# cannot start with an underscore, so the prefix cannot collide with a real
# domain name.
ssl_cert_slug() {
    local domain="$1"
    if [[ "$domain" == \*.* ]]; then
        printf '%s\n' "_wildcard_${domain#\*.}"
    else
        printf '%s\n' "$domain"
    fi
}

ssl_slug_to_domain() {
    local slug="$1"
    if [[ "$slug" == _wildcard_* ]]; then
        printf '%s\n' "*.${slug#_wildcard_}"
    else
        printf '%s\n' "$slug"
    fi
}

# ── Certificate network-mode state ─────────────────────────────────
ssl_validate_network_mode() {
    case "$1" in
        ipv4|ipv6|dual) return 0 ;;
        *)
            ssl_log ERROR "无效的网络模式：${1:-空}。可选值为 ipv4、ipv6 或 dual。"
            return 1
            ;;
    esac
}

ssl_network_mode_file() {
    local domain="$1"
    printf '%s/%s.conf\n' "$SSL_CERTBOT_CONFIG_DIR" "$(ssl_cert_slug "$domain")"
}

ssl_save_network_mode() {
    local domain="$1"
    local mode="$2"
    local mode_file

    ssl_validate_network_mode "$mode" || return 1
    mode_file=$(ssl_network_mode_file "$domain")
    # A file that already carries a DNS-01 binding belongs to the DNS flow;
    # never rewrite it here or the account binding would be lost.
    if [[ -f "$mode_file" ]] && grep -q '^SSL_CERTBOT_METHOD=dns$' "$mode_file"; then
        return 0
    fi
    mkdir -p "$SSL_CERTBOT_CONFIG_DIR"
    chmod 700 "$SSL_CERTBOT_CONFIG_DIR" 2>/dev/null || true
    printf 'SSL_CERTBOT_NETWORK_MODE=%s\n' "$mode" > "$mode_file"
    chmod 600 "$mode_file"
}

ssl_load_network_mode() {
    local domain="$1"
    local mode_file mode=""
    mode_file=$(ssl_network_mode_file "$domain")

    if [[ -r "$mode_file" ]] && ! grep -q '^SSL_CERTBOT_METHOD=dns$' "$mode_file"; then
        mode=$(sed -n 's/^SSL_CERTBOT_NETWORK_MODE=//p' "$mode_file" | head -n 1)
    fi
    if ssl_validate_network_mode "$mode" 2>/dev/null; then
        printf '%s\n' "$mode"
    else
        printf '%s\n' dual
    fi
}

ssl_remove_network_mode() {
    local domain="$1"
    rm -f "$(ssl_network_mode_file "$domain")"
}

ssl_migrate_legacy_certificates() {
    local legacy_dir domain target_dir

    [[ -d "$SSL_LEGACY_CERT_BASE" ]] || return 0
    for legacy_dir in "$SSL_LEGACY_CERT_BASE"/*/; do
        [[ -d "$legacy_dir" ]] || continue
        domain=$(basename "$legacy_dir")
        [[ -f "${legacy_dir}fullchain.pem" && -f "${legacy_dir}privkey.pem" ]] || continue
        target_dir="${SSL_CERT_BASE}/${domain}"

        if [[ -e "${target_dir}/fullchain.pem" || -e "${target_dir}/privkey.pem" ]]; then
            ssl_log WARN "已跳过旧证书迁移：$domain 的新目录中已存在证书文件。"
            continue
        fi

        mkdir -p "$target_dir"
        mv "${legacy_dir}fullchain.pem" "${target_dir}/fullchain.pem"
        mv "${legacy_dir}privkey.pem" "${target_dir}/privkey.pem"
        rmdir "$legacy_dir" 2>/dev/null || true
        chmod 700 "$SSL_CERT_BASE" "$target_dir"
        chmod 644 "${target_dir}/fullchain.pem"
        chmod 600 "${target_dir}/privkey.pem"
        ssl_log INFO "已迁移旧证书：$domain -> $target_dir"
    done
}

# ── Concurrency lock ───────────────────────────────────────────────
SSL_LOCK_FD=""
SSL_LOCK_DIR=""

ssl_acquire_lock() {
    mkdir -p "$(dirname "$SSL_LOCK_FILE")"

    if command -v flock >/dev/null 2>&1; then
        exec 9>"$SSL_LOCK_FILE"
        SSL_LOCK_FD=9
        if ! flock -n 9; then
            ssl_die "已有 ssl-certbot 进程正在运行。如确认不是，请删除 $SSL_LOCK_FILE 后重试。"
        fi
        ssl_log INFO "已获取进程锁。"
        return 0
    fi

    # Fallback atomic directory lock when flock is unavailable (e.g. minimal Alpine).
    local lock_dir="${SSL_LOCK_FILE}.d"
    local holder_pid=""
    if ! mkdir "$lock_dir" 2>/dev/null; then
        if [[ -r "${lock_dir}/pid" ]]; then
            holder_pid=$(cat "${lock_dir}/pid" 2>/dev/null || true)
        fi
        if [[ "$holder_pid" =~ ^[0-9]+$ ]] && ! kill -0 "$holder_pid" 2>/dev/null; then
            rm -rf "$lock_dir" 2>/dev/null || true
            mkdir "$lock_dir" 2>/dev/null || ssl_die "已有 ssl-certbot 进程正在运行。如确认不是，请删除 $lock_dir 后重试。"
        else
            ssl_die "已有 ssl-certbot 进程正在运行。如确认不是，请删除 $lock_dir 后重试。"
        fi
    fi
    printf '%s\n' "$$" > "${lock_dir}/pid"
    SSL_LOCK_DIR="$lock_dir"
    ssl_log INFO "已获取进程锁（目录锁）。"
}

ssl_release_lock() {
    if [[ -n "$SSL_LOCK_FD" ]]; then
        flock -u 9 2>/dev/null || true
        SSL_LOCK_FD=""
    fi
    if [[ -n "$SSL_LOCK_DIR" ]]; then
        rm -f "${SSL_LOCK_DIR}/pid" 2>/dev/null || true
        rmdir "$SSL_LOCK_DIR" 2>/dev/null || true
        SSL_LOCK_DIR=""
    fi
}
