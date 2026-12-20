// The browser's code, asked over everything the app shows — the same window-above-the-app idea as PairingWindow:
// the page on the TV shows a code, and this phone's person clicks Allow only when the codes match.
// SPDX-License-Identifier: GPL-3.0-or-later
import Observation
import SwiftUI
import UIKit

@MainActor
final class WebAskWindow {
    static let shared = WebAskWindow()

    private var browsers: WebBrowsers?
    private var window: UIWindow?

    /// Follows `web`'s question from now on: the window is up exactly while a browser waits for its answer.
    func watch(_ web: WebBrowsers) {
        guard browsers == nil else { return }
        browsers = web
        track()
    }

    private func track() {
        guard let browsers else { return }
        let up = withObservationTracking { browsers.question != nil } onChange: {
            Task { @MainActor [weak self] in self?.track() }
        }
        up ? show(browsers) : hide()
    }

    private func show(_ web: WebBrowsers) {
        guard window == nil else { return }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let host = UIHostingController(rootView: WebCodeCard(web: web))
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
        (w.windowScene?.delegate as? UIWindowSceneDelegate)?.window??.makeKey()
    }
}

/// A browser on a TV asks to watch this screen.
struct WebCodeCard: View {
    let web: WebBrowsers

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "globe")
                    .font(.system(size: 44))
                    .foregroundStyle(LuchStyle.accent)
                Text(tr("Пустить браузер на телевизоре?", uk: "Дозволити браузер на телевізорі?"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if let q = web.question {
                    Text(q.name)
                        .font(.subheadline)
                        .foregroundStyle(LuchStyle.secondaryText)
                    Text(q.code)
                        .font(.system(size: 46, weight: .semibold, design: .monospaced))
                        .accessibilityLabel(tr("Код \(q.code)", uk: "Код \(q.code)"))
                    Text(tr("Разрешите, только если на телевизоре показан тот же код. В браузере вводить ничего не нужно.",
                            uk: "Дозвольте, лише якщо на телевізорі показано той самий код. У браузері вводити нічого не потрібно."))
                        .font(.footnote)
                        .foregroundStyle(LuchStyle.secondaryText)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 16) {
                        Button(tr("Запретить", uk: "Заборонити"), role: .cancel) {
                            web.answer(q.id, allow: false)
                        }
                        .buttonStyle(.bordered)
                        Button(tr("Разрешить", uk: "Дозволити")) {
                            web.answer(q.id, allow: true)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .controlSize(.large)
                }
            }
            .padding(24)
            .frame(maxWidth: 420)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(20)
        }
    }
}
