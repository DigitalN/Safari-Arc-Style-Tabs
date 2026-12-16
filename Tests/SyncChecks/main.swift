import Foundation
import Observation

// Checks for Sync (docs/adr/0001-sync-through-a-folder.md): combining the Profile's lists of several Macs
// (SyncLists.swift), the Side Tabs folder's files (SyncFolder.swift), and passes run against a folder (Sync.swift), with
// made-up files from "other Macs". Run with scripts/run-checks.sh. Every folder here is a temporary one: nothing reads or
// writes Documents, the real Side Tabs folder, or ~/Library/Application Support/Side Tabs.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

let root = FileManager.default.temporaryDirectory.appending(path: "side-tabs-sync-checks-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

func t(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds) }

func bookmark(_ title: String, _ url: String) -> Bookmark { Bookmark(title: title, url: url) }

func folder(_ name: String, open: Bool = false, _ children: [PinnedNode]) -> PinnedNode {
    .folder(PinnedFolder(name: name, isOpen: open, children: children))
}

func lists(favorites: [String: [Bookmark]] = [:], pinned: [String: [PinnedNode]] = [:]) -> BookmarkLists {
    BookmarkLists(favorites: favorites, bookmarks: [], pinned: [:], pinnedTree: pinned)
}

/// A profile's lists as text: `Mail, News | Docs, Work[Jira, Wiki[]]`. Titles only; open or closed isn't shown.
func shape(_ lists: BookmarkLists, _ profile: String = "default") -> String {
    func tree(_ nodes: [PinnedNode]) -> String {
        nodes.map { node in
            switch node {
            case .bookmark(let bookmark): bookmark.title
            case .folder(let folder): "\(folder.name)[\(tree(folder.children))]"
            }
        }.joined(separator: ", ")
    }
    let key = ProfileKey(rawValue: profile)
    return lists.items(in: .favorites(key)).map(\.title).joined(separator: ", ") + " | " + tree(lists.pinnedTree(of: key))
}

func id(_ title: String, in lists: BookmarkLists) -> UUID {
    if let bookmark = lists.all.first(where: { $0.title == title }) { return bookmark.id }
    guard let found = lists.pinned.values.flatMap(\.allFolders).first(where: { $0.name == title }) else { fatalError("no \(title) in \(shape(lists))") }
    return found.id
}

/// A made-up Mac: its lists and its record (the lists as it last combined them).
struct Mac {
    var lists: BookmarkLists
    var record: SyncRecord
    var names: [String: String] = [:]

    init(_ name: String, lists: BookmarkLists = BookmarkLists(), names: [String: String] = [:]) {
        self.lists = lists
        self.record = SyncRecord(mac: UUID(), macName: name)
        self.names = names
    }

    var match: SyncProfileMatch { SyncProfileMatch(names: names) }

    /// Joins a folder holding `others`, as at first launch (decision 9).
    mutating func join(_ others: [SyncRecord], at time: Date) {
        let result = SyncLists.join(local: lists, others: others, mac: record.mac, macName: record.macName, match: match, now: time)
        lists = result.lists
        record = result.record
    }

    /// A pass: combines with the other Macs' files.
    mutating func combine(_ others: [SyncRecord], at time: Date) {
        let result = SyncLists.combine(local: lists, base: record, others: others, match: match, now: time)
        lists = result.lists
        record = result.record
    }

    /// Records this Mac's own changes, as a pass with nothing else in the folder does (offline, say).
    mutating func stamp(at time: Date) {
        combine([], at: time)
    }
}

// MARK: - Order keys

do {
    var keys = ["", nil] as [String?]
    var random = SystemRandomNumberGenerator()
    var ok = true
    // Keys between keys, at random places, many times: always strictly between, never ending in 0.
    var list: [String] = []
    for _ in 0..<2000 {
        let index = Int.random(in: 0...list.count, using: &random)
        let lower = index > 0 ? list[index - 1] : nil
        let upper = index < list.count ? list[index] : nil
        let key = OrderKey.between(lower, upper)
        if let lower, !(lower < key) { ok = false }
        if let upper, !(key < upper) { ok = false }
        if key.hasSuffix("0") || key.isEmpty { ok = false }
        list.insert(key, at: index)
    }
    check(ok, "an order key is always between its neighbours, and never ends in 0")
    check(list == list.sorted(), "keys made between neighbours keep the list in order")
    // Adding at the end, as most adds do, keeps keys short.
    var last: String?
    for _ in 0..<200 {
        last = OrderKey.between(last, nil)
    }
    check((last?.count ?? 99) <= 12, "200 adds at the end make keys of at most 12 characters, not \(last?.count ?? 0)")
    keys.removeAll()
}

// MARK: - Offline edits on two Macs

do {
    var a = Mac("MacBook Air", lists: lists(
        favorites: ["default": [bookmark("Mail", "https://mail.example"), bookmark("News", "https://news.example")]],
        pinned: ["default": [.bookmark(bookmark("Docs", "https://docs.example")),
                             folder("Work", [.bookmark(bookmark("Jira", "https://jira.example")), .bookmark(bookmark("Wiki", "https://wiki.example"))]),
                             .bookmark(bookmark("Old", "https://old.example"))]]))
    a.join([], at: t(0))
    check(a.record.items.count == 7, "the first Mac's file holds every favorite, pinned item and folder")
    var b = Mac("iMac")
    b.join([a.record], at: t(1))
    check(shape(b.lists) == shape(a.lists), "a Mac with no lists of its own takes the folder's: \(shape(b.lists))")

    // Offline: A renames Mail and adds a favorite; B moves Docs into Work, removes Old, and renames Wiki.
    a.lists.update(id("Mail", in: a.lists)) { $0.title = "Inbox" }
    a.lists.insert(bookmark("Maps", "https://maps.example"), into: .favorites(.defaultProfile))
    a.stamp(at: t(10))
    b.lists.movePinned(id("Docs", in: b.lists), in: .defaultProfile, to: PinnedPlace(parent: id("Work", in: b.lists), index: 0))
    b.lists.remove(id("Old", in: b.lists))
    b.lists.update(id("Wiki", in: b.lists)) { $0.title = "Handbook" }
    b.stamp(at: t(11))

    // Back online, in either order.
    a.combine([b.record], at: t(20))
    b.combine([a.record], at: t(21))
    let expected = "Inbox, News, Maps | Work[Docs, Jira, Handbook]"
    check(shape(a.lists) == expected, "offline edits on two Macs both arrive on the first: \(shape(a.lists))")
    check(shape(b.lists) == expected, "offline edits on two Macs both arrive on the second: \(shape(b.lists))")
    a.combine([b.record], at: t(22))
    check(shape(a.lists) == expected, "combining again changes nothing")
    let before = a.record
    a.combine([b.record], at: t(23))
    check(a.record == before, "a pass with nothing new leaves the record as it was, so the file isn't written again")

    // The same item renamed on both: the later rename wins.
    a.lists.update(id("Inbox", in: a.lists)) { $0.title = "Inbox (A)" }
    a.stamp(at: t(30))
    b.lists.update(id("Inbox", in: b.lists)) { $0.title = "Inbox (B)" }
    b.stamp(at: t(31))
    a.combine([b.record], at: t(40))
    b.combine([a.record], at: t(41))
    check(shape(a.lists).hasPrefix("Inbox (B)") && shape(b.lists).hasPrefix("Inbox (B)"), "the later of two renames wins on both Macs")

    // The same item moved on both: the later move wins; a rename on one and a move on the other both stay.
    a.lists.move(id("News", in: a.lists), to: .favorites(.defaultProfile), at: 0)
    a.stamp(at: t(50))
    let news = id("News", in: b.lists)
    b.lists.update(news) { $0.title = "Headlines" }
    b.lists.move(news, to: .pinned(.defaultProfile), at: 0)
    b.stamp(at: t(51))
    a.combine([b.record], at: t(60))
    b.combine([a.record], at: t(61))
    check(shape(a.lists) == "Inbox (B), Maps | Headlines, Work[Docs, Jira, Handbook]", "the later move wins, and a rename elsewhere stays: \(shape(a.lists))")
    check(shape(b.lists) == shape(a.lists), "both Macs end up the same after moves and renames: \(shape(b.lists))")

    // Both add at the end of the same list at once: both items stay, in the same order on both Macs.
    a.lists.insert(bookmark("From A", "https://a.example"), into: .favorites(.defaultProfile))
    a.stamp(at: t(70))
    b.lists.insert(bookmark("From B", "https://b.example"), into: .favorites(.defaultProfile))
    b.stamp(at: t(71))
    a.combine([b.record], at: t(80))
    b.combine([a.record], at: t(81))
    check(a.lists.items(in: .favorites(.defaultProfile)).count == 4, "two adds at once both stay")
    check(shape(a.lists) == shape(b.lists), "two adds at once come out in the same order on both Macs")

    // A third Mac that was offline the whole time, with only the first file it saw.
    var c = Mac("Mac mini")
    c.join([before], at: t(5))
    c.combine([a.record, b.record], at: t(90))
    check(shape(c.lists) == shape(a.lists), "a third Mac catches up with both: \(shape(c.lists))")
}

// MARK: - A deletion against an edit

do {
    var a = Mac("A", lists: lists(favorites: ["default": [bookmark("Mail", "https://mail.example"), bookmark("News", "https://news.example")]]))
    a.join([], at: t(0))
    var b = Mac("B")
    b.join([a.record], at: t(1))
    let stale = a.record

    // B renames Mail, then A deletes it: the deletion is later and wins.
    b.lists.update(id("Mail", in: b.lists)) { $0.title = "Inbox" }
    b.stamp(at: t(10))
    a.lists.remove(id("Mail", in: a.lists))
    a.stamp(at: t(11))
    a.combine([b.record], at: t(20))
    b.combine([a.record], at: t(21))
    check(shape(a.lists) == "News | " && shape(b.lists) == "News | ", "a deletion after an edit wins on both Macs: \(shape(b.lists))")
    check(a.record.deleted.count == 1, "the deletion is remembered, with when it happened")

    // A Mac that never heard of the deletion doesn't bring the item back.
    var c = Mac("C")
    c.join([stale], at: t(2))
    check(shape(c.lists) == "Mail, News | ", "the third Mac had Mail")
    c.combine([a.record, b.record], at: t(30))
    check(shape(c.lists) == "News | ", "a Mac that hadn't heard of the deletion loses the item too, rather than bringing it back")
    a.combine([b.record, c.record], at: t(31))
    check(shape(a.lists) == "News | ", "and its file doesn't bring it back to the others")

    // An edit after a deletion wins: the item comes back with the edit.
    var d = Mac("D", lists: lists(favorites: ["default": [bookmark("Maps", "https://maps.example")]]))
    d.join([], at: t(40))
    var e = Mac("E")
    e.join([d.record], at: t(41))
    d.lists.remove(id("Maps", in: d.lists))
    d.stamp(at: t(50))
    e.lists.update(id("Maps", in: e.lists)) { $0.title = "Atlas" }
    e.stamp(at: t(51))
    d.combine([e.record], at: t(60))
    e.combine([d.record], at: t(61))
    check(shape(d.lists) == "Atlas | " && shape(e.lists) == "Atlas | ", "an edit after a deletion brings the item back, edited, on both Macs")

    // Deletions are never dropped from a record.
    d.combine([e.record], at: t(70))
    check(d.record.deleted[id("Atlas", in: d.lists).uuidString] != nil, "a deletion stays in the record even once an edit wins")
}

