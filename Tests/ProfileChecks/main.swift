import Foundation

// Checks for the profile buttons (#33): reading Safari's profile identifiers, finding them in its
// Accessibility tree, keeping the list up to date, telling which profile a window is in, which
// extension copy is a profile's, when Side Tabs counts as off in a profile, which window a switch
// brings forward, what profiles.json keeps across a restart, and the user's order of the buttons (#88).
// No Safari involved.
//
// The trees are in ../TabBarFinderChecks/trees, recorded by #28 on Safari 27 with three profiles: the
// default "Personal" (person.fill), a second "Personal" (person.lanyardcard.fill) and "Work"
// (graduationcap.fill). Real names were replaced with these before they were kept.
//
//   safari-menubar-personal-window-front.json         The Safari, File and View menus; ⌘N is on the
//   safari-menubar-second-personal-window-front.json  first item in one and on the third in the other.
//   window-personal-test-page.json, window-work-new-window-start-page.json, window-private.json,
//   window-personal-minimized-real.json               Windows: two profiles, private, minimized.
//   settings-profiles-*.json, settings-extensions-pane.json   Safari's Settings.
//   compact-window.json, compact-fullscreen.json      Safari 26 (#20), whose profile button named no
//                                                     profile; in full screen the toolbar is in a group.
//   constructed-file-menu-two-profiles.json           Made up from a screenshot of Safari 27.2 with two
//                                                     profiles (#40): no New Window submenu, the profiles'
//                                                     items at the top of the File menu, the default first
//                                                     with ⌥⇧⌘0, the front window's with ⌘N. The identifiers
//                                                     are assumed to be the submenu's; the live test checks.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

// MARK: - Recorded trees

/// Which elements a search read the children of, as `role#identifier`. Each read is a round trip
/// to Safari, so the searches should read only what they need.
nonisolated(unsafe) var reads: [String] = []

struct Node: Decodable, ProfileTreeNode {
    var role: String?
    var subrole: String?
    var identifier: String?
    var title: String?
    var commandCharacter: String?
    var commandModifiers: Int?
    var kids: [Node]

    enum CodingKeys: String, CodingKey {
        case role, subrole, identifier, title
        case commandCharacter = "cmdChar"
        case commandModifiers = "cmdModifiers"
        case kids = "children"
    }

    init(role: String? = nil, identifier: String? = nil, title: String? = nil, commandCharacter: String? = nil, commandModifiers: Int? = nil, _ kids: [Node] = []) {
        self.role = role
        self.identifier = identifier
        self.title = title
        self.commandCharacter = commandCharacter
        self.commandModifiers = commandModifiers
        self.kids = kids
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        role = try values.decodeIfPresent(String.self, forKey: .role)
        subrole = try values.decodeIfPresent(String.self, forKey: .subrole)
        identifier = try values.decodeIfPresent(String.self, forKey: .identifier)
        title = try values.decodeIfPresent(String.self, forKey: .title)
        commandCharacter = try values.decodeIfPresent(String.self, forKey: .commandCharacter)
        commandModifiers = try values.decodeIfPresent(Int.self, forKey: .commandModifiers)
        kids = try values.decodeIfPresent([Node].self, forKey: .kids) ?? []
    }

    func children() -> [Node] {
        reads.append("\(role ?? "?")#\(identifier ?? "")")
        return kids
    }
}

let treesFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().appending(path: "TabBarFinderChecks/trees")

func tree(_ name: String) -> Node {
    do {
        return try JSONDecoder().decode(Node.self, from: Data(contentsOf: treesFolder.appending(path: "\(name).json")))
    } catch {
        print("FAIL: can't read tree \(name): \(error)")
        exit(1)
    }
}

// MARK: - Identifiers

do {
    let personal = ProfileIdentifiers.menuItem("NewPersonalWindow?isDefaultProfile=true")
    check(personal?.name == "Personal" && personal?.isDefault == true, "default profile's menu item")
    let work = ProfileIdentifiers.menuItem("NewWorkWindow?isDefaultProfile=false")
    check(work?.name == "Work" && work?.isDefault == false, "another profile's menu item")
    check(ProfileIdentifiers.menuItem("NewWindow WorksWindow?isDefaultProfile=false")?.name == "Window Works", "a name with Window in it")
    check(ProfileIdentifiers.menuItem("NewMy Work & Play=1?Window?isDefaultProfile=false")?.name == "My Work & Play=1?", "a name with spaces, &, = and ?")
    check(ProfileIdentifiers.menuItem("NewMy%20WorkWindow?isDefaultProfile=false")?.name == "My Work", "a percent-encoded name")
    check(ProfileIdentifiers.menuItem("NewWindow?isDefaultProfile=maybe") == nil, "an unknown flag")
    for other in ["NewPrivateWindow", "NewTab", "NewWindowSubmenuItem", "NewEmptyTabGroupMenuItem", "OpenLocation", ""] {
        check(ProfileIdentifiers.menuItem(other) == nil, "\(other) is no profile's item")
    }
    check(ProfileIdentifiers.menuItem(nil) == nil, "no identifier")

    let button = ProfileIdentifiers.toolbarButton("TabGroupPickerButton?Profile=Personal&Icon=person.fill")
    check(button?.name == "Personal" && button?.symbol == "person.fill", "toolbar button: name and symbol")
    let ampersand = ProfileIdentifiers.toolbarButton("TabGroupPickerButton?Profile=Work & Play&Icon=star.fill")
    check(ampersand?.name == "Work & Play" && ampersand?.symbol == "star.fill", "toolbar button: a name with &")
    let tricky = ProfileIdentifiers.toolbarButton("TabGroupPickerButton?Profile=A=B&Icon=C&Icon=bag.fill")
    check(tricky?.name == "A=B&Icon=C" && tricky?.symbol == "bag.fill", "toolbar button: the symbol is after the last &Icon=")
    check(ProfileIdentifiers.toolbarButton("TabGroupPickerButton?Profile=My%20Work&Icon=star.fill")?.name == "My Work", "toolbar button: percent-encoded name")
    let noIcon = ProfileIdentifiers.toolbarButton("TabGroupPickerButton?Profile=Personal")
    check(noIcon?.name == "Personal" && noIcon?.symbol == nil, "toolbar button without a symbol")
    check(ProfileIdentifiers.toolbarButton("TabGroupPickerButton?Profile") == nil, "Safari 26's button names no profile")
    check(ProfileIdentifiers.toolbarButton("SidebarButton") == nil, "another toolbar button")

    check(ProfileIdentifiers.sameName("My Work", "MyWork"), "a name without its spaces is the same")
    check(!ProfileIdentifiers.sameName("Work", "Personal"), "different names")
    check(ProfileIdentifiers.isBrowserWindow("SafariWindow?IsSecure=false&UUID=X") && !ProfileIdentifiers.isBrowserWindow("_NS:111"), "browser windows vs Settings")

    let parsed = ProfileIdentifiers.menuProfiles([
        ("NewPersonalWindow?isDefaultProfile=true", "N", 0),
        ("NewPersonalWindow?isDefaultProfile=false", "1", 3),
        ("SomethingElse", nil, nil),
        ("NewWorkWindow?isDefaultProfile=false", "2", 3),
    ])
    check(parsed.map(\.name) == ["Personal", "Personal", "Work"], "menu items in order, others skipped")
    check(parsed.map(\.hasNewWindowShortcut) == [true, false, false], "⌘N is only the item with N and no modifiers")
}

// MARK: - The menus in recorded trees

do {
    reads = []
    let bar = tree("safari-menubar-personal-window-front")
    guard case .profiles(let items)? = ProfileTree.newWindowMenu(in: bar) else {
        check(false, "File → New Window not found")
        exit(1)
    }
    check(items.map(\.profile.name) == ["Personal", "Personal", "Work"], "three profiles in Safari's order, got \(items.map(\.profile.name))")
    check(items.map(\.profile.isDefault) == [true, false, false], "the first is the default")
    check(items.map(\.profile.hasNewWindowShortcut) == [true, false, false], "⌘N on the default profile's item")
    check(items.map(\.node.identifier) == ["NewPersonalWindow?isDefaultProfile=true", "NewPersonalWindow?isDefaultProfile=false", "NewWorkWindow?isDefaultProfile=false"], "the items to press")
    check(!reads.contains { $0.contains("ApplicationMenu") || $0.contains("_NS:889") }, "only the File menu is read, not \(reads)")
    // Every File menu item's submenu is looked at (#40), but only one level down, and nothing else.
    let fileItems = bar.kids[2].kids[0].kids.count
    check(reads.count <= fileItems + 4, "reading the menu reads the File menu and its submenus only, took \(reads.count) for \(fileItems) items")
    check(!reads.contains { $0.hasPrefix("AXMenuItem#New") && $0.contains("?isDefaultProfile") }, "a profile's item's own children aren't read")

    let other = tree("safari-menubar-second-personal-window-front")
    if case .profiles(let items)? = ProfileTree.newWindowMenu(in: other) {
        check(items.map(\.profile.hasNewWindowShortcut) == [false, false, true], "⌘N moved to the third item")
    } else {
        check(false, "File → New Window not found in the second menu")
    }

    reads = []
    let manage = ProfileTree.manageProfilesItem(in: bar)
    check(manage?.identifier == "ManageProfilesMenuItem", "Safari → Manage Profiles… found")
    check(!reads.contains("AXMenu#SafariFileMenu"), "the File menu isn't read for it")

    // A menu bar with an extra item before File: still found, by identifier.
    let fileMenu = Node(role: "AXMenu", identifier: "SafariFileMenu", [
        Node(role: "AXMenuItem", identifier: "NewWindowSubmenuItem", [
            Node(role: "AXMenu", identifier: "NewWindowSubmenu", [
                Node(role: "AXMenuItem", identifier: "NewWorkWindow?isDefaultProfile=false", commandCharacter: "N", commandModifiers: 0),
                Node(role: "AXMenuItem", identifier: "NewHomeWindow?isDefaultProfile=true", commandCharacter: "0", commandModifiers: 3),
            ]),
        ]),
    ])
    let shifted = Node(role: "AXMenuBar", [
        Node(role: "AXMenuBarItem"), Node(role: "AXMenuBarItem", [Node(role: "AXMenu", identifier: "ApplicationMenu")]),
        Node(role: "AXMenuBarItem", [Node(role: "AXMenu", identifier: "SomeoneElsesMenu")]),
        Node(role: "AXMenuBarItem", [fileMenu]),
    ])
    if case .profiles(let items)? = ProfileTree.newWindowMenu(in: shifted) {
        check(items.map(\.profile.name) == ["Work", "Home"] && items[1].profile.isDefault, "File menu found away from its usual place")
    } else {
        check(false, "File menu away from its usual place not found")
    }

    // Safari without profiles: File → New Window is a plain item.
    let single = Node(role: "AXMenuBar", [
        Node(role: "AXMenuBarItem"), Node(role: "AXMenuBarItem"),
        Node(role: "AXMenuBarItem", [Node(role: "AXMenu", identifier: "SafariFileMenu", [
            Node(role: "AXMenuItem", identifier: "NewWindow", commandCharacter: "N", commandModifiers: 0),
        ])]),
    ])
    if case .singleProfile? = ProfileTree.newWindowMenu(in: single) {} else {
        check(false, "a File menu without the submenu means a single profile")
    }
    check(ProfileTree.newWindowMenu(in: Node(role: "AXMenuBar")) == nil, "no File menu: nothing read")

    // Pressing: the item at the profile's position, or the one with its name if the menu changed.
    let entries = items.map { ($0.node, $0.profile) }
    let work = SafariProfile(name: "Work", isDefault: false)
    check(ProfileTree.newWindowItem(for: work, at: 2, among: entries)?.identifier == "NewWorkWindow?isDefaultProfile=false", "Work's item by position")
    check(ProfileTree.newWindowItem(for: work, at: 1, among: entries)?.identifier == "NewWorkWindow?isDefaultProfile=false", "Work's item by name when its position changed")
    let second = SafariProfile(name: "Personal", isDefault: false)
    check(ProfileTree.newWindowItem(for: second, at: 1, among: entries)?.identifier == "NewPersonalWindow?isDefaultProfile=false", "the second Personal by position and flag")
    check(ProfileTree.newWindowItem(for: SafariProfile(name: "Gone", isDefault: false), at: 3, among: entries) == nil, "a deleted profile has no item")
    let defaultProfile = SafariProfile(name: "Personal", isDefault: true)
    check(ProfileTree.newWindowItem(for: defaultProfile, at: 1, among: entries)?.identifier == "NewPersonalWindow?isDefaultProfile=true", "the default profile by its flag, not the other Personal")
}

// MARK: - Profiles' items wherever Safari puts them, and the menu's shape for the log (#40)

/// A File menu (in a menu bar, at its usual place) with these items.
func fileMenuBar(_ items: [Node]) -> Node {
    Node(role: "AXMenuBar", [
        Node(role: "AXMenuBarItem"),
        Node(role: "AXMenuBarItem", [Node(role: "AXMenu", identifier: "ApplicationMenu")]),
        Node(role: "AXMenuBarItem", [Node(role: "AXMenu", identifier: "SafariFileMenu", items)]),
    ])
}
func item(_ identifier: String?, _ submenu: Node? = nil) -> Node {
    Node(role: "AXMenuItem", identifier: identifier, submenu.map { [$0] } ?? [])
}
func profileNames(_ result: ProfileTree.NewWindowMenu<Node>?) -> [String]? {
    guard case .profiles(let entries)? = result else { return nil }
    return entries.map { ($0.profile.isDefault ? "*" : "") + $0.profile.name }
}

