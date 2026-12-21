// SPDX-License-Identifier: GPL-3.0-or-later
@testable import LuchProto
import XCTest

final class LocalInterfaceTests: XCTestCase {
    func testWiFiWinsOverCellular() {
        let interfaces = [
            (name: "pdp_ip0", address: "10.20.0.5"),
            (name: "en0", address: "192.168.1.10"),
        ]
        XCTAssertEqual(LocalInterface.preferredIPv4(interfaces), "192.168.1.10")
    }

    func testTunnelIsSkipped() {
        let interfaces = [
            (name: "utun4", address: "10.8.0.2"),
            (name: "en0", address: "192.168.1.10"),
        ]
        XCTAssertEqual(LocalInterface.preferredIPv4(interfaces), "192.168.1.10")
    }

    func testWiFiOnTenNetworkIsStillUsed() {
        let interfaces = [
            (name: "pdp_ip0", address: "10.20.0.5"),
            (name: "en0", address: "10.0.0.9"),
        ]
        XCTAssertEqual(LocalInterface.preferredIPv4(interfaces), "10.0.0.9")
    }

    func testCellularIsUsedWhenThereIsNoLANAddress() {
        let interfaces = [
            (name: "pdp_ip0", address: "10.20.0.5"),
        ]
        XCTAssertEqual(LocalInterface.preferredIPv4(interfaces), "10.20.0.5")
    }

    func testCellularIsStillUsedWithOnlyTunnelsAround() {
        let interfaces = [
            (name: "utun4", address: "10.8.0.2"),
            (name: "pdp_ip0", address: "10.20.0.5"),
        ]
        XCTAssertEqual(LocalInterface.preferredIPv4(interfaces), "10.20.0.5")
    }

    func testHotspotBridgeRemainsUsable() {
        let interfaces = [
            (name: "bridge0", address: "172.20.10.1"),
            (name: "pdp_ip0", address: "10.20.0.5"),
        ]
        XCTAssertEqual(LocalInterface.preferredIPv4(interfaces), "172.20.10.1")
    }

    func testLoopbackAndLinkLocalAreSkipped() {
        let interfaces = [
            (name: "lo0", address: "127.0.0.1"),
            (name: "en0", address: "169.254.1.1"),
        ]
        XCTAssertNil(LocalInterface.preferredIPv4(interfaces))
    }

    func testOneSevenTwoSixteenIsPrivate() {
        let interfaces = [
            (name: "en1", address: "203.0.113.7"),
            (name: "en0", address: "172.20.1.10"),
        ]
        XCTAssertEqual(LocalInterface.preferredIPv4(interfaces), "172.20.1.10")
        XCTAssertTrue(LocalInterface.isPrivateIPv4("172.31.255.1"))
        XCTAssertFalse(LocalInterface.isPrivateIPv4("172.32.0.1"))
        XCTAssertFalse(LocalInterface.isPrivateIPv4("172.15.0.1"))
    }
}
