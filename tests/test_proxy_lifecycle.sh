#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd "$(dirname "$0")/.." && pwd)
test_dir=$(mktemp -d /tmp/vps-mgr-lifecycle.XXXXXXXX)
trap '[[ $test_dir == /tmp/vps-mgr-lifecycle.* ]] && rm -rf "$test_dir"' EXIT
# All installed paths and systemd calls are local fixtures.
# shellcheck source=/dev/null
source <(sed -e '/^main "\$@"$/d' -e "s|/etc/|$test_dir/etc/|g" \
    -e "s|/usr/local/|$test_dir/usr/local/|g" -e "s|/opt/proxy-manager|$test_dir/state|g" \
    -e "s|/run/|$test_dir/run/|g" "$repo_dir/vps-mgr.sh")
units=$test_dir/etc/systemd/system
mkdir -p "$units" "$test_dir/usr/local/bin" "$WORK_DIR" "$test_dir/run"
assert() { "$@" || { echo "FAIL: $*" >&2; exit 1; }; }
reject() { if "$@"; then echo "FAIL: accepted $*" >&2; exit 1; fi; }
log_message() { :; }
sleep() { :; }
clear() { :; }
chown() { :; }
userdel() { echo userdel >> "$test_dir/actions"; return 99; }
curl() { echo curl >> "$test_dir/actions"; return 99; }
systemctl() {
    case "$1" in
        cat) [[ -f "$units/$2" ]] ;;
        show) if [[ -f "$units/${*: -1}" ]]; then echo loaded; else echo not-found; fi ;;
        list-units) : ;;
        is-active) [[ -e "$test_dir/active" ]] ;;
        is-enabled) [[ -e "$test_dir/enabled" ]] ;;
        *) echo "$*" >> "$test_dir/actions"; [[ $1 != "${fail_action:-}" ]] ;;
    esac
}
: > "$test_dir/actions"
printf '%s\n' '#!/bin/sh' 'echo "realm 2.9.6"' > "$REALM_BIN"
chmod 755 "$REALM_BIN"
printf '[Service]\nExecStart=%s --listen 127.0.0.1:443\n' "$REALM_BIN" > "$units/realm-other.service"
status=$(check_service_status realm "$REALM_BIN")
[[ $status == *未托管* && $status != *服务丢失* ]] || { echo "FAIL: external realm reported as $status"; exit 1; }
mv "$units/realm-other.service" "$REALM_SERVICE_FILE"
assert grep -q 未托管 <<< "$(check_service_status realm "$REALM_BIN")"
mv "$REALM_SERVICE_FILE" "$units/realm-other.service"
mkdir -p "$REALM_CONFIG_DIR"
echo '{"endpoints":[]}' > "$REALM_CONFIG_FILE"
echo '{}' > "$REALM_META_FILE"
assert grep -q 服务丢失 <<< "$(check_service_status realm "$REALM_BIN")"
create_realm_service_file
assert grep -q 已禁用 <<< "$(check_service_status realm "$REALM_BIN")"
touch "$test_dir/enabled"
assert grep -q 已停止 <<< "$(check_service_status realm "$REALM_BIN")"
(
    # Realm 2.9.6 exits zero with no endpoints. Installation must still reach the rule prompt.
    _fw_ensure() { :; }
    get_latest_github_release() { echo v2.9.6; }
    install_service() { :; }
    install_realm <<< 0 > "$test_dir/empty-install"
    assert grep -q 是否立即添加转发规则 "$test_dir/empty-install"
    assert grep -Fxq Restart=on-failure "$REALM_SERVICE_FILE"
    assert grep -q 无转发规则 <<< "$(check_service_status realm "$REALM_BIN")"
    reject grep -Eq '^(start|restart) realm' "$test_dir/actions"
    : > "$test_dir/actions"
    # Applying an empty configuration repairs an old unit for subsequent boots.
    sed -i 's/^Restart=on-failure$/Restart=always/' "$REALM_SERVICE_FILE"
    sed -i '/^RestartSec=/a LimitCORE=0' "$REALM_SERVICE_FILE"
    manage_services restart realm
    assert grep -Fxq Restart=on-failure "$REALM_SERVICE_FILE"
    assert grep -Fxq LimitCORE=0 "$REALM_SERVICE_FILE"
    assert grep -Fxq daemon-reload "$test_dir/actions"
    : > "$test_dir/actions"
)
touch "$test_dir/active"
assert grep -q 运行中 <<< "$(check_service_status realm "$REALM_BIN")"
# A local override can replace the executable even when the base unit is unchanged.
mkdir "$REALM_SERVICE_FILE.d"
printf '[Service]\nExecStart=\nExecStart=/opt/custom/relay\n' > "$REALM_SERVICE_FILE.d/override.conf"
assert grep -q 未托管 <<< "$(check_service_status realm "$REALM_BIN")"
reject manage_services restart realm
assert test ! -s "$test_dir/actions"
printf '[Service]\nLimitNOFILE=65536\n' > "$REALM_SERVICE_FILE.d/override.conf"
assert grep -q 运行中 <<< "$(check_service_status realm "$REALM_BIN")"
cp "$REALM_BIN" "$SNELL_BIN"
create_snell_template_service
assert grep -q 已停止 <<< "$(check_service_status snell "$SNELL_BIN" 2>"$test_dir/errors")"
assert test ! -s "$test_dir/errors"

