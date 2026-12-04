// How late packets come, over the last two seconds: each packet's arrival minus its pts, against the earliest of the
// window. The playout's target is a high quantile of that lateness: what it must hold so that a late packet is still
// in time. Driven by the network thread only.
// SPDX-License-Identifier: GPL-3.0-or-later

final class JitterWindow {
    let seconds: Double
    private var times: [Double] = []
    private var offsets: [Double] = []
    private var head = 0
    private var scratch: [Double] = []

    init(seconds: Double) {
        self.seconds = seconds
        times.reserveCapacity(1024)
        offsets.reserveCapacity(1024)
        scratch.reserveCapacity(1024)
    }

    func reset() {
        times.removeAll(keepingCapacity: true)
        offsets.removeAll(keepingCapacity: true)
        head = 0
    }

    var isEmpty: Bool { head >= times.count }

    /// One packet: when it came (local seconds) and arrival minus pts (seconds).
    func add(at now: Double, offset: Double) {
        times.append(now)
        offsets.append(offset)
        while head < times.count, times[head] < now - seconds { head += 1 }
        if head > 512 {
            times.removeFirst(head)
            offsets.removeFirst(head)
            head = 0
        }
    }

    /// The earliest arrival minus pts in the window: a packet that came this way was not late at all.
    var minimum: Double {
        var m = Double.infinity
        for i in head..<offsets.count where offsets[i] < m { m = offsets[i] }
        return m
    }

    /// The `q` quantile of lateness (seconds) in the window.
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
