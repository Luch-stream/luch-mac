// The TV's code, asked for over everything the app shows. It has a window of its own above the app's: a SwiftUI sheet
// comes up only from a view that presents nothing else, so with the controller, the TV list or any other sheet up the
// code stayed hidden until the person came back, while the TV waited and Play did nothing.
// SPDX-License-Identifier: GPL-3.0-or-later
import Observation
import SwiftUI
import UIKit

@MainActor
final class PairingWindow {
    static let shared = PairingWindow()

    private var remote: GalleryRemote?
    private var window: UIWindow?

    /// Follows the remote's TVs from now on: the window is up exactly while a TV waits for its code.
    func watch(_ remote: GalleryRemote) {
        guard self.remote == nil else { return }
        self.remote = remote
        track()
    }

    private func track() {
        guard let remote else { return }
        let up = withObservationTracking { remote.tvs.pairing != nil } onChange: {
            Task { @MainActor [weak self] in self?.track() }
        }
        up ? show(remote) : hide()
    }

    private func show(_ remote: GalleryRemote) {
        guard window == nil else { return }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let host = UIHostingController(rootView: PairCodeCard(tvs: remote.tvs) { remote.pairingDone() })
        host.view.backgroundColor = .clear
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.rootViewController = host
        w.overrideUserInterfaceStyle = .dark
        w.makeKeyAndVisible()
        window = w
    }

    private func hide() {
        guard let w = window else { return }
        window = nil
        w.isHidden = true
        w.rootViewController = nil
        // The app's own window takes the keyboard and the touches back.
        (w.windowScene?.delegate as? UIWindowSceneDelegate)?.window??.makeKey()
    }
}
