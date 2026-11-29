// A lock taken and given back within one synchronous call.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// `NSLock` around `body`, for state read from an async function: `NSLock.lock()` is not available across a
/// suspension, and holding one there would stall the event loops anyway. The body must not `await`.
/// Public: the cast and TV sessions of LuchCast and LuchTV keep their state the same way.
public func locked<T>(_ lock: NSLock, _ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
}