// MARK: - Moves into and out of folders

do {
    var a = Mac("A", lists: lists(pinned: ["default": [
        .bookmark(bookmark("One", "https://1.example")),
        folder("Folder", [.bookmark(bookmark("Two", "https://2.example")), folder("Inner", [.bookmark(bookmark("Three", "https://3.example"))])]),
        .bookmark(bookmark("Four", "https://4.example")),
    ]]))
    a.join([], at: t(0))
    var b = Mac("B")
    b.join([a.record], at: t(1))

    // A moves One into Inner and Two out to the top; B moves Four into Folder.
    let profile = ProfileKey.defaultProfile
    a.lists.movePinned(id("One", in: a.lists), in: profile, to: PinnedPlace(parent: id("Inner", in: a.lists), index: 0))
    a.lists.movePinned(id("Two", in: a.lists), in: profile, to: PinnedPlace(parent: nil, index: 0))
    a.stamp(at: t(10))
    b.lists.movePinned(id("Four", in: b.lists), in: profile, to: PinnedPlace(parent: id("Folder", in: b.lists), index: .max))
    b.stamp(at: t(11))
    a.combine([b.record], at: t(20))
    b.combine([a.record], at: t(21))
    let expected = " | Two, Folder[Inner[One, Three], Four]"
    check(shape(a.lists) == expected && shape(b.lists) == expected, "moves into and out of folders on two Macs all arrive: \(shape(a.lists)) / \(shape(b.lists))")

    // A deletes Folder (and everything in it); B meanwhile puts Two into Folder's Inner: Two was moved after the
    // deletion, so it stays, at the end of the top level.
    a.lists.removeFolder(id("Folder", in: a.lists))
    a.stamp(at: t(30))
    b.lists.movePinned(id("Two", in: b.lists), in: profile, to: PinnedPlace(parent: id("Inner", in: b.lists), index: .max))
    b.stamp(at: t(31))
    a.combine([b.record], at: t(40))
    b.combine([a.record], at: t(41))
    check(shape(a.lists) == " | Two" && shape(b.lists) == " | Two", "an item moved into a folder deleted on another Mac goes to the top level: \(shape(a.lists)) / \(shape(b.lists))")

    // Two Macs put two folders in each other: neither is lost, and both Macs show the same.
    var c = Mac("C", lists: lists(pinned: ["default": [folder("X", []), folder("Y", [])]]))
    c.join([], at: t(50))
    var d = Mac("D")
    d.join([c.record], at: t(51))
    c.lists.movePinned(id("X", in: c.lists), in: profile, to: PinnedPlace(parent: id("Y", in: c.lists), index: 0))
    c.stamp(at: t(60))
    d.lists.movePinned(id("Y", in: d.lists), in: profile, to: PinnedPlace(parent: id("X", in: d.lists), index: 0))
    d.stamp(at: t(61))
    c.combine([d.record], at: t(70))
    d.combine([c.record], at: t(71))
    check(c.lists.pinned[profile]?.allFolders.count == 2, "folders moved into each other on two Macs are both kept")
    check(shape(c.lists) == shape(d.lists), "and both Macs show them the same: \(shape(c.lists)) / \(shape(d.lists))")
}

// MARK: - Profiles

do {
    // B's Safari gave Work another id: matched by name. School isn't a profile on A at all.
    let workA = "AAAAAAAA-0000-0000-0000-000000000001", workB = "BBBBBBBB-0000-0000-0000-000000000001"
    let schoolB = "BBBBBBBB-0000-0000-0000-000000000002"
    var b = Mac("B", lists: lists(
        favorites: [workB: [bookmark("Jira", "https://jira.example")], schoolB: [bookmark("Moodle", "https://moodle.example")]],
        pinned: [workB: [.bookmark(bookmark("Wiki", "https://wiki.example"))]]),
        names: [workB: "Work", schoolB: "School"])
    b.join([], at: t(0))
    check(b.record.profiles.contains { $0.key == workB && $0.name == "Work" }, "each profile's name is saved with its lists")

    var a = Mac("A", lists: lists(favorites: [workA: [bookmark("Mail", "https://mail.example")]]), names: [workA: "Work"])
    a.join([b.record], at: t(1))
    check(shape(a.lists, workA) == "Jira, Mail | Wiki", "a profile with another id is matched by name, and this Mac's own items go at the end: \(shape(a.lists, workA))")
    check(shape(a.lists, schoolB) == "Moodle | ", "a profile this Mac doesn't have keeps its lists, under its own id")
    check(a.record.items.contains { $0.profile == schoolB && $0.title == "Moodle" }, "and this Mac's file carries them on, so they're never dropped")
    check(a.record.name(of: schoolB) == "School", "with the name the other Mac gave it")

    // A change on A comes back to B under B's id.
    a.lists.update(id("Wiki", in: a.lists)) { $0.title = "Handbook" }
    a.stamp(at: t(10))
    b.combine([a.record], at: t(11))
    check(shape(b.lists, workB) == "Jira, Mail | Handbook", "a change made under one Mac's id arrives under the other's: \(shape(b.lists, workB))")
    check(shape(b.lists, schoolB) == "Moodle | ", "and the profile A doesn't have is unchanged on B")
    check(b.lists.favorites[ProfileKey(rawValue: workA)] == nil, "B never gets a second copy under A's id")

    // A Mac that deletes a profile in Safari keeps its lists in the folder (decision 20).
    a.names = [:]
    a.combine([b.record], at: t(20))
    check(a.record.items.contains { $0.title == "Jira" }, "a profile deleted on this Mac keeps its lists in its file")

    // Two profiles named alike on this Mac: no guess.
    let match = SyncProfileMatch(names: ["X1": "Home", "X2": "Home"])
    check(match.localKey(for: "Y", name: "Home", alsoIn: []) == "Y", "a name shared by two profiles here matches neither")
    check(SyncProfileMatch(names: ["X1": "Home"]).localKey(for: "Y", name: "Home", alsoIn: ["X1"]) == "Y",
          "a name isn't matched to a profile the other Mac's file also has under that id")
    check(SyncProfileMatch(names: [:]).localKey(for: "default", name: "Personal", alsoIn: []) == "default", "the default profile is always the default profile")
}

// MARK: - The rule 9 combine

do {
    var a = Mac("A", lists: lists(
        favorites: ["default": [bookmark("Mail", "https://mail.example/"), bookmark("News", "https://news.example")]],
        pinned: ["default": [folder("Work", [.bookmark(bookmark("Jira", "https://jira.example"))])]]))
    a.join([], at: t(0))
    var b = Mac("B", lists: lists(
        favorites: ["default": [bookmark("My Mail", "https://mail.example"), bookmark("Maps", "https://maps.example")]],
        pinned: ["default": [.bookmark(bookmark("Docs", "https://docs.example")),
                             folder("Work", open: true, [.bookmark(bookmark("Jira 2", "https://jira.example#x")), .bookmark(bookmark("CI", "https://ci.example"))]),
                             folder("Home", [.bookmark(bookmark("Bank", "https://bank.example"))])]]))
    b.join([a.record], at: t(1))
    check(shape(b.lists) == "Mail, News, Maps | Work[Jira, CI], Docs, Home[Bank]",
          "joining keeps the folder's arrangement, and adds what only this Mac had at the end, matched by address: \(shape(b.lists))")
    check(b.lists.pinned[.defaultProfile]?.allFolders.first { $0.name == "Home" }?.isOpen == false, "a folder keeps this Mac's open or closed")
    a.combine([b.record], at: t(2))
    check(shape(a.lists) == shape(b.lists), "the first Mac then gets what the second added")
}

// MARK: - Open or closed stays on each Mac

do {
    var a = Mac("A", lists: lists(pinned: ["default": [folder("Work", open: true, [.bookmark(bookmark("Jira", "https://jira.example"))])]]))
    a.join([], at: t(0))
    var b = Mac("B")
    b.join([a.record], at: t(1))
    check(b.lists.pinned[.defaultProfile]?.first.map { if case .folder(let f) = $0 { f.isOpen } else { true } } == false,
          "a folder new to this Mac starts closed, whatever it is on the other")
    let record = a.record
    a.lists.updateFolder(id("Work", in: a.lists)) { $0.isOpen = false }
    a.stamp(at: t(10))
    check(a.record == record, "closing a folder changes nothing in the file, so nothing is written")
    b.lists.updateFolder(id("Work", in: b.lists)) { $0.isOpen = true }
    b.combine([a.record], at: t(11))
    check(b.lists.pinned[.defaultProfile]?.allFolders.first?.isOpen == true, "and another Mac's open folder stays open")
    let data = String(data: try! a.record.encoded(), encoding: .utf8)!
    check(!data.contains("\"open\""), "the file has no open or closed in it")
}

// MARK: - The vanished-file rule (decision 17)

