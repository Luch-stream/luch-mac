// What the Mac's receiver announces and on which interfaces (PROTOCOL.md 2, spec/addresses.json `announce`), and
// that it listens on both families on both of its ports, as it announces both.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Darwin
import dnssd
import Foundation
import LuchNet
import LuchProto
@testable import LuchReceive
import XCTest

private final class NoPicture: VideoSink, @unchecked Sendable {
    func enqueue(_ sample: CMSampleBuffer) {}
    func flush() {}
}

final class ReceiverAnnounceTests: XCTestCase {
    private func iface(_ name: String, _ index: UInt32, _ addrs: [String], route: Bool = false) -> AnnounceInterface {
        AnnounceInterface(name: name, index: index, addresses: addrs.compactMap { HostAddress($0) }, up: true,
                          loopback: name == "lo0", defaultRoute: route)
    }

    /// A Mac with Wi-Fi, Internet Sharing, Docker's and VMware's bridges, a VPN and AWDL: registered on Wi-Fi and
    /// Internet Sharing's bridge (a LAN on a Mac: its clients find the receiver there), and on the peer-to-peer
    /// Wi-Fi; never on the bridges of containers and virtual machines, the VPN or loopback.
    func testTheReceiverRegistersOnItsLANsAndAWDLAlone() {
        let ifaces = [iface("lo0", 1, ["127.0.0.1", "::1"]),
                      iface("en0", 11, ["192.168.0.26", "fe80::649:ab55:1ba4:f7dc", "2001:db8::26"], route: true),
                      iface("awdl0", 12, ["fe80::a0b1:c2ff:fed3:e4f5"]),
                      iface("bridge100", 20, ["192.168.2.1", "fe80::1"]),
                      iface("docker0", 21, ["172.17.0.1"]),
                      iface("vmnet8", 22, ["172.16.5.1"]),
                      iface("utun4", 23, ["10.8.0.2"])]
        XCTAssertEqual(ControlServer.announceOn(ifaces, listens: .both),
                       [11, 20, UInt32(kDNSServiceInterfaceIndexP2P)])
        // IPv4 alone (IPv6 off here): an interface with only IPv6 has nothing to announce.
        let v6only = [iface("en0", 11, ["192.168.0.26"], route: true), iface("en5", 30, ["fe80::5"])]
        XCTAssertEqual(ControlServer.announceOn(v6only, listens: .ipv4), [11])
        // Nothing but a VPN up: announced there rather than nowhere (spec `announce`).
        XCTAssertEqual(ControlServer.announceOn([iface("utun4", 23, ["10.8.0.2"])], listens: .both), [23])
    }

    /// This Mac's own interfaces read as the announcement reads them: loopback marked, every index known.
    func testThisMacsInterfacesAreRead() {
        let all = announceInterfaces()
        XCTAssertTrue(all.contains { $0.loopback && $0.addresses.contains(HostAddress("127.0.0.1")!) })
        XCTAssertTrue(all.allSatisfy { $0.index != 0 })
        XCTAssertFalse(all.flatMap(\.addresses).contains { $0.isLinkLocal && $0.isV6 && $0.bytes[2...3] != [0, 0] },
                       "no interface index left inside a link-local address")
    }

    /// Both ports take both families: what it announces it answers on.
    func testBothPortsTakeBothFamilies() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var trust = try ReceiverTrust.load(dir: dir, prompt: TestPrompt())
        trust.tlsPort = 0
        let rx = LuchReceive.Receiver(name: "Test Mac", sink: NoPicture(), port: 0, announce: false,
                                      id: UUID().uuidString, trust: trust)
        try rx.start()
        defer { rx.stop() }
        XCTAssertGreaterThan(rx.tlsPort, 0)
        for host in ["127.0.0.1", "::1"] {
            XCTAssertTrue(answers(host, rx.port), "plain port on \(host)")
            XCTAssertTrue(answers(host, rx.tlsPort), "TLS port on \(host)")
        }
    }
}
