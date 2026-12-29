// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

/// What asking for another device's screen says (PROTOCOL.md 4n): luch-android's strings (ask_*) in its languages, as
/// NoPictureWords has the receiver's; "this TV" is "this Mac".
public enum AskWords {
    private static func pick(_ l: String, _ en: String, _ ru: String, _ uk: String, _ it: String) -> String {
        ["ru": ru, "uk": uk, "it": it][l] ?? en
    }

    public static func menu(_ l: String = NoPictureWords.language()) -> String {
        pick(l, "Ask for the Screen", "Запросить экран", "Запросити екран", "Richiedi lo schermo")
    }

    /// Under a device this Mac is not paired with.
    public static func pairFirst(_ l: String = NoPictureWords.language()) -> String {
        pick(l, "Show something from that device here once first",
             "Сначала один раз покажите здесь что-нибудь с того устройства",
             "Спершу один раз покажіть тут щось із того пристрою",
             "Prima mostra qui qualcosa da quel dispositivo una volta")
    }

    public static func nobody(_ l: String = NoPictureWords.language()) -> String {
        pick(l, "No devices found yet: open Luch on the other one", "Устройств пока не найдено: откройте Luch на другом",
             "Пристроїв поки не знайдено: відкрийте Luch на іншому",
             "Ancora nessun dispositivo: apri Luch sull'altro")
    }

    public static func title(_ name: String, _ l: String = NoPictureWords.language()) -> String {
        pick(l, "Screen of \(name)", "Экран: \(name)", "Екран: \(name)", "Schermo di \(name)")
    }

    public static func cancel(_ l: String = NoPictureWords.language()) -> String {
        pick(l, "Cancel", "Отмена", "Скасувати", "Annulla")
    }

    public static func close(_ l: String = NoPictureWords.language()) -> String {
        pick(l, "Close", "Закрыть", "Закрити", "Chiudi")
    }

    /// A wait: seconds under a minute, else minutes rounded up.
    static func wait(_ s: Int, _ l: String) -> String {
        s < 60 ? "\(max(1, s)) " + pick(l, "s", "с", "с", "s") : "\((s + 59) / 60) " + pick(l, "min", "мин", "хв", "min")
    }

    /// Where the request to the device `n` stands.
    public static func text(_ state: ScreenAsker.State, _ n: String,
                            _ l: String = NoPictureWords.language()) -> String {
        switch state {
        case .connecting: return pick(l, "Asking \(n)…", "Спрашиваем \(n)…", "Питаємо \(n)…", "Richiesta a \(n)…")
        case .asking:
            return pick(l, "Waiting for the answer on \(n).", "Ждём ответа на \(n).", "Чекаємо на відповідь на \(n).",
                        "In attesa della risposta su \(n).")
        case .starting:
            return pick(l, "\(n) said yes and is starting to show its screen…", "\(n) согласился и начинает показ…",
                        "\(n) погодився і починає показ…", "\(n) ha accettato e sta iniziando a mostrare lo schermo…")
        case .showing:
            return pick(l, "\(n) shows its screen here.", "\(n) показывает здесь свой экран.",
                        "\(n) показує тут свій екран.", "\(n) mostra qui il suo schermo.")
        case .notStarted:
            return pick(l, "\(n) said yes, but its screen did not come. Try again, or start it on \(n).",
                        "\(n) согласился, но экран не пришёл. Попробуйте ещё раз или начните показ на \(n).",
                        "\(n) погодився, але екран не прийшов. Спробуйте ще раз або почніть показ на \(n).",
                        "\(n) ha accettato, ma lo schermo non è arrivato. Riprova o avvialo da \(n).")
        case .failed:
            return pick(l, "Could not reach \(n).", "Не удалось связаться с \(n).", "Не вдалося зв’язатися з \(n).",
                        "Impossibile raggiungere \(n).")
        case let .no(reason, retryS, detail): return no(reason, retryS, detail, n, l)
        }
    }

    private static func no(_ reason: String, _ retryS: Int?, _ detail: String, _ n: String, _ l: String) -> String {
        let again = retryS.flatMap { $0 > 0 ? wait($0, l) : nil }.map {
            " " + pick(l, "Try again in \($0).", "Попробуйте через \($0).", "Спробуйте за \($0).", "Riprova tra \($0).")
        }
        switch reason {
        case "denied":
            guard let again else { return pick(l, "\(n) said no.", "\(n) отказал.", "\(n) відмовив.", "\(n) ha rifiutato.") }
            return pick(l, "\(n) said no too often lately.", "\(n) слишком часто отказывал.",
                        "\(n) надто часто відмовляв.", "\(n) ha rifiutato troppe volte di recente.") + again
        case "never":
            return pick(l, "\(n) is set never to show its screen on this Mac.",
                        "На \(n) выбрано никогда не показывать экран этому Mac.",
                        "На \(n) вибрано ніколи не показувати екран цьому Mac.",
                        "Su \(n) è impostato di non mostrare mai lo schermo su questo Mac.")
        case "not_paired":
            return pick(l, "This Mac is not paired with \(n) yet. Show something here from \(n) once, then ask again.",
                        "Этот Mac ещё не сопряжён с \(n). Покажите здесь что-нибудь с \(n) один раз и спросите снова.",
                        "Цей Mac ще не спарений з \(n). Покажіть тут щось з \(n) один раз і спитайте знову.",
                        "Questo Mac non è ancora abbinato a \(n). Mostra qui qualcosa da \(n) una volta, poi chiedi di nuovo.")
        case "busy":
            return pick(l, "\(n) is answering another request.", "\(n) отвечает на другой запрос.",
                        "\(n) відповідає на інший запит.", "\(n) sta rispondendo a un'altra richiesta.") + (again ?? "")
        case "timeout":
            return pick(l, "Nobody answered on \(n).", "На \(n) никто не ответил.", "На \(n) ніхто не відповів.",
                        "Nessuno ha risposto su \(n).")
        case "dismissed":
            return pick(l, "The question was closed on \(n).", "Вопрос на \(n) закрыли без ответа.",
                        "Питання на \(n) закрили без відповіді.", "La domanda su \(n) è stata chiusa senza risposta.")
        case _ where reason != "unavailable" && !detail.isEmpty:
            return detail  // a reason newer than this Mac: in the sender's own words
        default:
            return pick(l, "\(n) cannot show its screen now.", "\(n) сейчас не может показать экран.",
                        "\(n) зараз не може показати екран.", "\(n) ora non può mostrare lo schermo.") + (again ?? "")
        }
    }
}
