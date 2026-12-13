#!/usr/bin/env bash
# sdbx-build-image.sh - build the read-only golden root filesystem.
# Re-run it to pick up guest security updates or a new GUEST_PACKAGES list;
# running sandboxes keep their own copy and are not affected.
#
# Nothing here touches the host's network or firewall: no service is started
# in the chroot, and the guest carries no firewall of its own (a sample running
# as root would remove it; isolation is enforced by the host).
set -euo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 022

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
die()  { echo "sdbx-build-image: $*" >&2; exit 1; }
info() { echo "==> $*"; }

[[ $EUID -eq 0 ]] || die "run as root"
[[ -r /etc/sdbx/sdbx.conf ]] || die "run sdbx-host-setup.sh first"
[[ $(stat -c '%u' /etc/sdbx/sdbx.conf) == 0 && ! -L /etc/sdbx/sdbx.conf ]] ||
	die "/etc/sdbx/sdbx.conf must be a regular file owned by root"
(( (8#$(stat -c '%a' /etc/sdbx/sdbx.conf) & 8#022) == 0 )) ||
	die "/etc/sdbx/sdbx.conf must not be writable by group or others"
# shellcheck source=/dev/null
. /etc/sdbx/sdbx.conf

images="$SDBX_STATE/images"
work=$(mktemp -d "$SDBX_STATE/build.XXXXXX")
root="$work/rootfs"

cleanup() {
	local m
	for m in "$root/dev/pts" "$root/proc"; do
		if mountpoint -q "$m" 2>/dev/null; then umount "$m" || true; fi
	done
	# Never delete through a mount that is still attached.
	if grep -q " $work/" /proc/self/mounts; then
		echo "sdbx-build-image: mounts left under $work, not removing it" >&2
	else
		rm -rf --one-file-system "$work"
	fi
}
trap cleanup EXIT

# Commands run in the image under construction.
# A proxy configured on the host is passed through for apt and pip.
in_guest() { chroot "$root" /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
	DEBIAN_FRONTEND=noninteractive LC_ALL=C \
	${http_proxy:+http_proxy="$http_proxy"} ${https_proxy:+https_proxy="$https_proxy"} "$@"; }

# --- base system: includes an init, which --variant=minbase alone does not ----
info "bootstrapping $GUEST_SUITE"
debootstrap --variant=minbase --components=main,universe \
	--include=systemd-sysv,udev,dbus,openssh-server,iproute2,ca-certificates \
	"$GUEST_SUITE" "$root" "$GUEST_MIRROR"

cat >"$root/etc/apt/sources.list" <<EOF
deb $GUEST_MIRROR $GUEST_SUITE main universe
deb $GUEST_MIRROR $GUEST_SUITE-updates main universe
deb $GUEST_MIRROR $GUEST_SUITE-security main universe
EOF

# --- updates and analysis toolbox ------------------------------------------------
info "installing updates and the analysis toolbox"
printf '#!/bin/sh\nexit 101\n' >"$root/usr/sbin/policy-rc.d" # no daemon starts in the chroot
chmod 0755 "$root/usr/sbin/policy-rc.d"
cp -L /etc/resolv.conf "$root/etc/resolv.conf"
mount -t proc proc "$root/proc"
mount -t devpts devpts "$root/dev/pts"
in_guest apt-get update -q
in_guest apt-get -y dist-upgrade
# shellcheck disable=SC2086
in_guest apt-get -y --no-install-recommends install $GUEST_PACKAGES
in_guest apt-get clean

# Tools that Ubuntu does not package, from PyPI, in their own virtualenv.
if [[ -n ${GUEST_PIP_PACKAGES//[[:space:]]/} ]]; then
	info "installing from PyPI: $GUEST_PIP_PACKAGES"
	in_guest python3 -m venv --system-site-packages /opt/sdbx-venv
	# Wheels only. A source distribution runs its build script at install
	# time, here as root in a chroot, and a chroot does not confine root: one
	# bad package on PyPI would own the host. Wheels are unpacked, not run.
	# shellcheck disable=SC2086
	in_guest /opt/sdbx-venv/bin/pip install --no-cache-dir --disable-pip-version-check \
		--only-binary=:all: $GUEST_PIP_PACKAGES
	for f in "$root"/opt/sdbx-venv/bin/*; do
		case ${f##*/} in
		python* | pip* | [Aa]ctivate*) ;;
		*) ln -sf "/opt/sdbx-venv/bin/${f##*/}" "$root/usr/local/bin/${f##*/}" ;;
		esac
	done
fi
umount "$root/dev/pts" "$root/proc"
rm -f "$root/usr/sbin/policy-rc.d"
rm -rf "$root"/var/lib/apt/lists/*

# --- guest configuration -----------------------------------------------------------
info "configuring the guest"
echo sdbx >"$root/etc/hostname"
: >"$root/etc/machine-id"
cat >"$root/etc/fstab" <<'EOF'
/dev/vda  /     ext4   rw,noatime                 0 0
tmpfs     /tmp  tmpfs  nosuid,nodev,size=512m     0 0
EOF

# The kernel configures eth0 from the "ip=" boot argument and publishes the
# resolver it was given in /proc/net/pnp. Both point at the host side of the
# guest link, which answers nothing: lookups are captured there, never resolved.
ln -sf /proc/net/pnp "$root/etc/resolv.conf"

# SSH: keys only. authorized_keys is injected per instance by "sdbx _prepare".
in_guest usermod -p '*' root
install -d -m 0700 "$root/root/.ssh" "$root/root/samples"
cat >"$root/etc/ssh/sshd_config.d/10-sdbx.conf" <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowAgentForwarding no
AllowTcpForwarding no
X11Forwarding no
UseDNS no
EOF
in_guest ssh-keygen -A
install -d -m 0755 "$root/run/sshd" # only needed for the syntax check below
in_guest sshd -t
rmdir "$root/run/sshd"

# Shell banner and prompt, toolbox listing. The stock Ubuntu login messages
# are switched off so that the sandbox banner is the only one.
install -m 0644 "$REPO/guest/sdbx-shell.sh" "$root/etc/sdbx-shell.sh"
install -m 0644 "$REPO/guest/sdbx-fortunes" "$root/etc/sdbx-fortunes"
install -m 0755 "$REPO/guest/sdbx-tools" "$root/usr/local/bin/sdbx-tools"
printf '%s\n' "$GUEST_TOOLBOX" >"$root/etc/sdbx-toolbox"
printf '\n[ -r /etc/sdbx-shell.sh ] && . /etc/sdbx-shell.sh\n' >>"$root/etc/bash.bashrc"
chmod -x "$root"/etc/update-motd.d/* 2>/dev/null || true
: >"$root/etc/legal"
echo 'PrintLastLog no' >>"$root/etc/ssh/sshd_config.d/10-sdbx.conf"
in_guest sdbx-tools --check || die "the image lacks commands listed in GUEST_TOOLBOX (see above)"

# Volatile journal, and no background jobs that change the image under analysis.
install -d -m 0755 "$root/etc/systemd/journald.conf.d"
printf '[Journal]\nStorage=volatile\nRuntimeMaxUse=32M\n' >"$root/etc/systemd/journald.conf.d/10-sdbx.conf"
for unit in apt-daily.timer apt-daily-upgrade.timer dpkg-db-backup.timer e2scrub_all.timer \
	fstrim.timer motd-news.timer systemd-networkd-wait-online.service; do
	ln -sf /dev/null "$root/etc/systemd/system/$unit"
done

# --- image ---------------------------------------------------------------------------
info "creating the ext4 image (${ROOTFS_SIZE_MIB} MiB, sparse)"
img="$work/rootfs.ext4"
truncate -s "${ROOTFS_SIZE_MIB}M" "$img"
mkfs.ext4 -q -F -L sdbx-root -d "$root" "$img" # populated without mounting it
e2fsck -fn "$img" >/dev/null

# Pin the guest's SSH host key for "sdbx ssh" (all instances share the image).
printf 'sdbx-guest %s\n' "$(cut -d' ' -f1,2 "$root/etc/ssh/ssh_host_ed25519_key.pub")" >"$work/known_hosts"
install -o root -g root -m 0644 "$work/known_hosts" /etc/sdbx/known_hosts

chown root:root "$img"
chmod 0400 "$img" # holds the guests' SSH host key
install -d -m 0700 -o root -g root "$images"
mv -f "$img" "$images/rootfs.ext4" # same filesystem: atomic, stays sparse
(cd "$images" && sha256sum rootfs.ext4 >rootfs.ext4.sha256)

info "golden image ready: $images/rootfs.ext4"
info "guest SSH host key: $(ssh-keygen -lf /etc/sdbx/known_hosts | cut -d' ' -f2)"