check(SyncFolder.ownFileVanished(joined: true, reach: .reachable, ownPresent: false), "this Mac's file gone from a folder it wrote to: ask")
check(SyncFolder.ownFileVanished(joined: true, reach: .missing, ownPresent: false), "the folder gone while the one it was in is there: ask")
check(!SyncFolder.ownFileVanished(joined: true, reach: .unreachable, ownPresent: false), "a folder that can't be reached is waited for, not asked about")
check(!SyncFolder.ownFileVanished(joined: true, reach: .denied, ownPresent: false), "nor one macOS doesn't let Side Tabs into")
check(!SyncFolder.ownFileVanished(joined: false, reach: .reachable, ownPresent: false), "a folder this Mac hasn't written to yet: no question")
check(!SyncFolder.ownFileVanished(joined: true, reach: .reachable, ownPresent: true), "this Mac's file there: no question")
// Finding 9: a drive picked whole, unmounted, is waited for: /Volumes is there, but the drive isn't moved.
check(SyncFolder.reach(URL(filePath: "/Volumes/No Such Drive \(UUID().uuidString)")) == .unreachable, "an unmounted drive can't be reached, not moved")
check(SyncFolder.reach(root.appending(path: "no such folder")) == .missing, "a folder gone from one that's there is missing")

// S3: Macs that joined before seeing each other's files end with one copy of each site (a folder: one per name), the same
// on every Mac, however the files arrive and in every order of the Macs' ids and of the copies' ids.
func permutations<T>(_ items: [T]) -> [[T]] {
    guard items.count > 1 else { return [items] }
    return items.indices.flatMap { index -> [[T]] in
        var rest = items
        let first = rest.remove(at: index)
        return permutations(rest).map { [first] + $0 }
    }
}

/// A made-up Mac for the order checks: joins the first time it sees the folder, combines after, and reads a Mac's file
/// for the first time as the app does (`newcomers`).
struct OrderMac {
    let mac: UUID
    let name: String
    var lists: BookmarkLists
    var record: SyncRecord
    var known: Set<UUID> = []
    var joined = false

    /// Mail in Favorites and Work[Jira] in Pinned, under ids that sort by `rank`.
    init(_ name: String, mac: UUID, rank: Int) {
        self.name = name
        self.mac = mac
        func id(_ kind: Int) -> UUID { UUID(uuidString: "\(rank)\(kind)000000-0000-0000-0000-000000000000")! }
        var mail = bookmark("Mail", "https://mail.example"), jira = bookmark("Jira", "https://jira.example")
        mail.id = id(1)
        jira.id = id(2)
        var work = PinnedFolder(name: "Work", isOpen: false, children: [.bookmark(jira)])
        work.id = id(3)
        lists = BookmarkLists(favorites: ["default": [mail]], bookmarks: [], pinned: [:], pinnedTree: ["default": [.folder(work)]])
        record = SyncRecord(mac: mac, macName: name)
    }

    mutating func pass(seeing files: [SyncRecord], at time: Date) {
        let others = files.filter { $0.mac != mac }
        let result: SyncLists.Result
        if joined {
            let newcomers = Set(others.map(\.mac)).subtracting(known)
            result = SyncLists.combine(local: lists, base: record, others: others, newcomers: newcomers, match: SyncProfileMatch(names: [:]), now: time)
        } else {
            result = SyncLists.join(local: lists, others: others, mac: mac, macName: name, match: SyncProfileMatch(names: [:]), now: time)
            joined = true
        }
        known.formUnion(others.map(\.mac))
        lists = result.lists
        record = result.record
    }

    mutating func change(at time: Date, _ body: (inout BookmarkLists) -> Void) {
        body(&lists)
        record = SyncLists.stamp(lists, base: record, names: [:], now: time)
    }
}

/// Runs `steps` (a Mac, and the Macs whose files it sees then), then lets every Mac see every file until nothing
/// changes. Says what went wrong, or nil.
func orderRun(macs count: Int, macOrder: [Int], copyOrder: [Int], steps: [(Int, [Int])]) -> String? {
    let names = ["A", "B", "C", "D"]
    var macs = (0..<count).map { index in
        OrderMac(names[index], mac: UUID(uuidString: "F\(macOrder[index])000000-0000-0000-0000-000000000000")!, rank: copyOrder[index] + 1)
    }
    var time = t(10_000)
    func step(_ index: Int, _ seeing: [Int]) {
        time = time.addingTimeInterval(1)
        let files = seeing.map { macs[$0].record }
        macs[index].pass(seeing: files, at: time)
    }
    func everyone(rounds: Int = 4) {
        for _ in 0..<rounds { for index in macs.indices { step(index, Array(macs.indices)) } }
    }
    for (index, seeing) in steps { step(index, seeing) }
    everyone()
    let shapes = macs.map { shape($0.lists) }
    guard shapes.allSatisfy({ $0 == "Mail | Work[Jira]" }) else { return "not one copy each: \(shapes)" }
    let ids = macs.map { mac in [mac.lists.all.map(\.id), mac.lists.pinned.values.flatMap(\.allFolders).map(\.id)].flatMap { $0 }.map(\.uuidString).sorted() }
    guard Set(ids.map { $0.joined() }).count == 1 else { return "Macs kept different copies" }
    // The copy kept is the lowest id among the Macs that joined alone (one that joined seeing others took theirs), so
    // it's the one any Mac would pick.
    let alone = macs.indices.filter { index in steps.first { $0.0 == index }?.1.isEmpty ?? true }
    let lowest = alone.map { copyOrder[$0] + 1 }.min()!
    guard ids[0].allSatisfy({ $0.hasPrefix("\(lowest)") }) else { return "kept a copy that isn't the lowest id: \(ids[0])" }
    // Deleting the kept copy on any Mac sticks everywhere.
    let deleter = (macOrder[0] + 1) % count
    time = time.addingTimeInterval(1)
    let mail = macs[deleter].lists.all.first { $0.title == "Mail" }!.id
    macs[deleter].change(at: time) { _ = $0.remove(mail) }
    everyone()
    guard macs.allSatisfy({ shape($0.lists) == " | Work[Jira]" }) else { return "a deleted copy came back: \(macs.map { shape($0.lists) })" }
    // Two sites at one address made after the Macs saw each other's files are both kept.
    time = time.addingTimeInterval(1)
    macs[0].change(at: time) {
        $0.insert(bookmark("Docs", "https://docs.example"), into: .favorites(.defaultProfile))
        $0.insert(bookmark("Docs again", "https://docs.example"), into: .favorites(.defaultProfile))
    }
    everyone()
    guard macs.allSatisfy({ shape($0.lists).hasPrefix("Docs, Docs again") || shape($0.lists).hasPrefix("Docs again, Docs") }) else {
        return "two sites made at one address after joining were merged: \(macs.map { shape($0.lists) })"
    }
    return nil
}

do {
    // Each scenario: (Mac, the Macs whose files it sees). A Mac that sees nobody's joins alone.
    let scenarios: [(name: String, macs: Int, steps: [(Int, [Int])])] = [
        // The review's: A and B join apart, C joins seeing both; then A reads C first, B later.
        ("three Macs, C's file first", 3, [(0, []), (1, []), (2, [0, 1]), (0, [2]), (0, [1, 2]), (1, [0, 1, 2])]),
        // The same, but A reads B's and C's files in one pass.
        ("three Macs, both in one pass", 3, [(0, []), (1, []), (2, [0, 1]), (0, [1, 2]), (1, [0, 2])]),
        // Each of B's copies known to A only through C, which saw B alone.
        ("three Macs, through a third", 3, [(0, []), (1, []), (2, [1]), (0, [2]), (1, [2]), (0, [1, 2])]),
        // Four Macs all apart, then in pairs, then the pairs together.
        ("four Macs in pairs", 4, [(0, []), (1, []), (2, []), (3, []), (0, [1]), (1, [0]), (2, [3]), (3, [2]), (0, [2]), (3, [0, 1])]),
        // Four: A and B apart, C sees A only, D sees B only, then each side through the other's newcomer.
        ("four Macs, two sides", 4, [(0, []), (1, []), (2, [0]), (3, [1]), (0, [3]), (1, [2]), (2, [3]), (3, [0, 1, 2])]),
        // Four: A, B and C apart, D joins seeing all three, A reads D first, B reads C and D in one pass.
        ("four Macs, one joins all", 4, [(0, []), (1, []), (2, []), (3, [0, 1, 2]), (0, [3]), (1, [2, 3]), (2, [0])]),
    ]
    for scenario in scenarios {
        let orders = permutations(Array(0..<scenario.macs))
        var failed: [String] = []
        for macOrder in orders {
            for copyOrder in orders {
                if let problem = orderRun(macs: scenario.macs, macOrder: macOrder, copyOrder: copyOrder, steps: scenario.steps) {
                    failed.append("Mac ids \(macOrder), copies \(copyOrder): \(problem)")
                }
            }
        }
        check(failed.isEmpty, "\(scenario.name): \(failed.count) of \(orders.count * orders.count) orders: \(failed.prefix(2))")
    }
}

// MARK: - Passes against folders

/// Lets the main run loop go until the Mac's pass and its files are done.
func settle(_ sync: Sync, at seconds: TimeInterval = 0.05) {
    let deadline = Date().addingTimeInterval(5)
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    while Date() < deadline {
        sync.waitForFiles()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        if !sync.isBusy { break }
    }
    sync.waitForFiles()
}

/// Every made-up Mac's defaults suite, so none is left in ~/Library/Preferences when the checks end.
var madeSuites: Set<String> = []

/// Deletes the file macOS keeps a suite in. Written out first and then deleted, not emptied: emptying it leaves a write
/// pending that can bring the file back, empty, after the checks end.
func removeSuite(_ suite: String) {
    CFPreferencesAppSynchronize(suite as CFString)
    let file = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Preferences/\(suite).plist")
    try? FileManager.default.removeItem(at: file)
}

/// One clock for every made-up Mac, so "later" means the same on all of them.
var sharedClock = t(0)

final class TestMac {
    let store: TabStore
    let sync: Sync
    let support: URL
    let defaults: UserDefaults
    let suite: String
    let device: String
    var moved: [URL] = []
    var names: [String: String]
    var clock: Date {
        get { sharedClock }
        set { sharedClock = newValue }
    }

