#!/usr/bin/env bash
set -euo pipefail
[[ $(readlink /proc/self/ns/net) != "$(readlink /proc/1/ns/net)" ]] || {
    echo 'Run: unshare --net bash tests/test_nftables.sh' >&2; exit 1;
}
repo_dir=$(cd "$(dirname "$0")/.." && pwd)
test_dir=$(mktemp -d /tmp/vps-mgr-nft-test.XXXXXXXX)
peer_pid="" server_pid=""
cleanup_test() {
    [[ -z "$server_pid" ]] || kill "$server_pid" 2>/dev/null || true
    [[ -z "$peer_pid" ]] || kill "$peer_pid" 2>/dev/null || true
    [[ $test_dir == /tmp/vps-mgr-nft-test.* ]] && rm -rf "$test_dir"
}
trap cleanup_test EXIT
# Redirect every persistent path touched by the real firewall/quota functions.
# shellcheck source=/dev/null
source <(sed \
    -e '/^main "\$@"$/d' \
    -e "s|/run/|$test_dir/run/|g" \
    -e "s|^readonly WORK_DIR=.*|readonly WORK_DIR=\"$test_dir/state\"|" \
    -e "s|^readonly FW_CONF=.*|readonly FW_CONF=\"$test_dir/rules.nft\"|" \
    -e "s|^readonly FW_PENDING=.*|readonly FW_PENDING=\"$test_dir/pending\"|" \
    -e "s|^readonly FW_LOCK=.*|readonly FW_LOCK=\"$test_dir/lock\"|" \
    "$repo_dir/vps-mgr.sh")
