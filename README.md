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

![Architecture of the sandbox: analyst, host, nftables enforcement point, jail, Firecracker microVM](docs/architecture.svg)

One *slot* is one microVM. Slot `n` owns the TAP device `sdbx-tap<n>`, the
subnet `172.16.42.(4n)/30`, the jail `/srv/jailer/firecracker/sdbx-<n>` and the
systemd unit `sdbx@<n>.service`. Slot 0 is therefore host `172.16.42.1`, guest
`172.16.42.2`.

### Security model

The guest is assumed to be fully compromised, as root, from the first second.
Every control that matters is therefore outside the guest.

| Boundary | Enforced by | What it stops |
|---|---|---|
| Guest to VMM | KVM, Firecracker's minimal device model (virtio block, net, rng) | Guest code touching host memory or devices |
| VMM to host | Jailer: chroot and `pivot_root`, PID namespace, unprivileged uid, seccomp filters, no API socket (`--no-api`) | A VMM escape acting as root or seeing the host filesystem |
| Resources | systemd cgroup v2 limits (`MemoryMax`, `CPUQuota`, `TasksMax`), virtio rate limiters | A sample starving the host of memory, CPU, disk or network |
| Network | nftables table `inet sdbx` on the TAP devices | Any guest-initiated connection, to the host or through it |
| Persistence | Read-only golden image, throwaway copy per start | Anything surviving from one analysis to the next |

Three consequences of that model are worth stating plainly:

- **No firewall, agent or hardening inside the guest is relied upon.** A sample
  running as root removes them.
- **The guest has a default route and a resolver, and both lead nowhere.** They
  point at the host side of the TAP, where packets are counted, logged, captured
  and dropped. A sample shows what it tries to contact without contacting it.
- **The guest disk is never mounted on the host after it has run.** Artifacts
  leave over SSH, pulled by the host.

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

# 1. Host: packages, unprivileged account, verified Firecracker + jailer,
#    guest kernel, nftables rules, systemd units. Idempotent.
sudo ./scripts/sdbx-host-setup.sh

# 2. Who may log in to the guests: one SSH public key per line.
sudoedit /etc/sdbx/authorized_keys

# 3. Golden image (debootstrap, a few minutes). Re-run to refresh it.
sudo ./scripts/sdbx-build-image.sh
```

Settings live in `/etc/sdbx/sdbx.conf`: Firecracker version and checksum, guest
suite and package list, vCPU and memory per instance, address range, number of
slots. Step 1 prints the SHA-256 of the guest kernel it downloaded; paste it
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

## Daily use

```
sudo sdbx up 0                          # fresh VM, waits for SSH
sudo sdbx put 0 ./sample.bin            # lands in /root/samples/
sudo sdbx pcap 0 /var/tmp/case-42.pcap  # in another terminal: capture guest traffic
sudo sdbx ssh 0                         # root shell in the guest
sudo sdbx get 0 /root/samples/report.json /var/tmp/case-42/
sudo sdbx down 0                        # VM, disk and TAP are destroyed
sudo sdbx status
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
them with tools on the host.

### Remote access

Analysts do not need root on the host. They connect from their workstation
through the host with `ProxyJump`, authenticated end to end by their own key
(listed in `/etc/sdbx/authorized_keys`, injected into each new instance):

```
# ~/.ssh/config on the analyst workstation
Host dfir-sandbox
    HostName sandbox-host.example.org
    User alice
    ForwardAgent no

Host sdbx0
    HostName 172.16.42.2
    User root
    ProxyJump dfir-sandbox
    ForwardAgent no
    ForwardX11 no
    HostKeyAlias sdbx-guest
    UserKnownHostsFile ~/.ssh/known_hosts_sdbx
```

Copy `/etc/sdbx/known_hosts` from the host to `~/.ssh/known_hosts_sdbx` once per
image build: every instance of an image presents the same pinned host key.
Never forward an SSH agent or X11 into a guest.

On the host, limit what analyst accounts can forward to:

```
# /etc/ssh/sshd_config.d/20-sdbx.conf
Match Group sdbx-analysts
    AllowTcpForwarding local
    PermitOpen 172.16.42.2:22 172.16.42.6:22
    AllowAgentForwarding no
    X11Forwarding no
```

## How it works

### Host setup (`scripts/sdbx-host-setup.sh`)

- Downloads the pinned Firecracker release over HTTPS and checks it three
  times: against the checksum published with the release, against the hash
  pinned in `sdbx.conf`, and against the manifest inside the archive. Installs
  `firecracker` and `jailer` as `root:root 0755` in `/usr/local/bin`.
- Creates the system account `sdbx`: no shell, no home, and not a member of
  `kvm`. The jailer creates a private `/dev/kvm` node in each jail for that
  account, so group membership would only widen access.
