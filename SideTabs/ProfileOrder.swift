import Foundation

// The user's own order of the profile buttons (#88). Kept apart from SwiftUI and AppKit so the checks can run it
// (Tests/ProfileChecks).
//
// Side Tabs keeps Safari's profiles in Safari's order, the order of File → New Window, which a switch needs to find a
// profile's item there (ProfileSwitcher). The order the buttons, the dropdown's menu, swipe's neighbours and the list
// in Settings show is kept beside it in profiles.json, as places, each a profile id (`SafariProfile.id`) and the key of
// the profile's extension copy once known. Until the user moves a profile there's none, and they show Safari's order.
//
// As Safari's profiles change, the order follows them:
// - A profile Side Tabs still knows keeps its place, whatever its name or symbol becomes.
// - A new one goes at the end, and a deleted one drops out.
// - The key, Safari's own UUID for the profile, settles what the id can't. `ProfileList.reconcile` carries an id over
//   by position, so when several things change in one visit to Safari's Settings a new profile can get a deleted one's
//   id, or a renamed one a new id. So each place remembers its key, and keeps it for a while after its profile drops
//   out:
//   - An id that learns a key other than its place's is another profile: a new one, which goes at the end.
//   - A profile with a new id, or none known before, that learns the key a dropped place had, takes that place.
//   - Two ids carried over crossed, each to the other's profile, swap places once one's key is known.
//   Dropped places go when the user moves a profile: their order wins.
// - A changed icon no longer adds a second button for a profile (#46): the File menu decides which profiles exist. A
//   second button an earlier version saved drops out, and the profile it copied keeps its place.