mkdir -p "$test_dir/run"
log_message() { :; }
_fw_install_unit() { :; }
install_quota_services() { :; }
fail_enable=0 fail_timer=0
systemd-run() { (( fail_timer == 0 )) && touch "$test_dir/timer"; }
systemctl() {
    case "$1" in
        is-active)
            [[ $* == *quota-check.timer* ]] || [[ $* == *vps-mgr-firewall-revert.timer* && -f "$test_dir/timer" ]] ;;
        is-enabled) [[ -f "$test_dir/enabled" ]] ;;
        enable) (( fail_enable == 0 )) && touch "$test_dir/enabled" ;;
        disable) rm -f "$test_dir/enabled" ;;
        stop) rm -f "$test_dir/timer" ;;
        *) printf 'Unexpected service write: %s\n' "$*" >&2; return 99 ;;
    esac
}
get_current_ssh_port() { echo 22; }
assert() { "$@" || { printf 'FAIL: %s\n' "$*" >&2; exit 1; }; }
SSH_CONNECTION='192.0.2.2 10000 192.0.2.1 22'
export SSH_CONNECTION
assert test "$(_fw_show_status)" = '   nftables 尚未初始化（菜单 1 或菜单 5 → 1）'
# Never report completion when rollback scheduling or boot persistence fails.
fail_timer=1
if do_init_firewall </dev/null; then echo 'Missing rollback timer accepted'; exit 1; fi
fail_timer=0 fail_enable=1
if do_init_firewall </dev/null; then echo 'Boot enable failure accepted'; exit 1; fi
if nft list table inet "$FW_TABLE" >/dev/null 2>&1; then echo 'Failed setup left rules'; exit 1; fi
assert test ! -e "$FW_CONF"
assert test ! -e "$FW_PENDING"
fail_enable=0
# The real entry point completes in one session without reading stdin.
do_init_firewall </dev/null
assert test ! -e "$FW_PENDING"
assert test ! -e "$test_dir/timer"
assert systemctl is-enabled --quiet "$FW_SERVICE.service"
[[ $(_fw_show_status) == *开机恢复已启用* ]] || exit 1
status=$(_fw_show_status | sed -E 's/\x1B\[[0-9;]*m//g')
[[ $status == *'nftables 运行中'*'策略 DROP'* && $status == *'SSH       ● 22'*'开放端口  无额外放行'* ]] || exit 1
[[ $status != *TCP* && $status != *UDP* && $status != *已暂停* && $status != *ssh_ports* ]] || exit 1
assert test "$(stat -c %a "$FW_CONF")" = 600
# Early /tmp mounting must not hide the temporary rules used for boot restore.
(
    mktemp() {
        local temporary
        if (( $# == 0 )); then
            temporary=$(command mktemp) || return 1
            rm -f "$temporary"
            printf '%s\n' "$temporary"
        else command mktemp "$@"; fi
    }
    nft delete table inet "$FW_TABLE"
    _fw_ensure
    assert _fw_has_element ssh_ports 22
    assert test -z "$(find "$test_dir/run" -name 'vps-mgr-restore.*' -print)"
)
# Repair a beta.1 interruption/disabled boot unit without replacing live rules.
printf 'old-confirmation-token\n%s\n' "$SSH_CONNECTION" > "$FW_PENDING"
systemctl disable "$FW_SERVICE.service"
before=$(nft list table inet "$FW_TABLE")
do_init_firewall </dev/null
assert test "$before" = "$(nft list table inet "$FW_TABLE")"
assert test ! -e "$FW_PENDING"
assert systemctl is-enabled --quiet "$FW_SERVICE.service"
nft add table inet unrelated_test
open_firewall_port 24073
open_firewall_port 24073
assert _fw_has_element tcp_ports 24073
assert _fw_has_element udp_ports 24073
status=$(_fw_show_status | sed -E 's/\x1B\[[0-9;]*m//g')
[[ $status == *'24073(t/u)'* ]] || exit 1

mkdir -p "$QUOTA_DIR"
printf '24073|test|104857600|-|0\n24074|socks|104857600|-|0\n' > "$QUOTA_CONFIG"
: > "$QUOTA_DATA"
quota_init
assert test "$(quota_get_port_bytes 24073)" = '0 0'
_sbx_socks_fw_apply 24074 192.0.2.2 2001:db8::2
before=$(nft -j list set inet "$FW_TABLE" tcp_ports)
if printf 'flush set inet %s tcp_ports\nadd element inet %s nonexistent { 9999 }\n' "$FW_TABLE" "$FW_TABLE" |
    _fw_apply >/dev/null 2>&1; then echo 'Invalid batch accepted' >&2; exit 1; fi
assert test "$before" = "$(nft -j list set inet "$FW_TABLE" tcp_ports)"

# Real IPv4/IPv6 packets from another disposable network namespace.
unshare --net sleep 55 &
peer_pid=$!
for _ in {1..50}; do
    [[ $(readlink "/proc/$peer_pid/ns/net") != "$(readlink /proc/self/ns/net)" ]] && break
    sleep 0.02
done
ip link set lo up
ip link add nft-test0 type veth peer name nft-test1
ip link set nft-test1 netns "$peer_pid"
ip addr add 192.0.2.1/24 dev nft-test0
ip -6 addr add 2001:db8::1/64 dev nft-test0 nodad
ip link set nft-test0 up
nsenter -t "$peer_pid" -n ip addr add 192.0.2.2/24 dev nft-test1
nsenter -t "$peer_pid" -n ip -6 addr add 2001:db8::2/64 dev nft-test1 nodad
nsenter -t "$peer_pid" -n ip link set nft-test1 up
ping_burst() {
    nsenter -t "$peer_pid" -n python3 - <<'PY'
import concurrent.futures
import subprocess

for family, address in (("4", "192.0.2.1"), ("6", "2001:db8::1")):
    def probe(_):
        return subprocess.run(
            ["ping", "-" + family, "-n", "-c", "1", "-W", "1", address],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        ).returncode == 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=10) as pool:
        received = sum(pool.map(probe, range(10)))
    assert received == 10, f"IPv{family}: only {received}/10 independent Ping probes passed"
PY
}
# Independent requests must not share the old 1/s bucket; one continuous Ping
# would miss this regression because established conntrack entries bypass it.
ping_burst
for family in 4 6; do
    address=192.0.2.2 target=192.0.2.1
    [[ $family == 4 ]] || { address=2001:db8::2; target=2001:db8::1; }
    _fw_element add "block$family" "$address"
    if nsenter -t "$peer_pid" -n ping "-$family" -n -c 1 -W 0.2 "$target" >/dev/null; then
        echo "IPv$family Ping bypassed blacklist" >&2; exit 1
    fi
    _fw_element delete "block$family" "$address"
done
python3 -c 'import socket,time
s=socket.socket(socket.AF_INET6,socket.SOCK_DGRAM)
s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,0)
s.bind(("::",24073))
t=socket.socket(socket.AF_INET6,socket.SOCK_STREAM)
t.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,0)
t.bind(("::",24074)); t.listen(32)
m=socket.socket(socket.AF_INET6,socket.SOCK_STREAM)
m.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,0)
m.bind(("::",24076)); m.listen(32)
c=socket.socket(socket.AF_INET,socket.SOCK_STREAM)
c.bind(("0.0.0.0",24077)); c.listen(32)
x=socket.socket(socket.AF_INET6,socket.SOCK_STREAM)
x.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,0)
x.bind(("::",5201)); x.listen(32)
time.sleep(50)' &
server_pid=$!
(
    systemctl() { [[ $1 != show ]] || printf '%s\n' "$server_pid"; }
    assert _tcping_wait_listening 24077
    if _tcping_listening 24078; then echo 'Missing TCPing listener accepted'; exit 1; fi
    systemctl() { [[ $1 != show ]] || printf '1\n'; }
    if _tcping_listening 24077; then echo 'Another process listener accepted as TCPing'; exit 1; fi
)
send_packet() {
    nsenter -t "$peer_pid" -n python3 -c 'import socket,sys
v6=sys.argv[1]=="6"
s=socket.socket(socket.AF_INET6 if v6 else socket.AF_INET,socket.SOCK_DGRAM)
s.bind(("2001:db8::2" if v6 else "192.0.2.2",30001))
s.sendto(b"quota-test",("2001:db8::1" if v6 else "192.0.2.1",int(sys.argv[2])))' "$1" "${2:-24073}"
    sleep 0.1
}
# The speed-test timeout must not block an independent SSH or TCPing listener.
nsenter -t "$peer_pid" -n ip addr add 192.0.2.3/24 dev nft-test1
nsenter -t "$peer_pid" -n ip -6 addr add 2001:db8::3/64 dev nft-test1 nodad preferred_lft 0
connect_5201() {
    nsenter -t "$peer_pid" -n python3 -c 'import socket,sys
source="2001:db8::3" if ":" in sys.argv[1] else "192.0.2.3"
try: socket.create_connection((sys.argv[1],5201),timeout=0.5,source_address=(source,0)).close()
except OSError: sys.exit(1)' "$1"
}
if connect_5201 192.0.2.1; then echo "Unexpected speed-test access"; exit 1; fi
# Repairing an already-running v2.0.7 table only changes its old guard.
handle=$(nft -sa list chain inet "$FW_TABLE" input | awk '/tcp dport 5201 / {print $NF}')
nft "replace rule inet $FW_TABLE input handle $handle tcp dport 5201 tcp dport != @test_tcp tcp dport != @tcp_ports counter drop"
do_init_firewall </dev/null
for dedicated in ssh_ports tcping_ports; do
    _fw_element add "$dedicated" 5201
    assert connect_5201 192.0.2.1
    assert connect_5201 2001:db8::1
    _fw_element delete "$dedicated" 5201
