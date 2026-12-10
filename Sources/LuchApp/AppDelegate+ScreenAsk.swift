// A paired TV asking for this Mac's screen (PROTOCOL.md 4n), the app's half: the question (a window with the TV's
// name: Allow, Allow Always, Deny), the show started on a yes as Mirror Screen does, the line that says which TV shows
// this screen because it asked, and each paired TV's setting in its menu. The rule and the port are LuchNet's
// (ScreenAsk, AskPort).
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchNet
import LuchProto

/// The ask port's host: everything it asks of the app is done on the main thread.
/// `@unchecked Sendable`: it holds the app weakly and touches it on the main thread only.
final class ScreenAskHost: ScreenHost, @unchecked Sendable {
    weak var app: AppDelegate?

    init(_ app: AppDelegate) { self.app = app }

    func showing(_ tv: String) -> Bool {
        // The screen, not only its sound (a sound-only session to that TV is not what it asks for).
        DispatchQueue.main.sync {
            app.map { $0.engine.map { !$0.options.soundOnly } == true && $0.currentReceiverID == tv } ?? false
        }
    }

    func ask(tv: String, name: String, always: Bool,
             answer: @escaping @Sendable (ScreenAsk.Person) -> Void) -> @Sendable () -> Void {
        let key = UUID().uuidString
        DispatchQueue.main.async { [weak self] in
            guard let app = self?.app else { return answer(.dismissed) }
            MainActor.assumeIsolated {
                let q = ScreenQuestion(tv: name, always: always) { person in
                    app.screenQuestions[key] = nil
                    answer(person)
                }
                app.screenQuestions[key] = q
                q.show()
            }
        }
        return { [weak self] in
            DispatchQueue.main.async {
                guard let app = self?.app, let q = app.screenQuestions.removeValue(forKey: key) else { return }
                MainActor.assumeIsolated { q.takeAway() }
            }
        }
    }

    func start(tv: String, name: String) {
        DispatchQueue.main.async { [weak self] in self?.app?.showAsked(tv: tv, name: name, tries: 0) }
    }
}

/// The question: the TV's name as one plain line, Allow, Allow Always (when offered) and Deny; closing it is
/// `dismissed`. No button answers a key (Return, Esc), so a key pressed by chance in another app as it comes up
/// neither lets the TV in nor counts as a Deny.
@MainActor
final class ScreenQuestion: NSObject, NSWindowDelegate {
    private let alert = NSAlert()
    private var done: ((ScreenAsk.Person) -> Void)?

    init(tv: String, always: Bool, done: @escaping (ScreenAsk.Person) -> Void) {
        self.done = done
        super.init()
        alert.messageText = "\(oneLine(tv)) asks to show this Mac's screen"
        alert.informativeText = always
            ? "Allow shows it on the TV now. Allow Always lets this TV in from now on without asking."
            : "Allow shows it on the TV now."
        let titles = always ? ["Allow", "Allow Always", "Deny"] : ["Allow", "Deny"]
        for t in titles {
            let b = alert.addButton(withTitle: t)
            b.keyEquivalent = ""
            b.target = self
            b.action = #selector(clicked(_:))
        }
        alert.layout()
        alert.window.styleMask.insert(.closable)
        alert.window.delegate = self
        alert.window.level = .floating
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        alert.window.center()
        alert.window.makeKeyAndOrderFront(nil)
    }

    @objc private func clicked(_ b: NSButton) {
        finish(b.title == "Allow" ? .allow : b.title == "Allow Always" ? .allowAlways : .deny)
    }

    func windowWillClose(_ notification: Notification) { finish(.dismissed) }

    /// The TV went or nobody answered in time: the question goes without an answer.
    func takeAway() {
        done = nil
        alert.window.orderOut(nil)
    }

    private func finish(_ p: ScreenAsk.Person) {
        guard let done else { return }
        self.done = nil
        alert.window.orderOut(nil)
        done(p)
    }
}

extension AppDelegate {
    /// The show a TV asked for: its receiver as found here (a moment for it to be found, when it was not yet), then
    /// Mirror Screen as the menu starts it. A TV not found in 5 s shows on the TV as a mirror that did not come.
    func showAsked(tv: String, name: String, tries: Int) {
        guard let r = receivers.first(where: { $0.id == tv }) else {
            if tries == 0 { refreshReceivers() }
            guard tries < 10 else { return log("ask: \(name) asked for this screen but is not found here") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.showAsked(tv: tv, name: name, tries: tries + 1)
            }
            return
        }
        startMirror(r)
        askedBy = (tv, name)
        rebuildMenu()
    }

    /// The line while a TV that asked shows this screen (4n, 5): its name; Stop Mirroring is right under it.
    func askedStatusItems() -> [NSMenuItem] {
        guard let a = askedBy else { return [] }
        guard engine != nil, currentReceiverID == a.id else {
            askedBy = nil
            return []
        }
        return [.label("\(oneLine(a.name)) is showing this screen (it asked)")]
    }

    /// A paired TV's setting for its requests (4n, 3), in its menu.
    func screenAskItem(_ r: Receiver) -> NSMenuItem? {
        guard Connector.shared.isPaired(r.id) else { return nil }
        let (setting, always) = ScreenAskSettings.get(r.id)
        let item = NSMenuItem(title: "When This TV Asks for the Screen", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "hand.raised", accessibilityDescription: nil)
        let sub = NSMenu()
        let choices: [(ScreenAsk.Setting, String)] = [
            (.first, always ? "Allow (Allowed Always)" : "Ask, Then Allow Always"),
            (.ask, "Ask Every Time"),
            (.never, "Never"),
        ]
        for (s, title) in choices {
            let i = NSMenuItem.run(title) { [weak self] in
                do { try ScreenAskSettings.choose(r.id, s) } catch { log("ask: setting not kept: \(error)") }
                self?.rebuildMenu()
            }
            if s == setting { i.state = .on }
            sub.addItem(i)
        }
        item.submenu = sub
        return item
    }
}
