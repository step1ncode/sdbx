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
- **What comes out is hostile.** `get` keeps regular files and directories,
  strips execute/setuid/setgid bits, never overwrites, and writes only into a
  directory that you or root own and nobody else can modify (parents
  included, sticky `/tmp` excepted). Keep results on `noexec` storage.
- **Your terminal sees filtered guest output.** What a shell and an editor
  need passes (cursor movement, insert/delete, erase, colours, alternate
  screen); clipboard (OSC 52), title, link, query and other sequences are
  dropped whole, non-ASCII shows as `?`. Output redirected to a file or pipe is unchanged,
  so do not `cat` it on a terminal.
- **Guests are reachable only from their namespace**: use `sudo sdbx ssh`, not
  `ssh 172.16.42.2`. `ProxyJump` from workstations needs
  [0.5.0](docs/operations.md#remote-access-removed-in-060).

## How it works

![Architecture: analyst, host, per-slot network namespace, jail, Firecracker microVM](docs/architecture.svg)

**Slot `n`** owns the network namespace `sdbx-<n>`, the TAP `sdbx-tap<n>`, the
subnet `172.16.42.(4n)/30` (namespace side `.4n+1`, guest `.4n+2`), the VMM
account `sdbx-vm<n>`, the jail `/srv/jailer/firecracker/sdbx-<n>` and the unit
`sdbx@<n>.service`. `sdbx up <n>` starts that unit, which runs three steps.

**1. Prepare** (`sdbx _prepare`, root)
- Refuses if `MemoryMax` < guest RAM + 256 MiB, if the slot account is missing
  or uid 0, or (egress slots) if the nftables table is not loaded.
- Copies the golden image into the jail (`cp --reflink=auto --sparse=always`),
  mounts that still-trusted copy `nosuid,nodev,noexec` to inject the
  authorised keys (refusing a symlink on any written path), unmounts it, and
  only then hands it to `sdbx-vm<n>`. A disk that has run is never mounted on
  the host again.
- Builds the namespace: loopback down, IPv6 off, `rp_filter=1`, one TAP owned
  by the slot uid with the /30, no other route. No veth or bridge links it to
  the host. The guest's default route and resolver point at the namespace
  side, where nothing listens: a sample's attempts show in `sdbx pcap` and
  reach nothing.
- Writes `vm.json`: vCPUs and memory from `sdbx.conf`, `smt: false`,
  virtio-blk and virtio-net with token-bucket limiters, `entropy`, network
  from the kernel command line (`ip=`), `nomodule`, serial unused by the
  guest kernel (`8250.nr_uarts=0`). Guest root can still write to the device:
  the launcher sends the VMM's standard output to `/dev/null`.

**2. Launch** (`sdbx _launch`)

```
jailer --id sdbx-0 --exec-file /usr/local/bin/firecracker \
       --uid <sdbx-vm0> --gid <sdbx-vm0> --netns /run/netns/sdbx-0 \
       --chroot-base-dir /srv/jailer --cgroup-version 2 --parent-cgroup <sdbx@0.service> \
       --resource-limit no-file=1024 --resource-limit fsize=<disk size> --new-pid-ns \
       -- --config-file /vm.json --no-api --log-path /firecracker.log --level Warning
```

The VMM stays in the unit's cgroup, so limits live in the unit file only.
`fsize` caps every file the VMM writes (its log is the one a guest can grow)
at the disk size. With `--new-pid-ns` the jailer forks and exits, so the
unit is `Type=exec` on the launcher, which waits for the VMM (found by uid).
On egress slots it also checks every second that the egress rules are still
loaded, and stops the slot if they are not.

**3. Cleanup** (`sdbx _cleanup`, on stop, failure or guest poweroff)
- `pkill -KILL -U sdbx-vm<n>`, then waits: the VMM is found by its account,
  never by a PID file it could forge.
- Keeps the VMM log: opened first, then accepted only as a regular file with
  one link at its own path, capped at 1 MiB, control characters stripped,
  written to `/var/log/sdbx/sdbx-<n>.log`.
- Deletes the namespace (with its TAP) and the jail, disk included.

**Clients.** `sdbx ssh`, `put` and `get` run `ssh`/`scp` through `systemd-run`,
in a transient `sdbx-client-<n>-<pid>.service`: as `sdbx-ops`, joined to
`/run/netns/sdbx-<n>`, with no capability, IPv4 only, a cgroup IP filter
allowing the guest's address alone, empty `/home`, `/root`, `/var` and
`/dev/shm`,
`/etc/sdbx` reduced to the operations key and the pinned host key, and the
whole cgroup killed when the transfer ends. Its standard input is never your
terminal (a command reads piped or redirected input only). The client ignores every config
file and has forwarding and host-key updates off. Root only stages and
inspects files. Details: [security.md](docs/security.md#boundaries).

**Egress** (opt-in per slot). systemd holds a socket inside the slot's
namespace (`172.16.42.(4n+1):3128`); `systemd-socket-proxyd` copies each
connection to a per-slot tinyproxy on host loopback, which allows `CONNECT`
to port 443 of listed names. nftables and a cgroup IP filter confine both to
public IPv4 on 443 and systemd-resolved's stub (the proxy gets its own
`resolv.conf` naming it, whatever the host's says). Path, layers and non-goals:
[egress.md](docs/egress.md).

**Host setup** (`scripts/sdbx-host-setup.sh`, idempotent)
- Firecracker: checked against the release checksum, the pinned
  `FC_TGZ_SHA256` and the archive's manifest; installed `root:root 0755`.
- Accounts `sdbx-vm<n>`, `sdbx-egress` and `sdbx-ops`, each verified: system
  uid, no shell, own group without members, no uid or gid shared.
- With `EGRESS_PROXY="yes"`: tinyproxy, plus an AppArmor local rule for the
  two per-slot files sdbx writes.
- Guest kernel (series 6.18) from the Firecracker CI artifacts, pinned by
  `KERNEL_SHA256`. Golden images and keys readable by root only.
- `sdbx.nft` and `sdbx-firewall.service`, the units, KSM off at every boot,
  and a read-only posture report (kernel, SMT, KSM, swap, forwarding, /proc hidepid).

The guest image build is described in [guest.md](docs/guest.md).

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
