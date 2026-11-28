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
    struct Outcome: Equatable {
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

    // MARK: - Placement

    /// Adds the picked spaces to `lists`. `picks`: each imported space's Safari profile, by Arc's id for the space;
    /// a space not in it isn't imported.
    @discardableResult
    static func apply(_ sidebar: ArcSidebar, picks: [String: ProfileKey], to lists: inout BookmarkLists) -> Outcome {
        var outcome = Outcome()
        var touched = Set<ProfileKey>()
        let picked = sidebar.spaces.filter { picks[$0.id] != nil }

        // Pinned, profile by profile in the order their first space comes in Arc.
        var targets: [ProfileKey] = []
        for space in picked where !targets.contains(picks[space.id]!) {
            targets.append(picks[space.id]!)
        }
        for profile in targets {
            let spaces = picked.filter { picks[$0.id] == profile && !$0.isEmpty }
            let nodes: [PinnedNode]
            if spaces.count == 1 {
                nodes = spaces[0].pinned.map(pinnedNode)
            } else {
                nodes = spaces.map { space in
                    .folder(PinnedFolder(name: space.displayName, isOpen: false, children: space.pinned.map(pinnedNode)))
                }
            }
            for node in nodes {
                guard lists.insert(node, intoPinnedOf: profile, at: .end(of: nil)) else { continue }
                outcome.pinnedItems += [node].flattenedBookmarks.count
                outcome.folders += [node].allFolders.count
                touched.insert(profile)
            }
        }

        // Favorites, Arc profile by Arc profile in the order their first imported space comes.
        var arcProfiles: [ArcSidebar.ArcProfile] = []
        for space in picked where !arcProfiles.contains(space.profile) {
            arcProfiles.append(space.profile)
        }
        for arcProfile in arcProfiles {
            guard let first = picked.first(where: { $0.profile == arcProfile }), let profile = picks[first.id] else { continue }
            for link in sidebar.favorites[arcProfile] ?? [] {
                let bookmark = Bookmark(title: link.title, url: link.url)
                lists.insert(bookmark, into: .favorites(profile))
                guard lists.bookmark(bookmark.id) != nil else { continue }
                outcome.favorites += 1
                touched.insert(profile)
            }
        }
        outcome.profiles = touched.count
        return outcome
    }

    /// What the Favorites of the picked spaces' Arc profiles would add to each Safari profile, for the preview. The
    /// same rule as `apply`.
    nonisolated static func favoritesCount(_ sidebar: ArcSidebar, picks: [String: ProfileKey]) -> Int {
        var counted = Set<ArcSidebar.ArcProfile>()
        var count = 0
        for space in sidebar.spaces where picks[space.id] != nil && counted.insert(space.profile).inserted {
            count += sidebar.favorites[space.profile]?.count ?? 0
        }
        return count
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
