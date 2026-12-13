# Testing

## Before a commit: `tests/check.sh`

`tests/check.sh` runs in seconds without root: bash syntax and shellcheck on
every script, `systemd-analyze verify` on the units, `nft -c` on the rules
(in a container when not root), the AppArmor rule compiled against Ubuntu's
tinyproxy profile, the shipped `sdbx.conf` against sdbx's own checks, a guard
that `sdbx@.service` keeps the host's mount namespace, guards on the egress
units (no `PrivatePIDs=` on the socket-activated relay, no specifier in IP
filters), the version stated in the README, links between the documents,
and repository policy (no changelog file in the tree, no AI
`Co-Authored-By` trailer).

`tests/check.sh --kernel` adds `tests/netns-test.sh`, run in a disposable
privileged Docker container that runs systemd, against the host kernel. It
drives the real `sdbx _prepare`, `_cleanup`, `_egress_prepare`, `ssh`, `put`,
`get` and `pcap`, the real `sdbx.nft`, the real egress units (tinyproxy, the
socket in the namespace and the relay) and the real `systemd-run` clients,
with a real `sshd` behind a TAP forwarder that stands in for Firecracker. It
checks that a guest reaches nothing but its namespace, with or without the
nftables table; that a client sees no host file it should not, has no Unix
socket and leaves no process behind; that guest escape sequences do not
reach a terminal; that egress lets through listed names only and that the
units' IP filter holds without the table; and that cleanup finds the VMM by
its account. It does not boot Firecracker, and it cannot load the AppArmor
rule (that would change the host's policy).

`sudo tests/host-test.sh [slot]` covers that on an installed host: it boots a
real guest with `--egress` in a free slot (the last one by default), checks
the VMM's account, jail and namespace, egress through the real proxy under
AppArmor, what the guest can reach of the host, a `put` and `get` round trip,
and that nothing is left after `sdbx down`.

```
tests/check.sh             # before every commit
tests/check.sh --kernel    # before every push, and after kernel or network changes
sudo tests/host-test.sh    # on the host, after installing or upgrading
```

## Manual acceptance tests

`tests/host-test.sh` automates most of these. Run them by hand after
installation and after every host kernel, Firecracker or image change. Each line states the expected result.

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

