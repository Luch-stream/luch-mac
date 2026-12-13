// What "Report a Problem…" says, the same words on every platform (luch-parity spec/report_send.json; the Mac app
// is in English).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum ReportWords {
    /// The form's one button: what was written, this Mac's log, the paired TVs' logs and the crash reports kept here.
    public static let send = "Send"
    public static let thanks = "Thanks for the feedback!"
    /// Under the thanks, once the report is in: the number to tell in a chat (its `report` tag in GlitchTip).
    public static func number(_ n: String) -> String { "Report number: \(n)" }
    /// Under the thanks when it is not in yet and waits to go by itself.
    public static let thanksLater = "It will be sent by itself as soon as the server can be reached."
    public static let close = "Close"
    /// A build that sends nowhere (LUCH_REPORT_DSN empty): the file is its only way.
    public static let cannotSend = "This build can't send reports. Save the file and send it to us yourself."
}
