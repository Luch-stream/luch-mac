# Finding, waking and connecting to receivers

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

## Finding and waking receivers

When Bonjour finds nothing (hotel Wi-Fi, a VPN, a mesh that drops multicast), the Mac climbs the same ladder as luchd
(luch-android PROTOCOL.md 1): a sweep of every address of each LAN interface (never utun, ipsec or a VM bridge), then
Bluetooth LE; on request also the TV saying its address by sound (microphone) and its QR code (camera). Microphone,
camera and Bluetooth are asked for only when that way is used. The menu has Find Receivers and Add Receiver; TVs
connected to before stay in it while they are off, with Wake.

```sh
luchctl find                                # all ways, what is tried as it goes; `find scan,ble` just those
luchctl add 'luch://connect?host=…&t=…'     # the TV's QR link, or its address: luchctl add 192.168.1.20
luchctl known                               # receivers talked to before, on or off, and how each wakes
luchctl wake 'Living room TV'               # Wake-on-LAN; the remote's Bluetooth signal through another Luch device
luchctl wake 'Living room TV' learn         # with the TV off, press its remote's power key near the Mac
luchctl info | id | refresh
```

macOS lets no app advertise manufacturer data (CoreBluetooth sends only a name and service UUIDs, and IOBluetooth's
HCI calls do nothing since the stack moved into bluetoothd), so the Mac can learn the remote's signal but not send
it: a Luch receiver or phone that is on and lists `ble_wake` in its welcome sends it for the Mac.

### Connecting directly

When the Mac and the TV share no network that lets them talk (a hotel's Wi-Fi that keeps devices apart), a receiver
heard over Bluetooth with a PSM in its card is asked for its Wi-Fi Direct network: the Mac opens an L2CAP channel to
it, runs the receiver's TLS control protocol over it (pin, pairing code, the person's Allow on the TV), and joins
the network it answers with as an ordinary Wi-Fi network; the receiver is then listed at its address there, and
mirror, cast and the rest work as on any LAN. It is the last way of `find all` and `find direct`, never automatic:
the Mac asks first, as it leaves its Wi-Fi ("Connect directly to <TV>? This Mac leaves '<network>' while showing,
and comes back after."), and goes back when showing ends, after 2.5 minutes of nothing shown, or on `direct off`.
Ethernet keeps its internet meanwhile. Wi-Fi names are Location data on macOS 14+: Location is asked for the first
time it is used; without it the Mac cannot tell which network it left, and macOS's auto-join picks where to go back.

```sh
luchctl direct                              # the nearest receiver heard offering it; asks on the terminal first
luchctl direct 'Living room TV'             # or by name or card id; `luchctl find` lists them ("direct possible")
luchctl direct off                          # leave its network now and go back
```

## IPv6 and AWDL

IPv6 works end to end (PROTOCOL.md 2, luch-parity spec/addresses.json): DNS-SD resolves every address of a receiver,
both families, and keeps every one worth trying in order (`orderAddresses`): IPv4 on one of this Mac's networks
first, other IPv4, global or unique-local IPv6, a link-local IPv6 one with its zone (`fe80::…%en0`), IPv4
link-local last. An address on a network this Mac has on a container's or VM's bridge (Docker's `172.17.0.1`) is that
bridge, never the receiver, and is left out. A connection races them (`raceConnect`, `TLSLink.race`): the first at
once, the next when it fails (a refusal) or 250 ms after it started; the first connection made is kept, every
failure is logged, and the session's media goes to the address that answered. A receiver that announces an IPv6
address it does not listen on is still reached over IPv4.

The Mac's receiver registers its service once per interface `announceAddresses` gives (its LANs, the default route's
first, never a VPN or a container's or VM's bridge; Internet Sharing's `bridge100` is a LAN here), plus Apple's
peer-to-peer Wi-Fi, and registers again when the interfaces change. Its host's A and AAAA records are
mDNSResponder's, answered on each interface with that interface's addresses. The plain and TLS control
channels, the probe, the media, the ask port and the file server the TV fetches from all take either family, bound to
the interface (`IPV6_BOUND_IF`, or the zone); the receiver listens dual-stack and takes media only from the control
connection's address in either family. QR links and "Add by address" read `host=[2001:db8::20]`, a zone dropped, and
a link-local address from a QR code is tried on each LAN.

Apple's peer-to-peer Wi-Fi (AWDL) is on for Luch between Apple devices with no network in common: the browse, the
resolve and the announcements carry `kDNSServiceFlagsIncludeP2P`, the TLS connections and listeners
`includePeerToPeer`, and the iOS app's browser too. `awdl` and `llw` stay "not a LAN" for the sweep; a receiver found
on `awdl0` is reached only by its link-local IPv6 address there, and only when no LAN interface gives an address as
good. Proven on loopback (`::1`, `fe80::1%lo0`: a paired, sealed mirror to the Mac's own receiver); a real AWDL link
needs a second Apple device running Luch. Android, Windows and Linux have no AWDL.
