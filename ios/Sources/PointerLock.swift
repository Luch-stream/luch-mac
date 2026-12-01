// The pointer locked while the iPad controls the sender (PROTOCOL.md 4i): the iPad's own pointer goes away and a mouse
// or trackpad moves the sender's, as one plugged into it would, by relative motion (GCMouse), with its buttons and
// scrolling. Locking needs the app full screen and a pointer connected; without it the pointer stays absolute, at its
// place in the picture (SurfaceInput.swift).
// SPDX-License-Identifier: GPL-3.0-or-later
import GameController
import LuchReceive
import SwiftUI
import UIKit

/// Whether the pointer should be locked, and whether it is.
@MainActor
final class PointerLock {
    static let shared = PointerLock()
    weak var root: UIViewController?
    /// Called when the lock comes or goes.
    var onChange: ((Bool) -> Void)?

    private init() {
        NotificationCenter.default.addObserver(forName: UIPointerLockState.didChangeNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.onChange?(self.isLocked)
            }
        }
    }

    /// Asked for while the person controls the sender with the switch on.
    var wanted = false {
        didSet {
            guard wanted != oldValue else { return }
            root?.setNeedsUpdateOfPrefersPointerLocked()
        }
    }

    var isLocked: Bool { root?.view.window?.windowScene?.pointerLockState?.isLocked ?? false }
}

/// The SwiftUI interface, in a controller that can ask for the pointer lock.
final class RootController: UIHostingController<AnyView> {
    override var prefersPointerLocked: Bool { MainActor.assumeIsolated { PointerLock.shared.wanted } }
}

/// The mouse or trackpad while the pointer is locked: relative motion in the sender's logical pixels, the buttons,
/// the scrolling (as a trackpad's, smooth).
@MainActor
final class LockedMouse {
    /// What the person does goes here while it is set (locked and controlling).
    var input: ReceiverInput?
    private var buttons: UInt8 = 0

    init() {
        NotificationCenter.default.addObserver(forName: .GCMouseDidBecomeCurrent, object: nil, queue: .main) {
            [weak self] n in
            MainActor.assumeIsolated { (n.object as? GCMouse).map { self?.attach($0) } }
        }
        GCMouse.current.map(attach)
    }

    private func attach(_ mouse: GCMouse) {
        guard let m = mouse.mouseInput else { return }
        m.mouseMovedHandler = { [weak self] _, dx, dy in
            // GameController's y points up; the sender's down.
            MainActor.assumeIsolated { self?.input?.moveBy(Double(dx), -Double(dy)) }
        }
        let bits: [(GCControllerButtonInput?, UInt8)] = [
            (m.leftButton, InputState.left), (m.rightButton, InputState.right), (m.middleButton, InputState.middle),
            (m.auxiliaryButtons?.first, InputState.back), (m.auxiliaryButtons?.dropFirst().first, InputState.forward),
        ]
        for (button, bit) in bits {
            button?.pressedChangedHandler = { [weak self] _, _, pressed in
                MainActor.assumeIsolated {
                    guard let self, let input = self.input else { return }
                    self.buttons = pressed ? self.buttons | bit : self.buttons & ~bit
                    input.buttons(self.buttons)
                }
            }
        }
        m.scroll.valueChangedHandler = { [weak self] _, x, y in
            // Points, positive up / right as the iPad scrolls; the wire's wheel is 120 a notch of 15 points, down.
            MainActor.assumeIsolated { self?.input?.wheel(dy: -Double(y) * 8, dx: Double(x) * 8, smooth: true) }
        }
    }

    /// Lock gone or control paused: the buttons held are let go.
    func reset() {
        if buttons != 0 { input?.buttons(0) }
        buttons = 0
    }
}
