import Foundation

// Reading Arc's sidebar file for the import from Arc (#87). Arc keeps its sidebar in
// ~/Library/Application Support/Arc/StorableSidebar.json, which it rewrites on every tab change. Side Tabs only
// ever reads it, once when the import window opens and again on Refresh, off the main thread, and never writes to
// it. Kept apart from SwiftUI and the store so Tests/ArcImportChecks can run it on made-up files.
//
// What the file holds, as far as the import needs it:
//
//   {"sidebar": {"containers": [{"global": {}}, {
//       "spaces": [id, {space}, id, {space}, …],
//       "items": [id, {item}, id, {item}, …],
//       "topAppsContainerIDs": [{profile}, id, {profile}, id, …]
//   }]}}
//
// - A space has an `id`, a `title`, a `profile` (`{"default": true}`, or `{"custom": {"_0": {"directoryBasename":
//   "Profile 2", …}}}`) and `containerIDs`, `["unpinned", id, "pinned", id]`, naming the items that hold its
//   unpinned ("Today") tabs and its pinned section.
// - An item has an `id`, a `title` (the name the user gave it in Arc, or null), `childrenIds` in order, and `data`
//   with one key saying what it is: `tab` (`savedURL`, `savedTitle`), `list` (a folder; one with
//   `automaticLiveFolderData` is a live folder Arc fills itself), `splitView` (tabs shown side by side),
//   `itemContainer` (a space's pinned or unpinned section, or an Arc profile's Favorites), and others with no
//   Safari equivalent, such as `easel` and `arcDocument`.
// - `topAppsContainerIDs` pairs each Arc profile with the item holding its Favorites.
//
// The file's shape is checked as it's read: a reference to an item that isn't there, an item reached twice (a
// loop), or a part laid out another way makes the whole file unreadable, so nothing is imported from it. Items the
// reader knows but Safari has no equivalent for, links that aren't http or https, and kinds of item it doesn't
// know are skipped, and listed.

