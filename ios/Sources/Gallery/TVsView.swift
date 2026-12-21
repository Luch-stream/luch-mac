// Choosing the TV: a list of the ones nearby (the TVs tab, and a sheet when the gallery needs one), a menu in the
// gallery's toolbar like AirPlay's, and the pairing code a TV asks for the first time (PROTOCOL.md 3a).
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchNet
import LuchWays
import SwiftUI
import UIKit

/// The TVs tab: where photos, videos and the mirrored screen go.
struct TVsView: View {
    let tvs: TVs
    let remote: GalleryRemote

    var body: some View {
        List {
            Section {
                if tvs.list.isEmpty {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(tr("Ищем телевизоры в этой сети…", uk: "Шукаю телевізори в цій мережі…"))
                            .foregroundStyle(LuchStyle.secondaryText)
                    }
                }
                ForEach(tvs.list, id: \.id) { r in
                    TVRow(receiver: r, chosen: tvs.chosenID == r.id, paired: Connector.shared.isPaired(r.id)) {
                        tvs.choose(r)
                    }
                }
            } header: {
                Text(tr("Рядом", uk: "Поруч"))
            } footer: {
                Text(tr("Нужен Луч на телевизоре, проекторе или компьютере в той же сети.",
                        uk: "Потрібен Luch на телевізорі, проєкторі або комп’ютері в тій самій мережі."))
            }

            Section {
                if let url = tvs.web.url {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(url)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                        Button {
                            UIPasteboard.general.string = url
                        } label: {
                            Label(tr("Скопировать адрес", uk: "Скопіювати адресу"), systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                    }
                } else {
                    Text(tvs.web.failed ?? tr("Нужна сеть Wi‑Fi, чтобы у страницы появился адрес.",
                                               uk: "Потрібна мережа Wi‑Fi, щоб у сторінки з’явилася адреса."))
                        .foregroundStyle(LuchStyle.secondaryText)
                }
                if !tvs.web.allowed.isEmpty {
                    ForEach(tvs.web.allowed) { b in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(b.name)
                                    .foregroundStyle(LuchStyle.primaryText)
                                Text(b.address)
                                    .font(.caption2)
                                    .foregroundStyle(LuchStyle.secondaryText)
                            }
                            Spacer()
                            Button(tr("Забыть", uk: "Забути")) { tvs.web.forget(b.id) }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            } header: {
                Text(tr("Браузер на телевизоре", uk: "Браузер на телевізорі"))
            } footer: {
                Text(tr("Откройте этот адрес в браузере на телевизоре и примите предупреждение о сертификате. "
                        + "На странице нажмите «Смотреть» — появится код, разрешите его здесь. Вводить код в браузере "
                        + "не нужно. Затем выберите «Браузер ТВ» в списке и нажмите «Повтор экрана».",
                        uk: "Відкрийте цю адресу в браузері на телевізорі та прийміть попередження про сертифікат. "
                        + "На сторінці натисніть «Дивитися» — з’явиться код, дозвольте його тут. Вводити код у браузері "
                        + "не потрібно. Потім виберіть «Браузер ТБ» у списку й натисніть «Дублювання екрана»."))
            }

            if let r = tvs.chosen {
                Section {
                    #if targetEnvironment(simulator)
                    systemBroadcastRow
                    #else
                    if #available(iOS 27.0, *) {
                        if tvs.mirroring {
                            Button(role: .destructive) { tvs.stopScreenMirror() } label: {
                                Label(tr("Остановить повтор", uk: "Зупинити дублювання"), systemImage: "stop.fill")
                            }
                        } else {
                            Button { tvs.startScreenMirror() } label: {
                                Label(tr("Повтор экрана", uk: "Дублювання екрана"),
                                      systemImage: "rectangle.on.rectangle")
                            }
                        }
                    } else {
                        systemBroadcastRow
                    }
                    #endif
                    if remote.isShowing {
                        Button { remote.presented = true } label: {
                            Label(tr("Пульт показа", uk: "Пульт показу"), systemImage: "appletvremote.gen4")
                        }
                        Button(role: .destructive) { remote.stop() } label: {
                            Label(tr("Остановить показ", uk: "Зупинити показ"), systemImage: "stop.fill")
                        }
                    }
                } header: {
                    Text(tr("Показать на «\(r.name)»", uk: "Показати на «\(r.name)»"))
                } footer: {
                    // What the broadcast extension says (connecting, Allow on the TV, showing), and why it ended.
                    if !tvs.broadcastStatus.isEmpty {
                        Text(tvs.broadcastStatus)
                            .foregroundStyle(tvs.broadcastFailed ? Color.red : LuchStyle.accent)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(LuchStyle.background)
        .navigationTitle(tr("Телевизоры", uk: "Телевізори"))
    }

    private var systemBroadcastRow: some View {
        HStack(spacing: 12) {
            SystemBroadcastPicker(preferredExtension: "dev.luch.ios.broadcast")
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("Повтор экрана", uk: "Дублювання екрана"))
                    .foregroundStyle(LuchStyle.primaryText)
                Text(tr("Нажмите круглую кнопку записи, чтобы начать трансляцию",
                        uk: "Натисніть круглу кнопку запису, щоб почати трансляцію"))
                    .font(.caption)
                    .foregroundStyle(LuchStyle.secondaryText)
            }
        }
    }
}

struct TVRow: View {
    let receiver: Receiver
    let chosen: Bool
    let paired: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 14) {
                // The way it is reached (Luch, the only one this app speaks), in the icon every Luch app uses.
                Group {
                    if let icon = Ways.image(way.icon, size: 24) {
                        Image(uiImage: icon)
                    } else {
                        Image(systemName: "tv").font(.title3)
                    }
                }
                .foregroundStyle(LuchStyle.accent)
                .frame(width: 30)
                .accessibilityLabel(Ways.name(way, .app))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(receiver.name)
                            .foregroundStyle(LuchStyle.primaryText)
                            .lineLimit(1)
                        ForEach(Ways.badges(way, can: way == .luch ? ["mirror", "audio"] : nil), id: \.self) { badge in
                            if let image = Ways.image(badge.icon, size: 12) {
                                Image(uiImage: image)
                                    .foregroundStyle(LuchStyle.secondaryText)
                                    .accessibilityLabel(Ways.badgeName(badge, .app))
                            }
                        }
                    }
                    Text(Ways.line(way, can: way == .luch ? ["mirror", "audio"] : nil, .app))
                        .font(.caption)
                        .foregroundStyle(LuchStyle.secondaryText)
                        .lineLimit(2)
                    if way != .browser {
                        Text(paired ? tr("Сопряжён · \(receiver.address)", uk: "Сполучено · \(receiver.address)")
                             : receiver.address)
                            .font(.caption2)
                            .foregroundStyle(LuchStyle.secondaryText)
                    }
                }
                Spacer()
                if chosen {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(LuchStyle.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// A Luch receiver is the Luch way; a browser on the TV is the browser way.
    private var way: Way {
        Way.of(kind: receiver.service, id: receiver.id) ?? .luch
    }
}

/// The gallery's toolbar button: which TV, and the others to switch to.
struct TVMenu: View {
    let tvs: TVs

    var body: some View {
        Menu {
            if tvs.list.isEmpty { Text(tr("Телевизоры не найдены", uk: "Телевізорів не знайдено")) }
            ForEach(tvs.list, id: \.id) { r in
                Button { tvs.choose(r) } label: {
                    if tvs.chosenID == r.id { Label(r.name, systemImage: "checkmark") } else { Text(r.name) }
                }
            }
        } label: {
            // The TV's name, not an icon alone: which one the photos go to, and that it is a choice.
            HStack(spacing: 4) {
                Image(systemName: "tv")
                Text(tvs.chosen?.name ?? tr("Выбрать ТВ", uk: "Вибрати ТБ")).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel(tr("Телевизор: \(tvs.chosen?.name ?? "не выбран")", uk: "Телевізор: \(tvs.chosen?.name ?? "не вибрано")"))
    }
}

/// A sheet when the gallery needs a TV and none is chosen.
struct TVPicker: View {
    let tvs: TVs
    let chosen: () -> Void

    var body: some View {
        NavigationStack {
            List {
                if tvs.list.isEmpty {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(tr("Ищем телевизоры в этой сети…", uk: "Шукаю телевізори в цій мережі…"))
                            .foregroundStyle(LuchStyle.secondaryText)
                    }
                }
                ForEach(tvs.list, id: \.id) { r in
                    TVRow(receiver: r, chosen: tvs.chosenID == r.id, paired: Connector.shared.isPaired(r.id)) {
                        tvs.choose(r)
                        chosen()
                    }
                }
            }
            .navigationTitle(tr("Куда показать", uk: "Куди показати"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
    }
}

/// The code the TV shows, typed here the first time this phone shows something on it: a card over a dimmed app, in
/// PairingWindow's window above everything.
struct PairCodeCard: View {
    let tvs: TVs
    let done: () -> Void
    @State private var code = ""
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 20) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 44))
                    .foregroundStyle(LuchStyle.accent)
                switch tvs.pairing?.step {
                case "allow":
                    Text(tr("Разрешите подключение на «\(tvs.pairing?.name ?? "")»", uk: "Дозвольте підключення на «\(tvs.pairing?.name ?? "")»"))
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    ProgressView()
                case "failed":
                    Text(tvs.pairing?.reason ?? tr("Не получилось", uk: "Не вдалося"))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(LuchStyle.secondaryText)
                    Button(tr("Попробовать снова", uk: "Спробувати знову")) {
                        tvs.pairing = nil
                        done()
                    }
                    .buttonStyle(.borderedProminent)
                default:
                    Text(tr("Введите код с экрана «\(tvs.pairing?.name ?? "")»", uk: "Введіть код з екрана «\(tvs.pairing?.name ?? "")»"))
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    TextField("000000", text: $code)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .font(.system(size: 34, weight: .semibold, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .focused($focused)
                        .onChange(of: code) { _, new in
                            code = String(new.filter(\.isNumber).prefix(6))
                            if code.count == 6 { Task { await tvs.pair(code: code); if tvs.pairing == nil { done() } } }
                        }
                    Text(tr("Код нужен один раз: дальше телефон и телевизор узнают друг друга и шифруют всё, что идёт между ними.",
                            uk: "Код потрібен лише раз: далі телефон і телевізор впізнають одне одного та шифрують усе, що передається між ними."))
                        .font(.footnote)
                        .foregroundStyle(LuchStyle.secondaryText)
                        .multilineTextAlignment(.center)
                }
                Button(tr("Отмена", uk: "Скасувати"), role: .cancel) { tvs.pairing = nil }
            }
            .padding(24)
            .frame(maxWidth: 420)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(20)
            .onAppear { focused = true }
        }
    }
}
