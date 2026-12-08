#!/usr/bin/env bash
# ssl-certbot automatic renewal script
# Called by cron to renew all managed certificates
# Uses the same port-handling logic as initial issuance

set -euo pipefail
umask 077

# Cron often runs with a minimal PATH (e.g. /usr/bin:/bin); append standard
# system directories while keeping any caller-provided PATH entries first.
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SSL_LIB_DIR:-/usr/local/lib/ssl-certbot}"
if [[ ! -d "$LIB_DIR" ]]; then
    LIB_DIR="$SCRIPT_DIR"
fi

# Source all modules
# shellcheck source=common.sh
source "${LIB_DIR}/common.sh"
source "${LIB_DIR}/cloudflare.sh"
# shellcheck source=port_service.sh
source "${LIB_DIR}/port_service.sh"
# shellcheck source=cert.sh
source "${LIB_DIR}/cert.sh"

# Accept legacy "baseline"/"retry" arguments as well as "scan"; every scheduled
# slot scans managed certificates so servers that shut down irregularly never
# depend on being powered on at a single fixed hour.
readonly RENEW_MODE="${1:-scan}"
readonly RENEW_MAX_RETRIES=6
readonly RENEW_RETRY_INTERVAL_SECONDS="${SSL_RENEW_RETRY_INTERVAL_SECONDS:-14400}"
readonly RENEW_COOLDOWN_SECONDS="${SSL_RENEW_COOLDOWN_SECONDS:-86400}"

renew_now_epoch() {
    date '+%s'
}

# Read persisted failure state as "<count> <last_failure_epoch>".
# Backwards-compatible with legacy single-integer state files.
renew_read_retry_state() {
    local raw="" count="0" last_ts="0"
    if [[ -f "$SSL_RENEW_RETRY_STATE" ]]; then
        read -r raw last_ts _ < "$SSL_RENEW_RETRY_STATE" 2>/dev/null || true
        if [[ "$raw" =~ ^[0-9]+$ ]]; then
            count="$raw"
        fi
        if [[ ! "${last_ts:-}" =~ ^[0-9]+$ ]]; then
            last_ts="0"
        fi
    fi
    printf '%s %s\n' "$count" "$last_ts"
}

renew_retry_count() {
    local count last_ts
    read -r count last_ts <<< "$(renew_read_retry_state)"
    printf '%s\n' "$count"
}

renew_save_retry_state() {
    local count="$1"
    local ts="${2:-$(renew_now_epoch)}"
    mkdir -p "$(dirname "$SSL_RENEW_RETRY_STATE")"
    printf '%s %s\n' "$count" "$ts" > "$SSL_RENEW_RETRY_STATE"
}

renew_clear_retry_state() {
    rm -f "$SSL_RENEW_RETRY_STATE"
}

renew_should_run() {
    local now="${1:-$(renew_now_epoch)}"
    local retry_count last_ts elapsed
    read -r retry_count last_ts <<< "$(renew_read_retry_state)"

    # Normal periodic scan when there is no active failure state.
    if [[ "$retry_count" -eq 0 ]]; then
        return 0
    fi

    # Legacy state without timestamp or clock moved backwards: allow running.
    if [[ "$last_ts" -eq 0 ]] || [[ "$now" -lt "$last_ts" ]]; then
        return 0
    fi

    elapsed=$((now - last_ts))

    if [[ "$retry_count" -ge "$RENEW_MAX_RETRIES" ]]; then
        if [[ "$elapsed" -lt "$RENEW_COOLDOWN_SECONDS" ]]; then
            local remain_hours=$(( (RENEW_COOLDOWN_SECONDS - elapsed + 3599) / 3600 ))
            ssl_log INFO "已连续失败 ${retry_count} 轮，处于 24 小时冷却期（剩余约 ${remain_hours} 小时），本次跳过。"
            return 1
        fi
        ssl_log INFO "失败冷却期已满，重置重试计数并恢复自动续期扫描。"
        renew_clear_retry_state
        return 0
    fi

    if [[ "$elapsed" -lt "$RENEW_RETRY_INTERVAL_SECONDS" ]]; then
        local remain_mins=$(( (RENEW_RETRY_INTERVAL_SECONDS - elapsed + 59) / 60 ))
        ssl_log INFO "距上次续期失败不足重试间隔（剩余约 ${remain_mins} 分钟），本次跳过。"
        return 1
    fi

    return 0
}

renew_record_failure() {
    local now="${1:-$(renew_now_epoch)}"
    local retry_count
    retry_count="$(renew_retry_count)"
    retry_count=$((retry_count + 1))

    if [[ "$retry_count" -ge "$RENEW_MAX_RETRIES" ]]; then
        renew_save_retry_state "$RENEW_MAX_RETRIES" "$now"
        ssl_log ERROR "已完成 ${RENEW_MAX_RETRIES} 轮重试，将进入 24 小时冷却期，冷却结束后自动恢复扫描。"
    else
        renew_save_retry_state "$retry_count" "$now"
        ssl_log WARN "自动续期失败（第 ${retry_count}/${RENEW_MAX_RETRIES} 轮），将在至少 4 小时后的下一次扫描中重试。"
    fi
}

# ── Trap for cleanup ───────────────────────────────────────────────
_renew_cleanup() {
    ssl_log INFO "正在清理自动续期流程..."
    ssl_restore_services
    ssl_release_lock
}

# ── Main ────────────────────────────────────────────────────────────
main() {
    trap _renew_cleanup EXIT INT TERM HUP
    ssl_init_log
    ssl_log INFO "=== 自动续期扫描开始（模式：${RENEW_MODE}）==="
    ssl_detect_os

    # Acquire lock
    ssl_acquire_lock

    if ! renew_should_run; then
        exit 0
    fi

    if ssl_renew_managed_certificates; then
        renew_clear_retry_state
        ssl_log INFO "=== 自动续期扫描成功结束 ==="
        exit 0
    fi

    renew_record_failure
    ssl_log ERROR "=== 自动续期扫描结束，存在失败项 ==="
    exit 1
}

if [[ "${SSL_RENEW_NO_MAIN:-0}" != "1" ]]; then
    main "$@"
fi