do {
    let topLevel = fileMenuBar([
        item("NewHomeWindow?isDefaultProfile=true"), item("NewWorkWindow?isDefaultProfile=false"),
        item("NewPrivateWindow"), item("NewTab"), item("OpenLocation"),
    ])
    check(profileNames(ProfileTree.newWindowMenu(in: topLevel)) == ["*Home", "Work"], "two profiles as items of the File menu itself")

    let otherSubmenu = fileMenuBar([
        item("NewProfileWindowItem", Node(role: "AXMenu", identifier: "SomethingElse", [
            item("NewHomeWindow?isDefaultProfile=true"), item("NewWorkWindow?isDefaultProfile=false"),
        ])),
        item("NewPrivateWindow"),
    ])
    check(profileNames(ProfileTree.newWindowMenu(in: otherSubmenu)) == ["*Home", "Work"], "two profiles in a submenu with another identifier")

    let mixed = fileMenuBar([
        item("NewHomeWindow?isDefaultProfile=true"),
        item("NewWindowSubmenuItem", Node(role: "AXMenu", identifier: "NewWindowSubmenu", [item("NewWorkWindow?isDefaultProfile=false")])),
        item("NewTravelWindow?isDefaultProfile=false"),
    ])
    check(profileNames(ProfileTree.newWindowMenu(in: mixed)) == ["*Home", "Work", "Travel"], "items at both levels, in menu order")

    // Two profiles, as Safari 27.2 shows them: at the top of the File menu, no submenu (#40).
    let twoProfiles = tree("constructed-file-menu-two-profiles")
    if case .profiles(let entries)? = ProfileTree.newWindowMenu(in: twoProfiles) {
        check(entries.map(\.profile.name) == ["Personal", "Work"] && entries.map(\.profile.isDefault) == [true, false],
              "two profiles at the top of the File menu, the default first")
        check(entries.map(\.profile.hasNewWindowShortcut) == [false, true], "⌘N on the front window's profile, not on New Private Window (⇧⌘N)")
        let work = SafariProfile(name: "Work", isDefault: false)
        check(ProfileTree.newWindowItem(for: work, at: 1, among: entries.map { ($0.node, $0.profile) })?.identifier == "NewWorkWindow?isDefaultProfile=false",
              "Work's item to press")
    } else {
        check(false, "the two-profile File menu came up with no profiles")
    }
    let twoShape = ProfileTree.shape(of: ProfileTree.fileMenuItems(in: twoProfiles) ?? [])
    check(twoShape.hasPrefix("New<profile>Window?…, New<profile>Window?…, NewPrivateWindow, NewTab, NewEmptyTabGroupMenuItem, OpenFile"),
          "the two-profile menu's shape, got \(twoShape)")

    let plain = fileMenuBar([item("NewWindow"), item("NewPrivateWindow"), item("NewTab")])
    if case .singleProfile? = ProfileTree.newWindowMenu(in: plain) {} else { check(false, "one profile: a plain New Window item") }
    let emptySubmenu = fileMenuBar([item("NewWindowSubmenuItem", Node(role: "AXMenu", identifier: "NewWindowSubmenu")), item("NewTab")])
    if case .singleProfile? = ProfileTree.newWindowMenu(in: emptySubmenu) {} else { check(false, "a submenu with nothing in it: no profiles found") }

    // The shape for the log: identifiers cut at "?", no profile's name anywhere.
    let recorded = ProfileTree.fileMenuItems(in: tree("safari-menubar-personal-window-front")) ?? []
    let shape = ProfileTree.shape(of: recorded)
    check(shape.hasPrefix("NewWindowSubmenuItem [AXMenu NewWindowSubmenu: New<profile>Window?…, New<profile>Window?…, New<profile>Window?…], NewPrivateWindow, NewTab"),
          "the recorded menu's shape, got \(shape.prefix(160))")
    check(!shape.contains("Personal") && !shape.contains("Work") && !shape.contains("isDefaultProfile"), "no names in the shape")
    let odd = ProfileTree.shape(of: ProfileTree.fileMenuItems(in: fileMenuBar([
        item("NewSecretWindow"), item("NewSecretWindow?flag=1"), item("NewWindow"), item("NewPrivateWindow"), item(nil), item("OpenFile?x=Secret"),
    ])) ?? [])
    check(odd == "New<?>Window, New<?>Window?…, NewWindow, NewPrivateWindow, -, OpenFile?…", "anything shaped like a profile's item loses its name, got \(odd)")
}

// MARK: - Toolbars in recorded trees

do {
    func toolbar(_ name: String) -> ToolbarProfile {
        reads = []
        return ProfileTree.toolbarProfile(of: tree(name))
    }
    check(toolbar("window-personal-test-page") == .profile(name: "Personal", symbol: "person.fill"), "a Personal window")
    check(!reads.contains { $0.hasPrefix("AXOpaqueProviderGroup") || $0.hasPrefix("AXSplitGroup") || $0.hasPrefix("AXWebArea") },
          "the tab bar, the page and the area beside it aren't read: \(reads)")
    check(toolbar("window-work-new-window-start-page") == .profile(name: "Work", symbol: "graduationcap.fill"), "a Work window, right after it opened")
    check(toolbar("window-personal-minimized-real") == .profile(name: "Personal", symbol: "person.fill"), "a minimized window")
    check(toolbar("window-private") == .noProfileButton, "a private window has no profile button")
    check(toolbar("settings-profiles-general-tab") == .noProfileButton, "Settings has no profile button")
    check(toolbar("compact-window") == .profile(name: "", symbol: nil), "Safari 26's button names no profile")
    check(toolbar("compact-fullscreen") == .profile(name: "", symbol: nil), "in full screen the toolbar is inside a group")
    check(ProfileTree.toolbarProfile(of: Node(role: "AXWindow", [Node(role: "AXSplitGroup")])) == .unknown, "no toolbar: unknown, not private")
    // Made up, not recorded: the button inside a group of the toolbar, as the private window keeps
    // its sidebar button.
    let grouped = Node(role: "AXWindow", [Node(role: "AXToolbar", [
        Node(role: "AXGroup", [Node(role: "AXButton", identifier: "SidebarButton")]),
        Node(role: "AXGroup", [Node(role: "AXMenuButton", identifier: "TabGroupPickerButton?Profile=Work&Icon=bag.fill")]),
    ])])
    check(ProfileTree.toolbarProfile(of: grouped) == .profile(name: "Work", symbol: "bag.fill"), "a profile button inside a toolbar group")
}

// MARK: - Settings → Profiles in recorded trees

do {
    let general = tree("settings-profiles-general-tab")
    guard let pane = ProfileTree.profilesPane(in: general) else {
        check(false, "the Profiles pane not found")
        exit(1)
    }
    check(pane.identifier == "SafariProfilesPreferencesView", "the Profiles pane")
    let table = ProfileTree.profilesTable(in: pane)
    check(table?.children().filter { $0.role == "AXRow" }.count == 3, "one row per profile")
    let tabs = ProfileTree.profileTabs(in: pane)
    check(tabs.count == 2 && tabs[ProfileTree.extensionsTabIndex].title == "Extensions", "the Extensions tab is the second")
    let extensionsTab = tree("settings-profiles-extensions-tab")
    check(ProfileTree.profilesPane(in: extensionsTab).map { ProfileTree.profileTabs(in: $0).count } == 2, "the pane on its Extensions tab")
    check(ProfileTree.profilesPane(in: tree("settings-extensions-pane")) == nil, "Settings → Extensions isn't the Profiles pane")
    check(ProfileTree.profilesPane(in: tree("window-personal-test-page")) == nil, "a browser window isn't Settings")
}

// MARK: - Keeping the list up to date

let personalSymbol = "person.fill"
let secondSymbol = "person.lanyardcard.fill"
let workSymbol = "graduationcap.fill"
let keyB = ProfileKey(rawValue: "BBBBBBBB-0000-0000-0000-000000000000")
let keyW = ProfileKey(rawValue: "WWWWWWWW-0000-0000-0000-000000000000")
let keyX = ProfileKey(rawValue: "XXXXXXXX-0000-0000-0000-000000000000")

func menu(_ entries: [(String, Bool)]) -> [MenuProfile] {
    entries.map { MenuProfile(name: $0.0, isDefault: $0.1) }
}

let rememberedThree = [
    SafariProfile(name: "Personal", isDefault: true, symbol: personalSymbol),
    SafariProfile(name: "Personal", isDefault: false, symbol: secondSymbol, key: keyB),
    SafariProfile(name: "Work", isDefault: false, symbol: workSymbol, key: keyW),
]

do {
    let fresh = ProfileList.reconcile(remembered: [], menu: menu([("Personal", true), ("Personal", false), ("Work", false)]))
    check(fresh.map(\.name) == ["Personal", "Personal", "Work"], "first read: the menu's profiles")
    check(fresh.map(\.key) == [.defaultProfile, nil, nil], "the default profile's key is known; the others' aren't")
    check(fresh.allSatisfy { $0.symbol == nil }, "no symbols yet: the buttons show first letters")
    check(fresh[0].initial == "P" && SafariProfile(name: "work", isDefault: false).initial == "W", "first letters")

    let same = ProfileList.reconcile(remembered: rememberedThree, menu: menu([("Personal", true), ("Personal", false), ("Work", false)]))
    check(same == rememberedThree, "the same menu changes nothing")

    let deleted = ProfileList.reconcile(remembered: rememberedThree, menu: menu([("Personal", true), ("Work", false)]))
    check(deleted.map(\.id) == [rememberedThree[0].id, rememberedThree[2].id], "a deleted profile goes, the others keep their ids")
    check(deleted[1].key == keyW && deleted[1].symbol == workSymbol, "Work keeps its key and symbol at its new position")

    let added = ProfileList.reconcile(remembered: rememberedThree, menu: menu([("Personal", true), ("Personal", false), ("Work", false), ("Travel", false)]))
    check(Array(added.prefix(3)) == rememberedThree && added[3].name == "Travel" && added[3].symbol == nil && added[3].key == nil, "a new profile at the end")

    let renamed = ProfileList.reconcile(remembered: rememberedThree, menu: menu([("Personal", true), ("Personal", false), ("Office", false)]))
    check(renamed[2].id == rememberedThree[2].id && renamed[2].name == "Office", "a rename in place keeps the id")
    check(renamed[2].symbol == workSymbol && renamed[2].key == nil, "a renamed profile keeps its symbol but learns its key again")

    let reordered = ProfileList.reconcile(remembered: rememberedThree, menu: menu([("Personal", true), ("Work", false), ("Personal", false)]))
    check(reordered.map(\.id) == [rememberedThree[0].id, rememberedThree[2].id, rememberedThree[1].id], "a new order: each keeps its id by name")
    check(reordered[2].key == keyB, "the second Personal keeps its key")

    let swapped = ProfileList.reconcile(remembered: rememberedThree, menu: menu([("Personal", true), ("Work", false), ("Travel", false)]))
    check(swapped[1].id == rememberedThree[2].id && swapped[1].key == keyW, "deleted and added in one go: Work kept")
    check(swapped[2].key == nil && swapped[2].symbol == nil && swapped[2].id != rememberedThree[1].id, "the new profile doesn't inherit the deleted one's key or symbol")

    let single = ProfileList.reconcile(remembered: rememberedThree, menu: [MenuProfile(name: "", isDefault: true)])
    check(single.count == 1 && single[0].id == rememberedThree[0].id && single[0].key == .defaultProfile, "down to one profile: the default stays")

    var assigned = rememberedThree
    check(ProfileList.assign(keyX, to: assigned[2].id, in: &assigned) && assigned[2].key == keyX, "a new key for Work")
    check(ProfileList.assign(keyB, to: assigned[2].id, in: &assigned) && assigned[2].key == keyB && assigned[1].key == nil, "a key moves from the profile that had it")
    check(!ProfileList.assign(.defaultProfile, to: assigned[2].id, in: &assigned), "the default copy's key never goes to another profile")
    check(!ProfileList.assign(keyX, to: assigned[0].id, in: &assigned), "the default profile keeps its key")
}

// MARK: - Checking a read against open windows and live copies (#40)

