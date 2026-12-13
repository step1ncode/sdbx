![sdbx: step in sandbox, a jailed Firecracker microVM sandbox](docs/logo.svg)

# Step in sandbox

step1nsdbx a.k.a. a [jailed](https://github.com/firecracker-microvm/firecracker/blob/main/docs/jailer.md)
Firecracker microVM on Ubuntu, used as a lightweight, disposable sandbox for
malware triage and detonation, reachable over SSH only.

This guide is written for incident responders and malware analysts who already
know Linux, KVM and nftables. It explains the design, gives the scripts that
implement it, and lists what the sandbox does not protect against.

- **Host:** Ubuntu 26.04 LTS, x86_64, hardware virtualisation (VT-x or AMD-V).
- **VMM:** Firecracker v1.18.0, pinned and checksum-verified, started by its jailer.
- **Guest:** Ubuntu 24.04 userland on the Firecracker CI kernel 6.18, with a
  command-line forensics and reverse-engineering toolbox. Rebuilt from scratch,
  never trusted.

## Architecture

![Architecture of the sandbox: analyst, host, per-slot network namespace, jail, Firecracker microVM](docs/architecture.svg)

One *slot* is one microVM. Slot `n` owns the network namespace `sdbx-<n>`
(holding its TAP device `sdbx-tap<n>` and nothing else), the subnet
`172.16.42.(4n)/30` inside that namespace, the VMM account `sdbx-vm<n>`, the
jail `/srv/jailer/firecracker/sdbx-<n>` and the systemd unit
`sdbx@<n>.service`. Slot 0 is therefore `172.16.42.1` (the namespace's side
of the link) and guest `172.16.42.2`.

### Security model

The guest is assumed to be fully compromised, as root, from the first second.
Every control that matters is therefore outside the guest.

| Boundary | Enforced by | What it stops |
|---|---|---|
| Guest to VMM | KVM, Firecracker's minimal device model (virtio block, net, rng) | Guest code touching host memory or devices |
| VMM to host | Jailer: chroot and `pivot_root`, PID namespace, a network namespace of its own (`--netns`), a distinct unprivileged uid and gid per slot, seccomp filters, no API socket (`--no-api`) | A VMM escape acting as root, seeing the host filesystem or the host's network stack, or reaching another slot's VMM |
| Resources | systemd cgroup v2 limits (`MemoryMax`, `CPUQuota`, `TasksMax`), virtio rate limiters | A sample starving the host of memory, CPU, disk or network |
| Network | The guest link ends inside the slot's own network namespace, which has no other interface and no route: the host's network namespace has no interface towards any guest | Any connection from a guest to the host, through it, or to another slot, whatever the host firewall, ufw, Docker or `net.ipv4.ip_forward` say |
| Host clients | `ssh`, `scp` run in a transient systemd service of their own, inside the slot's namespace, as the account `sdbx-ops`: no capability, IPv4 towards the guest only, no Unix socket, an empty `/home`, `/root` and `/var`, everything they start dies with them; root only stages and checks files. Guest output shown on a terminal is filtered | A hostile SSH server exploiting a client bug to act as root, to read host files or to stay behind; a guest writing to the operator's terminal (clipboard, title, links) |
| Persistence | Read-only golden image, throwaway copy per start | Anything surviving from one analysis to the next |

Three consequences of that model are worth stating plainly:

- **No firewall, agent or hardening inside the guest is relied upon.** A sample
  running as root removes them.
- **The guest has a default route and a resolver, and both lead nowhere.** They
  point at the namespace's side of the link, where nothing listens and from
  where nothing is routed. `sdbx pcap` records what a sample tries to
  contact; it contacts nothing.
- **The guest disk is never mounted on the host after it has run.** Artifacts
  leave over SSH, pulled by the host.

One exception to "reaches nothing" exists, and it is opt-in per sandbox:
[allowlisted egress](#allowlisted-egress-optional), for running an untrusted
program that needs one API.

## Requirements

- A dedicated host is strongly preferred. The sandbox shares CPU caches and a
  kernel with everything else on the machine.
- `/dev/kvm` present, cgroup v2 (the only mode on Ubuntu 26.04).
- Outbound HTTPS from the host to `github.com`, `s3.amazonaws.com` and an Ubuntu
  mirror, at build time only.

**Compatibility note.** Firecracker v1.18 validates host kernels 5.10, 6.1 and
6.18 ([kernel support policy](https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md)).
Ubuntu 26.04 ships Linux 7.0, which is outside that matrix: run the
[acceptance tests](#acceptance-tests) below on your host before relying on it,
and again after each kernel or Firecracker upgrade.

## Install

```
git clone https://github.com/step1ncode/sdbx.git && cd sdbx

# 1. Host: packages, one unprivileged account per slot, verified Firecracker + jailer,
#    guest kernel, nftables rules, systemd units. Idempotent.
sudo ./scripts/sdbx-host-setup.sh

# 2. Who may log in to the guests: one SSH public key per line.
sudoedit /etc/sdbx/authorized_keys

# 3. Golden image (debootstrap, a few minutes). Re-run to refresh it.
sudo ./scripts/sdbx-build-image.sh
```

Settings live in `/etc/sdbx/sdbx.conf`: Firecracker version and checksum, guest
suite and package list, vCPU and memory per instance, address range, number of
slots, and whether allowlisted egress is available. The file is executed by
root: the scripts refuse it unless it is owned by root and writable by nobody
else. `sdbx version` prints the installed version (this guide describes 0.6.1;
see the [releases](https://github.com/step1ncode/sdbx/releases)). Step 1 prints the SHA-256 of the guest kernel it downloaded; paste it
into `KERNEL_SHA256` so that later runs refuse a different kernel.

### Upgrading an existing installation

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
[Host hardening](#host-hardening)). The egress relay of 0.6.0 did not start:
its unit gave it a PID namespace of its own, in which it ignored the socket
systemd passed it. `ssh` and `scp` now run through `systemd-run`, in a
transient service per transfer (`sdbx-client-<slot>-<pid>.service`).

## Daily use

```
sudo sdbx up 0                          # fresh VM, waits for SSH
sudo sdbx put 0 ./sample.bin            # lands in /root/samples/
sudo sdbx pcap 0 /var/tmp/case-42.pcap  # in another terminal: capture guest traffic
sudo sdbx ssh 0                         # root shell in the guest
sudo sdbx get 0 /root/samples/report.json /var/tmp/case-42/
sudo sdbx down 0                        # VM, disk, TAP and namespace are destroyed
sudo sdbx status                        # slots, state, address, egress
```

An interactive shell in the guest opens with the sandbox banner and a prompt
in the radare2 style, where the "address" is the exit status of the last
command (green for 0, red otherwise):

```
         _ _
 ___  __| | |____  __
/ __|/ _` | '_ \ \/ /
\__ \ (_| | |_) >  <
|___/\__,_|_.__/_/\_\
 step in sandbox: a jailed Firecracker microVM
 -- r2 says "invalid address". The sandbox says "invalid internet".

 samples: ~/samples   tools: sdbx-tools   network: none, by design
 This VM and its disk are destroyed at "sdbx down". Copy results out first.

[0x00000000] sandbox:~> r2 -A samples/sample.bin
```

The one-liner is picked at random from `guest/sdbx-fortunes`; add your own,
one per line. Nothing is printed for non-interactive sessions, so `scp` and
`sdbx ssh <slot> <command>` are not disturbed. `SDBX_NO_BANNER=1` silences it.

`sdbx down` is destructive by design. Pull what you need first. Files copied
out of a guest are hostile: store them on a `noexec` filesystem and never open
them with tools on the host. `sdbx get` keeps regular files and directories
only, removes every execute, setuid and setgid bit, and refuses to overwrite
anything that already exists in the destination. The destination must belong
to you or to root and must not be writable by anyone else, nor may any of its
parents (sticky directories such as `/tmp` excepted): root writes into it, and
someone else able to change it could redirect those writes. `sdbx put` copies
regular files only.

### Allowlisted egress (optional)

By default a guest reaches nothing, and malware slots should stay that way.
Some work needs exactly one way out: typically an untrusted program, such as
an AI agent under evaluation, that must call its model's API. A slot can be
started with a filtered path for that:

```
# Once: enable the option and say which hosts may be reached.
sudoedit /etc/sdbx/sdbx.conf            # EGRESS_PROXY="yes"
sudo ./scripts/sdbx-host-setup.sh       # installs tinyproxy and leaves it stopped
sudoedit /etc/sdbx/egress.allow         # one host name per line

# Per sandbox: only slots started with --egress get the path.
sudo sdbx up 3 --egress
sudo sdbx status                        # EGRESS column: allowlist or none
sudo journalctl -u sdbx-egress@3 -f     # every request, allowed or refused
```

`/etc/sdbx/egress.allow` takes exact names (`api.example.com`) and subdomain
wildcards (`*.example.com`, which does not include `example.com` itself).
Addresses, ports, paths and other patterns are refused. The list is read when
a slot starts.

What enforces it:

- **The guest's packets still never leave its namespace.** The guest connects
  to `172.16.42.(4n+1):3128`, a socket that systemd binds inside the slot's
  namespace (`sdbx-egress-relay@<n>.socket`). A relay,
  `systemd-socket-proxyd`, receives that socket and copies each connection,
  byte for byte, to the slot's proxy. Only the stream crosses; no packet does.
- **A proxy per slot.** `sdbx-egress@<n>.service` runs one tinyproxy instance
  on the host's loopback, `127.42.<n>.1:842`. It allows `CONNECT` to port 443
  of a listed name and answers 403 to everything else, including address
  literals. The port is below 1024, so no unprivileged host user can bind it
  first; binding it is the proxy's only capability.
- **Nothing else on the host can use the proxy.** nftables rejects every
  connection to `127.42.0.0/16:842` that does not come from the account
  `sdbx-egress`, which runs the relay. Root is refused too.
- **The proxy account cannot go where the guest must not.** nftables limits
  the account `sdbx-egress` to the proxies on loopback, DNS through the
  host's systemd-resolved stub (`127.0.0.53`), and tcp/443 towards public IPv4
  addresses. Non-public destinations are refused before any port is
  considered: a listed name that resolves to a private, loopback or
  link-local address (your intranet, a cloud metadata service), or a DNS
  server on an internal network, is rejected and logged with the prefix
  `sdbx egress reject:`. A host that does not resolve through
  systemd-resolved needs that rule adapted.
- **Fail closed.** An egress slot does not start without the nftables table,
  the proxy stops when `sdbx-firewall.service` stops, and a running egress
  slot is stopped within a second if the table disappears.
- **The proxy and the relay are confined.** Their units have a read-only view
  of the host, a private `/tmp`, a system-call filter, and a PID namespace,
  `/proc` view and IPC namespace of their own: although every slot's proxy
  runs as `sdbx-egress`, one cannot see, signal or trace another's.
  On Ubuntu, AppArmor also confines tinyproxy; the setup script allows it to
  read the two per-slot files sdbx writes, and nothing more.
- **In the guest**, `https_proxy` is set for every SSH session and the banner
  says so. There is still no DNS and no direct connection: a program that
  ignores the proxy variables reaches nothing.

What it does not do:

- **It filters destinations, not content.** TLS is not intercepted. Every
  listed host is a channel through which the guest can send out whatever it
  can read. Put in the guest only what may leave it.
- **It trusts the name in the `CONNECT` request.** It does not compare it with
  the TLS server name inside the tunnel. On a CDN that serves many sites, an
  allowed name can be a door to its neighbours (domain fronting). List
  dedicated API hosts, not CDN-wide wildcards.
- **Port 443 over IPv4 only.**
- **tinyproxy is the one host process that parses what a guest sends**, on
  egress slots only. It comes from Ubuntu's `universe` component, which Canonical does not
  cover with standard security maintenance.

### Remote access (removed in 0.6.0)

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

## How it works

### Host setup (`scripts/sdbx-host-setup.sh`)

- Downloads the pinned Firecracker release over HTTPS and checks it three
  times: against the checksum published with the release, against the hash
  pinned in `sdbx.conf`, and against the manifest inside the archive. Installs
  `firecracker` and `jailer` as `root:root 0755` in `/usr/local/bin`.
- Creates one system account and group per slot, `sdbx-vm<n>`, as upstream
  recommends: no two VMMs share a uid or gid, so a compromised VMM cannot
  signal, trace or share files with another. The accounts have no shell, no
  home, and are not members of `kvm`. The jailer creates a private
  `/dev/kvm` node in each jail for the account of that slot, so group
  membership would only widen access.
- With `EGRESS_PROXY="yes"`: installs tinyproxy, and lets Ubuntu's AppArmor
  profile for it read the per-slot configuration and filter
  (`/etc/apparmor.d/local/tinyproxy`).
- Creates the account `sdbx-egress` for the optional proxy and relay. It
  exists even when egress is disabled, because the firewall rules name it.
- Creates the account `sdbx-ops`, which runs `ssh` and `scp` towards the
  guests. It may read the operations key (`/etc/sdbx/keys`, `root:sdbx-ops`)
  and use `/var/lib/sdbx/transfer`, nothing else.
- Checks that every sdbx account, new or existing, is a system account with
  no login shell and a primary group of its own with no other member, and
  that no two of them share a uid or gid. It stops otherwise, rather than
  hand an account's rights to something else.
- Keeps the golden image directory readable by root only: the image holds the
  SSH host key of the guests.
- Fetches the guest kernel from the Firecracker CI artifacts, series 6.18 (the
  series Firecracker supports until mid-2028; its support for 6.1 guests ended
  in September 2026). The guest boots with `nomodule`, so no kernel module can
  be loaded, by the image or by a sample. Upstream publishes these kernels for
  demonstration; see [Limits and options](#limits-and-options).
- Installs `/etc/sdbx/sdbx.nft`, which confines the egress proxy, and enables
  `sdbx-firewall.service`.
- Turns KSM (kernel same-page merging) off, now and at every boot
  (`/etc/tmpfiles.d/sdbx-ksm.conf`).
- Ends with a read-only report of host posture (SMT, KSM, swap).

### Golden image (`scripts/sdbx-build-image.sh`)

- `debootstrap --variant=minbase` plus `systemd-sysv`, `udev`, `dbus`,
  `openssh-server`. `minbase` alone has no init system and cannot boot.
- Installs the toolbox from `GUEST_PACKAGES` in a chroot where no service can
  start (`policy-rc.d`), and where nothing touches the host's firewall.
- Optionally installs `GUEST_PIP_PACKAGES` from PyPI into `/opt/sdbx-venv`,
  from wheels only (`--only-binary=:all:`). A source distribution would run
  its build script as root in the chroot, which does not confine root.
- Fails if a command listed in `GUEST_TOOLBOX` is missing from the image.
- Installs the banner, the prompt and `sdbx-tools` from `guest/`.
- SSH accepts public keys only; root has no password. Network configuration
  comes from the kernel command line (`ip=`), so the image is identical for
  every slot.
- Writes the tree into a sparse ext4 file with `mkfs.ext4 -d`, without mounting
  it, and installs it root-owned and read-only.

### Guest toolbox

The guest has no network, so every tool must be in the golden image. The
default image carries the following commands; `sdbx-tools` prints the list in
the guest and marks anything missing.

| Category | Commands |
|---|---|
| Reverse engineering | `r2` `rabin2` `rasm2` `radiff2` `gdb` `gdbserver` `objdump` `readelf` `nm` `strings` `eu-readelf` `patchelf` `nasm` `ndisasm` `cstool` `checksec` `upx` |
| PE, MSI and Office | `readpe` `pescan` `pesec` `osslsigncode` `msiextract` `innoextract` `olevba` `oleid` `rtfobj` |
| Triage | `file` `xxd` `hexdump` `hexedit` `hexyl` `yara` `ssdeep` `hashdeep` `sha256sum` `binwalk` `exiftool` `exiv2` `qpdf` `pdftotext` `jq` `rg` |
| Dynamic analysis | `strace` `ltrace` `inotifywait` `lsof` `ss` `ps` `pstree` `pidstat` `unhide` `chkrootkit` |
| Disk and artefact forensics | `fls` `icat` `mmls` `fsstat` `tsk_recover` `foremost` `scalpel` `photorec` `ewfinfo` `affinfo` `dc3dd` `sqlite3` `hivexsh` `evtxexport` `regfexport` `pffexport` `vol` |
| Network | `tcpdump` `tshark` `ngrep` `nc` `socat` `curl` |
| Archives | `unzip` `zip` `7z` `cabextract` `unar` `zstd` `xz` `lz4` `cpio` `unsquashfs` |

Python modules for scripting: `capstone`, `pefile`, `elftools`, `magic`, `yara`.

Three points to know before relying on it:

- **Versions are those of Ubuntu 24.04.** radare2 is 5.5.0 and binwalk is
  2.3.4. If you need current releases, build them into the image yourself.
- **`olevba`, `oleid`, `rtfobj` (oletools) and `vol` (Volatility 3) come from
  PyPI**, because Ubuntu 24.04 does not package them. That is a second supply
  chain, fetched at build time. Pin versions in `GUEST_PIP_PACKAGES`, or set it
  to `""` and remove those commands from `GUEST_TOOLBOX`.
- **Not included:** Ghidra, capa, FLOSS, rizin and YARA rule sets are not in
  the Ubuntu archive. Copy them in with `sdbx put`, or add them to the image.

To change the toolbox, edit `GUEST_PACKAGES` and `GUEST_TOOLBOX` in
`/etc/sdbx/sdbx.conf` and rebuild the image.

`sdbx up <n>` starts `sdbx@<n>.service`, which runs three steps.

**Prepare.** Refuses to continue if the unit's `MemoryMax` is below guest RAM
plus 256 MiB, or, for an egress slot, if the nftables table is not loaded. Copies the golden image
into the jail (`cp --reflink=auto --sparse=always`), injects the authorised
keys while the copy still belongs to root, builds the slot's network (below),
and writes the VM configuration.

The VMM gets a network namespace of its own, `sdbx-<n>`, and the whole guest
link lives in it. The namespace holds one interface besides loopback: the
TAP device `sdbx-tap<n>`, usable only by the slot's account, with the address
`172.16.42.(4n+1)/30`. It has no route beyond that /30, IPv6 disabled, strict
source validation (`rp_filter=1`) and loopback down. Nothing connects it to
the host's network namespace. A guest can therefore reach that one address,
where nothing listens (except the egress relay, on egress slots), and
nothing else: not the host's services, not the host's other networks, not
another slot. A compromised VMM is in the same position: it sees none of the
host's interfaces or listening sockets, loopback and abstract Unix sockets
included. None of this depends on nftables, ufw, Docker or
`net.ipv4.ip_forward`, and the host needs no forwarding setting for it.

The host reaches a guest only by running a command inside the namespace:
`sdbx ssh`, `put`, `get`, `pcap` and the SSH check of `sdbx up` run their
`ssh`, `scp`, `tcpdump` or probe under `ip netns exec sdbx-<n>`.

**Launch.** Runs the jailer, then stays in the foreground until the VMM exits:

```
jailer --id sdbx-0 \
       --exec-file /usr/local/bin/firecracker \
       --uid <sdbx-vm0> --gid <sdbx-vm0> \
       --netns /run/netns/sdbx-0 \
       --chroot-base-dir /srv/jailer \
       --cgroup-version 2 --parent-cgroup <cgroup of sdbx@0.service> \
       --resource-limit no-file=1024 \
       --resource-limit fsize=<size of the guest disk> \
       --new-pid-ns \
       -- \
       --config-file /vm.json --no-api \
       --log-path /firecracker.log --level Warning --show-level
```

Paths after `--` are relative to the jail root. The cgroup is the one systemd
created for the unit, so limits are declared once, in the unit file, and
systemd remains the only writer of the cgroup tree. The `fsize` limit caps
every file the VMM writes at the size of the guest disk, which bounds the VMM
log, the one file in the jail a guest can make grow.

For an egress slot, the launcher checks every second while the VMM runs that
the nftables rules confining the proxy are still loaded. If they are gone, it
exits with an error and systemd kills the VMM. Slots without egress do not
depend on those rules.

With `--new-pid-ns` the jailer forks the VMM and exits. The unit is therefore
`Type=exec` on the `sdbx _launch` process, which waits for the VMM, and not
`Type=forking` on the jailer. With `Type=forking` and `--daemonize`, the jailer
goes through three short-lived processes before the VMM exists; systemd can
adopt one of them as the service's main process and stop the sandbox when it
exits, a few milliseconds into the guest's boot.

The VM configuration is deliberately short. Firecracker adds `root=/dev/vda rw`
and `pci=off` itself:

```
{
  "boot-source": {
    "kernel_image_path": "/vmlinux",
    "boot_args": "reboot=k panic=1 nomodule i8042.noaux i8042.nomux i8042.dumbkbd swiotlb=noforce net.ifnames=0 quiet 8250.nr_uarts=0 ip=172.16.42.2::172.16.42.1:255.255.255.252:sdbx:eth0:off:172.16.42.1"
  },
  "drives": [ {
    "drive_id": "rootfs", "path_on_host": "/rootfs.ext4",
    "is_root_device": true, "is_read_only": false,
    "cache_type": "Unsafe", "io_engine": "Sync",
    "rate_limiter": { "bandwidth": { "size": 104857600, "refill_time": 1000 } }
  } ],
  "machine-config": { "vcpu_count": 2, "mem_size_mib": 2048, "smt": false },
  "network-interfaces": [ {
    "iface_id": "eth0", "guest_mac": "06:00:AC:10:2A:02", "host_dev_name": "sdbx-tap0",
    "rx_rate_limiter": { "bandwidth": { "size": 12500000, "refill_time": 1000 } },
    "tx_rate_limiter": { "bandwidth": { "size": 12500000, "refill_time": 1000 } }
  } ],
  "entropy": {}
}
```

A token bucket refills `size` bytes every `refill_time` milliseconds: the values
above mean 100 MiB/s of disk and 100 Mbit/s of network in each direction. The
serial console is disabled (`8250.nr_uarts=0`), as upstream recommends for
production.

**Cleanup.** Runs when the unit stops, fails, or when the guest powers itself
off. It kills every process of the slot's account (the VMM is identified by
its uid, never by a PID file the VMM could rewrite), copies the VMM log to `/var/log/sdbx/sdbx-<n>.log`,
prints its tail to the journal, deletes the network namespace (with the TAP
device in it) and removes the whole jail, disk included. The jail was
writable by the VMM, so the log is treated as hostile: it is opened first and
judged by what was opened (a regular file with one link, at its own path, so
a symlink to a root-only file is refused even if swapped in at the last
moment), capped at 1 MiB and stripped of control characters.

### Egress confinement (`etc/sdbx.nft`)

Guests need no firewall: their packets never reach the host's network
namespace. The nftables table confines the egress path only:

```
table inet sdbx {
	set not_public {
		type ipv4_addr
		flags interval
		elements = { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8,
			     169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24,
			     192.168.0.0/16, 198.18.0.0/15, 198.51.100.0/24,
			     203.0.113.0/24, 224.0.0.0/3 }
	}

	chain output {
		type filter hook output priority filter - 10; policy accept;
		ip daddr 127.42.0.0/16 tcp dport 842 meta skuid != "sdbx-egress" counter reject
		meta skuid "sdbx-egress" jump proxy_out comment "sdbx: output"
	}

	chain proxy_out {
		oifname "lo" ip daddr 127.42.0.0/16 tcp dport 842 accept
		oifname "lo" ip saddr 127.42.0.0/16 tcp sport 842 accept
		oifname "lo" ip daddr 127.0.0.53 meta l4proto { tcp, udp } th dport 53 accept
		meta nfproto ipv6 counter reject
		ip daddr @not_public limit rate 5/second burst 10 packets log prefix "sdbx egress reject: "
		ip daddr @not_public counter reject
		tcp dport 443 accept
		counter reject comment "sdbx: proxy_out"
	}
}
```

The first rule keeps every host process, root included, away from the
per-slot proxies on loopback: only the relay, which runs as `sdbx-egress`,
connects to them. `proxy_out` then limits that account, which the relay and
the proxy share, to those proxies, the systemd-resolved stub, and TLS towards
public IPv4 addresses. The last rule of each chain carries a comment that
sdbx looks for: a chain emptied with `nft flush chain` counts as missing,
and egress slots stop. A `reject` verdict is final across all netfilter tables, so these
rules hold whatever ufw or Docker add. If you manage the host firewall with a
file that flushes the ruleset, include `/etc/sdbx/sdbx.nft` from it:
otherwise egress slots stop, while other slots are not affected.

The units add limits of their own, which hold without the table. The proxy
(`sdbx-egress@.service`) may create IPv4 sockets only: no Unix socket, so a
compromised proxy reaches neither D-Bus nor systemd nor any abstract Unix
socket of the host, which nftables cannot see. A kernel IP filter on its
cgroup (`IPAddressDeny=`) refuses private, loopback, link-local (cloud
metadata), multicast and reserved addresses and all of IPv6, except the relay
(`127.0.0.1`) and the resolver (`127.0.0.53`): another slot's proxy is out of
reach. Each proxy has a PID namespace of its own. The relay may connect to
the proxies' loopback range only, with IPv4 sockets only.

## Validation before a commit

`tests/check.sh` runs in seconds without root: bash syntax and shellcheck on
every script, `systemd-analyze verify` on the units, `nft -c` on the rules
(in a container when not root), the AppArmor rule compiled against Ubuntu's
tinyproxy profile, the shipped `sdbx.conf` against sdbx's own checks, a guard
that `sdbx@.service` keeps the host's mount namespace, the version in this
guide, and repository policy (no changelog file in the tree, no AI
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

## Acceptance tests

Run these after installation and after every host kernel, Firecracker or image
change. Each line states the expected result.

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

## Host hardening

The points below come from Firecracker's
[production host setup guide](https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md).
The setup script reports them; it changes only KSM.

- **Disable SMT** (`nosmt` on the kernel command line) and keep microcode
  current. Samples execute arbitrary code next to your host kernel.
- **KSM is turned off** by the setup script, so guest memory is never shared
  with another VM or the host. **Disable swap** too (the units already keep
  guest memory out of it with `MemorySwapMax=0`; `sdbx console` does not).
- Keep `/usr/local/bin/firecracker`, `/usr/local/bin/jailer`, `/srv/jailer` and
  their parents writable by root only. The jailer trusts its inputs.
- Check side-channel mitigations with
  [spectre-meltdown-checker](https://github.com/speed47/spectre-meltdown-checker).
- Ship the journal off the host. The VMM log tail, the egress proxy's log, the
  `sdbx egress reject` log and unit state changes are your audit trail; a
  capture taken with `sdbx pcap` records what a sample tried to reach.

## Troubleshooting

| Symptom | Where to look |
|---|---|
| `sdbx up` reports that the VM stopped while booting | The command prints the unit result and its last journal lines, which include the VMM log. That log is also kept in `/var/log/sdbx/sdbx-0.log`. `sudo sdbx console 0` boots the same instance in the foreground with the serial console, so kernel and systemd messages are visible. |
| `sudo sdbx ...` and `sudo ./scripts/sdbx ...` behave differently | The installed copy is older than your checkout. Re-run `sudo ./scripts/sdbx-host-setup.sh`. |
| Egress slot refused: nftables table not loaded | `systemctl status sdbx-firewall`, then `sudo nft -c -f /etc/sdbx/sdbx.nft` to check the file. Slots without egress do not need it. |
| Start refused: `MemoryMax` too low | Raise `MemoryMax` in `sdbx@.service` (or with `systemctl edit sdbx@.service`) to at least `MEM_MIB` + 256 MiB. |
| VM runs, SSH does not answer | `sudo ip -n sdbx-0 addr show sdbx-tap0` (expect `172.16.42.1/30`, state `UP` once the VMM runs), then `sudo sdbx console 0`. SSH to a guest works only from inside its namespace: use `sudo sdbx ssh 0`, not `ssh 172.16.42.2`. |
| `sdbx get` refuses the destination | It, or a parent, belongs to someone other than you or root, or is writable by others. Copy into a directory of your own with mode `0700`, then move the files as you need. |
| Egress: names do not resolve | The proxy may use only the systemd-resolved stub, `127.0.0.53`. Check `resolvectl status`; on a host without systemd-resolved, adapt the DNS rule of `proxy_out` in `sdbx.nft`. |
| Egress: tinyproxy cannot open its configuration | AppArmor denies it: `journalctl -k -g 'apparmor="DENIED"' -g tinyproxy`. Re-run the setup script, which adds the sdbx paths to `/etc/apparmor.d/local/tinyproxy` and reloads the profile. |
| Start refused: account `sdbx-vm<n>` is missing | The slot number is above what the setup script created accounts for. Re-run `sudo ./scripts/sdbx-host-setup.sh` after changing `MAX_SLOTS`. |
| `sdbx up --egress` refuses to start | The message says why: `EGRESS_PROXY` is not `"yes"`, `/etc/sdbx/egress.allow` lists no host, has an entry that is not a host name, or is writable by someone other than root. |
| A program in an egress slot cannot connect | `journalctl -u sdbx-egress@<n>` shows what the proxy refused, `journalctl -u sdbx-egress-relay@<n>` the relay; `journalctl -k -g 'sdbx egress reject'` shows listed names that resolve to non-public addresses. A program that ignores `https_proxy` reaches nothing, by design. |
| An egress sandbox stopped by itself with "table 'inet sdbx' is gone" | Something removed the nftables table (often `nft flush ruleset` in another firewall file). Include `/etc/sdbx/sdbx.nft` from that file, then `systemctl restart sdbx-firewall`. |
| VMM killed during an analysis | `journalctl -u sdbx@0` and `journalctl -k -g oom`: the sample exhausted the memory ceiling, which is the limit working. |
| KVM errors in the VMM log on a new host kernel | See the compatibility note above; test a newer Firecracker release. |

`sdbx console` is for boot debugging only: it runs outside the unit, without
its resource limits, and with the serial device enabled. Its output passes
through the same filter as `sdbx ssh`: colours and cursor movement stay,
other escape sequences are dropped and non-ASCII bytes show as `?`.

## Maintenance

- **Firecracker:** read the release notes, set `FC_VERSION` and `FC_TGZ_SHA256`
  in `/etc/sdbx/sdbx.conf`, re-run `sdbx-host-setup.sh`, re-run the acceptance
  tests. Never track "latest" on a production host.
- **Golden image:** re-run `sdbx-build-image.sh` on a schedule to pick up guest
  security updates, and whenever `GUEST_PACKAGES` changes. Running instances
  keep their own copy. Redistribute `/etc/sdbx/known_hosts` afterwards.
- **Guest kernel:** clear `KERNEL_SHA256`, delete
  `/var/lib/sdbx/images/vmlinux`, re-run the setup script, pin the new hash.
  Changing `KERNEL_SERIES` triggers the download by itself.

## Limits and options

- **Linux samples only, no kernel modules.** Windows and macOS samples can be
  triaged statically but not executed. Module loading is disabled at boot
  (`nomodule`), so LKM rootkits will not run. The CI kernel also lacks kprobes
  and ftrace, which rules out bpftrace-style tracing in the guest.
- **The sandbox is detectable.** The hypervisor CPUID bit, virtio devices and a
  silent network are visible to evasive samples.
- **No simulated internet.** With egress blackholed, a sample waiting for its
  C2 stalls. A fake DNS and HTTP responder in a second microVM is the natural
  next step; routing real traffic out is a different risk decision and is not
  covered here.
- **CI kernels are unsigned demonstration builds.** The checksum pin protects
  against change, not against the origin. For a stricter chain, build the
  kernel yourself from the Amazon Linux `microvm-kernel-*` tags with the
  configuration files in the Firecracker repository.
- **Egress is a destination filter.** See what
  [allowlisted egress](#allowlisted-egress-optional) does not do before
  putting anything sensitive in a slot started with `--egress`.
- **The SSH client faces a hostile server.** It ignores every configuration
  file, pins one host key and has forwarding, tunnels, local commands and
  host-key updates switched off. A client bug gives the guest the account
  `sdbx-ops` inside a transient service: the operations key, the transfer
  directory of that one transfer, read access to system files (`/usr`,
  `/etc`), and the guest's own address as the only network peer. Nothing it
  starts survives the transfer.
- **Guest output on your terminal is filtered, not trusted.** On a terminal,
  `sdbx ssh` and `sdbx console` drop every escape sequence but colours,
  cursor movement, erase, scroll region, alternate screen, cursor visibility
  and bracketed paste (no OSC 52 clipboard writes, no title, no links, no
  queries), and show non-ASCII bytes as `?`. Redirected to a file or a pipe,
  `sdbx ssh <slot> <command>` passes the bytes unchanged: do not `cat` such a
  file on a terminal. Names a guest chooses are quoted in sdbx's messages.
- **Disk space.** A guest can fill its disk copy (up to `ROOTFS_SIZE_MIB`)
  and the VMM log (capped at the same size), on the filesystem of
  `/srv/jailer`: about 12 GiB per slot with the defaults. Put `JAIL_BASE` on
  a filesystem of its own, or under a project quota, so that a sample cannot
  starve the host.
- **Memory acquisition.** Removing `--no-api` and adding an API socket allows
  pausing the VM and writing a full memory snapshot for forensics, at the cost
  of one more interface to protect.
- **No remote access through the host.** Guests are reachable only from
  their namespace, so analysts need `sudo sdbx ssh` on the host. Use
  [sdbx 0.5.0](https://github.com/step1ncode/sdbx/releases/tag/v0.5.0) if
  you need `ProxyJump` from workstations; see
  [Remote access](#remote-access-removed-in-060).
- **No firewall log of what a guest attempts.** The attempts end in the
  slot's namespace, outside the host's nftables: record them with
  `sdbx pcap`.
- **Faster starts.** On XFS or Btrfs the per-start copy is a reflink and takes
  no measurable time. On ext4 it is a sparse copy of the used blocks.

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

## References

- [Firecracker jailer](https://github.com/firecracker-microvm/firecracker/blob/main/docs/jailer.md)
- [Production host setup recommendations](https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md)
- [Network setup](https://github.com/firecracker-microvm/firecracker/blob/main/docs/network-setup.md)
- [Kernel support policy](https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md)
- [Firecracker releases](https://github.com/firecracker-microvm/firecracker/releases)
