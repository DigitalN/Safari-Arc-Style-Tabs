import Foundation

// Sync (docs/adr/0001-sync-through-a-folder.md): the rules for combining the Profile's lists of several Macs, kept
// apart from files, AppKit and Safari so Tests/SyncChecks can check them. SyncFolder.swift reads and writes the files,
// and Sync.swift runs it all.
//
// - Each Mac's file (`SyncRecord`) holds every profile's lists as that Mac last combined them, one entry per favorite,
//   pinned item and folder (`SyncItem`), plus the ids deleted and when. An entry has two parts that change on their own:
//   what it is (a name, an address) and where it is (its profile, list, folder and place there), each with when it last
//   changed.
// - What changed on this Mac is found by comparing its lists with its record, the lists as it last combined them (the
//   base): `stamp` gives each change the time it was noticed.
// - Combining takes, for each entry, the latest of each part across every Mac's file. An entry deleted after its latest
//   change stays deleted, so a Mac that hasn't heard of a deletion doesn't bring the item back. Deletions are never
//   dropped from a record.
// - Order within a list or folder is kept as an order key per entry (`OrderKey`): a move changes only the moved entry's.
// - Whether a folder is open isn't in the record: it stays on each Mac (decision 8).
// - Profiles match by Safari's profile id; an id that isn't a profile on this Mac matches by name (`SyncProfileMatch`).

/// Which of a profile's lists an entry is in.
nonisolated enum SyncListKind: String, Codable, Sendable {
    case favorites, pinned
}

/// A favorite, a pinned item or a folder in Pinned, in a Mac's file.
nonisolated struct SyncItem: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case bookmark, folder
    }

    var id: UUID
    var kind: Kind
    /// A bookmark's name, or a folder's.
    var title: String
    /// A bookmark's address. Nil for a folder.
    var url: String?
    var faviconURL: String?
    /// When what it is (its name, address or icon) last changed.
    var editedAt: Date
    /// The profile it's in, as this file's Mac keys it (`ProfileKey.rawValue`).
    var profile: String
    var list: SyncListKind
    /// The folder it's in; nil at the top level, and always for a favorite.
    var parent: UUID?
    /// Where it is among the others in its list or folder (`OrderKey`).
    var order: String
    /// When where it is last changed.
    var movedAt: Date

    var lastChange: Date { max(editedAt, movedAt) }

    func sameContent(as other: SyncItem) -> Bool {
        kind == other.kind && title == other.title && url == other.url && faviconURL == other.faviconURL
    }

    func samePlace(as other: SyncItem) -> Bool {
        profile == other.profile && list == other.list && parent == other.parent && order == other.order
    }

    /// The list or folder it's in.
    var container: SyncContainer { SyncContainer(profile: profile, list: list, parent: parent) }
}

/// A list, or a folder in one.
nonisolated struct SyncContainer: Hashable, Sendable {
    var profile: String
    var list: SyncListKind
    var parent: UUID?
}

/// A profile's name, as the Mac that wrote the file knows it, so a Mac whose Safari gives the profile another id can
/// still match it (decision 5).
nonisolated struct SyncProfileName: Codable, Equatable, Sendable {
    var key: String
    var name: String?
}

/// One Mac's file in the Side Tabs folder, and this Mac's record of its own lists as it last combined them.
nonisolated struct SyncRecord: Equatable, Sendable {
    static let currentFormat = 1

    /// The Mac's own id, which stays when the Mac or the file is renamed (decision 19).
    var mac: UUID
    /// The Mac's name when the file was first made. Only shown, never matched.
    var macName: String
    /// A hash of the hardware the file was last written on (`Sync.deviceID`), so two Macs that got the same `mac` from
    /// Migration Assistant or a Time Machine restore can tell (finding 4 of the review). Never the hardware id itself.
    var device: String?
    var savedAt: Date?
    var profiles: [SyncProfileName]
    var items: [SyncItem]
    /// Ids deleted, and when, by `uuidString`. Never pruned.
    var deleted: [String: Date]

    init(mac: UUID, macName: String, savedAt: Date? = nil, profiles: [SyncProfileName] = [], items: [SyncItem] = [], deleted: [String: Date] = [:]) {
        self.mac = mac
        self.macName = macName
        self.savedAt = savedAt
        self.profiles = profiles
        self.items = items
        self.deleted = deleted
    }

    /// Whether it holds the same lists and deletions: when it was saved, and the Mac's name, don't count.
    func sameLists(as other: SyncRecord) -> Bool {
        items == other.items && deleted == other.deleted && profiles == other.profiles
    }

    var hasLists: Bool { !items.isEmpty }

    func name(of profile: String) -> String? {
        profiles.first { $0.key == profile }?.name
    }

    /// Entries in a fixed order, so a file that didn't change is saved the same, byte for byte.
    mutating func sort() {
        items.sort { a, b in
            (a.profile, a.list.rawValue, a.parent?.uuidString ?? "", a.order, a.id.uuidString)
                < (b.profile, b.list.rawValue, b.parent?.uuidString ?? "", b.order, b.id.uuidString)
        }
        profiles.sort { $0.key < $1.key }
    }
}

