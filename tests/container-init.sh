#!/usr/bin/env bash
# Entry point of the disposable privileged container of "tests/check.sh
# --kernel": install what the test needs, then become systemd (PID 1), so the
# test runs the real systemd-run clients and the real egress units.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq --no-install-recommends \
	systemd systemd-sysv dbus iproute2 procps jq python3 nftables iputils-ping tinyproxy curl \
	ca-certificates tcpdump util-linux perl-base openssh-server openssh-client >/dev/null
# Only what the test starts: no packaged tinyproxy or sshd, no getty, no
# resolved (the test brings its own stand-in on 127.0.0.53).
for u in tinyproxy.service ssh.service ssh.socket systemd-resolved.service \
	console-getty.service getty@tty1.service systemd-networkd.service; do
	ln -sf /dev/null "/etc/systemd/system/$u"
done
touch /run/container-ready
exec /usr/lib/systemd/systemd --log-level=warning
