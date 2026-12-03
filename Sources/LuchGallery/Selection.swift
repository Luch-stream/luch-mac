// Picking several photos and videos in the gallery to show on the TV: in the order they were picked, as Photos'
// own picker keeps it, so the show goes in that order too.
// SPDX-License-Identifier: GPL-3.0-or-later

public struct Selection<ID: Hashable & Sendable>: Equatable, Sendable {
    public private(set) var ids: [ID] = []
    private var set: Set<ID> = []

    public init() {}

    public var isEmpty: Bool { ids.isEmpty }
    public var count: Int { ids.count }

    public func contains(_ id: ID) -> Bool { set.contains(id) }

    /// Where `id` is in the order of picking, from 1 (the badge on its thumbnail); nil when not picked.
    public func number(of id: ID) -> Int? {
        guard set.contains(id) else { return nil }
        return ids.firstIndex(of: id).map { $0 + 1 }
    }

    public mutating func toggle(_ id: ID) {
        if set.remove(id) != nil {
            ids.removeAll { $0 == id }
        } else {
            set.insert(id)
            ids.append(id)
        }
    }

    /// A finger dragged over several thumbnails: all of them picked, or all unpicked when the first was picked
    /// already (Photos' drag to select).
    public mutating func drag(_ dragged: [ID], picking: Bool) {
        for id in dragged {
            if picking, !set.contains(id) {
                set.insert(id)
                ids.append(id)
            } else if !picking, set.remove(id) != nil {
                ids.removeAll { $0 == id }
            }
        }
    }

    /// Everything in `all` that is picked, kept in the order of `all` (a gallery's), for "show in the gallery's order".
    public func ordered(by all: [ID]) -> [ID] { all.filter { set.contains($0) } }

    /// Forgets what is gone from the library (deleted, or out of the photos access was limited to).
    public mutating func keep(only present: Set<ID>) {
        ids.removeAll { !present.contains($0) }
        set.formIntersection(present)
    }

    public mutating func clear() {
        ids.removeAll()
        set.removeAll()
    }
}
