#!/usr/bin/env bash
# sdbx-host-setup.sh - one-time preparation of the Ubuntu host. Idempotent:
# run it again after editing /etc/sdbx/sdbx.conf (for example to upgrade
# Firecracker) or after pulling a new version of this repository.
set -euo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 022

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
die()  { echo "sdbx-host-setup: $*" >&2; exit 1; }
info() { echo "==> $*"; }
warn() { echo "!!  $*" >&2; }
fetch() { curl -fsSL --proto '=https' --tlsv1.2 --retry 3 "$@"; }

[[ $EUID -eq 0 ]] || die "run as root"
[[ $(uname -m) == x86_64 ]] || die "this guide covers x86_64 hosts only"

# --- configuration -----------------------------------------------------------
install -d -m 0755 -o root -g root /etc/sdbx
install -d -m 0700 -o root -g root /etc/sdbx/keys
if [[ ! -f /etc/sdbx/sdbx.conf ]]; then
	install -m 0644 -o root -g root "$REPO/etc/sdbx.conf" /etc/sdbx/sdbx.conf
	info "installed /etc/sdbx/sdbx.conf (review it, then re-run if you change it)"
fi
# The configuration is executed as root: it must belong to root alone.
[[ $(stat -c '%u' /etc/sdbx/sdbx.conf) == 0 && ! -L /etc/sdbx/sdbx.conf ]] ||
	die "/etc/sdbx/sdbx.conf must be a regular file owned by root"