extension Array {
    /// The element at `index`, or nil past the end, so a check fails rather than the checks crashing.
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

do {
    let defaultID = rememberedThree[0].id, secondID = rememberedThree[1].id, workID = rememberedThree[2].id
    let all = menu([("Personal", true), ("Personal", false), ("Work", false)])
    let single = [MenuProfile(name: "", isDefault: true)]
    let workWindow = ToolbarProfile.profile(name: "Work", symbol: workSymbol)
    let secondWindow = ToolbarProfile.profile(name: "Personal", symbol: secondSymbol)
    let start = Date(timeIntervalSince1970: 1_000_000)
    func update(_ remembered: [SafariProfile], _ read: [MenuProfile], windows: [ToolbarProfile] = [], live: Set<ProfileKey> = [],
                missing: [UUID: Date] = [:], at: TimeInterval = 0, mayDrop: Bool = true) -> ProfileListUpdate {
        ProfileList.update(remembered, read: read, evidence: ProfileEvidence(toolbars: windows, liveKeys: live),
                           missingSince: missing, now: start.addingTimeInterval(at), mayDrop: mayDrop)
    }

    let full = update(rememberedThree, all, windows: [workWindow])
    check(full.profiles == rememberedThree && full.agrees, "a read that has every profile agrees")

    // What happened in #40: a read that found one profile, with a Work window open.
    let short = update(rememberedThree, single, windows: [workWindow], live: [.defaultProfile, keyB])
    check(short.profiles.map(\.id) == [defaultID, secondID, workID], "a short read takes no button away, and keeps the order")
    check(short.profiles[safe: 2]?.symbol == workSymbol && short.profiles[safe: 2]?.key == keyW && short.profiles[safe: 0]?.name == "Personal",
          "kept profiles keep their symbol and key, and the default its name")
    check(short.keptForWindows == [workID] && short.keptForCopies == [secondID] && !short.agrees, "kept for an open window and for a live copy; read again")
    check(short.missingSince.isEmpty && short.removed.isEmpty, "a profile something still shows isn't on its way out")

    // A deleted profile: nothing shows it, so it goes once two reads about a second apart agree.
    let deleted = menu([("Personal", true), ("Work", false)])
    let first = update(rememberedThree, deleted)
    check(first.profiles.map(\.id) == [defaultID, secondID, workID] && first.awaitingSecondRead == [secondID] && !first.agrees,
          "the first read that lacks it keeps it, and asks for a second")
    let soon = update(first.profiles, deleted, missing: first.missingSince, at: 0.5)
    check(soon.profiles.count == 3 && soon.awaitingSecondRead == [secondID], "half a second later is too soon to agree")
    let second = update(soon.profiles, deleted, missing: soon.missingSince, at: 1.5)
    check(second.profiles.map(\.id) == [defaultID, workID] && second.removed == [secondID] && second.agrees, "a second read a second later agrees: it goes")
    let starting = update(soon.profiles, deleted, missing: soon.missingSince, at: 1.5, mayDrop: false)
    check(starting.profiles.count == 3 && starting.removed.isEmpty, "not while Safari or Side Tabs is starting")
    let back = update(first.profiles, all, missing: first.missingSince, at: 1.5)
    check(back.profiles == rememberedThree && back.missingSince.isEmpty && back.agrees, "a read that has it again forgets it was missing")
    let stillLive = update(first.profiles, deleted, live: [keyB], missing: first.missingSince, at: 1.5)
    check(stillLive.profiles.count == 3 && stillLive.keptForCopies == [secondID], "while its copy is live, it stays, until the copy goes quiet")

    // From two profiles to one, where the menu changes shape.
    let two = [rememberedThree[0], rememberedThree[2]]
    let toOne = update(update(two, single).profiles, single, missing: update(two, single).missingSince, at: 1)
    check(toOne.profiles.map(\.id) == [defaultID] && toOne.profiles[safe: 0]?.name == "Personal", "two to one: Work goes after two reads, the default keeps its name")
    // And from one to two: a new profile shows at once.
    let toTwo = update([rememberedThree[0]], menu([("Personal", true), ("Travel", false)]))
    check(toTwo.profiles.map(\.name) == ["Personal", "Travel"] && toTwo.agrees, "one to two: the new profile at once")

    // Between two and three profiles Safari moves the items between the File menu's top level and a
    // submenu, both ways. Read from the trees, so the shapes are the ones the parser sees.
    func menuProfiles(_ name: String) -> [MenuProfile] {
        guard case .profiles(let entries)? = ProfileTree.newWindowMenu(in: tree(name)) else { return [] }
        return entries.map(\.profile)
    }
    let threeShape = menuProfiles("safari-menubar-personal-window-front")
    let twoShape = menuProfiles("constructed-file-menu-two-profiles")
    let twoKnown = [rememberedThree[0], rememberedThree[2]]
    let grown = update(twoKnown, threeShape)
    check(grown.profiles.map(\.name) == ["Personal", "Personal", "Work"] && grown.agrees, "two to three: the submenu's three, at once")
    check(grown.profiles[safe: 0]?.id == defaultID && grown.profiles[safe: 2]?.id == workID && grown.profiles[safe: 2]?.key == keyW,
          "the two known before keep their ids and keys")
    let shrinking = update(rememberedThree, twoShape)
    check(shrinking.profiles.count == 3 && shrinking.awaitingSecondRead == [secondID], "three to two: the top-level read lacks one, kept for a second read")
    let shrunk = update(shrinking.profiles, twoShape, missing: shrinking.missingSince, at: 1)
    check(shrunk.profiles.map(\.id) == [defaultID, workID] && shrunk.profiles[safe: 1]?.key == keyW && shrunk.agrees, "and then it goes; Work keeps its key")

    // A profiles.json left with one profile by an earlier build.
    let repaired = update([rememberedThree[0]], all)
    check(repaired.profiles.map(\.name) == ["Personal", "Personal", "Work"] && repaired.agrees, "a good read brings the others back")
    let fromWindows = update([rememberedThree[0]], single, windows: [workWindow, secondWindow, .profile(name: "Personal", symbol: personalSymbol), .noProfileButton])
    check(fromWindows.profiles.map(\.name) == ["Personal", "Work", "Personal"] && fromWindows.profiles[safe: 1]?.symbol == workSymbol && fromWindows.profiles[safe: 2]?.symbol == secondSymbol,
          "while the menu still comes up short, open windows bring their profiles back")
    check(fromWindows.addedFromWindows.count == 2 && !fromWindows.agrees, "and it's read again")
    let thenRead = update(fromWindows.profiles, all, windows: [workWindow])
    check(thenRead.profiles.count == 3 && thenRead.profiles[safe: 2]?.id == fromWindows.profiles[safe: 1]?.id, "the next good read keeps the ones windows brought back, in Safari's order")

    // A rename, its window's toolbar already saying the new name.
    let renamed = update(rememberedThree, menu([("Personal", true), ("Personal", false), ("Office", false)]), windows: [.profile(name: "Office", symbol: workSymbol)])
    check(renamed.profiles[safe: 2]?.id == workID && renamed.profiles[safe: 2]?.name == "Office" && renamed.agrees, "a rename keeps the profile, and agrees with its window")

    // A read without the default (half built) while the default's copy runs.
    let noDefault = update(rememberedThree, menu([("Personal", false), ("Work", false)]), live: [.defaultProfile])
    check(noDefault.profiles.first?.id == defaultID && noDefault.keptForCopies == [defaultID], "the default kept in its place for its live copy")
}

// MARK: - Which profile a window is in

func window(_ key: ProfileKey, _ active: String?, incognito: Bool = false) -> CopyWindow {
    CopyWindow(key: key, incognito: incognito, activeTitle: active)
}

do {
    let unknownSymbols = rememberedThree.map { profile -> SafariProfile in
        var copy = profile
        copy.symbol = nil
        if !copy.isDefault { copy.key = nil }
        return copy
    }
    let work = ToolbarProfile.profile(name: "Work", symbol: workSymbol)
    check(ProfileRules.resolve(work, windowTitle: "Work — A", profiles: unknownSymbols, copyWindows: []) == .profile(unknownSymbols[2].id), "a name only one profile has")
    check(ProfileRules.resolve(.profile(name: "Travel", symbol: nil), windowTitle: nil, profiles: unknownSymbols, copyWindows: []) == .unknownName, "a name the list doesn't have")
    check(ProfileRules.resolve(.noProfileButton, windowTitle: "A", profiles: unknownSymbols, copyWindows: []) == .noProfile, "a private window is no profile's")
    check(ProfileRules.resolve(.unknown, windowTitle: "A", profiles: unknownSymbols, copyWindows: []) == .noProfile, "an unread toolbar is no profile yet")

    let second = ToolbarProfile.profile(name: "Personal", symbol: secondSymbol)
    let first = ToolbarProfile.profile(name: "Personal", symbol: personalSymbol)
    check(ProfileRules.resolve(second, windowTitle: "Personal — A", profiles: unknownSymbols, copyWindows: []) == .ambiguous, "two Personal profiles, nothing known: can't tell")
    check(ProfileRules.resolve(second, windowTitle: "Personal — A", profiles: rememberedThree, copyWindows: []) == .profile(rememberedThree[1].id), "told apart by symbol")
    check(ProfileRules.resolve(first, windowTitle: "Personal — A", profiles: rememberedThree, copyWindows: []) == .profile(rememberedThree[0].id), "the default one by its symbol")

    var oneKnown = unknownSymbols
    oneKnown[0].symbol = personalSymbol
    check(ProfileRules.resolve(second, windowTitle: "Personal — A", profiles: oneKnown, copyWindows: []) == .profile(oneKnown[1].id), "by elimination: the other's symbol is known and differs")
    check(ProfileRules.resolve(first, windowTitle: "Personal — A", profiles: oneKnown, copyWindows: []) == .profile(oneKnown[0].id), "the known symbol")

    let defaultLists = [window(.defaultProfile, "A"), window(keyW, "B")]
    check(ProfileRules.resolve(first, windowTitle: "Personal — A", profiles: unknownSymbols, copyWindows: defaultLists) == .profile(unknownSymbols[0].id), "told apart by the default profile's copy listing the window")
    var keyed = unknownSymbols
    keyed[1].key = keyB
    check(ProfileRules.resolve(second, windowTitle: "Personal — C", profiles: keyed, copyWindows: [window(keyB, "C")]) == .profile(keyed[1].id), "told apart by a known key")
    check(ProfileRules.resolve(second, windowTitle: "Personal — C", profiles: keyed, copyWindows: [window(keyB, "C"), window(.defaultProfile, "C")]) == .ambiguous, "both list a window on the same page: can't tell")
    check(ProfileRules.resolve(second, windowTitle: "Personal — C", profiles: unknownSymbols, copyWindows: [window(.defaultProfile, "C", incognito: true)]) == .ambiguous, "a private window doesn't count for the default profile")

    check(ProfileRules.resolve(second, windowTitle: "Personal — A", profiles: unknownSymbols, copyWindows: [], newWindowShortcut: 1) == .profile(unknownSymbols[1].id), "⌘N as the last resort")
    check(ProfileRules.resolve(second, windowTitle: "Personal — A", profiles: unknownSymbols, copyWindows: [], newWindowShortcut: 2) == .ambiguous, "⌘N on another name's item doesn't decide")
    check(ProfileRules.resolve(second, windowTitle: "Personal — A", profiles: rememberedThree, copyWindows: [], newWindowShortcut: 0) == .profile(rememberedThree[1].id), "a known symbol wins over ⌘N")

    let single = [SafariProfile(name: "", isDefault: true)]
    check(ProfileRules.resolve(.profile(name: "", symbol: nil), windowTitle: "A", profiles: single, copyWindows: []) == .profile(single[0].id), "Safari without profiles: the one profile")
    check(ProfileRules.resolve(.profile(name: "", symbol: nil), windowTitle: "A", profiles: rememberedThree, copyWindows: []) == .unknownName, "a button that names no profile, with several: read the menu")
}

// MARK: - Which copy is a profile's

do {
    check(ProfileRules.fits(windowTitle: "Work — Google", profileName: "Work", activeTitle: "Google"), "a Work window")
    check(!ProfileRules.fits(windowTitle: "Personal — Google", profileName: "Work", activeTitle: "Google"), "another profile's window on the same page")
    check(ProfileRules.fits(windowTitle: "My Work — Google", profileName: "MyWork", activeTitle: "Google"), "a name written without spaces")
    check(ProfileRules.fits(windowTitle: "Work — Docs — Intro", profileName: "Work", activeTitle: "Docs — Intro"), "a page title with a dash in it")
    check(!ProfileRules.fits(windowTitle: "Work — Docs — Intro", profileName: "Work", activeTitle: "Intro"), "a shorter page title doesn't fit")
    check(!ProfileRules.fits(windowTitle: "Work — ", profileName: "Work", activeTitle: ""), "no page title: nothing fits")
    check(!ProfileRules.fits(windowTitle: nil, profileName: "Work", activeTitle: "A"), "no window title: nothing fits")
    check(ProfileRules.fits(windowTitle: "Google", profileName: "", activeTitle: "Google"), "Safari without profiles")

    var profiles = rememberedThree
    profiles[1].key = nil
    profiles[2].key = nil
    check(ProfileRules.keyToLearn(for: profiles[2], windowTitle: "Work — A", in: [window(keyW, "A"), window(keyB, "B")], profiles: profiles) == keyW, "the one copy listing the window")
    check(ProfileRules.keyToLearn(for: profiles[2], windowTitle: "Work — A", in: [window(keyW, "A"), window(keyX, "A")], profiles: profiles) == nil, "two copies list it: nothing learned")
    check(ProfileRules.keyToLearn(for: profiles[2], windowTitle: "Work — A", in: [window(keyW, "B")], profiles: profiles) == nil, "no copy lists it (off, or not reported yet)")
    check(ProfileRules.keyToLearn(for: profiles[1], windowTitle: "Personal — A", in: [window(.defaultProfile, "A")], profiles: profiles) == nil, "the default copy is never another profile's")
    check(ProfileRules.keyToLearn(for: profiles[0], windowTitle: "Personal — A", in: [window(keyB, "A")], profiles: profiles) == nil, "the default profile's copy sends no UUID")
    check(ProfileRules.keyToLearn(for: profiles[0], windowTitle: "Personal — A", in: [window(.defaultProfile, "A")], profiles: profiles) == nil, "already known")
    check(ProfileRules.keyToLearn(for: profiles[1], windowTitle: "Personal — A", in: [window(.defaultProfile, "A"), window(keyB, "A")], profiles: profiles) == keyB,
          "the other Personal's copy, with the default's (known to be the default profile's) on the same page")
    check(ProfileRules.keyToLearn(for: profiles[1], windowTitle: "Personal — A", in: [window(keyB, "A", incognito: true)], profiles: profiles) == nil, "private windows don't count")
    var withWork = profiles
    withWork[2].key = keyW
    check(ProfileRules.keyToLearn(for: withWork[1], windowTitle: "Personal — A", in: [window(keyW, "A")], profiles: withWork) == nil, "a copy known to be another profile's isn't learned")
}

// MARK: - When Side Tabs counts as off

do {
    let profiles = rememberedThree
    let work = profiles[2]
    func copy(_ key: ProfileKey, live: Bool = true, lists: Bool = false) -> CopyState {
        CopyState(key: key, isLive: live, reportsWindow: lists)
    }
    check(!ProfileRules.isOff(work, profiles: profiles, windowOpenFor: 1, copiesHadTheirChance: true, copies: []), "not before its window has been open 2 s")
    check(ProfileRules.isOff(work, profiles: profiles, windowOpenFor: 2.5, copiesHadTheirChance: true, copies: []), "no copy at all: off")
    // After Side Tabs starts or Safari launches, a copy that hasn't spoken yet may only be late (#45).
    check(!ProfileRules.isOff(work, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: false, copies: []),
          "before the copies have had their chance to speak, not off, though no copy is live")
    check(!ProfileRules.isOff(work, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: false, copies: [copy(.defaultProfile), copy(keyB)]),
          "nor with only other profiles' copies live")
    check(!ProfileRules.isOff(work, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(keyW)]), "its copy is sending heartbeats: on, even if it missed the window")
    check(ProfileRules.isOff(work, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(keyW, live: false, lists: true)]), "its copy went quiet (#31): off, whatever its last snapshot says")
    check(ProfileRules.isOff(work, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(.defaultProfile), copy(keyB)]), "only other profiles' copies: off")
    check(ProfileRules.isOff(work, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(keyB, lists: true)]), "a copy known to be another profile's on the same page doesn't count")
    check(!ProfileRules.isOff(work, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(keyX, lists: true)]), "a copy no profile is known to have lists the window: on")
    check(ProfileRules.isOff(work, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(keyX)]), "a copy no profile is known to have, not listing it, when the profile's own copy is known: off")

    var unknownKey = profiles
    unknownKey[2].key = nil
    check(!ProfileRules.isOff(unknownKey[2], profiles: unknownKey, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(.defaultProfile), copy(keyX)]), "its copy isn't known: a live copy no profile has could be it")
    check(ProfileRules.isOff(unknownKey[2], profiles: unknownKey, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(.defaultProfile), copy(keyB)]), "its copy isn't known, and every live copy is another profile's: off")
    check(ProfileRules.isOff(unknownKey[2], profiles: unknownKey, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(keyX, live: false)]), "a quiet copy doesn't keep it on")

    let defaultProfile = profiles[0]
    check(!ProfileRules.isOff(defaultProfile, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(.defaultProfile)]), "the default profile's copy is live: on")
    check(ProfileRules.isOff(defaultProfile, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: true, copies: [copy(keyB), copy(keyW)]), "the default profile without its copy: off")

    // What counts as listing the window: private windows don't, for the default profile.
    let listing = ProfileRules.copiesListing(windowTitle: "Personal — A", profileName: "Personal", in: [window(.defaultProfile, "A", incognito: true)])
    check(listing.isEmpty, "the default copy's private window doesn't list a Personal window")
}

