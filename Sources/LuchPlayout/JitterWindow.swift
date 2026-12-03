// How late packets come, over the last two seconds: each packet's arrival minus its pts, against the earliest of the
// window. The playout's target is a high quantile of that lateness: what it must hold so that a late packet is still
// in time. Driven by the network thread only.
//
// Packets that come together (a sender that sends the frames of a 20 ms buffer at once, a burst after a stall) are
// one arrival here, as late as the first of them: it is the one the ring must wait for. Counted one by one, the three
// that come right behind it would push it out of the quantile, and PCM's first frame of every burst of four would
// be the 25 % the target does not cover: concealed about once a second on a sound check.
// SPDX-License-Identifier: GPL-3.0-or-later

final class JitterWindow {
    let seconds: Double
    /// Packets closer together than this came at once.
    static let together = 0.0005
    private var times: [Double] = []
    /// Per arrival: the latest of its packets (the quantile's) and the earliest (the floor's), arrival minus pts.
    private var offsets: [Double] = []
    private var lows: [Double] = []
    private var head = 0
    private var scratch: [Double] = []

    init(seconds: Double) {
        self.seconds = seconds
        times.reserveCapacity(1024)
        offsets.reserveCapacity(1024)
        lows.reserveCapacity(1024)
        scratch.reserveCapacity(1024)
    }

    func reset() {
        times.removeAll(keepingCapacity: true)
        offsets.removeAll(keepingCapacity: true)
        lows.removeAll(keepingCapacity: true)
        head = 0
    }

    var isEmpty: Bool { head >= times.count }

    /// One packet: when it came (local seconds) and arrival minus pts (seconds).
    func add(at now: Double, offset: Double) {
        if let last = times.last, !isEmpty, now - last < Self.together {
            offsets[offsets.count - 1] = max(offsets[offsets.count - 1], offset)
            lows[lows.count - 1] = min(lows[lows.count - 1], offset)
            times[times.count - 1] = now
            return
        }
        times.append(now)
        offsets.append(offset)
        lows.append(offset)
        while head < times.count, times[head] < now - seconds { head += 1 }
        if head > 512 {
            times.removeFirst(head)
            offsets.removeFirst(head)
            lows.removeFirst(head)
            head = 0
        }
    }

    /// The earliest arrival minus pts in the window: a packet that came this way was not late at all.
    var minimum: Double {
        var m = Double.infinity
        for i in head..<lows.count where lows[i] < m { m = lows[i] }
        return m
    }

    /// The lateness of the last arrival (of the first of its packets), seconds.
    var lastLateness: Double {
        guard let last = offsets.last, !isEmpty else { return 0 }
        return max(0, last - minimum)
    }

    /// The `q` quantile of lateness (seconds) in the window, over arrivals.
    func lateness(quantile q: Double) -> Double {
        guard !isEmpty else { return 0 }
        let floor = minimum
        scratch.removeAll(keepingCapacity: true)
        for i in head..<offsets.count { scratch.append(offsets[i] - floor) }
        scratch.sort()
        let k = min(scratch.count - 1, max(0, Int((Double(scratch.count - 1) * q).rounded(.up))))
        return scratch[k]
    }
}
