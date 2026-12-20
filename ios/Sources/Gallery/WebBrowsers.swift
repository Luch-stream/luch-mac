// The phone as a web receiver: a TV's own browser opens https://<this iPhone>:47801/, the page shows a code, the
// person confirms it here, and the browser becomes a Luch receiver on loopback. The broadcast extension then sends
// the screen to it through LuchWeb's WebBridge, so no app is needed on the TV.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchNet
import LuchWeb
import Observation

/// The browser waiting to be let in: its page and the card here show the same code.
struct WebQuestion: Identifiable, Equatable {
    let id: String
    let name: String
    let address: String
    let code: String
}

/// A browser this phone let in before, as the list of them shows it.
struct WebBrowser: Identifiable, Equatable {
    let id: String
    let name: String
    let address: String
}

@MainActor
@Observable
final class WebBrowsers {
    /// The address to open in the TV's browser; nil without a LAN address.
    private(set) var url: String?
    /// The page could not listen (the port is taken, or there is no network yet).
    private(set) var failed: String?
    private(set) var question: WebQuestion?
    private(set) var allowed: [WebBrowser] = []
    /// Browsers that are receivers now, each on loopback: they show in the TV list as the browser way.
    private(set) var receivers: [Receiver] = []

    @ObservationIgnored private let server: WebReceiver
    @ObservationIgnored private var started = false
    /// The list changed: the TVs model refreshes its rows and the target of the broadcast extension.
    @ObservationIgnored var onChange: (() -> Void)?
    /// A browser just became a receiver; the app chooses it, so "Repeat Screen" goes straight to it.
    @ObservationIgnored var onNewReceiver: ((Receiver) -> Void)?

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        server = WebReceiver(dir: base.appendingPathComponent("Luch/WebReceiver", isDirectory: true))
    }

    func start() {
        guard !started else { return }
        started = true
        server.onAsk = { [weak self] q in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.question = WebQuestion(id: q.id, name: q.name, address: q.address, code: q.code)
                self.onChange?()
            }
        }
        server.onAskDone = { [weak self] q in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.question?.id == q.id { self.question = nil }
                self.onChange?()
            }
        }
        server.onReceiver = { [weak self] r, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refresh()
                self.onNewReceiver?(r)
                self.onChange?()
            }
        }
        server.onGone = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refresh()
                self.onChange?()
            }
        }
        let server = server
        Task.detached {
            do {
                try server.start()
                await MainActor.run { [weak self] in self?.refresh() }
            } catch {
                let why = error.localizedDescription
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.failed = why
                    self.refresh()
                }
            }
        }
    }

    /// Refreshes the address, the allowed browsers and the receiver list from the server.
    func refresh() {
        let newURL = server.url
        if url != newURL { url = newURL }
        let clients = server.handle(["cmd": "web_clients"])["clients"] as? [[String: Any]] ?? []
        let newAllowed = clients.compactMap { row -> WebBrowser? in
            guard row["waiting"] as? Bool != true, let id = row["id"] as? String else { return nil }
            return WebBrowser(id: id, name: row["name"] as? String ?? tr("Браузер", uk: "Браузер"),
                              address: row["address"] as? String ?? "")
        }
        if allowed != newAllowed { allowed = newAllowed }
        let found = server.receivers
        let before = receivers.map(\.id)
        if before != found.map(\.id) { receivers = found }
        BackgroundKeeper.shared.browser(!receivers.isEmpty)
    }

    /// The person's answer to the code card.
    func answer(_ id: String, allow: Bool) {
        _ = server.answer(id, allow: allow)
        if question?.id == id { question = nil }
    }

    /// Forgets a browser this phone let in before: its cookie stops working.
    func forget(_ id: String) {
        _ = server.handle(["cmd": "forget_web", "id": id])
        refresh()
        onChange?()
    }
}
