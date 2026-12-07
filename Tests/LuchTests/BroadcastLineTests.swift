// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import XCTest
@testable import LuchNet
@testable import LuchProto
import LuchScreenSend

/// The loopback line between the iOS app (ConfigServer) and its broadcast extension (AppLine), on this Mac: what the
/// extension lets through as a target, the cap on a line, the time it spends looking for the app, and that a line
/// gone is said, not swallowed.
@MainActor
final class BroadcastLineTests: XCTestCase {
    let tv = BroadcastLink.Target(id: "tv-1", name: "Living room TV", host: "192.168.1.5", port: 7000, tlsPort: 7001,
                                  interfaceIndex: 4)

    // MARK: - targets

    func testOnlyTheLocalNetworkIsATarget() {
        for host in ["192.168.1.5", "10.0.0.2", "172.16.0.1", "172.31.255.254", "169.254.10.20", "fd12:3456::1",
                     "fe80::1", "fe80::1%en0"] {
            XCTAssertTrue(BroadcastLink.isLocal(host), host)
        }
        for host in ["127.0.0.1", "127.1.2.3", "::1", "8.8.8.8", "172.32.0.1", "172.15.0.1", "100.64.0.1",
                     "224.0.0.251", "255.255.255.255", "0.0.0.0", "2001:4860::8888", "ff02::fb", "example.com", "",
                     "192.168.1"] {
            XCTAssertFalse(BroadcastLink.isLocal(host), host)
        }
        XCTAssertTrue(BroadcastLink.isLocal("127.0.0.1", loopback: true), "the simulator's test receiver")
        XCTAssertTrue(BroadcastLink.isLocal("::1", loopback: true))
        XCTAssertFalse(BroadcastLink.isLocal("8.8.8.8", loopback: true))
    }

    // MARK: - the cap

    func testALineOverTheCapIsRefused() {
        var lines = BroadcastLink.Lines(cap: 10)
        XCTAssertEqual(lines.feed(Array("abc\nde".utf8)), [Data("abc".utf8)])
        XCTAssertEqual(lines.feed(Array("f\n".utf8)), [Data("def".utf8)])
        XCTAssertNil(lines.feed(Array(repeating: 0x41, count: 11)), "no newline in 11 bytes")

        var whole = BroadcastLink.Lines(cap: 10)
        XCTAssertNil(whole.feed(Array(repeating: 0x41, count: 12) + [0x0A]), "a long line in one piece")
        XCTAssertEqual(BroadcastLink.maxLine, 64 * 1024)
    }

    // MARK: - the extension's end