# A stale update cache or a menu choice must never claim another proxy installation.
mv "$REALM_SERVICE_FILE" "$test_dir/managed"
mv "$units/realm-other.service" "$REALM_SERVICE_FILE"
mv "$SNELL_SERVICE_FILE" "$test_dir/template"
cp "$REALM_BIN" "$SBX_BIN"
printf '[Service]\nExecStart=/usr/bin/sing-box run\n' > "$units/sing-box.service"
printf 'realm:v9.0.0\nsnell:v5.0.2\n' > "$UPDATE_CHECK_CACHE"
manage_services restart all
reject manage_services restart realm
assert test -z "$(get_cached_latest_version realm)"
reject update_service realm
reject update_service sing-box
reject update_service snell
_do_uninstall_menu <<< $'3\ny' || true
_do_uninstall_menu <<< $'2\ny' || true
assert test -f "$REALM_BIN"
assert test -f "$SBX_BIN"
assert test ! -s "$test_dir/actions"
mv "$test_dir/managed" "$REALM_SERVICE_FILE"
mv "$test_dir/template" "$SNELL_SERVICE_FILE"

# Menu 16 and the daily check agree on ordering, with or without a v prefix.
for old in v2.9.5 2.9.6 v2.9.6 v2.9.7-beta.1 invalid; do
    printf 'realm:%s\n' "$old" > "$UPDATE_CHECK_CACHE"
    assert test -z "$(get_cached_latest_version realm)"
done
printf 'realm:v2.10.0\n' > "$UPDATE_CHECK_CACHE"
assert test "$(get_cached_latest_version realm)" = v2.10.0
(
    curl() { printf '%s\n' '{"tag_name":"v2.9.5","draft":false,"prerelease":false}'; }
    install_service() { echo downgrade >> "$test_dir/actions"; return 1; }
    _do_update_menu <<< 4
    assert test ! -s "$test_dir/actions"
)

# Never mark an unapplied config good. A validation error must not stop a running relay.
cp "$REALM_CONFIG_FILE" "$REALM_CONFIG_FILE.good"
printf 'bad json\n' > "$REALM_CONFIG_FILE"
manage_services start realm
assert grep -q endpoints "$REALM_CONFIG_FILE.good"
reject manage_services restart realm
assert test ! -s "$test_dir/actions"
echo '{"endpoints":[{"listen":"0.0.0.0:20001","remote":"host:80"}]}' > "$REALM_CONFIG_FILE"
(
    echo '{"endpoints":[{"listen":"0.0.0.0:20002","remote":"host:80"}]}' > "$REALM_CONFIG_FILE.good"
    systemctl() {
        case $1 in
            restart) echo restart >> "$test_dir/actions"; grep -q ':20002"' "$REALM_CONFIG_FILE" ;;
            is-active) return 0 ;;
            *) return 99 ;;
        esac
    }
    reject manage_services restart all
    assert cmp "$REALM_CONFIG_FILE" "$REALM_CONFIG_FILE.good"
    assert test "$(wc -l < "$test_dir/actions")" = 2
)
(
    # Removing the final rule must also retire that rule from automatic rollback.
    : > "$test_dir/actions"
    close_firewall_port() { :; }
    _quota_forget() { :; }
    _realm_remove_ports --restart 20002
    assert grep -Fxq 'stop realm.service' "$test_dir/actions"
    assert jq -e '.endpoints == []' "$REALM_CONFIG_FILE"
    assert cmp "$REALM_CONFIG_FILE" "$REALM_CONFIG_FILE.good"
    : > "$test_dir/actions"
    echo '{"endpoints":[{"listen":"0.0.0.0:20003","remote":"host:80"}]}' > "$REALM_CONFIG_FILE"
    fail_action=restart
    reject manage_services restart realm
    assert test "$(cat "$test_dir/actions")" = $'restart realm.service\nstop realm.service'
    assert jq -e '.endpoints == []' "$REALM_CONFIG_FILE"
)
(
    _fw_ensure() { :; }
    get_latest_github_release() { echo v2.9.6; }
    install_service() { :; }
    echo '{"endpoints":[{"listen":"0.0.0.0:20003","remote":"host:80"}]}' > "$REALM_CONFIG_FILE"
    for fail_action in daemon-reload enable start; do
        : > "$test_dir/actions"
        unlink "$test_dir/active" 2>/dev/null || :
        reject install_realm <<< 0 > "$test_dir/install.log"
        reject grep -q 安装完成 "$test_dir/install.log"
        assert grep -q "^$fail_action" "$test_dir/actions"
    done
    # Installing an empty config must not replace the last working rules.
    fail_action=""
    : > "$test_dir/actions"
    mv "$REALM_CONFIG_FILE" "$test_dir/removed"
    printf '%s\n' '{"endpoints":[{"listen":"0.0.0.0:24080","remote":"host:80"}]}' > "$REALM_CONFIG_FILE.good"
    reject install_realm <<< 0 > "$test_dir/install.log"
    assert grep -q 24080 "$REALM_CONFIG_FILE.good"
    assert test ! -e "$REALM_CONFIG_FILE"
    assert test ! -s "$test_dir/actions"
    mv "$test_dir/removed" "$REALM_CONFIG_FILE"
)

