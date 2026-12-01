// One-way handoff of a value from a callback or a background Task to the thread waiting for it, and that wait itself.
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

/// `@unchecked Sendable`: the body runs once, on the one task `runBlocking` starts, while the calling thread waits
/// for that task: nothing else can touch what the body captures in the meantime.
private final class BlockingWork<T>: @unchecked Sendable {
    let body: () async throws -> T

    init(_ body: @escaping () async throws -> T) { self.body = body }
}

/// A synchronous caller waiting for async work, which runs on a task of its own: the control channel is an actor, and
/// the app's local API (one thread per luchctl request) and the find ladder (one thread per rung) answer on a thread
/// that is theirs to block. Never on the main thread while the app runs (quitting it is the one exception: the
/// receiver is told before the process goes): the main actor must not wait for the network.
public func runBlocking<T>(_ body: @escaping () async throws -> T) throws -> T {
    let work = BlockingWork(body)
    let outcome = Handoff<Result<T, Error>>()
    let done = DispatchSemaphore(value: 0)
    Task.detached(priority: .userInitiated) {
        do {
            outcome.set(.success(try await work.body()))
        } catch {
            outcome.set(.failure(error))
        }
        done.signal()
    }
    done.wait()
    guard let result = outcome.value else { throw CancellationError() }
    return try result.get()
}
