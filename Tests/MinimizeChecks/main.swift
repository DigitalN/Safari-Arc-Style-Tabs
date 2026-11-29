import Foundation

// Checks for "Minimize other profiles' windows" (#42): the current profile, which windows a change of profile
// minimizes and which come back, in what order, which window a switch brings forward, the list of windows Side
// Tabs minimized, saving it and matching it after a restart, and when a click on Safari's Dock icon opens a
// window in the current profile. No Safari involved: these are the rules in MinimizeRules.swift and
// ProfileRules.switchTarget, which WindowMinimizer, ProfileSwitcher and MinimizeOtherProfiles carry out.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

let home = UUID()
let work = UUID()
let school = UUID()

func window(_ number: Int, _ profile: ProfileResolution, uuid: String? = nil, minimized: Bool = false, fullScreen: Bool = false, shown: Bool = true,
            toolbarIsSettled: Bool = true) -> ProfileWindow {
    ProfileWindow(number: number, uuid: uuid ?? "UUID-\(number)", profile: profile, isMinimized: minimized, isFullScreen: fullScreen, isOnShownSpace: shown,
                  toolbarIsSettled: toolbarIsSettled)
}

/// Windows the tracker docked to, in order, all at the same moment.
func docked(_ numbers: [Int?], at: Date = Date()) -> [DockedWindow] {
    numbers.map { DockedWindow($0, at: at) }
}

// MARK: - The current profile

do {
    check(MinimizeRules.currentProfile(nil, front: .profile(home), onShownSpace: true) == home, "the first profile window in front makes its profile current")
    check(MinimizeRules.currentProfile(home, front: .profile(work), onShownSpace: true) == work, "another profile's window in front makes that profile current")
    check(MinimizeRules.currentProfile(home, front: .noProfile, onShownSpace: true) == home, "a private window doesn't change it: the profile you were in stays open behind it")
    check(MinimizeRules.currentProfile(home, front: .unknownName, onShownSpace: true) == home, "nor a window of a profile the list doesn't have")
    check(MinimizeRules.currentProfile(home, front: .ambiguous, onShownSpace: true) == home, "nor one whose profile can't be told apart")
    check(MinimizeRules.currentProfile(nil, front: .noProfile, onShownSpace: true) == nil, "with only a private window in front, there's no current profile yet")
    check(MinimizeRules.currentProfile(home, front: .profile(work), onShownSpace: false) == home,
          "nor a window on a desktop that isn't shown (Safari's next window after a close can be one): close means close")
}

// MARK: - Which windows a change minimizes

do {
    let windows = [
        window(1, .profile(work)),                     // the target, in front
        window(2, .profile(home)),                     // the window left behind
        window(3, .noProfile),                         // private
        window(4, .profile(home), fullScreen: true),   // full screen: macOS can't minimize it
        window(5, .profile(home)),
        window(6, .unknownName),
        window(7, .ambiguous),
        window(8, .profile(school)),                   // opened while Side Tabs wasn't running, say
        window(9, .profile(home), shown: false),       // on a desktop that isn't shown
        window(10, .profile(work)),                    // the new profile's other window
        window(11, .profile(home), minimized: true),   // the user minimized it
    ]
    let plan = MinimizeRules.plan(current: work, left: home, front: 1, windows: windows, list: MinimizedList())
    check(plan.minimize == [2, 5, 8], "every other profile's open window is minimized, front to back")
    check(!plan.minimize.contains(1), "never the target of the change")
    check(!plan.minimize.contains(3), "never a private window")
    check(!plan.minimize.contains(4), "never a full-screen window")
    check(!plan.minimize.contains(6) && !plan.minimize.contains(7), "never a window whose profile can't be told")
    check(!plan.minimize.contains(9), "never a window on a desktop that isn't shown")
    check(!plan.minimize.contains(10), "never the current profile's own windows")
    check(!plan.minimize.contains(11), "nor a window that's minimized already")
    check(plan.usedLast == [2, 8], "the frontmost window of each profile left behind is noted as used last")

    // The front window is protected whatever it is.
    let privateFront = MinimizeRules.plan(current: work, left: nil, front: 3, windows: windows, list: MinimizedList())
    check(privateFront.minimize == [2, 5, 8], "with a private window in front, the other profiles' windows are minimized behind it")
    let noFront = MinimizeRules.plan(current: work, left: nil, front: nil, windows: windows, list: MinimizedList())
    check(noFront.minimize.contains(2) && !noFront.minimize.contains(1), "with no window in front, the current profile's windows still stay")

    // A stray window of a profile left earlier doesn't take the mark from the one noted then.
    var list = MinimizedList()
    list.add(20, uuid: nil, profile: school, usedLast: true)
    let stray = MinimizeRules.plan(current: work, left: home, front: 1, windows: windows + [window(20, .profile(school), minimized: true)], list: list)
    check(stray.usedLast == [2], "a profile left earlier keeps the window noted then; only the profile just left gets a new one")
}

// MARK: - Which windows come back, in what order, and which one is in front

do {
    var list = MinimizedList()
    list.add(2, uuid: nil, profile: home, usedLast: false)
    list.add(3, uuid: nil, profile: home, usedLast: true)
    list.add(4, uuid: nil, profile: home, usedLast: false)
    list.add(5, uuid: nil, profile: work, usedLast: true)
    let windows = [
        window(1, .profile(work)),
        window(2, .profile(home), minimized: true),
        window(3, .profile(home), minimized: true),
        window(4, .profile(home), minimized: true),
        window(5, .profile(work), minimized: true),
        window(6, .profile(home), minimized: true),    // the user minimized it: not on the list
    ]
    // Another change (a Dock tile, say): the window the user picked, 2, is in front already.
    var picked = windows
    picked[1] = window(2, .profile(home))
    let afterChange = MinimizeRules.plan(current: home, left: work, front: 2, windows: picked, list: MinimizeRules.reconciled(list, with: picked))
    check(afterChange.restore == [4, 3], "the rest come back behind the window picked, back to front, the one used last at the end")
    check(!afterChange.restore.contains(6), "a window the user minimized stays minimized")
    check(afterChange.minimize == [1], "and the profile left behind is minimized")

    // A button switch: the switcher brings the window used last into the docked spot first.
    let facts = windows.map { WindowFacts(number: $0.number, profile: $0.profile, isMinimized: $0.isMinimized) }
    let target = ProfileRules.switchTarget(for: home, among: facts, usedLast: list.usedLast(in: home), listed: list.numbers)
    check(target?.number == 3, "a switch brings forward the window used last")
    var switched = windows
    switched[2] = window(3, .profile(home))
    let afterSwitch = MinimizeRules.plan(current: home, left: work, front: 3, windows: switched, list: list)
    check(afterSwitch.restore == [4, 2], "the profile's other windows come back after it, behind it")
    check(!afterSwitch.restore.contains(3), "the front window isn't brought back twice")
    check(!afterSwitch.restore.contains(5), "another profile's windows on the list stay minimized")

    // A window on the list that closed, or that the user brought back, isn't brought back.
    let gone = MinimizeRules.plan(current: home, left: work, front: 3, windows: switched.filter { $0.number != 4 }, list: list)
    check(gone.restore == [2], "a window that closed meanwhile isn't brought back")
}

// MARK: - Which window a switch brings forward

do {
    func facts(_ number: Int, _ profile: ProfileResolution, minimized: Bool = false) -> WindowFacts {
        WindowFacts(number: number, profile: profile, isMinimized: minimized)
    }
    let all = [
        facts(1, .profile(work)),
        facts(2, .profile(home), minimized: true),   // on the list
        facts(3, .profile(home), minimized: true),   // on the list, used last
        facts(4, .profile(home), minimized: true),   // the user's
    ]
    check(ProfileRules.switchTarget(for: home, among: all + [facts(5, .profile(home))], usedLast: 3, listed: [2, 3])?.number == 5,
          "1. a window of the profile that's open")
    check(ProfileRules.switchTarget(for: home, among: all, usedLast: 3, listed: [2, 3])?.number == 3, "2. the window noted as used last")
    check(ProfileRules.switchTarget(for: home, among: all, usedLast: nil, listed: [2, 3])?.number == 2, "3. another window on Side Tabs' list")
    check(ProfileRules.switchTarget(for: home, among: all, usedLast: 9, listed: [2, 3])?.number == 2, "a window noted as used last that's gone doesn't count")
    check(ProfileRules.switchTarget(for: home, among: [facts(1, .profile(work)), facts(4, .profile(home), minimized: true)], usedLast: nil, listed: [])?.number == 4,
          "4. a window the user minimized, when the profile has no other")
    check(ProfileRules.switchTarget(for: home, among: [facts(1, .profile(work)), facts(4, .profile(home), minimized: true), facts(2, .profile(home), minimized: true)],
                                    usedLast: nil, listed: [2])?.number == 2,
          "not while the profile has a window on the list")
    check(ProfileRules.switchTarget(for: school, among: all, usedLast: nil, listed: [2, 3]) == nil, "no window at all: a new one is opened")
    check(ProfileRules.switchTarget(for: home, among: [facts(2, .profile(home), minimized: true), facts(6, .profile(home))])?.number == 6,
          "with the setting off (an empty list), as before: the frontmost open window, else a minimized one")
}

// MARK: - Which window a swipe's switch brings forward (#72)

do {
    // The page decides: the window Safari titles "<profile> — <page title>", found by its title.
    func titled(_ number: Int, _ profile: ProfileResolution, _ title: String?, minimized: Bool = false) -> WindowFacts {
        WindowFacts(number: number, profile: profile, isMinimized: minimized, title: title)
    }
    let windows = [
        titled(1, .profile(work), "Work — Mail"),
        titled(2, .profile(home), "Personal — News"),                    // the frontmost of the profile's
        titled(3, .profile(home), "Personal — Mail", minimized: true),   // on the list, used last
        titled(4, .profile(home), "Personal — Docs", minimized: true),
    ]
    func target(_ page: String?, among list: [WindowFacts] = windows, usedLast: Int? = 3, listed: Set<Int> = [3, 4]) -> Int? {
        ProfileRules.switchTarget(for: home, among: list, pageTitle: page, profileName: "Personal", usedLast: usedLast, listed: listed)?.number
    }
    check(target("Docs") == 4, "the window whose title is the page's, though it's neither the frontmost nor the one used last")
    check(target("Mail") == 3, "never another profile's window on the same page")
    check(target("News") == 2, "with minimizing off too: an open window is found the same way")
    check(target("Docs", listed: []) == 4 && target("Mail", usedLast: nil, listed: []) == 3, "and with no list of minimized windows")

    // Two of the profile's windows with the page's title: the frontmost of them, today's rule.
    let twins = windows + [titled(5, .profile(home), "Personal — Docs")]
    check(target("Docs", among: twins) == 5, "when titles tie, the frontmost of the windows that have it")
    let minimizedTwins = windows + [titled(6, .profile(home), "Personal — Docs", minimized: true)]
    check(target("Docs", among: minimizedTwins, usedLast: 6, listed: [3, 4, 6]) == 6, "of tied minimized ones, the one used last")
    check(target("Docs", among: minimizedTwins, usedLast: 3, listed: [3, 4, 6]) == 4,
          "and never one without the title, even the one used last")

    // Nothing to go by: today's rule.
    check(target(nil) == 2, "a page that showed no window (a placeholder): the frontmost window, as a button click picks")
    check(target("Calendar") == 2, "a page whose title no window has any more: the same")
    check(target("") == 2, "an empty title says nothing")
    check(ProfileRules.switchTarget(for: school, among: windows, pageTitle: "Docs", profileName: "School") == nil,
          "a profile with no window: a new one is opened, as today")
}

