import Foundation
import Observation

// Checks for the import from Arc (#87): reading Arc's sidebar file (ArcSidebar.swift), and where the import puts things
// (ArcImport.swift), down to the save in state.json through the real TabStore. Run with scripts/run-checks.sh.
//
// Every Arc file here is made up: files/sidebar.json was written by hand in Arc's layout, and the other cases are
// changes to it made below. No real Arc file is read, and every store keeps its state in a temporary folder.
//
// files/sidebar.json has three spaces:
//   Home (Arc's default profile): "Morning news" (renamed in Arc), a Recipes folder holding a tab and Baking › Bread ›
//     a tab, a split view of two tabs, a file:// tab, an easel, a tab with no link; two unpinned tabs.
//   "  Work  " (Arc profile "Profile 1"): a live folder, a tab, an item of a kind nobody knows.
//   Side Project (Arc profile "Profile 1"): one tab.
// Favorites: the default profile's Mail, a Social folder (a tab, and More › Chat), a file:// tab; Profile 1's Calendar.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let sidebarFile = here.appending(path: "files/sidebar.json")
let sidebarData = try! Data(contentsOf: sidebarFile)

func parse(_ data: Data) -> Result<ArcSidebar, ArcSidebar.ReadError> {
    do {
        return .success(try ArcSidebar.parse(data))
    } catch let error as ArcSidebar.ReadError {
        return .failure(error)
    } catch {
        fatalError("not a ReadError: \(error)")
    }
}

/// The made-up file, changed by `change` (its JSON as dictionaries and arrays).
func changed(_ change: (inout [String: Any]) -> Void) -> Data {
    var root = try! JSONSerialization.jsonObject(with: sidebarData) as! [String: Any]
    change(&root)
    return try! JSONSerialization.data(withJSONObject: root)
}

/// Changes the container holding the spaces and items.
func changedContainer(_ change: (inout [String: Any]) -> Void) -> Data {
    changed { root in
        var sidebar = root["sidebar"] as! [String: Any]
        var containers = sidebar["containers"] as! [Any]
        var container = containers[1] as! [String: Any]
        change(&container)
        containers[1] = container
        sidebar["containers"] = containers
        root["sidebar"] = sidebar
    }
}

/// Changes the item with this id.
func changedItem(_ id: String, _ change: @escaping (inout [String: Any]) -> Void) -> Data {
    changedContainer { container in
        var items = container["items"] as! [Any]
        let index = items.firstIndex { ($0 as? String) == id }! + 1
        var item = items[index] as! [String: Any]
        change(&item)
        items[index] = item
        container["items"] = items
    }
}

func links(_ nodes: [ArcSidebar.Node]) -> [String] {
    nodes.flatMap { node -> [String] in
        switch node {
        case .link(let link): ["\(link.title) <\(link.url)>"]
        case .folder(let name, let children): ["[\(name)"] + links(children) + ["]"]
        }
    }
}

// MARK: - Reading the made-up file

guard case .success(let sidebar) = parse(sidebarData) else {
    print("FAIL: the made-up file didn't read")
    exit(1)
}
check(sidebar.spaces.map(\.name) == ["Home", "Work", "Side Project"], "every space, in Arc's order, names trimmed: \(sidebar.spaces.map(\.name))")
check(sidebar.spaces.map(\.profile.rawValue) == ["default", "custom:Profile 1", "custom:Profile 1"],
      "each space's Arc profile, by Arc's folder for it")

let home = sidebar.spaces[0]
let work = sidebar.spaces[1]
let side = sidebar.spaces[2]

// Folders several levels deep, a renamed tab, and a split view's tabs side by side where it was.
check(links(home.pinned) == [
    "Morning news <https://news.example.com/>",
    "[Recipes", "Soup of the Day <http://soup.example.org/today>",
    "[Baking", "[Bread", "bread.example.com <https://bread.example.com/sourdough>", "]", "]", "]",
    "Left <https://left.example.com/>", "Right <https://right.example.com/>"
], "Home's pinned section, in order, at every depth: \(links(home.pinned))")
check(home.pinnedItemCount == 5 && home.folderCount == 3, "Home counts 5 pinned items and 3 folders")

// Skipped items are listed, in order, with why.
check(home.skipped == [
    ArcSidebar.Skipped(title: "notes.txt", reason: .notWeb),
    ArcSidebar.Skipped(title: "Sketches", reason: .noSafariEquivalent("easel")),
    ArcSidebar.Skipped(title: "Blank", reason: .noLink)
], "Home's file link, easel and link-less tab are skipped: \(home.skipped)")
check(work.skipped == [
    ArcSidebar.Skipped(title: "Pull Requests", reason: .liveFolder),
    ArcSidebar.Skipped(title: "Weather", reason: .unknown("widget"))
], "Work's live folder and unknown item are skipped, with nothing from inside the live folder: \(work.skipped)")
check(links(work.pinned) == ["Docs <https://docs.example.com/>"], "Work keeps only its tab")
check(links(side.pinned) == ["Repo <https://code.example.com/repo>"], "Side Project's sections are found from newContainerIDs")

// Unpinned tabs don't come in; they're counted.
check(home.unpinnedCount == 2 && work.unpinnedCount == 0, "Home's two unpinned tabs are counted, not read in")
check(!links(sidebar.spaces.flatMap(\.pinned)).contains { $0.contains("today.example.com") }, "no unpinned tab is among the pinned")

// Favorites, flattened, per Arc profile.
check(sidebar.favorites[.defaultProfile]?.map(\.title) == ["Mail", "Social", "Chat"],
      "the default profile's Favorites, folders flattened in order: \(String(describing: sidebar.favorites[.defaultProfile]))")
check(sidebar.skippedFavorites[.defaultProfile] == [ArcSidebar.Skipped(title: "made-up.txt", reason: .notWeb)],
      "a file link among Favorites is skipped")
