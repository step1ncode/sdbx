#!/usr/bin/env bash
# Checks are passed to "bash -c" in single quotes on purpose (SC2016).
# shellcheck disable=SC2016,SC2015
# 0.6.0 design: the guest link ends inside the slot's namespace.
# Runs inside a disposable privileged container. /repo = checkout (ro).
# Started by tests/check.sh --kernel with systemd as PID 1 (container-init.sh).
# Real: ip, sysctl, nft, chown, id, systemd-run (the guest-facing clients),
# the egress units (tinyproxy, socket and relay), the sdbx functions.
# Stubbed: disk mount and, inside the sdbx copy, systemctl. A TAP forwarder
# plays the VMM; a real sshd in a second namespace plays the guest.
set -uo pipefail
pass=0 fail=0
ok()  { echo "PASS  $*"; pass=$((pass + 1)); }
bad() { echo "FAIL  $*"; fail=$((fail + 1)); }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
check_not() { local d=$1; shift; if "$@" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi; }
cat >/usr/local/bin/tcpconn <<'EOF'
#!/usr/bin/python3
import socket, sys
s = socket.socket(); s.settimeout(2)
try: s.connect((sys.argv[1], int(sys.argv[2]))); sys.exit(0)
except OSError: sys.exit(1)
EOF
chmod +x /usr/local/bin/tcpconn
listen() { python3 -c "import socket,time;s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(('$1',$2));s.listen();time.sleep(600)" & }

[[ -d /run/systemd/system ]] || { echo "systemd is not PID 1 (run through tests/check.sh --kernel)"; exit 2; }
for u in sdbx-vm3 sdbx-vm4 sdbx-egress sdbx-ops; do useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$u"; done
useradd --system --no-create-home somebody

W=/var/lib/sdbx-test; mkdir -p $W/images $W/jail /etc/sdbx/keys
echo kernel >$W/images/vmlinux; truncate -s 4M $W/images/rootfs.ext4
ssh-keygen -q -t ed25519 -N '' -C sdbx-ops -f /etc/sdbx/keys/ops_ed25519; : >/etc/sdbx/authorized_keys
# As sdbx-host-setup.sh leaves them.
chown root:sdbx-ops /etc/sdbx/keys /etc/sdbx/keys/ops_ed25519; chmod 0750 /etc/sdbx/keys; chmod 0640 /etc/sdbx/keys/ops_ed25519
install -d -m 0750 -o root -g sdbx-ops $W/transfer
# A stand-in golden image: what "mount" exposes at $MNT.
mkdir -p /tmp/img/root/.ssh /tmp/img/etc; : >/tmp/img/etc/environment
sed "s|^JAIL_BASE=.*|JAIL_BASE=\"$W/jail\"|; s|^SDBX_STATE=.*|SDBX_STATE=\"$W\"|; s|^EGRESS_PROXY=.*|EGRESS_PROXY=\"yes\"|" \
	/repo/etc/sdbx.conf >/etc/sdbx/sdbx.conf