// MARK: - The list

do {
    var list = MinimizedList()
    list.add(2, uuid: "A", profile: home, usedLast: true)
    list.add(3, uuid: "B", profile: home, usedLast: true)
    check(list.usedLast(in: home) == 3 && list.windows.filter(\.usedLast).count == 1, "a profile has one window used last: the newest mark wins")
    list.add(4, uuid: "C", profile: work, usedLast: false)
    check(list.usedLast(in: work) == nil, "a profile with none noted has none")
    list.add(4, uuid: "C", profile: work, usedLast: true)
    check(list.windows.filter { $0.number == 4 }.count == 1, "a window is on the list once")

    let windows = [
        window(2, .profile(home)),                     // brought back by the user
        window(3, .profile(home), minimized: true),
        // 4 closed
    ]
    let reconciled = MinimizeRules.reconciled(list, with: windows)
    check(reconciled.numbers == [3], "a window comes off the list when it's brought back or closed")
    check(!MinimizeRules.reconciled(list, with: windows).contains(2), "brought back by the user: if they minimize it again, it's theirs")

    // While its animation plays, Safari may still report a window the way it was.
    let now = Date()
    let reported = [window(5, .profile(work)), window(6, .profile(home), minimized: true)]
    let inFlight = [5: WindowInFlight(minimized: true, at: now.addingTimeInterval(-0.2)), 6: WindowInFlight(minimized: false, at: now.addingTimeInterval(-0.2))]
    let settled = MinimizeRules.settled(reported, inFlight: inFlight, now: now)
    check(settled[0].isMinimized && !settled[1].isMinimized, "a window just minimized counts as minimized, and one just brought back as open")
    var flying = MinimizedList()
    flying.add(5, uuid: nil, profile: work, usedLast: false)
    check(MinimizeRules.reconciled(flying, with: settled).contains(5), "so a window still on its way into the Dock stays on the list")
    let later = MinimizeRules.settled(reported, inFlight: inFlight, now: now.addingTimeInterval(MinimizeRules.animationAllowance))
    check(!later[0].isMinimized, "once the animation is long over, what Safari says goes: a window that didn't minimize comes off, and the next change tries again")

    // Turning the setting off brings back exactly the list.
    var off = MinimizedList()
    off.add(2, uuid: nil, profile: home, usedLast: false)
    off.add(3, uuid: nil, profile: work, usedLast: true)
    off.add(4, uuid: nil, profile: school, usedLast: false)
    let offWindows = [
        window(1, .profile(home)),
        window(2, .profile(home), minimized: true),
        window(3, .profile(work), minimized: true),
        window(5, .profile(work), minimized: true),    // the user's
        window(6, .noProfile, minimized: true),        // the user's
        // 4 closed
    ]
    check(MinimizeRules.restoreAll(off, windows: offWindows) == [3, 2], "turning it off brings back the list's windows, whatever their profile, back to front")
    check(!MinimizeRules.restoreAll(off, windows: offWindows).contains(5), "and no window the user minimized")
}

// MARK: - Saving the list, and matching it after a restart

do {
    var list = MinimizedList()
    list.add(10, uuid: "U-10", profile: home, usedLast: true)
    list.add(11, uuid: "U-11", profile: home, usedLast: false)
    list.add(12, uuid: "U-12", profile: school, usedLast: true)

    let folder = FileManager.default.temporaryDirectory.appending(path: "side-tabs-minimize-checks-\(UUID().uuidString)")
    let url = folder.appending(path: "minimized-windows.json")
    let file = MinimizedWindowsFile(safariProcessIdentifier: 4242, currentProfile: work, windows: list.windows)
    do {
        try MinimizedWindowsFile.save(file, to: url)
        check(MinimizedWindowsFile.load(from: url) == file, "the file keeps Safari's process ID, the current profile and the list")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
        let entry = (json["windows"] as? [[String: Any]])?.first ?? [:]
        check(Set(json.keys) == ["safariProcessIdentifier", "currentProfile", "windows"] && Set(entry.keys) == ["number", "uuid", "profile", "usedLast"],
              "and nothing else: no titles, names or URLs")
    } catch {
        check(false, "saving the list: \(error)")
    }
    try? FileManager.default.removeItem(at: folder)
    check(MinimizedWindowsFile.load(from: url) == nil, "no file: nothing saved")
    check(MinimizedWindowsFile.defaultURL.lastPathComponent == "minimized-windows.json"
          && MinimizedWindowsFile.defaultURL.deletingLastPathComponent() == ProfilesFile.defaultURL.deletingLastPathComponent(),
          "it's beside profiles.json")

    // The same Safari: window numbers still apply.
    let same = MinimizeRules.matched(list, sameSafari: true, windows: [
        window(10, .profile(home), uuid: "U-10", minimized: true),
        window(11, .profile(home), uuid: "U-11"),             // brought back meanwhile
        window(13, .profile(work), uuid: "U-13"),
        // 12 closed meanwhile
    ], current: work)
    check(same.numbers == [10] && same.usedLast(in: home) == 10, "for the same Safari the list still applies; windows that closed or came back drop off")

    // After Safari restarted, window numbers are new; the UUIDs survived.
    let byUUID = MinimizeRules.matched(list, sameSafari: false, windows: [
        window(50, .profile(work), uuid: "U-50"),
        window(51, .profile(home), uuid: "U-10", minimized: true),
        window(52, .profile(home), uuid: "U-11", minimized: true),
        window(53, .profile(home), uuid: "U-99", minimized: true),   // the user's
        window(54, .profile(school), uuid: "U-12"),                  // Safari reopened it open
    ], current: work)
    check(byUUID.numbers == [51, 52], "after a restart the list is matched by UUID, with the new window numbers")
    check(byUUID.usedLast(in: home) == 51, "keeping which window was used last")
    check(!byUUID.contains(53), "a window the user minimized stays theirs")
    check(!byUUID.contains(54), "and one Safari reopened open isn't on the list: the next sweep minimizes it")

    // The UUIDs didn't survive: every minimized window of another profile counts as Side Tabs'.
    let fallback = MinimizeRules.matched(list, sameSafari: false, windows: [
        window(60, .profile(work), uuid: "N-60"),
        window(61, .profile(home), uuid: "N-61", minimized: true),
        window(62, .profile(school), uuid: "N-62", minimized: true),
        window(63, .profile(work), uuid: "N-63", minimized: true),   // the current profile's: the user's
        window(64, .noProfile, uuid: "N-64", minimized: true),       // private
        window(65, .ambiguous, uuid: "N-65", minimized: true),
    ], current: work)
    check(fallback.numbers == [61, 62], "with no UUID surviving, every minimized window of a profile other than the current one counts as Side Tabs'")
    check(fallback.windows.first { $0.number == 62 }?.profile == school, "with its own profile")
    check(MinimizeRules.matched(list, sameSafari: false, windows: [window(61, .profile(home), minimized: true)], current: nil).isEmpty,
          "not before the current profile is known")
    check(MinimizeRules.matched(MinimizedList(), sameSafari: false, windows: [window(61, .profile(home), minimized: true)], current: work).isEmpty,
          "nothing saved: every minimized window is the user's")
}

// MARK: - A minimized-windows.json this build can't read whole (#59)

// One window this build couldn't read used to lose the whole list, and Side Tabs' minimized windows then counted as the
// user's. Now each window is read on its own, and a file read with anything left out, or not at all, is copied aside
// before the first save.
do {
    let folder = FileManager.default.temporaryDirectory.appending(path: "side-tabs-minimize-file-checks-\(UUID().uuidString)")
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
    func good() -> [String: Any] {
        ["safariProcessIdentifier": 123, "currentProfile": home.uuidString,
         "windows": [["number": 1, "profile": work.uuidString, "usedLast": true],
                     ["number": 2, "uuid": "W2", "profile": school.uuidString, "usedLast": false],
                     ["number": 3, "uuid": "W3", "profile": school.uuidString, "usedLast": true]]]
    }

    let goodURL = place(good(), "minimized-windows")
    let fromGood = MinimizedWindowsFile.load(from: goodURL)
    check(fromGood?.windows.map(\.number) == [1, 2, 3] && fromGood?.currentProfile == home, "a good minimized-windows.json loads whole")
    if let fromGood { try? MinimizedWindowsFile.save(fromGood, to: goodURL) }
    check(asides(of: goodURL).isEmpty, "and is never copied aside")

    var file = good()
    var windows = file["windows"] as! [[String: Any]]
    windows[1]["usedLast"] = nil
    file["windows"] = windows
    let badURL = place(file, "minimized-windows")
    let badBytes = try! Data(contentsOf: badURL)
    let fromBad = MinimizedWindowsFile.load(from: badURL)
    check(fromBad?.windows.map(\.number) == [1, 3] && fromBad?.safariProcessIdentifier == 123 && fromBad?.currentProfile == home,
          "one bad window keeps the others, and the rest of the file")
    check(asides(of: badURL).isEmpty, "nothing is copied before a save")
    if let fromBad { try? MinimizedWindowsFile.save(fromBad, to: badURL) }
    check(asides(of: badURL).count == 1 && asides(of: badURL).first.flatMap { try? Data(contentsOf: $0) } == badBytes
          && asides(of: badURL).first?.lastPathComponent.hasPrefix("minimized-windows-\(files) unreadable ") == true,
          "the first save copies the file aside as it was, as minimized-windows unreadable <date>.json")
    if let fromBad { try? MinimizedWindowsFile.save(fromBad, to: badURL) }
    check(asides(of: badURL).count == 1 && MinimizedWindowsFile.load(from: badURL)?.windows.count == 2, "later saves don't copy it again")

    file = good()
    file["currentProfile"] = "not an id"
    let fromBadProfile = MinimizedWindowsFile.load(from: place(file, "minimized-windows"))
    check(fromBadProfile?.windows.count == 3 && fromBadProfile?.currentProfile == nil, "a bad current profile loses only itself")

    let unreadableURL = place(Data("{ \"windows\": [".utf8), "minimized-windows")
    check(MinimizedWindowsFile.load(from: unreadableURL) == nil, "an unparseable file reads as no list")
    try? MinimizedWindowsFile.save(MinimizedWindowsFile(safariProcessIdentifier: nil, currentProfile: nil, windows: []), to: unreadableURL)
    check(asides(of: unreadableURL).first.flatMap { try? Data(contentsOf: $0) } == Data("{ \"windows\": [".utf8),
          "and is copied aside before it's saved over")
    let saved = (try? JSONSerialization.jsonObject(with: Data(contentsOf: unreadableURL))) as? [String: Any] ?? [:]
    check(Set(saved.keys) == ["safariProcessIdentifier", "currentProfile", "windows"], "every key is saved, what isn't known as null")

    let missingURL = folder.appending(path: "missing-minimized-windows.json")
    check(MinimizedWindowsFile.load(from: missingURL) == nil, "no file: no list")
    try? MinimizedWindowsFile.save(MinimizedWindowsFile(safariProcessIdentifier: 1, currentProfile: home, windows: []), to: missingURL)
    check(asides(of: missingURL).isEmpty, "a missing file makes no copy aside")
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
    let full = MinimizedWindowsFile(safariProcessIdentifier: 7, currentProfile: home,
                                    windows: [MinimizedWindow(number: 1, uuid: "U", profile: work, usedLast: true)])
    check(Mirror(reflecting: full).children.count == 3 && filled(full) && roundTrips(full),
          "MinimizedWindowsFile: every property is saved and read (update its CodingKeys, init(from:), encode(to:) and this check for a new one)")
}