check(sidebar.favorites[ArcSidebar.ArcProfile(rawValue: "custom:Profile 1")]?.map(\.url) == ["https://calendar.example.com/"],
      "Profile 1's Favorites")

// MARK: - Files the reader doesn't recognise

func unrecognized(_ data: Data, _ what: String, line: Int = #line) {
    switch parse(data) {
    case .success: check(false, "\(what): read as if fine", line: line)
    case .failure(.notJSON): check(false, "\(what): taken as cut off rather than unrecognised", line: line)
    case .failure(.unrecognized): break
    }
}

unrecognized(changedItem("f-bread") { $0["childrenIds"] = ["t-sourdough", "f-recipes"] }, "a loop: Bread holding Recipes, which holds it")
unrecognized(changedItem("t-left") { $0["childrenIds"] = ["sv-1"] }, "a loop through a tab: a split view's tab holding the split view")
unrecognized(changedItem("pin-side") { $0["childrenIds"] = ["t-repo", "t-repo"] }, "one item listed twice")
unrecognized(changedItem("pin-side") { $0["childrenIds"] = ["t-docs"] }, "an item in two spaces")
unrecognized(changedItem("pin-side") { $0["childrenIds"] = ["t-repo", "t-gone"] }, "a missing reference")
unrecognized(changedContainer { container in
    var spaces = container["spaces"] as! [Any]
    var space = spaces[5] as! [String: Any]
    space["newContainerIDs"] = [["pinned": [:]], "pin-gone", ["unpinned": [:]], "unpin-side"]
    spaces[5] = space
    container["spaces"] = spaces
}, "a space whose pinned section is missing")
unrecognized(changedItem("f-baking") { $0["data"] = [String: Any]() }, "an item that doesn't say what it is")
unrecognized(changedItem("f-baking") { $0["data"] = ["list": [:], "tab": [:]] }, "an item that says two things")
unrecognized(changedItem("f-baking") { $0["childrenIds"] = "f-bread" }, "children that aren't a list")
unrecognized(changedItem("t-soup") { $0["data"] = ["itemContainer": ["containerType": [:]]] }, "a container inside a section")
unrecognized(changedContainer { $0["items"] = ["pin-home"] }, "items that aren't pairs")
unrecognized(changedContainer { container in
    var spaces = container["spaces"] as! [Any]
    spaces[0] = "not-space-home"
    container["spaces"] = spaces
}, "a space under another id")
unrecognized(changedContainer { container in
    var spaces = container["spaces"] as! [Any]
    var space = spaces[1] as! [String: Any]
    space["profile"] = ["shared": ["_0": "x"]]
    spaces[1] = space
    container["spaces"] = spaces
}, "a profile laid out another way")
unrecognized(changed { $0["sidebar"] = ["windows": []] }, "no containers")
unrecognized(changed { root in
    var sidebar = root["sidebar"] as! [String: Any]
    sidebar["containers"] = [["global": [:]]]
    root["sidebar"] = sidebar
}, "no container with spaces")
unrecognized(Data("[1, 2, 3]".utf8), "JSON that isn't Arc's")
check(parse(Data(sidebarData.prefix(sidebarData.count / 2))) == .failure(.notJSON), "half a file is cut off, not unrecognised")

// How deep things can go: a space's pinned items are at depth 1, and ArcSidebar.maxDepth is the deepest.
/// Side Project's pinned section with a chain of `folders` folders, the innermost holding Repo (or nothing).
func nested(_ folders: Int, withTab: Bool = true) -> Data {
    changedContainer { container in
        var items = container["items"] as! [Any]
        let pin = items.firstIndex { ($0 as? String) == "pin-side" }! + 1
        var section = items[pin] as! [String: Any]
        section["childrenIds"] = folders > 0 ? ["deep-0"] : ["t-repo"]
        items[pin] = section
        for level in 0..<folders {
            items.append("deep-\(level)")
            let inner: [String] = level < folders - 1 ? ["deep-\(level + 1)"] : (withTab ? ["t-repo"] : [])
            items.append(["id": "deep-\(level)", "title": "Level \(level)", "data": ["list": [:]], "childrenIds": inner])
        }
        container["items"] = items
    }
}
let atMax = nested(ArcSidebar.maxDepth - 1)
if case .success(let deepest) = parse(atMax) {
    check(deepest.spaces[2].folderCount == ArcSidebar.maxDepth - 1 && deepest.spaces[2].pinnedItemCount == 1,
          "a tab at the deepest depth there can be is read")
} else {
    check(false, "a tab at depth \(ArcSidebar.maxDepth) reads")
}
if case .success = parse(nested(ArcSidebar.maxDepth, withTab: false)) {} else {
    check(false, "an empty folder at the deepest depth reads: its having no children isn't one level more")
}
unrecognized(nested(ArcSidebar.maxDepth), "a tab one level deeper than the reader goes")
unrecognized(nested(300), "folders nested far deeper than the reader goes")

// A file without Favorites still reads, with none.
if case .success(let noFavorites) = parse(changedContainer { $0["topAppsContainerIDs"] = nil }) {
    check(noFavorites.favorites.isEmpty && noFavorites.spaces.count == 3, "a file without Favorites has none")
} else {
    check(false, "a file without Favorites reads")
}

