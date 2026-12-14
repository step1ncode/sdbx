# Security model, host hardening and residual risks

The guest is assumed compromised, as root, from the first instruction. No
control inside the guest (firewall, agent, hardening) is relied upon.

## Boundaries

| Boundary | Enforced by | Stops |
|---|---|---|
| Guest → VMM | KVM; Firecracker's device model (virtio block, net, rng; no PCI). The 8250 serial device cannot be removed and guest root can write to it whatever `8250.nr_uarts=0` says: in normal runs the VMM's standard output, where it ends, is `/dev/null` | Guest code reaching host memory or devices; guest bytes in the host journal |
| VMM → host | Jailer: `pivot_root` into a per-slot jail, new PID namespace, `--netns` into the slot's namespace, a uid/gid per slot (`sdbx-vm<n>`, no supplementary groups), seccomp, `--no-api`, `RLIMIT_NOFILE`, `RLIMIT_FSIZE` = disk size | A VMM escape acting as root, seeing host files, host interfaces or listening sockets (abstract Unix sockets included), or another slot's VMM |
| Network | The guest link ends in `sdbx-<n>`: one TAP, one /30, no route, no IPv6, `rp_filter=1`, loopback down. No veth, no bridge, nothing in the host's namespace | Any guest connection to the host, through it, or to another slot, independently of nftables, ufw, Docker or `ip_forward` |
| Resources | `sdbx@.service`: `MemoryMax`, `MemorySwapMax=0`, `CPUQuota`, `TasksMax`, `OOMPolicy=kill`; virtio rate limiters | Starving the host of memory, CPU, disk or network bandwidth |
| Host clients | `ssh`/`scp` via `systemd-run`: a transient service per transfer, uid `sdbx-ops`, in the slot's namespace. No capability, `AF_INET` only, cgroup IP filter allowing the guest's address only, `ProtectSystem=strict`, empty `/home` `/root` `/var`, an empty read-only `/dev/shm`, `/etc/sdbx` reduced to the key and pinned host key, private `/tmp`, PID namespace, `@system-service` seccomp; the cgroup is killed when the transfer ends. Its standard input is never the operator's terminal: a pseudo-terminal of its own for an interactive shell, `/dev/null` for a command or a transfer run from a terminal (piped or redirected input is passed on). The client ignores every config file, pins one host key, has forwarding/tunnels/local commands/host-key updates off | A hostile sshd exploiting a client bug to act as root, read operator files, reach host services, or persist; root never runs a client |
| Transfers | `put`: root stages regular files into a root-owned directory the client may only read. `get`: the client writes into a fresh directory; root takes it over (`chown -R -P`, `0700`) once the client's cgroup is gone, keeps regular files and directories only, strips execute/setuid/setgid, refuses to overwrite, and writes only into a destination no one else can modify (owner and every parent checked) | Path redirection and file-type tricks by the guest or a compromised client |
| Terminal | Guest output on a terminal (`sdbx ssh`, `sdbx console`) goes through a filter that parses each escape sequence whole and keeps it or drops it whole. Kept: printable ASCII, `\t\n\r\b`; CSI for cursor movement and position, insert/delete, erase, scroll region, SGR (colours), cursor shape and visibility, alternate screen, bracketed paste, insert mode, application cursor keys; `ESC 7`/`8`/`M`/`=`/`>`/`(B`. Dropped: OSC (52 clipboard, titles, 8 links), DCS, SOS, PM, APC, queries (`6n`, `c`, `21t`), window operations, C1 controls; non-ASCII becomes `?`. Sequences split across reads are reassembled; tested by `tests/check.sh`. Journal lines shown when a start fails are reduced to printable ASCII. Guest-chosen names in sdbx messages are `%q`-quoted | Clipboard injection (paste-jacking into a host shell), title/link spoofing, replies injected into input, terminal-emulator bugs |
| Persistence | Read-only golden image, throwaway copy per start, keys injected before first boot; the used disk is never mounted on the host | Anything surviving from one analysis to the next; host parsing a guest-modified filesystem |
| Cleanup | The VMM is found by its uid (`pgrep`/`pkill -U`), never by a PID file in the jail; the VMM log is opened first, then judged by what was opened (regular file, one link, own path), capped at 1 MiB and stripped of control characters | A guest-controlled jail redirecting root's reads, kills or writes |

Accounts are checked by the setup script: system uid, no login shell, a
primary group of its own with no members, no uid/gid shared between sdbx
accounts. It refuses to continue otherwise.

## Host hardening

From Firecracker's
[production host setup](https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md).
The setup script reports these; it changes only KSM.

- **Dedicated host.** The sandbox shares a kernel, CPU caches and the
  scheduler with everything else on the machine. A KVM bug is a full host
  compromise; the jailer only contains Firecracker bugs. Avoid running it on
  a workstation whose user is in `docker` or otherwise root-equivalent.
