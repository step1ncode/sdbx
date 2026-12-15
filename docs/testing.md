# Testing

## Automated tests

| Script | When, needs | Covers | Does not cover |
|---|---|---|---|
| `tests/check.sh` | Every commit; no root, seconds | bash syntax, shellcheck, `systemd-analyze verify`, `nft -c` (container if not root), AppArmor rule compiled against Ubuntu's profile, shipped `sdbx.conf` validation, unit guards (`sdbx@.service` keeps the host mount namespace, relay has no `PrivatePIDs=`, no specifier in IP filters), terminal filter, README version, document links, policy (no changelog, no AI `Co-Authored-By`) | Anything at runtime |
| `tests/check.sh --kernel` | Every push, and after kernel or network changes; Docker, privileged | `tests/netns-test.sh` in a systemd container against the host kernel: real `_prepare`, `_cleanup`, `ssh`/`put`/`get`/`pcap`, `sdbx.nft`, egress units and `systemd-run` clients, with a real `sshd` behind a TAP forwarder. Checks that the guest reaches only its namespace (with and without the table), that clients see no forbidden host file, hold no Unix socket and leave no process behind, that escape sequences are filtered, that egress allows listed names only (unit IP filter alone included), and that cleanup finds the VMM by uid | Booting Firecracker; loading AppArmor |
| `sudo tests/host-test.sh [slot]` | After install or upgrade; installed host | A real guest with `--egress` in a free slot (last by default): VMM account, jail, namespace, egress through the real proxy under AppArmor, guest reach to the host, `put`/`get` round trip, nothing left after `down` | |

## Manual acceptance tests

Mostly automated by `tests/host-test.sh`. Run by hand after every host kernel,
Firecracker or image change; comments give the expected result.

```
sudo sdbx up 0
sudo sdbx ssh 0 'uname -r; systemctl is-system-running'      # 6.18.x ; running

sudo sdbx ssh 0 'sdbx-tools --check && echo toolbox complete' # toolbox complete

# The guest cannot reach the host or anything behind it, firewall or not.
H=$(hostname -I | cut -d' ' -f1)                             # one of the host's own addresses
sudo sdbx ssh 0 "timeout 5 bash -c '</dev/tcp/$H/22'        && echo REACHED || echo blocked"   # blocked
sudo sdbx ssh 0 'timeout 5 bash -c "</dev/tcp/172.16.42.1/22" && echo REACHED || echo blocked'   # blocked
sudo sdbx ssh 0 'timeout 5 bash -c "</dev/tcp/1.1.1.1/443"   && echo REACHED || echo blocked'   # blocked
ip -o link | grep sdbx                                       # nothing: no guest interface on the host
timeout 5 bash -c '</dev/tcp/172.16.42.2/22' || echo unreachable   # unreachable from the host's namespace

# The VMM is confined.
ps -o user=,group=,pid=,args= -C firecracker                 # sdbx-vm0 sdbx-vm0, --id sdbx-0
sudo sdbx ssh 0 'sleep 5' & sleep 1; ps -o user= -C ssh; wait # sdbx-ops
sudo ip netns exec sdbx-0 ip -br addr                        # lo DOWN; sdbx-tap0 172.16.42.1/30; nothing else
sudo ip -n sdbx-0 route                                      # only 172.16.42.0/30, no default route
sudo readlink /proc/$(pgrep -x firecracker)/ns/net /proc/1/ns/net   # two different namespaces
systemctl show sdbx@0 -p MemoryMax -p MemoryCurrent -p TasksCurrent

# Guest isolation does not depend on the firewall.
sudo nft delete table inet sdbx; sleep 3
systemctl is-active sdbx@0                                   # active
sudo sdbx ssh 0 "timeout 5 bash -c '</dev/tcp/$H/22' && echo REACHED || echo blocked"   # blocked
sudo systemctl restart sdbx-firewall

# Nothing persists.
sudo sdbx ssh 0 'touch /root/marker'
sudo sdbx down 0 && sudo sdbx up 0
sudo sdbx ssh 0 'ls /root/marker'                            # No such file or directory
sudo sdbx down 0
ls /srv/jailer/firecracker/ ; ip netns list | grep sdbx     # empty ; nothing
```

If you enabled allowlisted egress, list one host you can test against (the
example uses `api.anthropic.com`) and check both sides of the filter:

```
sudo sdbx up 1 --egress
sudo sdbx ssh 1 'curl -sS -o /dev/null -w "%{http_code}\n" https://api.anthropic.com/'  # an HTTP status from that host, not 000
sudo sdbx ssh 1 'curl -sS -m 5 https://example.org/'             # CONNECT tunnel failed, response 403
sudo sdbx ssh 1 'curl -sS -m 5 --noproxy "*" https://1.1.1.1/'   # fails (no route to host): no direct path
sudo journalctl -u sdbx-egress@1 -n 20 --no-pager                # the allowed and the refused request
sudo sdbx up 2 && sudo sdbx ssh 2 'curl -sS -m 5 -x http://172.16.42.9:3128 https://api.anthropic.com/'  # connection refused: slot 2 has no egress
sudo sdbx down 1; sudo sdbx down 2
```