// MARK: - A profile's icon changed in Safari's Settings (#46)

do {
    let star = "star.fill"
    let all = menu([("Personal", true), ("Personal", false), ("Work", false)])
    let defaultID = rememberedThree[0].id, secondID = rememberedThree[1].id, workID = rememberedThree[2].id
    let start = Date(timeIntervalSince1970: 3_000_000)
    func read(_ remembered: [SafariProfile], _ read: [MenuProfile] = all, windows: [ToolbarProfile], live: Set<ProfileKey> = [.defaultProfile, keyB, keyW],
              missing: [UUID: Date] = [:], at: TimeInterval = 0) -> ProfileListUpdate {
        ProfileList.update(remembered, read: read, evidence: ProfileEvidence(toolbars: windows, liveKeys: live),
                           missingSince: missing, now: start.addingTimeInterval(at), mayDrop: true)
    }
    func symbols(_ windows: [ToolbarWindow], _ profiles: [SafariProfile], copies: [CopyWindow] = [], known: [Int: UUID] = [:]) -> [SafariProfile] {
        ProfileRules.learnedSymbols(from: windows, profiles: profiles, copyWindows: copies, known: known)
    }
    /// Whether Side Tabs counts as off in the docked profile, with every copy live and the docked window's copy listing it.
    func off(_ id: UUID, in profiles: [SafariProfile], listedBy key: ProfileKey) -> Bool {
        guard let profile = profiles.first(where: { $0.id == id }) else { return true }
        let copies = [ProfileKey.defaultProfile, keyB, keyW].map { CopyState(key: $0, isLive: true, reportsWindow: $0 == key) }
        return ProfileRules.isOff(profile, profiles: profiles, windowOpenFor: 60, copiesHadTheirChance: true, copies: copies)
    }

    // A unique name: Work's icon changes, with its window open. The same three profiles, Work keeps its key, and nothing
    // is added from the window.
    let workStar = ToolbarProfile.profile(name: "Work", symbol: star)
    let unique = read(rememberedThree, windows: [workStar, .profile(name: "Personal", symbol: personalSymbol)])
    check(unique.profiles == rememberedThree && unique.addedFromWindows.isEmpty && unique.agrees, "a unique name's new icon adds no profile")
    let docked = ProfileRules.resolve(workStar, windowTitle: "Work — A", profiles: unique.profiles, copyWindows: [window(keyW, "A")])
    check(docked == .profile(workID), "its window is still Work's")
    let workLearned = symbols([ToolbarWindow(number: 10, toolbar: workStar)], unique.profiles, known: [10: workID])
    check(workLearned[safe: 2]?.symbol == star && workLearned[safe: 2]?.key == keyW && workLearned.count == 3, "the button takes the new icon, with the same key")
    check(ProfileRules.keyToLearn(for: workLearned[2], windowTitle: "Work — A", in: [window(keyW, "A")], profiles: workLearned) == nil, "nothing to learn: the key is known")
    check(!off(workID, in: workLearned, listedBy: keyW), "and no turn-on row")
    check(read(workLearned, windows: [workStar]).profiles == workLearned, "the next read keeps it so")

    // A shared name: the second Personal's icon changes.
    let secondStar = ToolbarProfile.profile(name: "Personal", symbol: star)
    let shared = read(rememberedThree, windows: [secondStar, .profile(name: "Personal", symbol: personalSymbol)])
    check(shared.profiles == rememberedThree && shared.addedFromWindows.isEmpty && shared.agrees, "a shared name's new icon adds no profile")
    check(ProfileRules.resolve(secondStar, windowTitle: "Personal — C", profiles: shared.profiles, copyWindows: [window(keyB, "C"), window(.defaultProfile, "D")]) == .profile(secondID),
          "the copy listing its window tells which Personal it is")
    let secondLearned = symbols([ToolbarWindow(number: 12, toolbar: secondStar, title: "Personal — C")], shared.profiles, copies: [window(keyB, "C")])
    check(secondLearned[safe: 1]?.symbol == star && secondLearned[safe: 0]?.symbol == personalSymbol && secondLearned[safe: 1]?.key == keyB,
          "the second Personal takes the new icon, from its copy, and the default keeps its own")
    check(!off(secondID, in: secondLearned, listedBy: keyB), "no turn-on row for it")
    // The copy before the symbol: a symbol can change, a copy's key can't. The default copy lists the window, which shows
    // an icon neither has yet (the default's, just changed): the default's, whatever the elimination would say.
    check(ProfileRules.resolve(.profile(name: "Personal", symbol: star), windowTitle: "Personal — C", profiles: rememberedThree,
                               copyWindows: [window(.defaultProfile, "C")]) == .profile(defaultID),
          "the copy decides before the symbol")
    // But a copy listing another window on the same page doesn't overrule an icon that's exactly the other one's: Side Tabs
    // is off in the second Personal (no copy of its own), and the default copy has a window on "Google" too.
    let googleWindows = [ToolbarWindow(number: 3, toolbar: .profile(name: "Personal", symbol: personalSymbol), title: "Personal — Google"),
                         ToolbarWindow(number: 8, toolbar: .profile(name: "Personal", symbol: secondSymbol), title: "Personal — Google")]
    check(ProfileRules.resolve(.profile(name: "Personal", symbol: secondSymbol), windowTitle: "Personal — Google", profiles: rememberedThree,
                               copyWindows: [window(.defaultProfile, "Google")], windows: googleWindows, windowNumber: 8) == .profile(secondID),
          "another window has the same title, and this one shows exactly the other one's icon: that one, not the copy's")
    check(ProfileRules.resolve(.profile(name: "Personal", symbol: personalSymbol), windowTitle: "Personal — Google", profiles: rememberedThree,
                               copyWindows: [window(.defaultProfile, "Google")], windows: googleWindows, windowNumber: 3) == .profile(defaultID),
          "and the default's own window there is the default's")
    check(ProfileRules.resolve(.profile(name: "Personal", symbol: secondSymbol), windowTitle: "Personal — Google", profiles: rememberedThree,
                               copyWindows: [window(.defaultProfile, "Google")], windows: [googleWindows[1]], windowNumber: 8) == .profile(defaultID),
          "with no other window of that title, the copy lists this one: the copy decides, whatever the icon")
    // B (gear) is given A's briefcase: B's window, which B's copy lists, stays B's, and B learns the icon.
    let briefcaseA = SafariProfile(name: "Work", isDefault: false, symbol: "briefcase.fill", key: keyW)
    let gearB = SafariProfile(name: "Work", isDefault: false, symbol: "gearshape.fill", key: keyX)
    let briefcaseWindow = ToolbarWindow(number: 9, toolbar: .profile(name: "Work", symbol: "briefcase.fill"), title: "Work — Docs")
    let toBriefcase = [rememberedThree[0], briefcaseA, gearB]
    check(ProfileRules.resolve(briefcaseWindow.toolbar, windowTitle: "Work — Docs", profiles: toBriefcase, copyWindows: [window(keyX, "Docs")],
                               windows: [briefcaseWindow], windowNumber: 9) == .profile(gearB.id),
          "B given A's icon: its window, listed by its copy, is still B's")
    check(ProfileRules.learnedSymbols(from: [briefcaseWindow], profiles: toBriefcase, copyWindows: [window(keyX, "Docs")], known: [9: gearB.id])[safe: 2]?.symbol == "briefcase.fill",
          "and B takes the icon")
    // Both given the same icon: it tells nothing, so the copy decides.
    var sameIcon = rememberedThree
    sameIcon[1].symbol = personalSymbol
    check(ProfileRules.resolve(.profile(name: "Personal", symbol: personalSymbol), windowTitle: "Personal — C", profiles: sameIcon,
                               copyWindows: [window(keyB, "C")]) == .profile(secondID),
          "two named alike with the same icon: the copy decides")
    // The window its copy can't see (#41): no copy decides. A newer window still shows the default's icon, so the new one is
    // the second Personal's; with no other window to go by, ⌘N.
    let defaultWindow = ToolbarProfile.profile(name: "Personal", symbol: personalSymbol)
    let starWindow = ToolbarWindow(number: 12, toolbar: secondStar)
    func others(_ list: [(Int?, ToolbarProfile, String?)]) -> [ToolbarWindow] { list.map { ToolbarWindow(number: $0.0, toolbar: $0.1, title: $0.2) } }
    check(ProfileRules.resolve(secondStar, windowTitle: "Personal — C", profiles: rememberedThree, copyWindows: [],
                               windows: [starWindow] + others([(20, defaultWindow, nil), (21, workStar, nil)]), windowNumber: 12) == .profile(secondID),
          "by elimination: a newer window still shows the default's icon")
    check(ProfileRules.resolve(secondStar, windowTitle: "Personal — C", profiles: rememberedThree, copyWindows: [],
                               windows: [starWindow] + others([(5, defaultWindow, nil)]), windowNumber: 12) == .ambiguous,
          "an older window doesn't confirm an icon: Safari may have kept it from before a change")
    check(ProfileRules.resolve(secondStar, windowTitle: "Personal — C", profiles: rememberedThree, copyWindows: [window(.defaultProfile, "Mail")],
                               windows: [starWindow] + others([(5, defaultWindow, "Personal — Mail")]), windowNumber: 12) == .ambiguous,
          "nor does one its copy lists")
    check(ProfileRules.resolve(secondStar, windowTitle: "Personal — C", profiles: rememberedThree, copyWindows: [], windows: [starWindow], windowNumber: 12) == .ambiguous,
          "no other window to go by: can't tell")
    check(ProfileRules.resolve(secondStar, windowTitle: "Personal — C", profiles: rememberedThree, copyWindows: [], windows: [starWindow], windowNumber: 12,
                               newWindowShortcut: 1) == .profile(secondID),
          "then ⌘N")
    check(ProfileRules.resolve(secondStar, windowTitle: "Personal — C", profiles: rememberedThree, copyWindows: [],
                               windows: others([(20, defaultWindow, nil), (21, .profile(name: "Personal", symbol: secondSymbol), nil)]), windowNumber: 12) == .ambiguous,
          "both icons still shown elsewhere: elimination can't tell")
    // The review's case: Work A a briefcase, Work B a gear. B changes to a star, an old B window still shows the gear, A has
    // no window, and a new B window its copy hasn't listed yet comes in front.
    let workA = SafariProfile(name: "Work", isDefault: false, symbol: "briefcase.fill", key: keyW)
    let workB = SafariProfile(name: "Work", isDefault: false, symbol: "gearshape.fill", key: keyX)
    let twoWorks = [rememberedThree[0], workA, workB]
    let oldB = ToolbarWindow(number: 10, toolbar: .profile(name: "Work", symbol: "gearshape.fill"), title: "Work — Old")
    let newB = ToolbarWindow(number: 30, toolbar: workStar, title: "Work — New")
    check(ProfileRules.resolve(workStar, windowTitle: "Work — New", profiles: twoWorks, copyWindows: [window(keyX, "Old")],
                               windows: [oldB, newB], windowNumber: 30) == .ambiguous,
          "the old B window, though its copy lists it, doesn't rule B out: not A's by elimination")
    let guess = ProfileRules.resolve(workStar, windowTitle: "Work — New", profiles: twoWorks, copyWindows: [],
                                     windows: [oldB, newB], windowNumber: 30, newWindowShortcut: 2)
    check(guess == .profile(workB.id) && ProfileRules.isGuess(guess, workStar, windowTitle: "Work — New", profiles: twoWorks, copyWindows: []),
          "with no copy to go by, only a guess (here ⌘N), which teaches no icon")
    check(symbols([oldB, newB], twoWorks) == twoWorks, "and an icon learned only from windows doesn't go to A")
    check(ProfileRules.resolve(workStar, windowTitle: "Work — New", profiles: twoWorks, copyWindows: [window(keyX, "New")]) == .profile(workB.id),
          "once B's copy lists the new window, it's B's for sure")
    check(symbols([ToolbarWindow(number: 12, toolbar: secondStar)], rememberedThree) == rememberedThree,
          "a window it can't place teaches no icon: another Personal mustn't take it")

    // The default profile's icon: the same path. No profile is added, so no turn-on row opening the wrong settings page.
    let defaultStar = ToolbarProfile.profile(name: "Personal", symbol: star)
    let defaultChanged = read(rememberedThree, windows: [defaultStar])
    check(defaultChanged.profiles == rememberedThree && defaultChanged.agrees, "the default's new icon adds no profile")
    let defaultLearned = symbols([ToolbarWindow(number: 3, toolbar: defaultStar, title: "Personal — A")], defaultChanged.profiles, copies: [window(.defaultProfile, "A")])
    check(defaultLearned[safe: 0]?.symbol == star && defaultLearned[safe: 0]?.key == .defaultProfile && defaultLearned[safe: 0]?.isDefault == true,
          "the default takes its new icon and stays the default")
    check(!off(defaultID, in: defaultLearned, listedBy: .defaultProfile), "no turn-on row for the default")

    // Safari keeps the old icon in windows open before the change, or Side Tabs kept an old toolbar: the newest window
    // decides, whichever comes to the front.
    var workIsStar = rememberedThree
    workIsStar[2].symbol = star
    let oldWork = ToolbarWindow(number: 10, toolbar: .profile(name: "Work", symbol: workSymbol))
    let newWork = ToolbarWindow(number: 20, toolbar: workStar)
    check(symbols([oldWork, newWork], workIsStar)[safe: 2]?.symbol == star, "an old toolbar doesn't set the button back to the old icon")
    check(symbols([newWork, oldWork], workIsStar, known: [10: workID])[safe: 2]?.symbol == star, "nor does the old window when it's docked")
    check(symbols([oldWork, newWork], rememberedThree, known: [20: workID])[safe: 2]?.symbol == star, "the new window teaches the new icon")
    check(symbols([oldWork], workIsStar)[safe: 2]?.symbol == workSymbol, "with only the old window open, it shows the old one")
    // Two Personal windows, one newer that can't be placed yet: the older doesn't decide while the newer might be its.
    let olderSecond = ToolbarWindow(number: 5, toolbar: .profile(name: "Personal", symbol: secondSymbol))
    let newerUnknown = ToolbarWindow(number: 30, toolbar: secondStar, title: "Personal — C")
    check(symbols([olderSecond, newerUnknown], rememberedThree, copies: [window(keyB, "C")])[safe: 1]?.symbol == star,
          "the newer Personal window, once its copy places it, decides")

    // A profiles.json that already has the duplicate, from an earlier version: two reads drop it, and meanwhile its window
    // is the original's.
    let keylessDuplicate = SafariProfile(name: "Work", isDefault: false, symbol: star)
    let withDuplicate = rememberedThree + [keylessDuplicate]
    let firstRead = read(withDuplicate, windows: [workStar])
    check(firstRead.awaitingSecondRead == [keylessDuplicate.id] && firstRead.keptForWindows.isEmpty && firstRead.addedFromWindows.isEmpty,
          "a window showing its icon doesn't keep the duplicate")
    // Meanwhile its window is the original's, by its copy, though it shows the duplicate's icon: no other window has its
    // title, so the copy can't be listing another one.
    let dupWindow = ToolbarWindow(number: 10, toolbar: workStar, title: "Work — A")
    check(ProfileRules.resolve(workStar, windowTitle: "Work — A", profiles: firstRead.profiles, copyWindows: [window(keyW, "A")],
                               windows: [dupWindow], windowNumber: 10) == .profile(workID),
          "meanwhile its window is the original Work's, by its copy")
    let secondRead = read(firstRead.profiles, windows: [workStar], missing: firstRead.missingSince, at: 1)
    check(secondRead.profiles.map(\.id) == [defaultID, secondID, workID] && secondRead.removed == [keylessDuplicate.id], "the second read drops it")
    check(secondRead.profiles[safe: 2]?.key == keyW, "and Work keeps its key")

    // A rename plus a new icon in one visit to Settings: the renamed profile keeps its id but not its key, and the read adds
    // nothing for its window. Its copy is learned again, and it takes the new icon.
    let renameMenu = menu([("Personal", true), ("Personal", false), ("Job", false)])
    let jobStar = ToolbarProfile.profile(name: "Job", symbol: star)
    let renamed = read(rememberedThree, renameMenu, windows: [jobStar])
    check(renamed.profiles.count == 3 && renamed.profiles[safe: 2]?.id == workID && renamed.profiles[safe: 2]?.name == "Job" && renamed.addedFromWindows.isEmpty,
          "a rename plus a new icon: the same profile, nothing added")
    check(ProfileRules.resolve(jobStar, windowTitle: "Job — A", profiles: renamed.profiles, copyWindows: [window(keyW, "A")]) == .profile(workID), "its window is the renamed profile's")
    var job = renamed.profiles
    if let key = ProfileRules.keyToLearn(for: job[2], windowTitle: "Job — A", in: [window(keyW, "A")], profiles: job) {
        _ = ProfileList.assign(key, to: workID, in: &job)
    }
    job = symbols([ToolbarWindow(number: 10, toolbar: jobStar)], job, known: [10: workID])
    check(job[safe: 2]?.key == keyW && job[safe: 2]?.symbol == star, "its copy is learned again, and the button takes the new icon")
    check(!off(workID, in: job, listedBy: keyW), "no turn-on row")
    // The same, saved by an earlier version: a second Job that learned the copy. It hands the copy to the menu's Job, and goes.
    var jobBefore = renamed.profiles
    jobBefore[2].symbol = workSymbol
    let learnedDuplicate = SafariProfile(name: "Job", isDefault: false, symbol: star, key: keyW)
    let repaired = read(jobBefore + [learnedDuplicate], renameMenu, windows: [jobStar])
    check(repaired.profiles.map(\.id) == [defaultID, secondID, workID], "a duplicate that learned the copy goes at once")
    check(repaired.merged == [learnedDuplicate.id] && repaired.keptForCopies.isEmpty && repaired.agrees, "even with its copy live")
    check(repaired.profiles[safe: 2]?.key == keyW && repaired.profiles[safe: 2]?.symbol == star, "the menu's Job takes its copy and its icon")
    // Nor when its copy has stopped, or no window shows its icon: a profile of the same name that was deleted. Work A has no
    // copy known, Work B has one and the gear; B is deleted, and its windows close with it.
    let keylessA = SafariProfile(name: "Work", isDefault: false, symbol: "briefcase.fill")
    let keyedB = SafariProfile(name: "Work", isDefault: false, symbol: "gearshape.fill", key: keyX)
    let deletedB = read([rememberedThree[0], keylessA, keyedB], menu([("Personal", true), ("Work", false)]),
                        windows: [.profile(name: "Work", symbol: "briefcase.fill")], live: [.defaultProfile, keyX])
    check(deletedB.merged.isEmpty && deletedB.profiles.first(where: { $0.id == keylessA.id })?.key == nil
              && deletedB.profiles.first(where: { $0.id == keylessA.id })?.symbol == "briefcase.fill",
          "a deleted same-named profile, its copy still live for a moment: A takes neither its copy nor its icon")
    check(deletedB.keptForCopies == [keyedB.id], "B is kept while its copy is still live, as any profile the read lacks (#40)")
    let quietB = read(deletedB.profiles, menu([("Personal", true), ("Work", false)]), windows: [.profile(name: "Work", symbol: "briefcase.fill")], live: [.defaultProfile])
    let goneB = read(quietB.profiles, menu([("Personal", true), ("Work", false)]), windows: [], live: [.defaultProfile], missing: quietB.missingSince, at: 1)
    check(quietB.merged.isEmpty && goneB.removed == [keyedB.id] && goneB.profiles.first(where: { $0.id == keylessA.id })?.key == nil,
          "and goes after two reads once it's quiet, its copy going nowhere")
    let quietCopy = read(jobBefore + [learnedDuplicate], renameMenu, windows: [jobStar], live: [.defaultProfile, keyB])
    check(quietCopy.merged.isEmpty, "a duplicate whose copy isn't live merges nothing")
    // From 1.4.1: the duplicate holds the copy, but no window shows its icon (none open, or only old-icon windows and
    // toolbars kept from before). Its copy listing a window says it's alive and is the menu's Job.
    func readListing(_ windows: [ToolbarProfile], listing: Set<ProfileKey>) -> ProfileListUpdate {
        ProfileList.update(jobBefore + [learnedDuplicate], read: renameMenu,
                           evidence: ProfileEvidence(toolbars: windows, liveKeys: [.defaultProfile, keyB, keyW], keysListingWindows: listing),
                           missingSince: [:], now: start, mayDrop: true)
    }
    let oldIcons = readListing([.profile(name: "Job", symbol: workSymbol)], listing: [keyW])
    check(oldIcons.merged == [learnedDuplicate.id] && oldIcons.profiles[safe: 2]?.key == keyW,
          "only old-icon windows, its copy listing one: merged, and the menu's Job has its copy, so no turn-on row")
    check(readListing([], listing: [keyW]).merged == [learnedDuplicate.id], "no Job window shown at all, its copy listing one: merged")
    check(readListing([], listing: []).merged.isEmpty, "its copy listing no window, and none showing its icon: kept for its copy, not merged")
    // With an order of the user's, the menu's Job keeps its own place, not the duplicate's.
    let jobOrder = ProfileOrder.reordered(nil, to: [workID, rememberedThree[0].id, secondID, learnedDuplicate.id], profiles: jobBefore + [learnedDuplicate])
    let afterMerge = ProfileOrder.arranged(repaired.profiles, by: ProfileOrder.forgetting(repaired.merged, in: jobOrder))
    check(afterMerge.map(\.id) == [workID, rememberedThree[0].id, secondID], "the profile a second button copied keeps its place in the user's order")
    let withoutForgetting = ProfileOrder.arranged(repaired.profiles, by: jobOrder)
    check(withoutForgetting.map(\.id) != afterMerge.map(\.id), "(it would take the duplicate's place by the copy's key otherwise)")

    // But not from a read that's short elsewhere (#40): then it may be a real profile of the same name.
    let shortElsewhere = read(jobBefore + [learnedDuplicate], menu([("Personal", true), ("Job", false)]), windows: [jobStar])
    check(shortElsewhere.merged.isEmpty && shortElsewhere.keptForCopies.contains(learnedDuplicate.id), "a read that lacks another profile merges nothing")

    // A short read (#40) still goes by the windows for the names it doesn't list: two icons for Work there may be two Work
    // profiles. If they're one, with an old icon, the next reads that list Work drop the second.
    let shortRead = read(workIsStar, [MenuProfile(name: "", isDefault: true)], windows: [workStar, .profile(name: "Work", symbol: workSymbol)], live: [])
    check(shortRead.keptForWindows.contains(workID) && shortRead.addedFromWindows.count == 1, "a short read keeps Work for its windows, and adds one for the other icon")
    let fullAgain = read(shortRead.profiles, windows: [workStar, .profile(name: "Work", symbol: workSymbol)], live: [], at: 1)
    let fullTwice = read(fullAgain.profiles, windows: [workStar, .profile(name: "Work", symbol: workSymbol)], live: [], missing: fullAgain.missingSince, at: 2)
    check(fullAgain.addedFromWindows.isEmpty && fullTwice.profiles.map(\.id) == [defaultID, secondID, workID], "the next two reads that list Work drop it")
}

