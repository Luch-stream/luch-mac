// Minimal settings: which device this is and what it runs. Nothing here changes the protocol.
// The sheet follows the same dark palette as every other screen.
// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    /// A tab of its own (MainView), not a sheet: no Done button.
    var inTab = false
    /// The TVs this phone paired with (the gallery's and the screen broadcast's): Forget TVs. Nil: no such card.
    var tvs: TVs?
    @State private var keepsVideo = BackgroundKeeper.keepsVideo
    @State private var confirmForget = false
    @State private var forgot = false

    var body: some View {
        NavigationStack {
            ZStack {
                LuchStyle.background.ignoresSafeArea()

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                    codecCard
                    galleryCard
                    if tvs != nil { pairingsCard }
                    infoCard
                    hintCard
                    Spacer(minLength: 0)
                    if !inTab {
                    HStack {
                        Spacer()
                        PrimaryActionButton(title: "Готово", systemImage: "checkmark") {
                            dismiss()
                        }
                        Spacer()
                    }
                    }
                    }
                    .padding(20)
                }
            }
            .navigationTitle(tr("Настройки", uk: "Налаштування"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(LuchStyle.background, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .presentationBackground(LuchStyle.background)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(28)
    }

    @State private var video = CodecSettings.video
    @State private var audio = CodecSettings.audio
    @State private var divisor = CodecSettings.streamDivisor

    private var codecCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("КОДЕКИ")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(LuchStyle.secondaryText)

            Picker(tr("Видео", uk: "Відео"), selection: $video) {
                ForEach(VideoPreference.available) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: video) { _, new in CodecSettings.video = new }

            Picker("Звук", selection: $audio) {
                ForEach(AudioPreference.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: audio) { _, new in CodecSettings.audio = new }

            Picker(tr("Делитель потока", uk: "Дільник потоку"), selection: $divisor) {
                Text("auto").tag(0)
                Text("1").tag(1)
                Text("1/2").tag(2)
                Text("1/4").tag(4)
            }
            .pickerStyle(.segmented)
            .onChange(of: divisor) { _, new in
                CodecSettings.streamDivisor = new
                tvs?.refreshBroadcastTarget()
            }

            Text(tr("Auto — порядок, который даёт железо. Выбор уходит приёмнику в welcome и меняет предпочтение отправителя.",
                    uk: "Auto — порядок, який задає залізо пристрою. Вибір передається приймачу у welcome і змінює пріоритет відправника."))
                .font(.caption)
                .foregroundStyle(LuchStyle.secondaryText)
            Text(tr("База — частота дисплея. auto: при нехватке памяти current/2, затем current/4. 1 — каждый кадр, 1/2 — каждый второй, 1/4 — каждый четвёртый.",
                    uk: "База — частота дисплея. auto: при нестачі пам'яті current/2, потім current/4. 1 — кожен кадр, 1/2 — кожен другий, 1/4 — кожен четвертий."))
                .font(.caption)
                .foregroundStyle(LuchStyle.secondaryText)
        }
        .padding(16)
        .glassSurface(cornerRadius: 20)
    }

    private var galleryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(tr("Видео на ТВ, когда Луч в фоне", uk: "Відео на ТБ, коли Luch у фоні"), isOn: $keepsVideo)
                .onChange(of: keepsVideo) { _, new in BackgroundKeeper.keepsVideo = new }
                .font(.subheadline)
            Text(tr("Телевизор берёт видео с телефона всё время, пока его показывает. Чтобы iOS не остановила Луч, когда вы "
                    + "переключаетесь на другое приложение или блокируете экран, Луч держит беззвучный звуковой сеанс.",
                    uk: "Телевізор бере відео з телефона весь час, поки його показує. Щоб iOS не зупинила Luch, коли ви "
                    + "переходите в інший застосунок або блокуєте екран, Luch тримає беззвучний аудіосеанс."))
                .font(.caption)
                .foregroundStyle(LuchStyle.secondaryText)
        }
        .padding(16)
        .glassSurface(cornerRadius: 20)
    }

    /// A TV whose Luch was reinstalled or reset shows another key, and the phone refuses it until it forgets the
    /// old one; the broadcast extension keeps pins of its own, and hears this over its line at its next start.
    private var pairingsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(role: .destructive) {
                confirmForget = true
            } label: {
                Label(tr("Забыть телевизоры", uk: "Забути телевізори"), systemImage: "lock.open")
            }
            .font(.subheadline)
            .confirmationDialog(tr("Забыть все сопряжённые телевизоры?", uk: "Забути всі сполучені телевізори?"),
                                isPresented: $confirmForget,
                                titleVisibility: .visible) {
                Button(tr("Забыть", uk: "Забути"), role: .destructive) {
                    tvs?.forgetPairings()
                    forgot = true
                }
            }
            Text(forgot
                ? tr("Забыто. Телевизор покажет новый код при следующем показе; повтор экрана забудет свои сопряжения, "
                        + "когда начнётся.",
                     uk: "Забуто. Під час наступного показу телевізор покаже новий код; дублювання екрана забуде свої "
                        + "сполучення, коли почнеться.")
                : tr("Нужно, если Луч на телевизоре переустановили или сбросили и телефон больше к нему не подключается. "
                        + "Каждый телевизор попросит код снова.",
                     uk: "Потрібно, якщо Luch на телевізорі перевстановили або скинули і телефон більше не підключається "
                        + "до нього. Кожен телевізор знову попросить код."))
                .font(.caption)
                .foregroundStyle(LuchStyle.secondaryText)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(cornerRadius: 20)
    }

    private var infoCard: some View {
        VStack(spacing: 0) {
            row(tr("Устройство", uk: "Пристрій"), value: UIDevice.current.name)
            Rectangle()
                .fill(LuchStyle.separator)
                .frame(height: 0.5)
            row(tr("Версия", uk: "Версія"), value: version)
        }
        .padding(.horizontal, 16)
        .glassSurface(cornerRadius: 20)
    }

    private var hintCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("Как начать", uk: "Як почати"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(LuchStyle.secondaryText)
            Text(tr(
                "Откройте Луч на компьютере и выберите это устройство — картинка появится здесь. "
                    + "Компьютер и приёмник должны быть в одной сети.",
                uk: "Відкрийте Luch на комп’ютері та виберіть цей пристрій — картинка з’явиться тут. "
                    + "Комп’ютер і приймач мають бути в одній мережі."))
            .font(.footnote)
            .foregroundStyle(LuchStyle.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(cornerRadius: 20)
    }

    private func row(_ title: String, value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .foregroundStyle(LuchStyle.primaryText)
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(LuchStyle.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .minimumScaleFactor(0.8)
        }
        .font(.subheadline)
        .padding(.vertical, 14)
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0.1"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }
}
