// One-way handoff of a value from a callback or a background Task to the thread waiting for it.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// `@unchecked Sendable`: the value is written once and read once after the semaphore signals, so
/// the lock only makes that ordering visible to Swift 6.
public final class Handoff<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?

    public init() {}

    public func set(_ value: T) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    public var value: T? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