    /// `support` and `suite`: another launch of a Mac made before (its Application Support and its defaults), or a copy
    /// of them. `device`: the hardware's hash; the same Mac keeps it, a clone gets another.
    init(_ name: String, folder: URL?, home: URL = root.appending(path: "home"), lists: BookmarkLists? = nil, names: [String: String] = [:],
         start: Bool = true, support: URL? = nil, suite: String? = nil, device: String? = nil) {
        self.support = support ?? root.appending(path: "support-\(name)-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: self.support, withIntermediateDirectories: true)
        store = TabStore(stateURL: self.support.appending(path: "state.json"))
        if let lists {
            store.importIntoLists { $0 = lists }
        }
        self.suite = suite ?? "side-tabs-sync-checks-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: self.suite)!
        madeSuites.insert(self.suite)
        if let folder {
            defaults.set(folder.path(percentEncoded: false), forKey: "SyncFolder")
        }
        self.device = device ?? "device-\(UUID().uuidString.prefix(8))"
        self.names = names
        sync = Sync(store: store, defaults: defaults, support: self.support, home: home, macName: name, device: self.device)
        sync.profileNames = { [unowned self] in self.names }
        sync.onFileMoved = { [unowned self] in moved.append($0) }
        sync.now = { [unowned self] in clock }
        store.onSave = { [unowned self] in sync.listsSaved() }
        if start {
            sync.start()
            settle(sync)
        }
    }

    /// A pass, as the folder changing or the periodic look would start.
    func pass() {
        clock = clock.addingTimeInterval(1)
        sync.passNow()
        settle(sync)
    }

    func change(_ body: (inout BookmarkLists) -> Void) {
        clock = clock.addingTimeInterval(1)
        store.importIntoLists(body)
        settle(sync, at: 0.3)
    }

    func finish() {
        removeSuite(suite)
    }

    /// This Mac quit and started again, as `name`: its Application Support and its defaults copied for the new launch
    /// (`meanwhile` can change the copy first), and this launch turned off so it writes nothing more. `device`: another
    /// to make a clone, as Migration Assistant or a Time Machine restore would.
    /// `whileQuit` runs once this launch is off and before the next starts, for other Macs' changes meanwhile.
    func relaunch(as name: String = "MacBook Air", device: String? = nil, names: [String: String]? = nil, whileQuit: () -> Void = {},
                  meanwhile: (_ support: URL, _ defaults: UserDefaults) -> Void = { _, _ in }) -> TestMac {
        settle(sync)
        store.save()
        let newSupport = root.appending(path: "support-\(name)-\(UUID().uuidString)")
        try! FileManager.default.copyItem(at: support, to: newSupport)
        let newSuite = "side-tabs-sync-checks-\(UUID().uuidString)"
        let copied = UserDefaults(suiteName: newSuite)!
        copied.setPersistentDomain(defaults.persistentDomain(forName: suite) ?? [:], forName: newSuite)
        meanwhile(newSupport, copied)
        store.onSave = nil
        sync.setEnabled(false)
        finish()
        whileQuit()
        // Starting again takes a moment.
        clock = clock.addingTimeInterval(1)
        return TestMac(name, folder: nil, names: names ?? self.names, support: newSupport, suite: newSuite, device: device ?? self.device)
    }
}

/// The titles in this Mac's file in `folder`, in no particular order.
func titlesInFile(_ name: String, in folder: URL) -> [String] {
    guard let data = try? Data(contentsOf: folder.appending(path: name)), let record = SyncFolder.decode(data) else { return [] }
    return record.items.map(\.title).sorted()
}

func count(_ title: String, in lists: BookmarkLists) -> Int {
    lists.all.filter { $0.title == title }.count + lists.pinned.values.flatMap(\.allFolders).filter { $0.name == title }.count
}

func makeFolder(_ path: String) -> URL {
    let folder = root.appending(path: path)
    try! FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
    return folder
}

let mailAndWork = lists(favorites: ["default": [bookmark("Mail", "https://mail.example")]],
                        pinned: ["default": [folder("Work", open: true, [.bookmark(bookmark("Jira", "https://jira.example"))])]])

func files(in folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).filter { !$0.hasPrefix(".") }.sorted()
}

do {
    let shared = root.appending(path: "Shared/Side Tabs")
    try! FileManager.default.createDirectory(at: shared.deletingLastPathComponent(), withIntermediateDirectories: true)
    let a = TestMac("MacBook Air", folder: shared, lists: lists(
        favorites: ["default": [bookmark("Mail", "https://mail.example")]],
        pinned: ["default": [folder("Work", open: true, [.bookmark(bookmark("Jira", "https://jira.example"))])]]))
    check(a.sync.status == .on, "Sync starts on, with the folder made")
    check(files(in: shared) == ["MacBook Air.json"], "the Mac's file is named after it: \(files(in: shared))")
    check(FileManager.default.fileExists(atPath: a.support.appending(path: "synced-lists.json").path(percentEncoded: false)),
          "the record is kept in Application Support too")

    let b = TestMac("iMac", folder: shared)
    check(shape(b.store.bookmarkLists) == "Mail | Work[Jira]", "a second Mac gets the lists at its first pass: \(shape(b.store.bookmarkLists))")
    check(files(in: shared) == ["MacBook Air.json", "iMac.json"], "each Mac writes only its own file")

    // A change on one Mac shows up on the other.
    b.change { $0.insert(bookmark("Maps", "https://maps.example"), into: .favorites(.defaultProfile)) }
    a.pass()
    check(shape(a.store.bookmarkLists) == "Mail, Maps | Work[Jira]", "a change on one Mac shows on the other: \(shape(a.store.bookmarkLists))")

    // A file arriving from the other Mac is noticed by itself, within a second (decision 7): no pass asked for here.
    b.change { $0.insert(bookmark("Notes", "https://notes.example"), into: .favorites(.defaultProfile)) }
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline, !shape(a.store.bookmarkLists).contains("Notes") {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        a.sync.waitForFiles()
    }
    check(shape(a.store.bookmarkLists).contains("Notes"), "another Mac's change shows up by itself, from watching the folder")
    a.change { $0.remove(id("Notes", in: $0)) }
    b.pass()

    // Closing folders writes nothing (decision 8).
    let path = shared.appending(path: "MacBook Air.json").path(percentEncoded: false)
    let written = try! Data(contentsOf: URL(filePath: path))
    a.clock = a.clock.addingTimeInterval(5)
    check(a.store.closeEveryPinnedFolder() == 1, "one folder was open")
    settle(a.sync, at: 0.3)
    check((try? Data(contentsOf: URL(filePath: path))) == written, "closing folders when Safari opens doesn't write the Mac's file")
    b.pass()
    check(b.store.bookmarkLists.pinned[.defaultProfile]?.allFolders.first?.isOpen == false, "the other Mac's folder is as it was")

    // Unreadable files: another Mac's broken file and a stranger's are left alone; an entry this build can't read costs
    // only itself.
    try! Data("not json".utf8).write(to: shared.appending(path: "Broken.json"))
    let other = SyncRecord(mac: UUID(), macName: "Old Mac")
    var otherJSON = String(data: try! other.encoded(), encoding: .utf8)!
    let good = SyncItem(id: UUID(), kind: .bookmark, title: "News", url: "https://news.example", faviconURL: nil, editedAt: t(100),
                        profile: "default", list: .favorites, parent: nil, order: "z", movedAt: t(100))
    let goodJSON = String(data: try! JSONEncoder().encode(good), encoding: .utf8)!
    otherJSON = otherJSON.replacingOccurrences(of: "\"items\" : [\n\n  ]", with: "\"items\" : [\(goodJSON), {\"id\": \"nope\"}]")
    try! Data(otherJSON.utf8).write(to: shared.appending(path: "Old Mac.json"))
    a.pass()
    check(shape(a.store.bookmarkLists) == "Mail, Maps, News | Work[Jira]", "a file with one entry this build can't read gives the rest: \(shape(a.store.bookmarkLists))")
    check((try? Data(contentsOf: shared.appending(path: "Broken.json"))) == Data("not json".utf8), "a file that can't be read is left alone")
    // This Mac's own file broken: copied aside into Application Support, then written again.
    try! Data("{ broken".utf8).write(to: URL(filePath: path))
    a.change { $0.insert(bookmark("Weather", "https://weather.example"), into: .favorites(.defaultProfile)) }
    let aside = files(in: a.support).filter { $0.hasPrefix("Sync file unreadable") }
    check(aside.count == 1, "this Mac's unreadable file is copied aside into Application Support: \(files(in: a.support))")
    check(SyncFolder.decode(try! Data(contentsOf: URL(filePath: path))) != nil, "and written again")
    check(!files(in: shared).contains { $0.contains("unreadable") }, "no backup goes in the Side Tabs folder")
    try! FileManager.default.removeItem(at: shared.appending(path: "Broken.json"))

    // Another Mac's file deleted in Finder: no question, and nothing lost.
    try! FileManager.default.removeItem(at: shared.appending(path: "Old Mac.json"))
    a.pass()
    check(a.moved.isEmpty && a.sync.status == .on, "deleting another Mac's file never asks where the folder went")
    check(shape(a.store.bookmarkLists).contains("News"), "and loses nothing")

    // B moves the folder (Change…): every Mac's file goes, and the old folder is deleted.
    let moved = root.appending(path: "Elsewhere/Side Tabs")
    try! FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
    b.sync.changeFolder(to: moved)
    settle(b.sync, at: 0.2)
    check(!FileManager.default.fileExists(atPath: shared.path(percentEncoded: false)), "the old folder is deleted once nothing's left in it")
    check(files(in: moved) == ["MacBook Air.json", "iMac.json"], "Change… moves the lists, not copies them: \(files(in: moved))")
    check(b.sync.status == .on && b.sync.folder.lastPathComponent == "Side Tabs" && b.sync.folder.deletingLastPathComponent().lastPathComponent == "Elsewhere", "the Mac that moved them carries on there: \(b.sync.status)")

    // A notices its file has gone, asks once, and doesn't make it again.
    a.pass()
    check(a.moved.count == 1 && a.sync.status == .moved, "the other Mac asks where the folder went, as soon as it notices")
    a.pass()
    check(a.moved.count == 1, "only once")
    check(!FileManager.default.fileExists(atPath: shared.path(percentEncoded: false)), "and doesn't make its file again in the old folder")
    // Changes made meanwhile keep their time, and go with it to the new folder.
    a.change { $0.insert(bookmark("Calendar", "https://calendar.example"), into: .favorites(.defaultProfile)) }
    a.sync.changeFolder(to: moved)
    settle(a.sync, at: 0.2)
    check(a.sync.status == .on, "choosing the folder it was moved to carries on syncing")
    check(files(in: moved) == ["MacBook Air.json", "iMac.json"], "with the same file: \(files(in: moved))")
    b.pass()
    check(shape(b.store.bookmarkLists).contains("Calendar"), "and what changed meanwhile arrives: \(shape(b.store.bookmarkLists))")

    // Turn Off Sync: the folder's files are left alone from then on.
    let before = files(in: moved).map { try! Data(contentsOf: moved.appending(path: $0)) }
    a.sync.turnOffAfterMove()
    a.change { $0.insert(bookmark("Offline", "https://offline.example"), into: .favorites(.defaultProfile)) }
    check(files(in: moved).map { try! Data(contentsOf: moved.appending(path: $0)) } == before, "with Sync off, nothing is written to the folder")
    check(shape(a.store.bookmarkLists).contains("Offline"), "and the Mac keeps its own lists")

    // Turned back on with the same folder: what changed while off is combined like an offline edit (Q28), so there's
    // no join and nothing to back up.
    let backupsBefore = files(in: a.support).filter { $0.contains("before Sync") }
    a.sync.setEnabled(true)
    settle(a.sync, at: 0.2)
    check(files(in: a.support).filter { $0.contains("before Sync") } == backupsBefore, "no join, so no backup: \(files(in: a.support))")
    check(shape(a.store.bookmarkLists) == "Mail, Maps, News, Weather, Calendar, Offline | Work[Jira]",
          "what was added while off stays where it was put: \(shape(a.store.bookmarkLists))")
    b.pass()
    check(shape(b.store.bookmarkLists) == shape(a.store.bookmarkLists), "and reaches the other Mac: \(shape(b.store.bookmarkLists))")

    // The folder can't be reached (the drive it's on is gone): this Mac keeps working, and says so.
    let drive = root.appending(path: "Drive")
    let onDrive = drive.appending(path: "Side Tabs")
    try! FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
    a.sync.changeFolder(to: onDrive)
    settle(a.sync, at: 0.2)
    try! FileManager.default.removeItem(at: drive)
    a.change { $0.insert(bookmark("Unplugged", "https://unplugged.example"), into: .favorites(.defaultProfile)) }
    check(a.sync.status == .unreachable, "a folder whose drive is gone can't be reached")
    check(a.sync.problem == "Can't reach the folder. Changes stay on this Mac until it's back.", "and Settings says so")
    check(a.moved.count == 1, "it isn't asked about")
    check(!FileManager.default.fileExists(atPath: drive.path(percentEncoded: false)), "nothing is made where the drive was")

    a.finish()
    b.finish()
}