// MARK: - A window's UUID

do {
    check(ProfileIdentifiers.windowUUID("SafariWindow?IsSecure=false&UUID=5F7A94A6-9600-4937-A88A-3F3311F82723") == "5F7A94A6-9600-4937-A88A-3F3311F82723",
          "the UUID from a recorded browser window's identifier")
    check(ProfileIdentifiers.windowUUID("SafariWindow?IsSecure=true&UUID=12A760F3-7749-4034-A4A5-81D08A27F7CC") == "12A760F3-7749-4034-A4A5-81D08A27F7CC",
          "whatever IsSecure says")
    check(ProfileIdentifiers.windowUUID("SafariWindow?UUID=AB&IsSecure=false") == "AB", "in any order")
    check(ProfileIdentifiers.windowUUID("SafariWindow") == nil && ProfileIdentifiers.windowUUID("SafariWindow?IsSecure=false&UUID=") == nil,
          "none when there's none")
    check(ProfileIdentifiers.windowUUID("_NS:111") == nil && ProfileIdentifiers.windowUUID(nil) == nil, "and none for Settings")
}

// MARK: - The Dock icon

do {
    let noneOpen = [
        window(1, .profile(home), minimized: true),
        window(2, .profile(work), minimized: true),
        window(3, .noProfile),
    ]
    check(DockIconRule.applies(isOn: true, current: work, windows: noneOpen), "it applies while the current profile has no open window")
    check(DockIconRule.applies(isOn: true, current: work, windows: []), "including when Safari has no window at all")
    check(!DockIconRule.applies(isOn: true, current: work, windows: noneOpen + [window(4, .profile(work), shown: false)]),
          "the current profile's window on another desktop counts as open (#54): the click goes to it")
    check(!DockIconRule.applies(isOn: true, current: work, windows: noneOpen + [window(4, .profile(work))]), "not while it has one")
    check(!DockIconRule.applies(isOn: true, current: work, windows: noneOpen + [window(4, .profile(work), fullScreen: true, shown: true)]),
          "a full-screen window on the desktop shown is open")
    check(!DockIconRule.applies(isOn: true, current: work, windows: noneOpen + [window(4, .profile(work), fullScreen: true, shown: false)]),
          "and so is one in full screen on its own desktop, not shown (#54)")
    check(!DockIconRule.applies(isOn: false, current: work, windows: noneOpen), "never with the setting off")
    check(!DockIconRule.applies(isOn: true, current: nil, windows: noneOpen), "nor before there's a current profile")

    let click = Date()
    let fromDock = DockIconRule.Origin(cameOutOfDock: true)
    check(DockIconRule.broughtByClick(windowProfile: .profile(home), current: work, clickAt: click, windowAt: click.addingTimeInterval(0.4), origin: fromDock),
          "another profile's window coming out of the Dock within a second of the click counts")
    check(DockIconRule.broughtByClick(windowProfile: .profile(home), current: work, clickAt: click, windowAt: click.addingTimeInterval(-0.2), origin: fromDock),
          "and so does one reported just before the click")
    check(!DockIconRule.broughtByClick(windowProfile: .profile(home), current: work, clickAt: click, windowAt: click.addingTimeInterval(1.5), origin: fromDock),
          "not a window that comes later")
    check(!DockIconRule.broughtByClick(windowProfile: .profile(work), current: work, clickAt: click, windowAt: click.addingTimeInterval(0.4), origin: fromDock),
          "only another profile's window: the current profile's own (minimized with ⌘M, say) is what the click should bring")
    check(!DockIconRule.broughtByClick(windowProfile: .noProfile, current: work, clickAt: click, windowAt: click.addingTimeInterval(0.4), origin: fromDock),
          "never a private window")
    check(!DockIconRule.broughtByClick(windowProfile: .unknownName, current: work, clickAt: click, windowAt: click.addingTimeInterval(0.4), origin: fromDock),
          "nor one whose profile can't be told")
    check(!DockIconRule.broughtByClick(windowProfile: .profile(home), current: work, clickAt: nil, windowAt: click, origin: fromDock),
          "nor without a click on the icon: the Window menu, App Exposé or a Dock tile is a change of profile")
}

// MARK: - The Dock icon: when the watcher arms (#54)

do {
    let noneOpen = [window(1, .profile(home), minimized: true), window(2, .profile(work), minimized: true)]
    func decide(held: Bool = false, front: Bool = false, _ windows: [ProfileWindow]?, complete: Bool = true) -> DockIconRule.Decision {
        DockIconRule.decide(isOn: true, current: work, held: held, frontIsCurrentAndShown: front, windows: windows, complete: complete)
    }
    check(decide(noneOpen) == .arm, "a complete, certain read with no open window of the current profile arms it")
    check(decide(front: true, noneOpen) == .disarm,
          "armed, with the front window the current profile's and shown: disarms, judged when the answer is applied, so a stale read can't arm it")
    check(decide(front: true, nil) == .disarm, "and that needs no read")
    check(decide(nil) == .unsure, "with nothing in front that settles it, it takes a read")
    check(decide(held: true, noneOpen) == .disarm, "never armed while something holds Safari back (asleep, the screen locked)")
    // #54 review: Safari hidden is no hold for the rule. A click on the Dock icon is how a hidden Safari comes back.
    check(DockIconRule.holdsThatCount([.safariHidden]).isEmpty, "Safari hidden doesn't keep the watcher off")
    check(decide(held: !DockIconRule.holdsThatCount([.safariHidden]).isEmpty, noneOpen) == .arm, "so with Safari hidden and no open window, it arms")
    check(DockIconRule.holdsThatCount([.screenLocked, .safariHidden]) == [.screenLocked]
          && DockIconRule.holdsThatCount([.asleep, .displaysAsleep, .screenSaver, .sessionInactive]).count == 4,
          "sleep, the displays asleep, the screen locked, the screen saver and the session switched away do")

    // Reads that can't tell don't arm.
    check(decide(noneOpen + [window(3, .noProfile, toolbarIsSettled: false)]) == .unsure,
          "a toolbar not read yet (before its profile button exists, or one that timed out) doesn't arm")
    check(decide(noneOpen + [window(3, .unknownName)]) == .unsure, "nor does a window of a profile the list doesn't have (renamed, say)")
    check(decide(noneOpen + [window(3, .ambiguous)]) == .unsure, "nor one whose profile shares its name")
    check(decide(noneOpen, complete: false) == .unsure, "nor an incomplete read: a window Safari didn't answer for isn't a closed one")
    check(decide(noneOpen + [window(3, .noProfile)]) == .arm, "a private window, its toolbar read for good, says nothing about the current profile")
    check(decide(noneOpen + [window(3, .unknownName, minimized: true)]) == .arm, "nor does a minimized window, whatever its profile")
    check(decide(noneOpen + [window(3, .profile(work)), window(4, .unknownName)], complete: false) == .disarm,
          "an open window of the current profile disarms even in a read that couldn't tell the rest")
    check(DockIconRule.unsureRetries == 5, "a read that couldn't tell is made again, up to 5 times")

    // The current profile's window on another desktop, or in full screen, doesn't arm it.
    check(decide(noneOpen + [window(4, .profile(work), shown: false)]) == .disarm, "the current profile's window on another desktop: doesn't arm")
    check(decide(noneOpen + [window(4, .profile(work), fullScreen: true, shown: false)]) == .disarm, "nor in full screen")

    // After a Dock click, only a window that came out of the Dock, or that Safari created on the click, is its doing.
    let click = Date()
    let at = click.addingTimeInterval(0.3)
    check(!DockIconRule.broughtByClick(windowProfile: .profile(home), current: work, clickAt: click, windowAt: at, origin: DockIconRule.Origin()),
          "a desktop switch after a Dock click (macOS took the user to another profile's window there): not the click's doing")
    check(DockIconRule.broughtByClick(windowProfile: .profile(home), current: work, clickAt: click, windowAt: at,
                                      origin: DockIconRule.Origin(createdAt: click.addingTimeInterval(0.1))),
          "a window Safari created on the click is")
    check(!DockIconRule.broughtByClick(windowProfile: .profile(home), current: work, clickAt: click, windowAt: at,
                                       origin: DockIconRule.Origin(createdAt: click.addingTimeInterval(-5))),
          "one created well before the click isn't")
    check(DockIconRule.mayStillLearnOrigin(DockIconRule.Origin(), clickAt: click, now: at),
          "Safari's word that it created the window can come after it's in front: waited for until a second after the click")
    check(!DockIconRule.mayStillLearnOrigin(DockIconRule.Origin(), clickAt: click, now: click.addingTimeInterval(DockIconRule.clickWindow)),
          "and no longer")
    check(!DockIconRule.mayStillLearnOrigin(DockIconRule.Origin(cameOutOfDock: true), clickAt: click, now: at), "nothing to wait for once it's known")

    // An older read never overrides a newer one: a switch from a full-screen window, whose sweep read the new window
    // before its profile button existed, and the check 0.1 s later that found it.
    var reads = NewestRead()
    let sweep = reads.take()
    let check1 = reads.take()
    check(reads.accepts(check1), "the newer check's answer is applied")
    check(!reads.accepts(sweep), "the sweep's older read, coming in after it, isn't")
    let disarm = reads.take()
    let check2 = reads.take()
    check(reads.accepts(check2) && !reads.accepts(disarm), "whatever order they come in, only answers newer than the last applied go")
}

// MARK: - The Dock icon's blank window

