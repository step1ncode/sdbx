#!/usr/bin/env python3
"""Stand-in for the Firecracker VMM's network device.

Opens a "guest" TAP in netns `guest`, then joins the slot's netns, drops to
the slot's VMM uid/gid and attaches the slot TAP by name, exactly as
Firecracker does (TUNSETIFF from inside its netns, as an unprivileged uid).
Frames are then copied both ways, like virtio-net would.
usage: vmm_emu.py <slot-netns> <slot-tap> <guest-tap> <uid> <gid>
"""
import fcntl, os, select, struct, sys

TUNSETIFF, IFF_TAP, IFF_NO_PI = 0x400454CA, 0x0002, 0x1000


def tap(name):
    fd = os.open("/dev/net/tun", os.O_RDWR)
    fcntl.ioctl(fd, TUNSETIFF, struct.pack("16sH", name.encode(), IFF_TAP | IFF_NO_PI))
    return fd


def setns(path):
    with open(path) as f:
        os.setns(f.fileno(), os.CLONE_NEWNET)


ns, slot_tap, guest_tap, uid, gid = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
setns("/run/netns/guest")
g = tap(guest_tap)
setns(f"/run/netns/{ns}")
os.setgroups([])
os.setgid(gid)
os.setuid(uid)
s = tap(slot_tap)
print(f"emu: attached {slot_tap} as uid {os.getuid()}", flush=True)
peer = {s: g, g: s}
while True:
    for fd in select.select([s, g], [], [])[0]:
        os.write(peer[fd], os.read(fd, 65536))