- **Supported host kernel.** Firecracker v1.18 validates host kernels 5.10,
  6.1 and 6.18 ([policy](https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md)).
  Ubuntu 26.04 ships 7.0: run `sudo tests/host-test.sh` after every kernel or
  Firecracker change.
- **SMT off** (`nosmt`), current microcode; check with
  [spectre-meltdown-checker](https://github.com/speed47/spectre-meltdown-checker).
  `"smt": false` in the VM config only shapes the guest's topology. The
  alternative is dedicated cores per slot (`AllowedCPUs=` on `sdbx@.service`,
  both siblings of each core).
- **KSM off**: done by the setup script (`/etc/tmpfiles.d/sdbx-ksm.conf`).
- **No swap**, or encrypted swap. The units set `MemorySwapMax=0`; `sdbx
  console` runs outside them.
- Keep `/usr/local/bin/{firecracker,jailer}`, `JAIL_BASE` and their parents
  writable by root only: the jailer trusts its inputs.
- **Ship the journal off the host**: VMM log tails, proxy and relay logs,
  `sdbx egress reject` kernel logs and unit transitions are the audit trail.
- **`/proc` `hidepid=invisible`** (optional, other local accounts only).
  sdbx does not rely on it: the VMM's jail has no `/proc`; clients and egress
  units run with `ProtectProc=invisible` in their own PID namespace. No effect
  on root, `CAP_SYS_PTRACE` or same-uid processes; may break polkit and
  logind. Test with `mount -o remount,hidepid=invisible /proc` before
  `/etc/fstab`. A `gid=` group sees every process: use a dedicated one, never
  with analysts or `sdbx-*` accounts.

## Residual risks and limits

Ordered by what a researcher should weigh first.

- **Host kernel and CPU.** See above: KVM is the one boundary sdbx cannot
  reinforce. With SMT on, cross-thread side channels between a guest vCPU and
  host processes remain.
- **Guest kernel supply chain.** The guest kernel is a Firecracker CI build
  (unsigned, published for demonstration), fetched from S3. `KERNEL_SHA256`
  pins it after first download (trust on first use); it ships empty. For a
  stricter chain, build it from the Amazon Linux `microvm-kernel-*` tags with
  the configs in the Firecracker repository. The kernel and golden image are
  not re-hashed at each start.
- **Image build.** `sdbx-build-image.sh` runs package maintainer scripts as
  root in a plain chroot on the host. Trust equals the Ubuntu archive (and
  PyPI for `GUEST_PIP_PACKAGES`, wheels only).
- **Shared guest host key.** All instances boot with the golden image's SSH
  host key, readable by guest root. Impact is limited: each guest is reachable
  only inside its own namespace.
- **Client attack surface.** A client compromise yields `sdbx-ops` inside one
  transient service: the operations key (authorised in every guest), the
  current transfer directory, read access to `/usr` and `/etc`, and the guest
  as the only peer. Nothing it starts outlives the transfer, and it can
  write only to the transfer directory and its private `/tmp`.
- **Terminal filtering is a filter.** Redirected output (`sdbx ssh <slot>
  cmd > file`) is passed unchanged; `cat` it on a terminal and the filter is
  bypassed. Files from `sdbx get` are hostile: keep them on `noexec` storage
  and do not open them with host tools.
- **Disk.** A guest can fill its disk copy (`ROOTFS_SIZE_MIB`) and the VMM log
  (capped at the same size) on the filesystem of `JAIL_BASE`: about 12 GiB per
  slot by default. `sdbx get` has no size limit: the guest decides how much
  it sends into `SDBX_STATE/transfer`. Use a dedicated filesystem or a
  project quota for both.
- **`sdbx get` keeps the names the guest chose**, hidden ones included. Copy
  into a directory made for the case, not into a home directory, where a new
  `.bash_aliases` would be read at the next login.
- **`sdbx console`** runs outside `sdbx@.service`: no cgroup limits, serial
  output shown (filtered). Boot debugging only.
- **Egress** is a destination filter with a shared account and a C parser on
  the path: see [egress.md](egress.md#what-it-does-not-do).
- **Detectability.** CPUID hypervisor bit, virtio devices and a silent network
  are visible to evasive samples. There is no simulated internet: a sample
  waiting for its C2 stalls.
- **No firewall log of guest attempts.** They end in the slot's namespace,
  outside the host's nftables: record them with `sdbx pcap`.
- **Linux samples only, no modules.** `nomodule` blocks LKM rootkits; the CI
  kernel lacks kprobes and ftrace.
- **Memory acquisition** needs the API socket (`--no-api` removed), one more
  interface to protect.