// An item of a kind nobody knows that holds tabs: skipped, saying how many tabs it held.
let widgetWithTabs = changedContainer { container in
    var items = container["items"] as! [Any]
    let widget = items.firstIndex { ($0 as? String) == "w-1" }! + 1
    var item = items[widget] as! [String: Any]
    item["childrenIds"] = ["w-tab-1", "w-folder"]
    items[widget] = item
    items += ["w-tab-1", ["id": "w-tab-1", "title": NSNull(), "data": ["tab": ["savedURL": "https://w.example.com/1", "savedTitle": "One"]]],
              "w-folder", ["id": "w-folder", "title": "Inside", "data": ["list": [:]], "childrenIds": ["w-tab-2", "w-tab-3", "w-file"]],
              "w-tab-2", ["id": "w-tab-2", "title": NSNull(), "data": ["tab": ["savedURL": "https://w.example.com/2", "savedTitle": "Two"]]],
              "w-tab-3", ["id": "w-tab-3", "title": NSNull(), "data": ["tab": ["savedURL": "https://w.example.com/3", "savedTitle": "Three"]]],
              "w-file", ["id": "w-file", "title": NSNull(), "data": ["tab": ["savedURL": "file:///made-up", "savedTitle": "File"]]]]
    container["items"] = items
}
if case .success(let withWidget) = parse(widgetWithTabs) {
    let widget = withWidget.spaces[1].skipped.last
    check(widget?.reason == .unknown("widget") && widget?.tabsInside == 4, "the unknown item counts the 4 tabs inside it: \(String(describing: widget))")
    check(widget?.label == "not something Side Tabs knows, 4 tabs inside", "and says so: \(widget?.label ?? "")")
    check(withWidget.spaces[1].pinnedItemCount == 1, "none of them comes in")
} else {
    check(false, "a file with an unknown item holding tabs reads")
}

// MARK: - Reading the file while Arc saves it

do {
    let url = URL(fileURLWithPath: "/made-up/StorableSidebar.json")
    var reads = 0
    let stable = ArcFile.read(at: url, attempts: 3, pause: 0) { _ in reads += 1; return sidebarData }
    check(stable == .read(sidebar) && reads == 2, "a file that reads the same twice is read once, from those bytes")

    // Arc saving: each read differs.
    var count = 0
    let changing = ArcFile.read(at: url, attempts: 3, pause: 0) { _ in
        count += 1
        return count % 2 == 0 ? sidebarData : Data(sidebarData.dropLast())
    }
    check(changing == .saving && count == 6, "a file that keeps changing is tried a few times, then said to be saving")

    // Caught mid-save once, then whole.
    var calls = 0
    let settles = ArcFile.read(at: url, attempts: 3, pause: 0) { _ in
        calls += 1
        return calls <= 1 ? Data(sidebarData.prefix(100)) : sidebarData
    }
    check(settles == .read(sidebar), "a read that catches the file mid-save tries again: \(settles)")

    // The same bytes every time, and not JSON: unreadable, not "saving", since nothing changed.
    let cut = ArcFile.read(at: url, attempts: 2, pause: 0) { _ in Data(sidebarData.prefix(100)) }
    if case .unreadable = cut {} else { check(false, "a file that's the same every time and isn't JSON is unreadable: \(cut)") }

    // Laid out another way: no point trying again.
    var unknownReads = 0
    let unknown = ArcFile.read(at: url, attempts: 3, pause: 0) { _ in unknownReads += 1; return Data("{\"spaces\": []}".utf8) }
    if case .unreadable = unknown {} else { check(false, "a file the reader doesn't know is unreadable: \(unknown)") }
    check(unknownReads == 2, "a file the reader doesn't know is read once")

    let missing = ArcFile.read(at: url, attempts: 2, pause: 0) { _ in throw CocoaError(.fileReadNoSuchFile) }
    check(missing == .missing, "no file")

    // There, but it won't open (no permission, say): its own answer.
    let locked = ArcFile.read(at: sidebarFile, attempts: 2, pause: 0) { _ in throw CocoaError(.fileReadNoPermission) }
    check(locked == .cannotOpen, "a file that won't open: \(locked)")
}

// MARK: - Names

do {
    let personal = UUID(), work = UUID(), twinA = UUID(), twinB = UUID()
    let profiles: [(id: UUID, name: String)] = [(personal, "Personal"), (work, "work"), (twinA, "Twin"), (twinB, " twin ")]
    check(ArcImport.namesake(of: "  WORK ", among: profiles) == work, "a space starts on the profile with its name, ignoring case and spaces")
    check(ArcImport.namesake(of: "Twin", among: profiles) == nil, "two profiles sharing the name: Don't import")
    check(ArcImport.namesake(of: "Home", among: profiles) == nil, "no such profile: Don't import")
    check(ArcImport.hasNamesake("Twin", among: profiles) && !ArcImport.hasNamesake("Home", among: profiles),
          "only a space no profile is named after is offered a new profile")
    check(ArcImport.namesake(of: "", among: [(UUID(), "")]) == nil, "a space with no name matches nothing")
}

// MARK: - Where things land

let personalKey = ProfileKey.defaultProfile
let workKey = ProfileKey(rawValue: "11111111-2222-3333-4444-555555555555")

func pinnedText(_ nodes: [PinnedNode]) -> [String] {
    nodes.flatMap { node -> [String] in
        switch node {
        case .bookmark(let bookmark): [bookmark.title]
        case .folder(let folder): ["[\(folder.name)\(folder.isOpen ? " (open)" : "")"] + pinnedText(folder.children) + ["]"]
        }
    }
}

