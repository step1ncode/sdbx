# Allowlisted egress

Opt-in per slot, for an untrusted program that needs one API (for example an
AI agent calling its model). Keep malware slots without it. It filters
destinations only: read [What it does not do](#what-it-does-not-do) first.

## Use

```
sudoedit /etc/sdbx/sdbx.conf            # once: EGRESS_PROXY="yes"
sudo ./scripts/sdbx-host-setup.sh       # installs tinyproxy, leaves its own service stopped
sudoedit /etc/sdbx/egress.allow         # one host name per line

sudo sdbx up 3 --egress                 # only slots started with --egress get the path
sudo sdbx status                        # EGRESS column: allowlist or none
sudo journalctl -u sdbx-egress@3 -f     # every request, allowed or refused
```

`egress.allow` takes exact names (`api.example.com`) and subdomain wildcards
(`*.example.com`, which excludes `example.com` itself). Addresses, ports,
paths and other patterns are refused. The list is read when a slot starts.
In the guest, `https_proxy` and friends are set for SSH sessions; there is no
DNS and no direct route, so a program that ignores them reaches nothing.

## Path

```
guest ──TCP──> 172.16.42.(4n+1):3128            socket held by systemd inside netns sdbx-<n>
                 │ sdbx-egress-relay@n.socket   (NetworkNamespacePath=/run/netns/sdbx-<n>)
                 ▼
               systemd-socket-proxyd            host netns, uid sdbx-egress; copies bytes, parses nothing
                 │ 127.0.0.1 -> 127.42.<n>.1:842
                 ▼
               tinyproxy (sdbx-egress@n)        host netns, uid sdbx-egress; CONNECT :443 to listed names
                 │
                 ▼
               public IPv4, tcp/443             DNS via systemd-resolved's stub, 127.0.0.53, only
```

Two ports, two hops. **3128** is what the guest sees (`https_proxy`): a
socket systemd holds inside the slot's namespace. **842** is tinyproxy on host
loopback, one address per slot. It is below 1024, so no unprivileged account
can bind it first, and only `sdbx-egress` may connect to it. Only the byte
stream crosses into the host's network namespace; no guest packet does.

## Enforcement

| Layer | Control |
|---|---|
| Proxy policy | One tinyproxy per slot on `127.42.<n>.1:842`. `CONNECT` to port 443 of a listed name only (`FilterDefaultDeny`); everything else, address literals included, gets 403. Port below 1024: no unprivileged user can bind it first. |
| Who reaches the proxy | nftables rejects any connection to `127.42.0.0/16:842` not from uid `sdbx-egress`; root is refused too. |
| Where the proxy goes (nftables) | uid `sdbx-egress` may reach the proxies on loopback, `127.0.0.53:53`, and tcp/443 on public IPv4. Non-public destinations are rejected before ports are considered, and logged (`sdbx egress reject:`): a listed name resolving to an internal or metadata address goes nowhere. IPv6 is rejected. |
| Where the proxy goes (unit) | Independent of nftables: `IPAddressDeny=` (cgroup BPF) drops private, loopback, link-local, multicast, reserved and all IPv6 destinations, except `127.0.0.1` (the relay) and `127.0.0.53`. Another slot's proxy is unreachable. `RestrictAddressFamilies=AF_INET`: no Unix socket, so no D-Bus, systemd or abstract socket, which nftables cannot see. |
| DNS | The proxy resolves through systemd-resolved's stub only. Its unit binds `/etc/sdbx/egress-resolv.conf` (`nameserver 127.0.0.53`, installed by the setup script) on `/etc/resolv.conf`, so a host whose own `resolv.conf` names a public or LAN resolver works too; resolved does the upstream query under its own account. `sdbx up --egress` refuses if nothing listens on `127.0.0.53:53`. |
| Process confinement | Read-only host, private `/tmp`, empty read-only `/dev/shm`, `@system-service` seccomp filter, own PID namespace (proxy), private `/proc` view and IPC, `CAP_NET_BIND_SERVICE` only. AppArmor (Ubuntu's `tinyproxy` profile) with a local rule for the two per-slot files. |
| Relay | IPv4 sockets only; empty read-only `/dev/shm`; `IPAddressDeny=any`, `IPAddressAllow=127.42.0.0/16`. No PID namespace of its own: socket activation passes `LISTEN_PID` as a host PID (guarded by `tests/check.sh`). |
| Fail closed | An egress slot does not start without the nftables table; the proxy stops with `sdbx-firewall.service`; a running egress slot is stopped within a second if the table, or the marked last rule of either chain, disappears. |

systemd does not expand `%i` in `IPAddressAllow=`/`IPAddressDeny=` and drops
such a line with a warning, so the unit filters use fixed ranges.
`tests/check.sh` refuses a specifier there.

## Ruleset (`etc/sdbx.nft`)

Guests need no firewall: their packets never reach the host's network
namespace. The table confines the egress path only:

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

`reject` is final across netfilter tables, so these rules hold whatever ufw
or Docker add. If your firewall configuration flushes the ruleset, include
`/etc/sdbx/sdbx.nft` from it; otherwise egress slots stop (other slots are
unaffected). systemd-resolved must run with its stub listener on (the Ubuntu
default), even if `/etc/resolv.conf` does not point at it.

## What it does not do

- **Destinations, not content.** TLS is not intercepted. Every listed host is
  a channel for whatever the guest can read: put in the guest only what may
  leave it.
- **The `CONNECT` name is trusted.** It is not compared with the SNI inside
  the tunnel; on a shared CDN an allowed name can front for its neighbours.
  List dedicated API hosts, not CDN-wide wildcards.
- **IPv4, port 443 only.** Plain-HTTP requests are forwarded by tinyproxy but
  can only leave on port 443.
- **One shared account.** All slots' proxies and relays run as
  `sdbx-egress`; the PID namespaces and the IP filter separate them, the uid
  does not.
- **tinyproxy parses guest input**, on egress slots only. It is C, from
  Ubuntu `universe` (no standard security maintenance from Canonical), and
  had a pre-auth use-after-free in 2023 (CVE-2023-49606, fixed in 1.11.2).