/// What came out of Arc's file.
nonisolated struct ArcSidebar: Equatable, Sendable {
    /// Every space, in Arc's order.
    var spaces: [Space]
    /// Each Arc profile's Favorites, flattened (Favorites have no folders in Side Tabs): its tabs in Arc's order,
    /// with those inside folders and split views in place of them.
    var favorites: [ArcProfile: [Link]]
    /// What each Arc profile's Favorites had that doesn't come in.
    var skippedFavorites: [ArcProfile: [Skipped]]

    /// An Arc profile. Arc's default profile, or another by the folder Arc keeps it in, which stays the same when
    /// the profile is renamed.
    struct ArcProfile: Hashable, Sendable, Comparable {
        /// "default", or "custom:" and the profile's folder name.
        let rawValue: String
        static let defaultProfile = ArcProfile(rawValue: "default")
        static func < (a: ArcProfile, b: ArcProfile) -> Bool { a.rawValue < b.rawValue }
    }

    /// A link that comes in as a bookmark.
    struct Link: Equatable, Sendable {
        var title: String
        var url: String
    }

    /// An entry of a space's pinned section.
    indirect enum Node: Equatable, Sendable {
        case link(Link)
        case folder(name: String, children: [Node])
    }

    /// Something that doesn't come in, and why.
    struct Skipped: Equatable, Sendable {
        /// What Arc calls it, for the preview.
        var title: String
        var reason: SkipReason
        /// The tabs it held, at any depth, which don't come in either: for an item of a kind the reader doesn't
        /// know, or one with no Safari equivalent, so nothing goes missing without the preview saying so.
        var tabsInside = 0

        /// For the preview: why, and what it held.
        var label: String {
            switch tabsInside {
            case 0: reason.label
            case 1: "\(reason.label), 1 tab inside"
            default: "\(reason.label), \(tabsInside) tabs inside"
            }
        }
    }

    enum SkipReason: Equatable, Sendable {
        /// A link that isn't http or https (a file, an app's page, a `chrome://` page and the like).
        case notWeb
        /// A tab with no link saved.
        case noLink
        /// A folder Arc fills itself, from GitHub and the like.
        case liveFolder
        /// An Arc kind with no Safari equivalent: a note, an easel and the like. The kind as Arc's file names it.
        case noSafariEquivalent(String)
        /// A kind of item the reader doesn't know.
        case unknown(String)

        /// For the preview.
        var label: String {
            switch self {
            case .notWeb: "not a web page"
            case .noLink: "no link"
            case .liveFolder: "live folder"
            case .noSafariEquivalent(let kind): ArcSidebar.kindNames[kind] ?? kind
            case .unknown: "not something Side Tabs knows"
            }
        }
    }

    /// One Arc space.
    struct Space: Equatable, Sendable, Identifiable {
        /// Arc's id for the space.
        var id: String
        var name: String
        var profile: ArcProfile
        /// Its pinned section, in order, at any depth.
        var pinned: [Node]
        /// What its pinned section had that doesn't come in, in order.
        var skipped: [Skipped]
        /// How many tabs its unpinned ("Today") section has, at any depth, those inside skipped items too. They don't
        /// come in.
        var unpinnedCount: Int

        /// Pinned items in the pinned section, at any depth.
        var pinnedItemCount: Int { pinned.linkCount }
        /// Folders in the pinned section, at any depth.
        var folderCount: Int { pinned.folderCount }
        /// Whether anything of it would come in.
        var isEmpty: Bool { pinned.isEmpty }
        /// Its name, or "Arc space with no name" for one with none: in the preview, and on its folder when it shares
        /// a profile.
        var displayName: String { name.isEmpty ? "Arc space with no name" : name }
    }

    /// Why the file couldn't be read. The reasons go to the log, never anything from the file.
    enum ReadError: Error, Equatable, Sendable, CustomStringConvertible {
        /// Not JSON at all: cut off mid-save, perhaps.
        case notJSON
        /// JSON, but laid out in a way the reader doesn't know.
        case unrecognized(String)

        var description: String {
            switch self {
            case .notJSON: "not JSON"
            case .unrecognized(let what): what
            }
        }
    }

    /// Names for the preview of Arc kinds with no Safari equivalent.
    static let kindNames: [String: String] = [
        "easel": "easel",
        "arcDocument": "note"
    ]

    /// Arc kinds the reader knows to have no Safari equivalent. Any other kind it doesn't know is skipped too, as
    /// unknown.
    static let kindsWithoutEquivalent: Set<String> = ["easel", "arcDocument"]

    /// How deep items can be: an item in a space's pinned section is at depth 1, one in a folder there at 2, and so
    /// on. Deeper than this, the file is taken as unreadable. Each folder adds three levels to state.json, which
    /// JSONEncoder can't write past 512, and the reading recurses; 64 is well inside both.
    static let maxDepth = 64

    // MARK: - Reading

    /// Reads Arc's file from `data`. Throws `ReadError` when it isn't a file the reader recognises.
    static func parse(_ data: Data) throws -> ArcSidebar {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ReadError.notJSON
        }
        var reader = Reader()
        return try reader.read(root)
    }

    private struct Reader {
        var items: [String: [String: Any]] = [:]
        /// Every item taken so far. One reached twice is a loop, or two parents sharing it.
        var taken: Set<String> = []

        mutating func read(_ root: Any) throws -> ArcSidebar {
            guard let root = root as? [String: Any],
                  let sidebar = root["sidebar"] as? [String: Any],
                  let containers = sidebar["containers"] as? [Any] else {
                throw ReadError.unrecognized("no sidebar containers")
            }
            let withSpaces = containers.compactMap { $0 as? [String: Any] }.filter { $0["spaces"] != nil }
            guard withSpaces.count == 1, let container = withSpaces.first else {
                throw ReadError.unrecognized("\(withSpaces.count) containers with spaces")
            }
            items = try Self.entries(container["items"], "items")
            let spaceEntries = try Self.orderedEntries(container["spaces"], "spaces")

            // Favorites first, by Arc profile, so a read always goes the same way.
            var favorites: [ArcProfile: [Link]] = [:]
            var skippedFavorites: [ArcProfile: [Skipped]] = [:]
            for (profile, id) in try Self.topApps(container["topAppsContainerIDs"]) {
                guard favorites[profile] == nil else {
                    throw ReadError.unrecognized("an Arc profile with two Favorites")
                }
                var skipped: [Skipped] = []
                let nodes = try children(ofContainer: id, skipped: &skipped)
                favorites[profile] = nodes.flattenedLinks
                skippedFavorites[profile] = skipped.isEmpty ? nil : skipped
            }

            var spaces: [Space] = []
            var spaceIds = Set<String>()
            for space in spaceEntries {
                guard let id = space["id"] as? String, spaceIds.insert(id).inserted else {
                    throw ReadError.unrecognized("a space without an id, or two with one")
                }
                let name: String
                switch space["title"] {
                case let title as String: name = title
                case nil, is NSNull: name = ""
                default: throw ReadError.unrecognized("a space's name isn't text")
                }
                let profile = try Self.profile(space["profile"])
                let sections = try Self.sections(of: space)
                var skipped: [Skipped] = []
                let pinned = try children(ofContainer: sections.pinned, skipped: &skipped)
                var ignored: [Skipped] = []
                let unpinned = try sections.unpinned.map { try children(ofContainer: $0, skipped: &ignored) } ?? []
                spaces.append(Space(
                    id: id,
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    profile: profile,
                    pinned: pinned,
                    skipped: skipped,
                    unpinnedCount: unpinned.linkCount + ignored.tabCount
                ))
            }
            return ArcSidebar(spaces: spaces, favorites: favorites, skippedFavorites: skippedFavorites)
        }

        /// The children of a section: a space's pinned or unpinned part, or an Arc profile's Favorites.
        mutating func children(ofContainer id: String, skipped: inout [Skipped]) throws -> [Node] {
            let item = try take(id)
            guard Self.kind(of: item).kind == "itemContainer" else {
                throw ReadError.unrecognized("a section that isn't a container")
            }
            return try nodes(Self.childIds(of: item), depth: 1, skipped: &skipped)
        }

        /// The items `ids`, each at `depth`.
        mutating func nodes(_ ids: [String], depth: Int, skipped: inout [Skipped]) throws -> [Node] {
            guard ids.isEmpty || depth <= ArcSidebar.maxDepth else { throw ReadError.unrecognized("nested too deep") }
            var nodes: [Node] = []
            for id in ids {
                nodes += try self.node(id, depth: depth, skipped: &skipped)
            }
            return nodes
        }

        /// What one item becomes: a link, a folder, a split view's tabs side by side, or nothing (skipped).
        mutating func node(_ id: String, depth: Int, skipped: inout [Skipped]) throws -> [Node] {
            let item = try take(id)
            let (kind, data) = Self.kind(of: item)
            let given = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let children = try Self.childIds(of: item)
            switch kind {
            case "tab":
                let url = (data["savedURL"] as? String) ?? ""
                let saved = (data["savedTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let title = !given.isEmpty ? given : !saved.isEmpty ? saved : Self.fallbackTitle(url)
                // A tab has no children; any it lists are still checked, so a loop through one is caught.
                var ignored: [Skipped] = []
                _ = try nodes(children, depth: depth + 1, skipped: &ignored)
                guard !url.isEmpty else {
                    skipped.append(Skipped(title: title, reason: .noLink))
                    return []
                }
                guard Self.isWeb(url) else {
                    skipped.append(Skipped(title: title, reason: .notWeb))
                    return []
                }
                return [.link(Link(title: title, url: url))]
            case "list":
                let name = given.isEmpty ? "Folder" : given
                if data["automaticLiveFolderData"] != nil {
                    var ignored: [Skipped] = []
                    _ = try nodes(children, depth: depth + 1, skipped: &ignored)
                    skipped.append(Skipped(title: name, reason: .liveFolder))
                    return []
                }
                return [.folder(name: name, children: try nodes(children, depth: depth + 1, skipped: &skipped))]
            case "splitView":
                // Its tabs, side by side, where it was.
                return try nodes(children, depth: depth + 1, skipped: &skipped)
            case "itemContainer":
                throw ReadError.unrecognized("a container inside a section")
            case "":
                throw ReadError.unrecognized("an item that doesn't say what it is")
            default:
                var ignored: [Skipped] = []
                let inside = try nodes(children, depth: depth + 1, skipped: &ignored)
                let title = given.isEmpty ? (ArcSidebar.kindNames[kind] ?? "Item") : given
                let reason: SkipReason = ArcSidebar.kindsWithoutEquivalent.contains(kind) ? .noSafariEquivalent(kind) : .unknown(kind)
                skipped.append(Skipped(title: title, reason: reason, tabsInside: inside.linkCount + ignored.tabCount))
                return []
            }
        }

        /// The item with this id, which mustn't have been taken before.
        mutating func take(_ id: String) throws -> [String: Any] {
            guard let item = items[id] else { throw ReadError.unrecognized("a reference to an item that isn't there") }
            guard taken.insert(id).inserted else { throw ReadError.unrecognized("an item reached twice") }
            return item
        }

        // MARK: Parts of the file

        /// `[id, {…}, id, {…}, …]` → each object by its id, which must match the id before it.
        static func entries(_ value: Any?, _ part: String) throws -> [String: [String: Any]] {
            var byId: [String: [String: Any]] = [:]
            for entry in try orderedEntries(value, part) {
                guard let id = entry["id"] as? String, byId.updateValue(entry, forKey: id) == nil else {
                    throw ReadError.unrecognized("\(part): an entry without an id, or two with one")
                }
            }
            return byId
        }

        /// `[id, {…}, id, {…}, …]` → the objects in order.
        static func orderedEntries(_ value: Any?, _ part: String) throws -> [[String: Any]] {
            guard let list = value as? [Any], list.count % 2 == 0 else {
                throw ReadError.unrecognized("\(part) isn't a list of pairs")
            }
            return try stride(from: 0, to: list.count, by: 2).map { index in
                guard let id = list[index] as? String, let entry = list[index + 1] as? [String: Any],
                      entry["id"] as? String == id else {
                    throw ReadError.unrecognized("\(part): a pair that isn't an id and its entry")
                }
                return entry
            }
        }

        /// `[{profile}, id, {profile}, id, …]`. A file without it has no Favorites.
        static func topApps(_ value: Any?) throws -> [(ArcProfile, String)] {
            guard let value else { return [] }
            guard let list = value as? [Any], list.count % 2 == 0 else {
                throw ReadError.unrecognized("Favorites aren't a list of pairs")
            }
            return try stride(from: 0, to: list.count, by: 2).map { index in
                guard let id = list[index + 1] as? String else {
                    throw ReadError.unrecognized("Favorites without a container")
                }
                return (try profile(list[index]), id)
            }
            .sorted { $0.0 < $1.0 }
        }

        static func profile(_ value: Any?) throws -> ArcProfile {
            guard let profile = value as? [String: Any], profile.count == 1 else {
                throw ReadError.unrecognized("a profile laid out another way")
            }
            if let isDefault = profile["default"] as? Bool, isDefault {
                return .defaultProfile
            }
            if let custom = profile["custom"] as? [String: Any], let inner = custom["_0"] as? [String: Any],
               let folder = inner["directoryBasename"] as? String, !folder.isEmpty {
                return ArcProfile(rawValue: "custom:" + folder)
            }
            throw ReadError.unrecognized("a profile laid out another way")
        }

        /// The ids of a space's pinned and unpinned sections, from `containerIDs` (`["unpinned", id, "pinned",
        /// id]`), or else `newContainerIDs` (`[{"unpinned": …}, id, {"pinned": {}}, id]`).
        static func sections(of space: [String: Any]) throws -> (pinned: String, unpinned: String?) {
            var sections: [String: String] = [:]
            if let list = space["containerIDs"] as? [Any] {
                guard list.count % 2 == 0 else { throw ReadError.unrecognized("a space's sections aren't pairs") }
                for index in stride(from: 0, to: list.count, by: 2) {
                    guard let name = list[index] as? String, let id = list[index + 1] as? String else {
                        throw ReadError.unrecognized("a space's sections aren't pairs")
                    }
                    sections[name] = id
                }
            } else if let list = space["newContainerIDs"] as? [Any] {
                guard list.count % 2 == 0 else { throw ReadError.unrecognized("a space's sections aren't pairs") }
                for index in stride(from: 0, to: list.count, by: 2) {
                    guard let name = (list[index] as? [String: Any])?.keys.first, let id = list[index + 1] as? String else {
                        throw ReadError.unrecognized("a space's sections aren't pairs")
                    }
                    sections[name] = id
                }
            }
            guard let pinned = sections["pinned"] else { throw ReadError.unrecognized("a space without a pinned section") }
            return (pinned, sections["unpinned"])
        }

        /// What an item is: the one key of its `data`, and what's under it.
        static func kind(of item: [String: Any]) -> (kind: String, data: [String: Any]) {
            guard let data = item["data"] as? [String: Any], data.count == 1, let kind = data.keys.first else {
                return ("", [:])
            }
            return (kind, data[kind] as? [String: Any] ?? [:])
        }

        static func childIds(of item: [String: Any]) throws -> [String] {
            guard let value = item["childrenIds"] else { return [] }
            guard let ids = value as? [String] else { throw ReadError.unrecognized("children that aren't ids") }
            return ids
        }

        static func isWeb(_ url: String) -> Bool {
            guard let scheme = URLComponents(string: url)?.scheme?.lowercased() else { return false }
            return scheme == "http" || scheme == "https"
        }

        /// For a tab with no name in Arc: its site, as a link dragged into the sidebar is named.
        static func fallbackTitle(_ url: String) -> String {
            URL(string: url)?.host() ?? (url.isEmpty ? "Tab" : url)
        }
    }
}

extension Array where Element == ArcSidebar.Skipped {
    /// The skipped tabs among these, and those inside skipped items.
    nonisolated var tabCount: Int {
        reduce(0) { count, skipped in
            switch skipped.reason {
            case .notWeb, .noLink: count + 1
            case .liveFolder, .noSafariEquivalent, .unknown: count + skipped.tabsInside
            }
        }
    }
}

extension Array where Element == ArcSidebar.Node {
    /// Links at any depth.
    nonisolated var linkCount: Int {
        reduce(0) { count, node in
            switch node {
            case .link: count + 1
            case .folder(_, let children): count + children.linkCount
            }
        }
    }

    /// Folders at any depth.
    nonisolated var folderCount: Int {
        reduce(0) { count, node in
            switch node {
            case .link: count
            case .folder(_, let children): count + 1 + children.folderCount
            }
        }
    }

    /// The links in order, with each folder's in its place.
    nonisolated var flattenedLinks: [ArcSidebar.Link] {
        flatMap { node -> [ArcSidebar.Link] in
            switch node {
            case .link(let link): [link]
            case .folder(_, let children): children.flattenedLinks
            }
        }
    }
}

// MARK: - Reading the file

/// What a read of Arc's file found.
nonisolated enum ArcFileRead: Equatable, Sendable {
    case read(ArcSidebar)
    /// The bytes differed between reads: Arc is writing the file. Refresh reads it again.
    case saving
    /// It isn't a file the reader recognises: not JSON, or laid out another way. Nothing is imported.
    case unreadable(String)
    /// It's there but couldn't be opened (no permission, say).
    case cannotOpen
    /// There's no file.
    case missing
}

nonisolated enum ArcFile {
    /// Where Arc keeps its sidebar.
    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Arc/StorableSidebar.json")
    }

    /// Whether there's an Arc file to import from. A quick look, fine on the main thread.
    static func exists(at url: URL = defaultURL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    /// How many times a read is tried while the file changes or can't be parsed, and how long it waits between.
    static let attempts = 4
    static let pause: TimeInterval = 0.15

    /// Reads the file. Call on a dispatch queue, not in a Swift task: it reads twice and compares, since a read can
    /// catch Arc mid-save, and waits briefly (blocking its thread) before trying again while the two differ, the
    /// file isn't JSON (cut off, perhaps) or it won't open. `load` stands in for the file in the checks.
    static func read(at url: URL = defaultURL, attempts: Int = ArcFile.attempts, pause: TimeInterval = ArcFile.pause,
                     load: (URL) throws -> Data = { try Data(contentsOf: $0) }) -> ArcFileRead {
        var changed = false
        var couldNotOpen = false
        for attempt in 0..<max(attempts, 1) {
            if attempt > 0 {
                Thread.sleep(forTimeInterval: pause)
            }
            let first: Data
            let second: Data
            do {
                first = try load(url)
                second = try load(url)
            } catch {
                if !exists(at: url) { return .missing }
                couldNotOpen = true
                continue
            }
            couldNotOpen = false
            guard first == second else {
                changed = true
                continue
            }
            do {
                return .read(try ArcSidebar.parse(first))
            } catch ArcSidebar.ReadError.notJSON {
                continue
            } catch {
                // Read the same twice and laid out in a way the reader doesn't know: trying again won't help.
                return .unreadable(String(describing: error))
            }
        }
        // "Saving" only when the bytes were seen to change; a file that's the same every time and won't parse is
        // just unreadable.
        if changed { return .saving }
        return couldNotOpen ? .cannotOpen : .unreadable(ArcSidebar.ReadError.notJSON.description)
    }
}
