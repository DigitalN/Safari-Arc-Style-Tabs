import Foundation

// Where an import from Arc (#87) puts things, and which Safari profile each Arc space starts on. ArcSidebar.swift
// reads Arc's file; ArcImportModel runs the import window. Kept apart from SwiftUI and Safari so Tests/ArcImportChecks
// can check it.
//
// - A space alone in its Safari profile: its pinned items and folders go at the end of that profile's Pinned top
//   level, in Arc's order.
// - Two or more spaces picked for one profile: each comes in as a top-level folder named after the space, at the end,
//   holding its pinned section. A space with nothing to bring in adds nothing, not even its folder.
// - Folders come in closed. Items keep their names from Arc.
// - An Arc profile's Favorites go to the Safari profile picked for that Arc profile's first imported space, flattened,
//   at the end of its Favorites. When none of the Arc profile's spaces is imported, its Favorites aren't either.
// - Imported items are ordinary bookmarks and folders with ids of their own, so importing twice adds everything twice,
//   and state.json gets nothing new.

enum ArcImport {
    /// What an import added, for the window and the log.
    nonisolated struct Outcome: Equatable, Sendable {
        var pinnedItems = 0
        var folders = 0
        var favorites = 0
        /// Safari profiles that got something.
        var profiles = 0

        var isEmpty: Bool { pinnedItems == 0 && folders == 0 && favorites == 0 }
    }

    // MARK: - Names

    /// Whether a space's name is a profile's: the same, ignoring case and surrounding spaces.
    nonisolated static func sameName(_ space: String, _ profile: String) -> Bool {
        let a = space.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        return !a.isEmpty && a.compare(b, options: [.caseInsensitive]) == .orderedSame
    }

    /// The profile a space is named after: the only one with its name. Nil when there's none, or two share it.
    nonisolated static func namesake(of space: String, among profiles: [(id: UUID, name: String)]) -> UUID? {
        let matches = profiles.filter { sameName(space, $0.name) }
        return matches.count == 1 ? matches[0].id : nil
    }

    /// Whether any profile has the space's name. The ones none has are the spaces the window offers to create
    /// profiles for.
    nonisolated static func hasNamesake(_ space: String, among profiles: [(id: UUID, name: String)]) -> Bool {
        profiles.contains { sameName(space, $0.name) }
    }

    /// A Safari profile's name in the window: "Default profile" or "Unnamed profile" for one whose name is blank.
    nonisolated static func profileLabel(name: String, isDefault: Bool) -> String {
        guard name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return name }
        return isDefault ? "Default profile" : "Unnamed profile"
    }

    // MARK: - Placement

    /// The spaces going into each Safari profile's Pinned list, profile by profile in the order their first space
    /// comes in Arc: those with something to bring in, and whether they share the profile (a folder each).
    nonisolated static func pinnedGroups(_ sidebar: ArcSidebar, picks: [String: ProfileKey]) -> [(profile: ProfileKey, spaces: [ArcSidebar.Space], shared: Bool)] {
        var order: [ProfileKey] = []
        var spaces: [ProfileKey: [ArcSidebar.Space]] = [:]
        for space in sidebar.spaces {
            guard let profile = picks[space.id], !space.isEmpty else { continue }
            if spaces[profile] == nil { order.append(profile) }
            spaces[profile, default: []].append(space)
        }
        return order.map { ($0, spaces[$0]!, spaces[$0]!.count > 1) }
    }

    /// Where each Arc profile's Favorites go: the Safari profile picked for its first imported space, in the order
    /// those spaces come in Arc. An Arc profile with no space imported isn't listed.
    nonisolated static func favoriteTargets(_ sidebar: ArcSidebar, picks: [String: ProfileKey]) -> [(arcProfile: ArcSidebar.ArcProfile, profile: ProfileKey)] {
        var seen = Set<ArcSidebar.ArcProfile>()
        var targets: [(ArcSidebar.ArcProfile, ProfileKey)] = []
        for space in sidebar.spaces {
            guard let profile = picks[space.id], seen.insert(space.profile).inserted else { continue }
            targets.append((space.profile, profile))
        }
        return targets
    }

    /// What `apply` would add, counted without building anything, for the line beside Import.
    nonisolated static func preview(_ sidebar: ArcSidebar, picks: [String: ProfileKey]) -> Outcome {
        var outcome = Outcome()
        var touched = Set<ProfileKey>()
        for group in pinnedGroups(sidebar, picks: picks) {
            for space in group.spaces {
                outcome.pinnedItems += space.pinnedItemCount
                outcome.folders += space.folderCount + (group.shared ? 1 : 0)
            }
            touched.insert(group.profile)
        }
        for target in favoriteTargets(sidebar, picks: picks) {
            let count = sidebar.favorites[target.arcProfile]?.count ?? 0
            outcome.favorites += count
            if count > 0 { touched.insert(target.profile) }
        }
        outcome.profiles = touched.count
        return outcome
    }

    /// Adds the picked spaces to `lists`, in one go (`BookmarkLists.append`). `picks`: each imported space's Safari
    /// profile, by Arc's id for the space; a space not in it isn't imported.
    @discardableResult
    static func apply(_ sidebar: ArcSidebar, picks: [String: ProfileKey], to lists: inout BookmarkLists) -> Outcome {
        let pinned = pinnedGroups(sidebar, picks: picks).map { group -> (ProfileKey, [PinnedNode]) in
            guard group.shared else { return (group.profile, group.spaces.flatMap { $0.pinned.map(pinnedNode) }) }
            return (group.profile, group.spaces.map { space in
                .folder(PinnedFolder(name: space.displayName, isOpen: false, children: space.pinned.map(pinnedNode)))
            })
        }
        let favorites = favoriteTargets(sidebar, picks: picks).map { target in
            (target.profile, (sidebar.favorites[target.arcProfile] ?? []).map { Bookmark(title: $0.title, url: $0.url) })
        }
        lists.append(pinned: pinned, favorites: favorites)
        return preview(sidebar, picks: picks)
    }

    private static func pinnedNode(_ node: ArcSidebar.Node) -> PinnedNode {
        switch node {
        case .link(let link):
            .bookmark(Bookmark(title: link.title, url: link.url))
        case .folder(let name, let children):
            .folder(PinnedFolder(name: name, isOpen: false, children: children.map(pinnedNode)))
        }
    }

    // MARK: - The backup

    /// The name state.json's backup gets before an import: next to it, with the date and time in the name.
    nonisolated static func backupName(at date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "state before Arc import \(format.string(from: date)).json"
    }

    /// Copies state.json next to itself as `name` (with " 2", " 3"… before ".json" if that's taken). Nil when
    /// there's no state.json yet, so nothing to keep. Throws when the copy fails, and then nothing is imported.
    /// Call off the main thread.
    nonisolated static func backUp(stateAt url: URL, as name: String) throws -> URL? {
        let files = FileManager.default
        guard files.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
        let folder = url.deletingLastPathComponent()
        let stem = name.hasSuffix(".json") ? String(name.dropLast(5)) : name
        var target = folder.appending(path: name)
        var number = 2
        while files.fileExists(atPath: target.path(percentEncoded: false)) {
            target = folder.appending(path: "\(stem) \(number).json")
            number += 1
        }
        try files.copyItem(at: url, to: target)
        return target
    }
}