do {
    // A space alone in its profile: at the end of the top level, after what's there. Two sharing one: a folder each.
    var lists = BookmarkLists()
    lists.insert(Bookmark(title: "Already pinned", url: "https://example.com/pinned"), into: .pinned(personalKey))
    lists.insert(.folder(PinnedFolder(name: "Mine", isOpen: true, children: [])), intoPinnedOf: personalKey, at: .end(of: nil))
    lists.insert(Bookmark(title: "Already a favorite", url: "https://example.com/favorite"), into: .favorites(personalKey))
    let picks = ["space-home": personalKey, "space-work": workKey, "space-side": workKey]
    let outcome = ArcImport.apply(sidebar, picks: picks, to: &lists)

    check(pinnedText(lists.pinnedTree(of: personalKey)) == [
        "Already pinned", "[Mine (open)", "]",
        "Morning news", "[Recipes", "Soup of the Day", "[Baking", "[Bread", "bread.example.com", "]", "]", "]",
        "Left", "Right"
    ], "Home, alone in its profile, at the end of the top level, folders closed: \(pinnedText(lists.pinnedTree(of: personalKey)))")
    check(pinnedText(lists.pinnedTree(of: workKey)) == ["[Work", "Docs", "]", "[Side Project", "Repo", "]"],
          "two spaces in one profile: a closed folder each, named after the space, in Arc's order: \(pinnedText(lists.pinnedTree(of: workKey)))")
    check(lists.pinnedTree(of: personalKey).allFolders.filter { $0.name != "Mine" }.allSatisfy { !$0.isOpen }, "every imported folder is closed")

    // Favorites: each Arc profile's go to its first imported space's profile, at the end, flattened.
    check(lists.items(in: .favorites(personalKey)).map(\.title) == ["Already a favorite", "Mail", "Social", "Chat"],
          "the default Arc profile's Favorites at the end of Home's profile's: \(lists.items(in: .favorites(personalKey)).map(\.title))")
    check(lists.items(in: .favorites(workKey)).map(\.url) == ["https://calendar.example.com/"], "Profile 1's Favorites go with Work")
    check(outcome == ArcImport.Outcome(pinnedItems: 7, folders: 5, favorites: 4, profiles: 2), "what was added: \(outcome)")
    check(ArcImport.preview(sidebar, picks: picks) == outcome, "the preview counts what's added: \(ArcImport.preview(sidebar, picks: picks))")

    // Ids are new and unique, so importing again adds everything again.
    let before = lists.all.count
    let again = ArcImport.apply(sidebar, picks: picks, to: &lists)
    check(again.pinnedItems == 7 && lists.all.count == before + 11, "importing twice adds everything twice")
    let ids = lists.all.map(\.id) + lists.pinned.values.flatMap(\.allFolders).map(\.id)
    check(Set(ids).count == ids.count, "every id is unique")
}

do {
    // Only Side Project picked: it's alone in its profile, and Profile 1's Favorites come with it. The default Arc
    // profile has no space imported, so its Favorites stay behind.
    var lists = BookmarkLists()
    let outcome = ArcImport.apply(sidebar, picks: ["space-side": workKey], to: &lists)
    check(pinnedText(lists.pinnedTree(of: workKey)) == ["Repo"], "one space picked for a profile goes in without a folder")
    check(lists.items(in: .favorites(workKey)).map(\.title) == ["Calendar"], "its Arc profile's Favorites come with it")
    check(lists.items(in: .favorites(personalKey)).isEmpty && lists.pinnedTree(of: personalKey).isEmpty, "nothing for spaces not picked")
    check(outcome.favorites == 1 && outcome.profiles == 1, "\(outcome)")

    // Work and Side Project into different profiles: Profile 1's Favorites go to Work's, Work coming first in Arc.
    var split = BookmarkLists()
    ArcImport.apply(sidebar, picks: ["space-work": personalKey, "space-side": workKey], to: &split)
    check(split.items(in: .favorites(personalKey)).map(\.title) == ["Calendar"] && split.items(in: .favorites(workKey)).isEmpty,
          "an Arc profile's Favorites go to its first imported space's profile only")

    // A space with nothing to bring in makes no folder: Side Project shares with an empty Work.
    let emptyWork = changedItem("pin-work") { $0["childrenIds"] = [] }
    guard case .success(let withEmpty) = parse(emptyWork) else { fatalError("the changed file reads") }
    var shared = BookmarkLists()
    ArcImport.apply(withEmpty, picks: ["space-work": workKey, "space-side": workKey], to: &shared)
    check(pinnedText(shared.pinnedTree(of: workKey)) == ["Repo"], "an empty space adds no folder: \(pinnedText(shared.pinnedTree(of: workKey)))")

    var nothing = BookmarkLists()
    check(ArcImport.apply(sidebar, picks: [:], to: &nothing).isEmpty && nothing == BookmarkLists(), "no picks, no change")
}

// MARK: - Speed

do {
    // Pinned items into lists already holding 300: the ids in use are gathered once, not once per item (#87 review), so
    // the time grows with what comes in, not with its square. Timed as the best of three at two sizes, with a generous
    // bound, so a busy Mac doesn't fail it.
    func placing(_ count: Int) -> (milliseconds: Double, outcome: ArcImport.Outcome, total: Int) {
        var best = Double.infinity
        var result = (ArcImport.Outcome(), 0)
        for _ in 0..<3 {
            var lists = BookmarkLists()
            let existing = (0..<300).map { PinnedNode.bookmark(Bookmark(title: "Mine \($0)", url: "https://example.com/\($0)")) }
            lists.append(pinned: [(personalKey, existing)], favorites: [])
            let links = (0..<(count - count / 10)).map { ArcSidebar.Node.link(ArcSidebar.Link(title: "Item \($0)", url: "https://example.com/i/\($0)")) }
            let folders = (0..<(count / 100)).map { folder in
                ArcSidebar.Node.folder(name: "Folder \(folder)", children: (0..<10).map { .link(ArcSidebar.Link(title: "In \($0)", url: "https://example.com/f/\(folder)/\($0)")) })
            }
            let big = ArcSidebar(
                spaces: [ArcSidebar.Space(id: "big", name: "Big", profile: .defaultProfile, pinned: links + folders, skipped: [], unpinnedCount: 0)],
                favorites: [.defaultProfile: (0..<(count / 50)).map { ArcSidebar.Link(title: "Fav \($0)", url: "https://example.com/v/\($0)") }],
                skippedFavorites: [:]
            )
            let start = Date()
            let outcome = ArcImport.apply(big, picks: ["big": personalKey], to: &lists)
            best = min(best, Date().timeIntervalSince(start) * 1000)
            result = (outcome, lists.items(in: .pinned(personalKey)).count)
        }
        return (best, result.0, result.1)
    }
    let small = placing(1_000)
    let large = placing(5_000)
    check(large.outcome.pinnedItems == 5_000 && large.outcome.favorites == 100 && large.total == 5_300, "every item went in: \(large.outcome)")
    check(large.milliseconds < 100, "5,000 items into 300 take \(Int(large.milliseconds)) ms (unoptimised), far over the few ms expected")
    // Five times the items: about five times as long. Once per item per item would be about 25 times.
    let ratio = large.milliseconds / max(small.milliseconds, 0.05)
    check(ratio < 15, "five times the items took \(String(format: "%.1f", ratio)) times as long: the time grows faster than what comes in")
    print("placing 1,000 / 5,000 pinned items into 300 took \(String(format: "%.1f", small.milliseconds)) / \(String(format: "%.1f", large.milliseconds)) ms")
}

