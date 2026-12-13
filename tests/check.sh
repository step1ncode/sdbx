#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2001,SC2016,SC1003  # sources the repo config; single-quoted bash -c on purpose
# tests/check.sh - validation to run before every commit.
#
#   tests/check.sh            static checks, no root needed (seconds)
#   tests/check.sh --kernel   also the network-namespace test, in a disposable
#                             privileged container running systemd (needs
#                             Docker; about a minute and a half)
#   sudo tests/host-test.sh   on an installed host: boots a real guest
#                             (see that script; not run from here)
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
	guest/sdbx-shell.sh guest/sdbx-tools tests/check.sh tests/netns-test.sh tests/container-init.sh tests/host-test.sh)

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
# verify also requires every ExecStart= binary to exist. On a machine where
# sdbx is not installed, two may be missing, and only these two: the
# installed copy of sdbx (sdbx-host-setup.sh) and tinyproxy (installed only
# with EGRESS_PROXY="yes"). Any other message, a missing binary included,
# still fails the check.
installed_later='Command (/usr/local/sbin/sdbx|/usr/bin/tinyproxy) is not executable: No such file or directory$'
rc=0
out=$(SYSTEMD_UNIT_PATH="$units:" systemd-analyze verify --man=no \
	sdbx@0.service sdbx-firewall.service sdbx-egress@0.service \
	sdbx-egress-relay@0.socket sdbx-egress-relay@0.service 2>&1) || rc=$?
rest=$(grep -vE "$installed_later" <<<"$out" || true)
missing=$(grep -oE '/usr/local/sbin/sdbx|/usr/bin/tinyproxy' <<<"$(grep -E "$installed_later" <<<"$out")" | sort -u | paste -sd ' ' || true)
if [[ -z $rest ]] && { (( rc == 0 )) || [[ -n $missing ]]; }; then
	ok "systemd-analyze verify${missing:+ (not installed here, not checked: $missing)}"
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

# A socket-activated service must not get a PID namespace of its own: it
# would be PID 1 there, not the LISTEN_PID systemd passes, and would ignore
# its socket (the relay did, in 0.6.0).
if grep -q '^PrivatePIDs=' systemd/sdbx-egress-relay@.service; then
	bad "sdbx-egress-relay@.service sets PrivatePIDs= (breaks socket activation)"
else
	ok "the socket-activated relay has no PID namespace of its own"
