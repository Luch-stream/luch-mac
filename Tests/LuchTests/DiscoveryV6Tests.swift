// Discovery of a receiver whose host has IPv6 addresses only (PROTOCOL.md 2: an IPv6-only network, or Apple's
// peer-to-peer Wi-Fi, which carries link-local IPv6 alone): announced to this Mac only, with a host record of its own.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
@testable import LuchNet
import LuchProto
import XCTest
import dnssd

final class DiscoveryV6Tests: XCTestCase {
    private var conn: DNSServiceRef?
    private var service: DNSServiceRef?
    private let queue = DispatchQueue(label: "test.bonjour")

    override func tearDown() {
        queue.sync {
            if let service { DNSServiceRefDeallocate(service) }
            if let conn { DNSServiceRefDeallocate(conn) }
        }
    }

    /// Announces `_luch._tcp` named `name` on a host of its own whose only address is `address` (AAAA).
    private func announce(name: String, address: String, port: UInt16) {
        let localOnly = UInt32(kDNSServiceInterfaceIndexLocalOnly)
        let host = "luch-v6-\(UUID().uuidString.prefix(8).lowercased()).local."
        var a6 = in6_addr()
        XCTAssertEqual(inet_pton(AF_INET6, address, &a6), 1)
        let txt = Discovery.txtRecord(["v=0", "id=v6-only", "name=\(name)", "tls=0"])
        let errors: [DNSServiceErrorType] = queue.sync {
            var out: [DNSServiceErrorType] = [DNSServiceCreateConnection(&conn)]
            guard let c = conn else { return out }
            out.append(DNSServiceSetDispatchQueue(c, queue))
            var record: DNSRecordRef?
            out.append(withUnsafeBytes(of: &a6) { raw -> DNSServiceErrorType in
                DNSServiceRegisterRecord(c, &record, DNSServiceFlags(kDNSServiceFlagsUnique), localOnly, host,
                                         UInt16(kDNSServiceType_AAAA), UInt16(kDNSServiceClass_IN), 16, raw.baseAddress,
                                         60, { _, _, _, _, _ in }, nil)
            })
            out.append(txt.withUnsafeBufferPointer { buf -> DNSServiceErrorType in
                DNSServiceRegister(&service, 0, localOnly, name, Proto.receiverType, nil, host, port.bigEndian,
                                   UInt16(buf.count), buf.baseAddress, nil, nil)
            })
            if let s = service { out.append(DNSServiceSetDispatchQueue(s, queue)) }
            return out
        }
        XCTAssertEqual(errors, Array(repeating: DNSServiceErrorType(kDNSServiceErr_NoError), count: errors.count))
        XCTAssertEqual(errors.count, 5)
    }

    func testAReceiverWithIPv6AloneIsFoundAtThatAddress() throws {
        let name = "Six only \(UUID().uuidString.prefix(4))"
        announce(name: name, address: "::1", port: 47_999)
        let d = Discovery()
        d.start()
        let until = Date().addingTimeInterval(10)
        var hit: Receiver?
        while hit == nil, Date() < until {
            hit = d.all().first { $0.name == name }
            usleep(100_000)
        }
        let r = try XCTUnwrap(hit, "an IPv6-only receiver is listed, not dropped for want of IPv4")
        XCTAssertEqual(r.address, "::1")
        XCTAssertEqual(r.port, 47_999)
        XCTAssertEqual(r.interfaceIndex, if_nametoindex("lo0"), "reached from loopback, not any interface")
    }
}
