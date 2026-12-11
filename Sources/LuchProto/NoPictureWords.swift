// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// What the receiver's screen says when sound comes and no picture (PROTOCOL.md 4), and what the sender tells its
/// person when the one shared window goes off the screen: luch-android's strings (no_picture_*, cast_app_hidden) in
/// its languages, picked by the person's preferred languages, English otherwise; the receiver here is a Mac's window, so
/// "this TV" is "this screen". The Mac app has no localized resources of its own, so these few words live here.
public enum NoPictureWords {
    /// The languages these words are in.
    public static let languages = ["en", "ru", "uk", "it"]

    /// The first of the person's preferred languages these words are in; English when none.
    public static func language(_ preferred: [String] = Locale.preferredLanguages) -> String {
        for p in preferred {
            let code = String(p.prefix { $0 != "-" && $0 != "_" }).lowercased()
            if languages.contains(code) { return code }
        }
        return "en"
    }

    /// The words over the receiver's picture for `why`, `sender` named.
    public static func text(_ why: NoPicture.Why, sender: String, language: String = language()) -> String {
        let s = sender
        switch (why, language) {
        case (.appHidden, "ru"): return "\(s) показывает одно приложение, а его нет на экране. Откройте его там, чтобы увидеть здесь."
        case (.appHidden, "uk"): return "\(s) показує один застосунок, а його немає на екрані. Відкрийте його там, щоб побачити тут."
        case (.appHidden, "it"): return "\(s) condivide una sola app, e quell'app non è sul suo schermo. Aprila lì per vederla qui."
        case (.appHidden, _): return "\(s) shares one app, and that app is not on its screen. Open it there to see it here."
        case (.screenOff, "ru"): return "Экран \(s) выключен. Включите его, чтобы увидеть здесь."
        case (.screenOff, "uk"): return "Екран \(s) вимкнено. Увімкніть його, щоб побачити тут."
        case (.screenOff, "it"): return "Lo schermo di \(s) è spento. Accendilo per vederlo qui."
        case (.screenOff, _): return "The screen of \(s) is off. Turn it on to see it here."
        case (.notMade, "ru"): return "Звук от \(s) идёт, но изображение там не создаётся. Остановите показ там и начните снова."
        case (.notMade, "uk"): return "Звук від \(s) іде, але зображення там не створюється. Зупиніть показ там і почніть знову."
        case (.notMade, "it"): return "Arriva l'audio da \(s), ma l'immagine non viene creata. Ferma la trasmissione lì e riavviala."
        case (.notMade, _): return "Sound comes from \(s), but it makes no picture. Stop the show there and start it again."
        case (.notArriving, "ru"):
            return "Звук от \(s) идёт, а изображение до этого экрана не доходит: его теряет сеть. Попробуйте другую Wi-Fi или поставьте их ближе."
        case (.notArriving, "uk"):
            return "Звук від \(s) іде, а зображення до цього екрана не доходить: його губить мережа. Спробуйте іншу Wi-Fi або поставте їх ближче."
        case (.notArriving, "it"):
            return "Arriva l'audio da \(s), ma la sua immagine non raggiunge questo schermo: la rete la perde. Prova un'altra Wi-Fi o avvicina i due dispositivi."
        case (.notArriving, _):
            return "Sound comes from \(s), but its picture does not reach this screen. The network drops it: try another Wi-Fi, or bring the two closer."
        case (.unknown, "ru"): return "Звук от \(s) идёт, изображения пока нет. Если оно не появится, остановите показ там и начните снова."
        case (.unknown, "uk"): return "Звук від \(s) іде, зображення поки немає. Якщо воно не з’явиться, зупиніть показ там і почніть знову."
        case (.unknown, "it"): return "Arriva l'audio da \(s), ma ancora nessuna immagine. Se non arriva, ferma la trasmissione lì e riavviala."
        case (.unknown, _): return "Sound comes from \(s), but no picture yet. If it does not come, stop the show there and start it again."
        }
    }

    /// The sender's notice: the one window shared on `tv` is off this Mac's screen, the TV gets the sound alone.
    public static func appHidden(tv: String, language: String = language()) -> String {
        switch language {
        case "ru": return "На «\(tv)» показывается одно окно, а сейчас его нет на экране: ТВ получает только звук. Верните это окно на экран или в следующий раз выберите весь экран."
        case "uk": return "На «\(tv)» показується одне вікно, а зараз його немає на екрані: ТБ отримує лише звук. Поверніть це вікно на екран або наступного разу виберіть увесь екран."
        case "it": return "Su “\(tv)” viene mostrata una sola finestra, che ora non è su questo schermo: la TV riceve solo l'audio. Riporta quella finestra sullo schermo, o la prossima volta condividi tutto lo schermo."
        default: return "Only one window is shown on “\(tv)”, and it is not on this screen now: the TV gets its sound alone. Bring that window back, or share the whole screen next time."
        }
    }
}
