![sdbx: step in sandbox, a jailed Firecracker microVM sandbox](docs/logo.svg)

# Step in sandbox

A disposable, [jailed](https://github.com/firecracker-microvm/firecracker/blob/main/docs/jailer.md)
Firecracker microVM on Ubuntu for malware triage and detonation. The guest is
assumed root-compromised from the first instruction; every control is
outside it, and the guest reaches nothing (not the host, not the network,
not another slot) unless a slot is started with an explicit HTTPS allowlist.

- **Host:** Ubuntu 26.04 LTS, x86_64, VT-x/AMD-V, cgroup v2. A dedicated host is strongly preferred.
- **VMM:** Firecracker v1.18.0, pinned and checksum-verified, under its jailer.
- **Guest:** Ubuntu 24.04 userland, Firecracker CI kernel 6.18, a CLI forensics and RE [toolbox](docs/guest.md#toolbox).

This guide describes 0.6.3; see the [releases](https://github.com/step1ncode/sdbx/releases).

| Document | Contents |
|---|---|
| [docs/security.md](docs/security.md) | Boundaries in detail, host hardening, residual risks and limits |
| [docs/internals.md](docs/internals.md) | Slot lifecycle (prepare, launch, cleanup), host setup |
| [docs/egress.md](docs/egress.md) | Allowlisted egress: path, enforcement layers, ruleset, non-goals |
| [docs/guest.md](docs/guest.md) | Golden image build, toolbox, guest shell |
| [docs/operations.md](docs/operations.md) | Upgrading, maintenance, troubleshooting, uninstall |
| [docs/testing.md](docs/testing.md) | `tests/check.sh`, `tests/host-test.sh`, manual acceptance tests |

## Threat model at a glance

| Boundary | Enforced by |
|---|---|
| Guest → VMM | KVM, Firecracker's minimal device model |
| VMM → host | Jailer: `pivot_root`, PID namespace, `--netns`, one uid/gid per slot, seccomp, `--no-api` |
| Guest → network | Link ends in a per-slot network namespace with no route out; no dependency on nftables |
| Host → guest | Clients (`ssh`, `scp`) as an unprivileged account in a confined transient service; guest output filtered before it reaches a terminal |
| Resources | cgroup v2 limits per slot, virtio rate limiters |
| Persistence | Read-only golden image, throwaway copy per start |

Not covered, and why: [security.md, residual risks](docs/security.md#residual-risks-and-limits).
The largest is the host itself: KVM bugs, SMT side channels, and a host
kernel (7.0) outside Firecracker's validated set.

## Install

```
git clone https://github.com/step1ncode/sdbx.git && cd sdbx
sudo ./scripts/sdbx-host-setup.sh        # packages, accounts, Firecracker, guest kernel, rules, units, KSM off
sudoedit /etc/sdbx/authorized_keys       # analysts' SSH public keys, one per line
sudo ./scripts/sdbx-build-image.sh       # golden image (debootstrap, a few minutes)
sudo tests/host-test.sh                  # boots a real guest and checks the boundaries
```

Settings are in `/etc/sdbx/sdbx.conf` (root-owned, not writable by others, or
refused). The setup script prints the SHA-256 of the guest kernel it fetched:
set it as `KERNEL_SHA256` so later runs refuse a different one. Upgrades:
[operations.md](docs/operations.md#upgrading).

## Daily use

```
sudo sdbx up 0                          # fresh VM, waits for SSH
sudo sdbx put 0 ./sample.bin            # lands in /root/samples/
sudo sdbx pcap 0 /var/tmp/case-42.pcap  # another terminal: everything the guest sends
sudo sdbx ssh 0                         # root shell in the guest
sudo sdbx ssh 0 'strings -n8 samples/sample.bin' > strings.txt   # a command, raw output; input only if piped
sudo sdbx get 0 /root/samples/report.json /var/tmp/case-42/
sudo sdbx down 0                        # VM, disk, TAP and namespace destroyed
sudo sdbx status                        # slots, state, guest address, egress
sudo sdbx up 3 --egress                 # optional: HTTPS to allowlisted hosts only (docs/egress.md)
sudo sdbx console 0                     # boot debugging: serial console, no cgroup limits
```

- **`down` is destructive.** Pull results first.
- **Output is hostile.** `get` keeps regular files and directories only,
  strips execute/setuid/setgid, never overwrites, and writes only into a
  directory no one else can modify. Keep results on `noexec` storage.
- **Terminal output is filtered**, redirected output is not: never `cat` a
  redirected file on a terminal.
- **Guests are reachable only from their namespace**: `sudo sdbx ssh`, not
  `ssh 172.16.42.2`.

## How it works

![Architecture: analyst, host, per-slot network namespace, jail, Firecracker microVM](docs/architecture.svg)

**Slot `n`** owns the network namespace `sdbx-<n>`, the TAP `sdbx-tap<n>`, the
subnet `172.16.42.(4n)/30` (namespace side `.4n+1`, guest `.4n+2`), the VMM
account `sdbx-vm<n>`, the jail `/srv/jailer/firecracker/sdbx-<n>` and the unit
`sdbx@<n>.service`.

- **Lifecycle.** `sdbx up` starts the unit: root prepares a fresh disk copy
  and the namespace, the jailer starts the VMM in it, and cleanup kills the
  VMM by uid and deletes the namespace and jail. [internals.md](docs/internals.md)
- **Clients.** `ssh`/`scp` never run as root: a confined transient unit as
  `sdbx-ops`, inside the namespace. [security.md](docs/security.md#host-clients)
- **Egress** (opt-in). The guest's proxy is a systemd socket on
  `172.16.42.(4n+1):3128` in its namespace, relayed as bytes to a per-slot
  tinyproxy on `127.42.<n>.1:842` on host loopback. [egress.md](docs/egress.md)

## Validation

```
tests/check.sh             # before every commit: syntax, shellcheck, units, nft, AppArmor, config, docs, policy
tests/check.sh --kernel    # before every push: a privileged container running systemd, real units and clients
sudo tests/host-test.sh    # on the host: real Firecracker, live AppArmor
```

What each covers: [testing.md](docs/testing.md).

## References

- [Firecracker jailer](https://github.com/firecracker-microvm/firecracker/blob/main/docs/jailer.md)
- [Production host setup recommendations](https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md)
- [Network setup](https://github.com/firecracker-microvm/firecracker/blob/main/docs/network-setup.md)
- [Kernel support policy](https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md)
- [Firecracker releases](https://github.com/firecracker-microvm/firecracker/releases)