extension SyncRecord: Codable {
    private enum CodingKeys: String, CodingKey {
        case format, mac, macName, device, savedAt, profiles, items, deleted
    }

    /// Read key by key and entry by entry (#59): an entry this build can't read is left out and noted, never the whole
    /// file. A file without a Mac id isn't a Side Tabs file and throws.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mac = try container.decode(UUID.self, forKey: .mac)
        let report = decoder.savedFileReport
        macName = container.lenient(String.self, forKey: .macName, report: report) ?? ""
        device = container.lenient(String.self, forKey: .device, report: report)
        savedAt = container.lenient(Date.self, forKey: .savedAt, report: report)
        profiles = container.lenientList(SyncProfileName.self, forKey: .profiles, report: report) ?? []
        items = container.lenientList(SyncItem.self, forKey: .items, report: report) ?? []
        deleted = container.lenient(LenientDictionary<Date>.self, forKey: .deleted, report: report)?.values ?? [:]
        report?.noteCount("profiles", profiles.count)
        report?.noteCount("items", items.count)
        report?.noteCount("deleted", deleted.count)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentFormat, forKey: .format)
        try container.encode(mac, forKey: .mac)
        try container.encode(macName, forKey: .macName)
        try container.encodeIfPresent(device, forKey: .device)
        try container.encodeIfPresent(savedAt, forKey: .savedAt)
        try container.encode(profiles, forKey: .profiles)
        try container.encode(items, forKey: .items)
        try container.encode(deleted, forKey: .deleted)
    }

    /// The file's bytes: sorted keys, so an unchanged record is saved the same.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

// MARK: - Order keys

/// Where an entry is among the others in its list or folder: entries are in the order of their keys (then their ids,
/// should two Macs pick the same key). A key can always be made between two others, so a move or an add changes only
/// its own entry. Keys are digits 0–9 and a–z, never ending in 0.
nonisolated enum OrderKey {
    private static let digits = Array("0123456789abcdefghijklmnopqrstuvwxyz")
    private static let base = 36

    /// A key after `lower` and before `upper` (nil: no bound). `lower` must sort before `upper`. Slightly random, so two
    /// Macs adding at the same place at once rarely pick the same key.
    static func between(_ lower: String?, _ upper: String?) -> String {
        var random = SystemRandomNumberGenerator()
        return between(lower, upper, using: &random)
    }

    static func between<R: RandomNumberGenerator>(_ lower: String?, _ upper: String?, using random: inout R) -> String {
        let a = (lower ?? "").compactMap { digits.firstIndex(of: $0) }
        let b = upper.map { $0.compactMap { digits.firstIndex(of: $0) } }
        var result: [Int] = []
        var lowTight = true, highTight = b != nil
        var i = 0
        while true {
            let lo = lowTight && i < a.count ? a[i] : 0
            let hi = highTight ? (i < b!.count ? b![i] : 0) : base
            if hi - lo >= 2 {
                let digit: Int
                if !highTight {
                    // Adding at the end: small steps, so keys stay short as a list grows.
                    digit = lo + 1 + Int.random(in: 0..<min(2, hi - lo - 1), using: &random)
                } else {
                    let middle = (lo + hi) / 2
                    let spread = max(0, min(middle - lo - 1, hi - middle - 1, 2))
                    digit = middle + Int.random(in: -spread...spread, using: &random)
                }
                result.append(digit)
                break
            }
            // No room at this digit: take the lower one and go a digit deeper.
            let digit = lo
            if lowTight && !(i < a.count) { lowTight = false }
            if highTight && digit < hi { highTight = false }
            if lowTight && digit != a[i] { lowTight = false }
            result.append(digit)
            i += 1
            if i > 64 { break }
        }
        // Never ends in 0 (it can't: the last digit was chosen above lo ≥ 0).
        return String(result.map { digits[$0] })
    }

    /// Keys for `count` entries in a row after `lower` and before `upper`.
    static func sequence(_ count: Int, after lower: String?, before upper: String?) -> [String] {
        var keys: [String] = []
        var previous = lower
        for _ in 0..<count {
            let key = between(previous, upper)
            keys.append(key)
            previous = key
        }
        return keys
    }
}