fi
# systemd does not expand specifiers in IP address lists and drops the line.
if grep -qE '^IPAddress(Allow|Deny)=.*%' systemd/*; then
	bad "an IPAddressAllow=/IPAddressDeny= line uses a %-specifier (systemd ignores it)"
else
	ok "IP address filters use no specifier"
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
	sed -n "s/^[[:space:]]*'\(\/\(run\/sdbx-egress\|etc\/sdbx\)\/[^']*\)' \\\\$/\1/p" scripts/sdbx-host-setup.sh >>"$aa/local/tinyproxy"
	if grep -q '/run/sdbx-egress/slot-\*.conf r,' "$aa/local/tinyproxy" &&
		grep -q '/etc/sdbx/egress-resolv.conf r,' "$aa/local/tinyproxy" &&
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
	[[ $JAIL_BASE =~ ^/[A-Za-z0-9._/-]*$ && $SDBX_STATE =~ ^/[A-Za-z0-9._/-]*$ ]] &&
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
if grep -qi "this guide describes $v;" README.md; then ok "README describes $v"; else bad "README does not describe version $v"; fi

# The terminal filter (sdbx _sanitize): what a shell and an editor need
# passes intact, everything else is dropped whole, without debris.
san_fail=""
san() { # <description> <input> <expected>, both with printf %b escapes
	local got want
	got=$(printf %b "$2" | scripts/sdbx _sanitize | od -An -c | tr -s ' \n' ' ')
	want=$(printf %b "$3" | od -An -c | tr -s ' \n' ' ')
	[[ "$got" == "$want" ]] || san_fail+="      $1: got [$got], want [$want]"$'\n'
}
san "insert character (readline history)" 'a\e[1@x' 'a\e[1@x'
san "cursor keys and position" '\e[C\e[2D\e[10;5H\e[A' '\e[C\e[2D\e[10;5H\e[A'
san "erase and delete" '\e[K\e[2J\e[1P\e[3X' '\e[K\e[2J\e[1P\e[3X'
san "colours, 256 and truecolor" '\e[1;31m\e[38;5;196m\e[38:2::1:2:3m\e[0m' '\e[1;31m\e[38;5;196m\e[38:2::1:2:3m\e[0m'
san "alternate screen, cursor, bracketed paste" '\e[?1049h\e[?25l\e[?2004h\e[?1h\e=' '\e[?1049h\e[?25l\e[?2004h\e[?1h\e='
san "save/restore cursor, reverse index" '\e7\e8\eM' '\e7\e8\eM'
san "OSC 52 clipboard write dropped whole" 'a\e]52;c;ZWNobyBwd25lZA==\ab' 'ab'
san "title (OSC 0, ST-terminated) dropped whole" 'a\e]0;evil\e\\b' 'ab'
san "OSC 8 link dropped, its text kept" '\e]8;;http://x\e\\link\e]8;;\e\\' 'link'
san "DCS (DECRQSS) dropped whole" 'a\eP$q"p\e\\b' 'ab'
san "queries dropped whole" 'a\e[6n\e[c\e[21t\e[>4;1mb' 'ab'
san "C1 controls in UTF-8 neutralised" 'x\xc2\x9b\xc2\x9dy' 'x????y'
san "stray controls dropped" 'a\x07\x00\x1b\x01b' 'ab'
if [[ -z $san_fail ]] &&
	[[ $( (printf 'a\e[3'; sleep 0.2; printf '1mb\e]52;c;'; sleep 0.2; printf 'eA==\az') | scripts/sdbx _sanitize) == $'a\e[31mbz' ]]; then
	ok "terminal filter: sequences kept, dropped whole, completed across reads"
else
	bad "terminal filter"; printf '%s' "$san_fail"
fi

# Links between the documents: every relative link names an existing file,
# and every #anchor a heading of that file (GitHub's slugs).
if out=$(python3 - README.md docs/*.md <<'PY'
import os, re, sys
def slugs(path):
    text = re.sub(r"```.*?```", "", open(path).read(), flags=re.S)
    return {re.sub(r"[^\w\- ]", "", h.strip().lower()).replace(" ", "-")
            for h in re.findall(r"^#+ (.*)$", text, flags=re.M)}
bad = []
for doc in sys.argv[1:]:
    for target in re.findall(r"\]\(([^)\s]+)\)", open(doc).read()):
        if re.match(r"[a-z]+:", target):
            continue
        path, _, anchor = target.partition("#")
        dest = os.path.normpath(os.path.join(os.path.dirname(doc), path)) if path else doc
        if not os.path.exists(dest):
            bad.append(f"{doc}: {target} (no such file)")
        elif anchor and dest.endswith(".md") and anchor not in slugs(dest):
            bad.append(f"{doc}: {target} (no such heading)")
print("\n".join(bad)); sys.exit(1 if bad else 0)
PY
); then
	ok "links between the documents resolve"
else
	bad "broken links:"; echo "$out" | sed 's/^/      /'
fi
# Unquoted, the right side of == or != in [[ ]] is a pattern: namespace links
# such as "net:[4026531840]" then never compare equal.
if grep -nE '(==|!=) \\?\$\(' tests/*.sh scripts/* | grep -v '"\\?\$(' | grep -q .; then
	bad "a [[ ]] comparison has an unquoted \$(...) on its right side (a pattern, not a string)"
else
	ok "[[ ]] comparisons quote command substitutions"
fi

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
		# systemd as PID 1 (container-init.sh), the test then run inside it.
		cid=$(docker run -d --rm --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
			-v "$REPO:/repo:ro" "$IMAGE" bash /repo/tests/container-init.sh)
		rc=2
		for _ in {1..300}; do
			if docker exec "$cid" test -d /run/systemd/system 2>/dev/null; then
				docker exec "$cid" systemctl is-system-running --wait >/dev/null 2>&1
				docker exec "$cid" bash /repo/tests/netns-test.sh >"$log" 2>&1
				rc=$?
				break
			fi
			docker inspect "$cid" >/dev/null 2>&1 || break
			sleep 1
		done
		docker rm -f "$cid" >/dev/null 2>&1
		grep -E '^(PASS|FAIL|RESULT)' "$log" | sed 's/^/      /'
		if (( rc == 0 )); then ok "network-namespace test"; else bad "network-namespace test (full log: $log)"; fi
	else
		bad "--kernel needs Docker"
	fi
fi

echo
if (( fail )); then echo "check: FAILED"; exit 1; fi
echo "check: all passed"
