// The report form's Send under its progress bar: Stop only asks the upload to stop, and the form goes on by what the
// upload then says. A report whose event is in is sent, Stop or not (PROTOCOL.md 6b): its number is shown, with the
// files that did not go; only a send stopped before its event went in goes back to "The report is in Downloads".
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchReport

/// What sends a report: ReportSender.Upload, or a test's.
protocol ReportSending: AnyObject {
    func start(progress: @escaping (Double) -> Void,
               finished: @escaping (Result<ReportSender.Sent, ReportError>) -> Void)
    func cancel()
}

extension ReportSender.Upload: ReportSending {}

/// `@unchecked Sendable`: its state is touched under `lock`.
final class ReportSendFlow: @unchecked Sendable {
    /// What the form does once the send has ended.
    enum Next: Equatable {
        /// Show the number (and the files that did not go).
        case sent
        /// Stopped before the event went in: back to the file in Downloads.
        case backToFile
        /// Say why it did not go.
        case failed(String)
    }

    static func next(_ r: Result<ReportSender.Sent, ReportError>) -> Next {
        switch r {
        case .success: return .sent
        case let .failure(e) where e.localizedDescription == ReportSender.stopped: return .backToFile
        case let .failure(e): return .failed(e.localizedDescription)
        }
    }

    private let sending: ReportSending
    private let lock = NSLock()
    private var ended = false
    private var stopped = false

    /// Starts the send; `ended` once, with what the upload says, whether or not Stop was pressed.
    init(_ sending: ReportSending, progress: @escaping (Double) -> Void,
         ended: @escaping (Result<ReportSender.Sent, ReportError>) -> Void) {
        self.sending = sending
        sending.start(progress: progress) { [lock] r in
            lock.lock()
            let first = !self.ended
            self.ended = true
            lock.unlock()
            if first { ended(r) }
        }
    }

    /// Stop pressed: the upload is asked to stop; the end still comes from it.
    var stopping: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        let first = !stopped
        stopped = true
        lock.unlock()
        if first { sending.cancel() }
    }
}
