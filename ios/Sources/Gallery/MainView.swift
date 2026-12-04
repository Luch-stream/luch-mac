// The app's home: TVs, Gallery, this device as a screen (Receive) and Settings. An iPhone has them in a tab bar; an
// iPad (or any regular width) in a sidebar, with the albums listed in it, as Photos does.
// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// The gallery's parts, made together: the remote needs the TVs.
@MainActor
@Observable
final class GalleryModel {
    let tvs = TVs()
    let library = PhotoLibrary()
    let remote: GalleryRemote

    init() { remote = GalleryRemote(tvs: tvs) }
}

struct MainView: View {
    let viewer: Viewer
    @State private var model = GalleryModel()
    @State private var tab = GalleryDebug.tab ?? "gallery"
    @State private var sidebar: String? = GalleryDebug.tab.map { $0 == "gallery" ? "album:recents" : $0 }
        ?? "album:recents"
    @State private var compactAlbum: Album?
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        @Bindable var remote = model.remote
        Group {
            if sizeClass == .regular { split } else { tabs }
        }
        .tint(LuchStyle.accent)
        .fullScreenCover(isPresented: $remote.presented) {
            ControllerView(remote: model.remote).pairCodeSheet(model.remote, active: true)
        }
        .pairCodeSheet(model.remote, active: !remote.presented)
        .task { model.tvs.start() }
    }

    // MARK: - iPhone

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("Телевизоры", systemImage: "tv", value: "tvs") {
                NavigationStack { TVsView(tvs: model.tvs, remote: model.remote) }
            }
            Tab("Галерея", systemImage: "photo.on.rectangle", value: "gallery") {
                NavigationStack {
                    GalleryGate(library: model.library) {
                        AlbumGrid(album: recents, library: model.library, remote: model.remote, tvs: model.tvs)
                            .toolbar {
                                ToolbarItem(placement: .topBarLeading) {
                                    NavigationLink {
                                        AlbumsList(library: model.library, remote: model.remote, tvs: model.tvs)
                                    } label: {
                                        Label("Альбомы", systemImage: "rectangle.stack")
                                    }
                                }
                            }
                    }
                }
            }
            Tab("Приём", systemImage: "wifi", value: "receive") {
                HomeView(viewer: viewer, pageIndex: .constant(0), onSettings: { tab = "settings" }, receiveOnly: true)
            }
            Tab("Настройки", systemImage: "gearshape", value: "settings") {
                SettingsView(inTab: true)
            }
        }
    }

    private var recents: Album {
        model.library.albums.first { $0.id == Album.recentsID }
            ?? Album(id: Album.recentsID, title: "Недавние", symbol: "photo.on.rectangle", collection: nil, count: 0)
    }

    // MARK: - iPad

    private var split: some View {
        NavigationSplitView {
            List(selection: $sidebar) {
                Section("Показ") {
                    Label("Телевизоры", systemImage: "tv").tag("tvs")
                }
                Section("Галерея") {
                    if model.library.canRead {
                        ForEach(model.library.albums) { a in
                            Label {
                                HStack {
                                    Text(a.title)
                                    Spacer()
                                    Text("\(a.count)").foregroundStyle(LuchStyle.secondaryText).font(.caption)
                                }
                            } icon: {
                                Image(systemName: a.symbol)
                            }
                            .tag("album:" + a.id)
                        }
                    } else {
                        Label("Фото и видео", systemImage: "photo.on.rectangle").tag("album:recents")
                    }
                }
                Section("Это устройство") {
                    Label("Приём", systemImage: "wifi").tag("receive")
                    Label("Настройки", systemImage: "gearshape").tag("settings")
                }
            }
            .navigationTitle("Luch")
        } detail: {
            NavigationStack { detail }
        }
        .task { await model.library.requestAccessIfAsked() }
    }

    @ViewBuilder
    private var detail: some View {
        switch sidebar ?? "" {
        case "tvs":
            TVsView(tvs: model.tvs, remote: model.remote)
        case "receive":
            HomeView(viewer: viewer, pageIndex: .constant(0), onSettings: { sidebar = "settings" }, receiveOnly: true)
        case "settings":
            SettingsView(inTab: true)
        case let s where s.hasPrefix("album:"):
            GalleryGate(library: model.library) {
                let id = String(s.dropFirst(6))
                AlbumGrid(album: model.library.albums.first { $0.id == id } ?? recents, library: model.library,
                          remote: model.remote, tvs: model.tvs)
                    .id(id)
            }
        default:
            ContentUnavailableView("Выберите раздел", systemImage: "sidebar.left")
        }
    }
}

extension View {
    /// The TV's code sheet, over whatever is up. SwiftUI puts a sheet up only from a view that presents nothing else:
    /// from the root it stayed under the controller (a full-screen cover) until that was closed, so the code was asked
    /// for only "after coming back". The root has it while the controller is not up, the controller while it is.
    func pairCodeSheet(_ remote: GalleryRemote, active: Bool) -> some View {
        sheet(item: Binding(get: { active ? remote.tvs.pairing : nil },
                            set: { if active { remote.tvs.pairing = $0 } })) { _ in
            PairCodeSheet(tvs: remote.tvs) { remote.pairingDone() }
        }
    }
}

/// The gallery when Luch may read the library; else what to do about it.
struct GalleryGate<Content: View>: View {
    let library: PhotoLibrary
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group {
            if library.canRead {
                content()
            } else if library.status == .notDetermined {
                ContentUnavailableView {
                    Label("Фото и видео", systemImage: "photo.on.rectangle")
                } description: {
                    Text("Покажите их на телевизоре в исходном качестве: 4K-видео — в 4K, снимок 48 Мп — в разрешении экрана.")
                } actions: {
                    Button("Открыть доступ") { Task { await library.requestAccess() } }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                ContentUnavailableView {
                    Label("Нет доступа к фото", systemImage: "lock")
                } description: {
                    Text("Разрешите Luch доступ к фото в Настройках: ко всем или только к выбранным.")
                } actions: {
                    Button("Открыть Настройки") {
                        if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .background(LuchStyle.background)
        .task { await library.requestAccessIfAsked() }
    }
}

/// The albums on an iPhone, pushed from the gallery's toolbar.
struct AlbumsList: View {
    let library: PhotoLibrary
    let remote: GalleryRemote
    let tvs: TVs

    var body: some View {
        List(library.albums) { a in
            NavigationLink {
                AlbumGrid(album: a, library: library, remote: remote, tvs: tvs)
            } label: {
                HStack {
                    Label(a.title, systemImage: a.symbol)
                    Spacer()
                    Text("\(a.count)").foregroundStyle(LuchStyle.secondaryText)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(LuchStyle.background)
        .navigationTitle("Альбомы")
    }
}