// MARK: - The docked window resolved again when a copy reports (#46)

do {
    let current = rememberedThree[1].id
    check(ProfileRules.movedOnReresolve(.ambiguous, from: current) == nil, "can't tell for a moment: it stays where it was")
    check(ProfileRules.movedOnReresolve(.noProfile, from: current) == nil && ProfileRules.movedOnReresolve(.unknownName, from: current) == nil,
          "nor is it un-placed by anything else")
    check(ProfileRules.movedOnReresolve(.profile(current), from: current) == nil, "the same profile: nothing moves")
    check(ProfileRules.movedOnReresolve(.profile(rememberedThree[0].id), from: current) == rememberedThree[0].id, "a copy placing it elsewhere moves it")
    // Two named alike with the same icon, the copy behind on a title: ambiguous, which keeps it.
    var sameIcons = rememberedThree
    sameIcons[1].symbol = personalSymbol
    let behind = ProfileRules.resolve(.profile(name: "Personal", symbol: personalSymbol), windowTitle: "Personal — New page", profiles: sameIcons,
                                      copyWindows: [window(keyB, "Old page")])
    check(behind == .ambiguous && ProfileRules.movedOnReresolve(behind, from: sameIcons[1].id) == nil, "same icon, copy behind: kept")

    // The release review's case: two Work profiles, A (icon X, copy kA) docked in W, and B (icon Y, copy kB) with WB behind.
    // The titles last read are old: W on "Mail", WB on "News". WB has gone to "Google", which kB reported; now W goes to
    // "Google" too, and the tracker's title changes before kA reports it.
    let iconX = "briefcase.fill", iconY = "gearshape.fill"
    let profileA = SafariProfile(name: "Work", isDefault: false, symbol: iconX, key: keyW)
    let profileB = SafariProfile(name: "Work", isDefault: false, symbol: iconY, key: keyX)
    let works = [rememberedThree[0], profileA, profileB]
    let staleW = ToolbarWindow(number: 10, toolbar: .profile(name: "Work", symbol: iconX), title: "Work — Mail")
    let staleWB = ToolbarWindow(number: 11, toolbar: .profile(name: "Work", symbol: iconY), title: "Work — News")
    let beforeA = [window(keyW, "Mail"), window(keyX, "Google")]
    let early = ProfileRules.resolve(staleW.toolbar, windowTitle: "Work — Google", profiles: works, copyWindows: beforeA,
                                     windows: [staleW, staleWB], windowNumber: 10)
    check(early == .profile(profileB.id), "(B's copy lists the only Google window, and the titles last read share none)")
    check(ProfileRules.movedOnReresolve(early, from: profileA.id, symbol: iconX, profiles: works) == nil,
          "the window shows A's icon, not B's: it stays A's")
    check(ProfileRules.movedOnReresolve(early, from: profileA.id, symbol: "star.fill", profiles: works) == profileB.id,
          "(an icon that isn't A's doesn't hold it)")
    let learned = ProfileRules.learnedSymbols(from: [staleW, staleWB], profiles: works, copyWindows: beforeA, known: [10: profileB.id])
    check(learned[safe: 2]?.symbol == iconY && learned[safe: 1]?.symbol == iconX,
          "even placed in B, the window doesn't give B A's icon: it isn't placed by that icon")
    let afterA = [window(keyW, "Google"), window(keyX, "Google")]
    let late = ProfileRules.resolve(staleW.toolbar, windowTitle: "Work — Google", profiles: works, copyWindows: afterA,
                                    windows: [staleW, staleWB], windowNumber: 10)
    check(late == .profile(profileA.id), "once A's copy reports it too, the icon tells them apart: A's")
    // And the first placement of a window, not a reresolve: placed in B by B's copy, while showing A's icon, it teaches
    // B nothing, but a window that shows B's own icon does.
    check(ProfileRules.learnedSymbols(from: [ToolbarWindow(number: 12, toolbar: .profile(name: "Work", symbol: iconX))], profiles: works,
                                      copyWindows: [], known: [12: profileB.id])[safe: 2]?.symbol == iconY,
          "a known window showing exactly A's icon doesn't make it B's")
    // A guess teaches nothing: neither a symbol nor a copy.
    check(ProfileRules.isGuess(.profile(sameIcons[1].id), .profile(name: "Personal", symbol: personalSymbol), windowTitle: "Personal — New page",
                               profiles: sameIcons, copyWindows: []), "a window placed by ⌘N alone is a guess")
}

