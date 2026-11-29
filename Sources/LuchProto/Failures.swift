// A failure the app survives but that ends a session or a feature (the session failed, the encoder or the capture
// gave up, the receiver here lost its sound): logged as any line, and handed to whoever listens. Luch.app listens
// with LuchCrash's AutoReports, which sends it to the developers when the person lets it; luchctl, luch and the
// tests do not, and then this is only the log line. Warnings stay plain `log` lines.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum Failures {
    /// (component, message): the component is a short word ("session", "encoder", "receive"), the message what the
    /// log says after it.
    public typealias Sink = (String, String) -> Void

    private static let lock = NSLock()
    /// Guarded by `lock` in `listen` and `report`.
    nonisolated(unsafe) private static var sink: Sink?

    /// The one listener, or nil for none. It is called on the thread that failed, so it must return at once.
    public static func listen(_ s: Sink?) {
        lock.lock()
        sink = s
        lock.unlock()
    }

    /// Hands a failure to the listener, without logging it.
    public static func report(_ component: String, _ message: String) {
        lock.lock()
        let s = sink
        lock.unlock()
        s?(component, message)
    }
}

/// Logs `"<component>: <message>"`, as `log` would, and reports it as a failure (Failures).
public func logFailure(_ component: String, _ message: String) {
    log("\(component): \(message)")
    Failures.report(component, message)
}
