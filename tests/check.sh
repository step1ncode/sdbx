#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2001,SC2016  # sources the repo config; single-quoted bash -c on purpose
# tests/check.sh - validation to run before every commit.
#
#   tests/check.sh            static checks, no root needed (seconds)
#   tests/check.sh --kernel   also the network-namespace test, in a disposable
#                             privileged container (needs Docker; about a minute)
#
# Static: bash syntax, shellcheck, systemd unit syntax, nftables syntax (in a
# container when not root), AppArmor rule compilation, the sdbx.conf shipped in
# the repository, and the tree itself (no CHANGELOG file, no stray AI
# co-author trailer in the commits of this branch).
# Kernel: runs the real "sdbx _prepare/_cleanup/_egress_prepare/pcap" and the
# real sdbx.nft against the host kernel, with a TAP forwarder standing in for
# Firecracker, and checks that a guest reaches nothing but its namespace.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO" || exit 2
IMAGE=${SDBX_TEST_IMAGE:-ubuntu:26.04}
fail=0
ok()   { echo "ok    $*"; }
bad()  { echo "FAIL  $*"; fail=1; }
skip() { echo "skip  $*"; }

scripts=(scripts/sdbx scripts/sdbx-host-setup.sh scripts/sdbx-build-image.sh
	guest/sdbx-shell.sh guest/sdbx-tools tests/check.sh tests/netns-test.sh)

for f in "${scripts[@]}"; do
	if bash -n "$f"; then ok "bash -n $f"; else bad "bash -n $f"; fi
done

if command -v shellcheck >/dev/null; then
	if shellcheck -s bash "${scripts[@]}"; then ok "shellcheck"; else bad "shellcheck"; fi
else
	skip "shellcheck not installed (apt install shellcheck, or pip install shellcheck-py)"
fi

