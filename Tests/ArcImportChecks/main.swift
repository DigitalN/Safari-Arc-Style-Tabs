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

// Folders nested deeper than the reader goes (300) make the file unreadable, rather than risk the stack.
let deep = changedContainer { container in
    var items = container["items"] as! [Any]
    var pin = items[items.firstIndex { ($0 as? String) == "pin-side" }! + 1] as! [String: Any]
    pin["childrenIds"] = ["deep-0"]
    items[items.firstIndex { ($0 as? String) == "pin-side" }! + 1] = pin
    for level in 0..<300 {
        items.append("deep-\(level)")
        items.append(["id": "deep-\(level)", "title": "Level \(level)", "data": ["list": [:]],
                      "childrenIds": level < 299 ? ["deep-\(level + 1)"] : ["t-repo"]])
    }
    container["items"] = items
}
unrecognized(deep, "folders nested deeper than the reader goes")

// A file without Favorites still reads, with none.
if case .success(let noFavorites) = parse(changedContainer { $0["topAppsContainerIDs"] = nil }) {
    check(noFavorites.favorites.isEmpty && noFavorites.spaces.count == 3, "a file without Favorites has none")
} else {
    check(false, "a file without Favorites reads")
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

    // Cut off every time.
    let cut = ArcFile.read(at: url, attempts: 2, pause: 0) { _ in Data(sidebarData.prefix(100)) }
    check(cut == .saving, "a file cut off every time is said to be saving, with Refresh")

    // Laid out another way: no point trying again.
    var unknownReads = 0
    let unknown = ArcFile.read(at: url, attempts: 3, pause: 0) { _ in unknownReads += 1; return Data("{\"spaces\": []}".utf8) }
    if case .unreadable = unknown {} else { check(false, "a file the reader doesn't know is unreadable: \(unknown)") }
    check(unknownReads == 2, "a file the reader doesn't know is read once")

    let missing = ArcFile.read(at: url, attempts: 2, pause: 0) { _ in throw CocoaError(.fileReadNoSuchFile) }
    check(missing == .missing, "no file")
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
    check(ArcImport.favoritesCount(sidebar, picks: picks) == 4, "the preview counts the same Favorites")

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

try? FileManager.default.removeItem(at: stateFolder)

if failures == 0 {
    print("Arc import checks passed")
} else {
    print("\(failures) Arc import check(s) failed")
    exit(1)
}
