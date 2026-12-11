// The remote of what the phone shows on the TV, full screen: swipe the pages and the TV turns with them (and they
// turn when the TV's remote does); a video gets its controls: play and pause, a scrubber, ±10 s, speed, the sound
// track and subtitles, all as media_cmd to the TV, which owns the playback. The photo up zooms on both (ZoomablePhoto),
// and the pages stay put while it is zoomed.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchGallery
import LuchProto
import Photos
import SwiftUI

struct ControllerView: View {
    @Bindable var remote: GalleryRemote
    @State private var page: Int?
    @State private var scrubbing: Double?
    /// The photo up is zoomed in: a drag moves within it, not to the next page.
    @State private var zoomed = false
    @Environment(\.displayScale) private var scale
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                pager(geo.size)
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    bottom
                        .frame(maxWidth: 720)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(false)
        .onAppear { page = remote.position }
        .onChange(of: remote.position) { _, p in
            // The TV turned (its remote, the slideshow): the pages follow.
            if page != p { withAnimation(.snappy) { page = p } }
            zoomed = false
        }
    }

    // MARK: - pages

    private func pager(_ size: CGSize) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(remote.assets.indices, id: \.self) { i in
                    pageView(remote.assets[i], size: size)
                        .containerRelativeFrame(.horizontal)
                        .id(i)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollDisabled(zoomed)
        .scrollIndicators(.hidden)
        .scrollPosition(id: $page)
        .onScrollPhaseChange { _, phase in
            remote.dragging = phase != .idle
            if phase == .idle, let page, page != remote.position { remote.turn(to: page) }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func pageView(_ a: PHAsset, size: CGSize) -> some View {
        if let step = remote.show.step, !step.video, remote.upOnTV?.localIdentifier == a.localIdentifier,
           remote.show.zoomWorks {
            ZoomablePhoto(asset: a, size: size, index: step.index, tvView: remote.show.view,
                          tvZooms: remote.show.tvZooms, onChange: { remote.zoom($0) }, zoomed: $zoomed)
                .id("zoom-\(a.localIdentifier)-\(step.positions.first ?? 0)")
        } else {
            plainPage(a, size: size)
        }
    }

    private func plainPage(_ a: PHAsset, size: CGSize) -> some View {
        AssetImage(asset: a, size: CGSize(width: size.width * scale, height: size.height * scale),
                   contentMode: .aspectFit)
            .frame(width: size.width, height: size.height)
            .overlay {
                if a.mediaType == .video && remote.upOnTV?.localIdentifier != a.localIdentifier {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(.white.opacity(0.85))
                        .shadow(radius: 8)
                }
            }
            .accessibilityLabel(a.mediaType == .video ? tr("Видео", uk: "Відео") : "Фото")
    }

    // MARK: - bars

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { remote.presented = false } label: {
                Image(systemName: "chevron.down")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(tr("Свернуть", uk: "Згорнути"))
            VStack(spacing: 2) {
                Label(remote.tvs.chosen?.name ?? tr("Телевизор", uk: "Телевізор"), systemImage: "tv")
                    .font(.subheadline.weight(.semibold))
                Text(status)
                    .font(.caption)
                    .foregroundStyle(LuchStyle.secondaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            Button { remote.stop() } label: {
                Image(systemName: "stop.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(tr("Остановить показ", uk: "Зупинити показ"))
        }
        .foregroundStyle(LuchStyle.primaryText)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .glassSurface(cornerRadius: 26)
        .padding(.horizontal, 12)
        .frame(maxWidth: 720)
    }

    private var status: String {
        if let p = remote.problem { return p }
        if let p = remote.preparingCurrent {
            let pct = Int((p.fraction * 100).rounded())
            switch p.stage {
            case .download: return tr("Загрузка из iCloud · \(pct)%", uk: "Завантаження з iCloud · \(pct)%")
            case .convert: return tr("Готовим JPEG…", uk: "Готую JPEG…")
            case .export: return tr("Перекодирование · \(pct)%", uk: "Перекодування · \(pct)%")
            case .send: return tr("Передаём на ТВ · \(pct)%", uk: "Передаю на ТБ · \(pct)%")
            }
        }
        if remote.tvs.connecting { return tr("Подключение…", uk: "Підключаю…") }
        if remote.busy && !remote.isShowing { return tr("Отправляем…", uk: "Надсилаю…") }
        if let f = remote.form { return f.text }
        return remote.isShowing ? tr("Показывается", uk: "Показується") : ""
    }

    @ViewBuilder
    private var bottom: some View {
        VStack(spacing: 12) {
            if let p = remote.preparingCurrent {
                ProgressView(value: p.fraction)
                    .tint(LuchStyle.accent)
            }
            if remote.show.step?.video == true && remote.upOnTV?.localIdentifier == remote.current?.localIdentifier {
                videoControls
            } else {
                photoControls
            }
        }
        .padding(16)
        .glassSurface(cornerRadius: 26)
    }

    private var photoControls: some View {
        HStack(spacing: 20) {
            Button { remote.previous() } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                .disabled(remote.position == 0)
                .accessibilityLabel(tr("Предыдущее", uk: "Попереднє"))
            Spacer()
            Text(tr("\(remote.position + 1) из \(remote.assets.count)", uk: "\(remote.position + 1) з \(remote.assets.count)")
                 + zoomText)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(LuchStyle.secondaryText)
            Spacer()
            Menu {
                Button { remote.toggleSlideshow() } label: {
                    Label(remote.slideshow == nil ? "Слайд-шоу" : tr("Остановить слайд-шоу", uk: "Зупинити слайд-шоу"),
                          systemImage: remote.slideshow == nil ? "play" : "stop")
                }
                Picker(tr("Каждые", uk: "Кожні"), selection: Binding(
                    get: { remote.slideshow?.interval ?? 5 },
                    set: { remote.toggleSlideshow(interval: $0) })) {
                    ForEach([3.0, 5, 10, 20], id: \.self) { Text("\(Int($0)) с").tag($0) }
                }
            } label: {
                Image(systemName: remote.slideshow == nil ? "play.rectangle" : "play.rectangle.fill")
                    .frame(width: 44, height: 44)
            } primaryAction: {
                remote.toggleSlideshow()
            }
            .accessibilityLabel(remote.slideshow == nil ? "Слайд-шоу" : tr("Остановить слайд-шоу", uk: "Зупинити слайд-шоу"))
            Button { remote.next() } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                .disabled(remote.position + 1 >= remote.assets.count)
                .accessibilityLabel(tr("Следующее", uk: "Наступне"))
        }
        .font(.title3)
        .foregroundStyle(LuchStyle.primaryText)
    }

    /// " · 3×" while the photo up is zoomed in (on the phone or with the TV's remote).
    private var zoomText: String {
        guard let v = remote.show.view, !v.isFitted, remote.upOnTV?.localIdentifier == remote.current?.localIdentifier
        else { return "" }
        return " · " + Self.rate((v.zoom * 10).rounded() / 10)
    }

    private var videoControls: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            let clock = remote.show.clock ?? MediaClock()
            let dur = max(clock.dur ?? 0, 0.1)
            let pos = scrubbing ?? clock.position(at: ctx.date)
            VStack(spacing: 10) {
                Slider(value: Binding(get: { min(pos, dur) }, set: { scrubbing = $0 }), in: 0...dur) { editing in
                    if !editing, let s = scrubbing {
                        remote.command(MediaCommand.seek(s, dur: clock.dur))
                        scrubbing = nil
                    }
                }
                .tint(LuchStyle.accent)
                .disabled(clock.live || clock.dur == nil)
                .accessibilityLabel(tr("Позиция", uk: "Позиція"))
                HStack {
                    Text(Self.time(pos))
                    Spacer()
                    if clock.by == "receiver" && clock.state == "paused" {
                        Text(tr("Пауза на телевизоре", uk: "Пауза на телевізорі")).foregroundStyle(LuchStyle.accent)
                    } else if clock.state == "loading" {
                        Text(tr("Загрузка…", uk: "Завантаження…"))
                    }
                    Spacer()
                    Text(clock.dur.map { "-" + Self.time(max(0, $0 - pos)) } ?? "")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(LuchStyle.secondaryText)
                HStack(spacing: 22) {
                    speedMenu(clock.rate)
                    Spacer()
                    Button { remote.command(MediaCommand.skip(-10)) } label: { Image(systemName: "gobackward.10") }
                        .accessibilityLabel("Назад на 10 секунд")
                    Button { remote.command(clock.playing ? MediaCommand.pause() : MediaCommand.play()) } label: {
                        Image(systemName: clock.playing ? "pause.fill" : "play.fill")
                            .font(.largeTitle)
                            .frame(width: 52)
                    }
                    .accessibilityLabel(clock.playing ? "Пауза" : tr("Воспроизвести", uk: "Відтворити"))
                    Button { remote.command(MediaCommand.skip(10)) } label: { Image(systemName: "goforward.10") }
                        .accessibilityLabel(tr("Вперёд на 10 секунд", uk: "Вперед на 10 секунд"))
                    Spacer()
                    tracksMenu
                }
                .font(.title2)
                .foregroundStyle(LuchStyle.primaryText)
            }
        }
    }

    private func speedMenu(_ rate: Double) -> some View {
        Menu {
            Picker(tr("Скорость", uk: "Швидкість"),
                   selection: Binding(get: { rate }, set: { remote.command(MediaCommand.rate($0)) })) {
                ForEach(MediaCommand.rates, id: \.self) { Text(Self.rate($0)).tag($0) }
            }
        } label: {
            Text(Self.rate(rate))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(tr("Скорость \(Self.rate(rate))", uk: "Швидкість \(Self.rate(rate))"))
    }

    private var tracksMenu: some View {
        let audio = remote.show.tracks?.audio ?? []
        let subs = remote.show.tracks?.sub ?? []
        return Menu {
            if audio.count > 1 {
                Picker("Звук", selection: Binding(get: { remote.show.selected?.audio ?? "" },
                                                  set: { remote.command(MediaCommand.audio($0)) })) {
                    ForEach(audio, id: \.id) { t in Text(Self.label(t)).tag(t.id ?? "") }
                }
            }
            Picker(tr("Субтитры", uk: "Субтитри"), selection: Binding(get: { remote.show.selected?.sub ?? "" },
                                                  set: { remote.command(MediaCommand.subtitles($0.isEmpty ? nil : $0)) })) {
                Text(tr("Выключены", uk: "Вимкнено")).tag("")
                ForEach(subs, id: \.id) { t in Text(Self.label(t)).tag(t.id ?? "") }
            }
        } label: {
            Image(systemName: "captions.bubble")
                .frame(width: 44, height: 44)
        }
        .disabled(audio.count < 2 && subs.isEmpty)
        .accessibilityLabel(tr("Звуковая дорожка и субтитры", uk: "Звукова доріжка та субтитри"))
    }

    static func label(_ t: MediaTrack) -> String {
        if let l = t.label, !l.isEmpty { return l }
        if let lang = t.lang, !lang.isEmpty {
            return Locale.current.localizedString(forLanguageCode: lang)?.capitalized ?? lang
        }
        return t.id ?? "—"
    }

    static func rate(_ r: Double) -> String {
        r == r.rounded() ? "\(Int(r))×" : String(format: "%g×", r)
    }

    static func time(_ s: Double) -> String {
        AlbumGrid.duration(max(0, s))
    }
}
