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

    private func found(_ r: [String: Any]) -> [(address: String, interface: String)] {
        (r["found"] as? [[String: Any]] ?? []).map {
            (address: $0["addr"] as? String ?? "", interface: $0["iface"] as? String ?? "")
        }
    }

    func testTheOrderTriedIsTheSpecs() throws {
        let rows = try spec()["order"] as? [[String: Any]] ?? []
        XCTAssertEqual(rows.count, 13)
        for r in rows {
            let id = r["id"] as? String ?? ""
            let own = try (r["own"] as? [[String: Any]] ?? []).map {
                try XCTUnwrap(OwnAddress(interface: $0["iface"] as? String ?? "", cidr: $0["addr"] as? String ?? ""), id)
            }
            XCTAssertEqual(orderAddresses(found(r), own: own), r["want"] as? [String], id)
            // pick is order with no own addresses, its first.
            if own.isEmpty { XCTAssertEqual(pickAddress(found(r)), orderAddresses(found(r), own: []).first, id) }
        }
    }

    func testWhatIsAnnouncedIsTheSpecs() throws {
        let rows = try spec()["announce"] as? [[String: Any]] ?? []
        XCTAssertEqual(rows.count, 11)
        for r in rows {
            let id = r["id"] as? String ?? ""
            let ifaces = (r["ifaces"] as? [[String: Any]] ?? []).map { i in
                AnnounceInterface(name: i["name"] as? String ?? "",
                                  addresses: (i["addrs"] as? [String] ?? []).compactMap {
                                      OwnAddress(interface: "", cidr: $0)?.address
                                  },
                                  up: i["up"] as? Bool ?? false, loopback: i["loopback"] as? Bool ?? false,
                                  defaultRoute: i["default_route"] as? Bool ?? false)
            }
            let listens = try XCTUnwrap(Listens(rawValue: r["listens"] as? String ?? ""), id)
            let got = announceAddresses(ifaces, listens: listens, only: r["only"] as? String)
            let want = (r["want"] as? [[String: Any]] ?? []).map { "\($0["iface"] as? String ?? "") \($0["addr"] as? String ?? "")" }
            XCTAssertEqual(got.map { "\($0.interface) \($0.address)" }, want, id)
        }
    }

    /// The race on real sockets on loopback: a refused port and a listening one.
    func testTheRaceIsTheSpecs() throws {
        let rows = try spec()["fallback"] as? [[String: Any]] ?? []
        XCTAssertEqual(rows.count, 3)
        for r in rows {
            let id = r["id"] as? String ?? ""
            let (targets, ports, keep) = try loopbackTargets(r["targets"] as? [[String: Any]] ?? [])
            defer { keep.forEach { close($0) } }
            let want = try XCTUnwrap(r["want"] as? [String: Any], id)
            // A receiver has one port on all its addresses: one port free on both loopback addresses serves them.
            let start = Date()
            let got = raceConnect(targets, port: ports, each: 2)
            let ms = Date().timeIntervalSince(start) * 1000
            if let fd = got.fd { close(fd) }
            XCTAssertEqual(got.winner.map { targets[$0].address }, want["connected"] as? String, id)
            XCTAssertEqual(got.failed.map { targets[$0.at].address }, want["failed"] as? [String], id)
            XCTAssertLessThan(ms, Double(want["within_ms"] as? Int ?? 0), id)
        }
    }

    /// One port free on both loopback addresses; each target listening there or closed (it refuses).
    private func loopbackTargets(_ rows: [[String: Any]]) throws -> ([ReceiverAddress], UInt16, [Int32]) {
        for _ in 0..<20 {
            var keep: [Int32] = []
            var port: UInt16 = 0
            var ok = true
            for t in rows {
                let a = try XCTUnwrap(HostAddress(t["addr"] as? String ?? ""))
                let fd = socket(a.socketFamily, SOCK_STREAM, 0)
                var on: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
                if a.isV6 { setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size)) }
                guard a.withSockaddr(port: port, { Darwin.bind(fd, $0, $1) }) == 0 else {
                    close(fd)
                    ok = false
                    break
                }
                if port == 0 { port = socketPort(fd) }
                if t["listens"] as? Bool == true { Darwin.listen(fd, 4) }
                keep.append(fd)
            }
            if ok {
                // Closed once every one is bound: the port refuses there (a socket bound but not listening on macOS
                // drops the connection instead, a silent address).
                for (i, t) in rows.enumerated() where t["listens"] as? Bool != true {
                    close(keep[i])
                    keep[i] = -1
                }
                keep.removeAll { $0 < 0 }
                let targets = try rows.map { t -> ReceiverAddress in
                    let a = try XCTUnwrap(HostAddress(t["addr"] as? String ?? ""))
                    return ReceiverAddress(address: a.description, interfaceIndex: 0)
                }
                return (targets, port, keep)
            }
            keep.forEach { close($0) }
        }
        throw XCTSkip("no port free on both loopback addresses")
    }

    func testNotALanIsTheSpecs() throws {
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture("not_a_lan.json"))) as? [String: Any])
        XCTAssertEqual(notALan, o["not_a_lan"] as? [String])
        XCTAssertFalse(notALan.contains { "bridge100".hasPrefix($0) }, "Internet Sharing's bridge is a LAN on a Mac")
    }

    /// The field report: a receiver on Wi-Fi with Docker's bridge, the sender with Docker too. The bridge's address
    /// is this Mac's own bridge, never the receiver; the Wi-Fi's IPv4 comes first, IPv6 after it, nothing dropped.
    func testADockerBridgeIsNeverTriedAndEveryOtherAddressIs() {
        let own = [OwnAddress(interface: "en0", cidr: "192.168.0.10/24")!,
                   OwnAddress(interface: "bridge100", cidr: "192.168.2.1/24")!,
                   OwnAddress(interface: "docker0", cidr: "172.17.0.1/16")!,
                   OwnAddress(interface: "vmnet8", cidr: "172.16.5.1/24")!]
        let got = orderAddresses([("fe80::1c78:19ff:fe7f:d6dd", "en0"), ("172.17.0.1", "en0"), ("2001:db8::26", "en0"),
                                  ("172.16.5.7", "en0"), ("192.168.0.26", "en0"), ("192.168.2.5", "bridge100"),
                                  ("fe80::42:acff:fe11:1", "docker0")], own: own)
        XCTAssertEqual(got, ["192.168.0.26", "192.168.2.5", "2001:db8::26", "fe80::1c78:19ff:fe7f:d6dd%en0"])
    }

    /// A receiver that announced an IPv6 address it does not listen on: the refusal gives the IPv4 one its turn at
    /// once (not after the 250 ms), and the connection is the IPv4 one.
    func testARefusingIPv6AddressGivesTheNextItsTurnAtOnce() throws {
        let (targets, port, keep) = try loopbackTargets([["addr": "::1", "listens": false],
                                                         ["addr": "127.0.0.1", "listens": true]])
        defer { keep.forEach { close($0) } }
        let start = Date()
        let got = raceConnect(targets, port: port, each: 2)
        defer { if let fd = got.fd { close(fd) } }
        XCTAssertLessThan(Date().timeIntervalSince(start), AddressRace.stagger)
        XCTAssertEqual(got.winner, 1)
        XCTAssertEqual(got.failed.map(\.at), [0])
        XCTAssertNotNil(got.fd)
    }

    /// An address that never answers (a black hole) holds the next back 250 ms, no longer.
    func testASilentAddressHoldsTheNextBackAQuarterSecond() throws {
        let (targets, port, keep) = try loopbackTargets([["addr": "127.0.0.1", "listens": true]])
        defer { keep.forEach { close($0) } }
        // TEST-NET-1: routed nowhere, a connect there waits.
        let start = Date()
        let got = raceConnect([ReceiverAddress(address: "192.0.2.1", interfaceIndex: 0)] + targets, port: port, each: 2)
        defer { if let fd = got.fd { close(fd) } }
        let s = Date().timeIntervalSince(start)
        XCTAssertEqual(got.winner, 1)
        if got.failed.isEmpty { XCTAssertGreaterThanOrEqual(s, AddressRace.stagger * 0.9) }
        XCTAssertLessThan(s, 1.5)
    }

    /// The field report end to end: a receiver listening on IPv4 alone, announced at IPv6 first. The connector
    /// reaches it over IPv4, and the session's receiver (where the media goes) is the address that answered.
    func testTheConnectorReachesAReceiverWhoseFirstAddressRefuses() throws {
        let rx = LoopbackReceiver(id: "v4-rx", name: "Four", family: AF_INET)
        let all = [ReceiverAddress(address: "::1", interfaceIndex: 0),
                   ReceiverAddress(address: "127.0.0.1", interfaceIndex: 0)]
        let r = LuchNet.Receiver(id: "v4-rx", name: "Four", model: "", address: "::1", interfaceName: "lo0",
                                 interfaceIndex: 0, port: rx.port, service: "v4-rx", addresses: all)
        let connector = Connector(dir: try tempDir(), certificate: { throw POSIXError(.ENOENT) })
        let start = Date()
        let c = try runBlocking {
            try await connector.open(r, hello: HelloPayload(app: "test", id: "mac-1", name: "Mac", v: 0, want: ["mirror"]))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertEqual(c.receiver.address, "127.0.0.1")
        try? runBlocking { await c.channel.bye() }
    }

    /// TLS races too: an address that never answers holds the next back a quarter second, and the TLS connection is
    /// the next one's.
    func testTLSRacesPastASilentAddress() throws {
        let tv = try FakeTLSReceiver(dir: try tempDir())
        let me = try SenderCertificate.load(dir: try tempDir())
        let start = Date()
        let won = try TLSLink.race([ReceiverAddress(address: "192.0.2.1", interfaceIndex: 0),
                                    ReceiverAddress(address: "127.0.0.1", interfaceIndex: 0)],
                                   port: tv.port, identity: me.identity, pinned: nil, timeout: 3)
        let s = Date().timeIntervalSince(start)
        XCTAssertEqual(won.winner, 1)
        XCTAssertEqual(won.fp, tv.certificate.fp)
        XCTAssertLessThan(s, 1.5)
        won.link.close()
    }

    /// The receiver kept by discovery tries its addresses in order; one set by hand is tried alone.
    func testAReceiverTriesItsAddressesInOrder() {
        let all = [ReceiverAddress(address: "192.168.0.26", interfaceIndex: 4),
                   ReceiverAddress(address: "2001:db8::26", interfaceIndex: 4)]
        var r = LuchNet.Receiver(id: "rx", name: "Living room TV", model: "", address: "192.168.0.26",
                                 interfaceName: "en0", interfaceIndex: 4, port: 47800, service: "rx", addresses: all)
        XCTAssertEqual(r.tries, all)
        XCTAssertEqual(r.at(all[1]).address, "2001:db8::26")
        XCTAssertEqual(r.at(all[1]).tries, [all[1], all[0]], "reached at one: the others stay, after it")
        r.address = "10.0.0.5"
        XCTAssertEqual(r.tries.map(\.address), ["10.0.0.5"])
    }

    /// The app hands the broadcast extension every address (BroadcastLink's `more`); the extension keeps only those
    /// on this device's network.
    func testTheExtensionIsHandedEveryAddress() throws {
        let all = [ReceiverAddress(address: "192.168.0.26", interfaceIndex: 4),
                   ReceiverAddress(address: "2001:db8::26", interfaceIndex: 4),
                   ReceiverAddress(address: "fe80::1%lo0", interfaceIndex: 1)]
        let r = LuchNet.Receiver(id: "rx", name: "Living room TV", model: "", address: "192.168.0.26",
                                 interfaceName: "en0", interfaceIndex: 4, port: 47800, service: "rx", addresses: all)
        let line = BroadcastLink.encode(.target(BroadcastLink.Target(r)))
        guard case let .target(t)? = BroadcastLink.decode(line) else { return XCTFail("no target") }
        XCTAssertEqual(t.more, Array(all.dropFirst()))
        XCTAssertEqual(t.receiver.tries.first, all[0])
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
