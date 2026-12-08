// A show whose screen the TV could not bring up (PROTOCOL.md 4, "When the screen does not come up"): the person is
// told in a notification what to do, which goes once the screen came up late, or says nobody opened it.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchCast
import LuchEngine
import LuchNet
import LuchProto
import UserNotifications

enum ScreenNotices {
    static func identifier(_ r: Receiver) -> String { "luch-screen-\(r.id)" }

    /// What the notification says for a wait's step; nil when the notification goes.
    static func words(_ w: ScreenWait) -> String? {
        switch w {
        case .waiting: return Plain.screenNotShown
        case .nobody: return Plain.nobodyOpened
        case .shown: return nil
        }
    }

    static func tell(_ r: Receiver, _ w: ScreenWait) {
        log("app: \(r.name): \(w)")
        // Outside an app bundle (swift run, the tests) the notification center is not there at all.
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        let id = identifier(r)
        guard let body = words(w) else {
            center.removeDeliveredNotifications(withIdentifiers: [id])
            center.removePendingNotificationRequests(withIdentifiers: [id])
            return
        }
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = r.name
            content.body = body
            // The same identifier: "nobody opened it" takes the place of "open Luch on the TV".
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
}