// MARK: - When the docked window counts as one its copy can't see (#57)

do {
    let start = Date(timeIntervalSince1970: 4_000_000)
    func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
    let grace: TimeInterval = 6
    check(ProfileRules.settlesAt(firstSeen: at(0), copyFirstSnapshot: nil, safariLaunchedAt: nil, listenGrace: grace) == nil,
          "not before its profile's copy has sent a snapshot")
    check(ProfileRules.settlesAt(firstSeen: at(0), copyFirstSnapshot: at(1), safariLaunchedAt: nil, listenGrace: grace) == at(3),
          "a window open when Side Tabs started: 2 s after its copy first reports, not 8 s after the start")
    check(ProfileRules.settlesAt(firstSeen: at(60), copyFirstSnapshot: at(1), safariLaunchedAt: nil, listenGrace: grace) == at(62),
          "a window opened later: 2 s after it was first seen")
    check(ProfileRules.settlesAt(firstSeen: at(-600), copyFirstSnapshot: at(-590), safariLaunchedAt: nil, listenGrace: grace) == at(-588),
          "an old window docked for the first time in a while is settled at once: it was first seen by a read, long ago")
    check(ProfileRules.settlesAt(firstSeen: at(0), copyFirstSnapshot: at(1), safariLaunchedAt: at(0), listenGrace: grace) == at(8),
          "after Safari launches, its restored windows get the 6 s grace")
    check(ProfileRules.settlesAt(firstSeen: at(0), copyFirstSnapshot: at(1), safariLaunchedAt: at(-3), listenGrace: grace) == at(5),
          "also when Safari launched Side Tabs: from Safari's launch date")
}

// MARK: - The off rule while a copy is replaced (#57)

do {
    let work = rememberedThree[2]
    func off(_ copies: [CopyState]) -> Bool {
        ProfileRules.isOff(work, profiles: rememberedThree, windowOpenFor: 60, copiesHadTheirChance: true, copies: copies)
    }
    let defaultCopy = (key: ProfileKey.defaultProfile, isLive: true, windows: [window(.defaultProfile, "Mail")])
    let oldWork = (key: keyW, isLive: true, windows: [window(keyW, "Docs")])
    let before = ProfileRules.copyStates(snapshots: [defaultCopy, oldWork], liveWithoutSnapshot: [], windowTitle: "Work — Docs", profileName: "Work")
    check(!off(before) && before.contains(CopyState(key: keyW, isLive: true, reportsWindow: true)), "Work's copy lists its window: on")
    // The extension reloads: the new copy's first message drops the old copy's snapshot, before its own arrives.
    let replacing = ProfileRules.copyStates(snapshots: [defaultCopy], liveWithoutSnapshot: [keyW], windowTitle: "Work — Docs", profileName: "Work")
    check(!off(replacing), "the new copy, live with no snapshot yet, keeps Work on: no flash of the turn-on row")
    check(off(ProfileRules.copyStates(snapshots: [defaultCopy], liveWithoutSnapshot: [], windowTitle: "Work — Docs", profileName: "Work")),
          "(without it, Work would count as off)")
}

// MARK: - Which window a switch brings forward

do {
    let p1 = UUID(), p2 = UUID()
    func facts(_ number: Int, _ profile: ProfileResolution, minimized: Bool = false) -> WindowFacts {
        WindowFacts(number: number, profile: profile, isMinimized: minimized)
    }
    let windows = [facts(1, .profile(p1)), facts(2, .profile(p2)), facts(3, .profile(p2))]
    check(ProfileRules.switchTarget(for: p2, among: windows)?.number == 2, "the profile's frontmost window")
    check(ProfileRules.switchTarget(for: p1, among: windows)?.number == 1, "the docked window counts, when it's the profile's")
    check(ProfileRules.switchTarget(for: p2, among: [facts(2, .profile(p2), minimized: true), facts(3, .profile(p2))])?.number == 3, "a window that isn't minimized first")
    check(ProfileRules.switchTarget(for: p2, among: [facts(1, .profile(p1)), facts(2, .profile(p2), minimized: true)])?.number == 2, "a minimized one if it has no other")
    check(ProfileRules.switchTarget(for: p2, among: [facts(1, .profile(p1)), facts(4, .noProfile), facts(5, .ambiguous)]) == nil, "no window of its own: a new one")
}

// MARK: - profiles.json across a restart

