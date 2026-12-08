#!/usr/bin/env bash
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT
export SSL_CERT_BASE="$TEST_TMP/live"
export SSL_CERTBOT_CONFIG_DIR="$TEST_TMP/config"
SSL_CERTBOT_NO_MAIN=1
source "$PROJECT_ROOT/src/ssl-certbot.sh"
trap - EXIT INT TERM HUP
trap 'rm -rf "$TEST_TMP"' EXIT
ssl_log() { printf '%s\n' "$*"; }
ssl_acquire_lock() { :; }
mkdir -p "$SSL_CERT_BASE/a.example.com" "$SSL_CERT_BASE/b.example.com" "$SSL_CERT_BASE/_wildcard_example.com"
touch "$SSL_CERT_BASE/a.example.com/fullchain.pem" "$SSL_CERT_BASE/b.example.com/fullchain.pem" "$SSL_CERT_BASE/_wildcard_example.com/fullchain.pem"
calls="$TEST_TMP/deleted"
ssl_remove_cert() { printf '%s\n' "$1" >> "$calls"; [[ "$1" != "${fail_domain:-}" ]]; }
check() { if ! "$@"; then echo "FAIL: $*"; exit 1; fi; }

if ! ssl_cmd_remove <<< $'1 3 1\nyes' > "$TEST_TMP/output"; then
    echo 'FAIL: multi-selection is not accepted'; exit 1
fi
check test "$(cat "$calls")" = $'*.example.com\nb.example.com'
echo 'PASS: multi-select deletes only selected domains and deduplicates'
: > "$calls"
ssl_cmd_remove <<< $'all\nyes' > "$TEST_TMP/output"
check test "$(wc -l < "$calls" | tr -d ' ')" = 3
echo 'PASS: all selects every listed certificate'
for input in $'1 99\nyes' $'1 ../../bad\nyes' $'1 9999999999999999999999999\nyes' $'1\nno' '' ; do
    : > "$calls"
    if ssl_cmd_remove <<< "$input" > "$TEST_TMP/output"; then :; fi
    check test ! -s "$calls"
done
echo 'PASS: invalid selection, cancellation and empty input delete nothing'
: > "$calls"
fail_domain=a.example.com
if ssl_cmd_remove <<< $'all\nyes' > "$TEST_TMP/output"; then echo 'FAIL: partial failure reported success'; exit 1; fi
check test "$(wc -l < "$calls" | tr -d ' ')" = 3
echo 'PASS: one failure does not prevent remaining selected deletions'
unset fail_domain
: > "$calls"
ssl_cmd_remove b.example.com <<< yes > "$TEST_TMP/output"
check test "$(cat "$calls")" = b.example.com
echo 'PASS: single-domain CLI remains compatible'

ssl_cert_status() { echo COMBINED_STATUS; }
ssl_cmd_logs() { echo LOGS; }
ssl_cmd_help() { echo HELP; }
output=$(ssl_interactive_menu <<< $'2\n3\n4\n0')
check test "$(printf '%s' "$output" | grep -c 'SSL 证书管理')" = 4
check grep -q COMBINED_STATUS <<< "$output"
check grep -q LOGS <<< "$output"
check grep -q HELP <<< "$output"
if [[ "$output" == *'查看证书列表'* || "$output" == *'查看证书状态'* ]]; then echo 'FAIL: duplicate menu entries'; exit 1; fi
echo 'PASS: combined view, logs and help return to the menu'
ssl_interactive_menu < /dev/null > "$TEST_TMP/output"
echo 'PASS: EOF exits the menu cleanly'

if (
    source "$PROJECT_ROOT/src/cert.sh"
    ssl_validation_method() { printf http; }
    ssl_remove_network_mode() { touch "$TEST_TMP/metadata-removed"; }
    rm() { return 1; }
    if ssl_remove_cert a.example.com yes > "$TEST_TMP/output"; then exit 1; fi
    [[ ! -e "$TEST_TMP/metadata-removed" ]]
); then
    echo 'PASS: filesystem deletion failure preserves metadata and returns failure'
else
    echo 'FAIL: filesystem deletion failure reported success or removed metadata'; exit 1
fi

