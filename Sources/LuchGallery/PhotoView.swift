// How far into the photo up the TV looks (PROTOCOL.md 4a, `photo_view`): `zoom` 1 is the whole photo fitted (at most
// 8), `cx`, `cy` the centre of what is seen as fractions of the upright photo, so the phone and the TV mean the same
// part whatever their screens. Either side says it after its own change and never says the other's back.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchProto

public struct PhotoView: Equatable, Sendable {
    public static let maxZoom = 8.0

    public var index: Int
    public var zoom: Double
    public var cx: Double
    public var cy: Double

    public init(index: Int, zoom: Double = 1, cx: Double = 0.5, cy: Double = 0.5) {
        self.index = index
        self.zoom = zoom
        self.cx = cx
        self.cy = cy
    }

    public static func fitted(_ index: Int) -> PhotoView { PhotoView(index: index) }

    public var isFitted: Bool { zoom <= 1.0001 }

    /// Kept inside the photo: zoom 1...8, and the centre no nearer an edge than half of what is seen (1/zoom of it).
    public var clamped: PhotoView {
        let z = Swift.min(Swift.max(zoom.isFinite ? zoom : 1, 1), Self.maxZoom)
        let half = 0.5 / z
        func keep(_ c: Double) -> Double { Swift.min(Swift.max(c.isFinite ? c : 0.5, half), 1 - half) }
        return PhotoView(index: index, zoom: z, cx: keep(cx), cy: keep(cy))
    }

    /// A `photo_view` from the other side; nil for any other message.
    public init?(_ m: Message) {
        guard case let .unknown(u) = m, u.fields["t"]?.string == "photo_view",
              let i = u.fields["index"]?.int else { return nil }
        self.init(index: i, zoom: u.fields["zoom"]?.double ?? 1, cx: u.fields["cx"]?.double ?? 0.5,
                  cy: u.fields["cy"]?.double ?? 0.5)
    }

    public var message: Message {
        .unknown(UnknownMessage(fields: ["t": .string("photo_view"), "index": .int(index), "zoom": .double(zoom),
                                         "cx": .double(cx), "cy": .double(cy)]))
    }

    /// Close enough to be the same view (not worth a message).
    func same(_ o: PhotoView) -> Bool {
        index == o.index && abs(zoom - o.zoom) < 0.001 && abs(cx - o.cx) < 0.0005 && abs(cy - o.cy) < 0.0005
    }
}