    /// Nobody listening: the extension gives up within the time it was given, not ten tries of two seconds.
    func testNoAppIsFoundQuickly() {
        let port = freePort()
        let t0 = Date()
        guard case .noApp = AppLine.connect(port: port, within: 1) else { return XCTFail("found an app") }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.6)
    }

    /// Something takes the connection and says nothing: the time given is all it costs.
    func testASilentListenerCostsNoMoreThanTheTimeGiven() throws {
        let silent = try Listener()
        defer { silent.stop() }
        let t0 = Date()
        guard case .noApp = AppLine.connect(port: silent.port, within: 1) else { return XCTFail("not given up") }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.6)
    }

    func testAnAnswerOverTheCapIsNotATarget() throws {
        let flood = try Listener { fd in
            let junk = [UInt8](repeating: 0x41, count: BroadcastLink.maxLine + 10)
            _ = junk.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        }
        defer { flood.stop() }
        guard case .garbled = AppLine.connect(port: flood.port, within: 2) else { return XCTFail("taken") }
    }

    // MARK: - both ends

    func testTheExtensionGetsTheTargetAndWhatToForget() throws {
        let server = ConfigServer(port: 0)
        XCTAssertTrue(server.start())
        server.target = tv
        server.forgetAll = true
        let told = expectation(description: "forget sent")
        server.onForgetSent = { told.fulfill() }
        guard case let .connected(line) = AppLine.connect(port: server.boundPort, within: 2) else {
            return XCTFail("no line")
        }
        XCTAssertEqual(line.target, tv)
        XCTAssertEqual(line.forget, [nil], "all pins")
        wait(for: [told], timeout: 2)
        XCTAssertFalse(server.forgetAll, "said once")
        line.close()

        guard case let .connected(again) = AppLine.connect(port: server.boundPort, within: 2) else {
            return XCTFail("no line")
        }
        XCTAssertEqual(again.forget, [], "not again")
        again.close()
    }

    func testNoTargetMeansNoApp() throws {
        let server = ConfigServer(port: 0)
        XCTAssertTrue(server.start())
        guard case .noApp = AppLine.connect(port: server.boundPort, within: 0.5) else { return XCTFail("a target") }
    }

    /// The code goes to the extension while its line is up; once it is gone, `send` says so.
    func testSendSaysWhetherTheExtensionGotIt() throws {
        let server = ConfigServer(port: 0)
        XCTAssertTrue(server.start())
        server.target = tv
        XCTAssertFalse(server.send(.code("123456")), "no extension yet")
        guard case let .connected(line) = AppLine.connect(port: server.boundPort, within: 2) else {
            return XCTFail("no line")
        }
        let heard = Latest<BroadcastLink.Message>()
        line.onMessage = { heard.put($0) }
        line.listen()
        XCTAssertTrue(waitUntil { server.send(.code("123456")) }, "the line is up")
        XCTAssertTrue(waitUntil { heard.value == .code("123456") })

        // The extension's words reach the app's card, under the chosen TV's own name.
        let status = expectation(description: "status")
        let pairing = expectation(description: "pairing")
        let ended = expectation(description: "ended")
        server.onStatus = { if $0 == "подключаюсь" { status.fulfill() } }
        server.onPairing = { id, name, step, _ in
            XCTAssertEqual(id, "tv-1")
            XCTAssertEqual(name, "Living room TV", "not the name off the line")
            XCTAssertEqual(step, "code")
            pairing.fulfill()
        }
        server.onEnded = { if $0 == "Связь потеряна" { ended.fulfill() } }
        XCTAssertTrue(line.send(.status("подключаюсь")))
        XCTAssertTrue(line.send(.pairing(step: "code", name: "Some Other TV", reason: nil)))
        XCTAssertTrue(line.send(.ended("Связь потеряна")))
        wait(for: [status, pairing, ended], timeout: 3)

        line.close()
        XCTAssertFalse(line.send(.status("после")), "closed here")
        XCTAssertTrue(waitUntil { !server.send(.code("123456")) }, "the extension went away: the code reached nobody")
    }

    /// An "extension" that floods the app with one endless line is cut off.
    func testTheAppClosesALineOverTheCap() throws {
        let server = ConfigServer(port: 0)
        XCTAssertTrue(server.start())
        server.target = tv
        let fd = try rawConnect(server.boundPort)
        defer { close(fd) }
        XCTAssertTrue(waitUntil { server.send(.status("x")) })
        let junk = [UInt8](repeating: 0x41, count: BroadcastLink.maxLine + 4096)
        _ = junk.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        XCTAssertTrue(waitUntil { !server.send(.status("x")) }, "still open after a line past the cap")
    }

    // MARK: - helpers

    private func waitUntil(_ seconds: TimeInterval = 3, _ ok: () -> Bool) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if ok() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return ok()
    }

    private func freePort() -> UInt16 {
        let l = try? Listener()
        let port = l?.port ?? 1
        l?.stop()
        return port
    }

    private func rawConnect(_ port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard rc == 0 else { throw POSIXError(.ECONNREFUSED) }
        return fd
    }
}

/// UdpSender's socket goes with it.
final class UdpSenderLifetimeTests: XCTestCase {
    func testTheSocketIsClosedWithTheSender() throws {
        var tx = UdpSender.open(kind: .video, ip: "127.0.0.1", port: 9, interfaceIndex: 0, dscp: 0)
        let fd = try XCTUnwrap(tx?.fd)
        XCTAssertNotEqual(fcntl(fd, F_GETFD), -1)
        tx = nil
        XCTAssertEqual(fcntl(fd, F_GETFD), -1, "the socket outlived its sender")
        XCTAssertEqual(errno, EBADF)
    }
}

/// A value set on one thread and read on another.
final class Latest<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T?
    func put(_ x: T) { lock.withLock { v = x } }
    var value: T? { lock.withLock { v } }
}

/// A TCP listener on loopback that does `serve` with each connection and keeps it open.
final class Listener: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var held: [Int32] = []

    init(serve: @escaping @Sendable (Int32) -> Void = { _ in }) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard listen(fd, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: a.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                guard c >= 0 else { return }
                var on: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                lock.withLock { held.append(c) }
                serve(c)
            }
        }
    }

    private var stopped = false

    /// Ends listening and every connection it holds; once.
    func stop() {
        let held = lock.withLock { () -> [Int32]? in
            guard !stopped else { return nil }
            stopped = true
            return self.held
        }
        guard let held else { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
        held.forEach { close($0) }
    }
}
