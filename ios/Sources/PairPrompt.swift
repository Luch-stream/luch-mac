// The receiver's questions on the phone (PROTOCOL.md 3a, 4), as the TV's card asks them: the code a sender pairs
// with, with Deny; Allow and Deny for a sender that cannot pair, one that wants to pair while something is shown, or
// another computer that wants the screen. A card over whatever is on screen, which nothing waits on here.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchReceive
import SwiftUI

/// A question up on the screen, and where its answer goes.
struct PendingQuestion: Identifiable {
    let id = UUID()
    let question: PromptQuestion
    let answer: @Sendable (PromptAnswer) -> Void
}

/// The receiver's side: questions come on its threads and are handed to the viewer on the main thread.
final class PromptBridge: ReceiverPrompt, @unchecked Sendable {
    private weak var viewer: Viewer?

    init(_ viewer: Viewer) { self.viewer = viewer }

    func ask(_ question: PromptQuestion, answer: @escaping @Sendable (PromptAnswer) -> Void)
        -> (@Sendable () -> Void)?
    {
        let pending = PendingQuestion(question: question, answer: answer)
        let id = pending.id
        DispatchQueue.main.async { [weak viewer] in
            MainActor.assumeIsolated { viewer?.present(pending) }
        }
        return { [weak viewer] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { viewer?.withdraw(id) }
            }
        }
    }
}

/// The code in halves, as the TV shows it ("042 117").
func spacedCode(_ code: String) -> String {
    code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
}

struct PairCard: View {
    let pending: PendingQuestion
    let onAnswer: (PromptAnswer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)
                .foregroundStyle(LuchStyle.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            if case let .code(_, code) = pending.question {
                Text(spacedCode(code))
                    .font(.system(size: 44, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(LuchStyle.primaryText)
                    .frame(maxWidth: .infinity)
                    .textSelection(.enabled)
                    .accessibilityLabel("Код \(code.map(String.init).joined(separator: " "))")
            }
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(LuchStyle.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Spacer()
                Button(tr("Отклонить", uk: "Відхилити")) { onAnswer(.deny) }
                    .buttonStyle(.bordered)
                if case .allow = pending.question {
                    Button(tr("Разрешить", uk: "Дозволити")) { onAnswer(.allow) }
                        .buttonStyle(.borderedProminent)
                        .tint(LuchStyle.accent)
                        .foregroundStyle(.black)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: 420)
        .glassSurface()
        .padding(.horizontal, 20)
    }

    private var title: String {
        switch pending.question {
        case let .code(sender, _):
            return tr("\(sender) хочет показать свой экран", uk: "\(sender) хоче показати свій екран")
        case let .allow(sender, why):
            switch why {
            case .withoutEncryption:
                return tr("\(sender) хочет подключиться без шифрования", uk: "\(sender) хоче підключитися без шифрування")
            case .pairWhileShowing:
                return tr("\(sender) хочет связаться с этим устройством",
                          uk: "\(sender) хоче сполучитися з цим пристроєм")
            case let .instead(other):
                return tr("\(sender) хочет показать свой экран вместо \(other)",
                          uk: "\(sender) хоче показати свій екран замість \(other)")
            }
        }
    }

    private var detail: String {
        switch pending.question {
        case .code:
            return tr("Введите этот код на отправителе. После этого он подключается с шифрованием и больше не спрашивает.",
                      uk: "Введіть цей код на відправнику. Після цього він підключатиметься з шифруванням і більше не питатиме.")
        case let .allow(_, why):
            switch why {
            case .withoutEncryption:
                return tr("Это старая версия Луча, она не умеет связываться: показанное может увидеть любой в этой сети.",
                          uk: "Це стара версія Luch, вона не вміє сполучатися: показане може побачити будь-хто в цій мережі.")
            case .pairWhileShowing:
                return tr("Разрешите, и здесь появится код.", uk: "Дозвольте, і тут з’явиться код.")
            case let .instead(other):
                return tr("Разрешите, и показ \(other) закончится.", uk: "Дозвольте, і показ \(other) закінчиться.")
            }
        }
    }
}
