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

final class TestMac {
    let store: TabStore
    let sync: Sync
    let support: URL
    let defaults: UserDefaults
    let suite: String
    var moved: [URL] = []
    var clock = t(0)

    init(_ name: String, folder: URL?, home: URL = root.appending(path: "home"), lists: BookmarkLists? = nil, names: [String: String] = [:], start: Bool = true) {
        support = root.appending(path: "support-\(name)-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        store = TabStore(stateURL: support.appending(path: "state.json"))
        if let lists {
            store.importIntoLists { $0 = lists }
        }
        suite = "side-tabs-sync-checks-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        if let folder {
            defaults.set(folder.path(percentEncoded: false), forKey: "SyncFolder")
        }
        sync = Sync(store: store, defaults: defaults, support: support, home: home, macName: name)
        sync.profileNames = { names }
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
        defaults.removePersistentDomain(forName: suite)
    }
}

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

    // Turned back on: the rule 9 combine, with both backed up first in Application Support.
    a.sync.setEnabled(true)
    settle(a.sync, at: 0.2)
    let backups = files(in: a.support)
    check(backups.contains { $0.hasPrefix("state before Sync") }, "state.json is backed up before joining: \(backups)")
    check(backups.contains { $0.hasPrefix("Side Tabs folder before Sync") }, "and so are the folder's files")
    check(shape(a.store.bookmarkLists).hasSuffix("Offline | Work[Jira]") || shape(a.store.bookmarkLists).contains("Offline"), "what only this Mac had is kept: \(shape(a.store.bookmarkLists))")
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

try? FileManager.default.removeItem(at: root)

if failures == 0 {
    print("sync checks passed")
} else {
    print("\(failures) sync check(s) failed")
    exit(1)
}
