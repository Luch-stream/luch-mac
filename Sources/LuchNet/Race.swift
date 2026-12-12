// The race over a receiver's addresses (PROTOCOL.md 2, luch-parity spec/addresses.json `fallback`): the first is
// tried at once, each next one when the one before has failed or 250 ms after it started, whichever comes first; the
// first TCP connection made is kept and the others are closed; every address that failed is logged with why. It fails
// only when every address has.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto

/// One address to try, with the interface it goes out of (0: any).
public struct ReceiverAddress: Sendable, Hashable {
    public var address: String
    public var interfaceIndex: UInt32

    public init(address: String, interfaceIndex: UInt32) {
        self.address = address
        self.interfaceIndex = interfaceIndex
    }
}

public enum AddressRace {
    /// How long one address has before the next one starts beside it.
    public static let stagger: TimeInterval = 0.25
}

/// What a race came to: the connected socket and which address it is (nil: none answered), and every address that
/// failed, in the order they failed, with why.
public struct RaceResult {
    public var fd: Int32?
    public var winner: Int?
    public var failed: [(at: Int, why: String)]
}

/// Races TCP connections to `port` on `targets` (in the order tried). `each`: how long one address may take. The
/// socket kept is blocking again, SIGPIPE off, bound to its interface.
public func raceConnect(_ targets: [ReceiverAddress], port: UInt16, each: TimeInterval,
                        stagger: TimeInterval = AddressRace.stagger) -> RaceResult {
    // The time since boot: a clock set while it runs changes nothing.
    func clock() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    var result = RaceResult(fd: nil, winner: nil, failed: [])
    var pending: [(fd: Int32, at: Int, started: TimeInterval)] = []
    var next = 0
    var nextAt = clock()
    func fail(_ at: Int, _ why: String) {
        result.failed.append((at, why))
        log("connect: \(hostPort(targets[at].address, port)) failed: \(why)")
        nextAt = clock() // a failure starts the next at once
    }
    func finish(_ fd: Int32, _ at: Int) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        result.fd = fd
        result.winner = at
    }
    while result.fd == nil && (next < targets.count || !pending.isEmpty) {
        let now = clock()
        if next < targets.count && (now >= nextAt || pending.isEmpty) {
            let at = next
            next += 1
            nextAt = now + stagger
            guard let a = HostAddress(targets[at].address) else {
                fail(at, "not an IP address")
                continue
            }
            let s = socketFor(a, type: SOCK_STREAM, interfaceIndex: targets[at].interfaceIndex)
            guard s >= 0 else {
                fail(at, "socket: \(errnoString())")
                continue
            }
            _ = fcntl(s, F_SETFL, O_NONBLOCK)
            if a.withSockaddr(port: port, { connect(s, $0, $1) }) == 0 {
                finish(s, at)
            } else if errno == EINPROGRESS {
                pending.append((s, at, now))
            } else {
                let why = errnoString()
                close(s)
                fail(at, why)
            }
            continue
        }
        // Until the next one is due, or the oldest pending one runs out of time.
        var wait = pending.map { $0.started + each - now }.min() ?? each
        if next < targets.count { wait = min(wait, nextAt - now) }
        var fds = pending.map { pollfd(fd: $0.fd, events: Int16(POLLOUT), revents: 0) }
        _ = poll(&fds, nfds_t(fds.count), Int32(max(0, wait) * 1000) + 1)
        var still: [(fd: Int32, at: Int, started: TimeInterval)] = []
        for (i, p) in pending.enumerated() {
            if result.fd == nil, fds[i].revents != 0 {
                var err: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(p.fd, SOL_SOCKET, SO_ERROR, &err, &len)
                if err == 0 {
                    finish(p.fd, p.at)
                } else {
                    close(p.fd)
                    fail(p.at, String(cString: strerror(err)))
                }
            } else if result.fd == nil, clock() - p.started >= each {
                close(p.fd)
                fail(p.at, "timed out")
            } else if result.fd != nil {
                close(p.fd) // the first connection made is kept
            } else {
                still.append(p)
            }
        }
        pending = still
    }
    for p in pending { close(p.fd) }
    return result
}
