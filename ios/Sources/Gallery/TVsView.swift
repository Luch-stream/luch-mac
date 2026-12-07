// Choosing the TV: a list of the ones nearby (the TVs tab, and a sheet when the gallery needs one), a menu in the
// gallery's toolbar like AirPlay's, and the pairing code a TV asks for the first time (PROTOCOL.md 3a).
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchNet
import LuchWays
import SwiftUI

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
                        Text("Ищем телевизоры в этой сети…")
                            .foregroundStyle(LuchStyle.secondaryText)
                    }
                }
                ForEach(tvs.list, id: \.id) { r in
                    TVRow(receiver: r, chosen: tvs.chosenID == r.id, paired: Connector.shared.isPaired(r.id)) {
                        tvs.choose(r)
                    }
                }
            } header: {
                Text("Рядом")
            } footer: {
                Text("Нужен Luch на телевизоре, проекторе или компьютере в той же сети.")
            }

            if let r = tvs.chosen {
                Section {
                    Button {
                        BroadcastStarter.present(target: SendTarget(id: r.id, name: r.name, host: r.address,
                                                                    port: r.port, model: r.model))
                    } label: {
                        Label("Повтор экрана", systemImage: "rectangle.on.rectangle")
                    }
                    if remote.isShowing {
                        Button { remote.presented = true } label: {
                            Label("Пульт показа", systemImage: "appletvremote.gen4")
                        }
                        Button(role: .destructive) { remote.stop() } label: {
                            Label("Остановить показ", systemImage: "stop.fill")
                        }
                    }
                } header: {
                    Text("Показать на «\(r.name)»")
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
        .navigationTitle("Телевизоры")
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
                    if let icon = Ways.image(Way.luch.icon, size: 24) {
                        Image(uiImage: icon)
                    } else {
                        Image(systemName: "tv").font(.title3)
                    }
                }
                .foregroundStyle(LuchStyle.accent)
                .frame(width: 30)
                .accessibilityLabel(Ways.name(.luch, .ru))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(receiver.name)
                            .foregroundStyle(LuchStyle.primaryText)
                            .lineLimit(1)
                        ForEach(Ways.badges(.luch), id: \.self) { badge in
                            if let image = Ways.image(badge.icon, size: 12) {
                                Image(uiImage: image)
                                    .foregroundStyle(LuchStyle.secondaryText)
                                    .accessibilityLabel(Ways.badgeName(badge, .ru))
                            }
                        }
                    }
                    Text(Ways.line(.luch, .ru))
                        .font(.caption)
                        .foregroundStyle(LuchStyle.secondaryText)
                        .lineLimit(2)
                    Text(paired ? "Сопряжён · \(receiver.address)" : receiver.address)
                        .font(.caption2)
                        .foregroundStyle(LuchStyle.secondaryText)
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
}

/// The gallery's toolbar button: which TV, and the others to switch to.
struct TVMenu: View {
    let tvs: TVs

    var body: some View {
        Menu {
            if tvs.list.isEmpty { Text("Телевизоры не найдены") }
            ForEach(tvs.list, id: \.id) { r in
                Button { tvs.choose(r) } label: {
                    if tvs.chosenID == r.id { Label(r.name, systemImage: "checkmark") } else { Text(r.name) }
                }
            }
        } label: {
            // The TV's name, not an icon alone: which one the photos go to, and that it is a choice.
            HStack(spacing: 4) {
                Image(systemName: "tv")
                Text(tvs.chosen?.name ?? "Выбрать ТВ").lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel("Телевизор: \(tvs.chosen?.name ?? "не выбран")")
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
                        Text("Ищем телевизоры в этой сети…").foregroundStyle(LuchStyle.secondaryText)
                    }
                }
                ForEach(tvs.list, id: \.id) { r in
                    TVRow(receiver: r, chosen: tvs.chosenID == r.id, paired: Connector.shared.isPaired(r.id)) {
                        tvs.choose(r)
                        chosen()
                    }
                }
            }
            .navigationTitle("Куда показать")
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
                    Text("Разрешите подключение на «\(tvs.pairing?.name ?? "")»")
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    ProgressView()
                case "failed":
                    Text(tvs.pairing?.reason ?? "Не получилось")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(LuchStyle.secondaryText)
                    Button("Попробовать снова") {
                        tvs.pairing = nil
                        done()
                    }
                    .buttonStyle(.borderedProminent)
                default:
                    Text("Введите код с экрана «\(tvs.pairing?.name ?? "")»")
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
                    Text("Код нужен один раз: дальше телефон и телевизор узнают друг друга и шифруют всё, что идёт между ними.")
                        .font(.footnote)
                        .foregroundStyle(LuchStyle.secondaryText)
                        .multilineTextAlignment(.center)
                }
                Button("Отмена", role: .cancel) { tvs.pairing = nil }
            }
            .padding(24)
            .frame(maxWidth: 420)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(20)
            .onAppear { focused = true }
        }
    }
}