# Menu 12 must never offer healthy IPv6 rules for removal or treat missing tools as dead peers.
printf '%s\n' '{"endpoints":[{"listen":"[::]:22443","remote":"[2001:db8::10]:443"}]}' > "$REALM_CONFIG_FILE"
nc() { [[ "$*" == '-z -w 4 2001:db8::10 443' ]]; }
check_realm_dead_forwards <<< n > "$test_dir/probe"
assert grep -Fq '[正常]' "$test_dir/probe"
reject grep -q 确认删除 "$test_dir/probe"
(
    command() { [[ $* != '-v nc' ]] || return 1; builtin command "$@"; }
    socat() { [[ $2 == 'TCP6:[2001:db8::10]:443,connect-timeout=4' ]]; }
    check_realm_dead_forwards <<< n > "$test_dir/probe"
    assert grep -Fq '[正常]' "$test_dir/probe"
)
(
    command() { [[ $* != '-v nc' && $* != '-v socat' ]] || return 1; builtin command "$@"; }
    reject check_realm_dead_forwards <<< y > "$test_dir/probe" 2>&1
    reject grep -q 确认删除 "$test_dir/probe"
    assert jq -e '.endpoints | length == 1' "$REALM_CONFIG_FILE"
)

# Client links must round-trip credentials containing Base64 delimiters.
SERVER_IP=192.0.2.1
mkdir -p "$SBX_ST" "$SBX_ETC"
printf 'H_PORT=443\nH_PW=ab/c+==\nH_OBFS=xy+z/=\nH_SNI=example.test\n' > "$SBX_ST/hy2-443.env"
url=$(_sbx_show_one "$SBX_ST/hy2-443.env" | sed -E 's/\x1B\[[0-9;]*m//g')
python3 - "$url" <<'PY'
import sys, urllib.parse as url
u = url.urlsplit(sys.argv[1])
assert u.hostname == '192.0.2.1' and u.port == 443
assert url.unquote(u.username) == 'ab/c+=='
assert url.parse_qs(u.query)['obfs-password'] == ['xy+z/=']
assert url.unquote(u.fragment).endswith('-hy2-443')
PY

# The final sing-box node has no config to start at boot.
(
    _sbx_ensure_user() { :; }
    unlink "$SBX_ST/hy2-443.env"
    echo '{}' > "$SBX_CONF"
    : > "$test_dir/actions"
    sbx_render
    assert test ! -e "$SBX_CONF"
    assert grep -Fxq 'disable --now sing-box' "$test_dir/actions"
)

# A binary left by a custom relay must lead to the install entry, not a broken management menu.
(
    uname() { echo 'test-kernel'; }
    sysctl() { echo 0; }
    _fw_show_status() { :; }
    _fw_test_deadline() { return 1; }
    _get_bbr_version() { echo v1; }
    get_connection_stats() { echo '0:'; }
    SERVER_IP=192.0.2.1
    SERVER_COUNTRY_CODE=US
    mv "$REALM_BIN" "$test_dir/saved"
    show_menu > "$test_dir/display"
    assert grep -q 'Realm Forwarding.*程序缺失' "$test_dir/display"
    mv "$test_dir/saved" "$REALM_BIN"
    mv "$REALM_CONFIG_DIR" "$test_dir/state-save"
    mv "$REALM_SERVICE_FILE" "$test_dir/old-unit"
    show_menu > "$test_dir/display"
    assert grep -q 'Realm Forwarding.*未托管' "$test_dir/display"
    assert grep -q '安装 Realm' "$test_dir/display"
    reject grep -q '管理 Realm' "$test_dir/display"
    assert _proxy_install_allowed realm
    echo '[Service]' > "$REALM_SERVICE_FILE"
    reject _proxy_install_allowed realm
)
printf 'PASS: ownership, status, safe proxy lifecycle, anti-downgrade, IPv6 and URL round trips\n'
