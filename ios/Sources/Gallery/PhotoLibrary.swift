// The phone's photos and videos through PhotoKit: access (full, or the photos the person picked: "Limited"), the
// albums, and the assets of one, newest first, kept up to date as the library changes.
// SPDX-License-Identifier: GPL-3.0-or-later
import Observation
import Photos
import PhotosUI
import UIKit

struct Album: Identifiable, Hashable {
    let id: String
    let title: String
    let symbol: String
    /// nil: every photo and video (Recents).
    let collection: PHAssetCollection?
    let count: Int

    static let recentsID = "recents"
}

@MainActor
@Observable
final class PhotoLibrary: NSObject {
    private(set) var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var albums: [Album] = []
    /// Bumped on every change of the library: views refetch what they show.
    private(set) var version = 0
    private var observing = false

    var canRead: Bool { status == .authorized || status == .limited }
    var limited: Bool { status == .limited }

    func requestAccess() async {
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        if canRead { startObserving() }
        reloadAlbums()
    }

    /// Reads the library when access was given before; asks nothing.
    func requestAccessIfAsked() async {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status != .notDetermined { await requestAccess() }
    }

    /// The system's own sheet for changing which photos Luch may see.
    func manageLimitedSelection() {
        guard let root = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first?.keyWindow?.rootViewController else { return }
        var top = root
        while let p = top.presentedViewController { top = p }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top) { [weak self] _ in
            Task { @MainActor in self?.changed() }
        }
    }

    private func startObserving() {
        guard !observing else { return }
        observing = true
        PHPhotoLibrary.shared().register(self)
    }

    private func changed() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        version += 1
        reloadAlbums()
    }

    func reloadAlbums() {
        guard canRead else { albums = []; return }
        var out = [Album(id: Album.recentsID, title: tr("Недавние", uk: "Нещодавні"), symbol: "photo.on.rectangle", collection: nil,
                         count: Self.assets(in: nil).count)]
        let smart: [(PHAssetCollectionSubtype, String)] = [
            (.smartAlbumFavorites, "heart"), (.smartAlbumVideos, "video"), (.smartAlbumLivePhotos, "livephoto"),
            (.smartAlbumScreenshots, "camera.viewfinder"),
        ]
        for (subtype, symbol) in smart {
            let found = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
            found.enumerateObjects { c, _, _ in
                let n = Self.assets(in: c).count
                if n > 0 { out.append(Album(id: c.localIdentifier, title: c.localizedTitle ?? "", symbol: symbol,
                                            collection: c, count: n)) }
            }
        }
        let mine = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        mine.enumerateObjects { c, _, _ in
            let n = Self.assets(in: c).count
            if n > 0 { out.append(Album(id: c.localIdentifier, title: c.localizedTitle ?? "", symbol: "rectangle.stack",
                                        collection: c, count: n)) }
        }
        albums = out
    }

    /// The photos and videos of `collection` (all of them for nil), newest first.
    nonisolated static func assets(in collection: PHAssetCollection?) -> PHFetchResult<PHAsset> {
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        o.predicate = NSPredicate(format: "mediaType == %d || mediaType == %d", PHAssetMediaType.image.rawValue,
                                  PHAssetMediaType.video.rawValue)
        if let collection { return PHAsset.fetchAssets(in: collection, options: o) }
        return PHAsset.fetchAssets(with: o)
    }
}

extension PhotoLibrary: PHPhotoLibraryChangeObserver {
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.changed() }
    }
}
