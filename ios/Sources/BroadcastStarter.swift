// Starting a broadcast through the documented activity controller instead of putting ReplayKit's
// own round glyph into the card: our button presents the system sheet, the sheet starts the
// extension. The chosen receiver travels through the loopback socket (LuchScreenSend's ConfigServer and AppLine).
// SPDX-License-Identifier: GPL-3.0-or-later
import ReplayKit
import UIKit

@MainActor
enum BroadcastStarter {
    static func present(target: SendTarget) {
        RPBroadcastActivityViewController.load { controller, error in
            // The sheet is empty when the system has no broadcast extension to offer; say so
            // instead of presenting a blank page.
            NSLog("Luch broadcast: load controller=%@ error=%@",
                  controller == nil ? "nil" : "ok",
                  error.map { $0.localizedDescription } ?? "none")
            guard let controller else { return }
            controller.delegate = Delegate.shared
            DispatchQueue.main.async {
                guard let root = Self.rootController() else { return }
                root.present(controller, animated: true)
            }
        }
    }

    private static func rootController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var controller = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }

    final class Delegate: NSObject, RPBroadcastActivityViewControllerDelegate {
        static let shared = Delegate()

        nonisolated func broadcastActivityViewController(
            _ controller: RPBroadcastActivityViewController,
            didFinishWith broadcastController: RPBroadcastController?,
            error: Error?
        ) {
            Task { @MainActor in
                controller.dismiss(animated: true)
                broadcastController?.startBroadcast { _ in }
            }
        }
    }
}