do {
    let folder = FileManager.default.temporaryDirectory.appending(path: "profile-checks-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "profiles.json")
    check(ProfilesFile.load(from: url).isEmpty, "no file: no profiles")
    do {
        try ProfilesFile.save(rememberedThree, to: url)
    } catch {
        check(false, "saving failed: \(error)")
    }
    let loaded = ProfilesFile.load(from: url)
    check(loaded == rememberedThree, "names, symbols, order, default flag, keys and ids come back")
    let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    check(text.contains("\"key\" : \"default\"") && text.contains("\"key\" : \"\(keyW.rawValue)\""), "keys are saved as plain strings")
    check(ProfileList.reconcile(remembered: loaded, menu: menu([("Personal", true), ("Personal", false), ("Work", false)])) == rememberedThree,
          "after a restart, the same menu keeps everything")
    try? Data("not json".utf8).write(to: url)
    check(ProfilesFile.load(from: url).isEmpty, "a damaged file: no profiles, nothing breaks")
}

// MARK: - A profiles.json this build can't read whole (#59)

// One profile this build couldn't read used to lose every profile, and with them the user's order. Now each profile
// is read on its own, and a file read with anything left out, or not at all, is copied aside before the first save.
do {
    let folder = FileManager.default.temporaryDirectory.appending(path: "profile-file-checks-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    /// The copies set aside for the file at `url`.
    func asides(of url: URL) -> [URL] {
        let stem = String(url.lastPathComponent.dropLast(5))
        let all = (try? FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        return all.filter { $0.lastPathComponent.hasPrefix("\(stem) unreadable ") && $0.pathExtension == "json" }
    }
    var files = 0
    func place(_ object: Any, _ stem: String) -> URL {
        files += 1
        let url = folder.appending(path: "\(stem)-\(files).json")
        let data = (object as? Data) ?? (try! JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]))
        try! data.write(to: url)
        return url
    }
    let ids = (0..<3).map { _ in UUID() }
    func profile(_ i: Int) -> [String: Any] {
        ["id": ids[i].uuidString, "name": "P\(i)", "isDefault": i == 0, "symbol": "star", "key": i == 0 ? "default" : UUID().uuidString]
    }
    func good() -> [String: Any] {
        ["profiles": [profile(0), profile(1), profile(2)],
         "order": [["id": ids[2].uuidString], ["id": ids[0].uuidString, "key": "default"], ["id": ids[1].uuidString]]]
    }

    let goodURL = place(good(), "profiles")
    let fromGood = ProfilesFile.read(from: goodURL)
    check(fromGood.profiles.map(\.id) == ids && fromGood.order?.map(\.id) == [ids[2], ids[0], ids[1]], "a good profiles.json loads whole")
    try? ProfilesFile.save(fromGood.profiles, order: fromGood.order, to: goodURL)
    check(asides(of: goodURL).isEmpty, "and is never copied aside")

    var file = good()
    var list = file["profiles"] as! [[String: Any]]
    list[1]["isDefault"] = "no"
    file["profiles"] = list
    let badURL = place(file, "profiles")
    let badBytes = try! Data(contentsOf: badURL)
    let fromBad = ProfilesFile.read(from: badURL)
    check(fromBad.profiles.map(\.id) == [ids[0], ids[2]], "one bad profile keeps the others")
    check(ProfileOrder.merged(fromBad.order, with: fromBad.profiles)?.map(\.id) == [ids[2], ids[0]], "and their order")
    check(asides(of: badURL).isEmpty, "nothing is copied before a save")
    try? ProfilesFile.save(fromBad.profiles, order: fromBad.order, to: badURL)
    check(asides(of: badURL).count == 1 && asides(of: badURL).first.flatMap { try? Data(contentsOf: $0) } == badBytes
          && asides(of: badURL).first?.lastPathComponent.hasPrefix("profiles-\(files) unreadable ") == true,
          "the first save copies the file aside as it was, as profiles unreadable <date>.json")
    check(ProfilesFile.read(from: badURL).profiles.count == 2, "then saves what it read")
    try? ProfilesFile.save(fromBad.profiles, order: fromBad.order, to: badURL)
    check(asides(of: badURL).count == 1, "later saves don't copy it again")

    file = good()
    file["profiles"] = 5
    let noProfilesURL = place(file, "profiles")
    let fromNoProfiles = ProfilesFile.read(from: noProfilesURL)
    check(fromNoProfiles.profiles.isEmpty && fromNoProfiles.order?.count == 3, "profiles that aren't a list lose only the profiles")
    try? ProfilesFile.save([], order: fromNoProfiles.order, to: noProfilesURL)
    check(asides(of: noProfilesURL).count == 1, "and the file is copied aside before it's saved over")

    let unreadableURL = place(Data("{ \"profiles\": [".utf8), "profiles")
    check(ProfilesFile.read(from: unreadableURL).profiles.isEmpty, "an unparseable profiles.json reads as no profiles")
    try? ProfilesFile.save([], to: unreadableURL)
    check(asides(of: unreadableURL).first.flatMap { try? Data(contentsOf: $0) } == Data("{ \"profiles\": [".utf8),
          "and is copied aside before it's saved over")

    file = good()
    var order = file["order"] as! [[String: Any]]
    order[1]["id"] = "not an id"
    file["order"] = order
    let fromBadPlace = ProfilesFile.read(from: place(file, "profiles"))
    check(fromBadPlace.order?.map(\.id) == [ids[2], ids[1]], "one bad place in the order loses only itself")
    check(ProfileOrder.merged(fromBadPlace.order, with: fromBadPlace.profiles)?.map(\.id).sorted { $0.uuidString < $1.uuidString } == ids.sorted { $0.uuidString < $1.uuidString }
          && ProfileOrder.merged(fromBadPlace.order, with: fromBadPlace.profiles)?.prefix(2).map(\.id) == [ids[2], ids[1]],
          "the others keep their order, and the profile it was for is put back")
    order = good()["order"] as! [[String: Any]]
    order[1]["key"] = 5
    file["order"] = order
    let fromBadKey = ProfilesFile.read(from: place(file, "profiles"))
    check(fromBadKey.order?.map(\.id) == [ids[2], ids[0], ids[1]] && fromBadKey.order?[1].key == nil,
          "a place whose key can't be read keeps its profile where the user put it, without the key")
    file["order"] = [["id": "not an id"]]
    check(ProfilesFile.read(from: place(file, "profiles")).order == nil, "an order with no place that can be read is no order")

    let missingURL = folder.appending(path: "missing-profiles.json")
    check(ProfilesFile.read(from: missingURL).profiles.isEmpty, "no file: no profiles")
    try? ProfilesFile.save(fromGood.profiles, to: missingURL)
    check(asides(of: missingURL).isEmpty, "a missing file makes no copy aside")
    let saved = (try? JSONSerialization.jsonObject(with: Data(contentsOf: missingURL))) as? [String: Any] ?? [:]
    check(Set(saved.keys) == ["profiles", "order"], "every key is saved, an order not chosen yet as null")
}

// Hand-written coding (#59) has to name every property: one added later with a default is otherwise neither saved nor read.
do {
    /// Whether every stored property of `value` is filled in: no nil, no empty list. A property added later with a
    /// default would be left out here, and fail this until the check fills it in.
    func filled(_ value: Any) -> Bool {
        Mirror(reflecting: value).children.allSatisfy { child in
            let inner = Mirror(reflecting: child.value)
            switch inner.displayStyle {
            case .optional?, .collection?, .dictionary?, .set?: return !inner.children.isEmpty
            default: return true
            }
        }
    }
    /// Whether `value` comes back the same through its own encoder and decoder. Compared as text, so every stored
    /// property counts, those Equatable doesn't cover too.
    func roundTrips<T: Codable>(_ value: T) -> Bool {
        guard let data = try? JSONEncoder().encode(value), let back = try? JSONDecoder().decode(T.self, from: data) else { return false }
        return String(describing: back) == String(describing: value)
    }
    let full = ProfilesFile(profiles: [SafariProfile(name: "P", isDefault: false, symbol: "star", key: ProfileKey(rawValue: "K"))],
                            order: [ProfileOrder.Place(id: UUID(), key: ProfileKey(rawValue: "K"))])
    check(Mirror(reflecting: full).children.count == 2 && filled(full) && roundTrips(full),
          "ProfilesFile: every property is saved and read (update its CodingKeys, init(from:), encode(to:) and this check for a new one)")
    let place = ProfileOrder.Place(id: UUID(), key: ProfileKey(rawValue: "K"))
    check(Mirror(reflecting: place).children.count == 2 && filled(place) && roundTrips(place),
          "ProfileOrder.Place: every property is read (update its init(from:) in SafariProfile.swift and this check for a new one)")
}

// MARK: - The user's order of the buttons (#88)

do {
    let home = SafariProfile(name: "Home", isDefault: true, symbol: "house.fill")
    let work = SafariProfile(name: "Work", isDefault: false, symbol: workSymbol, key: keyW)
    let travel = SafariProfile(name: "Travel", isDefault: false, symbol: "airplane", key: keyX)
    let keyS = ProfileKey(rawValue: "SSSSSSSS-0000-0000-0000-000000000000")
    let safari = [home, work, travel]
    func ids(_ list: [SafariProfile]) -> [UUID] { list.map(\.id) }
    func names(_ list: [SafariProfile]) -> [String] { list.map(\.name) }
    /// What the bar shows after `profiles` changes, the order following it as SafariProfiles does: the order kept
    /// up to date, then the profiles put in it.
    func follow(_ order: inout [ProfileOrder.Place]?, _ profiles: [SafariProfile]) -> [String] {
        order = ProfileOrder.merged(order, with: profiles)
        return names(ProfileOrder.arranged(profiles, by: order))
    }

    // Until the user moves one, Safari's order.
    check(ProfileOrder.merged(nil, with: safari) == nil, "no order until the user moves a profile")
    check(ProfileOrder.arranged(safari, by: nil) == safari, "without one, Safari's order")

    // Move Left and Move Right, disabled at the ends.
    check(!ProfileOrder.canMove(home.id, by: -1, in: safari) && ProfileOrder.canMove(home.id, by: 1, in: safari), "the first can only move right")
    check(ProfileOrder.canMove(travel.id, by: -1, in: safari) && !ProfileOrder.canMove(travel.id, by: 1, in: safari), "the last can only move left")
    check(ProfileOrder.canMove(work.id, by: -1, in: safari) && ProfileOrder.canMove(work.id, by: 1, in: safari), "one in the middle moves either way")
    check(ProfileOrder.moving(home.id, by: -1, in: safari) == nil && ProfileOrder.moving(travel.id, by: 1, in: safari) == nil, "nothing moves past an end")
    check(!ProfileOrder.canMove(UUID(), by: 1, in: safari) && !ProfileOrder.canMove(work.id, by: 0, in: safari), "an unknown profile, or no move, can't move")
    let travelLeft = ProfileOrder.moving(travel.id, by: -1, in: safari)
    check(travelLeft == [home.id, travel.id, work.id], "Move Left swaps with the one before")
    let moved = ProfileOrder.reordered(nil, to: travelLeft!, profiles: safari)
    let shown = ProfileOrder.arranged(safari, by: moved)
    check(names(shown) == ["Home", "Travel", "Work"], "the bar shows the user's order")
    check(moved.map(\.key) == [.defaultProfile, keyX, keyW], "each place keeps its profile's extension copy")
    check(ProfileOrder.moving(home.id, by: 1, in: shown) == [travel.id, home.id, work.id], "Move Right swaps with the one after, in the order shown")
    check(safari.firstIndex { $0.id == travel.id } == 2, "Safari's list, which a switch finds File → New Window's item by, keeps its own order")

    // The list in Settings: SwiftUI's onMove, whose destination is the place before which the rows land, counted in
    // the list as it was.
    let a = SafariProfile(name: "A", isDefault: true), b = SafariProfile(name: "B", isDefault: false)
    let c = SafariProfile(name: "C", isDefault: false), d = SafariProfile(name: "D", isDefault: false)
    let four = [a, b, c, d]
    func dragged(_ offsets: [Int], to destination: Int) -> [String] {
        let order = ProfileOrder.moving(fromOffsets: IndexSet(offsets), toOffset: destination, in: four)
        return names(ProfileOrder.arranged(four, by: ProfileOrder.reordered(nil, to: order, profiles: four)))
    }
    check(dragged([0], to: 2) == ["B", "A", "C", "D"], "the first dragged down one place")
    check(dragged([0], to: 4) == ["B", "C", "D", "A"], "the first dragged to the end")
    check(dragged([3], to: 0) == ["D", "A", "B", "C"], "the last dragged to the top")
    check(dragged([1], to: 1) == ["A", "B", "C", "D"] && dragged([1], to: 2) == ["A", "B", "C", "D"], "dropped where it was: no change")
    check(dragged([0, 2], to: 4) == ["B", "D", "A", "C"], "two rows at once keep their order")
    check(dragged([1], to: 9) == ["A", "C", "D", "B"] && dragged([7], to: 0) == ["A", "B", "C", "D"], "out-of-range drops stay in the list")

    // The order the reviews start from: Work, Travel, Home.
    let saved = ProfileOrder.reordered(nil, to: [work.id, travel.id, home.id], profiles: safari)
    check(names(ProfileOrder.arranged(safari, by: saved)) == ["Work", "Travel", "Home"], "the order to start from")

    // New profiles go at the end, wherever Safari puts them, in Safari's order; and stay there.
    let office = SafariProfile(name: "Office", isDefault: false)
    let school = SafariProfile(name: "School", isDefault: false)
    var growing: [ProfileOrder.Place]? = saved
    check(follow(&growing, [home, office, work, travel]) == ["Work", "Travel", "Home", "Office"], "a new profile goes at the end, though Safari lists it second")
    check(follow(&growing, [home, school, office, work, travel]) == ["Work", "Travel", "Home", "Office", "School"],
          "a second new one goes after it, though Safari lists it before: the first new one's place was kept")
    check(names(ProfileOrder.arranged([home, school, office, work, travel], by: saved)) == ["Work", "Travel", "Home", "School", "Office"],
          "two new at once: at the end, in Safari's order")

    // Deleted profiles drop out; the rest keep their order.
    var shrinking: [ProfileOrder.Place]? = saved
    check(follow(&shrinking, [home, work]) == ["Work", "Home"], "a deleted profile drops out of the order")
    check(follow(&shrinking, [home]) == ["Home"], "down to one profile")

    // Renamed, and a changed icon: the same profile to Side Tabs, so it keeps its place.
    var renaming: [ProfileOrder.Place]? = saved
    var renamedMenu = ProfileList.reconcile(remembered: safari, menu: menu([("Home", true), ("Work", false), ("Holidays", false)]))
    check(follow(&renaming, renamedMenu) == ["Work", "Holidays", "Home"], "a renamed profile keeps its place")
    check(renamedMenu[2].key == nil, "(a rename forgets the profile's copy until it's learned again)")
    _ = ProfileList.assign(keyX, to: travel.id, in: &renamedMenu)
    check(follow(&renaming, renamedMenu) == ["Work", "Holidays", "Home"], "and when its copy is learned again, the same one: it stays")
    var newIcon = safari
    newIcon[1].symbol = "star.fill"
    check(names(ProfileOrder.arranged(newIcon, by: saved)) == ["Work", "Travel", "Home"], "a profile whose icon changed keeps its place")
    // #46: a changed icon no longer makes a profile look new, so nothing moves.
    let iconRead = ProfileList.update(safari, read: menu([("Home", true), ("Work", false), ("Travel", false)]),
                                      evidence: ProfileEvidence(toolbars: [.profile(name: "Work", symbol: "star.fill")]),
                                      missingSince: [:], now: Date(), mayDrop: true)
    let afterIcon = ProfileOrder.arranged(iconRead.profiles, by: ProfileOrder.merged(saved, with: iconRead.profiles))
    check(ids(afterIcon) == [work.id, travel.id, home.id], "after an icon change, the same profiles in the same places")

    // Several changes in one visit to Safari's Settings, where ids carried over by position can be wrong. The key,
    // Safari's own UUID for the profile, settles it once a profile's extension copy is known.
    // Travel deleted and School added: the menu has as many profiles as before, so School gets Travel's id, and
    // shows in its place until School's copy is known. Then it's new: at the end.
    var swapping: [ProfileOrder.Place]? = saved
    var swapped = ProfileList.reconcile(remembered: safari, menu: menu([("Home", true), ("Work", false), ("School", false)]))
    check(swapped[2].id == travel.id && swapped[2].key == nil, "(School gets Travel's id, without its copy)")
    check(follow(&swapping, swapped) == ["Work", "School", "Home"], "until its copy is known, School shows in Travel's place")
    _ = ProfileList.assign(keyS, to: travel.id, in: &swapped)
    check(follow(&swapping, swapped) == ["Work", "Home", "School"], "its own copy says it's new: School goes at the end")
    check(follow(&swapping, swapped) == ["Work", "Home", "School"], "and stays there")
    // Work renamed Job and School added: a new id for Job, and Work missing from the read. Once Work's gone and Job's
    // copy turns out to be Work's, Job takes Work's place.
    let renameAndAdd = menu([("Home", true), ("Job", false), ("Travel", false), ("School", false)])
    let readStart = Date(timeIntervalSince1970: 2_000_000)
    let firstRead = ProfileList.update(safari, read: renameAndAdd, evidence: ProfileEvidence(), missingSince: [:], now: readStart, mayDrop: true)
    var renameAdding: [ProfileOrder.Place]? = saved
    check(follow(&renameAdding, firstRead.profiles) == ["Work", "Travel", "Home", "Job", "School"], "the first read: Work kept for a second read, Job and School at the end")
    let secondRead = ProfileList.update(firstRead.profiles, read: renameAndAdd, evidence: ProfileEvidence(), missingSince: firstRead.missingSince,
                                        now: readStart.addingTimeInterval(1), mayDrop: true)
    check(secondRead.removed == [work.id], "(the second read drops Work)")
    check(follow(&renameAdding, secondRead.profiles) == ["Travel", "Home", "Job", "School"], "Work's gone; Job is still new to Side Tabs")
    var learned = secondRead.profiles
    if let job = learned.first(where: { $0.name == "Job" }) {
        _ = ProfileList.assign(keyW, to: job.id, in: &learned)
    }
    check(follow(&renameAdding, learned) == ["Job", "Travel", "Home", "School"], "Job's copy is Work's: it takes Work's place")
    check(follow(&renameAdding, learned) == ["Job", "Travel", "Home", "School"], "and keeps it")

    // Two profiles with the same name keep their own places, by id.
    let personal = SafariProfile(name: "Personal", isDefault: true, symbol: personalSymbol)
    let second = SafariProfile(name: "Personal", isDefault: false, symbol: secondSymbol, key: keyB)
    let job = SafariProfile(name: "Work", isDefault: false, symbol: workSymbol, key: keyW)
    let twins = [personal, second, job]
    let twinsOrder = ProfileOrder.reordered(nil, to: [job.id, second.id, personal.id], profiles: twins)
    check(ProfileOrder.arranged(twins, by: twinsOrder).map(\.symbol) == [workSymbol, secondSymbol, personalSymbol], "two named alike, each in its own place")
    let sameMenu = ProfileList.reconcile(remembered: twins, menu: menu([("Personal", true), ("Personal", false), ("Work", false)]))
    check(ids(ProfileOrder.arranged(sameMenu, by: twinsOrder)) == [job.id, second.id, personal.id], "the same menu read again keeps them apart")
    let safariMoved = ProfileList.reconcile(remembered: twins, menu: menu([("Personal", true), ("Work", false), ("Personal", false)]))
    check(ids(ProfileOrder.arranged(safariMoved, by: twinsOrder)) == [job.id, second.id, personal.id], "Safari's own order changing doesn't move the buttons")
    let thirdTwin = ProfileList.reconcile(remembered: twins, menu: menu([("Personal", true), ("Personal", false), ("Work", false), ("Personal", false)]))
    let withThird = ProfileOrder.arranged(thirdTwin, by: ProfileOrder.merged(twinsOrder, with: thirdTwin))
    check(ids(Array(withThird.prefix(3))) == [job.id, second.id, personal.id] && withThird.count == 4 && withThird[safe: 3]?.name == "Personal",
          "a third of that name goes at the end")
    // Two that aren't the default: Safari has Home, Work (a), Work (b), the bar Work (b), Home, Work (a). Deleting
    // Work (a) leaves its id to the other Work, by position, until that one's copy says it's b.
    let keyA = ProfileKey(rawValue: "AAAAAAAA-0000-0000-0000-000000000000")
    let workA = SafariProfile(name: "Work", isDefault: false, symbol: "a.circle", key: keyA)
    let workB = SafariProfile(name: "Work", isDefault: false, symbol: "b.circle", key: keyB)
    var twinOrder: [ProfileOrder.Place]? = ProfileOrder.reordered(nil, to: [workB.id, home.id, workA.id], profiles: [home, workA, workB])
    var oneWork = ProfileList.reconcile(remembered: [home, workA, workB], menu: menu([("Home", true), ("Work", false)]))
    check(ids(oneWork) == [home.id, workA.id] && oneWork[1].key == keyA, "(the Work left gets a's id and copy by position)")
    check(follow(&twinOrder, oneWork) == ["Home", "Work"], "until its window shows, it's in a's place")
    _ = ProfileList.assign(keyB, to: workA.id, in: &oneWork)
    let settled = ProfileOrder.arranged(oneWork, by: ProfileOrder.merged(twinOrder, with: oneWork))
    check(follow(&twinOrder, oneWork) == ["Work", "Home"] && settled.first?.key == keyB, "its copy is b's: it takes b's place, before Home")

    // Ids carried over crossed. Safari has Personal, A, B, the bar B, Personal, A. In one visit A is deleted, B renamed
    // B2 and C added: the menu has as many profiles as before, so B2 gets A's id and C gets B's, neither with its copy.
    // B2 belongs where B was, and C, new, at the end, whichever window shows first.
    let crossedSafari = [personal, workA, workB]
    let crossedOrder = ProfileOrder.reordered(nil, to: [workB.id, personal.id, workA.id], profiles: crossedSafari)
    let crossedRead = ProfileList.reconcile(remembered: crossedSafari, menu: menu([("Personal", true), ("B2", false), ("C", false)]))
    check(crossedRead.map(\.id) == [personal.id, workA.id, workB.id] && crossedRead.dropFirst().allSatisfy { $0.key == nil },
          "(B2 gets A's id and C gets B's, without their copies)")
    let keyC = ProfileKey(rawValue: "CCCCCCCC-0000-0000-0000-000000000000")
    for b2First in [true, false] {
        var order: [ProfileOrder.Place]? = crossedOrder
        var list = crossedRead
        check(follow(&order, list) == ["C", "Personal", "B2"], "(before either copy is known, each shows in the place of the id it got)")
        let first: (ProfileKey, UUID) = b2First ? (keyB, workA.id) : (keyC, workB.id)
        let then: (ProfileKey, UUID) = b2First ? (keyC, workB.id) : (keyB, workA.id)
        _ = ProfileList.assign(first.0, to: first.1, in: &list)
        let between = follow(&order, list)
        check(b2First ? between == ["B2", "Personal", "C"] : between == ["Personal", "B2", "C"],
              "\(b2First ? "B2" : "C")'s copy known first: \(between)")
        _ = ProfileList.assign(then.0, to: then.1, in: &list)
        let settledCrossed = follow(&order, list)
        check(settledCrossed == ["B2", "Personal", "C"], "\(b2First ? "B2" : "C")'s window first, then the other's: B2 in B's place, C at the end, got \(settledCrossed)")
        check(follow(&order, list) == settledCrossed, "and it stays")
    }

    // The user's move wins over a place a profile turns out later to have had: Job, before its copy is known to be
    // Work's, moved left by the user, stays where they put it.
    var userMoved: [ProfileOrder.Place]? = ProfileOrder.merged(saved, with: secondRead.profiles)
    let beforeMove = ProfileOrder.arranged(secondRead.profiles, by: userMoved)
    check(names(beforeMove) == ["Travel", "Home", "Job", "School"], "(Work's gone, Job still new)")
    if let jobID = beforeMove.first(where: { $0.name == "Job" })?.id, let left = ProfileOrder.moving(jobID, by: -1, in: beforeMove) {
        userMoved = ProfileOrder.reordered(userMoved, to: left, profiles: secondRead.profiles)
        check(userMoved?.count == 4, "a move by the user forgets the dropped places")
        var withKey = secondRead.profiles
        _ = ProfileList.assign(keyW, to: jobID, in: &withKey)
        check(follow(&userMoved, withKey) == ["Travel", "Job", "Home", "School"], "Job's copy turning out to be Work's doesn't undo the move")
    } else {
        check(false, "Job can move left")
    }

    // A damaged order: ids listed twice, or ones Safari doesn't have.
    let damaged = [ProfileOrder.Place(id: work.id, key: keyW), ProfileOrder.Place(id: UUID(), key: nil),
                   ProfileOrder.Place(id: work.id, key: keyW), ProfileOrder.Place(id: home.id, key: nil)]
    check(ProfileOrder.merged(damaged, with: safari)?.map(\.id) == [work.id, home.id, travel.id], "a damaged order is cleaned up and still complete")

    // Dropped places: kept for their keys, but not for ever, and not when a listed profile has the key.
    let manyDropped = (0..<20).map { ProfileOrder.Place(id: UUID(), key: ProfileKey(rawValue: "D\($0)")) } + saved
    let pruned = ProfileOrder.merged(manyDropped, with: safari) ?? []
    check(pruned.filter { place in !safari.contains { $0.id == place.id } }.count == ProfileOrder.droppedKept && names(ProfileOrder.arranged(safari, by: pruned)) == ["Work", "Travel", "Home"],
          "at most \(ProfileOrder.droppedKept) dropped places are kept")
    let stale = [ProfileOrder.Place(id: UUID(), key: keyW)] + saved
    check(ProfileOrder.merged(stale, with: safari)?.count == 3, "a dropped place whose copy a listed profile has goes")

    // profiles.json keeps the order across a restart, and a version without the key still reads the file.
    let folder = FileManager.default.temporaryDirectory.appending(path: "profile-order-checks-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "profiles.json")
    do {
        try ProfilesFile.save(safari, order: saved, to: url)
    } catch {
        check(false, "saving failed: \(error)")
    }
    let file = ProfilesFile.read(from: url)
    check(file.profiles == safari && file.order == saved, "the order comes back after a restart, beside Safari's")
    check(ProfilesFile.load(from: url) == safari, "the profiles alone, in Safari's order")
    struct EarlierFile: Decodable { var profiles: [SafariProfile] }
    let earlier = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(EarlierFile.self, from: $0) }
    check(earlier?.profiles == safari, "a version without the order (1.4.0) still reads the file")
    // A damaged order loses only the order.
    for bad in ["\"not a list\"", "[{\"id\": \"not an id\"}]", "[{\"key\": \"default\"}]"] {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        guard let start = text.range(of: "\"order\" : ["), let end = text.range(of: "],\n  \"profiles\"", range: start.upperBound..<text.endIndex) else {
            check(false, "the saved file has an order before the profiles")
            break
        }
        let broken = text.replacingCharacters(in: start.lowerBound..<end.upperBound, with: "\"order\" : \(bad),\n  \"profiles\"")
        let brokenURL = folder.appending(path: "broken.json")
        try? Data(broken.utf8).write(to: brokenURL)
        let read = ProfilesFile.read(from: brokenURL)
        check(read.profiles == safari && read.order == nil, "a damaged order (\(bad)) keeps the profiles, in Safari's order")
    }
    try? ProfilesFile.save(safari, to: url)
    let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    check(ProfilesFile.read(from: url).order == nil && text.contains("\"order\" : null"),
          "without an order, the key is still written (#59), as null, and reads back as no order")
}

// MARK: - Where the buttons go in the bottom bar, and when the dropdown takes over (#39)

do {
    // Settings → Width: 180 to 420 points, 260 by default (AppSettings.widthRange and its registered default).
    let narrowest = ProfileBarLayout.barWidth(sidebarWidth: 180)
    let standard = ProfileBarLayout.barWidth(sidebarWidth: 260)
    let widest = ProfileBarLayout.barWidth(sidebarWidth: 420)
    check(narrowest == 164 && standard == 244 && widest == 404, "the bar is the sidebar less its insets")

    // Closed Tabs on the left; on the right the +, with the Settings gear a row up, over it (#43). If the gear ever
    // moved beside the +, the right end would widen and the counts below would drop.
    let side = ProfileBarLayout.sideButtonWidth
    let trailing = ProfileBarLayout.trailingWidth
    check(trailing == side, "the gear above the + leaves the right end one button wide (#43)")
    func fitting(_ bar: CGFloat, leading: CGFloat) -> Int {
        ProfileBarLayout.buttonsFitting(in: ProfileBarLayout.room(barWidth: bar, leading: leading, trailing: trailing))
    }
    check(fitting(narrowest, leading: side) == 3, "3 buttons fit at the narrowest, got \(fitting(narrowest, leading: side))")
    check(fitting(standard, leading: side) == 6, "6 fit at the default width, got \(fitting(standard, leading: side))")
    check(fitting(widest, leading: side) == 12, "12 fit at the widest, got \(fitting(widest, leading: side))")
    for bar in [narrowest, standard, widest] {
        check(fitting(bar, leading: 0) == fitting(bar, leading: side), "without Closed Tabs, as many fit: the + on the other side is as wide")
    }
    check(fitting(standard, leading: 60) < fitting(standard, leading: side), "a wider item at one end leaves less room on both sides")
    check(ProfileBarLayout.room(barWidth: standard, leading: 0, trailing: 0) == standard, "with nothing at the ends, the whole bar")

    // The room is the same on both sides: the buttons are centred in the sidebar, clear of both ends.
    for (bar, leading) in [(narrowest, side), (standard, 0), (standard, side), (widest, 0)] {
        let count = fitting(bar, leading: leading)
        let width = ProfileBarLayout.buttonsWidth(count: count)
        let place = ProfileBarLayout.centred(width: width, barWidth: bar)
        check(abs(place.minX - (bar - place.maxX)) < 0.001, "equal room on both sides at \(bar), \(count) buttons")
        check(place.minX >= max(leading, trailing) + ProfileBarLayout.gap - 0.001, "the buttons clear the ends at \(bar)")
        check(ProfileBarLayout.buttonsWidth(count: count + 1) > ProfileBarLayout.room(barWidth: bar, leading: leading, trailing: trailing),
              "and one more wouldn't fit at \(bar)")
    }
    check(ProfileBarLayout.buttonsWidth(count: 1) == 26 && ProfileBarLayout.buttonsWidth(count: 3) == 82 && ProfileBarLayout.buttonsWidth(count: 0) == 0,
          "buttons with the spacing between them")
    check(ProfileBarLayout.buttonsFitting(in: 25) == 0 && ProfileBarLayout.buttonsFitting(in: 26) == 1 && ProfileBarLayout.buttonsFitting(in: 54) == 2,
          "a button fits only whole")

    // When the dropdown takes over.
    func middle(_ count: Int, _ bar: CGFloat, leading: CGFloat = 0) -> ProfileBarLayout.Middle {
        ProfileBarLayout.middle(profileCount: count, barWidth: bar, leading: leading, trailing: trailing)
    }
    check(middle(1, standard) == .nothing && middle(0, standard) == .nothing, "one profile: only the + shows")
    check(middle(2, narrowest) == .buttons && middle(3, narrowest) == .buttons, "at the narrowest, 3 profiles are buttons")
    check(middle(4, narrowest) == .dropdown(maxWidth: 100), "and a 4th turns them into a dropdown, as wide as the room")
    check(middle(6, standard, leading: side) == .buttons && middle(7, standard, leading: side) == .dropdown(maxWidth: 180), "at the default width, the 7th")
    check(middle(12, widest) == .buttons && middle(13, widest) == .dropdown(maxWidth: 340), "at the widest, the 13th")
    check(middle(4, narrowest) == .dropdown(maxWidth: 100) && middle(4, standard) == .buttons, "widening the sidebar turns the dropdown back into buttons")
    if case .dropdown(let maxWidth) = middle(9, standard) {
        let place = ProfileBarLayout.centred(width: maxWidth, barWidth: standard)
        check(abs(place.minX - (standard - place.maxX)) < 0.001 && place.minX >= trailing + ProfileBarLayout.gap - 0.001, "the dropdown is centred in the same room")
    }
}

if failures > 0 {
    print("\(failures) profile check(s) failed")
    exit(1)
}
print("profile checks passed")