# Units, verified under their instance names, with the repository's copies
# shadowing anything installed.
units=$(mktemp -d); trap 'rm -rf "$units"' EXIT
cp systemd/* "$units/"
if out=$(SYSTEMD_UNIT_PATH="$units:" systemd-analyze verify --man=no \
	sdbx@0.service sdbx-firewall.service sdbx-egress@0.service \
	sdbx-egress-relay@0.socket sdbx-egress-relay@0.service 2>&1) &&
	! grep -qiE 'unknown|invalid|failed|bad' <<<"$out"; then
	ok "systemd-analyze verify"
else
	bad "systemd-analyze verify"; echo "$out" | sed 's/^/      /'
fi

# sdbx@.service must not get a mount namespace of its own: the slot's network
# namespace is bind-mounted on /run/netns by _prepare and must stay visible.
if grep -qE '^(PrivateTmp|PrivateDevices|PrivateMounts|ProtectSystem|ProtectHome|ProtectKernelTunables|ProtectKernelModules|ProtectControlGroups|ReadOnlyPaths|ReadWritePaths|InaccessiblePaths|TemporaryFileSystem|BindPaths|BindReadOnlyPaths|RootDirectory|RootImage|MountAPIVFS|NetworkNamespacePath|PrivateNetwork)=' systemd/sdbx@.service; then
	bad "sdbx@.service sets an option that gives it its own mount namespace"
else
	ok "sdbx@.service shares the host's mount namespace"
fi

# nftables needs CAP_NET_ADMIN even for -c: as root here, else in a container.
if [[ $EUID -eq 0 ]]; then
	if nft -c -f etc/sdbx.nft; then ok "nft -c sdbx.nft"; else bad "nft -c sdbx.nft"; fi
elif command -v docker >/dev/null && docker info >/dev/null 2>&1; then
	if docker run --rm --cap-add NET_ADMIN -v "$REPO/etc:/etc-sdbx:ro" "$IMAGE" bash -c \
		'apt-get update -qq >/dev/null && apt-get install -y -qq nftables >/dev/null 2>&1 &&
		 useradd --system sdbx-egress && nft -c -f /etc-sdbx/sdbx.nft'; then
		ok "nft -c sdbx.nft (container)"
	else
		bad "nft -c sdbx.nft (container)"
	fi
else
	skip "nft -c: needs root or Docker"
fi

# The AppArmor rule the setup script adds to Ubuntu's tinyproxy profile.
if [[ -f /etc/apparmor.d/tinyproxy ]] && command -v apparmor_parser >/dev/null; then
	aa=$(mktemp -d)
	cp -r /etc/apparmor.d/. "$aa/" 2>/dev/null
	sed -n "s/^[[:space:]]*'\(\/run\/sdbx-egress\/[^']*\)' \\\\$/\1/p" scripts/sdbx-host-setup.sh >>"$aa/local/tinyproxy"
	if grep -q '/run/sdbx-egress/slot-\*.conf r,' "$aa/local/tinyproxy" &&
		apparmor_parser -Q -K --base "$aa" -I "$aa" "$aa/tinyproxy" 2>/dev/null; then
		ok "AppArmor: tinyproxy profile compiles with the sdbx rule"
	else
		bad "AppArmor: tinyproxy profile with the sdbx rule"
	fi
	rm -rf "$aa"
else
	skip "AppArmor: no tinyproxy profile on this machine"
fi

# The configuration shipped in the repository passes sdbx's own checks.
if out=$(env -i PATH="$PATH" bash -c '. etc/sdbx.conf
	[[ $NET_PREFIX =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] &&
	[[ $MAX_SLOTS =~ ^[0-9]+$ && $MAX_SLOTS -le 64 && $VCPUS =~ ^[0-9]+$ && $MEM_MIB =~ ^[0-9]+$ ]] &&
	[[ $SDBX_USER =~ ^[a-z_][a-z0-9_-]*$ && ${#SDBX_USER} -le 26 ]] &&
	[[ $JAIL_BASE == /* && $SDBX_STATE == /* ]] &&
	[[ $EGRESS_PROXY == yes || $EGRESS_PROXY == no ]]' 2>&1); then
	ok "etc/sdbx.conf passes sdbx's validation"
else
	bad "etc/sdbx.conf: $out"
fi
mem=$(sed -n 's/^MemoryMax=\([0-9]*\)M$/\1/p' systemd/sdbx@.service)
mib=$(. etc/sdbx.conf; echo "$MEM_MIB")
if [[ -n $mem ]] && (( mem >= mib + 256 )); then ok "MemoryMax ${mem}M >= MEM_MIB + 256"; else bad "MemoryMax of sdbx@.service below MEM_MIB + 256"; fi

# Version stated in the README matches the script.
v=$(sed -n 's/^SDBX_VERSION=//p' scripts/sdbx)
if grep -q "this guide describes $v;" README.md; then ok "README describes $v"; else bad "README does not describe version $v"; fi

# Repository policy.
if ls CHANGELOG* >/dev/null 2>&1; then bad "a CHANGELOG file is in the tree (it belongs in the PR/release notes)"; else ok "no CHANGELOG in the tree"; fi
base=$(git merge-base HEAD stable 2>/dev/null || true)
if [[ -n $base ]] && git log --format=%B "$base..HEAD" | grep -qi '^co-authored-by:'; then
	bad "a commit since stable carries a Co-Authored-By trailer (use: Co-authored by Claude, GPT and others)"
else
	ok "commit trailers"
fi

# Kernel-level network test.
if [[ ${1:-} == --kernel ]]; then
	if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
		echo "--- network-namespace test in a disposable privileged container ($IMAGE)"
		log=$(mktemp)
		docker run --rm --privileged -v "$REPO:/repo:ro" "$IMAGE" bash /repo/tests/netns-test.sh >"$log" 2>&1
		rc=$?
		grep -E '^(PASS|FAIL|RESULT)' "$log" | sed 's/^/      /'
		if (( rc == 0 )); then ok "network-namespace test"; else bad "network-namespace test (full log: $log)"; fi
	else
		bad "--kernel needs Docker"
	fi
fi

echo
if (( fail )); then echo "check: FAILED"; exit 1; fi
echo "check: all passed"
