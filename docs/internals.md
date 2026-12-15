# Internals

`sdbx up <n>` starts `sdbx@<n>.service`, which runs three steps.

## Prepare

`sdbx _prepare`, as root.

- Refuses if `MemoryMax` < guest RAM + 256 MiB, if the slot account is
  missing or uid 0, or (egress slots) if the nftables table is not loaded.
- Copies the golden image into the jail (`cp --reflink=auto --sparse=always`).
  While that copy is still trusted, mounts it `nosuid,nodev,noexec` to inject
  the authorised keys (a symlink on any written path is refused), unmounts it,
  then hands it to `sdbx-vm<n>`. A disk that has run is never mounted on the
  host.
- Namespace: loopback down, IPv6 off, `rp_filter=1`, one TAP owned by the slot
  uid with the /30, no other route, no veth, no bridge. The guest's default
  route and resolver point at the namespace side, where nothing listens:
  attempts show in `sdbx pcap` and reach nothing.
- `vm.json`: vCPUs and memory from `sdbx.conf`, `smt: false`, virtio-blk and
  virtio-net with token-bucket limiters, `entropy`, `ip=` and `nomodule` on
  the kernel command line, `8250.nr_uarts=0`. Guest root can still write to
  the serial device, so the VMM's standard output goes to `/dev/null`.

## Launch

`sdbx _launch`:

```
jailer --id sdbx-0 --exec-file /usr/local/bin/firecracker \
       --uid <sdbx-vm0> --gid <sdbx-vm0> --netns /run/netns/sdbx-0 \
       --chroot-base-dir /srv/jailer --cgroup-version 2 --parent-cgroup <sdbx@0.service> \
       --resource-limit no-file=1024 --resource-limit fsize=<disk size> --new-pid-ns \
       -- --config-file /vm.json --no-api --log-path /firecracker.log --level Warning
```

- The VMM stays in the unit's cgroup: limits live in the unit file only.
- `fsize` caps every file the VMM writes, its log included, at the disk size.
- With `--new-pid-ns` the jailer forks and exits. The unit is therefore
  `Type=exec` on the launcher, which waits for the VMM, found by uid.
- Egress slots: the launcher checks every second that the egress rules are
  loaded, and stops the slot if they are not.

## Cleanup

`sdbx _cleanup` runs on stop, on failure and on guest poweroff.

- `pkill -KILL -U sdbx-vm<n>`, then waits. The VMM is found by its account,
  never by a PID file it could forge.
- The VMM log is opened first, then kept only if it is a regular file with one
  link at its own path. It is capped at 1 MiB, stripped of control characters
  and written to `/var/log/sdbx/sdbx-<n>.log`.
- Deletes the namespace (with its TAP) and the jail, disk included.

## Host setup

`scripts/sdbx-host-setup.sh` is idempotent.

- Firecracker is checked against the release checksum, the pinned
  `FC_TGZ_SHA256` and the archive's manifest, then installed `root:root 0755`.
- Accounts `sdbx-vm<n>`, `sdbx-egress`, `sdbx-ops`. Each must have a system
  uid, no shell, and a group of its own without members, with no uid or gid
  shared. The script refuses to continue otherwise.
- With `EGRESS_PROXY="yes"`: tinyproxy, plus an AppArmor local rule for the
  two per-slot files sdbx writes.
- Guest kernel (series 6.18) from the Firecracker CI artifacts, pinned by
  `KERNEL_SHA256`. Golden images and keys are readable by root only.
- Installs `sdbx.nft`, `sdbx-firewall.service` and the units, and turns KSM
  off at every boot.
- Prints a read-only posture report: kernel, SMT, KSM, swap, forwarding,
  `/proc` hidepid.

Image build: [guest.md](guest.md).
