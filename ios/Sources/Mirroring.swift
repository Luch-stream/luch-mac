// A screen mirror run from inside the app (iOS 27's ScreenCaptureKit), as the UI sees it: the same states the
// broadcast extension reports for iOS 18–26.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchScreenSend

protocol Mirroring: AnyObject {
    var onState: ((ScreenSendState) -> Void)? { get set }
    var onStatus: ((String) -> Void)? { get set }
    func start()
    func enterCode(_ code: String) async -> String?
    func stop()
}
