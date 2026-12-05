// Thumbnails for the grid and pictures for the pager, through one PHCachingImageManager: the rows about to scroll in
// are made ahead, so a fast scroll through thousands of photos stays smooth.
// SPDX-License-Identifier: GPL-3.0-or-later
import Photos
import SwiftUI

@MainActor
final class Thumbs {
    static let shared = Thumbs()
    let manager = PHCachingImageManager()
    private var cachedSize: CGSize = .zero
    private var cached: Range<Int> = 0..<0
    /// The album `cached` counts in: another one (a smaller one) starts afresh, or its far indexes would be out of it.
    private weak var cachedFetch: PHFetchResult<PHAsset>?

    private init() {
        manager.allowsCachingHighQualityImages = false
    }

    /// The grid shows `index` of `fetch`: the next screens' worth are made now, the far ones dropped.
    func around(_ index: Int, of fetch: PHFetchResult<PHAsset>, size: CGSize) {
        let want = max(0, index - 30)..<min(fetch.count, index + 90)
        let same = size == cachedSize && fetch === cachedFetch
        guard !same || !(cached.contains(index) && cached.upperBound - index > 40) else { return }
        let options = Self.gridOptions
        if !same { manager.stopCachingImagesForAllAssets() }
        let old = same ? cached : 0..<0
        let added = IndexSet(integersIn: want).subtracting(IndexSet(integersIn: old))
        let removed = IndexSet(integersIn: old).subtracting(IndexSet(integersIn: want))
        if !removed.isEmpty {
            manager.stopCachingImages(for: fetch.objects(at: removed), targetSize: size, contentMode: .aspectFill,
                                      options: options)
        }
        if !added.isEmpty {
            manager.startCachingImages(for: fetch.objects(at: added), targetSize: size, contentMode: .aspectFill,
                                       options: options)
        }
        cached = want
        cachedSize = size
        cachedFetch = fetch
    }

    static let gridOptions: PHImageRequestOptions = {
        let o = PHImageRequestOptions()
        o.deliveryMode = .opportunistic
        o.resizeMode = .fast
        // A thumbnail of a photo only in iCloud comes from iCloud too: the grid must not have holes.
        o.isNetworkAccessAllowed = true
        return o
    }()
}

/// One square of the grid: the asset's picture, filled and cropped.
struct AssetImage: View {
    let asset: PHAsset
    /// In pixels.
    let size: CGSize
    var contentMode: PHImageContentMode = .aspectFill

    @State private var image: UIImage?
    @State private var request: PHImageRequestID?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode == .aspectFill ? .fill : .fit)
            } else {
                LuchStyle.surface
            }
        }
        .onAppear(perform: load)
        .onChange(of: asset.localIdentifier) { _, _ in load() }
        .onChange(of: size) { _, _ in load() }
        .onDisappear {
            if let request { Thumbs.shared.manager.cancelImageRequest(request) }
            request = nil
        }
    }

    private func load() {
        if let request { Thumbs.shared.manager.cancelImageRequest(request) }
        let id = asset.localIdentifier
        request = Thumbs.shared.manager.requestImage(for: asset, targetSize: size, contentMode: contentMode,
                                                     options: Thumbs.gridOptions) { img, _ in
            // Opportunistic: a quick small one first, the sharp one after.
            guard let img, id == asset.localIdentifier else { return }
            image = img
        }
    }
}