// MARK: - Windows opened without a switch (NewWindowExemption)

do {
    let profile = UUID(), other = UUID()
    let now = Date()

    // Asked for: the first window seen of that profile is exempt, whether it's seen coming to the front or appearing.
    var exemption = NewWindowExemption()
    exemption.expect(profile, at: now)
    check(!exemption.claims(number: 7, profile: other, at: now), "another profile's window isn't exempt")
    check(exemption.claims(number: 8, profile: profile, at: now.addingTimeInterval(0.6)), "the profile's new window is")
    check(exemption.claims(number: 8, profile: profile, at: now.addingTimeInterval(1)), "and stays so, seen again (appearing, then in front)")
    check(!exemption.claims(number: 9, profile: profile, at: now.addingTimeInterval(1)),
          "by window: another window of the same profile (the user's click, the Dock icon's window) counts as usual")
    check(exemption.isExempt(8) && !exemption.isExempt(9) && !exemption.isExempt(nil), "only window 8")

    // The opened-behind sweep asks the same question as the window appears.
    var behind = NewWindowExemption()
    behind.expect(profile, at: now)
    check(behind.claims(number: 12, profile: profile, at: now.addingTimeInterval(0.7)), "a new window appearing behind isn't swept")

    // A window that never shows, or a press that failed: nothing is held for it.
    var late = NewWindowExemption()
    late.expect(profile, at: now)
    check(!late.claims(number: 3, profile: profile, at: now.addingTimeInterval(NewWindowExemption.pendingFor + 1)),
          "after a few seconds, a window of the profile counts as usual")
    var failed = NewWindowExemption()
    failed.expect(profile, at: now)
    failed.failed(profile)
    check(!failed.claims(number: 3, profile: profile, at: now) && failed.isEmpty, "a failed press holds nothing")

    // When the import window closes: the front window is looked at again if it was exempt.
    var ending = exemption
    check(ending.end(front: 8) && ending.isEmpty, "an exempt window in front: looked at again, its profile becoming current")
    var notFront = exemption
    check(!notFront.end(front: 9) && notFront.isEmpty, "another window in front: nothing to do")
    var nothing = NewWindowExemption()
    check(!nothing.end(front: nil), "no window in front")
}

// MARK: - The window's rules (ArcImportFlow)

do {
    let homeProfile = ArcImportProfile(id: UUID(), name: "home ", isDefault: true, key: .defaultProfile, isLive: true, isKnownOff: false)
    let workProfile = ArcImportProfile(id: UUID(), name: "Work", isDefault: false, key: workKey, isLive: false, isKnownOff: false)
    let unnamed = ArcImportProfile(id: UUID(), name: " ", isDefault: false, key: nil, isLive: false, isKnownOff: false)
    check(homeProfile.label == "home " && unnamed.label == "Unnamed profile"
          && ArcImportProfile(id: UUID(), name: "", isDefault: true, key: nil, isLive: false, isKnownOff: false).label == "Default profile",
          "a profile with no name shows as the default or an unnamed one")

    var flow = ArcImportFlow()
    flow.update(profiles: [homeProfile, workProfile, unnamed], sidebar: sidebar)

    // Readiness: a live copy; never one without a known copy.
    check(flow.isReady(homeProfile) && !flow.isReady(workProfile) && !flow.isReady(unnamed), "only Home is ready")
    check(flow.notReady(workProfile) == .off && flow.notReady(unnamed) == .unmatched, "and the others say why")

    // Home starts on its namesake; Work's isn't ready, so it's on Don't import; Side Project has none.
    check(flow.choice(for: home) == .profile(homeProfile), "a space starts on the ready profile with its name")
    check(flow.choice(for: work) == .skip && flow.choice(for: side) == .skip, "no ready namesake: Don't import")
    check(flow.canImport(sidebar), "Import is on with one space going in")

    // A profile that isn't ready can't be picked.
    flow.pick(.profile(workProfile.id), for: side)
    check(flow.choice(for: side) == .skip, "picking a profile that isn't ready does nothing")

    // Work comes on: it's picked for Work, its namesake.
    var workLive = workProfile
    workLive.isLive = true
    flow.update(profiles: [homeProfile, workLive, unnamed], sidebar: sidebar)
    check(flow.choice(for: work) == .profile(workLive), "a space's namesake is picked once it's ready")
    flow.pick(.profile(workLive.id), for: side)
    check(flow.importPicks(sidebar) == ["space-home": .defaultProfile, "space-work": workKey, "space-side": workKey], "\(flow.importPicks(sidebar))")

    // Its copy goes quiet (Safari's timers held back behind the window): still ready, and nothing drops.
    var workQuiet = workLive
    workQuiet.isLive = false
    flow.update(profiles: [homeProfile, workQuiet, unnamed], sidebar: sidebar)
    check(flow.isReady(workQuiet), "a profile ready since the window opened stays ready when its copy goes quiet")
    check(flow.choice(for: work) == .profile(workQuiet) && flow.choice(for: side) == .profile(workQuiet) && flow.canImport(sidebar),
          "and both its spaces still go in")

    // Found off: not ready, and both the hand pick and the starting pick say so and hold Import back.
    var workOff = workQuiet
    workOff.isKnownOff = true
    flow.update(profiles: [homeProfile, workOff, unnamed], sidebar: sidebar)
    check(!flow.isReady(workOff) && flow.notReady(workOff) == .off, "a profile found off isn't ready")
    check(flow.choice(for: work) == .notReady(workOff), "a starting pick whose profile goes off shows as not ready, not Don't import")
    check(flow.choice(for: side) == .notReady(workOff), "so does a hand pick")
    check(!flow.canImport(sidebar), "and Import waits")
    flow.pick(.skip, for: work)
    flow.pick(.skip, for: side)
    check(flow.canImport(sidebar) && flow.importPicks(sidebar) == ["space-home": .defaultProfile], "set to Don't import, Import is on again")

    // A picked profile deleted in Safari: not ready, and Import waits.
    var deleted = ArcImportFlow()
    deleted.update(profiles: [homeProfile], sidebar: sidebar)
    deleted.update(profiles: [], sidebar: sidebar)
    if case .notReady = deleted.choice(for: home) {} else { check(false, "a space whose profile was deleted shows as not ready") }
    check(!deleted.canImport(sidebar), "and Import waits")
}

