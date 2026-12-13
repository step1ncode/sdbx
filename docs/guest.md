# Guest image and toolbox

The guest is rebuilt from scratch and never trusted. It has no network, so every tool must be in the golden image.

## Build (`scripts/sdbx-build-image.sh`)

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

## Toolbox

The default image carries the following commands; `sdbx-tools` prints the list in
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

## Shell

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
