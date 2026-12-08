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
            .navigationTitle("Настройки")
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

    private var codecCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("КОДЕКИ")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(LuchStyle.secondaryText)

            Picker("Видео", selection: $video) {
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

            Text("Auto — порядок, который даёт железо. Выбор уходит приёмнику в welcome и меняет предпочтение отправителя.")
                .font(.caption)
                .foregroundStyle(LuchStyle.secondaryText)
        }
        .padding(16)
        .glassSurface(cornerRadius: 20)
    }

    private var galleryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Видео на ТВ, когда Luch в фоне", isOn: $keepsVideo)
                .onChange(of: keepsVideo) { _, new in BackgroundKeeper.keepsVideo = new }
                .font(.subheadline)
            Text("Телевизор берёт видео с телефона всё время, пока его показывает. Чтобы iOS не остановила Luch, когда вы "
                 + "переключаетесь на другое приложение или блокируете экран, Luch держит беззвучный звуковой сеанс.")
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
                Label("Забыть телевизоры", systemImage: "lock.open")
            }
            .font(.subheadline)
            .confirmationDialog("Забыть все сопряжённые телевизоры?", isPresented: $confirmForget,
                                titleVisibility: .visible) {
                Button("Забыть", role: .destructive) {
                    tvs?.forgetPairings()
                    forgot = true
                }
            }
            Text(forgot
                ? "Забыто. Телевизор покажет новый код при следующем показе; повтор экрана забудет свои сопряжения, "
                    + "когда начнётся."
                : "Нужно, если Luch на телевизоре переустановили или сбросили и телефон больше к нему не подключается. "
                    + "Каждый телевизор попросит код снова.")
                .font(.caption)
                .foregroundStyle(LuchStyle.secondaryText)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(cornerRadius: 20)
    }

    private var infoCard: some View {
        VStack(spacing: 0) {
            row("Устройство", value: UIDevice.current.name)
            Rectangle()
                .fill(LuchStyle.separator)
                .frame(height: 0.5)
            row("Версия", value: version)
        }
        .padding(.horizontal, 16)
        .glassSurface(cornerRadius: 20)
    }

    private var hintCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Как начать")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(LuchStyle.secondaryText)
            Text(
                "Откройте Luch на компьютере и выберите это устройство — картинка появится здесь. "
                    + "Компьютер и приёмник должны быть в одной сети."
            )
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