do {
    // Import needs something to add: a space with nothing in it alone isn't enough.
    let empty = ArcSidebar(spaces: [ArcSidebar.Space(id: "e", name: "Empty", profile: .defaultProfile, pinned: [], skipped: [], unpinnedCount: 3)],
                           favorites: [:], skippedFavorites: [:])
    var flow = ArcImportFlow()
    flow.update(profiles: [ArcImportProfile(id: UUID(), name: "Empty", isDefault: true, key: .defaultProfile, isLive: true, isKnownOff: false)], sidebar: empty)
    check(flow.importPicks(empty) == ["e": .defaultProfile] && !flow.canImport(empty), "nothing to add: Import stays off")
    check(flow.spacesWithoutProfile(empty).isEmpty, "a space with nothing to bring in isn't offered a new profile")
}

do {
    // Creating profiles first.
    let homeProfile = ArcImportProfile(id: UUID(), name: "Home", isDefault: true, key: .defaultProfile, isLive: true, isKnownOff: false)
    var flow = ArcImportFlow()
    flow.update(profiles: [homeProfile], sidebar: sidebar)
    check(flow.asksToCreate(sidebar) && flow.spacesWithoutProfile(sidebar).map(\.id) == ["space-work", "space-side"],
          "the spaces with no profile named after them are named")
    check(flow.createProfiles(sidebar) && flow.choice(for: work) == .awaiting && flow.choice(for: side) == .awaiting, "they wait")
    check(!flow.canImport(sidebar), "Import waits for them")
    check(flow.nextToOpen() == nil, "no new profile yet, no window")

    // Safari's Settings closes with two new profiles; Side Tabs is on in neither yet, as far as it knows.
    let newWork = ArcImportProfile(id: UUID(), name: "Work", isDefault: false, key: nil, isLive: false, isKnownOff: false)
    let newOther = ArcImportProfile(id: UUID(), name: "Something Else", isDefault: false, key: nil, isLive: false, isKnownOff: false)
    flow.update(profiles: [homeProfile, newWork, newOther], sidebar: sidebar)
    check(flow.toOpen == [newWork.id, newOther.id], "each new profile is queued for a window, in order")
    check(flow.nextToOpen() == newWork.id && flow.opening == newWork.id, "one window at a time")
    check(flow.nextToOpen() == nil, "not two at once")
    flow.update(profiles: [homeProfile, newWork, newOther], sidebar: sidebar)
    check(flow.toOpen == [newOther.id], "a profile being opened isn't queued again")

    // Opening it failed: tried again on a later change, a few times at most, and the queue moves on.
    check(!flow.windowOpened(newWork.id, false) && flow.opening == nil, "a failed window doesn't wait")
    check(!flow.windowsOpened.contains(newWork.id), "nor counts as opened")
    check(flow.nextToOpen() == newOther.id, "the next profile's turn")
    check(flow.windowOpened(newOther.id, true) && flow.windowsOpened.contains(newOther.id), "an opened window waits for its copy")
    check(flow.finishOpening(newOther.id) && flow.opening == nil, "done with it")
    flow.update(profiles: [homeProfile, newWork, newOther], sidebar: sidebar)
    check(flow.toOpen == [newWork.id], "the failed one is queued again; the opened one isn't")
    for _ in 1..<ArcImportFlow.openAttempts {
        _ = flow.nextToOpen()
        _ = flow.windowOpened(newWork.id, false)
        flow.update(profiles: [homeProfile, newWork, newOther], sidebar: sidebar)
    }
    check(flow.toOpen.isEmpty && flow.nextToOpen() == nil, "after \(ArcImportFlow.openAttempts) failures it isn't tried again")

    // Work's copy is matched and on: Work checks off and is picked. Side Project still waits.
    var readyWork = newWork
    readyWork.key = workKey
    readyWork.isLive = true
    flow.update(profiles: [homeProfile, readyWork, newOther], sidebar: sidebar)
    check(flow.choice(for: work) == .profile(readyWork), "a space is picked once the profile named after it is ready")
    check(flow.choice(for: side) == .awaiting && !flow.canImport(sidebar), "Import still waits for Side Project")

    // Stop Waiting: Side Project goes to Don't import, and nothing more opens.
    var another = ArcImportFlow()
    another.update(profiles: [homeProfile], sidebar: sidebar)
    another.createProfiles(sidebar)
    another.update(profiles: [homeProfile, newWork, newOther], sidebar: sidebar)
    _ = another.nextToOpen()
    check(another.stopWaiting(sidebar) == newWork.id, "Stop Waiting gives the profile being opened, so its wait is called off")
    check(another.opening == nil && another.toOpen.isEmpty && another.nextToOpen() == nil, "and nothing more opens")
    another.update(profiles: [homeProfile, newWork, newOther], sidebar: sidebar)
    check(another.toOpen.isEmpty, "not on later changes either")
    check(another.choice(for: work) == .skip && another.choice(for: side) == .skip && another.canImport(sidebar),
          "the waiting spaces go to Don't import, and Import is on for Home")
    check(!another.windowOpened(newWork.id, true), "a window that opens after Stop Waiting isn't waited for")

    // No: those spaces stay on Don't import.
    var declined = ArcImportFlow()
    declined.update(profiles: [homeProfile], sidebar: sidebar)
    declined.declineCreating()
    check(!declined.asksToCreate(sidebar) && declined.choice(for: work) == .skip, "No leaves them on Don't import")
    declined.update(profiles: [homeProfile, newWork], sidebar: sidebar)
    check(declined.toOpen.isEmpty, "and opens no windows")
}

