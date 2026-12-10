// A show whose screen the TV could not bring up (PROTOCOL.md 4, "When the screen does not come up"): the person is
// told in a notification what to do, which goes once the screen came up late, or says nobody opened it.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchCast
import LuchEngine
import LuchNet
import LuchProto
import UserNotifications

/// Where the notifications go: the system's notification center, or a fake one in the tests.
protocol NoticeCenter: AnyObject, Sendable {
    /// Asks for the permission once; `done` says whether notifications may be shown.
    func authorize(_ done: @escaping @Sendable (Bool) -> Void)
    func add(_ id: String, title: String, body: String)
    func remove(_ id: String)
}

final class SystemNoticeCenter: NoticeCenter {
    func authorize(_ done: @escaping @Sendable (Bool) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in done(granted) }
    }

    func add(_ id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    func remove(_ id: String) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
    }
}

/// `@unchecked Sendable`: `granted` is only touched on `queue`.
final class ScreenNotices: @unchecked Sendable {
    /// Outside an app bundle (swift run) the notification center is not there at all.
    static let shared: ScreenNotices? = Bundle.main.bundleIdentifier != nil ? ScreenNotices(center: SystemNoticeCenter()) : nil

    private let center: NoticeCenter
    /// Every step in order, each after the permission is known: a wait cleared before it was granted shows nothing.
    private let queue = DispatchQueue(label: "luch.screen-notices")
    private var granted: Bool?
    /// The last step told for each notification: an older one still queued is skipped, as a later one replaces it.
    private let lock = NSLock()
    private var latest: [String: Int] = [:]

    init(center: NoticeCenter) {
        self.center = center
    }

    static func identifier(_ r: Receiver) -> String { "luch-screen-\(r.id)" }

    /// What the notification says for a wait's step; nil when the notification goes.
    static func words(_ w: ScreenWait) -> String? {
        switch w {
        case .waiting: return Plain.screenNotShown
        case .nobody: return Plain.nobodyOpened
        case let .failed(why): return Plain.problem(why) ?? why
        case .shown: return nil
        }
    }

    static func tell(_ r: Receiver, _ w: ScreenWait) {
        log("app: \(r.name): \(w)")
        shared?.tell(r, w)
    }

    func tell(_ r: Receiver, _ w: ScreenWait) {
        post(Self.identifier(r), title: r.name, body: Self.words(w))
    }

    /// The one window shared on `r` went off this Mac's screen, or came back (PROTOCOL.md 4, "When sound comes and no
    /// picture"): the person is told the TV gets the sound alone; the notification goes when the window is back.
    static func windowHidden(_ r: Receiver, _ hidden: Bool) {
        log("app: \(r.name): the shared window is \(hidden ? "off the screen: the TV gets the sound alone" : "back")")
        shared?.windowHidden(r, hidden)
    }

    func windowHidden(_ r: Receiver, _ hidden: Bool) {
        post("luch-window-\(r.id)", title: r.name, body: hidden ? NoPictureWords.appHidden(tv: r.name) : nil)
    }

    /// Notification `id` says `body`, or goes with nil; in order, after the permission is known.
    func post(_ id: String, title: String, body: String?) {
        let step = lock.withLock { () -> Int in
            latest[id, default: 0] += 1
            return latest[id]!
        }
        queue.async { [self] in
            if granted == nil {
                // The first step waits here for the answer, and every later one behind it.
                let answered = DispatchSemaphore(value: 0)
                let box = Handoff<Bool>()
                center.authorize { ok in
                    box.set(ok)
                    answered.signal()
                }
                answered.wait()
                granted = box.value ?? false
            }
            guard lock.withLock({ latest[id] == step }) else { return }
            guard let body else { return center.remove(id) }
            // The same identifier: "nobody opened it" takes the place of "open Luch on the TV".
            if granted == true { center.add(id, title: title, body: body) }
        }
    }

    /// Waits until every step told so far is done (the tests).
    func flush() {
        queue.sync {}
    }
}
