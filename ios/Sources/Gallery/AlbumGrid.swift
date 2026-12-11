// An album as a grid of thumbnails, newest first, like Photos: tap shows the item on the TV and opens the remote;
// Select picks several (numbered in the order picked) and shows them as one show. Limited access ("Selected
// Photos") says so at the top, with the system's sheet to pick more.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchGallery
import Photos
import SwiftUI

struct AlbumGrid: View {
    let album: Album
    let library: PhotoLibrary
    @Bindable var remote: GalleryRemote
    let tvs: TVs

    @State private var fetch: PHFetchResult<PHAsset> = PHFetchResult()
    @State private var selecting = false
    @State private var selection = Selection<String>()
    @State private var choosingTV = false
    /// What to do once a TV is chosen.
    @State private var afterChoosing: (() -> Void)?

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.displayScale) private var scale

    /// iPad: bigger squares, more of them in a row; iPhone: four across in portrait, like Photos.
    private var minSide: CGFloat { sizeClass == .regular ? 150 : 88 }

    var body: some View {
        GeometryReader { geo in
            let columns = max(3, Int((geo.size.width + 2) / (minSide + 2)))
            let side = (geo.size.width - CGFloat(columns - 1) * 2) / CGFloat(columns)
            let pixels = CGSize(width: side * scale, height: side * scale)
            ScrollView {
                if library.limited { limitedBanner }
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: 2), count: columns), spacing: 2) {
                    ForEach(0..<fetch.count, id: \.self) { i in
                        cell(fetch.object(at: i), index: i, side: side, pixels: pixels)
                    }
                }
                Text(countLine)
                    .font(.footnote)
                    .foregroundStyle(LuchStyle.secondaryText)
                    .padding(.vertical, 16)
            }
            .defaultScrollAnchor(.bottom)
        }
        .background(LuchStyle.background)
        .navigationTitle(album.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .safeAreaInset(edge: .bottom) { bottomBar }
        .task(id: library.version) { reload() }
        .task(id: album.id) { reload() }
        .sheet(isPresented: $choosingTV) {
            TVPicker(tvs: tvs) {
                choosingTV = false
                afterChoosing?()
                afterChoosing = nil
            }
        }
    }

    private func reload() {
        fetch = PhotoLibrary.assets(in: album.collection)
        var present = Set<String>()
        fetch.enumerateObjects { a, _, _ in present.insert(a.localIdentifier) }
        selection.keep(only: present)
        if let n = GalleryDebug.show, !remote.presented, !remote.isShowing, n < fetch.count {
            whenTVChosen { remote.start(fetch, at: n) }
        }
    }

    private var countLine: String {
        let photos = fetch.countOfAssets(with: .image)
        let videos = fetch.countOfAssets(with: .video)
        return tr("\(photos) фото, \(videos) видео", uk: "\(photos) фото, \(videos) відео")
    }

    private func cell(_ a: PHAsset, index: Int, side: CGFloat, pixels: CGSize) -> some View {
        Button {
            if selecting {
                selection.toggle(a.localIdentifier)
            } else {
                whenTVChosen { remote.start(fetch, at: index) }
            }
        } label: {
            AssetImage(asset: a, size: pixels)
                .frame(width: side, height: side)
                .clipped()
                .overlay(alignment: .bottomTrailing) { badge(a) }
                .overlay(alignment: .topTrailing) {
                    if selecting { check(selection.number(of: a.localIdentifier)) }
                }
                .overlay {
                    if remote.upOnTV?.localIdentifier == a.localIdentifier {
                        Rectangle().strokeBorder(LuchStyle.accent, lineWidth: 3)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onAppear { Thumbs.shared.around(index, of: fetch, size: pixels) }
        .accessibilityLabel(a.mediaType == .video
            ? tr("Видео, \(Self.duration(a.duration))", uk: "Відео, \(Self.duration(a.duration))") : "Фото")
        .accessibilityAddTraits(selection.contains(a.localIdentifier) ? .isSelected : [])
    }

    @ViewBuilder
    private func badge(_ a: PHAsset) -> some View {
        if a.mediaType == .video {
            Text(Self.duration(a.duration))
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .shadow(radius: 2)
                .padding(5)
        } else if a.mediaSubtypes.contains(.photoLive) {
            Image(systemName: "livephoto")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .shadow(radius: 2)
                .padding(5)
        }
    }

    private func check(_ number: Int?) -> some View {
        ZStack {
            Circle()
                .fill(number == nil ? Color.black.opacity(0.25) : LuchStyle.accent)
                .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
            if let number {
                Text("\(number)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.black)
            }
        }
        .frame(width: 22, height: 22)
        .padding(5)
    }

    static func duration(_ s: TimeInterval) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }

    private var limitedBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "photo.badge.checkmark")
                .foregroundStyle(LuchStyle.accent)
            Text(tr("Luch видит только выбранные вами фото и видео", uk: "Luch бачить лише вибрані вами фото та відео"))
                .font(.footnote)
                .foregroundStyle(LuchStyle.secondaryText)
            Spacer(minLength: 0)
            Button(tr("Изменить", uk: "Змінити")) { library.manageLimitedSelection() }
                .font(.footnote.weight(.semibold))
        }
        .padding(12)
        .background(LuchStyle.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        // Where it is shown, apart from the selection: two buttons side by side read as one on iOS 26.
        ToolbarItem(placement: .principal) {
            TVMenu(tvs: tvs)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(selecting ? "Готово" : tr("Выбрать", uk: "Вибрати")) {
                selecting.toggle()
                if !selecting { selection.clear() }
            }
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        if selecting {
            HStack {
                Text(selection.isEmpty
                    ? tr("Выберите фото и видео", uk: "Виберіть фото та відео")
                    : tr("Выбрано: \(selection.count)", uk: "Вибрано: \(selection.count)"))
                    .font(.subheadline)
                    .foregroundStyle(LuchStyle.secondaryText)
                Spacer()
                Button {
                    let picked = PHAsset.fetchAssets(withLocalIdentifiers: selection.ids, options: nil)
                    var byID: [String: PHAsset] = [:]
                    picked.enumerateObjects { a, _, _ in byID[a.localIdentifier] = a }
                    let list = selection.ids.compactMap { byID[$0] }
                    whenTVChosen {
                        remote.start(list, at: 0)
                        selecting = false
                        selection.clear()
                    }
                } label: {
                    Label(tr("Показать на ТВ", uk: "Показати на ТБ"), systemImage: "tv")
                }
                .buttonStyle(.borderedProminent)
                .disabled(selection.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        } else if remote.isShowing && !remote.presented {
            NowOnTVBar(remote: remote)
        }
    }

    /// Runs `then` with a TV chosen: at once when there is one, after the picker when not.
    private func whenTVChosen(_ then: @escaping () -> Void) {
        if tvs.chosen != nil {
            then()
        } else {
            afterChoosing = then
            choosingTV = true
        }
    }
}

/// The bar under the grid while something of ours is on the TV, like Music's mini player: tap opens the remote.
struct NowOnTVBar: View {
    let remote: GalleryRemote

    var body: some View {
        HStack(spacing: 12) {
            if let a = remote.upOnTV {
                AssetImage(asset: a, size: CGSize(width: 120, height: 120))
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(remote.show.step?.video == true
                    ? tr("Видео на телевизоре", uk: "Відео на телевізорі")
                    : tr("Фото на телевизоре", uk: "Фото на телевізорі"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LuchStyle.primaryText)
                Text(remote.tvs.chosen?.name ?? "")
                    .font(.caption)
                    .foregroundStyle(LuchStyle.secondaryText)
            }
            Spacer()
            if remote.show.step?.video == true {
                Button { remote.command(MediaCommand.toggle()) } label: {
                    Image(systemName: remote.show.clock?.playing == true ? "pause.fill" : "play.fill")
                }
                .accessibilityLabel(remote.show.clock?.playing == true ? "Пауза" : tr("Воспроизвести", uk: "Відтворити"))
            } else {
                Button { remote.next() } label: { Image(systemName: "forward.fill") }
                    .accessibilityLabel(tr("Следующее", uk: "Наступне"))
            }
            Button { remote.stop() } label: { Image(systemName: "xmark") }
                .accessibilityLabel(tr("Остановить показ", uk: "Зупинити показ"))
        }
        .font(.title3)
        .foregroundStyle(LuchStyle.primaryText)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassSurface(cornerRadius: 20)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .contentShape(Rectangle())
        .onTapGesture { remote.presented = true }
    }
}