- Fetches the guest kernel from the Firecracker CI artifacts, series 6.18 (the
  series Firecracker supports until mid-2028; its support for 6.1 guests ended
  in September 2026). The guest boots with `nomodule`, so no kernel module can
  be loaded, by the image or by a sample. Upstream publishes these kernels for
  demonstration; see [Limits and options](#limits-and-options).
- Installs `/etc/sdbx/sdbx.nft` and enables `sdbx-firewall.service`.
- Ends with a read-only report of host posture (SMT, KSM, swap).

### Golden image (`scripts/sdbx-build-image.sh`)

- `debootstrap --variant=minbase` plus `systemd-sysv`, `udev`, `dbus`,
  `openssh-server`. `minbase` alone has no init system and cannot boot.
- Installs the toolbox from `GUEST_PACKAGES` in a chroot where no service can
  start (`policy-rc.d`), and where nothing touches the host's firewall.
- Optionally installs `GUEST_PIP_PACKAGES` from PyPI into `/opt/sdbx-venv`.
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
| Network | `tcpdump` `tshark` `ngrep` `nc` `socat` |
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

**Prepare.** Refuses to continue if the nftables table is not loaded or if the
unit's `MemoryMax` is below guest RAM plus 256 MiB. Copies the golden image
into the jail (`cp --reflink=auto --sparse=always`), injects the authorised
keys, creates the TAP device owned by the `sdbx` account, and writes the VM
configuration.

**Launch.** Runs the jailer, then stays in the foreground until the VMM exits:

```
jailer --id sdbx-0 \
       --exec-file /usr/local/bin/firecracker \
       --uid <sdbx> --gid <sdbx> \
       --chroot-base-dir /srv/jailer \
       --cgroup-version 2 --parent-cgroup <cgroup of sdbx@0.service> \
       --resource-limit no-file=1024 \
       --new-pid-ns \
       -- \
       --config-file /vm.json --no-api \
       --log-path /firecracker.log --level Warning --show-level
```

Paths after `--` are relative to the jail root. The cgroup is the one systemd
created for the unit, so limits are declared once, in the unit file, and
systemd remains the only writer of the cgroup tree.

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
off. It copies the VMM log to `/var/log/sdbx/sdbx-<n>.log`, prints its tail to
the journal, deletes the TAP device and removes the whole jail, disk included.

### Network isolation (`etc/sdbx.nft`)

```
table inet sdbx {
	chain guest_in {
		type filter hook prerouting priority mangle; policy accept;
		iifname "sdbx-tap*" ct state established,related accept
		iifname "sdbx-tap*" limit rate 20/second burst 40 packets log prefix "sdbx guest drop: "
		iifname "sdbx-tap*" counter drop
	}
	chain input {
		type filter hook input priority filter - 10; policy accept;
		iifname "sdbx-tap*" ct state established,related accept
		iifname "sdbx-tap*" counter drop
	}
	chain forward {
		type filter hook forward priority filter - 10; policy accept;
		iifname "sdbx-tap*" counter drop
		oifname "sdbx-tap*" counter drop
	}
	chain output {
		type filter hook output priority filter - 10; policy accept;
		oifname "sdbx-tap*" tcp dport 22 accept
		oifname "sdbx-tap*" counter drop
	}
}
```

The host may open TCP port 22 towards a guest; a guest may answer that session
and nothing else. Guest-initiated packets are dropped in `prerouting`, before
any routing decision, so they are logged whether or not the host forwards
packets; the `input` and `forward` chains repeat the verdict as defence in
depth. A `drop` verdict is final across all netfilter tables, so these rules
hold whatever ufw or Docker add, and whatever the value of
`net.ipv4.ip_forward`, which this setup neither needs nor changes. The table
covers IPv4 and IPv6; IPv6 is also disabled on each TAP device.

`sdbx@.service` is bound to `sdbx-firewall.service`: stopping the rules stops
the sandboxes first. One residual risk remains: a third party that runs
`nft flush ruleset` removes the table while guests are running. If you manage
the host firewall with such a file, include `/etc/sdbx/sdbx.nft` from it.

## Acceptance tests

Run these after installation and after every host kernel, Firecracker or image
change. Each line states the expected result.

```
sudo sdbx up 0
sudo sdbx ssh 0 'uname -r; systemctl is-system-running'      # 6.18.x ; running

sudo sdbx ssh 0 'sdbx-tools --check && echo toolbox complete' # toolbox complete

# The guest cannot reach the host or anything behind it.
sudo sdbx ssh 0 'timeout 5 bash -c "</dev/tcp/172.16.42.1/22" && echo REACHED || echo blocked'   # blocked
sudo sdbx ssh 0 'timeout 5 bash -c "</dev/tcp/1.1.1.1/443"   && echo REACHED || echo blocked'   # blocked
sudo nft list table inet sdbx | grep counter                 # drop counters are non-zero
sudo journalctl -k -g 'sdbx guest drop' -n 5                 # the two attempts above are logged

# The VMM is confined.
ps -o user=,pid=,args= -C firecracker                        # user sdbx, --id sdbx-0
systemctl show sdbx@0 -p MemoryMax -p MemoryCurrent -p TasksCurrent

# Nothing persists.
sudo sdbx ssh 0 'touch /root/marker'
sudo sdbx down 0 && sudo sdbx up 0
sudo sdbx ssh 0 'ls /root/marker'                            # No such file or directory
sudo sdbx down 0
ls /srv/jailer/firecracker/ ; ip link show sdbx-tap0         # empty ; does not exist
```

## Host hardening

The points below come from Firecracker's
[production host setup guide](https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md).
The setup script reports them and changes none of them.

- **Disable SMT** (`nosmt` on the kernel command line) and keep microcode
  current. Samples execute arbitrary code next to your host kernel.
- **Disable KSM** (`echo 0 > /sys/kernel/mm/ksm/run`) and **swap**, so guest
  memory is neither deduplicated across VMs nor written to disk.
- Keep `/usr/local/bin/firecracker`, `/usr/local/bin/jailer`, `/srv/jailer` and
  their parents writable by root only. The jailer trusts its inputs.
- Check side-channel mitigations with
  [spectre-meltdown-checker](https://github.com/speed47/spectre-meltdown-checker).
- Ship the journal off the host. The VMM log tail, nftables drop log and unit
  state changes are your audit trail for each detonation.

## Troubleshooting

| Symptom | Where to look |
|---|---|
| `sdbx up` reports that the VM stopped while booting | The command prints the unit result and its last journal lines, which include the VMM log. That log is also kept in `/var/log/sdbx/sdbx-0.log`. `sudo sdbx console 0` boots the same instance in the foreground with the serial console, so kernel and systemd messages are visible. |
| `sudo sdbx ...` and `sudo ./scripts/sdbx ...` behave differently | The installed copy is older than your checkout. Re-run `sudo ./scripts/sdbx-host-setup.sh`. |
| Start refused: nftables table not loaded | `systemctl status sdbx-firewall`, then `sudo nft -c -f /etc/sdbx/sdbx.nft` to check the file. |
| Start refused: `MemoryMax` too low | Raise `MemoryMax` in `sdbx@.service` (or with `systemctl edit sdbx@.service`) to at least `MEM_MIB` + 256 MiB. |
| VM runs, SSH does not answer | `ip addr show sdbx-tap0` (expect `172.16.42.1/30`, state `UP`), then `sudo sdbx console 0`. |
| VMM killed during an analysis | `journalctl -u sdbx@0` and `journalctl -k -g oom`: the sample exhausted the memory ceiling, which is the limit working. |
| KVM errors in the VMM log on a new host kernel | See the compatibility note above; test a newer Firecracker release. |

`sdbx console` is for boot debugging only: it runs outside the unit, without
its resource limits, and with the serial device enabled.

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
- **One account for all VMMs.** Upstream recommends a distinct uid and gid per
  microVM. With several concurrent slots, derive the uid from the slot number.
- **Memory acquisition.** Removing `--no-api` and adding an API socket allows
  pausing the VM and writing a full memory snapshot for forensics, at the cost
  of one more interface to protect.
- **Stricter network isolation.** Passing `--netns` to the jailer and keeping
  each TAP device in its own network namespace removes the dependency on the
  nftables table being loaded. It costs extra plumbing for SSH access.
- **Faster starts.** On XFS or Btrfs the per-start copy is a reflink and takes
  no measurable time. On ext4 it is a sparse copy of the used blocks.

## Uninstall

```
for n in $(seq 0 7); do sudo systemctl stop "sdbx@$n.service"; done
sudo systemctl disable --now sdbx-firewall.service
sudo rm -f /etc/systemd/system/sdbx@.service /etc/systemd/system/sdbx-firewall.service
sudo systemctl daemon-reload
sudo rm -rf /srv/jailer/firecracker /var/lib/sdbx /etc/sdbx /run/sdbx /var/log/sdbx
sudo rm -f /usr/local/sbin/sdbx /usr/local/bin/firecracker /usr/local/bin/jailer
sudo deluser --system sdbx
```

Stopping a unit kills only that sandbox's VMM. Nothing here changes
`net.ipv4.ip_forward` or any firewall rule outside the `inet sdbx` table.

## References

- [Firecracker jailer](https://github.com/firecracker-microvm/firecracker/blob/main/docs/jailer.md)
- [Production host setup recommendations](https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md)
- [Network setup](https://github.com/firecracker-microvm/firecracker/blob/main/docs/network-setup.md)
- [Kernel support policy](https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md)
- [Firecracker releases](https://github.com/firecracker-microvm/firecracker/releases)
