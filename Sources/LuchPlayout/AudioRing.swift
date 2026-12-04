// A single-producer, single-consumer ring of interleaved float frames. The network thread writes, the audio thread
// reads: neither takes a lock nor allocates, so the audio thread never waits on the other (an NSLock held by a thread
// of lower priority made the iOS receiver miss IO cycles).
// SPDX-License-Identifier: GPL-3.0-or-later
import CLuchAtomics

public final class AudioRing: @unchecked Sendable {
    public let channels: Int
    /// Frames it holds at most: a power of two.
    public let capacity: Int
    private let mask: Int
    private let data: UnsafeMutablePointer<Float>
    /// Frames ever written ([0]) and ever read ([8]), a cache line apart.
    private let index: UnsafeMutablePointer<Int64>

    public init(channels: Int, minimumFrames: Int) {
        self.channels = max(1, channels)
        var size = 1
        while size < minimumFrames { size <<= 1 }
        capacity = size
        mask = size - 1
        data = .allocate(capacity: size * self.channels)
        data.initialize(repeating: 0, count: size * self.channels)
        index = .allocate(capacity: 16)
        index.initialize(repeating: 0, count: 16)
    }

    deinit {
        data.deallocate()
        index.deallocate()
    }

    private var writePointer: UnsafeMutablePointer<Int64> { index }
    private var readPointer: UnsafeMutablePointer<Int64> { index + 8 }

    /// Frames written and not yet read. Either side may ask.
    public var available: Int {
        let read = luch_atomic_load(readPointer)
        return Int(luch_atomic_load(writePointer) - read)
    }

    // MARK: producer

    /// Copies up to `frames` frames in; returns how many fit.
    @discardableResult
    public func write(_ source: UnsafePointer<Float>, frames: Int) -> Int {
        let written = luch_atomic_load(writePointer)
        let room = capacity - Int(written - luch_atomic_load(readPointer))
        let n = max(0, min(frames, room))
        guard n > 0 else { return 0 }
        let start = Int(written) & mask
        let first = min(n, capacity - start)
        (data + start * channels).update(from: source, count: first * channels)
        if first < n { data.update(from: source + first * channels, count: (n - first) * channels) }
        luch_atomic_store(writePointer, written + Int64(n))
        return n
    }

    // MARK: consumer

    /// Copies `frames` frames from `offset` frames past the read position, without reading them. The caller makes sure
    /// that many are available.
    public func peek(offset: Int, into destination: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let start = (Int(luch_atomic_load(readPointer)) + offset) & mask
        let first = min(frames, capacity - start)
        destination.update(from: data + start * channels, count: first * channels)
        if first < frames {
            (destination + first * channels).update(from: data, count: (frames - first) * channels)
        }
    }

    /// Lets `frames` frames go: the producer may write over them.
    public func advance(_ frames: Int) {
        guard frames > 0 else { return }
        luch_atomic_store(readPointer, luch_atomic_load(readPointer) + Int64(frames))
    }
}

/// Counters both threads bump without a lock.
final class AtomicCounters: @unchecked Sendable {
    private let values: UnsafeMutablePointer<Int64>
    let count: Int

    init(count: Int) {
        self.count = count
        values = .allocate(capacity: count)
        values.initialize(repeating: 0, count: count)
    }

    deinit { values.deallocate() }

    func add(_ i: Int, _ n: Int64 = 1) { _ = luch_atomic_add(values + i, n) }
    func load(_ i: Int) -> Int64 { luch_atomic_load(values + i) }
    func store(_ i: Int, _ v: Int64) { luch_atomic_store(values + i, v) }
    func exchange(_ i: Int, _ v: Int64) -> Int64 { luch_atomic_exchange(values + i, v) }
}