# Menu loop & lock release across apply/remove/cf-menu
(
    release_count=0
    ssl_release_lock() { release_count=$((release_count + 1)); }
    ssl_cmd_apply() { return 1; }
    ssl_cmd_remove() { return 0; }
    ssl_cf_cmd_rebind() { return 1; }
    loop_out=$(ssl_interactive_menu <<< $'1\n\n1\nfail.example.com\n5\n8\n6\n0\n0')
    check test "$(printf '%s' "$loop_out" | grep -c 'SSL 证书管理')" = 5
    check grep -q 'Cloudflare 账号管理' <<< "$loop_out"
    # Note: command substitution runs in a subshell, verify release via marker file below
) || exit 1

release_log="$TEST_TMP/releases"
(
    ssl_release_lock() { echo released >> "$release_log"; }
    ssl_cmd_apply() { return 1; }
    ssl_cmd_remove() { return 0; }
    ssl_cf_cmd_rebind() { return 1; }
    ssl_interactive_menu <<< $'1\n\n1\nfail.example.com\n5\n8\n6\n0\n0' > /dev/null
)
check test "$(wc -l < "$release_log" | tr -d ' ')" -ge 4
echo 'PASS: main menu returns after apply, remove, and cf-menu and releases locks'

# Status view quick-renew tests (expired, within 30d, and >30d valid)
quick_root="$TEST_TMP/quick-renew"
rm -rf "$SSL_CERT_BASE"/*
mkdir -p "$quick_root/bin" "$SSL_CERT_BASE/expired.example.com" "$SSL_CERT_BASE/soon.example.com" "$SSL_CERT_BASE/fresh.example.com"
for d in expired.example.com soon.example.com fresh.example.com; do
    printf 'cert-%s\n' "$d" > "$SSL_CERT_BASE/$d/fullchain.pem"
    printf 'key-%s\n' "$d" > "$SSL_CERT_BASE/$d/privkey.pem"
done
cat > "$quick_root/bin/openssl" <<'EOF'
#!/usr/bin/env bash
file="" checkend="" prev=""
for arg in "$@"; do
    case "$prev" in
        -in) file="$arg" ;;
        -checkend) checkend="$arg" ;;
    esac
    prev="$arg"
done
if [[ -n "$checkend" ]]; then
    case "$file" in
        *expired.example.com*) exit 1 ;;
        *soon.example.com*)
            [[ "$checkend" == "0" ]] && exit 0 || exit 1
            ;;
        *fresh.example.com*) exit 0 ;;
    esac
fi
exit 0
EOF
chmod +x "$quick_root/bin/openssl"

renew_calls="$TEST_TMP/quick-renew-calls"
(
    PATH="$quick_root/bin:$PATH"
    : > "$renew_calls"
    ssl_cert_status() { echo STATUS_SHOWN; }
    ssl_release_lock() { echo released >> "$renew_calls"; }
    ssl_cmd_renew() {
        if [[ -z "${1:-}" ]]; then
            echo "RENEW_ALL" >> "$renew_calls"
        else
            echo "RENEW:$1" >> "$renew_calls"
        fi
    }

    # Verify list excludes fresh.example.com, and choosing '1' renews first item only
    out1=$(ssl_interactive_menu <<< $'2\n1\n0')
    check grep -q 'expired.example.com' <<< "$out1"
    check grep -q 'soon.example.com' <<< "$out1"
    if grep -q 'fresh.example.com' <<< "$out1"; then
        echo 'FAIL: fresh certificate appeared in quick-renew list'; exit 1
    fi
    check test "$(printf '%s' "$out1" | grep -c 'SSL 证书管理')" = 2
    check grep -q 'RENEW:expired.example.com' "$renew_calls"
    if grep -q 'RENEW:soon.example.com' "$renew_calls"; then
        echo 'FAIL: unselected certificate was renewed'; exit 1
    fi

    # Verify 'all' invokes batch renew and returns to main menu
    : > "$renew_calls"
    out_all=$(ssl_interactive_menu <<< $'2\nall\n0')
    check test "$(printf '%s' "$out_all" | grep -c 'SSL 证书管理')" = 2
    check grep -q 'RENEW_ALL' "$renew_calls"
    check grep -q 'released' "$renew_calls"

    # Verify '0', empty input, and invalid index trigger zero renewals
    : > "$renew_calls"
    out_cancel=$(ssl_interactive_menu <<< $'2\n0\n2\n\n2\n99\n0')
    check test "$(printf '%s' "$out_cancel" | grep -c 'SSL 证书管理')" = 4
    if grep -q 'RENEW' "$renew_calls"; then
        echo 'FAIL: cancellation or invalid selection triggered renewal'; exit 1
    fi
) || exit 1
echo 'PASS: status quick-renew filters renewable certs, supports index/all/cancel, and returns to menu'
