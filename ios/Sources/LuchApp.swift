// Luch для iPhone и iPad: принимает поток от отправителя в локальной сети.
// The app's root is a UIKit window holding the SwiftUI interface in RootController, so that the pointer can be locked
// while the iPad controls the sender (prefersPointerLocked has no SwiftUI equivalent).
// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let c = UISceneConfiguration(name: "Default", sessionRole: session.role)
        c.delegateClass = SceneDelegate.self
        return c
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let root = RootController(rootView: AnyView(
            ContentView()
                .persistentSystemOverlays(.hidden)
                .statusBarHidden()))
        PointerLock.shared.root = root
        let w = UIWindow(windowScene: scene)
        w.rootViewController = root
        w.makeKeyAndVisible()
        window = w
    }
}