// MARK: - Profiles

/// Which profile on this Mac another Mac's profile is (decision 5).
nonisolated struct SyncProfileMatch {
    /// This Mac's profiles whose ids are known, by `ProfileKey.rawValue`, with their names. The default profile is
    /// always this Mac's.
    var names: [String: String]

    init(names: [String: String]) {
        self.names = names
    }

    /// The key a profile from a file (with the name that file gives it) has on this Mac: the same key when it's a profile
    /// here; else the one profile here with the same name, unless that file has that profile too; else the same key, and
    /// its lists are kept as they are.
    func localKey(for key: String, name: String?, alsoIn fileKeys: Set<String>) -> String {
        if key == ProfileKey.defaultProfile.rawValue || names[key] != nil { return key }
        guard let name, !name.isEmpty else { return key }
        let matches = names.filter { $0.key != ProfileKey.defaultProfile.rawValue && Self.sameName($0.value, name) }
        guard matches.count == 1, let match = matches.first, !fileKeys.contains(match.key) else { return key }
        return match.key
    }

    /// Profiles' names as Safari's identifiers carry them, which may differ in spacing (`ProfileIdentifiers.sameName`).
    static func sameName(_ a: String, _ b: String) -> Bool {
        a == b || a.filter { !$0.isWhitespace } == b.filter { !$0.isWhitespace }
    }

    /// The record with each entry's profile as this Mac keys it.
    func translated(_ record: SyncRecord) -> SyncRecord {
        let keys = Set(record.items.map(\.profile)).union(record.profiles.map(\.key))
        var map: [String: String] = [:]
        for key in keys {
            map[key] = localKey(for: key, name: record.name(of: key), alsoIn: keys.subtracting([key]))
        }
        guard map.contains(where: { $0.key != $0.value }) else { return record }
        var record = record
        record.items = record.items.map { item in
            var item = item
            item.profile = map[item.profile] ?? item.profile
            return item
        }
        var profiles: [String: SyncProfileName] = [:]
        for profile in record.profiles {
            let key = map[profile.key] ?? profile.key
            if profiles[key] == nil || profile.key == key {
                profiles[key] = SyncProfileName(key: key, name: profile.name)
            }
        }
        record.profiles = Array(profiles.values)
        return record
    }
}

// MARK: - Combining

/// On the main thread, where the lists are: combining a few hundred entries takes a moment. Only reading and writing
/// files happens elsewhere.
enum SyncLists {
    /// Lists combined, and the record to keep and write: the lists as just combined.
    struct Result {
        var lists: BookmarkLists
        var record: SyncRecord
    }

    // MARK: Lists to entries

    /// A list's or folder's contents, in order, flattened.
    private struct Placed {
        var item: SyncItem
        var container: SyncContainer
    }

    private static func placed(_ lists: BookmarkLists) -> [SyncContainer: [SyncItem]] {
        var result: [SyncContainer: [SyncItem]] = [:]
        let epoch = Date(timeIntervalSinceReferenceDate: 0)
        func item(_ id: UUID, _ kind: SyncItem.Kind, title: String, url: String?, icon: String?, _ container: SyncContainer) -> SyncItem {
            SyncItem(id: id, kind: kind, title: title, url: url, faviconURL: icon, editedAt: epoch,
                     profile: container.profile, list: container.list, parent: container.parent, order: "", movedAt: epoch)
        }
        for (profile, favorites) in lists.favorites {
            let container = SyncContainer(profile: profile.rawValue, list: .favorites, parent: nil)
            result[container] = favorites.map { item($0.id, .bookmark, title: $0.title, url: $0.url, icon: $0.faviconURL, container) }
        }
        func add(_ nodes: [PinnedNode], profile: String, parent: UUID?) {
            let container = SyncContainer(profile: profile, list: .pinned, parent: parent)
            var items: [SyncItem] = []
            for node in nodes {
                switch node {
                case .bookmark(let bookmark):
                    items.append(item(bookmark.id, .bookmark, title: bookmark.title, url: bookmark.url, icon: bookmark.faviconURL, container))
                case .folder(let folder):
                    items.append(item(folder.id, .folder, title: folder.name, url: nil, icon: nil, container))
                    add(folder.children, profile: profile, parent: folder.id)
                }
            }
            if !items.isEmpty || parent == nil {
                result[container] = items
            }
        }
        for (profile, tree) in lists.pinned {
            add(tree, profile: profile.rawValue, parent: nil)
        }
        return result
    }