// Documents access (decisions 13 and 16): asked in setup, declined turns Sync off.
do {
    let home = root.appending(path: "home-documents")
    let documents = home.appending(path: "Documents")
    try! FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
    let mac = TestMac("Mac", folder: nil, home: home, lists: lists(favorites: ["default": [bookmark("Mail", "https://mail.example")]]))
    check(mac.sync.isEnabled && mac.sync.needsDocumentsStep, "Sync starts on, using Documents/Side Tabs, waiting for setup to ask")
    check(mac.sync.status == .needsAccess && !FileManager.default.fileExists(atPath: documents.appending(path: "Side Tabs").path(percentEncoded: false)),
          "nothing touches Documents before setup asks")
    var answered = false
    mac.sync.askForDocumentsAccess { answered = true }
    settle(mac.sync, at: 0.3)
    check(answered && !mac.sync.needsDocumentsStep && mac.sync.status == .on, "allowed, Sync starts")
    check(files(in: documents.appending(path: "Side Tabs")) == ["Mac.json"], "in Documents/Side Tabs")
    mac.finish()

    let home2 = root.appending(path: "home-declined")
    let documents2 = home2.appending(path: "Documents")
    try! FileManager.default.createDirectory(at: documents2, withIntermediateDirectories: true)
    chmod(documents2.path(percentEncoded: false), 0)
    let declined = TestMac("Mac", folder: nil, home: home2)
    declined.sync.askForDocumentsAccess()
    settle(declined.sync, at: 0.3)
    check(!declined.sync.isEnabled, "declined, Sync turns off")
    check(declined.sync.problem == "Turned off: Side Tabs wasn't allowed into Documents.", "and Settings says why: \(declined.sync.problem ?? "nothing")")
    chmod(documents2.path(percentEncoded: false), 0o755)
    declined.finish()
}

