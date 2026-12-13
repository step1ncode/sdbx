# Operations

Upgrade, maintenance, troubleshooting and removal. Everything here runs on the host as root.

## Upgrading

The systemd unit runs the installed copy, `/usr/local/sbin/sdbx`, not the one
in your checkout. After every `git pull`, re-run the setup script so that the
command, the unit and the rules are replaced together:

```
for n in $(seq 0 7); do sudo systemctl stop "sdbx@$n.service"; done
sudo install -m 0644 etc/sdbx.conf /etc/sdbx/sdbx.conf   # then re-apply your local changes
sudo ./scripts/sdbx-host-setup.sh                        # new Firecracker, kernel, sdbx, units
sudo ./scripts/sdbx-build-image.sh                       # new golden image
```

From 0.4.x to 0.5.0: each slot now runs as its own account, `sdbx-vm<n>`,
created by the setup script. The former shared account `sdbx` is no longer
used; once no slot started by an older version runs, remove it with
`sudo deluser --system sdbx`. Re-run the setup script after raising
`MAX_SLOTS`, so that the new slots get their accounts.

From 0.5.x to 0.6.0: guest links no longer reach the host's network
namespace, so `ProxyJump` access to guest addresses is gone (see
[Remote access](#remote-access-removed-in-060)) and the host has no
`sdbx-veth<n>` interfaces any more. Egress slots use the new units
`sdbx-egress-relay@.socket` and `sdbx-egress-relay@.service`, which the setup
script installs. `ssh`, `scp` now run as the new account `sdbx-ops`, which the
setup script creates and allows to read the operations key. The egress proxy
moved to port 842 on loopback and resolves names through systemd-resolved only.

From 0.6.0 to 0.6.1: re-run the setup script, which also turns KSM off (see
[host hardening](security.md#host-hardening)). The egress relay of 0.6.0 did not start:
its unit gave it a PID namespace of its own, in which it ignored the socket
systemd passed it. `ssh` and `scp` now run through `systemd-run`, in a
transient service per transfer (`sdbx-client-<slot>-<pid>.service`).

From 0.6.1 to 0.6.2: re-run the setup script. The egress proxy of 0.6.1
used the host's `/etc/resolv.conf`; on a host where it names a server other
than `127.0.0.53` (a static `nameserver 1.1.1.1`, a DHCP resolver), every
lookup was refused by `sdbx.nft` and egress failed. The proxy now has its own
`resolv.conf`, `/etc/sdbx/egress-resolv.conf`, installed by the setup script;
the AppArmor local rule gains one line for it.

From 0.6.2 to 0.6.3: re-run the setup script (it installs the new `sdbx`).
The terminal filter of 0.6.1 and 0.6.2 rejected cursor movement and
insert-character sequences and left the rest of a dropped sequence on
screen (`[1@` while browsing shell history); sequences are now kept or
dropped whole.

## Remote access (removed in 0.6.0)

Guests are reachable only from inside their slot's network namespace, so
the host's `sshd` cannot forward a connection to them: `ProxyJump` to a guest
address no longer works, and the host needs no SSH forwarding configuration
(the `sshd_config.d` file with `AllowTcpForwarding` and `PermitOpen` that
earlier versions documented can be removed). Analysts open a session on the
host and use `sudo sdbx ssh`, `put` and `get`.

If you need analysts to reach guests from their workstations without root on
the host, use [sdbx 0.5.0](https://github.com/step1ncode/sdbx/releases/tag/v0.5.0).
That version put each VMM in its own network namespace but bridged the guest
link back to the host precisely to keep `ProxyJump` working, with nftables on
the host as the boundary. 0.6.0 gives that up so that a guest has no path to
the host's network at all.

## Maintenance

- **Firecracker:** read the release notes, set `FC_VERSION` and `FC_TGZ_SHA256`
  in `/etc/sdbx/sdbx.conf`, re-run `sdbx-host-setup.sh`, re-run `sudo tests/host-test.sh`. Never track "latest" on a production host.
- **Golden image:** re-run `sdbx-build-image.sh` on a schedule to pick up guest
  security updates, and whenever `GUEST_PACKAGES` changes. Running instances
  keep their own copy. Redistribute `/etc/sdbx/known_hosts` afterwards.
- **Guest kernel:** clear `KERNEL_SHA256`, delete
  `/var/lib/sdbx/images/vmlinux`, re-run the setup script, pin the new hash.
  Changing `KERNEL_SERIES` triggers the download by itself.

## Troubleshooting

| Symptom | Where to look |
|---|---|
| `sdbx up` reports that the VM stopped while booting | The command prints the unit result and its last journal lines (printable ASCII only), which include the VMM log. That log is also kept in `/var/log/sdbx/sdbx-0.log`. `sudo sdbx console 0` boots the same instance in the foreground with the serial console, so kernel and systemd messages are visible. |
| `sudo sdbx ...` and `sudo ./scripts/sdbx ...` behave differently | The installed copy is older than your checkout. Re-run `sudo ./scripts/sdbx-host-setup.sh`. |
| Egress slot refused: nftables table not loaded | `systemctl status sdbx-firewall`, then `sudo nft -c -f /etc/sdbx/sdbx.nft` to check the file. Slots without egress do not need it. |
| Start refused: `MemoryMax` too low | Raise `MemoryMax` in `sdbx@.service` (or with `systemctl edit sdbx@.service`) to at least `MEM_MIB` + 256 MiB. |
| VM runs, SSH does not answer | `sudo ip -n sdbx-0 addr show sdbx-tap0` (expect `172.16.42.1/30`, state `UP` once the VMM runs), then `sudo sdbx console 0`. SSH to a guest works only from inside its namespace: use `sudo sdbx ssh 0`, not `ssh 172.16.42.2`. |
| `sdbx get` refuses the destination | It, or a parent, belongs to someone other than you or root, or is writable by others. Copy into a directory of your own with mode `0700`, then move the files as you need. |
| Egress: names do not resolve (`Temporary failure in name resolution` in the proxy's journal) | The proxy resolves through systemd-resolved's stub only, with its own `resolv.conf`. Check `systemctl is-active systemd-resolved`, `ss -lnu 'sport = :53'` (expect `127.0.0.53`) and `resolvectl query <name>`. 0.6.1 used the host's `/etc/resolv.conf`, and failed when it named another server. |
| Egress: tinyproxy cannot open its configuration | AppArmor denies it: `journalctl -k -g 'apparmor="DENIED"' -g tinyproxy`. Re-run the setup script, which adds the sdbx paths to `/etc/apparmor.d/local/tinyproxy` and reloads the profile. |
| Start refused: account `sdbx-vm<n>` is missing | The slot number is above what the setup script created accounts for. Re-run `sudo ./scripts/sdbx-host-setup.sh` after changing `MAX_SLOTS`. |
| `sdbx up --egress` refuses to start | The message says why: `EGRESS_PROXY` is not `"yes"`, `/etc/sdbx/egress.allow` lists no host, has an entry that is not a host name, or is writable by someone other than root. |
| A program in an egress slot cannot connect | `journalctl -u sdbx-egress@<n>` shows what the proxy refused, `journalctl -u sdbx-egress-relay@<n>` the relay; `journalctl -k -g 'sdbx egress reject'` shows listed names that resolve to non-public addresses. A program that ignores `https_proxy` reaches nothing, by design. |
| An egress sandbox stopped by itself with "table 'inet sdbx' is gone" | Something removed the nftables table (often `nft flush ruleset` in another firewall file). Include `/etc/sdbx/sdbx.nft` from that file, then `systemctl restart sdbx-firewall`. |
| VMM killed during an analysis | `journalctl -u sdbx@0` and `journalctl -k -g oom`: the sample exhausted the memory ceiling, which is the limit working. |
| KVM errors in the VMM log on a new host kernel | See the host kernel note in [security.md](security.md#host-hardening); test a newer Firecracker release. |

`sdbx console` is for boot debugging only: it runs outside the unit, without
its resource limits, and with the serial output shown instead of discarded. Its output passes
through the same filter as `sdbx ssh`: colours and cursor movement stay,
other escape sequences are dropped and non-ASCII bytes show as `?`.

## Uninstall

```
for n in $(seq 0 7); do sudo systemctl stop "sdbx@$n.service"; done
sudo systemctl disable --now sdbx-firewall.service
sudo rm -f /etc/systemd/system/sdbx@.service /etc/systemd/system/sdbx-egress@.service \
           /etc/systemd/system/sdbx-egress-relay@.socket /etc/systemd/system/sdbx-egress-relay@.service \
           /etc/systemd/system/sdbx-firewall.service
sudo systemctl daemon-reload
sudo rm -rf /srv/jailer/firecracker /var/lib/sdbx /etc/sdbx /run/sdbx /run/sdbx-egress /var/log/sdbx
sudo rm -f /usr/local/sbin/sdbx /usr/local/bin/firecracker /usr/local/bin/jailer
sudo rm -f /etc/tmpfiles.d/sdbx-ksm.conf   # KSM stays off until the next boot
for n in $(seq 0 7); do sudo ip netns del "sdbx-$n" 2>/dev/null; sudo deluser --system "sdbx-vm$n"; done
sudo deluser --system sdbx-egress; sudo deluser --system sdbx-ops
sudo apt-get remove tinyproxy          # only if sdbx-host-setup.sh installed it
sudoedit /etc/apparmor.d/local/tinyproxy   # remove the two /run/sdbx-egress/ lines
```

Stopping a unit kills only that sandbox's VMM. Nothing here changes
`net.ipv4.ip_forward` or any firewall rule outside the `inet sdbx` table.