nonisolated enum ProfileOrder {
    /// One place in the order.
    struct Place: Codable, Equatable, Sendable {
        /// The profile's id. A dropped place's is its last profile's, which no profile has any longer.
        var id: UUID
        /// The profile's extension copy, once known. Kept when the profile forgets it (a rename learns it again).
        var key: ProfileKey?
    }

    /// How many dropped places are kept, for profiles that turn out later to be the ones that had them. Past that,
    /// the ones nearest the start go first.
    static let droppedKept = 16

    /// `saved` without the places of `ids`: second buttons for a profile that took over their copy (#46,
    /// `ProfileListUpdate.merged`). Without this the profile would take its duplicate's place, by the copy's key, and
    /// leave its own. Nil while the user hasn't chosen an order.
    static func forgetting(_ ids: [UUID], in saved: [Place]?) -> [Place]? {
        guard !ids.isEmpty else { return saved }
        return saved?.filter { !ids.contains($0.id) }
    }

    /// `saved` kept up to date with Safari's list, `profiles`. Nil while the user hasn't chosen an order.
    static func merged(_ saved: [Place]?, with profiles: [SafariProfile]) -> [Place]? {
        guard var places = saved else { return nil }
        // One step can leave work for the next, when two profiles' copies became known at once: a place one of them
        // left for the other. Until nothing changes, which is soon.
        for _ in 0..<4 {
            let next = step(places, with: profiles)
            if next == places { break }
            places = next
        }
        return places
    }

    private static func step(_ saved: [Place], with profiles: [SafariProfile]) -> [Place] {
        let byID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var places: [Place] = []
        var seen = Set<UUID>()
        /// Listed profiles that keep the place they had.
        var placed = Set<UUID>()
        /// Profiles to place by their key, or else at the end: new ones, and ids that turned out to be other profiles.
        var unplaced = Set<UUID>()
        /// The place each id that turned out to be another profile left, by the id.
        var vacated: [UUID: UUID] = [:]

        for var place in saved {
            // A damaged file could list an id twice; it keeps its first place.
            guard seen.insert(place.id).inserted else { continue }
            guard let profile = byID[place.id] else {
                // Dropped: kept for its key.
                if place.key != nil { places.append(place) }
                continue
            }
            if let key = profile.key, let had = place.key, key != had {
                // Another profile has this id now. Its place stays with the key, for the profile it was.
                let left = Place(id: UUID(), key: had)
                places.append(left)
                vacated[profile.id] = left.id
                unplaced.insert(profile.id)
                continue
            }
            if place.key == nil, profile.key != nil {
                // A place with no key known yet may be the one a dropped place's key says it is.
                unplaced.insert(profile.id)
            }
            place.key = profile.key ?? place.key
            places.append(place)
            placed.insert(place.id)
        }

        // New profiles, in Safari's order.
        for profile in profiles where !placed.contains(profile.id) {
            unplaced.insert(profile.id)
        }
        for profile in profiles where unplaced.contains(profile.id) {
            let current = places.firstIndex { $0.id == profile.id }
            if let key = profile.key,
               let dropped = places.firstIndex(where: { $0.key == key && $0.id != profile.id && byID[$0.id] == nil }) {
                // It's the profile that had this place.
                places[dropped] = Place(id: profile.id, key: key)
                if let current { places.remove(at: current) }
            } else if current == nil, let key = profile.key, let left = vacated[profile.id],
                      let crossed = places.firstIndex(where: { $0.key == key && $0.id != profile.id && byID[$0.id].map { $0.key != key } == true }),
                      let free = places.firstIndex(where: { $0.id == left }) {
                // A listed profile's place remembers this key, which that profile doesn't have: the two ids were
                // carried over crossed, so they swap. The other takes the place this one left, with the key it
                // remembers, and leaves it in turn for the end once its own copy is known.
                let other = places[crossed].id
                places[crossed] = Place(id: profile.id, key: key)
                places[free] = Place(id: other, key: places[free].key)
            } else if current == nil {
                places.append(Place(id: profile.id, key: profile.key))
            }
        }

        // A dropped place whose key a listed profile has is no one's: that profile kept its own place.
        let listedKeys = Set(places.filter { byID[$0.id] != nil }.compactMap(\.key))
        places.removeAll { byID[$0.id] == nil && ($0.key.map(listedKeys.contains) ?? true) }
        var excess = places.filter { byID[$0.id] == nil }.count - droppedKept
        if excess > 0 {
            places.removeAll { place in
                guard excess > 0, byID[place.id] == nil else { return false }
                excess -= 1
                return true
            }
        }
        return places
    }

    /// `profiles`, in Safari's order, put in the order shown: `saved`'s, with any it lacks after it in Safari's order.
    static func arranged(_ profiles: [SafariProfile], by saved: [Place]?) -> [SafariProfile] {
        guard let places = merged(saved, with: profiles) else { return profiles }
        let byID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return places.compactMap { byID[$0.id] }
    }

    /// The order after the user puts the profiles shown in the order `ids`: the profiles' places in that order. The
    /// dropped places go: the user's order wins over a place a profile might turn out later to have had.
    static func reordered(_ saved: [Place]?, to ids: [UUID], profiles: [SafariProfile]) -> [Place] {
        let keys = Dictionary(profiles.map { ($0.id, $0.key) }, uniquingKeysWith: { first, _ in first })
        guard let current = merged(saved, with: profiles)?.filter({ keys[$0.id] != nil }) else {
            return ids.map { Place(id: $0, key: keys[$0] ?? nil) }
        }
        let byID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var next = ids.makeIterator()
        return current.map { place in
            guard keys[place.id] != nil, let id = next.next() else { return place }
            return byID[id] ?? Place(id: id, key: keys[id] ?? nil)
        }
    }

    /// Whether the profile `id` can move `offset` places (-1 left, 1 right) in `shown`, the order shown. Not past
    /// either end.
    static func canMove(_ id: UUID, by offset: Int, in shown: [SafariProfile]) -> Bool {
        guard let index = shown.firstIndex(where: { $0.id == id }) else { return false }
        return shown.indices.contains(index + offset) && offset != 0
    }

    /// The ids in the order shown after the profile `id` moves `offset` places in `shown`: Move Left and Move Right on
    /// its button. Nil when it can't move that way.
    static func moving(_ id: UUID, by offset: Int, in shown: [SafariProfile]) -> [UUID]? {
        guard canMove(id, by: offset, in: shown), let index = shown.firstIndex(where: { $0.id == id }) else { return nil }
        var order = shown.map(\.id)
        order.swapAt(index, index + offset)
        return order
    }

    /// The ids in the order shown after the profiles at `offsets` in `shown` are dragged to `destination`, as SwiftUI's
    /// `onMove` says it: the position before which they land, counted in the list as it was.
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