do {
    func tab(_ url: String?, loading: Bool = false, id: Int = 1) -> BrowserTab {
        BrowserTab(id: id, windowId: 9, index: id - 1, title: nil, url: url, active: id == 1, pinned: false, audible: false,
                   muted: false, loading: loading, favIconUrl: nil)
    }
    func reported(_ tabs: [BrowserTab]) -> BrowserWindow {
        BrowserWindow(id: 9, focused: true, incognito: false, tabs: tabs)
    }
    let click = Date()
    let soon = click.addingTimeInterval(0.4)
    func verdict(_ tabs: [BrowserTab]?, onList: Bool = false, createdAt: Date? = soon) -> DockIconBlankWindow.Verdict {
        DockIconBlankWindow.verdict(onList: onList, createdAt: createdAt, clickAt: click, newWindows: tabs.map { [reported($0)] })
    }

    check(verdict([tab(nil)]) == .close, "one tab on Safari's Start Page, nothing loaded: Safari's new window is closed")
    check(verdict([tab("")]) == .close && verdict([tab("favorites://")]) == .close && verdict([tab("about:blank")]) == .close,
          "however the copy reports the blank page's address")
    check(verdict([tab("https://example.com/")]) == .keep(.notBlank), "a page loaded in it: minimized as before")
    check(verdict([tab(nil), tab(nil, id: 2)]) == .keep(.severalTabs), "two tabs: minimized")
    check(verdict([tab(nil, loading: true)]) == .keep(.loading), "a page loading: minimized")
    check(verdict(nil) == .keep(.noReport), "no live copy to report it: minimized")
    check(DockIconBlankWindow.verdict(onList: false, createdAt: soon, clickAt: click, newWindows: []) == .keep(.noReport),
          "no report of it from its copy yet: minimized (once the short wait is over)")
    check(verdict([]) == .keep(.noReport), "reported before its tab was: not reported yet")
    check(DockIconBlankWindow.verdict(onList: false, createdAt: soon, clickAt: click, newWindows: [reported([tab(nil)]), reported([tab(nil)])]) == .keep(.unclear),
          "two new windows in its copy: which one it is can't be told, so minimized")
    check(verdict([tab(nil)], onList: true) == .keep(.onList), "a window on the list is never closed, blank or not")
    check(verdict([tab(nil)], createdAt: nil) == .keep(.notNew),
          "a window that wasn't created on the click (macOS brought back a minimized one) is never closed")
    check(verdict([tab(nil)], createdAt: click.addingTimeInterval(DockIconBlankWindow.appearedWithin + 0.5)) == .keep(.notNew),
          "nor one that appeared long after the click")
    check(verdict([tab(nil)], createdAt: click.addingTimeInterval(-0.2)) == .close, "one that appeared just before a click reported late counts")
    check(verdict([tab(nil)], createdAt: click.addingTimeInterval(-2)) == .keep(.notNew), "one from well before the click doesn't")
    check(DockIconBlankWindow.isUntouched(reported([tab(nil)])) && !DockIconBlankWindow.isUntouched(reported([tab("https://example.com/")])),
          "untouched: one blank tab")

    // While Side Tabs decides, sweeps leave that window alone.
    let windows = [ProfileWindow(number: 1, profile: .profile(work)), ProfileWindow(number: 2, profile: .profile(home)), ProfileWindow(number: 3, profile: .profile(school))]
    let spared = MinimizeRules.plan(current: work, left: nil, front: 1, windows: windows, list: MinimizedList(), spare: [3])
    check(spared.minimize == [2], "a sweep spares the window the Dock icon brought out while its fate is decided")
}

// MARK: - Sets that don't wait for the animation (#51, #53)

do {
    let now = Date()
    let just = now.addingTimeInterval(-0.1)
    let long = now.addingTimeInterval(-MinimizeRules.animationAllowance - 0.1)

    // The in-flight list: a window counts as it will be once its animation is over, for sweeps and switches alike.
    let inFlight = [
        1: WindowInFlight(minimized: true, at: just),     // on its way into the Dock: Safari still says open
        2: WindowInFlight(minimized: false, at: just),    // on its way out: Safari still says minimized
        3: WindowInFlight(minimized: true, at: long),     // long landed: what Safari says goes
    ]
    check(MinimizeRules.settledMinimized(1, reported: false, inFlight: inFlight, now: now), "a window just minimized counts as minimized while Safari still reports it open")
    check(!MinimizeRules.settledMinimized(2, reported: true, inFlight: inFlight, now: now), "a window just brought back counts as open while Safari still reports it minimized")
    check(!MinimizeRules.settledMinimized(3, reported: false, inFlight: inFlight, now: now), "once the allowance is over, Safari's report goes")
    check(!MinimizeRules.settledMinimized(4, reported: false, inFlight: inFlight, now: now) && MinimizeRules.settledMinimized(4, reported: true, inFlight: inFlight, now: now),
          "a window not in flight is as Safari reports it")
    check(MinimizeRules.isMinimizing(1, inFlight: inFlight, now: now) && !MinimizeRules.isMinimizing(2, inFlight: inFlight, now: now)
          && !MinimizeRules.isMinimizing(3, inFlight: inFlight, now: now), "only a minimize sent within the allowance is still on its way")

    // `settled` with windows in flight: a sweep plans from it, so the window on its way into the Dock isn't
    // minimized again, and the one on its way out isn't brought back twice.
    var list = MinimizedList()
    list.add(1, uuid: nil, profile: home, usedLast: true)
    list.add(2, uuid: nil, profile: work, usedLast: true)
    let reported = [window(5, .profile(work)), window(1, .profile(home)), window(2, .profile(work), minimized: true)]
    let settled = MinimizeRules.settled(reported, inFlight: inFlight, now: now)
    let plan = MinimizeRules.plan(current: work, left: home, front: 5, windows: settled, list: list)
    check(plan.minimize.isEmpty, "a window on its way into the Dock isn't minimized a second time")
    check(plan.restore.isEmpty, "nor is one on its way out brought back a second time")

    // A switch reads Safari's windows the same way: a target on its way into the Dock counts as minimized, so the
    // switch brings it back rather than taking it for open.
    let facts = reported.map {
        WindowFacts(number: $0.number, profile: $0.profile, isMinimized: MinimizeRules.settledMinimized($0.number, reported: $0.isMinimized, inFlight: inFlight, now: now))
    }
    check(facts.first { $0.number == 1 }?.isMinimized == true, "a switch sees the window on its way into the Dock as minimized")
    check(ProfileRules.switchTarget(for: home, among: facts, usedLast: list.usedLast(in: home), listed: list.numbers)?.number == 1,
          "and brings it forward as the window used last")

    // A late minimize stays on the list: Safari may report it open until its minimize lands (#53).
    let late = MinimizeRules.reconciled(list, with: reported, inFlight: inFlight, now: now)
    check(late.list.contains(1), "a window minimized a moment ago that reads as open stays on the list")
    check(late.lookAgain == [1], "and is looked at again once the allowance is over")
    let landedLate = MinimizeRules.reconciled(list, with: reported, inFlight: inFlight, now: now.addingTimeInterval(MinimizeRules.animationAllowance))
    check(!landedLate.list.contains(1) && landedLate.lookAgain.isEmpty,
          "after the allowance, a window that still reads as open comes off: Safari didn't minimize it, and the next change tries again")
    check(MinimizeRules.restoreLook(1, minimizedNow: false, inFlight: inFlight, now: now) == .sendKeepingListed,
          "a restore's look that finds a window minimized a moment ago open doesn't take it for brought back: the un-minimize goes out, and it stays listed")
    check(MinimizeRules.restoreLook(3, minimizedNow: false, inFlight: inFlight, now: now) == .alreadyBack,
          "one minimized long ago that reads open was brought back by the user")

    // #53 review, case (b): A→B→A within a second. A2's restore must go out at once, not wait for the minimize to land
    // and come back a second later.
    // The switch's target, A1 (11), is already off the list; A2 (12) is on it, its minimize still on its way.
    var aList = MinimizedList()
    aList.add(12, uuid: nil, profile: home, usedLast: false)
    let backToA = [11: WindowInFlight(minimized: true, at: now.addingTimeInterval(-0.3)), 12: WindowInFlight(minimized: true, at: now.addingTimeInterval(-0.3))]
    let readA = [window(11, .profile(home)), window(12, .profile(home)), window(20, .profile(work))]
    let planA = MinimizeRules.plan(current: home, left: work, front: 11, windows: MinimizeRules.settled(readA, inFlight: backToA, now: now), list: aList)
    check(planA.restore == [12], "back to A at once: the plan brings back A2, which counts as minimized in flight")
    check(MinimizeRules.restoreLook(12, minimizedNow: false, inFlight: backToA, now: now) == .sendKeepingListed,
          "and its restore sends the un-minimize at once, though Safari still reports it open")
    // Case (a), the setting turned off a moment after a sweep minimized W (12): restoreAll plans from the settled
    // windows, where W counts as minimized, its look sends the un-minimize, and W stays listed until a read shows it open.
    let offSettled = MinimizeRules.settled(readA, inFlight: backToA, now: now)
    check(MinimizeRules.restoreAll(aList, windows: offSettled) == [12], "turning the setting off right after a minimize brings that window back")
    check(!MinimizeRules.restoreAll(aList, windows: readA).contains(12), "which Safari's report alone, still saying open, would miss")
    // With the setting off, nothing would read it open (looks again and Safari's deminiaturized notices need the setting
    // on, and turning it on clears the list), so after the turn-off the list is cleared, W too, until #53's retries
    // after a turn-off exist. While the setting is still on, a restore that times out keeps it listed (above).
    check(MinimizeRules.restoreLook(4, minimizedNow: false, inFlight: inFlight, now: now) == .alreadyBack, "one not in flight that reads open was brought back by the user")
    check(MinimizeRules.restoreLook(4, minimizedNow: true, inFlight: inFlight, now: now) == .send, "a minimized one is brought back")
    check(MinimizeRules.restoreLook(1, minimizedNow: nil, inFlight: inFlight, now: now) == .send,
          "when Safari doesn't answer the look in time, the un-minimize goes out anyway")

    // An un-minimize that timed out stays on the list until a read shows the window open.
    let unanswered = MinimizeRules.reconciled(list, with: reported, inFlight: inFlight, now: now)
    check(unanswered.list.contains(2), "a window whose un-minimize timed out, still reported minimized, stays on the list")
    let opened = MinimizeRules.reconciled(list, with: [window(5, .profile(work)), window(1, .profile(home), minimized: true), window(2, .profile(work))],
                                          inFlight: inFlight, now: now)
    check(!opened.list.contains(2) && opened.list.contains(1), "it comes off once a read shows it open")
    check(MinimizeRules.reconciled(list, with: [window(5, .profile(work))], inFlight: inFlight, now: now).list.isEmpty, "a window that closed comes off, in flight or not")

    // No read of every window for the Dock icon rule while the docked window is an open window of the current profile.
    check(DockIconRule.frontRulesOut(current: work, frontProfile: work, frontShown: true), "the current profile's window docked and shown: no read")
    check(!DockIconRule.frontRulesOut(current: work, frontProfile: home, frontShown: true), "another profile's window docked: read")
    check(!DockIconRule.frontRulesOut(current: work, frontProfile: nil, frontShown: true), "a private window, or one whose profile isn't known yet, docked: read")
    check(!DockIconRule.frontRulesOut(current: work, frontProfile: work, frontShown: false), "the current profile's window on a desktop not shown: read")
    check(!DockIconRule.frontRulesOut(current: nil, frontProfile: work, frontShown: true), "no current profile: read")
}