do {
    // A copy already quiet when the window opens, with Safari in the background: ready, not "off".
    let quiet = ArcImportProfile(id: UUID(), name: "Work", isDefault: false, key: workKey, isLive: false, isKnownOff: false,
                                 isQuietInBackground: true)
    // One that went quiet with Safari in front: off.
    let quietInFront = ArcImportProfile(id: UUID(), name: "Other", isDefault: false, key: ProfileKey(rawValue: "99999999-0000-0000-0000-000000000000"),
                                        isLive: false, isKnownOff: false)
    var flow = ArcImportFlow()
    flow.update(profiles: [quiet, quietInFront], sidebar: sidebar)
    check(flow.isReady(quiet) && flow.notReady(quiet) == nil, "a copy quiet only because Safari is in the background is ready")
    check(flow.choice(for: work) == .profile(quiet), "and its namesake space starts on it")
    check(!flow.isReady(quietInFront) && flow.notReady(quietInFront) == .off, "a copy quiet with Safari in front is off")
    var foundOff = quiet
    foundOff.isKnownOff = true
    flow.update(profiles: [foundOff, quietInFront], sidebar: sidebar)
    check(!flow.isReady(foundOff), "quiet in the background, but found off since: not ready")

    // Blank names told apart.
    let blankA = ArcImportProfile(id: UUID(), name: "", isDefault: false, key: nil, isLive: false, isKnownOff: false)
    let blankB = ArcImportProfile(id: UUID(), name: "  ", isDefault: false, key: nil, isLive: false, isKnownOff: false)
    let blankDefault = ArcImportProfile(id: UUID(), name: "", isDefault: true, key: .defaultProfile, isLive: true, isKnownOff: false)
    var names = ArcImportFlow()
    names.update(profiles: [blankDefault, blankA, quiet, blankB], sidebar: nil)
    check([blankDefault, blankA, quiet, blankB].map(names.label) == ["Default profile", "Unnamed profile", "Work", "Unnamed profile 2"],
          "\([blankDefault, blankA, quiet, blankB].map(names.label))")
}

do {
    // A space with nothing to bring in, picked for a profile that went off, doesn't hold Import back.
    let emptyWork = changedItem("pin-work") { $0["childrenIds"] = [] }
    guard case .success(let withEmpty) = parse(emptyWork) else { fatalError("the changed file reads") }
    let homeProfile = ArcImportProfile(id: UUID(), name: "Home", isDefault: true, key: .defaultProfile, isLive: true, isKnownOff: false)
    let workProfile = ArcImportProfile(id: UUID(), name: "Work", isDefault: false, key: workKey, isLive: true, isKnownOff: false)
    let sideProfile = ArcImportProfile(id: UUID(), name: "Side Project", isDefault: false, key: ProfileKey(rawValue: "88888888-0000-0000-0000-000000000000"),
                                       isLive: true, isKnownOff: false)
    var flow = ArcImportFlow()
    flow.update(profiles: [homeProfile, workProfile, sideProfile], sidebar: withEmpty)
    // Work and Side Project share Arc's Profile 1, whose Favorites (Calendar) make Work bring something. Without them,
    // Work brings nothing.
    var noFavorites = withEmpty
    noFavorites.favorites[ArcSidebar.ArcProfile(rawValue: "custom:Profile 1")] = []
    var workOff = workProfile
    workOff.isLive = false
    workOff.isKnownOff = true
    flow.update(profiles: [homeProfile, workOff, sideProfile], sidebar: noFavorites)
    check(flow.choice(for: noFavorites.spaces[1]) == .notReady(workOff), "the empty space's profile is shown as not ready")
    check(flow.canImport(noFavorites), "but an empty space with no Favorites to bring doesn't hold Import back")
    check(!flow.canImport(withEmpty), "one whose Arc profile has Favorites does")
}

do {
    // "Open a Window": one window at a time, whoever asks.
    let homeProfile = ArcImportProfile(id: UUID(), name: "Home", isDefault: true, key: .defaultProfile, isLive: true, isKnownOff: false)
    let unmatched = ArcImportProfile(id: UUID(), name: "Work", isDefault: false, key: nil, isLive: false, isKnownOff: false)
    var flow = ArcImportFlow()
    flow.update(profiles: [homeProfile, unmatched], sidebar: sidebar)
    check(flow.requestWindow(unmatched.id) && !flow.requestWindow(unmatched.id), "a second click while it waits adds nothing")
    check(!flow.requestWindow(homeProfile.id), "a ready profile needs no window")
    check(flow.nextToOpen() == unmatched.id, "asked-for windows open without the create flow")
    check(!flow.requestWindow(unmatched.id), "nor while it's being opened")
    check(flow.windowOpened(unmatched.id, true) && flow.finishOpening(unmatched.id) && flow.nextToOpen() == nil, "and just the one")

    // Racing the create flow's own window for the same profile.
    var racing = ArcImportFlow()
    racing.update(profiles: [homeProfile], sidebar: sidebar)
    racing.createProfiles(sidebar)
    racing.update(profiles: [homeProfile, unmatched], sidebar: sidebar)
    check(racing.toOpen == [unmatched.id] && !racing.requestWindow(unmatched.id), "a profile the create flow will open isn't asked for twice")
    _ = racing.nextToOpen()
    check(!racing.requestWindow(unmatched.id) && racing.nextToOpen() == nil, "nor while the create flow opens it")
    _ = racing.stopWaiting(sidebar)
    check(racing.requested.isEmpty && racing.toOpen.isEmpty, "Stop Waiting drops asked-for windows too")
}

