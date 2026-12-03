// Each media socket carries both marks: the DSCP for routers and the service type that is Apple's Wi-Fi queue.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
@testable import LuchNet
import LuchProto
import XCTest

final class NetClassTests: XCTestCase {
    private func tos(_ fd: Int32) -> Int32 {
        var v: Int32 = -1
        var n = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(fd, IPPROTO_IP, IP_TOS, &v, &n), 0)
        return v
    }

    func testDscpPicksTheQueue() {
        XCTAssertEqual(NetClass.of(dscp: 48), .voice)   // the sound, CS6
        XCTAssertEqual(NetClass.of(dscp: 46), .voice)   // the receiver's input, EF
        XCTAssertEqual(NetClass.of(dscp: 40), .video)   // the picture, CS5
        XCTAssertEqual(NetClass.of(dscp: 34), .video)   // AF41
        XCTAssertNil(NetClass.of(dscp: 0))
    }

    func testSoundAndPictureSocketsCarryBothMarks() throws {
        let audio = try XCTUnwrap(UdpSender.open(kind: .audio, ip: "127.0.0.1", port: 9, interfaceIndex: 0, dscp: 48))
        let video = try XCTUnwrap(UdpSender.open(kind: .video, ip: "127.0.0.1", port: 9, interfaceIndex: 0, dscp: 40))
        XCTAssertEqual(tos(audio.fd), 48 << 2)
        XCTAssertEqual(NetClass.serviceType(audio.fd), NET_SERVICE_TYPE_VO)
        XCTAssertEqual(tos(video.fd), 40 << 2)
        XCTAssertEqual(NetClass.serviceType(video.fd), NET_SERVICE_TYPE_VI)
    }

    func testUnmarkedStaysBestEffort() throws {
        let plain = try XCTUnwrap(UdpSender.open(kind: .video, ip: "127.0.0.1", port: 9, interfaceIndex: 0, dscp: 0))
        XCTAssertEqual(tos(plain.fd), 0)
        XCTAssertEqual(NetClass.serviceType(plain.fd), NET_SERVICE_TYPE_BE)
    }

    /// What the receiver reads off the wire: the service type does not overwrite the DSCP the sender asked for.
    func testDscpReachesTheReceiver() throws {
        let rx = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(rx) }
        var on: Int32 = 1
        XCTAssertEqual(setsockopt(rx, IPPROTO_IP, IP_RECVTOS, &on, socklen_t(MemoryLayout<Int32>.size)), 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(Darwin.bind(rx, $0, len), 0)
                XCTAssertEqual(getsockname(rx, $0, &len), 0)
            }
        }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(rx, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let tx = try XCTUnwrap(UdpSender.open(kind: .audio, ip: "127.0.0.1", port: UInt16(bigEndian: addr.sin_port),
                                              interfaceIndex: 0, dscp: 48))
        tx.send(frame: [1, 2, 3], flags: [], ptsUS: 0, hostLat: 0)

        var buf = [UInt8](repeating: 0, count: 2048)
        var control = [UInt8](repeating: 0, count: 128)
        var received: Int32 = -1
        buf.withUnsafeMutableBytes { b in
            control.withUnsafeMutableBytes { c in
                var iov = iovec(iov_base: b.baseAddress, iov_len: b.count)
                withUnsafeMutablePointer(to: &iov) { iovp in
                    var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: iovp, msg_iovlen: 1,
                                     msg_control: c.baseAddress, msg_controllen: socklen_t(c.count), msg_flags: 0)
                    guard recvmsg(rx, &msg, 0) > 0 else { return }
                    var cmsg: UnsafePointer<cmsghdr>? = msg.msg_controllen >= socklen_t(MemoryLayout<cmsghdr>.size)
                        ? UnsafePointer(c.baseAddress!.assumingMemoryBound(to: cmsghdr.self)) : nil
                    while let h = cmsg {
                        if h.pointee.cmsg_level == IPPROTO_IP && h.pointee.cmsg_type == IP_RECVTOS {
                            let data = UnsafeRawPointer(h).advanced(by: MemoryLayout<cmsghdr>.size)
                            received = Int32(data.load(as: UInt8.self))
                        }
                        let next = UnsafeRawPointer(h).advanced(by: Int((h.pointee.cmsg_len + 3) & ~3))
                        cmsg = next < UnsafeRawPointer(c.baseAddress!).advanced(by: Int(msg.msg_controllen))
                            ? next.assumingMemoryBound(to: cmsghdr.self) : nil
                    }
                }
            }
        }
        XCTAssertEqual(received, 48 << 2)
    }
}