// MARK: - The user's click wins (#55)

do {
    let now = Date()
    // A switch from A to B: the tracker still docks to A1 when the switch's sweep is asked for, and its steps start
    // before it has followed Safari to B1.
    let a1 = 1, a2 = 2, b1 = 3
    let windows = [window(b1, .profile(work)), window(a1, .profile(home)), window(a2, .profile(home))]
    let atRequest = PublishedFront(number: a1, profile: home, resolved: true)
    check(MinimizeRules.freshFront(atRequest, dockedAtRequest: a1) == nil, "the window docked when the sweep was asked for isn't a fresh front: it's the one being left")
    check(!MinimizeRules.isSpared(a1, front: MinimizeRules.freshFront(atRequest, dockedAtRequest: a1)), "so the switch's sweep still minimizes it")
    check(!MinimizeRules.frontStopsSweep(current: work, front: MinimizeRules.freshFront(atRequest, dockedAtRequest: a1), windows: windows),
          "and it doesn't stop the switch's sweep")
    let afterSwitch = MinimizeRules.plan(current: work, left: home, front: b1, windows: windows, list: MinimizedList())
    check(afterSwitch.minimize == [a1, a2], "a sweep after a switch has the switch's target as its front window, and minimizes the window left")

    // The tracker follows Safari to B1: same profile, nothing stops.
    let followed = MinimizeRules.freshFront(PublishedFront(number: b1, profile: work, resolved: true), dockedAtRequest: a1)
    check(followed?.number == b1 && !MinimizeRules.frontStopsSweep(current: work, front: followed, windows: windows),
          "the switch's own window in front doesn't stop its sweep")

    // The user clicks A2 while A1 shrinks.
    let clicked = MinimizeRules.freshFront(PublishedFront(number: a2, profile: home, resolved: true), dockedAtRequest: a1)
    check(MinimizeRules.isSpared(a2, front: clicked), "a step skips the window the tracker now docks to")
    check(MinimizeRules.frontStopsSweep(current: work, front: clicked, windows: windows), "and the sweep stops: the window in front is another profile's")
    let unread = MinimizeRules.freshFront(PublishedFront(number: a2, profile: nil, resolved: false), dockedAtRequest: a1)
    check(MinimizeRules.frontStopsSweep(current: work, front: unread, windows: windows), "before its profile is read, the sweep's own read tells")
    let privateFront = MinimizeRules.freshFront(PublishedFront(number: 9, profile: nil, resolved: true), dockedAtRequest: a1)
    check(!MinimizeRules.frontStopsSweep(current: work, front: privateFront, windows: windows), "a private window in front doesn't stop it")
    check(!MinimizeRules.frontStopsSweep(current: work, front: nil, windows: windows), "nor does nothing new in front")

    // That change of profile, to A with A2 in front: A1, minimized a moment ago, comes back, and B1 goes.
    var list = MinimizedList()
    list.add(a1, uuid: nil, profile: home, usedLast: true)
    let inFlight = [a1: WindowInFlight(minimized: true, at: now.addingTimeInterval(-0.2))]
    let settled = MinimizeRules.settled([window(a2, .profile(home)), window(a1, .profile(home)), window(b1, .profile(work))], inFlight: inFlight, now: now)
    let back = MinimizeRules.plan(current: home, left: work, front: a2, windows: settled, list: list)
    check(back.restore == [a1] && back.minimize == [b1], "A1 comes back and B1 goes, without flipping between profiles")

    // The clicked window landed in the Dock all the same: the change of profile brings it back.
    var clickedList = MinimizedList()
    clickedList.add(a2, uuid: nil, profile: home, usedLast: false)
    clickedList.add(a1, uuid: nil, profile: home, usedLast: true)
    let landed = [window(a2, .profile(home), minimized: true), window(a1, .profile(home), minimized: true), window(b1, .profile(work))]
    let wins = MinimizeRules.plan(current: home, left: work, front: a2, windows: landed, list: clickedList)
    check(wins.restore == [a1, a2], "the plan restores the front window when it's the current profile's, listed and minimized, last so it's on top")
    check(!MinimizeRules.plan(current: home, left: work, front: a2, windows: landed, list: MinimizedList()).restore.contains(a2),
          "but not a front window the user minimized themselves")
    let switchTarget = MinimizeRules.settled(landed, inFlight: [a2: WindowInFlight(minimized: false, at: now.addingTimeInterval(-0.1))], now: now)
    check(!MinimizeRules.plan(current: home, left: work, front: a2, windows: switchTarget, list: clickedList).restore.contains(a2),
          "nor a switch's target whose un-minimize is in flight: it isn't brought back twice")

    // raiseFront: only over a window this sweep brought back.
    check(MinimizeRules.raisesFront(a2, main: a1, restored: [a1]), "the front window is raised over a window the sweep brought back")
    check(!MinimizeRules.raisesFront(a2, main: b1, restored: [a1]), "never over a window the user clicked meanwhile")
    check(!MinimizeRules.raisesFront(a2, main: a2, restored: [a1]) && !MinimizeRules.raisesFront(a2, main: nil, restored: [a1]),
          "nor when it's in front already, or Safari doesn't say")

    // windowAppeared: a window on the list or in flight didn't open behind; Safari posts window-created for minimizes.
    check(!MinimizeRules.mayHaveOpenedBehind(a1, list: list, inFlight: [:], now: now), "a window on the list didn't open behind")
    check(!MinimizeRules.mayHaveOpenedBehind(b1, list: MinimizedList(), inFlight: [b1: WindowInFlight(minimized: true, at: now.addingTimeInterval(-0.3))], now: now),
          "nor one in flight")
    check(MinimizeRules.mayHaveOpenedBehind(7, list: list, inFlight: inFlight, now: now), "a new window may have")

    // A switch's wait for its window (#55).
    check(ProfileRules.switchWait(main: b1, target: b1, dockedAtClick: a1, raisedAgain: false) == .landed, "the target main: done")
    check(ProfileRules.switchWait(main: a1, target: b1, dockedAtClick: a1, raisedAgain: false) == .raiseAgain,
          "the window docked at the click back in front: the target is raised over it once more, right away")
    check(ProfileRules.switchWait(main: a1, target: b1, dockedAtClick: a1, raisedAgain: true) == .wait, "only once")
    check(ProfileRules.switchWait(main: a2, target: b1, dockedAtClick: a1, raisedAgain: false) == .lost,
          "any other window in front is the user's click, which wins: the switch counts as not done")
}

// MARK: - The Dock icon's blank window, right before the close (#56)

do {
    // A blank report that has gone stale: the copy said untouched, but the user has picked the window since.
    check(DockIconBlankWindow.beforeClose(candidate: 7, front: 7, currentAtSwitch: work, currentNow: work) == .leaveOpen,
          "a stale blank report, with the window now in front: no close, and it stays open")
    check(DockIconBlankWindow.beforeClose(candidate: 7, front: 3, currentAtSwitch: work, currentNow: home) == .minimize,
          "the current profile changed since the switch: no close, and it's minimized as in a normal change of profile")
    check(DockIconBlankWindow.beforeClose(candidate: 7, front: 7, currentAtSwitch: work, currentNow: home) == .leaveOpen,
          "but never minimized while it's the window in front")
    check(DockIconBlankWindow.beforeClose(candidate: 7, front: 3, currentAtSwitch: work, currentNow: work) == .look, "otherwise the look decides")

    typealias Look = DockIconBlankWindow.Look
    let blank = Look(tabCount: 1, addressFieldIsEmpty: true)
    check(DockIconBlankWindow.lookKeeps(blank, copyTabCount: 1) == nil, "an open window behind, one tab, an empty address field: closed")
    check(DockIconBlankWindow.lookKeeps(nil, copyTabCount: 1) == .noAnswer, "Safari doesn't answer: minimized")
    check(DockIconBlankWindow.lookKeeps(Look(isMain: true, tabCount: 1, addressFieldIsEmpty: true), copyTabCount: 1) == .front,
          "Safari's main window: minimized, never closed")
    check(DockIconBlankWindow.lookKeeps(Look(isFocused: true, tabCount: 1, addressFieldIsEmpty: true), copyTabCount: 1) == .front, "nor its focused one")
    check(DockIconBlankWindow.lookKeeps(Look(tabCount: 0, addressFieldIsEmpty: true), copyTabCount: 1) == .noTabButtons,
          "a tab bar found with no tab buttons read: minimized, when in doubt")
    check(DockIconBlankWindow.lookKeeps(Look(tabCount: 2, addressFieldIsEmpty: true), copyTabCount: 1) == .severalTabs,
          "two tabs in its tab bar, whatever the copy reported: minimized")
    check(DockIconBlankWindow.lookKeeps(Look(tabCount: nil, addressFieldIsEmpty: true), copyTabCount: 1) == nil,
          "no tab bar (the separate tab layout hides it for a lone tab) counts as one tab when the copy agrees")
    check(DockIconBlankWindow.lookKeeps(Look(tabCount: nil, addressFieldIsEmpty: true), copyTabCount: 2) == .tabsUnclear
          && DockIconBlankWindow.lookKeeps(Look(tabCount: nil, addressFieldIsEmpty: true), copyTabCount: nil) == .tabsUnclear,
          "and only then")
    check(DockIconBlankWindow.lookKeeps(Look(tabCount: 1, addressFieldIsEmpty: false), copyTabCount: 1) == .addressField,
          "text in the address field, typed and not submitted, is something in the window: minimized")
    check(DockIconBlankWindow.lookKeeps(Look(tabCount: 1, addressFieldIsEmpty: nil), copyTabCount: 1) == .addressField,
          "an address field not found, or whose value Safari didn't give: minimized")
    check(DockIconBlankWindow.lookKeeps(Look(isMinimized: true, tabCount: 1, addressFieldIsEmpty: true), copyTabCount: 1) == .notOpen
          && DockIconBlankWindow.lookKeeps(Look(isFullScreen: true, tabCount: 1, addressFieldIsEmpty: true), copyTabCount: 1) == .notOpen,
          "a window minimized or in full screen meanwhile isn't closed")
}

// MARK: - Review of #51–#56