done
send_packet 4
read -r bytes4 _ < <(quota_get_port_bytes 24073)
assert test "$bytes4" -gt 0
send_packet 6
read -r bytes6 _ < <(quota_get_port_bytes 24073)
assert test "$bytes6" -gt "$bytes4"
quota_pause_port 24073 manual
open_firewall_port 24073
send_packet 4
send_packet 6
read -r paused_bytes _ < <(quota_get_port_bytes 24073)
assert test "$paused_bytes" = "$bytes6"
quota_resume_port 24073
send_packet 4
read -r resumed_bytes _ < <(quota_get_port_bytes 24073)
assert test "$resumed_bytes" -gt "$paused_bytes"

connect_socks() {
    nsenter -t "$peer_pid" -n python3 -c 'import socket,sys
s=socket.socket(socket.AF_INET6 if sys.argv[1]=="6" else socket.AF_INET)
s.settimeout(0.3)
try: s.connect(("2001:db8::1" if sys.argv[1]=="6" else "192.0.2.1",24074))
except OSError: sys.exit(1)' "$1"
}
assert connect_socks 4
assert connect_socks 6
# Manually opening UDP must not bypass the SOCKS source restrictions.
open_firewall_port 24074
read -r socks_before _ < <(quota_get_port_bytes 24074)
send_packet 4 24074
read -r socks4 _ < <(quota_get_port_bytes 24074)
assert test "$socks4" -gt "$socks_before"
send_packet 6 24074
read -r socks6 _ < <(quota_get_port_bytes 24074)
assert test "$socks6" -gt "$socks4"
_fw_element add tcping_ports 24076
nsenter -t "$peer_pid" -n python3 -c 'import socket
s=socket.socket(); s.settimeout(0.3)
try: s.connect(("192.0.2.1",22))
except OSError: pass
s.close()
for family, address in ((socket.AF_INET,"192.0.2.1"),(socket.AF_INET6,"2001:db8::1")):
    connections=[]
    for index in range(4):
        s=socket.socket(family); s.settimeout(0.3); connections.append(s)
        try: s.connect((address,24076))
        except TimeoutError: assert index == 3, "TCPing blocked an allowed connection"
        else: assert index < 3, "TCPing connection limit bypassed"
    for s in connections: s.close()'