(( (8#$(stat -c '%a' /etc/sdbx/sdbx.conf) & 8#022) == 0 )) ||
	die "/etc/sdbx/sdbx.conf must not be writable by group or others"
# shellcheck source=/dev/null
. /etc/sdbx/sdbx.conf
EGRESS_PROXY=${EGRESS_PROXY:-no}

# --- KVM ---------------------------------------------------------------------
if [[ ! -c /dev/kvm ]]; then
	if grep -qw vmx /proc/cpuinfo; then
		modprobe kvm_intel || true
	elif grep -qw svm /proc/cpuinfo; then
		modprobe kvm_amd || true
	fi
fi
[[ -c /dev/kvm ]] || die "/dev/kvm is missing: enable VT-x/AMD-V in firmware (or nested virtualisation)"
[[ $(stat -fc %T /sys/fs/cgroup) == cgroup2fs ]] || die "cgroup v2 (unified hierarchy) is required"

# --- packages ----------------------------------------------------------------
info "installing host packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y --no-install-recommends \
	ca-certificates curl jq nftables iproute2 procps e2fsprogs debootstrap openssh-client tcpdump

# Optional filtering proxy for "sdbx up --egress". The package starts its own
# service with its own configuration: if this script is what installed it,
# that service is stopped and disabled. sdbx runs one instance per slot.
if [[ $EGRESS_PROXY == yes ]]; then
	if dpkg-query -W -f='${Status}' tinyproxy 2>/dev/null | grep -q "install ok installed"; then
		info "tinyproxy already installed (its own service is left as it is)"
	else
		info "installing tinyproxy for allowlisted egress"
		apt-get install -y --no-install-recommends tinyproxy
		systemctl disable --now tinyproxy.service 2>/dev/null || true
	fi
	# Ubuntu's apparmor package confines /usr/bin/tinyproxy to its default
	# configuration paths, which would deny the per-slot configuration and
	# files that sdbx writes for each slot (configuration, allowlist filter),
	# and the resolver file bound on its /etc/resolv.conf. Allow exactly those, through
	# the profile's local include, one line each so an upgrade adds what is
	# new, and reload the profile.
	if [[ -f /etc/apparmor.d/tinyproxy ]]; then
		aa_local=/etc/apparmor.d/local/tinyproxy
		install -d -m 0755 -o root -g root /etc/apparmor.d/local
		grep -qs '^# Added by sdbx-host-setup.sh' "$aa_local" ||
			echo '# Added by sdbx-host-setup.sh: per-slot files of the sdbx egress proxy.' >>"$aa_local"
		for rule in \
			'/run/sdbx-egress/slot-*.conf r,' \
			'/run/sdbx-egress/slot-*.filter r,' \
			'/etc/sdbx/egress-resolv.conf r,' \
			; do
			if ! grep -qxF "$rule" "$aa_local"; then
				echo "$rule" >>"$aa_local"
				info "allowed tinyproxy: $rule ($aa_local)"
			fi
		done
		if [[ -d /sys/kernel/security/apparmor ]] && command -v apparmor_parser >/dev/null; then
			apparmor_parser -r /etc/apparmor.d/tinyproxy ||
				die "could not reload the AppArmor profile of tinyproxy"
		fi
	fi
	# The relay between a slot's namespace and its proxy ships with systemd.
	[[ -x /usr/lib/systemd/systemd-socket-proxyd ]] ||
		die "/usr/lib/systemd/systemd-socket-proxyd is missing (package systemd)"
fi

# --- unprivileged accounts for the VMMs ----------------------------------------
# One account and one group per slot, "<SDBX_USER>-vm<slot>", so that no two
# VMMs share a uid or a gid: a compromised VMM cannot signal or trace another,
# open its TAP device or touch its files. No login shell, no home, and
# deliberately NOT in the kvm group: the jailer creates a private /dev/kvm
# node inside each jail for the account of that slot.
[[ $SDBX_USER =~ ^[a-z_][a-z0-9_-]*$ && ${#SDBX_USER} -le 26 ]] ||
	die "SDBX_USER is not a valid account name prefix (at most 26 characters)"
[[ $MAX_SLOTS =~ ^[0-9]+$ ]] || die "MAX_SLOTS must be a number"

# Create a system account with its own group, or check that an existing one
# is what sdbx expects: a system uid, no login shell, its own primary group
# with no other member, and a uid and gid that no other sdbx account uses.
# An account that is anything else would hand its rights to something else.
declare -A seen_uid=() seen_gid=()
sdbx_account() {
	local name=$1 uid gid shell group members
	if ! id -u "$name" >/dev/null 2>&1; then
		adduser --quiet --system --group --no-create-home --home /nonexistent \
			--shell /usr/sbin/nologin "$name"
	fi
	IFS=: read -r _ _ uid gid _ _ shell < <(getent passwd "$name")
	IFS=: read -r group _ _ members < <(getent group "$gid")
	(( uid > 0 && uid < 1000 )) || die "account $name has uid $uid: expected a system account"
	[[ $shell == */nologin || $shell == /bin/false ]] || die "account $name has the login shell $shell"
	[[ $group == "$name" && -z $members ]] ||
		die "account $name must have its own primary group with no other member (has $group: $members)"
	[[ -z ${seen_uid[$uid]:-} && -z ${seen_gid[$gid]:-} ]] ||
		die "account $name shares its uid or gid with ${seen_uid[$uid]:-${seen_gid[$gid]}}"
	seen_uid[$uid]=$name
	seen_gid[$gid]=$name
}

for ((n = 0; n < MAX_SLOTS && n < 64; n++)); do
	sdbx_account "$SDBX_USER-vm$n"
done
# Versions before 0.5.0 ran every VMM as the single account "$SDBX_USER".
if id -u "$SDBX_USER" >/dev/null 2>&1; then
	warn "account $SDBX_USER is no longer used; once no slot started by an older sdbx runs:"
	warn "  sudo deluser --system $SDBX_USER"
fi
# Account of the egress proxy and relay. It is created even when EGRESS_PROXY
# is "no": the nftables rules name it, so that it can never send anything it
# should not.
sdbx_account sdbx-egress
# Account of the guest-facing clients (ssh, scp): the server they talk to is
# hostile, so they never run as root. It may read the operations key and use
# the transfer directory, nothing else.
sdbx_account sdbx-ops
install -d -m 0755 -o root -g root "$SDBX_STATE" "$JAIL_BASE"
# The golden image holds the guests' SSH host key: root only.
install -d -m 0700 -o root -g root "$SDBX_STATE/images"
# Files on their way into or out of a guest, handled by sdbx-ops.
install -d -m 0750 -o root -g sdbx-ops "$SDBX_STATE/transfer"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# --- Firecracker and jailer: pinned version, verified -------------------------
if "/usr/local/bin/firecracker" --version 2>/dev/null | grep -qx "Firecracker $FC_VERSION"; then
	info "Firecracker $FC_VERSION already installed"
else
	info "downloading Firecracker $FC_VERSION"
	base="https://github.com/firecracker-microvm/firecracker/releases/download/$FC_VERSION"
	tgz="firecracker-$FC_VERSION-x86_64.tgz"
	fetch -o "$tmp/$tgz" "$base/$tgz"
	fetch -o "$tmp/$tgz.sha256.txt" "$base/$tgz.sha256.txt"
	# 1. checksum published next to the release (detects a corrupt download)
	(cd "$tmp" && sha256sum -c "$tgz.sha256.txt")
	# 2. checksum pinned in sdbx.conf (detects a replaced release)
	if [[ -n $FC_TGZ_SHA256 ]]; then
		echo "$FC_TGZ_SHA256  $tmp/$tgz" | sha256sum -c -
	else
		warn "FC_TGZ_SHA256 is empty: the release is not pinned"
	fi
	tar -xzf "$tmp/$tgz" -C "$tmp" --no-same-owner
	rel="$tmp/release-$FC_VERSION-x86_64"
	# 3. manifest inside the archive, for the two binaries we install
	(cd "$rel" && grep -E " \./(firecracker|jailer)-$FC_VERSION-x86_64\$" SHA256SUMS | sha256sum -c -)
	install -o root -g root -m 0755 "$rel/firecracker-$FC_VERSION-x86_64" /usr/local/bin/firecracker
	install -o root -g root -m 0755 "$rel/jailer-$FC_VERSION-x86_64" /usr/local/bin/jailer
fi

# --- guest kernel ---------------------------------------------------------------
kernel="$SDBX_STATE/images/vmlinux"
if [[ -s $kernel ]] && grep -q "/vmlinux-$KERNEL_SERIES\\." "$kernel.source" 2>/dev/null; then
	info "guest kernel already present ($(cut -d' ' -f1 "$kernel.source" 2>/dev/null || echo unknown source))"
else
	info "locating the Firecracker CI guest kernel, series $KERNEL_SERIES"
	s3="https://s3.amazonaws.com/spec.ccfc.min"
	prefix=$(fetch "$s3?list-type=2&prefix=firecracker-ci/&delimiter=/" |
		grep -oP '(?<=<Prefix>)firecracker-ci/[0-9]{8}-[^/]+/(?=</Prefix>)' | sort | tail -1 || true)
	[[ -n $prefix ]] || die "could not list the Firecracker CI artifacts"
	key=$(fetch "$s3?list-type=2&prefix=${prefix}x86_64/vmlinux-$KERNEL_SERIES." |
		grep -oP "(?<=<Key>)${prefix}x86_64/vmlinux-[0-9]+\.[0-9]+\.[0-9]{1,3}(?=</Key>)" | sort -V | tail -1 || true)
	[[ -n $key ]] || die "no $KERNEL_SERIES kernel under $prefix"
	fetch -o "$tmp/vmlinux" "$s3/$key"
	got=$(sha256sum "$tmp/vmlinux" | cut -d' ' -f1)
	if [[ -n $KERNEL_SHA256 ]]; then
		[[ $got == "$KERNEL_SHA256" ]] || die "kernel checksum mismatch: got $got"
	else
		warn "kernel not pinned. After reviewing, add to /etc/sdbx/sdbx.conf:"
		warn "  KERNEL_SHA256=\"$got\""
	fi
	install -o root -g root -m 0444 "$tmp/vmlinux" "$kernel"
	echo "$key $got" >"$kernel.source"
fi

# --- sdbx command, firewall, units ----------------------------------------------
info "installing sdbx, nftables rules and systemd units"
install -o root -g root -m 0755 "$REPO/scripts/sdbx" /usr/local/sbin/sdbx
install -o root -g root -m 0644 "$REPO/etc/sdbx.nft" /etc/sdbx/sdbx.nft
install -o root -g root -m 0644 "$REPO/systemd/sdbx-firewall.service" /etc/systemd/system/sdbx-firewall.service
install -o root -g root -m 0644 "$REPO/systemd/sdbx@.service" "/etc/systemd/system/sdbx@.service"
install -o root -g root -m 0644 "$REPO/systemd/sdbx-egress@.service" "/etc/systemd/system/sdbx-egress@.service"
install -o root -g root -m 0644 "$REPO/systemd/sdbx-egress-relay@.socket" "/etc/systemd/system/sdbx-egress-relay@.socket"
install -o root -g root -m 0644 "$REPO/systemd/sdbx-egress-relay@.service" "/etc/systemd/system/sdbx-egress-relay@.service"
# Hosts that guests started with --egress may reach. Empty until you fill it.
# The egress proxy's /etc/resolv.conf (bound by sdbx-egress@.service).
install -o root -g root -m 0644 "$REPO/etc/egress-resolv.conf" /etc/sdbx/egress-resolv.conf
[[ -f /etc/sdbx/egress.allow ]] || install -o root -g root -m 0644 "$REPO/etc/egress.allow" /etc/sdbx/egress.allow
systemctl daemon-reload
systemctl enable sdbx-firewall.service
systemctl restart sdbx-firewall.service

# --- SSH material -----------------------------------------------------------------
if [[ ! -f /etc/sdbx/keys/ops_ed25519 ]]; then
	ssh-keygen -q -t ed25519 -N '' -C sdbx-ops -f /etc/sdbx/keys/ops_ed25519
fi
# The clients run as sdbx-ops: it reads the key, root alone changes it.
chown root:sdbx-ops /etc/sdbx/keys /etc/sdbx/keys/ops_ed25519
chmod 0750 /etc/sdbx/keys
chmod 0640 /etc/sdbx/keys/ops_ed25519
# Public keys of the analysts allowed into the guests, one per line.
[[ -f /etc/sdbx/authorized_keys ]] || install -m 0644 -o root -g root /dev/null /etc/sdbx/authorized_keys

# --- KSM off --------------------------------------------------------------------
# Kernel same-page merging shares identical memory pages between processes;
# the time a write takes then tells whether another process (a guest, or the
# host) holds the same page. Firecracker's production host setup turns it
# off. Off now, and at every boot (tmpfiles.d). Pages already merged are
# split again ("2": unmerge, then stop).
if [[ -w /sys/kernel/mm/ksm/run ]]; then
	if [[ $(cat /sys/kernel/mm/ksm/run) != 0 ]]; then
		echo 2 >/sys/kernel/mm/ksm/run
		info "KSM turned off (memory pages are no longer shared between processes)"
	fi
	printf '%s\n' '# sdbx: kernel same-page merging off (see sdbx-host-setup.sh)' \
		'w- /sys/kernel/mm/ksm/run - - - - 2' >/etc/tmpfiles.d/sdbx-ksm.conf
fi

# --- host posture report (read-only: nothing below changes the host) --------------
info "host posture (see 'Host hardening' in the README)"
echo "    kernel:   $(uname -r)  (Firecracker validates host kernels 5.10, 6.1 and 6.18)"
echo "    SMT:      $(cat /sys/devices/system/cpu/smt/control 2>/dev/null || echo unknown)  (recommended: off / forceoff)"
echo "    KSM:      $(cat /sys/kernel/mm/ksm/run 2>/dev/null || echo unknown)  (turned off above: 0, or 2 while pages are being split)"
if grep -q '^/dev' /proc/swaps; then
	echo "    swap:     enabled  (recommended: none, guest memory could reach disk)"
else
	echo "    swap:     none"
fi
echo "    forward:  net.ipv4.ip_forward=$(cat /proc/sys/net/ipv4/ip_forward)  (not needed by sdbx; guests have no link to the host's network)"
# Stacked mounts: the last line is the visible one.
proc_opts=$(findmnt -n -l -o OPTIONS --mountpoint /proc 2>/dev/null | tail -n 1 || true)
if [[ -z $proc_opts ]]; then
	hidepid=unknown
else
	hidepid=$(sed -n 's/.*hidepid=\([^,]*\).*/\1/p' <<<"$proc_opts")
	hidepid=${hidepid:-0}
fi
echo "    proc:     hidepid=$hidepid  (optional: 2 or invisible; sdbx does not rely on it)"
echo "    egress:   EGRESS_PROXY=$EGRESS_PROXY  (\"sdbx up <slot> --egress\" $([[ $EGRESS_PROXY == yes ]] && echo available || echo disabled))"

info "done. Next: add analyst keys to /etc/sdbx/authorized_keys, then run scripts/sdbx-build-image.sh"