do {
    // #55 review: a click back on the window being left. A switch A→B, the tracker follows to B1, then the user clicks
    // A1 again while the sweep runs.
    let a1 = 1, b1 = 3
    let windows = [window(b1, .profile(work)), window(a1, .profile(home))]
    let back = PublishedFront(number: a1, profile: home, resolved: true)
    let fresh = MinimizeRules.freshFront(back, dockedAtRequest: a1, sweepFront: b1, dockedSince: docked([b1, a1]))
    check(fresh?.number == a1, "the window being left, docked to again after the switch's target, is fresh")
    check(MinimizeRules.isSpared(a1, front: fresh) && MinimizeRules.frontStopsSweep(current: work, front: fresh, windows: windows),
          "so the sweep spares it and stops")
    check(MinimizeRules.freshFront(back, dockedAtRequest: a1, sweepFront: b1, dockedSince: docked([])) == nil,
          "while the tracker still docks to it from before the switch, it's the window being left")
    check(MinimizeRules.freshFront(back, dockedAtRequest: a1, sweepFront: b1, dockedSince: docked([nil, a1])) == nil,
          "nor does a moment with no window docked make it fresh: only the target in between does")
    check(MinimizeRules.cameBack(to: a1, after: b1, dockedSince: docked([b1, a1])) && !MinimizeRules.cameBack(to: a1, after: b1, dockedSince: docked([a1, b1])),
          "switchFinished uses the same test: back to A1 after B1, the user's click wins")
    // The Dock icon's flow: the user clicks the window macOS brought out after the new window came to the front.
    let brought = 7, new = 8
    check(MinimizeRules.freshFront(PublishedFront(number: brought, profile: home, resolved: true), dockedAtRequest: brought, sweepFront: new,
                                   dockedSince: docked([new, brought]))?.number == brought,
          "the window macOS brought out, clicked after the Dock icon's new window, is fresh too")

    // #53 review: an un-minimize kept on the list until Safari says the window came out.
    var list = MinimizedList()
    list.add(5, uuid: nil, profile: home, usedLast: false)
    list.add(6, uuid: nil, profile: home, usedLast: false)
    check(!MinimizeRules.cameOutOfDock(5, list: list, awaitingOpen: [5]).contains(5),
          "a window whose un-minimize Safari didn't confirm comes off the list when Safari says it came out of the Dock, so a ⌘M after is the user's")
    check(MinimizeRules.cameOutOfDock(6, list: list, awaitingOpen: [5]).contains(6), "one not waiting for that stays")
    var budget = LookAgainBudget()
    var looks = 0
    for _ in 0..<5 {
        if budget.spend(5) { looks += 1 }
        budget.newRound()
    }
    check(looks == 3, "a window is looked at again up to three times, and no more: a set Safari never carries out isn't asked about every second for good")
    check(budget.spend(6), "each window has its own count")
    budget.reset(5)
    check(budget.spend(5), "which starts over once the window settles")

    // Counted once per look-again round: A→B→A asks for A2 in reconcile and in its restore step (#53 review).
    var rounds = LookAgainBudget()
    check(rounds.spend(9) && rounds.spend(9), "asked twice in one round")
    rounds.newRound()
    check(rounds.spend(9), "a second round")
    rounds.newRound()
    check(rounds.spend(9), "a third round: so asking twice in the first counted once")
    rounds.newRound()
    check(!rounds.spend(9), "and the fourth is past the budget")

    // #55 review: the switch's raise-again and freshness agree. B1 raised, the tracker docks B1, the click's own
    // activation puts A1 in front, the switch raises B1 again and lands: a return to A1 docked before it landed, or
    // tracked a moment after, is that bounce, not the user's.
    let landed = Date()
    let until = MinimizeRules.bounceUntil(raisedAgain: true, landedAt: landed)
    check(until == landed.addingTimeInterval(MinimizeRules.trackerLag), "a switch that raised again ignores returns until a moment after it landed")
    check(MinimizeRules.bounceUntil(raisedAgain: false, landedAt: landed) == nil,
          "one that didn't (a new window opened for the Dock icon, say) ignores nothing")
    let bounce = [DockedWindow(b1, at: landed.addingTimeInterval(-0.3)), DockedWindow(a1, at: landed.addingTimeInterval(-0.1))]
    check(!MinimizeRules.cameBack(to: a1, after: b1, dockedSince: bounce, ignoringUntil: until),
          "the bounce before landing isn't the user's: switchFinished keeps the switch, and the sweep doesn't stop")
    check(MinimizeRules.freshFront(back, dockedAtRequest: a1, sweepFront: b1, dockedSince: bounce, ignoringUntil: until) == nil,
          "the sweep, given the same time from .raised, reads it the same way")
    let lagged = [DockedWindow(b1, at: landed.addingTimeInterval(-0.3)), DockedWindow(a1, at: landed.addingTimeInterval(0.2))]
    check(!MinimizeRules.cameBack(to: a1, after: b1, dockedSince: lagged, ignoringUntil: until), "nor a bounce the tracker reports a little late")
    // [B1, A1 (user)]: the bounce cleared before the tracker read, and the user went back to A1 later.
    let user = [DockedWindow(b1, at: landed.addingTimeInterval(0.1)), DockedWindow(a1, at: landed.addingTimeInterval(1))]
    check(MinimizeRules.cameBack(to: a1, after: b1, dockedSince: user, ignoringUntil: until),
          "a return to A1 after the switch landed is the user's, even if the bounce was never tracked")
    check(MinimizeRules.freshFront(back, dockedAtRequest: a1, sweepFront: b1, dockedSince: user, ignoringUntil: until)?.number == a1,
          "and stops the sweep")
    check(MinimizeRules.cameBack(to: a1, after: b1, dockedSince: bounce + [DockedWindow(b1, at: landed), DockedWindow(a1, at: landed.addingTimeInterval(2))],
                                 ignoringUntil: until),
          "a return after the bounce and the target again is the user's")
    check(ProfileRules.switchWait(main: a1, target: b1, dockedAtClick: a1, raisedAgain: false) == .raiseAgain,
          "the switch raises again over that bounce, which is what sets the time")

    // #56 review: a sweep runs after a switch whose sweep spared the Dock icon's window once that window no longer waits
    // for its verdict, whatever reason waited: `deferred` keeps the first reason, so a Dock icon sweep may have been
    // folded into a look again or a window opened behind.
    for reason: MinimizeReason? in [.dockIcon, .lookAgain, .openedBehind, .change, nil] {
        check(!MinimizeRules.switchCovers(deferred: reason, switchSpared: [7], candidate: nil),
              "the Dock icon's window, spared and no longer waiting: a sweep follows the switch (waiting: \(reason?.rawValue ?? "nothing"))")
    }
    check(MinimizeRules.switchCovers(deferred: .lookAgain, switchSpared: [7], candidate: 7),
          "while it still waits for its verdict, the switch's sweep covers what waited; its verdict sweeps itself")
    check(MinimizeRules.switchCovers(deferred: .dockIcon, switchSpared: [], candidate: nil) && MinimizeRules.switchCovers(deferred: .change, switchSpared: [], candidate: nil),
          "a switch that spared nothing covers what waited")
    check(MinimizeRules.switchCovers(deferred: .lookAgain, switchSpared: [7], candidate: 9) == false,
          "nor when another window waits now")
    check(DockIconBlankWindow.beforeClose(candidate: 7, front: 7, currentAtSwitch: work, currentNow: work, switchInFlight: true) == .minimize,
          "while a switch is on its way, the window in front says nothing: the Dock icon's window is minimized, not left open")

    // #53 review, the other way: B→A→B within one animation. A2's un-minimize is in flight; B's sweep minimizes it
    // all the same, though Safari still reports it minimized.
    let now = Date()
    let restoring = [12: WindowInFlight(minimized: false, at: now.addingTimeInterval(-0.2))]
    check(MinimizeRules.minimizeLook(12, minimizedNow: true, fullScreen: false, main: false, inFlight: restoring, now: now) == .send,
          "a window brought back a moment ago that still reads minimized is minimized again, and listed")
    check(MinimizeRules.minimizeLook(12, minimizedNow: true, fullScreen: false, main: false, inFlight: [:], now: now) == .already,
          "one minimized with nothing in flight is minimized already")
    check(MinimizeRules.minimizeLook(12, minimizedNow: false, fullScreen: true, main: false, inFlight: restoring, now: now) == .already,
          "a full-screen window is never minimized")
    check(MinimizeRules.minimizeLook(12, minimizedNow: false, fullScreen: false, main: true, inFlight: [:], now: now) == .spared,
          "Safari's main window is spared")
    check(MinimizeRules.stepDecision(minimizing: true, number: 12, look: nil, isFront: false, unansweredLooks: 0, inFlight: [:], now: now) == .lookAgain,
          "when Safari doesn't answer the look, nothing goes out on the sweep's old read: it looks again (the 1.4.2 live test)")
    check(MinimizeRules.isRestoring(12, inFlight: restoring, now: now)
          && !MinimizeRules.isRestoring(12, inFlight: restoring, now: now.addingTimeInterval(MinimizeRules.animationAllowance)),
          "only within the allowance")
}

// MARK: - The Dock icon rule's tokens and holds (#54 review)

do {
    // Tokens are taken when reads run, on the queue: a check's read queued before a sweep runs first and takes the
    // older token, so the sweep's outcome wins over it whatever order the answers arrive in. With ReadTokens, as the app
    // does: each read takes its token in its own work item on a serial queue, the check's queued (and asked for) first.
    let tokens = ReadTokens()
    let queue = DispatchQueue(label: "minimize-checks.reads")
    let askedForSweep = tokens.take()   // a decision on the main thread meanwhile, older than both reads
    var checkRead = 0, sweepRead = 0
    queue.async { checkRead = tokens.take() }
    queue.async { sweepRead = tokens.take() }
    queue.sync {}
    check(checkRead > askedForSweep && sweepRead > checkRead, "tokens follow the order the reads started in, not when they were asked for")
    check(tokens.accepts(sweepRead), "the sweep's answer, from the read that ran later, is applied")
    check(!tokens.accepts(checkRead), "the check's, arriving after it, isn't")
    check(!tokens.accepts(askedForSweep), "nor anything taken before either read started")
    var reads = NewestRead()
    let first = reads.take()
    let second = reads.take()
    check(reads.accepts(second) && !reads.accepts(first), "NewestRead itself: the later token wins")
    // The same token twice: two reads that both started after it was taken; the later answer goes last.
    var same = NewestRead()
    let token = same.take()
    check(same.accepts(token) && same.accepts(token), "an equal token is accepted")
    let disarm = same.take()
    check(same.accepts(disarm) && !same.accepts(token), "but nothing older than the last applied")

    // The hold gate: only a change of the holds the rule uses takes a look, and it's seeded by every decision.
    var gate = HoldGate()
    check(!gate.changed(to: [.safariHidden]), "Safari hidden or shown (another app's hide, unhide or quit) takes no look")
    check(gate.changed(to: [.screenLocked]), "the screen locking does")
    check(!gate.changed(to: [.screenLocked, .safariHidden]), "and Safari hidden on top of it doesn't")
    check(gate.changed(to: []), "the screen unlocking does")
    var relaunched = HoldGate()
    relaunched.decided(with: [.screenLocked])
    check(relaunched.changed(to: []), "Side Tabs started while the screen was locked: the rule decided with the lock, so unlocking takes a look")
    var unseeded = HoldGate()
    check(!unseeded.changed(to: []), "which an unseeded gate would miss")

    // Applying a decision seeds the gate, and only once it's accepted (#54 review).
    let ruleTokens = ReadTokens()
    var seeded = HoldGate()
    let old = ruleTokens.take()
    let newer = ruleTokens.take()
    check(DockIconRule.apply(.disarm, holds: [.screenLocked], token: newer, tokens: ruleTokens, gate: &seeded) == .disarm,
          "a decision newer than any applied is applied")
    check(seeded.changed(to: []), "and seeds the gate with its holds: the screen unlocking then takes a look")
    var notSeeded = HoldGate()
    check(DockIconRule.apply(.arm, holds: [.screenLocked], token: old, tokens: ruleTokens, gate: &notSeeded) == nil,
          "an older decision isn't applied")
    check(!notSeeded.changed(to: []), "and doesn't seed the gate")
}