# Sourced above; the later definition only injects a persistence failure.
# shellcheck disable=SC2218
_fw_persist
_sbx_socks_fw_apply 24074 192.0.2.2
open_firewall_port 24074
if connect_socks 6; then echo 'IPv6 bypassed SOCKS ACL' >&2; exit 1; fi
read -r socks_before _ < <(quota_get_port_bytes 24074)
send_packet 6 24074
read -r socks_after _ < <(quota_get_port_bytes 24074)
assert test "$socks_after" = "$socks_before"
_sbx_socks_fw_apply 24074
if connect_socks 4; then echo 'Empty SOCKS ACL allowed access' >&2; exit 1; fi
read -r socks_before _ < <(quota_get_port_bytes 24074)
send_packet 4 24074
read -r socks_after _ < <(quota_get_port_bytes 24074)
assert test "$socks_after" = "$socks_before"

# Native sets supersede existing conntrack ACCEPT, including global allowlists.
_fw_element add allow4 192.0.2.2
_fw_element add block4 192.0.2.2
send_packet 4
assert test "$(quota_get_port_bytes 24073)" = "$resumed_bytes 0"
_fw_element delete block4 192.0.2.2
printf 'add element inet %s cn4 { 192.0.2.0/24 }\nadd element inet %s cn6 { 2001:db8::/32 }\n' "$FW_TABLE" "$FW_TABLE" | _fw_apply
_fw_element add cn_ports 24073
send_packet 4
send_packet 6
assert test "$(quota_get_port_bytes 24073)" = "$resumed_bytes 0"
_fw_element delete cn_ports 24073

