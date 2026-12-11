// The photo up on the TV, on the phone: pinch to zoom (about the fingers), drag while zoomed, double-tap to zoom in
// at a point or back out, and the TV's remote zooming it moves this one too (PROTOCOL.md 4a, `photo_view`). The
// view is the protocol's: a zoom from 1 (fitted) to 8 and the centre as fractions of the upright photo.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchGallery
import Photos
import SwiftUI

struct ZoomablePhoto: View {
    let asset: PHAsset
    /// The page's size in points.
    let size: CGSize
    /// The photo's place in the TV's list.
    let index: Int
    /// What the TV looks at, and how many times its remote changed it.
    let tvView: PhotoView?
    let tvZooms: Int
    let onChange: (PhotoView) -> Void
    @Binding var zoomed: Bool

    @State private var view = PhotoView.fitted(0)
    @State private var start: PhotoView?
    @Environment(\.displayScale) private var scale

    /// The photo fitted on the page, in points.
    private var fitted: CGSize {
        let pw = CGFloat(max(asset.pixelWidth, 1)), ph = CGFloat(max(asset.pixelHeight, 1))
        let s = min(size.width / pw, size.height / ph)
        return CGSize(width: pw * s, height: ph * s)
    }

    var body: some View {
        let f = fitted
        // Sharper as it is zoomed: a picture of the screen's size, then up to four times that.
        let tier: CGFloat = view.zoom > 2.5 ? 4 : view.zoom > 1.2 ? 2 : 1
        AssetImage(asset: asset, size: CGSize(width: f.width * scale * tier, height: f.height * scale * tier),
                   contentMode: .aspectFit)
            .frame(width: f.width, height: f.height)
            .scaleEffect(view.zoom)
            .offset(x: (0.5 - view.cx) * f.width * view.zoom, y: (0.5 - view.cy) * f.height * view.zoom)
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(pinch(f))
            .simultaneousGesture(pan(f), including: view.isFitted ? .subviews : .all)
            .onTapGesture(count: 2) { at in doubleTap(at, f) }
            .onAppear { view = (tvView?.index == index ? tvView : nil) ?? .fitted(index) }
            .onChange(of: tvZooms) { _, _ in
                // The TV's remote zoomed: followed unless a finger is on the photo.
                guard start == nil, let v = tvView, v.index == index else { return }
                withAnimation(.easeOut(duration: 0.25)) { set(v, tell: false) }
            }
            .accessibilityLabel(tr("Фото на телевизоре, увеличение \(String(format: "%.1f", view.zoom))",
                                    uk: "Фото на телевізорі, збільшення \(String(format: "%.1f", view.zoom))"))
            .accessibilityAction(named: tr("Увеличить", uk: "Збільшити")) { set(PhotoView(index: index, zoom: view.zoom * 2, cx: view.cx, cy: view.cy)) }
            .accessibilityAction(named: tr("Уменьшить", uk: "Зменшити")) { set(.fitted(index)) }
    }

    /// The photo's point (as fractions) under `p`, a point of the page, at `v`.
    private func photoPoint(_ p: CGPoint, _ v: PhotoView, _ f: CGSize) -> (Double, Double) {
        (v.cx + (p.x - size.width / 2) / (f.width * v.zoom), v.cy + (p.y - size.height / 2) / (f.height * v.zoom))
    }

    private func pinch(_ f: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { g in
                let base = start ?? view
                if start == nil { start = view }
                // The point under the fingers stays under them.
                let (px, py) = photoPoint(g.startLocation, base, f)
                let z = base.zoom * g.magnification
                let dx = (g.startLocation.x - size.width / 2) / (f.width * z)
                let dy = (g.startLocation.y - size.height / 2) / (f.height * z)
                set(PhotoView(index: index, zoom: z, cx: px - dx, cy: py - dy))
            }
            .onEnded { _ in start = nil }
    }

    private func pan(_ f: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { g in
                guard !view.isFitted || start != nil else { return }
                let base = start ?? view
                if start == nil { start = view }
                set(PhotoView(index: index, zoom: base.zoom, cx: base.cx - g.translation.width / (f.width * base.zoom),
                              cy: base.cy - g.translation.height / (f.height * base.zoom)))
            }
            .onEnded { _ in start = nil }
    }

    private func doubleTap(_ at: CGPoint, _ f: CGSize) {
        withAnimation(.easeOut(duration: 0.25)) {
            if view.isFitted {
                let (px, py) = photoPoint(at, view, f)
                set(PhotoView(index: index, zoom: 2.5, cx: px, cy: py))
            } else {
                set(.fitted(index))
            }
        }
    }

    private func set(_ v: PhotoView, tell: Bool = true) {
        view = v.clamped
        zoomed = !view.isFitted
        if tell { onChange(view) }
    }
}