echo "example.com" >/etc/sdbx/egress.allow
install -m 0644 /repo/etc/egress-resolv.conf /etc/sdbx/egress-resolv.conf
sed '$d' /repo/scripts/sdbx >/usr/local/sbin/sdbx
cat >>/usr/local/sbin/sdbx <<'EOF'
mount() { cp -a /tmp/img/. "${@: -1}/"; }; umount() { rm -rf "${1:?}"/*; }; mountpoint() { return 1; }; systemctl() { return 0; }
eval "orig_$(declare -f slot_vars)"
slot_vars() { orig_slot_vars "$@"; MNT=/var/lib/sdbx-test/mnt-$SLOT; }
# Test hook: run a command the way sdbx runs its ssh and scp clients.
if [[ ${1:-} == _test_client ]]; then load_conf; slot_vars "$2"; shift 2; client "$@"; exit; fi
main "$@"
EOF
chmod 0755 /usr/local/sbin/sdbx
mkdir -p /run/sdbx

echo "--- independence from nftables: no table loaded at all"
check "prepare succeeds without the nftables table (non-egress slot)" sdbx _prepare 3
touch /run/sdbx/slot-4.egress
check_not "an egress slot is refused without the table" sdbx _prepare 4
rm -f /run/sdbx/slot-4.egress
check "sdbx.nft loads" nft -f /repo/etc/sdbx.nft

echo "--- slot namespace"
ip -n sdbx-3 -br addr; ip -n sdbx-3 route
check "namespace holds exactly lo and sdbx-tap3" bash -c '[[ $(ip -n sdbx-3 -o link | awk -F": " "{print \$2}" | sort | tr "\n" " ") == "lo sdbx-tap3 " ]]'
check "TAP carries 172.16.42.13/30" bash -c 'ip -n sdbx-3 -4 -o addr show sdbx-tap3 | grep -q "172.16.42.13/30"'
check "only route: the guest's /30" bash -c '[[ $(ip -n sdbx-3 route | wc -l) == 1 && $(ip -n sdbx-3 route) == "172.16.42.12/30 dev sdbx-tap3 "* ]]'
check "no default route in the namespace" bash -c '! ip -n sdbx-3 route | grep -q default'
check "no IPv6 in the namespace" bash -c '! ip -n sdbx-3 -6 -o addr | grep -q inet6 && [[ $(ip netns exec sdbx-3 sysctl -n net.ipv6.conf.all.disable_ipv6) == 1 ]]'
check "strict rp_filter in the namespace" bash -c '[[ $(ip netns exec sdbx-3 sysctl -n net.ipv4.conf.all.rp_filter) == 1 ]]'
check "loopback down in the namespace" bash -c 'ip -n sdbx-3 -o link show lo | grep -qv "state UP"'
check "TAP owned by sdbx-vm3" bash -c "ip -n sdbx-3 -d link show sdbx-tap3 | grep -q 'user sdbx-vm3 '"
check "no sdbx interface at all in the host namespace" bash -c '! ip -o link | grep -q sdbx'
check "host has no route to the guest through sdbx" bash -c '! ip route get 172.16.42.14 | grep -q sdbx'

echo "--- guest stand-in"
ip netns add guest
ip -n guest tuntap add dev gtap mode tap
ip -n guest link set dev gtap address 06:00:AC:10:2A:0E up
ip -n guest addr add 172.16.42.14/30 dev gtap
ip -n guest route add default via 172.16.42.13
check_not "another slot's account cannot attach sdbx-tap3" \
	timeout 5 python3 /repo/tests/vmm_emu.py sdbx-3 sdbx-tap3 gtap "$(id -u sdbx-vm4)" "$(id -g sdbx-vm4)"
python3 /repo/tests/vmm_emu.py sdbx-3 sdbx-tap3 gtap "$(id -u sdbx-vm3)" "$(id -g sdbx-vm3)" & emu=$!
sleep 1
listen 0.0.0.0 2222
host_ip=$(ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1)
sleep 0.5

# A real sshd in the stand-in guest, with the operations key authorised and a
# host key pinned as sdbx-guest, as the golden image provides.
mkdir -p /run/sshd /root/samples /etc/sdbx-test
ssh-keygen -q -t ed25519 -N '' -f /etc/sdbx-test/host_key
cp /etc/sdbx/keys/ops_ed25519.pub /etc/sdbx-test/authorized_keys
printf 'sdbx-guest %s\n' "$(cut -d' ' -f1,2 /etc/sdbx-test/host_key.pub)" >/etc/sdbx/known_hosts
ip netns exec guest /usr/sbin/sshd -D -e -o ListenAddress=0.0.0.0:22 -o HostKey=/etc/sdbx-test/host_key \
	-o AuthorizedKeysFile=/etc/sdbx-test/authorized_keys -o StrictModes=no -o PermitRootLogin=prohibit-password \
	-o PidFile=none >/tmp/sshd.log 2>&1 &
sleep 1

echo "--- host to guest: only from inside the namespace"
check "from the namespace (what sdbx ssh/put/get do): guest tcp/22 connects" ip netns exec sdbx-3 tcpconn 172.16.42.14 22
check "the up-wait probe of sdbx up works" ip netns exec sdbx-3 timeout 1 bash -c "exec 3<>/dev/tcp/172.16.42.14/22"
check_not "from the host namespace: guest unreachable" tcpconn 172.16.42.14 22

echo "--- guest to host: nothing, with the table loaded"
check_not "guest -> 172.16.42.13:2222 (host listens on 0.0.0.0:2222)" ip netns exec guest tcpconn 172.16.42.13 2222
check_not "guest -> host's own address $host_ip:2222" ip netns exec guest tcpconn "$host_ip" 2222
check_not "guest -> 1.1.1.1:443" ip netns exec guest tcpconn 1.1.1.1 443
check_not "guest -> proxy loopback 127.42.3.1:3128" ip netns exec guest tcpconn 127.42.3.1 3128
check "guest -> its gateway: ICMP answered by the namespace only" ip netns exec guest ping -c1 -W2 172.16.42.13

echo "--- guest to host: still nothing with the table deleted"
nft delete table inet sdbx
check_not "guest -> 172.16.42.13:2222" ip netns exec guest tcpconn 172.16.42.13 2222
check_not "guest -> $host_ip:2222" ip netns exec guest tcpconn "$host_ip" 2222
check_not "guest -> 1.1.1.1:443" ip netns exec guest tcpconn 1.1.1.1 443
nft -f /repo/etc/sdbx.nft

echo "--- sdbx ssh / put / get: clients as sdbx-ops, never root"
out=$(sdbx ssh 3 'echo guest-says-hi' 2>&1)
check "sdbx ssh runs a command in the guest (got: $(echo "$out" | tail -1))" test "$(echo "$out" | tail -1)" = guest-says-hi
sdbx ssh 3 'sleep 3' >/dev/null 2>&1 & sshjob=$!; sleep 1
check "the ssh client runs as sdbx-ops" bash -c '[[ $(ps -o user= -C ssh | sort -u) == sdbx-ops ]]'
check "and holds no capability" bash -c '[[ $(grep CapEff /proc/$(pgrep -x ssh | head -1)/status | awk "{print \$2}") == 0000000000000000 ]]'
check "in a transient unit of its own (sdbx-client-3-*)" bash -c 'grep -q "/sdbx-client-3-[0-9]*\.service$" /proc/$(pgrep -x ssh | head -1)/cgroup'
wait $sshjob
check "the client's unit is gone afterwards" bash -c '[[ -z $(systemctl list-units --all --no-legend "sdbx-client-*") ]]'

echo "--- what a compromised client could reach"
mkdir -p /home/alice; echo alice-secret >/home/alice/notes; chmod 0755 /home/alice; chmod 0644 /home/alice/notes
echo world-readable >/var/lib/sdbx-test/world; chmod 0644 /var/lib/sdbx-test/world
c() { sdbx _test_client 3 pipe - - "$@"; }
check "a client command runs (as sdbx-ops)" bash -c '[[ $(sdbx _test_client 3 pipe - - id -un) == sdbx-ops ]]'
check "its exit status comes back" bash -c 'sdbx _test_client 3 pipe - - sh -c "exit 7"; [[ $? == 7 ]]'
check "/etc/sdbx shows the key and the pinned host key, nothing else" \
	bash -c '[[ $(sdbx _test_client 3 pipe - - find /etc/sdbx -type f | sort | tr "\n" " ") == "/etc/sdbx/keys/ops_ed25519 /etc/sdbx/known_hosts " ]]'
check_not "no world-readable file under /home" c cat /home/alice/notes
check_not "nor under /var (other transfers, jails, images)" c cat /var/lib/sdbx-test/world
check_not "nor /root" c ls /root/samples
check "the rest of the file system is read-only" bash -c '! sdbx _test_client 3 pipe - - touch /usr/x /etc/x 2>/dev/null'
check_not "the host's /dev/shm cannot be written" sdbx _test_client 3 pipe - - touch /dev/shm/sdbx-test
check "its /dev/shm is empty" bash -c '[[ -z $(sdbx _test_client 3 pipe - - ls -A /dev/shm) ]]'
check_not "no Unix socket (D-Bus, systemd, abstract)" c python3 -c "import socket; socket.socket(socket.AF_UNIX)"
check_not "no IPv6 socket" c python3 -c "import socket; socket.socket(socket.AF_INET6)"
check "no capability" bash -c '[[ $(sdbx _test_client 3 pipe - - grep CapEff /proc/self/status) == *0000000000000000 ]]'
check "only its own processes are visible" bash -c '(( $(sdbx _test_client 3 pipe - - sh -c "ls -d /proc/[0-9]*" | wc -l) <= 3 ))'
# Loopback is down in the namespace; up for this check only, so that root can
# reach the namespace's own address and show the client's filter blocks it.
ip -n sdbx-3 link set lo up
ip netns exec sdbx-3 python3 -c "import socket,time;s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(('172.16.42.13',2223));s.listen();time.sleep(120)" & nslisten=$!
sleep 0.5
check "control: root reaches 172.16.42.13:2223 in the namespace" ip netns exec sdbx-3 tcpconn 172.16.42.13 2223
check_not "the client cannot (IP filter: the guest's address only)" c tcpconn 172.16.42.13 2223
check "but reaches the guest" c tcpconn 172.16.42.14 22
kill $nslisten 2>/dev/null; ip -n sdbx-3 link set lo down
sdbx _test_client 3 pipe - - sh -c 'setsid sleep 300 >/dev/null 2>&1 & echo started' >/dev/null
check "nothing a client starts outlives it" bash -c '! pgrep -u sdbx-ops >/dev/null'
install -d -m 0700 /var/lib/sdbx-test/transfer/ro-test; chown sdbx-ops /var/lib/sdbx-test/transfer/ro-test
check_not "a read-only transfer directory (put) cannot be written" sdbx _test_client 3 pipe ro /var/lib/sdbx-test/transfer/ro-test touch /var/lib/sdbx-test/transfer/ro-test/x
check "a writable one (get) can" sdbx _test_client 3 pipe rw /var/lib/sdbx-test/transfer/ro-test touch /var/lib/sdbx-test/transfer/ro-test/x
rm -rf /var/lib/sdbx-test/transfer/ro-test /var/lib/sdbx-test/world

echo "--- guest output on the operator's terminal"
# script(1) gives sdbx a terminal, as an operator's would be.
printf '\e]52;c;ZWNobyBwd25lZA==\a\e]0;title\a\e[31mred\e[0m\xc2\x9b\n' >/tmp/evil.txt
cp /tmp/evil.txt /root/samples/evil.txt
script -qec "sdbx ssh 3 cat /root/samples/evil.txt" /tmp/tty.out >/dev/null 2>&1 </dev/null
check "on a terminal: OSC 52 (clipboard) and title sequences are removed" bash -c '! grep -qaF $'"'"'\e]'"'"' /tmp/tty.out && grep -qa red /tmp/tty.out'
check "colours are kept" grep -qaF $'\e[31m' /tmp/tty.out
check "C1 controls do not reach it" bash -c '! grep -qaF $'"'"'\xc2\x9b'"'"' /tmp/tty.out'
check "into a pipe or a file: the bytes are unchanged" bash -c 'sdbx ssh 3 cat /root/samples/evil.txt | cmp -s - /tmp/evil.txt'
printf 'echo pty-says-$((6*7))\nexit\n' | script -qec "sdbx ssh 3" /tmp/pty.out >/dev/null 2>&1
check "an interactive shell gets a terminal (systemd-run --pty)" grep -qa pty-says-42 /tmp/pty.out
export EVIL="/root/samples/"$'\e]52;c;eA==\a'
touch "$EVIL"; mkdir -p /tmp/out2
sdbx get 3 "$EVIL" /tmp/out2 >/dev/null 2>&1
script -qec 'sdbx get 3 "$EVIL" /tmp/out2' /tmp/get.out >/dev/null 2>&1 </dev/null
check "sdbx get refuses the second copy" grep -qa "already exists" /tmp/get.out
check "and quotes the guest's file name instead of printing it" bash -c '! grep -qaF $'"'"'\e]52'"'"' /tmp/get.out'
rm -f /root/samples/evil.txt "$EVIL"; rm -rf /tmp/out2
echo "sample-bytes" >/tmp/sample.bin; chmod 0600 /tmp/sample.bin
check "sdbx put copies a root-only file into the guest" sdbx put 3 /tmp/sample.bin
check "it arrived in /root/samples" grep -q sample-bytes /root/samples/sample.bin
check_not "sdbx put refuses a directory" sdbx put 3 /etc
install -d -m 0700 /tmp/out
chmod 0755 /root/samples/sample.bin
check "sdbx get into a root-only directory" sdbx get 3 /root/samples/sample.bin /tmp/out
check "the copy is root-owned, 0600, intact" bash -c '[[ $(stat -c %U:%a /tmp/out/sample.bin) == root:600 ]] && grep -q sample-bytes /tmp/out/sample.bin'
check_not "sdbx get never overwrites" sdbx get 3 /root/samples/sample.bin /tmp/out
install -d -m 0777 /tmp/shared
check_not "sdbx get refuses a world-writable destination" sdbx get 3 /root/samples/sample.bin /tmp/shared
install -d -m 0700 -o somebody /tmp/theirs
check_not "sdbx get refuses a directory of another user" sdbx get 3 /root/samples/sample.bin /tmp/theirs
install -d -m 0777 /tmp/shared/sub; chmod 0700 /tmp/shared/sub
check_not "sdbx get refuses a destination under a non-sticky shared parent" sdbx get 3 /root/samples/sample.bin /tmp/shared/sub
check "no transfer directory is left behind" bash -c '[[ -z $(ls -A /var/lib/sdbx-test/transfer) ]]'

echo "--- sdbx pcap (inside the namespace)"
(sleep 1; ip netns exec guest ping -c3 -i0.2 172.16.42.13 >/dev/null) &
timeout 3 sdbx pcap 3 /tmp/c.pcap >/dev/null 2>&1
check "pcap captured the guest's packets" bash -c '[[ $(stat -c %s /tmp/c.pcap) -gt 100 ]]'

echo "--- egress: relay socket in the namespace, proxy on host loopback"
# The container's /etc/resolv.conf is Docker's copy of the host's, typically a
# public or LAN resolver and not the stub: as on a host with a static
# resolv.conf, the proxy must resolve anyway, through its own file.
check "control: the container's resolv.conf does not name the stub" bash -c '! grep -q "^nameserver 127.0.0.53" /etc/resolv.conf'
check_not "sdbx _egress_prepare refuses without a resolver on 127.0.0.53" sdbx _egress_prepare 3
# A stand-in for the systemd-resolved stub on 127.0.0.53, relaying to the
# container's resolver: the only DNS server sdbx.nft lets the proxy use.
upstream=$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf)
python3 - "$upstream" >/tmp/stub.log 2>&1 <<'PY' &
import socket, sys
up = (sys.argv[1], 53)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("127.0.0.53", 53))
while True:
    q, c = s.recvfrom(4096)
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.settimeout(5)
    try: u.sendto(q, up); s.sendto(u.recv(4096), c)
    except OSError: pass
PY
stub=$!
sleep 0.5
check "sdbx _egress_prepare 3" sdbx _egress_prepare 3
grep -E '^(Listen|Allow|Port)' /run/sdbx-egress/slot-3.conf; ls -ld / /run /run/sdbx-egress; ls -l /run/sdbx-egress; setpriv --reuid sdbx-egress --regid sdbx-egress --clear-groups cat /run/sdbx-egress/slot-3.conf >/dev/null && echo "sdbx-egress can read it"
# The host kernel enforces Ubuntu's AppArmor profile for /usr/bin/tinyproxy;
# its sdbx local rule is loaded by sdbx-host-setup.sh on a real host. Run a
# copy at another path so that profile does not attach in this container.
cp /usr/bin/tinyproxy /usr/local/bin/tinyproxy-unconfined
# The unit's AmbientCapabilities=CAP_NET_BIND_SERVICE, for port 842.
check_not "the proxy account cannot query a public DNS server directly" \
	setpriv --reuid sdbx-egress --regid sdbx-egress --clear-groups python3 -c "
import socket,sys; u=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); u.settimeout(2)
u.sendto(bytes.fromhex('abcd01000001000000000000076578616d706c6503636f6d0000010001'),('1.1.1.1',53)); u.recv(512)"
check_not "nor one on a private network" setpriv --reuid sdbx-egress --regid sdbx-egress --clear-groups tcpconn 10.0.0.1 53
check "but may query the stub on 127.0.0.53" setpriv --reuid sdbx-egress --regid sdbx-egress --clear-groups python3 -c "
import socket,sys; u=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); u.settimeout(5)
u.sendto(bytes.fromhex('abcd01000001000000000000076578616d706c6503636f6d0000010001'),('127.0.0.53',53)); u.recv(512)"
# The real units, with two test drop-ins: the slot unit only has to be active
# (vmm_emu.py plays the VMM), and the proxy is the copy above.
cp /repo/systemd/* /etc/systemd/system/
install -m 0644 /repo/etc/sdbx.nft /etc/sdbx/sdbx.nft
mkdir -p /etc/systemd/system/sdbx@3.service.d /etc/systemd/system/sdbx-egress@3.service.d
printf '[Service]\nExecStartPre=\nExecStart=\nExecStart=/bin/sleep infinity\nExecStopPost=\n' \
	>/etc/systemd/system/sdbx@3.service.d/test.conf
printf '[Service]\nExecStart=\nExecStart=/usr/local/bin/tinyproxy-unconfined -d -c /run/sdbx-egress/slot-%%i.conf\n' \
	>/etc/systemd/system/sdbx-egress@3.service.d/test.conf
systemctl daemon-reload
check "sdbx-firewall.service loads the rules" systemctl start sdbx-firewall.service
check "sdbx@3 (stand-in) starts" systemctl start sdbx@3.service
check "sdbx-egress@3.service starts (tinyproxy, hardened unit)" systemctl start sdbx-egress@3.service
check "sdbx-egress-relay@3.socket starts in the namespace" systemctl start sdbx-egress-relay@3.socket
systemctl --no-pager status sdbx-egress@3.service 2>&1 | tail -3
tp=$(systemctl show -p MainPID --value sdbx-egress@3.service)
check "the proxy runs as sdbx-egress" bash -c "[[ \$(ps -o user= -p $tp) == sdbx-egress ]]"
check "control: namespace links compare equal for the same process" bash -c "[[ \"\$(readlink /proc/$tp/ns/net)\" == \"\$(readlink /proc/1/ns/net)\" ]]"
check "in a PID namespace of its own" bash -c "[[ \"\$(readlink /proc/$tp/ns/pid)\" != \"\$(readlink /proc/1/ns/pid)\" ]]"
check "and sees a resolv.conf that names the stub only" bash -c "[[ \$(nsenter -t $tp -m grep '^nameserver' /etc/resolv.conf) == 'nameserver 127.0.0.53' ]]"
check "with IPv4 sockets only" bash -c '[[ $(systemctl show -p RestrictAddressFamilies --value sdbx-egress@3.service) == AF_INET ]]'
check "the relay too" bash -c '[[ $(systemctl show -p RestrictAddressFamilies --value sdbx-egress-relay@3.service) == AF_INET ]]'
sleep 2
check "an unprivileged host user cannot take the proxy port 842 first" bash -c '! setpriv --reuid somebody --regid nogroup --clear-groups python3 -c "import socket;socket.socket().bind((\"127.42.3.1\",842))" 2>/dev/null'
check "relay socket listens inside the namespace" bash -c 'ip netns exec sdbx-3 ss -Htln | grep -q "0.0.0.0:3128"'
check "proxy listens on host loopback 127.42.3.1:842 only" bash -c 'ss -Htln | grep -q "127.42.3.1:842"'
code=$(ip netns exec guest curl -sS -m 15 -o /dev/null -w '%{http_code}' -x http://172.16.42.13:3128 https://example.com/ 2>&1)
check "guest -> allowlisted https://example.com via proxy: 200 (got $code)" test "$code" = 200
code=$(ip netns exec guest curl -sS -m 10 -o /dev/null -w '%{http_connect}' -x http://172.16.42.13:3128 https://example.org/ 2>/dev/null)
check "guest -> unlisted https://example.org: CONNECT refused 403 (got $code)" test "$code" = 403
check_not "guest -> example.com without the proxy: no path" ip netns exec guest curl -sS -m 5 --noproxy '*' https://example.com/
check_not "a host process (root) cannot use the proxy on loopback" tcpconn 127.42.3.1 842
check "nft counted the refused host connection" bash -c 'nft list chain inet sdbx output | grep -E "counter packets [1-9]"'
check "the relay was started by its socket" systemctl is-active -q sdbx-egress-relay@3.service
echo "[relay journal]"; journalctl -u sdbx-egress-relay@3.service -u sdbx-egress-relay@3.socket -n 15 --no-pager -o cat

echo "--- egress: the units' IP filter holds without sdbx.nft"
ip link add sdbxtest0 type dummy; ip addr add 10.99.0.1/24 dev sdbxtest0; ip link set sdbxtest0 up
listen 10.99.0.1 443; echo "10.99.0.1 internal.test" >>/etc/hosts
echo "internal.test" >>/etc/sdbx/egress.allow
systemctl restart sdbx-egress@3.service sdbx-egress-relay@3.socket; sleep 1
nft delete table inet sdbx
check "control: without sdbx.nft the proxy account reaches 10.99.0.1:443" \
	setpriv --reuid sdbx-egress --regid sdbx-egress --clear-groups tcpconn 10.99.0.1 443
code=$(ip netns exec guest curl -sS -m 10 -o /dev/null -w '%{http_connect}' -x http://172.16.42.13:3128 https://internal.test/ 2>/dev/null)
check "the proxy unit cannot (allowlisted name, private address; got $code)" test "$code" != 200
code=$(ip netns exec guest curl -sS -m 15 -o /dev/null -w '%{http_code}' -x http://172.16.42.13:3128 https://example.com/ 2>&1)
check "public HTTPS still works through it (got $code)" test "$code" = 200
nft -f /repo/etc/sdbx.nft
sed -i '/internal.test/d' /etc/sdbx/egress.allow; grep -v internal.test /etc/hosts >/tmp/hosts; cat /tmp/hosts >/etc/hosts; ip link del sdbxtest0
echo "[proxy journal]"; journalctl -u sdbx-egress@3.service -n 5 --no-pager -o cat
systemctl stop sdbx@3.service
check "stopping the slot stops proxy, relay and socket" bash -c '! systemctl is-active -q sdbx-egress@3.service sdbx-egress-relay@3.socket sdbx-egress-relay@3.service'
check "and removes the proxy configuration" bash -c '[[ ! -e /run/sdbx-egress/slot-3.conf ]]'
rm -rf /etc/systemd/system/sdbx@3.service.d; systemctl daemon-reload
check "sdbx _egress_prepare 3 again (for the checks below)" sdbx _egress_prepare 3

kill $stub 2>/dev/null
check "egress rules complete" nft list chain inet sdbx proxy_out
nft flush chain inet sdbx proxy_out
check_not "a flushed proxy_out chain counts as missing (egress refused)" sdbx _egress_prepare 3
nft -f /repo/etc/sdbx.nft

echo "--- cleanup: the VMM is found by its account, not by a file in the jail"
echo 1 >/var/lib/sdbx-test/jail/firecracker/sdbx-3/root/firecracker.pid   # a forged PID file
setpriv --reuid sdbx-vm3 --regid sdbx-vm3 --clear-groups sleep 300 & extra=$!
sdbx _cleanup 3 >/dev/null 2>&1
gone() { local st; st=$(ps -o stat= -p "$1" 2>/dev/null); [[ -z $st || $st == Z* ]]; }
check "cleanup killed the VMM stand-in (uid sdbx-vm3)" gone "$emu"
check "and every other process of sdbx-vm3" gone "$extra"
check "pid 1 was not touched" kill -0 1
wait $emu $extra 2>/dev/null
check "prepare again over a live slot" sdbx _prepare 3
check_not "a slot number that would overflow is refused" sdbx _prepare 99999999999999999999
sdbx _cleanup 3 >/dev/null
check "namespace removed" bash -c '! ip netns list | grep -q "^sdbx-3"'

echo "--- a tampered golden image cannot redirect root's writes"
rm -rf /tmp/img/root/.ssh; ln -s /tmp/hostfile-dir /tmp/img/root/.ssh; mkdir -p /tmp/hostfile-dir
check_not "prepare refuses an image whose /root/.ssh is a symlink" sdbx _prepare 3
check "nothing was written through it" bash -c '[[ -z $(ls -A /tmp/hostfile-dir) ]]'
rm /tmp/img/root/.ssh; mkdir -p /tmp/img/root/.ssh
rm /tmp/img/etc/environment; ln -s /tmp/hostfile /tmp/img/etc/environment
touch /run/sdbx/slot-3.egress
check_not "prepare refuses an image whose /etc/environment is a symlink" sdbx _prepare 3
check "nothing was written through it" bash -c '[[ ! -e /tmp/hostfile ]]'
rm -f /run/sdbx/slot-3.egress /tmp/img/etc/environment; : >/tmp/img/etc/environment
sdbx _cleanup 3 >/dev/null 2>&1
check "jail removed" bash -c '[[ ! -e /var/lib/sdbx-test/jail/firecracker/sdbx-3 ]]'
check "egress files removed" bash -c '[[ ! -e /run/sdbx-egress/slot-3.conf ]]'
check_not "slot 5 without its account is refused" sdbx _prepare 5
echo
echo "RESULT: $pass passed, $fail failed"
[[ $fail == 0 ]]
