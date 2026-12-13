#!/usr/bin/env bash
# tests/host-test.sh - end-to-end test on a real, installed sdbx host.
#
#   sudo tests/host-test.sh [slot]          default: the last slot (MAX_SLOTS-1)
#
# Boots a real Firecracker guest in the given slot with --egress and checks
# what tests/check.sh --kernel cannot: the real VMM in its jail and network
# namespace, the live AppArmor rule of tinyproxy, egress through the real
# proxy, the guest's view of the host, the confined clients and the cleanup.
# The slot must be free; it is stopped again at the end, whatever happens.
#
# Needs: sdbx-host-setup.sh run with EGRESS_PROXY="yes", a golden image
# (sdbx-build-image.sh), at least one plain host name (not *.example.com) in
# /etc/sdbx/egress.allow, or SDBX_TEST_HOST=<allowlisted host>.
# Checks are passed to "bash -c" in single quotes on purpose.
# shellcheck disable=SC2016
set -uo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
pass=0 fail=0
ok()  { echo "PASS  $*"; pass=$((pass + 1)); }
bad() { echo "FAIL  $*"; fail=$((fail + 1)); }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
check_not() { local d=$1; shift; if "$@" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi; }

[[ $EUID -eq 0 ]] || { echo "run as root: sudo $0 [slot]"; exit 2; }
command -v sdbx >/dev/null || { echo "sdbx is not installed (scripts/sdbx-host-setup.sh)"; exit 2; }
# shellcheck source=/dev/null
. /etc/sdbx/sdbx.conf
n=${1:-$((MAX_SLOTS - 1))}
if ! [[ $n =~ ^[0-9]{1,2}$ ]] || (( n >= MAX_SLOTS )); then echo "slot must be 0..$((MAX_SLOTS - 1))"; exit 2; fi
systemctl is-active -q "sdbx@$n.service" && { echo "slot $n is in use; give a free slot"; exit 2; }
host=${SDBX_TEST_HOST:-$(sed 's/#.*//; s/[[:space:]]//g' /etc/sdbx/egress.allow | grep -v '^\*' | grep -m1 .)}
[[ -n $host ]] || { echo "no plain host name in /etc/sdbx/egress.allow; set SDBX_TEST_HOST"; exit 2; }
gw_ip="$NET_PREFIX.$((4 * n + 1))"
lan_ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
since=$(date '+%Y-%m-%d %H:%M:%S')
trap 'sdbx down "$n" >/dev/null 2>&1 || true' EXIT
g() { timeout 60 sdbx ssh "$n" "$@" </dev/null; }

echo "--- host posture"
ksm=$(cat /sys/kernel/mm/ksm/run 2>/dev/null || echo 0)
check "KSM is off (got $ksm)" test "$ksm" != 1
check "sdbx-firewall.service is active" systemctl is-active -q sdbx-firewall.service
if [[ -r /sys/kernel/security/apparmor/profiles ]] && grep -q '^tinyproxy ' /sys/kernel/security/apparmor/profiles; then
	check "AppArmor: the tinyproxy profile carries the sdbx rule" grep -q '/run/sdbx-egress/slot-\*.conf r,' /etc/apparmor.d/local/tinyproxy
fi

echo "--- boot slot $n with --egress (real Firecracker)"
if ! sdbx up "$n" --egress; then
	bad "sdbx up $n --egress"
	echo "RESULT: $pass passed, $fail failed"; exit 1
fi
ok "sdbx up $n --egress"
check "the VMM runs as sdbx-vm$n" pgrep -u "$SDBX_USER-vm$n" -x firecracker
vmm=$(pgrep -u "$SDBX_USER-vm$n" -x firecracker | head -1)
# Quoted: unquoted, the right side of == is a pattern, and "net:[4026...]"
# holds a bracket expression.
check "in the slot's network namespace (ip netns identify: $(ip netns identify "$vmm" 2>/dev/null))" \
	bash -c "[[ \$(ip netns identify $vmm) == 'sdbx-$n' && \"\$(readlink /proc/$vmm/ns/net)\" != \"\$(readlink /proc/1/ns/net)\" ]]"
check "confined to its jail (sees the guest disk, not the host's /etc)" bash -c "[[ -e /proc/$vmm/root/rootfs.ext4 && ! -e /proc/$vmm/root/etc/passwd ]]"
check "with no capability" bash -c "[[ \$(awk '/^CapEff/{print \$2}' /proc/$vmm/status) == 0000000000000000 ]]"
check "the guest answers on SSH" g true
check "no sdbx interface in the host's network namespace" bash -c '! ip -o link | grep -q sdbx'

echo "--- egress (real proxy, relay and AppArmor)"
code=$(g curl -sS -m 20 -o /dev/null -w '%{http_code}' "https://$host/" 2>/dev/null)
check "guest -> allowlisted https://$host through the proxy (HTTP $code)" bash -c "[[ '$code' =~ ^[1-5][0-9][0-9]$ ]]"
code=$(g curl -sS -m 20 -o /dev/null -w '%{http_connect}' https://unlisted.invalid.example.org/ 2>/dev/null)
check "guest -> unlisted name: refused by the proxy (CONNECT $code)" test "$code" = 403
check_not "guest -> https://1.1.1.1 without the proxy" g curl -sS -m 5 --noproxy '*' https://1.1.1.1/
check_not "guest -> plain HTTP on port 80 through the proxy" g curl -fsS -m 10 -o /dev/null "http://$host/"

echo "--- the guest's view of the host"
check_not "guest -> its gateway $gw_ip:22 (nothing listens in the namespace)" g timeout 3 bash -c "exec 3<>/dev/tcp/$gw_ip/22"
if [[ -n $lan_ip ]]; then
	check_not "guest -> the host's LAN address $lan_ip:22" g timeout 3 bash -c "exec 3<>/dev/tcp/$lan_ip/22"
fi
check_not "guest -> the proxy's loopback 127.42.$n.1:842" g timeout 3 bash -c "exec 3<>/dev/tcp/127.42.$n.1/842"

echo "--- transfers through the confined clients"
tmp=$(mktemp -d); echo "host-test-$$" >"$tmp/sample.txt"
check "sdbx put" sdbx put "$n" "$tmp/sample.txt"
mkdir "$tmp/out"
check "sdbx get" sdbx get "$n" /root/samples/sample.txt "$tmp/out"
check "round trip intact" cmp -s "$tmp/sample.txt" "$tmp/out/sample.txt"
check "no client unit is left" bash -c '[[ -z $(systemctl list-units --all --no-legend "sdbx-client-*") ]]'
check "no process of sdbx-ops is left" bash -c '! pgrep -u sdbx-ops'
rm -rf "$tmp"

echo "--- AppArmor and journal"
if denied=$(journalctl -k --since "$since" --no-pager 2>/dev/null | grep -E 'apparmor="DENIED".*tinyproxy'); then
	bad "AppArmor denied tinyproxy something:"; echo "$denied" | tail -5
else
	ok "no AppArmor denial for tinyproxy"
fi

echo "--- stop"
check "sdbx down $n" sdbx down "$n"
check "the VMM is gone" bash -c "! pgrep -u $SDBX_USER-vm$n"
check "the namespace is gone" bash -c "! ip netns list | grep -q '^sdbx-$n\\b'"
check "the proxy and relay are stopped" bash -c "! systemctl is-active -q sdbx-egress@$n.service sdbx-egress-relay@$n.socket"
check "the jail is gone" test ! -e "$JAIL_BASE/firecracker/sdbx-$n"
trap - EXIT

echo
echo "RESULT: $pass passed, $fail failed"
[[ $fail == 0 ]]
