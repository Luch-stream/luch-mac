// Addresses of both families (PROTOCOL.md 1e, 2), from luch-parity's spec/addresses.json (Tests/Fixtures/addresses.json
// is a copy): a QR link's host read and written, which of a receiver's addresses is taken, and the sockets over IPv6.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchFind
@testable import LuchNet
import LuchProto
@testable import LuchScreenSend
import XCTest

final class AddressTests: XCTestCase {
    private func spec() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture("addresses.json"))) as? [String: Any])
    }

    func testLinksAreReadAsTheSpecSays() throws {
        for r in try spec()["links"] as? [[String: Any]] ?? [] {
            let id = r["id"] as? String ?? ""
            let card = Card.parseLink(r["text"] as? String ?? "")
            guard let want = r["want"] as? [String: Any] else {
                XCTAssertNil(card?.endpoint.map { "\($0)" }, id)
                continue
            }
            let got = try XCTUnwrap(card?.endpoint, id)
            XCTAssertEqual(got.host, want["host"] as? String, id)
            XCTAssertEqual(Int(got.port), want["port"] as? Int, id)
            XCTAssertEqual(card?.token, want["token"] as? String, id)
        }
    }

    func testHostsAreWrittenAsTheSpecSays() throws {
        for r in try spec()["hosts"] as? [[String: Any]] ?? [] {
            XCTAssertEqual(linkHost(r["address"] as? String ?? ""), r["want"] as? String, r["id"] as? String ?? "")
        }
    }

    func testTheAddressPickedIsTheSpecs() throws {
        for r in try spec()["pick"] as? [[String: Any]] ?? [] {
            let found = (r["found"] as? [[String: Any]] ?? []).map {
                (address: $0["addr"] as? String ?? "", interface: $0["iface"] as? String ?? "")
            }
            XCTAssertEqual(pickAddress(found), r["want"] as? String, r["id"] as? String ?? "")
        }
    }

    func testAnAddressKeepsItsZoneAndReadsWhatASocketSays() throws {
        let ll = try XCTUnwrap(HostAddress("fe80::1%lo0"))
        XCTAssertEqual(ll.description, "fe80::1%lo0")
        XCTAssertEqual(ll.bare, "fe80::1")
        XCTAssertEqual(ll.urlHost, "[fe80::1]")
        XCTAssertEqual(ll.scopeID, if_nametoindex("lo0"))
        XCTAssertTrue(ll.isLinkLocal)
        XCTAssertNil(HostAddress("192.168.1.20%en0"), "IPv4 has no zone")
        XCTAssertNil(HostAddress("fe80::1%"))
        XCTAssertNil(HostAddress("tv.local"))
        XCTAssertEqual(HostAddress("::ffff:192.168.1.20")?.description, "192.168.1.20", "a mapped address is IPv4")
        XCTAssertEqual(HostAddress("[2001:db8::20]")?.description, "2001:db8::20")
        let back = ll.storage(port: 47800)
        XCTAssertEqual(HostAddress(storage: back), ll, "the scope id comes back as the zone")
        XCTAssertEqual(hostPort("fe80::1%lo0", 5), "[fe80::1%lo0]:5")
        XCTAssertEqual(hostPort("10.0.0.1", 5), "10.0.0.1:5")
    }

    /// Limits, bans and shares count an IPv6 peer by its /64 (it changes addresses within it, RFC 4941); IPv4 and
    /// link-local by the address, the zone left out.
    func testAPeerIsCountedByItsSlash64() throws {
        let a = try XCTUnwrap(HostAddress("2001:db8:1:2:aaaa::1"))
        let temp = try XCTUnwrap(HostAddress("2001:db8:1:2:bbbb::7"))
        XCTAssertEqual(a.peerKey, "2001:db8:1:2::/64")
        XCTAssertTrue(a.samePeer(temp))
        XCTAssertFalse(a.samePeer(HostAddress("2001:db8:1:3::1")!))
        XCTAssertEqual(HostAddress("fe80::1%en0")?.peerKey, "fe80::1")
        XCTAssertFalse(HostAddress("fe80::1")!.samePeer(HostAddress("fe80::2")!))
        XCTAssertEqual(HostAddress("192.168.1.20")?.peerKey, "192.168.1.20")
    }

    /// The broadcast extension sends to a global IPv6 address only on a prefix this device is on, never a tunnel's.
    func testTheExtensionTakesAGlobalAddressOnItsOwnPrefixOnly() {
        let mine = NetInterface6(name: "en0", index: 4, addr: Array(HostAddress("2001:db8:1:2::10")!.bytes), prefix: 64,
                                 flags: 0)
        let vpn = NetInterface6(name: "utun3", index: 9, addr: Array(HostAddress("2001:db8:9::2")!.bytes), prefix: 48,
                                flags: 0)
        XCTAssertTrue(BroadcastLink.onLink(HostAddress("2001:db8:1:2::20")!.bytes, interfaces: [mine, vpn]))
        XCTAssertFalse(BroadcastLink.onLink(HostAddress("2001:db8:1:3::20")!.bytes, interfaces: [mine, vpn]))
        XCTAssertFalse(BroadcastLink.onLink(HostAddress("2001:db8:9:5::20")!.bytes, interfaces: [mine, vpn]),
                       "a VPN's prefix is not home")
        XCTAssertFalse(BroadcastLink.isLocal("2606:4700::1111"), "a public address off every prefix here")
    }

    /// The loopback's two IPv6 addresses, as a receiver found over IPv6 would be: global-like `::1` and link-local
    /// `fe80::1%lo0` with its zone.
    func testAProbeReachesAReceiverOverIPv6() throws {
        let rx = LoopbackReceiver(id: "v6-rx", name: "Six", family: AF_INET6)
        for host in ["::1", "fe80::1%lo0"] {
            let a = try XCTUnwrap(HostAddress(host))
            let w = try XCTUnwrap(probe(a, rx.port, ifindex: interfaceIndex(for: a), me: ProbeIdentity(id: "me", name: "Me")),
                                  host)
            XCTAssertEqual(w["id"] as? String, "v6-rx", host)
            let r = try XCTUnwrap(receiverFrom(welcome: w, address: a, port: rx.port, ifname: "lo0", ifindex: a.scopeID))
            XCTAssertEqual(r.address, host)
            XCTAssertTrue(answers(host, rx.port), host)
        }
        XCTAssertEqual(interfaceIndex(for: HostAddress("::1")!), if_nametoindex("lo0"))
    }

    /// Media to a link-local address leaves from its zone's interface and arrives.
    func testUDPMediaGoesOverIPv6() throws {
        let (fd, port) = try XCTUnwrap(dualStackSocket(type: SOCK_DGRAM, port: 0))
        defer { close(fd) }
        var t = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        for host in ["::1", "fe80::1%lo0", "127.0.0.1"] {
            let a = try XCTUnwrap(HostAddress(host))
            let tx = try XCTUnwrap(UdpSender.open(kind: .video, ip: host, port: port, interfaceIndex: interfaceIndex(for: a),
                                                  dscp: 0), host)
            XCTAssertEqual(tx.send(frame: [1, 2, 3], flags: [], ptsUS: 0, hostLat: 0), 1, host)
            var buf = [UInt8](repeating: 0, count: 2048)
            var ss = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &ss) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            XCTAssertEqual(n, Proto.headerSize + 3, host)
            XCTAssertEqual(HostAddress(storage: ss).map { $0.sameHost(a) }, true, "from \(host), as a dual-stack socket says")
        }
    }
}
