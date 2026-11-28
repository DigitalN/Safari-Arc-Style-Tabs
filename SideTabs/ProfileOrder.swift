import Foundation

// The user's own order of the profile buttons (#88). Kept apart from SwiftUI and AppKit so the checks can run it
// (Tests/ProfileChecks).
//
// Side Tabs keeps Safari's profiles in Safari's order, the order of File → New Window, which a switch needs to find a
// profile's item there (ProfileSwitcher). The order the buttons, the dropdown's menu, swipe's neighbours and the list
// in Settings show is kept beside it, as profile ids (`SafariProfile.id`), in profiles.json. Until the user moves a
// profile there's none, and they show Safari's order.
//
// As Safari's profiles change, the order follows by id: a profile Side Tabs still knows keeps its place whatever its
// name or symbol becomes, a new one goes at the end, and a deleted one drops out. A profile that only looks new to
// Side Tabs (#46, where a changed icon adds a second button for a profile) goes at the end like any new one, and the
// one it copies keeps its place.

nonisolated enum ProfileOrder {
    /// `saved` kept up to date with Safari's list, `profiles`: the ids still listed, in the saved order, then the ones
    /// it doesn't have yet, in Safari's order. Nil while the user hasn't chosen an order.
    static func merged(_ saved: [UUID]?, with profiles: [SafariProfile]) -> [UUID]? {
        guard let saved else { return nil }
        let listed = Set(profiles.map(\.id))
        var seen = Set<UUID>()
        // A damaged file could list an id twice; it keeps its first place.
        var order = saved.filter { listed.contains($0) && seen.insert($0).inserted }
        order += profiles.map(\.id).filter { !seen.contains($0) }
        return order
    }

    /// `profiles`, in Safari's order, put in the order shown: `saved`'s, with any it lacks after it in Safari's order.
    static func arranged(_ profiles: [SafariProfile], by saved: [UUID]?) -> [SafariProfile] {
        guard let order = merged(saved, with: profiles) else { return profiles }
        let byID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return order.compactMap { byID[$0] }
    }

    /// Whether the profile `id` can move `offset` places (-1 left, 1 right) in `shown`, the order shown. Not past
    /// either end.
    static func canMove(_ id: UUID, by offset: Int, in shown: [SafariProfile]) -> Bool {
        guard let index = shown.firstIndex(where: { $0.id == id }) else { return false }
        return shown.indices.contains(index + offset) && offset != 0
    }

    /// The order after the profile `id` moves `offset` places in `shown`: Move Left and Move Right on its button.
    /// Nil when it can't move that way.
    static func moving(_ id: UUID, by offset: Int, in shown: [SafariProfile]) -> [UUID]? {
        guard canMove(id, by: offset, in: shown), let index = shown.firstIndex(where: { $0.id == id }) else { return nil }
        var order = shown.map(\.id)
        order.swapAt(index, index + offset)
        return order
    }

    /// The order after the profiles at `offsets` in `shown` are dragged to `destination`, as SwiftUI's `onMove` says
    /// it: the position before which they land, counted in the list as it was.
    static func moving(fromOffsets offsets: IndexSet, toOffset destination: Int, in shown: [SafariProfile]) -> [UUID] {
        let ids = shown.map(\.id)
        let moved = offsets.filter { ids.indices.contains($0) }.map { ids[$0] }
        guard !moved.isEmpty else { return ids }
        let target = min(max(destination, 0), ids.count)
        let before = offsets.filter { $0 < target }.count
        var order = ids.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        order.insert(contentsOf: moved, at: target - before)
        return order
    }
}