// Finding 1: a state.json that's missing or can't be read loses nothing on any Mac. Its lists come back from the folder.
do {
    let shared = makeFolder("F1/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: mailAndWork)
    let b = TestMac("iMac", folder: shared)
    let missing = a.relaunch { support, _ in try! FileManager.default.removeItem(at: support.appending(path: "state.json")) }
    check(shape(missing.store.bookmarkLists) == "Mail | Work[Jira]", "state.json gone: the lists come back from the folder: \(shape(missing.store.bookmarkLists))")
    b.pass()
    check(shape(b.store.bookmarkLists) == "Mail | Work[Jira]", "and nothing is deleted on the other Mac: \(shape(b.store.bookmarkLists))")
    let broken = missing.relaunch { support, _ in try! Data("{ broken".utf8).write(to: support.appending(path: "state.json")) }
    check(shape(broken.store.bookmarkLists) == "Mail | Work[Jira]", "state.json unreadable: the same: \(shape(broken.store.bookmarkLists))")
    b.pass()
    check(shape(b.store.bookmarkLists) == "Mail | Work[Jira]", "and nothing is deleted on the other Mac: \(shape(b.store.bookmarkLists))")
    // Finding 12: a synced-lists.json read in part isn't taken as the last combine. Here the entry it lost would look like
    // an edit made just now, winning over the other Mac's rename.
    let mail = id("Mail", in: broken.store.bookmarkLists).uuidString
    let partial = broken.relaunch(whileQuit: { b.change { $0.update(id("Mail", in: $0)) { $0.title = "Webmail" } } }) { support, _ in
        let url = support.appending(path: "synced-lists.json")
        var text = String(data: try! Data(contentsOf: url), encoding: .utf8)!
        text = text.replacingOccurrences(of: "\"\(mail)\"", with: "\"not an id\"")
        try! Data(text.utf8).write(to: url)
    }
    check(shape(partial.store.bookmarkLists) == "Webmail | Work[Jira]", "a record read in part: the other Mac's newer rename wins: \(shape(partial.store.bookmarkLists))")
    b.pass()
    check(shape(b.store.bookmarkLists) == "Webmail | Work[Jira]", "on both Macs: \(shape(b.store.bookmarkLists))")
    partial.finish()
    b.finish()
}

// Finding 2: joining while another Mac's file can't be read yet waits for it, so shared items aren't doubled.
do {
    let shared = makeFolder("F2/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: mailAndWork)
    let aFile = shared.appending(path: "MacBook Air.json").path(percentEncoded: false)
    chmod(aFile, 0)
    let b = TestMac("iMac", folder: shared, lists: lists(favorites: ["default": [bookmark("Mail", "https://mail.example"), bookmark("Maps", "https://maps.example")]]))
    check(b.sync.status == .waiting, "a Mac's file not readable yet: joining waits: \(b.sync.status)")
    check(b.sync.problem == "Waiting for your other Macs' files in the folder to download.", "and Settings says so")
    check(files(in: shared) == ["MacBook Air.json"], "nothing is written meanwhile: \(files(in: shared))")
    chmod(aFile, 0o644)
    b.pass()
    check(b.sync.status == .on, "once it can be read, the join goes ahead: \(b.sync.status)")
    check(shape(b.store.bookmarkLists) == "Mail, Maps | Work[Jira]", "with nothing doubled: \(shape(b.store.bookmarkLists))")
    check(files(in: b.support).contains { $0.hasPrefix("state before Sync") }, "and backed up first")
    a.pass()
    check(shape(a.store.bookmarkLists) == "Mail, Maps | Work[Jira]", "on both Macs: \(shape(a.store.bookmarkLists))")
    a.finish()
    b.finish()

    // Two Macs that each joined a folder of their own before the other's file arrived (iCloud Drive slow to bring it, or
    // two folders put together): the first time a Mac's file is read, an item both have at one address, or a folder
    // both have by name, is kept once. Both Macs' lists are backed up first.
    let first = makeFolder("F2b/Side Tabs"), second = makeFolder("F2c/Side Tabs")
    let c = TestMac("MacBook Air", folder: first, lists: mailAndWork)
    let d = TestMac("iMac", folder: second, lists: lists(
        favorites: ["default": [bookmark("Mail", "https://mail.example"), bookmark("Maps", "https://maps.example")]],
        pinned: ["default": [folder("Work", [.bookmark(bookmark("Wiki", "https://wiki.example"))])]]))
    let backupsBefore = files(in: c.support).filter { $0.hasPrefix("state before Sync") }.count
    try! FileManager.default.copyItem(at: second.appending(path: "iMac.json"), to: first.appending(path: "iMac.json"))
    c.pass()
    let lists = c.store.bookmarkLists
    check(count("Mail", in: lists) == 1 && count("Work", in: lists) == 1, "what both had is kept once: \(shape(lists))")
    check(count("Maps", in: lists) == 1 && count("Jira", in: lists) == 1 && count("Wiki", in: lists) == 1, "and nothing is lost: \(shape(lists))")
    check(shape(lists).contains("Work[") && shape(lists).contains("Jira") && shape(lists).hasSuffix("]"), "the folder keeps both Macs' items: \(shape(lists))")
    check(files(in: c.support).filter { $0.hasPrefix("state before Sync") }.count == backupsBefore + 1, "backed up first: \(files(in: c.support))")
    try! FileManager.default.removeItem(at: second.appending(path: "iMac.json"))
    try! FileManager.default.moveItem(at: first.appending(path: "iMac.json"), to: second.appending(path: "iMac.json"))
    c.pass()
    check(shape(c.store.bookmarkLists) == shape(lists), "a pass later doesn't change them again: \(shape(c.store.bookmarkLists))")
    c.finish()
    d.finish()
}

// Finding 3: an id the folder has deleted never comes back when Sync is turned on again.
do {
    let shared = makeFolder("F3/Side Tabs")
    // News first, so that adding it back at the end would count as a move, later than the deletion.
    let a = TestMac("MacBook Air", folder: shared, lists: lists(favorites: ["default": [
        bookmark("News", "https://news.example"), bookmark("Mail", "https://mail.example"), bookmark("Maps", "https://maps.example")]]))
    let b = TestMac("iMac", folder: shared)
    check(shape(b.store.bookmarkLists) == "News, Mail, Maps | ", "the second Mac has them all: \(shape(b.store.bookmarkLists))")
    b.sync.setEnabled(false)
    a.change { _ = $0.remove(id("News", in: $0)) }
    b.sync.setEnabled(true)
    settle(b.sync, at: 0.2)
    check(shape(b.store.bookmarkLists) == "Mail, Maps | ", "turned on again, what the folder deleted stays deleted: \(shape(b.store.bookmarkLists))")
    a.pass()
    check(shape(a.store.bookmarkLists) == "Mail, Maps | ", "and doesn't come back on the other Mac: \(shape(a.store.bookmarkLists))")
    // The same when the record of the last combine is lost, for what was deleted since.
    let relaunched = b.relaunch(as: "iMac", whileQuit: { a.change { _ = $0.remove(id("Mail", in: $0)) } }) { support, _ in
        try! FileManager.default.removeItem(at: support.appending(path: "synced-lists.json"))
    }
    check(shape(relaunched.store.bookmarkLists) == "Maps | ", "joined again without its record, a deletion stays: \(shape(relaunched.store.bookmarkLists))")
    a.pass()
    check(shape(a.store.bookmarkLists) == "Maps | ", "on both Macs: \(shape(a.store.bookmarkLists))")
    a.finish()
    relaunched.finish()
}

// Finding 4: a Mac set up from another's backup (same Mac id in its settings) gets its own id and file.
do {
    let shared = makeFolder("F4/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: mailAndWork)
    let aMac = a.defaults.string(forKey: "syncMac")
    // Migration Assistant: the defaults and Application Support copied to a Mac with other hardware and the same name.
    let clone = TestMac("MacBook Air", folder: nil, support: { () -> URL in
        let copy = root.appending(path: "support-clone-\(UUID().uuidString)")
        try! FileManager.default.copyItem(at: a.support, to: copy)
        return copy
    }(), suite: { () -> String in
        let name = "side-tabs-sync-checks-\(UUID().uuidString)"
        UserDefaults(suiteName: name)!.setPersistentDomain(a.defaults.persistentDomain(forName: a.suite)!, forName: name)
        return name
    }(), device: "other hardware")
    check(clone.defaults.string(forKey: "syncMac") != aMac, "the copy gets an id of its own")
    check(files(in: shared).count == 2, "and a file of its own: \(files(in: shared))")
    clone.change { $0.insert(bookmark("Maps", "https://maps.example"), into: .favorites(.defaultProfile)) }
    a.pass()
    check(shape(a.store.bookmarkLists) == "Mail, Maps | Work[Jira]", "the two Macs sync with each other: \(shape(a.store.bookmarkLists))")
    a.change { _ = $0.remove(id("Mail", in: $0)) }
    clone.pass()
    check(shape(clone.store.bookmarkLists) == "Maps | Work[Jira]", "both ways: \(shape(clone.store.bookmarkLists))")

    // Copied before this build kept the hardware in the defaults: the file says which Mac wrote it.
    let older = TestMac("MacBook Air", folder: nil, support: { () -> URL in
        let copy = root.appending(path: "support-older-\(UUID().uuidString)")
        try! FileManager.default.copyItem(at: a.support, to: copy)
        return copy
    }(), suite: { () -> String in
        let name = "side-tabs-sync-checks-\(UUID().uuidString)"
        var domain = a.defaults.persistentDomain(forName: a.suite)!
        domain["syncDevice"] = nil
        UserDefaults(suiteName: name)!.setPersistentDomain(domain, forName: name)
        return name
    }(), device: "third hardware")
    older.pass()
    check(older.defaults.string(forKey: "syncMac") != aMac && older.defaults.string(forKey: "syncMac") != clone.defaults.string(forKey: "syncMac"),
          "a copy from before is noticed from the file, and gets its own id")
    check(files(in: shared).count == 3, "and its own file: \(files(in: shared))")
    check(shape(older.store.bookmarkLists) == "Maps | Work[Jira]", "with the lists: \(shape(older.store.bookmarkLists))")
    a.pass()
    check(shape(a.store.bookmarkLists) == "Maps | Work[Jira]", "and the first Mac's lists as they were: \(shape(a.store.bookmarkLists))")
    check(a.sync.status == .on && a.moved.isEmpty, "the first Mac carries on")
    a.finish()
    clone.finish()
    older.finish()
}

// Finding 5: Change… moves only Side Tabs files. Another app's .json doesn't make a folder one with lists.
do {
    let old = makeFolder("F5/Side Tabs")
    let a = TestMac("MacBook Air", folder: old, lists: mailAndWork)
    let b = TestMac("iMac", folder: old)
    let new = makeFolder("F5 new/Side Tabs")
    try! FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
    try! Data("{\"name\": \"app\"}".utf8).write(to: new.appending(path: "package.json"))
    b.sync.changeFolder(to: new)
    settle(b.sync, at: 0.2)
    check(files(in: new) == ["MacBook Air.json", "iMac.json", "package.json"], "every Mac's file moves past another app's file: \(files(in: new))")
    check(!FileManager.default.fileExists(atPath: old.path(percentEncoded: false)), "and the old folder is deleted")
    // Another app's file in the old folder stays there, and so does the folder.
    try! Data("{}".utf8).write(to: new.appending(path: "settings.json"))
    let third = makeFolder("F5 third/Side Tabs")
    b.sync.changeFolder(to: third)
    settle(b.sync, at: 0.2)
    check(files(in: third) == ["MacBook Air.json", "iMac.json"], "only Side Tabs files move: \(files(in: third))")
    check(files(in: new) == ["package.json", "settings.json"], "another app's files stay, with their folder: \(files(in: new))")
    a.finish()
    b.finish()
}

// Finding 6: Turn Off Sync after the question, then Sync on again: the folder it went from isn't made again.
do {
    let old = makeFolder("F6/Side Tabs")
    let a = TestMac("MacBook Air", folder: old, lists: mailAndWork)
    let b = TestMac("iMac", folder: old)
    b.sync.changeFolder(to: makeFolder("F6 new/Side Tabs"))
    settle(b.sync, at: 0.2)
    a.pass()
    check(a.moved.count == 1, "asked where the folder went")
    a.sync.turnOffAfterMove()
    a.sync.setEnabled(true)
    settle(a.sync, at: 0.2)
    check(!FileManager.default.fileExists(atPath: old.path(percentEncoded: false)), "on again, the old folder isn't made again")
    check(a.sync.status == .moved && a.moved.count == 1, "it says the lists aren't there, without asking again: \(a.sync.status)")
    a.finish()
    b.finish()
}

// Finding 7: Change… while a pass is under way waits for it, so the pass doesn't write to the old folder.
do {
    let old = makeFolder("F7/Side Tabs")
    let a = TestMac("MacBook Air", folder: old, lists: mailAndWork)
    let b = TestMac("iMac", folder: old)
    let new = makeFolder("F7 new/Side Tabs")
    b.store.importIntoLists { $0.insert(bookmark("Maps", "https://maps.example"), into: .favorites(.defaultProfile)) }
    b.sync.passNow()
    b.sync.changeFolder(to: new)
    settle(b.sync, at: 0.3)
    check(!FileManager.default.fileExists(atPath: old.path(percentEncoded: false)), "the old folder is gone, not made again by the pass: \(files(in: old))")
    check(files(in: new) == ["MacBook Air.json", "iMac.json"], "every file is in the new one: \(files(in: new))")
    check(titlesInFile("iMac.json", in: new).contains("Maps"), "with the change made during the pass")
    check(b.sync.status == .on, "and the Mac syncs there: \(b.sync.status)")
    a.finish()
    b.finish()
}

// Finding 8: a folder Side Tabs can't write to says so, and makes one backup at most, not one each pass.
do {
    let shared = makeFolder("F8/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: mailAndWork)
    chmod(shared.path(percentEncoded: false), 0o555)
    let b = TestMac("iMac", folder: shared, lists: lists(favorites: ["default": [bookmark("Maps", "https://maps.example")]]))
    for _ in 0..<3 { b.pass() }
    check(b.sync.status == .readOnly, "a read-only folder: \(b.sync.status)")
    check(b.sync.problem == "Can't save in the folder. Changes stay on this Mac until Side Tabs can.", "Settings says so: \(b.sync.problem ?? "nothing")")
    check(!files(in: b.support).contains { $0.hasPrefix("state before Sync") }, "and nothing is backed up while it can't join: \(files(in: b.support))")
    // A Mac that had joined: its changes wait.
    a.change { $0.insert(bookmark("News", "https://news.example"), into: .favorites(.defaultProfile)) }
    check(a.sync.status == .readOnly, "a joined Mac says so too: \(a.sync.status)")
    chmod(shared.path(percentEncoded: false), 0o755)
    b.pass()
    a.pass()
    b.pass()
    check(b.sync.status == .on && a.sync.status == .on, "writable again, both sync")
    check(files(in: b.support).filter { $0.hasPrefix("state before Sync") }.count == 1, "with one backup: \(files(in: b.support))")
    // News and Maps were each put at the end on their own Mac, so either may come first.
    check(["Mail, News, Maps | Work[Jira]", "Mail, Maps, News | Work[Jira]"].contains(shape(b.store.bookmarkLists)), "and every change: \(shape(b.store.bookmarkLists))")
    a.finish()
    b.finish()
}

// Change… into a folder that already has other Macs' files: joined as at first launch, and the old folder emptied.
do {
    let shared = makeFolder("Gap1/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: mailAndWork)
    let b = TestMac("iMac", folder: shared)
    let alone = makeFolder("Gap1 alone/Side Tabs")
    let c = TestMac("Mac mini", folder: alone, lists: lists(favorites: ["default": [bookmark("Mail", "https://mail.example"), bookmark("Notes", "https://notes.example")]]))
    c.sync.changeFolder(to: shared)
    settle(c.sync, at: 0.2)
    check(c.sync.status == .on, "the Mac syncs in the folder chosen: \(c.sync.status)")
    check(shape(c.store.bookmarkLists) == "Mail, Notes | Work[Jira]", "the folder's arrangement, with what only this Mac had at the end: \(shape(c.store.bookmarkLists))")
    check(files(in: shared) == ["Mac mini.json", "MacBook Air.json", "iMac.json"], "its file is there: \(files(in: shared))")
    check(!FileManager.default.fileExists(atPath: alone.path(percentEncoded: false)), "and the folder it left is deleted, empty")
    check(files(in: c.support).contains { $0.hasPrefix("state before Sync") }, "backed up first")
    a.pass()
    check(shape(a.store.bookmarkLists) == "Mail, Notes | Work[Jira]", "the other Macs get its items: \(shape(a.store.bookmarkLists))")
    a.finish()
    b.finish()
    c.finish()
}

// Quitting: changes since the last pass are written, but not over a file that has moved away.
do {
    let shared = makeFolder("Gap2/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: mailAndWork)
    let b = TestMac("iMac", folder: shared)
    settle(a.sync)
    a.store.importIntoLists { $0.insert(bookmark("Maps", "https://maps.example"), into: .favorites(.defaultProfile)) }
    a.sync.saveBeforeQuitting()
    check(titlesInFile("MacBook Air.json", in: shared).contains("Maps"), "a change just before quitting is written at once")
    settle(a.sync)
    b.change { $0.insert(bookmark("Notes", "https://notes.example"), into: .favorites(.defaultProfile)) }
    // Another app's file keeps the old folder there after the move.
    try! Data("{}".utf8).write(to: shared.appending(path: "notes.json"))
    let new = makeFolder("Gap2 new/Side Tabs")
    b.sync.changeFolder(to: new)
    settle(b.sync, at: 0.2)
    a.store.importIntoLists { $0.insert(bookmark("News", "https://news.example"), into: .favorites(.defaultProfile)) }
    a.sync.saveBeforeQuitting()
    check(files(in: shared) == ["notes.json"], "quitting after another Mac moved the folder doesn't make the file again there: \(files(in: shared))")
    check(!titlesInFile("MacBook Air.json", in: new).contains("News"), "nor write into the moved file")
    a.finish()
    b.finish()
}

// Learning a profile's id after joining: the lists kept under the other Mac's id move to this Mac's own.
do {
    let shared = makeFolder("Gap3/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: lists(favorites: ["work-a": [bookmark("Jira", "https://jira.example")]]), names: ["work-a": "Work"])
    let b = TestMac("iMac", folder: shared)
    check(shape(b.store.bookmarkLists, "work-a") == "Jira | ", "a profile this Mac hasn't seen keeps its lists under its own id: \(shape(b.store.bookmarkLists, "work-a"))")
    b.names = ["work-b": "Work"]
    b.sync.lookNow()
    settle(b.sync, at: 0.2)
    check(shape(b.store.bookmarkLists, "work-b") == "Jira | ", "seen later with the same name, it gets them: \(shape(b.store.bookmarkLists, "work-b"))")
    check(shape(b.store.bookmarkLists, "work-a") == " | ", "and they're there only once: \(shape(b.store.bookmarkLists, "work-a"))")
    b.change { $0.insert(bookmark("Wiki", "https://wiki.example"), into: .favorites(ProfileKey(rawValue: "work-b"))) }
    a.pass()
    check(shape(a.store.bookmarkLists, "work-a") == "Jira, Wiki | ", "and changes there reach the other Mac's profile: \(shape(a.store.bookmarkLists, "work-a"))")
    a.finish()
    b.finish()
}

// Q28: changes made while Sync was off count like offline edits, when this Mac has its record and the folder is the same.
do {
    let shared = makeFolder("Q28/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: lists(
        favorites: ["default": [bookmark("Mail", "https://mail.example"), bookmark("Maps", "https://maps.example")]],
        pinned: ["default": [.bookmark(bookmark("News", "https://news.example")), folder("Work", [.bookmark(bookmark("Jira", "https://jira.example"))])]]))
    let b = TestMac("iMac", folder: shared)
    let aFile = shared.appending(path: "MacBook Air.json")
    // Ids are the same on every Mac; found once, so a check that fails doesn't stop the rest.
    let mail = id("Mail", in: a.store.bookmarkLists), maps = id("Maps", in: a.store.bookmarkLists)
    let news = id("News", in: a.store.bookmarkLists), jira = id("Jira", in: a.store.bookmarkLists)

    // 1. Renamed and unpinned while off: both stay, and both reach the folder.
    a.sync.setEnabled(false)
    let written = try! Data(contentsOf: aFile)
    a.change {
        $0.update(mail) { $0.title = "Inbox" }
        _ = $0.remove(news)
    }
    check((try? Data(contentsOf: aFile)) == written, "with Sync off, nothing is written to the folder")
    a.clock = a.clock.addingTimeInterval(60)
    a.sync.setEnabled(true)
    settle(a.sync, at: 0.2)
    check(shape(a.store.bookmarkLists) == "Inbox, Maps | Work[Jira]", "on again, the rename and the unpin stay: \(shape(a.store.bookmarkLists))")
    check(titlesInFile("MacBook Air.json", in: shared) == ["Inbox", "Jira", "Maps", "Work"], "and reach the folder: \(titlesInFile("MacBook Air.json", in: shared))")
    b.pass()
    check(shape(b.store.bookmarkLists) == "Inbox, Maps | Work[Jira]", "and the other Mac: \(shape(b.store.bookmarkLists))")

    // 2. The same item edited on both: the later edit wins, whichever Mac made it.
    a.sync.setEnabled(false)
    b.change { $0.update(jira) { $0.title = "Jira (iMac, earlier)" } }
    a.change {
        $0.update(jira) { $0.title = "Jira (off, later)" }
        $0.update(maps) { $0.title = "Maps (off, earlier)" }
    }
    b.change { $0.update(maps) { $0.title = "Maps (iMac, later)" } }
    a.clock = a.clock.addingTimeInterval(60)
    a.sync.setEnabled(true)
    settle(a.sync, at: 0.2)
    check(shape(a.store.bookmarkLists) == "Inbox, Maps (iMac, later) | Work[Jira (off, later)]", "the later edit wins: \(shape(a.store.bookmarkLists))")
    b.pass()
    check(shape(b.store.bookmarkLists) == shape(a.store.bookmarkLists), "on both Macs: \(shape(b.store.bookmarkLists))")

    // 3. Another Mac's deletion while this one was off still applies, even over an earlier edit made while off.
    a.sync.setEnabled(false)
    a.change { $0.update(mail) { $0.title = "Inbox (off)" } }
    b.change {
        _ = $0.remove(mail)
        _ = $0.remove(maps)
    }
    a.clock = a.clock.addingTimeInterval(60)
    a.sync.setEnabled(true)
    settle(a.sync, at: 0.2)
    check(shape(a.store.bookmarkLists) == " | Work[Jira (off, later)]", "deletions made meanwhile stay deleted: \(shape(a.store.bookmarkLists))")
    b.pass()
    check(shape(b.store.bookmarkLists) == " | Work[Jira (off, later)]", "on both Macs: \(shape(b.store.bookmarkLists))")

    // 4a. No record: the folder's arrangement wins, as at first launch.
    a.sync.setEnabled(false)
    a.change { $0.update(jira) { $0.title = "Jira (no record)" } }
    let relaunched = a.relaunch { support, _ in
        try! FileManager.default.removeItem(at: support.appending(path: "synced-lists.json"))
    }
    // Changed again after the relaunch, still off: without a record there's nothing to stamp this into, so it isn't.
    relaunched.change { $0.update(jira) { $0.title = "Jira (no record, after)" } }
    relaunched.clock = relaunched.clock.addingTimeInterval(60)
    relaunched.sync.setEnabled(true)
    settle(relaunched.sync, at: 0.2)
    check(shape(relaunched.store.bookmarkLists) == " | Work[Jira (off, later)]", "without the record, the folder's arrangement wins: \(shape(relaunched.store.bookmarkLists))")
    check(files(in: relaunched.support).contains { $0.hasPrefix("state before Sync") }, "backed up first")

    // 4b. Another folder, one this Mac's file isn't in: the same.
    relaunched.sync.setEnabled(false)
    let other = makeFolder("Q28 other/Side Tabs")
    let c = TestMac("Mac mini", folder: other, lists: lists(pinned: ["default": [folder("Work", [.bookmark(bookmark("Jira (Mac mini)", "https://jira.example"))])]]))
    relaunched.sync.changeFolder(to: other)
    relaunched.change { $0.update(jira) { $0.title = "Jira (other folder)" } }
    let backups = files(in: relaunched.support).filter { $0.hasPrefix("state before Sync") }.count
    relaunched.clock = relaunched.clock.addingTimeInterval(60)
    relaunched.sync.setEnabled(true)
    settle(relaunched.sync, at: 0.2)
    check(shape(relaunched.store.bookmarkLists) == " | Work[Jira (Mac mini)]", "with another folder, the folder's arrangement wins: \(shape(relaunched.store.bookmarkLists))")
    check(files(in: relaunched.support).filter { $0.hasPrefix("state before Sync") }.count == backups + 1, "backed up first: \(files(in: relaunched.support))")
    relaunched.finish()
    b.finish()
    c.finish()
}

// S3 through folders: A and B join apart, C joins once both files are there; A then reads C's file first, or B's and
// C's in one pass. Every Mac ends with one copy of each, under the same ids.
for onePass in [false, true] {
    let fa = makeFolder("S3-\(onePass)a/Side Tabs"), fb = makeFolder("S3-\(onePass)b/Side Tabs"), shared = makeFolder("S3-\(onePass)/Side Tabs")
    let a = TestMac("MacBook Air", folder: fa, lists: mailAndWork)
    let b = TestMac("iMac", folder: fb, lists: mailAndWork)
    try! FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    try! FileManager.default.copyItem(at: fa.appending(path: "MacBook Air.json"), to: shared.appending(path: "MacBook Air.json"))
    try! FileManager.default.copyItem(at: fb.appending(path: "iMac.json"), to: shared.appending(path: "iMac.json"))
    let c = TestMac("Mac mini", folder: shared)
    check(shape(c.store.bookmarkLists) == "Mail | Work[Jira]", "the Mac that joins seeing both keeps one copy: \(shape(c.store.bookmarkLists))")
    try! FileManager.default.copyItem(at: shared.appending(path: "Mac mini.json"), to: fa.appending(path: "Mac mini.json"))
    if !onePass { a.pass() }
    try! FileManager.default.copyItem(at: fb.appending(path: "iMac.json"), to: fa.appending(path: "iMac.json"))
    a.pass()
    a.pass()
    check(shape(a.store.bookmarkLists) == "Mail | Work[Jira]", "\(onePass ? "both in one pass" : "C's file first"): one copy: \(shape(a.store.bookmarkLists))")
    func ids(_ mac: TestMac) -> [UUID] { (mac.store.bookmarkLists.all.map(\.id) + mac.store.bookmarkLists.pinned.values.flatMap(\.allFolders).map(\.id)).sorted { $0.uuidString < $1.uuidString } }
    check(ids(a) == ids(c), "the same copies as the Mac that joined seeing both")
    a.finish(); b.finish(); c.finish()
}

// S1: Change… with Sync off, to the folder another Mac moved the files to: the changes made while off are combined, not
// undone by a join.
do {
    let shared = makeFolder("S1/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: lists(favorites: ["default": [bookmark("News", "https://news.example"), bookmark("Mail", "https://mail.example")]]))
    let b = TestMac("iMac", folder: shared)
    let news = id("News", in: a.store.bookmarkLists), mail = id("Mail", in: a.store.bookmarkLists)
    let new = makeFolder("S1 new/Side Tabs")
    b.sync.changeFolder(to: new)
    settle(b.sync, at: 0.2)
    a.pass()
    check(a.moved.count == 1, "asked where the folder went")
    a.sync.turnOffAfterMove()
    a.change { _ = $0.remove(news) }
    a.change { $0.update(mail) { $0.title = "Inbox" } }
    a.sync.changeFolder(to: new)
    settle(a.sync, at: 0.2)
    a.clock = a.clock.addingTimeInterval(60)
    a.sync.setEnabled(true)
    settle(a.sync, at: 0.3)
    check(shape(a.store.bookmarkLists) == "Inbox | ", "Change… while off, then on: the changes made while off stay: \(shape(a.store.bookmarkLists))")
    b.pass()
    check(shape(b.store.bookmarkLists) == "Inbox | ", "and reach the other Mac: \(shape(b.store.bookmarkLists))")
    a.finish()
    b.finish()
}

// S1: Change… to another folder and back, both with Sync off. Changes made while away are stamped too, so another Mac's
// later edit still wins over them.
do {
    let shared = makeFolder("S1b/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: lists(favorites: ["default": [bookmark("News", "https://news.example"), bookmark("Mail", "https://mail.example")]]))
    let b = TestMac("iMac", folder: shared)
    let news = id("News", in: a.store.bookmarkLists), mail = id("Mail", in: a.store.bookmarkLists)
    a.sync.setEnabled(false)
    a.change { _ = $0.remove(news) }
    a.sync.changeFolder(to: makeFolder("S1b other/Side Tabs"))
    a.change { $0.update(mail) { $0.title = "Mail (away, earlier)" } }
    b.change { $0.update(mail) { $0.title = "Mail (iMac, later)" } }
    a.sync.changeFolder(to: shared)
    a.clock = a.clock.addingTimeInterval(60)
    a.sync.setEnabled(true)
    settle(a.sync, at: 0.3)
    check(shape(a.store.bookmarkLists) == "Mail (iMac, later) | ", "away and back while off: combined, the later edit wins: \(shape(a.store.bookmarkLists))")
    b.pass()
    check(shape(b.store.bookmarkLists) == "Mail (iMac, later) | ", "on both Macs: \(shape(b.store.bookmarkLists))")
    a.finish()
    b.finish()
}

// L10: a change not yet passed when Sync is turned off keeps the time it was made, so a later edit on another Mac wins.
do {
    let shared = makeFolder("L10/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: lists(favorites: ["default": [bookmark("Maps", "https://maps.example")]]))
    let b = TestMac("iMac", folder: shared)
    let maps = id("Maps", in: a.store.bookmarkLists)
    a.clock = a.clock.addingTimeInterval(1)
    a.store.importIntoLists { $0.update(maps) { $0.title = "Maps (before off)" } }
    a.sync.setEnabled(false)
    b.change { $0.update(maps) { $0.title = "Maps (iMac, later)" } }
    a.clock = a.clock.addingTimeInterval(60)
    a.sync.setEnabled(true)
    settle(a.sync, at: 0.3)
    check(shape(a.store.bookmarkLists) == "Maps (iMac, later) | ", "a change made just before turning off keeps its time: \(shape(a.store.bookmarkLists))")
    a.finish()
    b.finish()
}

// L1: Documents access taken away after joining turns Sync off; changes meanwhile are combined when it's back.
do {
    let home = root.appending(path: "home-L1")
    let documents = home.appending(path: "Documents")
    try! FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
    let shared = documents.appending(path: "Side Tabs")
    let a = TestMac("MacBook Air", folder: nil, home: home, lists: lists(favorites: ["default": [bookmark("News", "https://news.example"), bookmark("Mail", "https://mail.example")]]))
    a.sync.askForDocumentsAccess()
    settle(a.sync, at: 0.3)
    let b = TestMac("iMac", folder: nil, home: home)
    b.sync.askForDocumentsAccess()
    settle(b.sync, at: 0.3)
    let news = id("News", in: a.store.bookmarkLists), mail = id("Mail", in: a.store.bookmarkLists)
    chmod(shared.path(percentEncoded: false), 0)
    // Renamed just before the pass that finds access gone: stamped as Sync turns off, so a later edit elsewhere wins.
    a.clock = a.clock.addingTimeInterval(1)
    a.store.importIntoLists { $0.update(news) { $0.title = "News (before off)" } }
    a.pass()
    check(!a.sync.isEnabled && a.sync.problem == "Turned off: Side Tabs wasn't allowed into Documents.", "access taken away: Sync turns off")
    chmod(shared.path(percentEncoded: false), 0o755)
    b.change { $0.update(news) { $0.title = "News (iMac, later)" } }
    a.change { $0.update(mail) { $0.title = "Inbox" } }
    a.clock = a.clock.addingTimeInterval(60)
    a.sync.setEnabled(true)
    settle(a.sync, at: 0.3)
    check(shape(a.store.bookmarkLists) == "News (iMac, later), Inbox | ", "access back, Sync on: the changes made meanwhile stay: \(shape(a.store.bookmarkLists))")
    b.pass()
    check(shape(b.store.bookmarkLists) == "News (iMac, later), Inbox | ", "and reach the other Mac: \(shape(b.store.bookmarkLists))")
    a.change { _ = $0.remove(news) }
    b.pass()
    check(shape(b.store.bookmarkLists) == "Inbox | ", "and Sync carries on: \(shape(b.store.bookmarkLists))")
    a.finish()
    b.finish()
}

// S2: this Mac's file gone from the folder, and the same folder chosen in "Did you move…": it's written again, and the
// question isn't asked again.
do {
    let shared = makeFolder("S2/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: mailAndWork)
    let b = TestMac("iMac", folder: shared)
    try! FileManager.default.removeItem(at: shared.appending(path: "MacBook Air.json"))
    a.pass()
    check(a.moved.count == 1 && a.sync.status == .moved, "asked where the folder went")
    a.sync.changeFolder(to: shared)
    settle(a.sync, at: 0.3)
    a.pass()
    check(a.moved.count == 1 && a.sync.status == .on, "the same folder chosen: no question again: asked \(a.moved.count), \(a.sync.status)")
    check(files(in: shared) == ["MacBook Air.json", "iMac.json"], "and this Mac's file is written again: \(files(in: shared))")
    check(titlesInFile("MacBook Air.json", in: shared) == ["Jira", "Mail", "Work"], "from its record")
    a.finish()
    b.finish()
}

// S5: Change… to the same folder by another spelling (iCloud Drive's Documents is a link to the home's) removes nothing.
for alone in [false, true] {
    let base = root.appending(path: "S5-\(alone)")
    let documents = base.appending(path: "Documents")
    let real = documents.appending(path: "Side Tabs")
    try! FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
    let cloud = base.appending(path: "CloudDocs")
    try! FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    try! FileManager.default.createSymbolicLink(at: cloud.appending(path: "Documents"), withDestinationURL: documents)
    let a = TestMac("MacBook Air", folder: real, lists: mailAndWork)
    let b: TestMac? = alone ? nil : TestMac("iMac", folder: real)
    let before = files(in: real)
    a.sync.changeFolder(to: cloud.appending(path: "Documents/Side Tabs"))
    settle(a.sync, at: 0.3)
    a.pass()
    check(files(in: real) == before, "\(alone ? "one Mac" : "two Macs"): the same folder by another spelling keeps its files: \(files(in: real))")
    check(a.moved.isEmpty && a.sync.status == .on, "and nothing is asked: asked \(a.moved.count), \(a.sync.status)")
    a.finish()
    b?.finish()
}

// S4: this Mac's file can't be written over (locked in Finder) and a new Mac's file is there: one backup, and passes
// back off instead of following each of the folder's events.
do {
    let shared = makeFolder("S4/Side Tabs")
    let a = TestMac("MacBook Air", folder: shared, lists: mailAndWork)
    let elsewhere = makeFolder("S4 elsewhere/Side Tabs")
    let c = TestMac("Mac mini", folder: elsewhere, lists: lists(favorites: ["default": [bookmark("Notes", "https://notes.example")]]))
    let own = shared.appending(path: "MacBook Air.json").path(percentEncoded: false)
    chflags(own, UInt32(UF_IMMUTABLE))
    var calls = 0
    let clock = a.sync.now
    a.sync.now = { calls += 1; return clock() }
    let backups = files(in: a.support).filter { $0.hasPrefix("state before Sync") }.count
    try! FileManager.default.copyItem(at: elsewhere.appending(path: "Mac mini.json"), to: shared.appending(path: "Mac mini.json"))
    // Something else in the folder keeps changing meanwhile (another app's file, iCloud Drive's own).
    var writes = 0
    let busy = Timer(timeInterval: 0.8, repeats: true) { _ in
        writes += 1
        try? Data("\(writes)".utf8).write(to: shared.appending(path: "notes.txt"), options: .atomic)
    }
    RunLoop.main.add(busy, forMode: .common)
    RunLoop.main.run(until: Date().addingTimeInterval(6))
    busy.invalidate()
    a.sync.waitForFiles()
    check(a.sync.status == .readOnly, "a file that can't be written over: \(a.sync.status)")
    let made = files(in: a.support).filter { $0.hasPrefix("state before Sync") }.count - backups
    check(made == 1, "one backup for the new Mac, not one each pass: \(made)")
    check(calls < 25, "passes back off: \(calls) clock reads in 6 seconds")
    chflags(own, 0)
    a.finish()
    c.finish()
}

try? FileManager.default.removeItem(at: root)
madeSuites.forEach(removeSuite)

if failures == 0 {
    print("sync checks passed")
} else {
    print("\(failures) sync check(s) failed")
    exit(1)
}