// MARK: - One set at a time (#51, after the 1.4.2 live test)

do {
    let now = Date()
    typealias Look = MinimizeRules.WindowLook
    func step(_ minimizing: Bool, _ look: Look?, front: Bool = false, unanswered: Int = 0, inFlight: [Int: WindowInFlight] = [:]) -> MinimizeRules.StepDecision {
        MinimizeRules.stepDecision(minimizing: minimizing, number: 5, look: look, isFront: front, unansweredLooks: unanswered, inFlight: inFlight, now: now)
    }
    // A step's look: no answer is not a yes.
    check(step(true, nil) == .lookAgain, "a minimize whose look Safari doesn't answer looks again, and sends nothing")
    check(step(false, nil) == .lookAgain, "so does a bring-back: a set now would only stack behind the animation playing")
    check(step(true, nil, unanswered: StepTiming.unansweredLooks - 1) == .skip(.noAnswer), "after enough unanswered looks the step is left for the next change")
    check(step(true, Look(minimized: false)) == .send(keepListed: false), "an open window, not main and not in front, is minimized")
    check(step(true, Look(minimized: false, main: true)) == .skip(.spared), "Safari's main window is spared: the user clicked it")
    check(step(true, Look(minimized: false), front: true) == .skip(.spared) && step(true, nil, front: true) == .skip(.spared),
          "and so is the window in front, with no look needed")
    check(step(true, Look(minimized: true)) == .skip(.already) && step(true, Look(minimized: false, fullScreen: true)) == .skip(.already),
          "a minimized or full-screen window isn't minimized")
    check(step(false, Look(minimized: true)) == .send(keepListed: false), "a minimized window on the list is brought back")
    check(step(false, Look(minimized: false)) == .skip(.alreadyBack), "an open one was brought back by the user")
    check(step(false, Look(minimized: false), inFlight: [5: WindowInFlight(minimized: true, at: now.addingTimeInterval(-0.5))]) == .send(keepListed: true),
          "one Side Tabs minimized and hasn't seen land is brought back all the same, and stays listed (#53)")

    // Confirming the set: looks until Safari answers and the window reads as asked.
    func confirm(_ minimizing: Bool, _ look: Look?, since: TimeInterval, resends: Int = 0, superseded: Bool = false) -> MinimizeRules.ConfirmDecision {
        MinimizeRules.confirm(minimizing: minimizing, look: look, sinceSet: since, resends: resends, superseded: superseded)
    }
    check(confirm(true, nil, since: 0.3) == .lookAgain, "while the animation plays, Safari answers nothing: look again")
    check(confirm(true, Look(minimized: true), since: 0.55) == .confirmed, "a minimize is confirmed when the window reads minimized")
    check(confirm(false, Look(minimized: false), since: 0.75) == .confirmed, "a bring-back when it reads open")
    check(confirm(false, Look(minimized: true), since: 0.5) == .lookAgain, "a bring-back that hasn't landed yet waits")
    check(confirm(false, Look(minimized: true), since: StepTiming.confirmCap) == .resend,
          "one not confirmed within the cap is sent again (Safari may never carry one out)")
    check(confirm(false, Look(minimized: true), since: StepTiming.confirmCap, resends: StepTiming.unminimizeResends) == .giveUp,
          "a bounded number of times, then it stays listed for the next change")
    check(confirm(true, Look(minimized: false), since: StepTiming.confirmCap) == .giveUp,
          "a minimize isn't sent again: it stays listed in case it lands late (#53)")
    check(confirm(false, Look(minimized: true), since: 0.2, superseded: true) == .giveUp,
          "a superseded sweep's set is given up once Safari answers, so the newer sweep doesn't wait on it")
    check(confirm(false, nil, since: 0.2, superseded: true) == .lookAgain, "but not before: Safari is still busy with it")
    check(confirm(true, nil, since: StepTiming.confirmCap) == .giveUp, "no answer for the whole cap: given up")

    // The live test's 14:14:54: three bring-backs that Safari never carried out. Given up, they're no longer in flight,
    // so the next sweep brings all three back, not one.
    var list = MinimizedList()
    for number in [21367, 21369, 21370] { list.add(number, uuid: nil, profile: home, usedLast: number == 21370) }
    let stuck = [window(1, .profile(home)), window(21367, .profile(home), minimized: true), window(21369, .profile(home), minimized: true),
                 window(21370, .profile(home), minimized: true)]
    let next = MinimizeRules.plan(current: home, left: work, front: 1, windows: MinimizeRules.settled(stuck, inFlight: [:], now: now), list: list)
    check(Set(next.restore) == [21367, 21369, 21370], "bring-backs given up are brought back by the next change, all of them")
    let oldStyle = MinimizeRules.settled(stuck, inFlight: [21367: WindowInFlight(minimized: false, at: now.addingTimeInterval(-0.5))], now: now)
    check(!MinimizeRules.plan(current: home, left: work, front: 1, windows: oldStyle, list: list).restore.contains(21367),
          "only the one set in flight counts as on its way out")
    check(MinimizeRules.animationAllowance > StepTiming.confirmCap, "a set gives up its confirmation before it stops counting as in flight")

    // The raise comes after the landing: Safari makes the window that lands main.
    check(MinimizeRules.raisesAfterLanding(front: 1, landed: 7, landedIsMain: true, restored: [7], freshFront: nil),
          "a bring-back that landed and took main from the sweep's front window: the front window is raised again at once")
    check(!MinimizeRules.raisesAfterLanding(front: 1, landed: 7, landedIsMain: false, restored: [7], freshFront: nil), "not when it didn't take main")
    check(!MinimizeRules.raisesAfterLanding(front: 1, landed: 7, landedIsMain: true, restored: [], freshFront: nil),
          "never over a window the sweep didn't bring back")
    check(!MinimizeRules.raisesAfterLanding(front: 1, landed: 7, landedIsMain: true, restored: [7],
                                            freshFront: PublishedFront(number: 9, profile: home, resolved: true)),
          "nor once the user has brought another window forward")
    check(MinimizeRules.raisesAfterLanding(front: 1, landed: 7, landedIsMain: true, restored: [7],
                                           freshFront: PublishedFront(number: 1, profile: home, resolved: true)),
          "the tracker following the sweep's own front window is no click of the user's")

    // A window Side Tabs brought back for a sweep the user's click superseded doesn't take the current profile away.
    check(MinimizeRules.isCausedLanding(landingProfile: work, current: home, switchProfile: nil),
          "profile 2's bring-back landing after the click moved to profile 1: not a change of profile")
    check(!MinimizeRules.isCausedLanding(landingProfile: home, current: home, switchProfile: nil), "the current profile's own bring-back is no change anyway")
    check(!MinimizeRules.isCausedLanding(landingProfile: work, current: home, switchProfile: work), "a switch's own window landing is its switch")

    // Timings the next live test checks: a minimize takes about 0.53 s and an un-minimize about 0.74 s.
    check(StepTiming.confirmCap > 0.74 * 2, "the cap leaves an un-minimize twice its measured length")
    check(StepTiming.beat < 0.2 && StepTiming.lookInterval <= 0.1, "the beat and the looks are short next to an animation")
}

// MARK: - A landing Side Tabs caused neither changes the profile nor stops a sweep (live test, 16:01:04)

do {
    // A Dock-icon switch to profile 2 (work) brings back its target 21367; meanwhile profile 0 (home)'s new window
    // 21464 comes to the front, and the user's click wins: profile 0 is current, and its sweep runs with 21464 in front.
    // Then 21367, the switch's own un-minimize, lands and Safari makes it main.
    let landed = PublishedFront(number: 21367, profile: work, resolved: true)
    let windows = [window(21367, .profile(work)), window(21464, .profile(home)), window(21461, .profile(home))]
    let fresh = MinimizeRules.freshFront(landed, dockedAtRequest: 21464)
    check(fresh?.number == 21367, "the landed window is the tracker's front window, docked since the sweep was asked for")
    check(MinimizeRules.frontStopsSweep(current: home, front: fresh, windows: windows),
          "without knowing it's Side Tabs' landing, it would stop profile 0's sweep, as it did in the live test")
    check(!MinimizeRules.frontStopsSweep(current: home, front: fresh, windows: windows, landingProfile: work),
          "a landing Side Tabs caused for another profile doesn't stop the sweep")
    check(!MinimizeRules.isSpared(21367, front: fresh, landingProfile: work, current: home), "and isn't spared from it")
    check(MinimizeRules.raisesOverLanding(front: fresh, landingProfile: work, current: home, sweepFront: 21464),
          "the sweep raises the window the click picked over it first, then minimizes it")
    check(MinimizeRules.isMinimizable(windows[0], current: home), "the landed window is another profile's, open: minimized with the rest")
    check(MinimizeRules.isCausedLanding(landingProfile: work, current: home, switchProfile: nil),
          "and its coming to the front isn't a change of profile: the current profile stays 0")

    // What still counts.
    check(MinimizeRules.frontStopsSweep(current: home, front: fresh, windows: windows, landingProfile: nil),
          "a window the user clicked (no landing of Side Tabs') stops the sweep as before")
    check(!MinimizeRules.raisesOverLanding(front: fresh, landingProfile: home, current: home, sweepFront: 21464)
          && !MinimizeRules.frontStopsSweep(current: home, front: PublishedFront(number: 21461, profile: home, resolved: true), windows: windows, landingProfile: home),
          "the sweep's own bring-back landing in front is its own profile's: nothing to raise over, nothing stopped")
    check(MinimizeRules.isSpared(21464, front: PublishedFront(number: 21464, profile: home, resolved: true), landingProfile: nil, current: home),
          "the window the user clicked is still spared")
    check(!MinimizeRules.raisesOverLanding(front: PublishedFront(number: 21464, profile: home, resolved: true), landingProfile: work, current: home, sweepFront: 21464),
          "nothing is raised over the sweep's own front window")
}

