// How late packets come: each packet's lag behind its pts (arrival minus pts, on two clocks, so up to a constant)
// against the floor, the lag of the fastest packets. The floor follows them down at once and rises slowly (500 ppm,
// faster than any drift of the clocks, slow beside the jitter); when no packet has come within 2 ms of it for half a
// second (a network slower for good) it goes up to the least of them. The playout's target is the larger of a high
// quantile of that lateness over the last two seconds and, as WebRTC's NetEq keeps it, the same quantile of the latest
// arrival of each half second over the last 30 s. Driven by the network thread only (luch-recv's playout.rs `measure`).
//
// Packets that come together (a sender that sends the frames of a 20 ms buffer at once, a burst after a stall) are
// one arrival here, as late as the first of them: it is the one the ring must wait for. Counted one by one, the three
// that come right behind it would push it out of the quantile, and PCM's first frame of every burst of four would
// be the 25 % the target does not cover: concealed about once a second on a sound check.
// SPDX-License-Identifier: GPL-3.0-or-later

final class JitterWindow {
    let seconds: Double
    let quantile: Double
    let slotSeconds: Double
    let slotCount: Int
    /// Packets closer together than this came at once.
    static let together = 0.0005
    /// How fast the floor may rise, seconds a second.
    static let floorRise = 0.0005
    /// The floor goes up when no packet has come within this of it for a slot (half a second).
    static let rebaseBy = 0.002
    /// The floor (seconds of arrival minus pts) and when it was last moved.
    private var floorValue: Double?
    private var floorAt = 0.0
    /// (arrival, lateness) over the last `seconds`, packets that came at once as one, as late as the latest of them.
    private var arrivals: [(at: Double, late: Double)] = []
    private var head = 0
    /// The latest arrival of each of the last `slotCount` slots: (when the slot began, lateness).
    private var slots: [(at: Double, late: Double)] = []
    /// Since when no packet has come within `rebaseBy` of the floor, and the least late of them.
    private var rebase: (since: Double, least: Double)?
    private var scratch: [Double] = []
    /// From the last packet: the quantile of the window, and the slots' (0 while there are too few of them).
    private(set) var recent = 0.0
    private(set) var slow = 0.0

    init(seconds: Double, quantile: Double = 0.95, slotSeconds: Double = 0.5, slots: Int = 60) {
        self.seconds = seconds
        self.quantile = quantile
        self.slotSeconds = slotSeconds
        slotCount = slots
        arrivals.reserveCapacity(1024)
        self.slots.reserveCapacity(slots + 1)
        scratch.reserveCapacity(1024)
    }

    func reset() {
        floorValue = nil
        arrivals.removeAll(keepingCapacity: true)
        head = 0
        slots.removeAll(keepingCapacity: true)
        rebase = nil
        recent = 0
        slow = 0
    }

    var isEmpty: Bool { head >= arrivals.count }

    /// The floor at `time` (risen since it was last moved); 0 before the first packet.
    func floor(at time: Double) -> Double {
        guard let f = floorValue else { return 0 }
        return f + Self.floorRise * max(0, time - floorAt)
    }

    /// One packet: when it came (local seconds) and arrival minus pts (seconds). False when it is a second off the
    /// floor: the sender's clock was set anew, not a network, and everything is measured from here.
    @discardableResult
    func add(at now: Double, offset lag: Double) -> Bool {
        var floor = floorValue.map { min($0 + Self.floorRise * max(0, now - floorAt), lag) } ?? lag
        if floorValue != nil, abs(lag - floor) > 1 {
            floorValue = lag
            floorAt = now
            arrivals.removeAll(keepingCapacity: true)
            head = 0
            slots.removeAll(keepingCapacity: true)
            rebase = nil
            return false
        }
        // A network slower for good (a longer way, a sender that paused and went on with its pts): no packet has
        // come within `rebaseBy` of the floor for half a second. The floor goes up to the least of them; else, with
        // the wait capped, every packet would be too late for it.
        if lag - floor > Self.rebaseBy {
            if let r = rebase {
                let least = min(r.least, lag - floor)
                if now - r.since >= slotSeconds {
                    rebase = nil
                    for i in head..<arrivals.count { arrivals[i].late = max(0, arrivals[i].late - least) }
                    for i in slots.indices { slots[i].late = max(0, slots[i].late - least) }
                    floor += least
                } else {
                    rebase = (r.since, least)
                }
            } else {
                rebase = (now, lag - floor)
            }
        } else {
            rebase = nil
        }
        floorValue = floor
        floorAt = now
        let late = lag - floor
        if !isEmpty, let last = arrivals.last, now - last.at < Self.together {
            arrivals[arrivals.count - 1] = (now, max(last.late, late))
        } else {
            arrivals.append((now, late))
        }
        while head < arrivals.count, now - arrivals[head].at > seconds { head += 1 }
        if head > 512 {
            arrivals.removeFirst(head)
            head = 0
        }
        recent = lateness(quantile: quantile)
        // The slots: each one's latest, the last 30 s of them, and their 95th percentile (the fourth latest of 60;
        // none while there are fewer than four). The jitter of the last 2 s still counts at once.
        if let last = slots.last, now - last.at < slotSeconds {
            slots[slots.count - 1].late = max(last.late, late)
        } else {
            slots.append((now, late))
        }
        if slots.count > slotCount { slots.removeFirst(slots.count - slotCount) }
        let rank = slotCount - 1 - Int((Double(slotCount - 1) * quantile).rounded())
        if slots.count > rank {
            scratch.removeAll(keepingCapacity: true)
            for s in slots { scratch.append(s.late) }
            scratch.sort(by: >)
            slow = scratch[rank]
        } else {
            slow = 0
        }
        return true
    }

    /// The `q` quantile of lateness (seconds) in the window, over arrivals.
    func lateness(quantile q: Double) -> Double {
        guard !isEmpty else { return 0 }
        scratch.removeAll(keepingCapacity: true)
        for i in head..<arrivals.count { scratch.append(arrivals[i].late) }
        scratch.sort()
        return scratch[Int((Double(scratch.count - 1) * q).rounded())]
    }
}