# Policy changes and a genuine base-chain rebuild retain service restrictions,
# quota counters and rules in unrelated tables, with no reboot/reconnect prompt.
before=$(quota_get_port_bytes 24073)
_fw_set_policy accept
assert test "$(nft -j list chain inet "$FW_TABLE" input | jq -r '.nftables[].chain?.policy // empty')" = accept
_fw_set_policy drop
_fw_element add cn_ports 24073
_fw_rebuild </dev/null
_fw_rebuild </dev/null
for limiter in ssh_rate4 ssh_rate6 tcping4 tcping6; do
    assert nft list set inet "$FW_TABLE" "$limiter" >/dev/null
done
assert test "$(quota_get_port_bytes 24073)" = "$before"
assert _fw_has_element cn_ports 24073
assert _fw_has_element tcping_ports 24076
assert nft list set inet "$FW_TABLE" sk_24074_4
assert nft list table inet unrelated_test
_fw_element delete cn_ports 24073
ssh_handle=$(nft -j list chain inet "$FW_TABLE" input | jq -r '.nftables[].rule? |
    select(any(.expr[]?; .match.right? == "@ssh_ports") and any(.expr[]?; has("accept"))) | .handle' | tail -1)
if _fw_delete_rule input "$ssh_handle"; then echo 'SSH rule was deleted'; exit 1; fi
if _fw_remove_port 22; then echo 'SSH port was cleared'; exit 1; fi
nft add rule inet "$FW_TABLE" input tcp dport 24080 counter accept
handle=$(nft -j list chain inet "$FW_TABLE" input | jq -r '[.nftables[].rule? | select(.!=null)]|last|.handle')
_fw_delete_rule input "$handle"
if nft -j list chain inet "$FW_TABLE" input | jq -e --argjson h "$handle" '.nftables[].rule? | select(.handle==$h)' >/dev/null; then exit 1; fi

# A separate Fail2Ban-like native table can still reject an open service.
nft add chain inet unrelated_test ban '{ type filter hook input priority -1; policy accept; }'
nft add rule inet unrelated_test ban ip saddr 192.0.2.2 udp dport 24073 drop
send_packet 4
assert test "$(quota_get_port_bytes 24073)" = "$resumed_bytes 0"
persist_function=$(declare -f _fw_persist)
_fw_persist() { return 1; }
if _fw_element add tcp_ports 9999; then echo 'Persistence failure hidden'; exit 1; fi
if _fw_has_element tcp_ports 9999; then echo 'Failed change not rolled back'; exit 1; fi
assert test "$(quota_get_port_bytes 24073)" = "$resumed_bytes 0"
eval "$persist_function"

_quota_commit_port 24073 "$(date +%Y-%m)"
quota_pause_port 24073 manual
_fw_test_mode
assert _fw_has_element test_tcp 5201
assert _fw_has_element test_udp 5201
assert test -n "$(_fw_test_deadline)"
for set in test_tcp test_udp; do
    nft -j list set inet "$FW_TABLE" "$set" | jq -e '
        .nftables[].set? | select(.name != null) | .timeout as $default |
        any(.elem[]?;
            .elem.val == 5201 and (.elem.timeout // $default) == 7200 and .elem.expires > 7100)' >/dev/null
done
if nft list set inet "$FW_TABLE" test_ping >/dev/null 2>&1; then
    echo 'New installations still create a temporary ICMP bypass' >&2; exit 1
fi
status=$(_fw_show_status | sed -E 's/\x1B\[[0-9;]*m//g')
[[ $status == *'5201(t/u)[测试]'* && $status == *'24076(t)[TCPing]'* ]] || exit 1
assert test "$(quota_get_port_bytes 24073)" = "$resumed_bytes 0"
# Revoking an old broad ICMP opening must also work with the new toggle.
nft add set inet "$FW_TABLE" test_ping '{ type nf_proto; flags timeout; timeout 2h; }'
nft add element inet "$FW_TABLE" test_ping '{ ipv4 timeout 2h, ipv6 timeout 2h }'
_fw_test_mode
if _fw_has_element test_tcp 5201 || _fw_has_element test_udp 5201 ||
    _fw_has_element test_ping ipv4 || _fw_has_element test_ping ipv6; then
    echo 'Closing speed test left a temporary opening' >&2; exit 1
fi
# Remove the earlier allowlist so it cannot conceal a Ping regression.
_fw_element delete allow4 192.0.2.2
ping_burst
_fw_test_mode
if _fw_has_element test_ping ipv4 || _fw_has_element test_ping ipv6; then
    echo 'Speed test reopened a legacy ICMP bypass' >&2; exit 1
fi
# Check real kernel expiry without waiting two hours; the configured 2h value
# was verified above. Ordinary Ping must remain available after expiry.
{
    for set in test_tcp test_udp; do
        printf 'flush set inet %s %s\nadd element inet %s %s { 5201 timeout 100ms }\n' \
            "$FW_TABLE" "$set" "$FW_TABLE" "$set"
    done
} | _fw_apply
sleep 0.2
if _fw_has_element test_tcp 5201 || _fw_has_element test_udp 5201; then
    echo 'Temporary speed-test port did not expire' >&2; exit 1
fi
ping_burst
_fw_test_mode
# Simulate lost kernel rules/reboot; persisted ACL and paused state survive,
# temporary ports stay closed, baseline resets without losing accrued traffic.
sed -i 's/ tcp dport != @ssh_ports tcp dport != @tcping_ports counter drop/ counter drop/' "$FW_CONF"
nft delete table inet "$FW_TABLE"
[[ $(_fw_show_status) == *已有保存配置*规则未加载* ]] || exit 1
fail_enable=1
if do_init_firewall </dev/null; then echo 'Restore enable failure accepted'; exit 1; fi
assert test -s "$FW_CONF"
if nft list table inet "$FW_TABLE" >/dev/null 2>&1; then echo 'Failed restore left rules'; exit 1; fi
fail_enable=0
do_init_firewall </dev/null
assert systemctl is-enabled --quiet "$FW_SERVICE.service"
assert test ! -e "$FW_PENDING"
ping_burst
_fw_element add ssh_ports 5201
assert connect_5201 192.0.2.1
_fw_element delete ssh_ports 5201
quota_init
assert _fw_has_element paused_ports 24073
[[ $(_fw_show_status) == *已暂停*24073* ]] || exit 1
if _fw_has_element test_tcp 5201; then echo 'Temporary opening persisted' >&2; exit 1; fi
assert test "$(quota_get_port_bytes 24073)" = '0 0'
_quota_commit_port 24073 "$(date +%Y-%m)"
read -r _ _ _ total_in _ paused _ < <(_quota_read_data 24073)
assert test "$total_in" = "$resumed_bytes"
assert test "$paused" = 1
assert nft list table inet unrelated_test
_fw_element add tcping_ports 24073
_fw_element add cn_ports 24073
_fw_remove_port 24073
if _fw_has_element tcp_ports 24073 || _fw_has_element tcping_ports 24073 || _fw_has_element cn_ports 24073; then
    echo 'Port cleanup missed a dedicated set' >&2; exit 1
fi
_state_locked _quota_forget 24073
if _fw_has_element paused_ports 24073 || nft list counter inet "$FW_TABLE" q24073_in >/dev/null 2>&1 ||
    grep -q '^24073|' "$QUOTA_CONFIG" "$QUOTA_DATA"; then
    echo 'Deleted quota retained state' >&2; exit 1
fi
(
    nft() { return 1; }
    [[ $(_fw_show_status) == *无法读取*CAP_NET_ADMIN* ]] || exit 1
)
echo 'PASS: setup/recovery/rollback, dual-stack Ping bursts and blacklists, speed-test expiry, ACLs, counters, scoped ownership'
