// The receiver's questions on the Mac (PROTOCOL.md 3a), as the TV's card asks them: the code a sender pairs with,
// with Deny, or Allow and Deny for a sender that cannot pair (or one that wants to pair while something is shown). A
// small panel over everything, which nothing waits on here; closing it is not a refusal.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchReceive

public final class PanelPrompt: ReceiverPrompt, @unchecked Sendable {
    public init() {}

    public func ask(_ question: PromptQuestion, answer: @escaping @Sendable (PromptAnswer) -> Void)
        -> (@Sendable () -> Void)?
    {
        let panel = PairPanelBox()
        DispatchQueue.main.async {
            MainActor.assumeIsolated { PairPanels.show(panel, question, answer: answer) }
        }
        return {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { panel.close() }
            }
        }
    }

    /// The code as it is shown: in halves, as the TV shows it ("042 117").
    public static func spaced(_ code: String) -> String {
        code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
    }
}

/// The question panels up now: at most one, kept here (not by whoever asked) until it is off the screen. A new
/// question takes the one before down, closed without an answer; a panel nobody took down goes by itself after
/// `longest`, as no question here waits that long (PROTOCOL.md 3a: a minute for Allow, two for the code).
@MainActor
enum PairPanels {
    static let longest: TimeInterval = 180
    private(set) static var up: PairPanelBox?

    static func show(_ box: PairPanelBox, _ question: PromptQuestion,
                     answer: @escaping @Sendable (PromptAnswer) -> Void)
    {
        if let old = up, old !== box { old.dismiss() }
        guard box.show(question, answer: answer) else { return }
        up = box
        DispatchQueue.main.asyncAfter(deadline: .now() + longest) { [weak box] in
            MainActor.assumeIsolated { box?.dismiss() }
        }
    }

    /// `box` is off the screen: it is let go, though not before AppKit is done with its window (this may be called
    /// from inside the window's own close).
    static func taken(_ box: PairPanelBox) {
        guard up === box else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { if up === box { up = nil } }
        }
    }
}

/// One question's panel; made and closed on the main thread.
final class PairPanelBox: NSObject, NSWindowDelegate, @unchecked Sendable {
    private var window: NSPanel?
    private var answer: (@Sendable (PromptAnswer) -> Void)?
    /// Taken down before it was put up: it is never shown.
    private var closed = false

    /// Puts the panel up; false when it was taken down already.
    @MainActor
    func show(_ question: PromptQuestion, answer: @escaping @Sendable (PromptAnswer) -> Void) -> Bool {
        guard !closed else { return false }
        self.answer = answer
        let title: String
        let detail: String
        var code: String?
        var buttons: [(String, PromptAnswer)] = []
        switch question {
        case .code(let sender, let c):
            title = "\(sender) wants to show its screen on this Mac"
            detail =
                "Enter this code there to pair. Only then can it connect, encrypted, without asking again."
            code = PanelPrompt.spaced(c)
            buttons = [("Deny", .deny)]
        case .allow(let sender, let why):
            switch why {
            case .withoutEncryption:
                title = "\(sender) wants to show its screen here without encryption"
                detail =
                    "It is an older Luch that cannot pair: anyone on this network could see what it shows."
            case .pairWhileShowing:
                title = "\(sender) wants to pair with this Mac"
                detail = "Allow it, and a code to pair with appears here."
            case .instead(let other):
                title = "\(sender) wants to show its screen instead of \(other)"
                detail = "Allow it, and what \(other) shows here ends."
            }
            buttons = [("Deny", .deny), ("Allow", .allow)]
        }

        let heading = NSTextField(wrappingLabelWithString: title)
        heading.font = .boldSystemFont(ofSize: 14)
        let text = NSTextField(wrappingLabelWithString: detail)
        text.font = .systemFont(ofSize: 12)
        text.textColor = .secondaryLabelColor
        var rows: [NSView] = [heading]
        if let code {
            let digits = NSTextField(labelWithString: code)
            digits.font = .monospacedDigitSystemFont(ofSize: 40, weight: .semibold)
            digits.alignment = .center
            digits.isSelectable = true
            rows.append(digits)
        }
        rows.append(text)
        let row = NSStackView(
            views: buttons.map { title, a in
                let b = NSButton(title: title, target: self, action: #selector(pressed(_:)))
                b.tag = a == .allow ? 1 : 0
                if a == .allow { b.keyEquivalent = "\r" }
                return b
            })
        row.orientation = .horizontal
        row.spacing = 8
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.insertView(spacer, at: 0, in: .leading)
        rows.append(row)
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 16, right: 20)
        for v in rows { v.widthAnchor.constraint(equalToConstant: 340).isActive = true }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 200),
            styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "Luch"
        panel.contentView = stack
        panel.setContentSize(stack.fittingSize)
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        // Taken down at once, with no fade: nothing of it is left to finish later.
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        panel.center()
        window = panel
        panel.orderFrontRegardless()
        NSApp.requestUserAttention(.informationalRequest)
        return true
    }

    /// Visible, for tests.
    @MainActor var isUp: Bool { window?.isVisible ?? false }

    @MainActor @objc private func pressed(_ sender: NSButton) {
        finish(sender.tag == 1 ? .allow : .deny)
    }

    /// The red button: closed without an answer.
    func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { finish(.dismissed) }
    }

    @MainActor private func finish(_ a: PromptAnswer) {
        let answer = self.answer
        self.answer = nil
        answer?(a)
        close()
    }

    /// Takes it down, telling whoever asked that it was closed without an answer (another question took its place,
    /// or nobody took it down in time).
    @MainActor func dismiss() {
        finish(.dismissed)
    }

    /// Takes it down without an answer (the receiver is done with the question).
    @MainActor func close() {
        closed = true
        answer = nil
        let w = window
        window = nil
        w?.delegate = nil
        w?.orderOut(nil)
        PairPanels.taken(self)
    }
}
