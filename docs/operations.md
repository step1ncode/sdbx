# Operations

Everything here runs on the host as root.

## Upgrading

The units run the installed `/usr/local/sbin/sdbx`, not your checkout. After
every `git pull`, replace the command, units and rules together:

```
sudo systemctl stop 'sdbx@*.service'
sudo install -m 0644 etc/sdbx.conf /etc/sdbx/sdbx.conf   # then re-apply your local changes
sudo ./scripts/sdbx-host-setup.sh                        # Firecracker, kernel, sdbx, units, rules
sudo ./scripts/sdbx-build-image.sh                       # golden image
sudo tests/host-test.sh
```

Re-run the setup script after raising `MAX_SLOTS`: new slots need their
accounts. Changes per release are in the
[release notes](https://github.com/step1ncode/sdbx/releases). One-time actions:

- **From 0.4.x:** remove the former shared account once no old slot runs:
  `sudo deluser --system sdbx`.
- **From 0.5.x:** remove the `sshd_config.d` file with `AllowTcpForwarding`
  and `PermitOpen`. [Remote access](#remote-access-removed-in-060) is gone.

## Remote access (removed in 0.6.0)

Guests are reachable only from their namespace: `ProxyJump` to a guest
address no longer works. Analysts open a session on the host and use `sudo
sdbx ssh`, `put` and `get`. If you need workstation access without root on
the host, use [0.5.0](https://github.com/step1ncode/sdbx/releases/tag/v0.5.0):
it bridges guest links back to the host, with nftables as the boundary.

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
| `sdbx up`: VM stopped while booting | The command prints the unit result and the last journal lines, VMM log included (also in `/var/log/sdbx/sdbx-<n>.log`). `sudo sdbx console <n>` boots it in the foreground with the serial console. |
| `sudo sdbx ...` and `sudo ./scripts/sdbx ...` behave differently | The installed copy is older than your checkout. Re-run `sudo ./scripts/sdbx-host-setup.sh`. |
| `sdbx up --egress` refused | The message names the cause: `EGRESS_PROXY` not `"yes"`, `egress.allow` empty, invalid or not root-only, nftables table not loaded (`systemctl status sdbx-firewall`, `nft -c -f /etc/sdbx/sdbx.nft`), or nothing on `127.0.0.53:53`. |
| Egress: a program cannot connect | `journalctl -u sdbx-egress@<n>` (proxy decisions), `-u sdbx-egress-relay@<n>` (relay), `journalctl -k -g 'sdbx egress reject'` (listed names resolving to non-public addresses). A program ignoring `https_proxy` reaches nothing, by design. |
| Egress: names do not resolve | `systemctl is-active systemd-resolved`, `ss -lnu 'sport = :53'` (expect `127.0.0.53`), `resolvectl query <name>`. |
| Egress: tinyproxy cannot open its configuration | AppArmor: `journalctl -k -g 'apparmor="DENIED"' -g tinyproxy`. Re-run the setup script. |
| Egress slot stopped itself: "table 'inet sdbx' is gone" | Something flushed the ruleset (often `nft flush ruleset`). Include `/etc/sdbx/sdbx.nft` from that file, then `systemctl restart sdbx-firewall`. |
| Start refused: `MemoryMax` too low | Raise `MemoryMax` in `sdbx@.service` (or with `systemctl edit sdbx@.service`) to at least `MEM_MIB` + 256 MiB. |
| VM runs, SSH does not answer | `sudo ip -n sdbx-0 addr show sdbx-tap0` (expect `172.16.42.1/30`, `UP`), then `sudo sdbx console 0`. Use `sudo sdbx ssh`, never `ssh 172.16.42.2`. |
| `sdbx get` refuses the destination | It or a parent is owned by someone other than you or root, or writable by others. Use a `0700` directory of your own. |
| Start refused: account `sdbx-vm<n>` is missing | Re-run the setup script after changing `MAX_SLOTS`. |
| VMM killed during an analysis | `journalctl -u sdbx@<n>`, `journalctl -k -g oom`: the memory ceiling working. |
| KVM errors in the VMM log on a new host kernel | See the host kernel note in [security.md](security.md#host-hardening); test a newer Firecracker release. |

`sdbx console` is for boot debugging only: see [residual risks](security.md#residual-risks-and-limits).

## Uninstall

```
sudo systemctl stop 'sdbx@*.service' 'sdbx-egress*'
sudo systemctl disable --now sdbx-firewall.service
sudo rm -f /etc/systemd/system/sdbx@.service /etc/systemd/system/sdbx-egress@.service \
           /etc/systemd/system/sdbx-egress-relay@.socket /etc/systemd/system/sdbx-egress-relay@.service \
           /etc/systemd/system/sdbx-firewall.service
sudo systemctl daemon-reload
sudo rm -rf /srv/jailer/firecracker /var/lib/sdbx /etc/sdbx /run/sdbx /run/sdbx-egress /var/log/sdbx
sudo rm -f /usr/local/sbin/sdbx /usr/local/bin/firecracker /usr/local/bin/jailer
sudo rm -f /etc/tmpfiles.d/sdbx-ksm.conf   # KSM stays off until the next boot
for ns in $(ip netns list | awk '/^sdbx-/{print $1}'); do sudo ip netns del "$ns"; done
for u in $(getent passwd | cut -d: -f1 | grep '^sdbx-vm'); do sudo deluser --system "$u"; done
sudo deluser --system sdbx-egress; sudo deluser --system sdbx-ops
sudo apt-get remove tinyproxy          # only if sdbx-host-setup.sh installed it
sudoedit /etc/apparmor.d/local/tinyproxy   # remove the two /run/sdbx-egress/ lines
```

Stopping a unit kills only that sandbox's VMM. Nothing here changes
`net.ipv4.ip_forward` or any firewall rule outside the `inet sdbx` table.