// MARK: - The sweep's own landings aren't clicks (live test, 16:14)

do {
    // A switch from 2 to 1: the target 21520 is main; the sweep brings back 21517, 21518 and 21519. The last lands,
    // Safari makes it main a moment after it reads open, and the tracker docks to it.
    let target = 21520, last = 21519
    let restored: Set<Int> = [21517, 21518, 21519]
    let published = PublishedFront(number: last, profile: home, resolved: true)
    let fresh = MinimizeRules.freshFront(published, dockedAtRequest: 21600, sweepFront: target)
    check(fresh?.number == last, "the landed window is published as the front window, docked since the sweep was asked for")
    check(!MinimizeRules.raisesAfterLanding(front: target, landed: last, landedIsMain: true, restored: restored, freshFront: fresh),
          "taken for the user's click, it would block the raise, as it did in the live test")
    let user = MinimizeRules.userFront(fresh, landingProfile: home)
    check(user == nil, "a window whose landing Side Tabs caused is no click of the user's")
    check(MinimizeRules.raisesAfterLanding(front: target, landed: last, landedIsMain: true, restored: restored, freshFront: user),
          "so the raise after its landing happens")
    check(MinimizeRules.raisesFront(target, main: last, restored: restored)
          && MinimizeRules.raisesAfterLanding(front: target, landed: last, landedIsMain: true, restored: restored, freshFront: user),
          "and so does the one at the end")
    check(!MinimizeRules.frontStopsSweep(current: work, front: MinimizeRules.userFront(PublishedFront(number: last, profile: home, resolved: true), landingProfile: home),
                                         windows: [window(last, .profile(home))]),
          "nor does a landing stop a sweep, of whichever profile")
    check(!MinimizeRules.isSpared(last, front: user), "nor is it spared")
    check(MinimizeRules.userFront(fresh, landingProfile: nil)?.number == last, "a window the user brought forward is still theirs")

    // Safari makes the window main a moment after it first reads open: the sweep watches a couple more looks.
    check(MinimizeRules.watchesLanding(main: false, mainLooks: 0) && MinimizeRules.watchesLanding(main: false, mainLooks: 1),
          "a bring-back that reads open but not main yet is looked at again")
    check(!MinimizeRules.watchesLanding(main: false, mainLooks: StepTiming.landingMainLooks), "for a couple of looks")
    check(!MinimizeRules.watchesLanding(main: true, mainLooks: 0), "and decided at once once it's main")
    check(Double(StepTiming.landingMainLooks) * StepTiming.lookInterval + StepTiming.beat < StepTiming.landingGrace,
          "the watch and the beat fit within the landing grace, so the end raise still sees the landing as Side Tabs'")
}

// MARK: - Fast switches end on the profile asked for last (live test, 16:30)

do {
    // Switches 1 → 2 → 1 (home = profile 1, work = profile 2). The profile 2 sweep was bringing back 21524 when the
    // switch back to profile 1 began; 21524 lands during that switch and Safari makes it main. The switch's target is 21520.
    let target = 21520, landed = 21524, dockedAtClick = 21367
    let now = Date()
    let since = [DockedWindow(landed, at: now)]
    check(!MinimizeRules.clickWins(docked: landed, dockedProfile: work, target: target, switchProfile: home, dockedAtClick: dockedAtClick,
                                   dockedSince: since, bounceUntil: nil, landingProfile: work),
          "a superseded sweep's bring-back landing during the switch is no click: the switch to profile 1 stands")
    check(MinimizeRules.clickWins(docked: landed, dockedProfile: work, target: target, switchProfile: home, dockedAtClick: dockedAtClick,
                                  dockedSince: since, bounceUntil: nil, landingProfile: nil),
          "the same window, clicked by the user, wins as before")
    check(!MinimizeRules.clickWins(docked: target, dockedProfile: home, target: target, switchProfile: home, dockedAtClick: dockedAtClick,
                                   dockedSince: [DockedWindow(target, at: now)], bounceUntil: nil, landingProfile: home),
          "the switch's own target never counts against it, though Side Tabs brought it back")
    check(!MinimizeRules.isCausedLanding(landingProfile: home, current: home, switchProfile: nil),
          "once the switch is done, profile 1 is current, and its target's landing is no change of profile")
    check(MinimizeRules.isCausedLanding(landingProfile: work, current: home, switchProfile: nil),
          "while 21524's landing, profile 2's, is Side Tabs' doing: it doesn't take profile 1 away")
    check(ProfileRules.switchWait(main: landed, target: target, dockedAtClick: dockedAtClick, raisedAgain: false, mainIsLanding: true) == .raiseAgain,
          "the switch, seeing 21524 main while it waits, raises its target over it rather than giving up")
    check(ProfileRules.switchWait(main: landed, target: target, dockedAtClick: dockedAtClick, raisedAgain: true, mainIsLanding: true,
                                  raisedOverLanding: true) == .wait,
          "once per landed window")
    check(ProfileRules.switchWait(main: landed, target: target, dockedAtClick: dockedAtClick, raisedAgain: false) == .lost,
          "a window the user clicked still makes the switch give way")
    // Profile 1's sweep: 21524 published in front, Side Tabs' landing: no stop, not spared, raised over, minimized.
    let front = PublishedFront(number: landed, profile: work, resolved: true)
    let fresh = MinimizeRules.freshFront(front, dockedAtRequest: dockedAtClick, sweepFront: target)
    let user = MinimizeRules.userFront(fresh, landingProfile: work)
    let windows = [window(target, .profile(home)), window(landed, .profile(work)), window(dockedAtClick, .profile(work))]
    check(!MinimizeRules.frontStopsSweep(current: home, front: user, windows: windows) && !MinimizeRules.isSpared(landed, front: user),
          "profile 1's sweep isn't stopped by it, and doesn't spare it")
    check(MinimizeRules.raisesOverLanding(front: fresh, landingProfile: work, current: home, sweepFront: target),
          "it raises the target over it first")
    check(MinimizeRules.plan(current: home, left: work, front: target, windows: windows, list: MinimizedList()).minimize == [landed, dockedAtClick],
          "and minimizes profile 2's windows: the end state is profile 1, its target on top")
}

// MARK: - Review of fdb7246

do {
    let now = Date()
    // 2b: the window the user clicked has closed since; the raise goes to the current profile's frontmost open window.
    let windows = [window(30, .profile(work)), window(31, .profile(home), minimized: true), window(32, .profile(home)), window(33, .profile(home))]
    check(MinimizeRules.windowToRaise(clicked: 10, current: home, landed: 30, windows: windows, clickedIsOpen: true) == 10,
          "the clicked window, still open, is the one raised")
    check(MinimizeRules.windowToRaise(clicked: 10, current: home, landed: 30, windows: windows, clickedIsOpen: false) == 32,
          "closed: the current profile's frontmost open window instead, never a minimized one or the landed one")
    check(MinimizeRules.windowToRaise(clicked: 10, current: home, landed: 30, windows: [window(30, .profile(work))], clickedIsOpen: false) == nil,
          "and none when the current profile has no open window")

    // 6b: a window the user minimized, which a failed switch tried to bring back, stays theirs.
    let restoring = [40: WindowInFlight(minimized: false, at: now.addingTimeInterval(-0.3))]
    check(MinimizeRules.minimizeLook(40, minimizedNow: true, fullScreen: false, main: false, inFlight: restoring, now: now, listed: false) == .already,
          "not on the list: minimized already, and not put on the list")
    check(MinimizeRules.minimizeLook(40, minimizedNow: true, fullScreen: false, main: false, inFlight: restoring, now: now, listed: true) == .send,
          "on the list, with its bring-back in flight: minimized again")
    check(MinimizeRules.stepDecision(minimizing: true, number: 40, look: MinimizeRules.WindowLook(minimized: true), isFront: false, unansweredLooks: 0,
                                     inFlight: restoring, now: now, listed: false) == .skip(.already),
          "a sweep's step reads it the same way")

    // 8: a minimize Safari answers as open for the whole cap is given up, and stays listed in case it lands late (#53).
    check(MinimizeRules.confirm(minimizing: true, look: MinimizeRules.WindowLook(minimized: false), sinceSet: StepTiming.confirmCap, resends: 0,
                                superseded: false) == .giveUp
          && MinimizeRules.reconciled({ var l = MinimizedList(); l.add(41, uuid: nil, profile: work, usedLast: false); return l }(),
                                      with: [window(41, .profile(work))],
                                      inFlight: [41: WindowInFlight(minimized: true, at: now.addingTimeInterval(-StepTiming.confirmCap))], now: now).list.contains(41),
          "and a sweep within the allowance keeps it on the list")
}

// MARK: - Turning the setting off, then a switch (live test, 16:40:17)

do {
    // Profile 1 current, 5 windows on the list; the setting is turned off, and 1.7 s later the user switches to
    // profile 2. restoreAll keeps 21520 (profile 1) on top.
    check(!MinimizeRules.switchSupersedes(isOn: false), "with the setting off, a switch doesn't stop the windows coming back")
    check(MinimizeRules.switchSupersedes(isOn: true), "with it on, a switch stops the sweep in progress, as before")
    check(MinimizeRules.raisesAfterLanding(front: 21520, landed: 21521, landedIsMain: true, restored: [21521], freshFront: nil),
          "before any switch, a window brought back over 21520 has 21520 raised over it again")
    check(!MinimizeRules.raisesAfterLanding(front: 21520, landed: 21521, landedIsMain: true, restored: [21521], freshFront: nil, userSwitched: true),
          "after the user switched to profile 2, nothing is raised over their choice, whatever the tracker has published yet")
    check(!MinimizeRules.raisesAfterLanding(front: 21520, landed: 21521, landedIsMain: true, restored: [21521],
                                            freshFront: PublishedFront(number: 21527, profile: work, resolved: true)),
          "nor once the tracker publishes the switch's window")
    var list = MinimizedList()
    for number in [21367, 21524, 21366] { list.add(number, uuid: nil, profile: work, usedLast: false) }
    let windows = [window(21527, .profile(work)), window(21367, .profile(work), minimized: true), window(21524, .profile(work), minimized: true),
                   window(21366, .profile(work), minimized: true)]
    check(MinimizeRules.restoreAll(list, windows: windows) == [21366, 21524, 21367],
          "not stopped by the switch, turning the setting off brings back the three still on the list")
}

if failures > 0 {
    print("\(failures) minimize check(s) failed")
    exit(1)
}
print("minimize checks passed")