do {
    // Today's count counts the tabs inside a skipped item, not the item.
    let todayWithFolder = changedContainer { container in
        var items = container["items"] as! [Any]
        let unpin = items.firstIndex { ($0 as? String) == "unpin-home" }! + 1
        var today = items[unpin] as! [String: Any]
        today["childrenIds"] = ["t-today1", "t-today2", "today-easel"]
        items[unpin] = today
        items += ["today-easel", ["id": "today-easel", "title": "Board", "data": ["easel": [:]], "childrenIds": ["today-a", "today-b"]],
                  "today-a", ["id": "today-a", "title": NSNull(), "data": ["tab": ["savedURL": "https://a.example.com/", "savedTitle": "A"]]],
                  "today-b", ["id": "today-b", "title": NSNull(), "data": ["tab": ["savedURL": "https://b.example.com/", "savedTitle": "B"]]]]
        container["items"] = items
    }
    if case .success(let read) = parse(todayWithFolder) {
        check(read.spaces[0].unpinnedCount == 4, "two tabs, and an easel holding two: 4 unpinned tabs (\(read.spaces[0].unpinnedCount))")
    } else {
        check(false, "the changed file reads")
    }
}

// MARK: - Into the store, and state.json

let stateFolder = FileManager.default.temporaryDirectory.appending(path: "arc-import-checks-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: stateFolder, withIntermediateDirectories: true)

do {
    let stateURL = stateFolder.appending(path: "state.json")
    let store = TabStore(stateURL: stateURL)
    store.importIntoLists { $0.insert(Bookmark(title: "Mine", url: "https://example.com/mine"), into: .pinned(personalKey)) }
    let keysBefore = Set((try! JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as! [String: Any]).keys)
    let savedBefore = try! Data(contentsOf: stateURL)

    // The backup: next to state.json, with the date in the name, holding what was there.
    let date = Date(timeIntervalSinceReferenceDate: 815_000_000)
    let name = ArcImport.backupName(at: date)
    check(name.hasPrefix("state before Arc import ") && name.hasSuffix(".json") && name.contains("at"), "the backup's name has the date: \(name)")
    let backup = try! ArcImport.backUp(stateAt: stateURL, as: name)
    check(backup?.deletingLastPathComponent().standardizedFileURL == stateFolder.standardizedFileURL, "the backup is next to state.json")
    check(backup.flatMap { try? Data(contentsOf: $0) } == savedBefore, "the backup holds state.json as it was")
    let second = try! ArcImport.backUp(stateAt: stateURL, as: name)
    check(second != backup && second?.lastPathComponent.hasSuffix(" 2.json") == true, "a second backup that second doesn't replace the first")
    check(try! ArcImport.backUp(stateAt: stateFolder.appending(path: "none.json"), as: name) == nil, "no state.json, nothing to back up")

    // One change, saved at once.
    var outcome = ArcImport.Outcome()
    store.importIntoLists { outcome = ArcImport.apply(sidebar, picks: ["space-home": personalKey, "space-work": workKey, "space-side": workKey], to: &$0) }
    check(outcome.pinnedItems == 7, "\(outcome)")
    let saved = try! JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as! [String: Any]
    check(Set(saved.keys) == keysBefore, "nothing new in state.json: \(Set(saved.keys).symmetricDifference(keysBefore))")
    let flat = (saved["pinned"] as? [String: [[String: Any]]])?[personalKey.rawValue]?.compactMap { $0["title"] as? String }
    check(flat == ["Mine", "Morning news", "Soup of the Day", "bread.example.com", "Left", "Right"],
          "the flat pinned key, which versions without folders read, has every imported item: \(String(describing: flat))")

    // This build (1.4.0's state.json) reads it back as it was.
    let reloaded = TabStore(stateURL: stateURL)
    check(reloaded.bookmarkLists == store.bookmarkLists, "state.json reads back with every imported item and folder")
    check(pinnedText(reloaded.bookmarkLists.pinnedTree(of: workKey)) == ["[Work", "Docs", "]", "[Side Project", "Repo", "]"],
          "folders come back closed")
}

do {
    // An import at the deepest depth there can be saves and reads back.
    guard case .success(let deepest) = parse(atMax) else { fatalError("the deep file reads") }
    let stateURL = stateFolder.appending(path: "deep.json")
    let store = TabStore(stateURL: stateURL)
    store.importIntoLists { ArcImport.apply(deepest, picks: ["space-side": workKey], to: &$0) }
    let reloaded = TabStore(stateURL: stateURL)
    check(reloaded.bookmarkLists.pinnedTree(of: workKey).allFolders.count == ArcSidebar.maxDepth - 1
          && reloaded.bookmarkLists.items(in: .pinned(workKey)).map(\.title) == ["Repo"],
          "\(ArcSidebar.maxDepth - 1) folders deep survives saving and reloading state.json")
}

try? FileManager.default.removeItem(at: stateFolder)

if failures == 0 {
    print("Arc import checks passed")
} else {
    print("\(failures) Arc import check(s) failed")
    exit(1)
}