    /// The record of `lists`: each entry's content and place as `base` had them, with their times, where they haven't
    /// changed, and `now` where they have. Ids `base` had that `lists` doesn't are deleted at `now`. Profiles' names come
    /// from `names`, else from `base`.
    static func stamp(_ lists: BookmarkLists, base: SyncRecord, names: [String: String], now: Date) -> SyncRecord {
        let before = Dictionary(base.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var items: [SyncItem] = []
        var present = Set<UUID>()
        for (container, children) in placed(lists) {
            // The entries still in the same container in base, in their order there: the longest run of them still in
            // that order keeps its keys; the rest moved (or are new) and get keys between their neighbours.
            let ordered = children.map { child -> (item: SyncItem, old: SyncItem?) in
                let old = before[child.id].flatMap { $0.container == container && $0.kind == child.kind ? $0 : nil }
                return (child, old)
            }
            let kept = longestOrderedRun(ordered.map { $0.old.map { ($0.order, $0.id.uuidString) } })
            var keys: [String?] = ordered.indices.map { kept.contains($0) ? ordered[$0].old!.order : nil }
            var index = 0
            while index < keys.count {
                guard keys[index] == nil else {
                    index += 1
                    continue
                }
                var end = index
                while end < keys.count, keys[end] == nil { end += 1 }
                let lower = index > 0 ? keys[index - 1] : nil
                let upper = end < keys.count ? keys[end] : nil
                let fresh: [String]
                if let lower, let upper, lower >= upper {
                    // Two Macs picked the same key for neighbours: go after the lower one, before nothing, and let the
                    // entries after it move too, which happens only here.
                    fresh = OrderKey.sequence(end - index, after: lower, before: nil)
                } else {
                    fresh = OrderKey.sequence(end - index, after: lower, before: upper)
                }
                for (offset, key) in fresh.enumerated() {
                    keys[index + offset] = key
                }
                index = end
            }
            // Keys that ended up out of order (only after the same-key case above): those after the break move too.
            var previous: String?
            for position in keys.indices {
                if let last = previous, let key = keys[position], key <= last {
                    keys[position] = OrderKey.between(last, nil)
                }
                previous = keys[position]
            }
            for (position, entry) in ordered.enumerated() {
                var item = entry.item
                present.insert(item.id)
                let anyOld = before[item.id]
                item.order = keys[position]!
                if let anyOld, anyOld.sameContent(as: item) {
                    item.editedAt = anyOld.editedAt
                } else {
                    item.editedAt = now
                }
                if let old = entry.old, old.order == item.order {
                    item.movedAt = old.movedAt
                } else {
                    item.movedAt = now
                }
                items.append(item)
            }
        }
        var deleted = base.deleted
        for id in before.keys where !present.contains(id) {
            let key = id.uuidString
            if deleted[key].map({ $0 < now }) ?? true {
                deleted[key] = now
            }
        }
        var record = SyncRecord(mac: base.mac, macName: base.macName, savedAt: base.savedAt, items: items, deleted: deleted)
        record.profiles = profileNames(for: Set(items.map(\.profile)), names: names, from: [base])
        record.sort()
        return record
    }

    /// The indexes of the longest run of entries (nil: not there before) whose old keys are in order.
    private static func longestOrderedRun(_ keys: [(String, String)?]) -> Set<Int> {
        let indexes = keys.indices.filter { keys[$0] != nil }
        guard !indexes.isEmpty else { return [] }
        var length = [Int](repeating: 1, count: indexes.count)
        var previous = [Int](repeating: -1, count: indexes.count)
        for j in indexes.indices {
            for i in 0..<j where keys[indexes[i]]! < keys[indexes[j]]! && length[i] + 1 > length[j] {
                length[j] = length[i] + 1
                previous[j] = i
            }
        }
        var best = length.indices.max { length[$0] < length[$1] }!
        var run = Set<Int>()
        while best >= 0 {
            run.insert(indexes[best])
            best = previous[best]
        }
        return run
    }

    private static func profileNames(for keys: Set<String>, names: [String: String], from records: [SyncRecord]) -> [SyncProfileName] {
        keys.sorted().map { key in
            let name = names[key] ?? records.lazy.compactMap { $0.name(of: key) }.first
            return SyncProfileName(key: key, name: name)
        }
    }

    // MARK: Combining records

    /// Every entry still there once all `records` are combined: for each id, the latest content and the latest place
    /// among them, unless it was deleted after both. Profiles must already be keyed as this Mac keys them.
    static func merge(_ records: [SyncRecord], mac: UUID, macName: String, names: [String: String]) -> SyncRecord {
        var content: [UUID: SyncItem] = [:]
        var place: [UUID: SyncItem] = [:]
        var deleted: [String: Date] = [:]
        for record in records {
            for (id, at) in record.deleted where deleted[id].map({ at > $0 }) ?? true {
                deleted[id] = at
            }
            for item in record.items {
                if let current = content[item.id] {
                    if (item.editedAt, contentTiebreak(item)) > (current.editedAt, contentTiebreak(current)) {
                        content[item.id] = item
                    }
                } else {
                    content[item.id] = item
                }
                if let current = place[item.id] {
                    if (item.movedAt, placeTiebreak(item)) > (current.movedAt, placeTiebreak(current)) {
                        place[item.id] = item
                    }
                } else {
                    place[item.id] = item
                }
            }
        }
        var items: [SyncItem] = []
        for (id, what) in content {
            guard let where_ = place[id] else { continue }
            var item = what
            item.profile = where_.profile
            item.list = where_.list
            item.parent = where_.parent
            item.order = where_.order
            item.movedAt = where_.movedAt
            if let gone = deleted[id.uuidString], gone >= item.lastChange { continue }
            items.append(item)
        }
        var record = SyncRecord(mac: mac, macName: macName, items: items, deleted: deleted)
        // Newest files first for names this Mac doesn't know.
        let newestFirst = records.sorted { ($0.savedAt ?? .distantPast) > ($1.savedAt ?? .distantPast) }
        record.profiles = profileNames(for: Set(items.map(\.profile)), names: names, from: newestFirst)
        record.sort()
        return record
    }

    private static func contentTiebreak(_ item: SyncItem) -> String {
        "\(item.kind.rawValue)\u{1}\(item.title)\u{1}\(item.url ?? "")\u{1}\(item.faviconURL ?? "")"
    }

    private static func placeTiebreak(_ item: SyncItem) -> String {
        "\(item.profile)\u{1}\(item.list.rawValue)\u{1}\(item.parent?.uuidString ?? "")\u{1}\(item.order)"
    }

    // MARK: Entries to lists

    /// The lists a combined record shows. A folder keeps whether it's open from `open` (this Mac's), and one this Mac
    /// hasn't had yet starts closed. An entry whose folder is gone, or isn't in the same profile's Pinned, goes at the end
    /// of its profile's Pinned top level, and so does a folder that ended up inside itself through two Macs' moves; a
    /// folder never goes in Favorites.
    static func lists(from record: SyncRecord, open: [UUID: Bool]) -> BookmarkLists {
        let byProfile = Dictionary(grouping: record.items, by: \.profile)
        var favorites: [String: [Bookmark]] = [:]
        var trees: [String: [PinnedNode]] = [:]
        func sorted(_ items: [SyncItem]) -> [SyncItem] {
            items.sorted { ($0.order, $0.id.uuidString) < ($1.order, $1.id.uuidString) }
        }
        func bookmark(_ item: SyncItem) -> Bookmark {
            Bookmark(id: item.id, title: item.title, url: item.url ?? "", faviconURL: item.faviconURL)
        }
        for (profile, items) in byProfile {
            favorites[profile] = sorted(items.filter { $0.list == .favorites && $0.kind == .bookmark }).map(bookmark)
            let pinned = items.filter { $0.list == .pinned || $0.kind == .folder }
            let folders = Set(pinned.filter { $0.kind == .folder && $0.list == .pinned }.map(\.id))
            var children: [UUID?: [SyncItem]] = [:]
            var orphans: [SyncItem] = []
            for item in pinned {
                if item.list == .favorites {
                    orphans.append(item)
                } else if let parent = item.parent, !folders.contains(parent) || parent == item.id {
                    orphans.append(item)
                } else {
                    children[item.parent, default: []].append(item)
                }
            }
            var placedIds = Set<UUID>()
            func build(_ items: [SyncItem]) -> [PinnedNode] {
                items.compactMap { item in
                    guard placedIds.insert(item.id).inserted else { return nil }
                    switch item.kind {
                    case .bookmark:
                        return .bookmark(bookmark(item))
                    case .folder:
                        let inside = build(sorted(children[item.id] ?? []))
                        return .folder(PinnedFolder(id: item.id, name: item.title, isOpen: open[item.id] ?? false, children: inside))
                    }
                }
            }
            var tree = build(sorted(children[nil] ?? []))
            tree += build(sorted(orphans))
            // Folders inside each other in a loop are reached from nowhere: the first of them goes to the top level.
            while let loose = sorted(pinned.filter { $0.kind == .folder && !placedIds.contains($0.id) }).first {
                tree += build([loose])
            }
            trees[profile] = tree
        }
        return BookmarkLists(favorites: favorites, bookmarks: [], pinned: [:], pinnedTree: trees)
    }

    /// Each folder's open or closed state in `lists`.
    static func openFolders(in lists: BookmarkLists) -> [UUID: Bool] {
        var open: [UUID: Bool] = [:]
        for tree in lists.pinned.values {
            for folder in tree.allFolders {
                open[folder.id] = folder.isOpen
            }
        }
        return open
    }

    // MARK: Passes

    /// Combines this Mac's lists with what other Macs saved (decision 6): this Mac's changes since `base` are stamped,
    /// every record is matched to this Mac's profiles, and each entry takes its latest content and place.
    ///
    /// `newcomers`: Macs whose files this Mac reads for the first time since it joined the folder. One of them may have
    /// joined before this Mac's file reached it (or this Mac before its file arrived), and then both have the same sites
    /// under different ids. Their entries this Mac doesn't know are matched to its own by address (a Pinned folder by name,
    /// level by level), as when joining (decision 9), and of each pair the one with the lower id is kept, which every Mac
    /// works out the same way.
    static func combine(local: BookmarkLists, base: SyncRecord, others: [SyncRecord], newcomers: Set<UUID> = [],
                        match: SyncProfileMatch, now: Date) -> Result {
        let mine = match.translated(stamp(local, base: base, names: match.names, now: now))
        let theirs = others.map(match.translated)
        let merged = merge([mine] + theirs.filter { !newcomers.contains($0.mac) }, mac: base.mac, macName: base.macName, names: match.names)
        let combined = absorb(theirs.filter { newcomers.contains($0.mac) }, into: merged, names: match.names, now: now)
        return settle(combined, open: openFolders(in: local), names: match.names, now: now)
    }

    /// Merges Macs' files into `merged` one at a time, in the order of their Mac ids, pairing what each holds that
    /// duplicates what's merged so far (`duplicates`): a Mac that joined before seeing the others' files has the same
    /// sites under its own ids. Every Mac keeps the same copy of each pair, the one with the lowest id, and remembers the
    /// other as deleted (S3).
    private static func absorb(_ records: [SyncRecord], into merged: SyncRecord, names: [String: String], now: Date) -> SyncRecord {
        var merged = merged
        for record in records.sorted(by: { $0.mac.uuidString < $1.mac.uuidString }) {
            let found = duplicates(in: record, against: merged)
            let deletions = SyncRecord(mac: record.mac, macName: record.macName, deleted: found.deleted)
            merged = merge([merged, record, deletions], mac: merged.mac, macName: merged.macName, names: names)
            guard !found.reparent.isEmpty else { continue }
            // What was in a folder that lost goes into the one kept, as a move made now, so every Mac's file agrees.
            merged.items = merged.items.map { item in
                guard let parent = item.parent, let kept = found.reparent[parent] else { return item }
                var item = item
                item.parent = kept
                item.movedAt = max(item.movedAt, now)
                return item
            }
        }
        return merged
    }

    /// The entries of a Mac's file read for the first time that duplicate `known` (see `combine`): which of each pair is
    /// deleted, as of its own last change, and which folders' contents go to the folder kept.
    static func duplicates(in newcomer: SyncRecord, against known: SyncRecord) -> (deleted: [String: Date], reparent: [UUID: UUID]) {
        let knownIds = Set(known.items.map(\.id))
        let newIds = Set(newcomer.items.map(\.id))
        let unknown = newcomer.items.filter { !knownIds.contains($0.id) && known.deleted[$0.id.uuidString] == nil }
        let candidates = known.items.filter { !newIds.contains($0.id) }
        var deleted: [String: Date] = [:]
        var reparent: [UUID: UUID] = [:]
        func ordered(_ items: [SyncItem]) -> [SyncItem] {
            items.sorted { ($0.list.rawValue, $0.order, $0.id.uuidString) < ($1.list.rawValue, $1.order, $1.id.uuidString) }
        }
        func pair(_ a: SyncItem, _ b: SyncItem) {
            let (kept, lost) = a.id.uuidString < b.id.uuidString ? (a, b) : (b, a)
            deleted[lost.id.uuidString] = max(deleted[lost.id.uuidString] ?? .distantPast, lost.lastChange)
            if lost.kind == .folder {
                reparent[lost.id] = kept.id
            }
        }
        func pairFolders(_ profile: String, known knownParent: UUID?, new newParent: UUID?) {
            var mine = ordered(candidates.filter { $0.kind == .folder && $0.list == .pinned && $0.profile == profile && $0.parent == knownParent })
            for folder in ordered(unknown.filter { $0.kind == .folder && $0.list == .pinned && $0.profile == profile && $0.parent == newParent }) {
                guard let index = mine.firstIndex(where: { SyncProfileMatch.sameName($0.title, folder.title) }) else { continue }
                let match = mine.remove(at: index)
                pair(match, folder)
                pairFolders(profile, known: match.id, new: folder.id)
            }
        }
        for profile in Set(unknown.map(\.profile)).sorted() {
            pairFolders(profile, known: nil, new: nil)
        }
        var pool: [String: [SyncItem]] = [:]
        for item in ordered(candidates.filter { $0.kind == .bookmark }) {
            pool[item.profile + "\u{1}" + (item.url ?? "").comparableURL, default: []].append(item)
        }
        for item in ordered(unknown.filter { $0.kind == .bookmark }) {
            let key = item.profile + "\u{1}" + (item.url ?? "").comparableURL
            guard var matches = pool[key], !matches.isEmpty else { continue }
            pair(matches.removeFirst(), item)
            pool[key] = matches
        }
        return (deleted, reparent)
    }

    /// The lists `merged` shows, and the record of them: entries that had to move to be shown (a folder gone, a loop)
    /// are stamped as moved now, so every Mac ends up the same.
    private static func settle(_ merged: SyncRecord, open: [UUID: Bool], names: [String: String], now: Date) -> Result {
        let lists = lists(from: merged, open: open)
        var record = stamp(lists, base: merged, names: names, now: now)
        record.profiles = profileNames(for: Set(record.items.map(\.profile)), names: names, from: [merged])
        return Result(lists: lists, record: record)
    }

    /// Joining a folder that has lists while this Mac has its own (decision 9): the folder's arrangement stays, and
    /// what only this Mac had goes at the end of the same profile's list. A favorite or pinned item counts as the folder's
    /// when the folder has the same id, or the same address in that profile's lists. A folder in Pinned counts as the
    /// folder's when it has the same id, or the same name at the same level; what's inside it that only this Mac had goes
    /// at the end inside it.
    static func join(local: BookmarkLists, others: [SyncRecord], mac: UUID, macName: String, match: SyncProfileMatch, now: Date) -> Result {
        let empty = SyncRecord(mac: mac, macName: macName)
        let theirs = others.map(match.translated)
        guard theirs.contains(where: \.hasLists) || !theirs.allSatisfy({ $0.deleted.isEmpty }) else {
            return Result(lists: local, record: stamp(local, base: empty, names: match.names, now: now))
        }
        // The folder's files paired against each other first: Macs in it may have joined before seeing each other's (S3).
        let sorted = theirs.sorted { $0.mac.uuidString < $1.mac.uuidString }
        let merged = absorb(Array(sorted.dropFirst()), into: merge(Array(sorted.prefix(1)), mac: mac, macName: macName, names: match.names),
                            names: match.names, now: now)
        var lists = lists(from: merged, open: openFolders(in: local))
        var taken = Set(lists.all.map(\.id)).union(lists.pinned.values.flatMap(\.allFolders).map(\.id))

        func fresh(_ id: UUID) -> UUID {
            var id = id
            while !taken.insert(id).inserted { id = UUID() }
            return id
        }
        func isDeleted(_ id: UUID) -> Bool { merged.deleted[id.uuidString] != nil }
        let profiles = Set(local.favorites.keys).union(local.pinned.keys).sorted { $0.rawValue < $1.rawValue }
        for profile in profiles {
            let addresses = Set(lists.shown(in: profile).map { $0.url.comparableURL })
            let ids = Set(lists.shown(in: profile).map(\.id))
            // An id the folder has deleted isn't only this Mac's: it stays deleted (decision 6), so it isn't added.
            func isTheirs(_ bookmark: Bookmark) -> Bool {
                ids.contains(bookmark.id) || addresses.contains(bookmark.url.comparableURL) || isDeleted(bookmark.id)
            }
            var newFavorites: [Bookmark] = []
            for favorite in local.items(in: .favorites(profile)) where !isTheirs(favorite) {
                var favorite = favorite
                favorite.id = fresh(favorite.id)
                newFavorites.append(favorite)
            }
            if !newFavorites.isEmpty {
                lists.append(pinned: [], favorites: [(profile, newFavorites)])
            }
            // Pinned: what only this Mac had, level by level.
            func onlyHere(_ nodes: [PinnedNode], into theirLevel: [PinnedNode]) -> (append: [PinnedNode], intoFolders: [(UUID, [PinnedNode])]) {
                var append: [PinnedNode] = []
                var intoFolders: [(UUID, [PinnedNode])] = []
                for node in nodes {
                    switch node {
                    case .bookmark(var bookmark):
                        guard !isTheirs(bookmark) else { continue }
                        bookmark.id = fresh(bookmark.id)
                        append.append(.bookmark(bookmark))
                    case .folder(let folder) where isDeleted(folder.id):
                        // A folder the folder has deleted: what only this Mac had inside it goes at this level.
                        let inner = onlyHere(folder.children, into: theirLevel)
                        append += inner.append
                        intoFolders += inner.intoFolders
                    case .folder(let folder):
                        let theirFolder = theirLevel.allFolders.first { $0.id == folder.id }
                            ?? theirLevel.compactMap { node -> PinnedFolder? in
                                if case .folder(let candidate) = node, SyncProfileMatch.sameName(candidate.name, folder.name) { return candidate }
                                return nil
                            }.first
                        if let theirFolder {
                            let inner = onlyHere(folder.children, into: theirFolder.children)
                            if !inner.append.isEmpty {
                                intoFolders.append((theirFolder.id, inner.append))
                            }
                            intoFolders += inner.intoFolders
                        } else {
                            let inner = onlyHere(folder.children, into: [])
                            var copy = folder
                            copy.id = fresh(folder.id)
                            copy.children = inner.append
                            append.append(.folder(copy))
                        }
                    }
                }
                return (append, intoFolders)
            }
            let theirTree = lists.pinnedTree(of: profile)
            let added = onlyHere(local.pinnedTree(of: profile), into: theirTree)
            for (folder, nodes) in added.intoFolders {
                for node in nodes {
                    lists.insert(node, intoPinnedOf: profile, at: .end(of: folder))
                }
            }
            if !added.append.isEmpty {
                for node in added.append {
                    lists.insert(node, intoPinnedOf: profile, at: .end(of: nil))
                }
            }
        }
        var record = stamp(lists, base: merged, names: match.names, now: now)
        record.profiles = profileNames(for: Set(record.items.map(\.profile)), names: match.names, from: [merged])
        return Result(lists: lists, record: record)
    }
}

extension BookmarkLists {
    /// Whether any profile has anything in Favorites or Pinned, an empty folder included.
    var hasLists: Bool {
        !favorites.isEmpty || pinned.values.contains { !$0.isEmpty }
    }
}
