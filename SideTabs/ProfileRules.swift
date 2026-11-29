import Foundation

// The rules behind the profile buttons (#33), kept apart from Accessibility and AppKit so the checks
// can run them (Tests/ProfileChecks): which profile a window belongs to, which extension copy is a
// profile's, when Side Tabs counts as off in a profile, and which window a switch brings forward.

/// A window as an extension copy's snapshot lists it: enough to tell which Safari window it is.
nonisolated struct CopyWindow: Equatable, Sendable {
    /// The copy's profile (`Snapshot.profile`).
    let key: ProfileKey
    let incognito: Bool
    /// The active tab's title, which Safari puts in the window's title after "<profile> — ".
    let activeTitle: String?
}

/// An extension copy, for the off rule.
nonisolated struct CopyState: Equatable, Sendable {
    let key: ProfileKey
    /// Sending heartbeats: not quiet (TabStore.liveInstances, #31), and not replaced.
    let isLive: Bool
    /// It lists the window in question (not as a private window).
    let reportsWindow: Bool
}

/// Which profile a window belongs to.
nonisolated enum ProfileResolution: Equatable, Sendable {
    case profile(UUID)
    /// Several profiles have the window's name, and nothing tells them apart yet.
    case ambiguous
    /// No profile has the window's name: the list is out of date.
    case unknownName
    /// A private window, which is no profile's, or a toolbar that couldn't be read.
    case noProfile

    var profileID: UUID? {
        if case .profile(let id) = self { return id }
        return nil
    }
}

/// Which profile a window belongs to (ProfileRules.resolve), with the profiles and copies' windows known when
/// it was made, for work done off the main thread.
nonisolated struct ProfileResolver: Sendable {
    let profiles: [SafariProfile]
    let copyWindows: [CopyWindow]
    /// Safari's windows as last read, for a symbol changed in Settings (#46).
    var windows: [ToolbarWindow] = []

    func callAsFunction(_ toolbar: ToolbarProfile, _ windowTitle: String?) -> ProfileResolution {
        self(toolbar, windowTitle, number: nil)
    }

    /// `number`: the window's, so its own entry in `windows` doesn't count as another window's.
    func callAsFunction(_ toolbar: ToolbarProfile, _ windowTitle: String?, number: Int?) -> ProfileResolution {
        ProfileRules.resolve(toolbar, windowTitle: windowTitle, profiles: profiles, copyWindows: copyWindows,
                             windows: windows, windowNumber: number)
    }
}

/// One of Safari's windows as its toolbar says, for learning symbols (#46).
nonisolated struct ToolbarWindow: Equatable, Sendable {
    /// The window server's number: newer windows have higher ones. Nil when it couldn't be read.
    let number: Int?
    let toolbar: ToolbarProfile
    /// Safari's title for it ("<profile> — <page>"), to tell which copy lists it. Never logged.
    var title: String? = nil
}

/// What a switch does while it waits for its target to be Safari's main window (#55).
nonisolated enum SwitchWait: Equatable, Sendable {
    /// The target is main: done.
    case landed
    /// The window docked at the click came back to the front (the click brings Safari forward with it): raise the
    /// target over it once more, right away.
    case raiseAgain
    case wait
    /// Another window came to the front: the user clicked it, and their click wins. The switch counts as not done.
    case lost
}

/// A Safari window, for choosing the one a switch brings forward.
nonisolated struct WindowFacts: Equatable, Sendable {
    let number: Int
    let profile: ProfileResolution
    let isMinimized: Bool
    /// Safari's title for it ("<profile> — <page>"), for a swipe's switch (#72). Never logged.
    var title: String? = nil
}

nonisolated enum ProfileRules {
    // MARK: - Which copy lists a window

    /// Whether Safari's title for a window of profile `profileName` fits a window whose active tab
    /// is titled `activeTitle`. Safari titles a profile's window "<profile> — <page>"; without
    /// profiles, just "<page>".
    static func fits(windowTitle: String?, profileName: String, activeTitle: String?) -> Bool {
        guard let windowTitle, let activeTitle, !activeTitle.isEmpty else { return false }
        if profileName.isEmpty {
            return windowTitle == activeTitle
        }
        let separator = " — "
        guard windowTitle.hasSuffix(separator + activeTitle) else { return false }
        let prefix = String(windowTitle.dropLast(activeTitle.count + separator.count))
        return ProfileIdentifiers.sameName(prefix, profileName)
    }

    /// The copies that list a window of profile `profileName` titled `windowTitle`. Private windows
    /// don't count: the default profile's copy lists them, whatever profile they were opened from.
    /// Copies in `excluded` are known to be other profiles', so they can't list this window, even if
    /// one of their windows has the same page (two profiles can share a name).
    static func copiesListing(windowTitle: String?, profileName: String, in windows: [CopyWindow], excluding excluded: Set<ProfileKey> = []) -> Set<ProfileKey> {
        Set(windows.filter { window in
            !window.incognito && !excluded.contains(window.key)
                && fits(windowTitle: windowTitle, profileName: profileName, activeTitle: window.activeTitle)
        }.map(\.key))
    }

    /// The key to learn for `profile` from its window titled `windowTitle`: the one copy that lists
    /// the window, among copies no other profile is known to have. Nil when none or several do, or
    /// when it can't be right (the default profile's copy for another profile, or the other way round).
    static func keyToLearn(for profile: SafariProfile, windowTitle: String?, in windows: [CopyWindow], profiles: [SafariProfile]) -> ProfileKey? {
        let othersKeys = Set(profiles.filter { $0.id != profile.id }.compactMap(\.key))
        let keys = copiesListing(windowTitle: windowTitle, profileName: profile.name, in: windows, excluding: othersKeys)
        guard keys.count == 1, let key = keys.first, key.isDefault == profile.isDefault, key != profile.key else { return nil }
        return key
    }

    // MARK: - A switch waiting for its window (#55)

    /// What a switch does when Safari's main window is `main` (#55). `raisedAgain`: it raised the target once more
    /// already, which it does only once.
    ///
    /// `mainIsLanding`: the main window is one Side Tabs brought back (a superseded sweep's bring-back landing, live
    /// test 16:30): no click of the user's, so the target is raised over it, once (`raisedOverLanding`), not given up.
    static func switchWait(main: Int, target: Int, dockedAtClick: Int?, raisedAgain: Bool,
                           mainIsLanding: Bool = false, raisedOverLanding: Bool = false) -> SwitchWait {
        if main == target { return .landed }
        if main == dockedAtClick { return raisedAgain ? .wait : .raiseAgain }
        if mainIsLanding { return raisedOverLanding ? .wait : .raiseAgain }
        return .lost
    }

    // MARK: - Which profile a window belongs to

    /// The profile a window's toolbar names. A name only one profile has decides. Profiles sharing
    /// a name are told apart, in this order, by:
    /// 1. the one copy listing the window, when its key is known to be one of theirs. A copy's key can't
    ///    change, but a symbol can, in Safari's Settings (#46). Unless another of Safari's windows (`windows`)
    ///    has the same title, so the copy may be listing that one, and this window shows exactly another of
    ///    them's known symbol, and not the copy's profile's. Two profiles given the same icon can't be told
    ///    apart by it, so there the copy decides;
    /// 2. the symbol, once known, or by elimination when it's the only one whose symbol isn't known;
    /// 3. a symbol none of them has (changed in Settings) by elimination: the profiles whose symbols other
    ///    windows still show (`windows`, Safari's windows as last read) aren't this window's, so when one is
    ///    left, it is. Only a window newer than this one (`windowNumber`) confirms a symbol: an older one,
    ///    even one its profile's copy lists, may show an icon Safari kept from before a change;
    /// 4. the menu's ⌘N, which Safari gives the front window's profile (`newWindowShortcut` is that
    ///    item's position, from a menu read made for this window), only as a last resort.
    ///
    /// Steps 3 and 4 are guesses (`isGuess`): nothing is learned from them. `guesses: false` leaves them out.
    static func resolve(_ toolbar: ToolbarProfile, windowTitle: String?, profiles: [SafariProfile], copyWindows: [CopyWindow],
                        windows: [ToolbarWindow] = [], windowNumber: Int? = nil, newWindowShortcut: Int? = nil,
                        guesses: Bool = true) -> ProfileResolution {
        guard case .profile(let name, let symbol) = toolbar else { return .noProfile }
        if name.isEmpty {
            // A profile button that names no profile: Safari without profiles.
            return profiles.count == 1 ? .profile(profiles[0].id) : .unknownName
        }
        let named = profiles.filter { ProfileIdentifiers.sameName($0.name, name) }
        if named.isEmpty {
            return .unknownName
        }
        if named.count == 1 {
            return .profile(named[0].id)
        }
        let namedIDs = Set(named.map(\.id))
        let othersKeys = Set(profiles.filter { !namedIDs.contains($0.id) }.compactMap(\.key))
        let keys = copiesListing(windowTitle: windowTitle, profileName: name, in: copyWindows, excluding: othersKeys)
        if keys.count == 1, let key = keys.first {
            let byKey = named.filter { $0.key == key }
            if byKey.count == 1 {
                let copys = byKey[0]
                // The copy can only be listing a different window if one has this window's title.
                let titleShared = windowNumber.map { number in
                    windowTitle.map { title in
                        !title.isEmpty && windows.contains { $0.title == title && $0.number != nil && $0.number != number }
                    } ?? false
                } ?? false
                let anothers = titleShared && symbol.map { symbol in
                    copys.symbol != symbol && named.contains { $0.id != copys.id && $0.symbol == symbol }
                } ?? false
                if !anothers {
                    return .profile(copys.id)
                }
            }
        }
        if let symbol {
            let same = named.filter { $0.symbol == symbol }
            if same.count == 1 {
                return .profile(same[0].id)
            }
            let unknown = named.filter { $0.symbol == nil }
            if same.isEmpty, unknown.count == 1 {
                return .profile(unknown[0].id)
            }
            if same.isEmpty, guesses {
                // Each symbol another window shows for the name, that one of them has, is still that one's.
                var confirmed = Set<UUID>()
                for other in windows {
                    guard case .profile(let otherName, let otherSymbol?) = other.toolbar, otherSymbol != symbol,
                          ProfileIdentifiers.sameName(otherName, name) else { continue }
                    if let number = other.number, number == windowNumber { continue }
                    let having = named.filter { $0.symbol == otherSymbol }
                    guard having.count == 1 else { continue }
                    // Only a newer window. An older one, even one its copy places, may show an icon Safari kept from
                    // before the change, and would rule out the very profile this window is.
                    let newer = other.number.map { number in windowNumber.map { number > $0 } ?? false } ?? false
                    if newer { confirmed.insert(having[0].id) }
                }
                let left = named.filter { !confirmed.contains($0.id) }
                if !confirmed.isEmpty, left.count == 1 {
                    return .profile(left[0].id)
                }
            }
        }
        if guesses, let newWindowShortcut, profiles.indices.contains(newWindowShortcut), namedIDs.contains(profiles[newWindowShortcut].id) {
            return .profile(profiles[newWindowShortcut].id)
        }
        return .ambiguous
    }

    /// Whether `resolve` placed the window only by a guess (elimination by other windows' symbols, or ⌘N): it
    /// shows, but no symbol is learned from it (#46).
    /// Nothing is learned from it either: no symbol, and no copy (#46). Pass the same `windows` and `windowNumber` as
    /// for `resolution`.
    static func isGuess(_ resolution: ProfileResolution, _ toolbar: ToolbarProfile, windowTitle: String?,
                        profiles: [SafariProfile], copyWindows: [CopyWindow], windows: [ToolbarWindow] = [], windowNumber: Int? = nil) -> Bool {
        guard case .profile = resolution else { return false }
        return resolve(toolbar, windowTitle: windowTitle, profiles: profiles, copyWindows: copyWindows,
                       windows: windows, windowNumber: windowNumber, guesses: false) != resolution
    }

    /// When the docked window is resolved again because a copy reported (#46): the profile it's now placed in, only
    /// when that's a different profile than `current`. Anything else (can't tell yet, say, while two profiles named
    /// alike share an icon and the copy is behind on a title) keeps the window where it was.
    ///
    /// Nor does it move while the window shows `symbol`, the current profile's known symbol and not the new one's:
    /// the copy placing it elsewhere may list another window that has just come to the same page, before the current
    /// profile's copy has reported this one's (the titles Side Tabs last read can be older than both).
    static func movedOnReresolve(_ resolution: ProfileResolution, from current: UUID, symbol: String? = nil,
                                 profiles: [SafariProfile] = []) -> UUID? {
        guard let id = resolution.profileID, id != current else { return nil }
        if let symbol, profiles.first(where: { $0.id == current })?.symbol == symbol,
           profiles.first(where: { $0.id == id })?.symbol != symbol {
            return nil
        }
        return id
    }

    // MARK: - The symbol a profile's button shows

    /// The profiles with the symbols their windows' toolbars show. A profile's symbol changes in Safari's Settings, and
    /// Safari may keep the old one in windows that were open then (#46), so when a profile's windows disagree its newest
    /// window (the highest window number) decides, and the button doesn't flip as its windows come to the front in turn.
    /// An older window doesn't decide while a newer one of the same name can't be placed yet, unless nothing else can.
    ///
    /// `known`: windows whose profile is already decided, by number (the docked window, which can be told apart by
    /// more than this can). Others go by `resolve`, without guessing from other windows' symbols: an old icon in an
    /// old window mustn't give another profile of the name its icon. Nor does a known window teach its profile a
    /// symbol that's exactly another same-named profile's known symbol, when it wasn't placed by that symbol: its copy
    /// may have been listing another window on the same page. It goes by `resolve` then, like the others.
    static func learnedSymbols(from windows: [ToolbarWindow], profiles: [SafariProfile], copyWindows: [CopyWindow],
                               known: [Int: UUID] = [:]) -> [SafariProfile] {
        var updated = profiles
        var settled = Set<UUID>()
        // Newest first; a window whose number isn't known last.
        let newestFirst = windows.enumerated().sorted { a, b in
            let (x, y) = (a.element.number ?? Int.min, b.element.number ?? Int.min)
            return x != y ? x > y : a.offset < b.offset
        }.map(\.element)
        var waitForNewer = true
        while true {
            var learned = false
            var unplaced: [String] = []
            for window in newestFirst {
                guard case .profile(let name, let symbol?) = window.toolbar, !name.isEmpty else { continue }
                let placed = window.number.flatMap { known[$0] }.flatMap { id -> UUID? in
                    guard let profile = updated.first(where: { $0.id == id }), profile.symbol != symbol else { return id }
                    let anothers = updated.contains {
                        $0.id != id && ProfileIdentifiers.sameName($0.name, profile.name) && $0.symbol == symbol
                    }
                    return anothers ? nil : id
                }
                let id = placed
                    ?? resolve(window.toolbar, windowTitle: window.title, profiles: updated, copyWindows: copyWindows).profileID
                guard let id else {
                    unplaced.append(name)
                    continue
                }
                guard !settled.contains(id) else { continue }
                if waitForNewer, unplaced.contains(where: { ProfileIdentifiers.sameName($0, name) }) { continue }
                settled.insert(id)
                if let index = updated.firstIndex(where: { $0.id == id }), updated[index].symbol != symbol {
                    updated[index].symbol = symbol
                    // A symbol learned can tell other windows of the name apart.
                    learned = true
                }
            }
            if learned { continue }
            guard waitForNewer else { break }
            waitForNewer = false
        }
        return updated
    }

    // MARK: - When the docked window counts as one its copy can't see (#41, #57)

    /// When the docked window counts as settled, so a copy that doesn't list it can't see it: `offAfter` after the
    /// latest of when it was first seen (by any read of Safari's windows), when its profile's copy sent its first
    /// snapshot, and `listenGrace` after Safari launched, while Safari reports restored windows. Nil before that
    /// copy has sent a snapshot: until then nothing tells it can't see the window.
    static func settlesAt(firstSeen: Date, copyFirstSnapshot: Date?, safariLaunchedAt: Date?, listenGrace: TimeInterval) -> Date? {
        guard let copyFirstSnapshot else { return nil }
        let launched = safariLaunchedAt.map { $0.addingTimeInterval(listenGrace) } ?? .distantPast
        return max(firstSeen, copyFirstSnapshot, launched).addingTimeInterval(offAfter)
    }

    // MARK: - When Side Tabs is off in a profile

    /// The copies for `isOff`: each copy with a snapshot, whether it's live and lists a window of `profileName`
    /// titled `windowTitle` (by any active tab, not as a private window), and each live copy that hasn't sent a
    /// snapshot yet, which is on: one that has just replaced another loses the old copy's snapshot at its first
    /// message, and the row to turn Side Tabs on mustn't flash meanwhile (#57).
    static func copyStates(snapshots: [(key: ProfileKey, isLive: Bool, windows: [CopyWindow])], liveWithoutSnapshot: [ProfileKey],
                           windowTitle: String?, profileName: String) -> [CopyState] {
        snapshots.map { copy in
            CopyState(key: copy.key, isLive: copy.isLive, reportsWindow: copy.windows.contains {
                !$0.incognito && fits(windowTitle: windowTitle, profileName: profileName, activeTitle: $0.activeTitle)
            })
        } + liveWithoutSnapshot.map { CopyState(key: $0, isLive: true, reportsWindow: false) }
    }

    /// How long a window has to have been open, with no copy listing it, before its profile counts
    /// as off. Copies report a new window within a second, even one that starts for it (#28).
    static let offAfter: TimeInterval = 2

    /// Whether Side Tabs counts as off in `profile`, from one of its windows that has been open for
    /// `windowOpenFor` seconds: long enough, no copy lists the window, and no copy of the profile
    /// is sending heartbeats. A running copy can miss windows that were open before it started (after
    /// a reinstall, #28), so its heartbeats alone keep the profile on.
    ///
    /// Copies known to be other profiles' don't count either way. While the profile's own copy isn't
    /// known yet, any live copy no profile is known to have could be it, and keeps it on.
    ///
    /// Never before the copies have had their chance to speak (`copiesHadTheirChance`, from
    /// TabStore.copiesHaveHadTheirChance): after Side Tabs starts or Safari launches, a profile's copy
    /// that hasn't spoken yet may only be late (#45).
    static func isOff(_ profile: SafariProfile, profiles: [SafariProfile], windowOpenFor: TimeInterval, copiesHadTheirChance: Bool, copies: [CopyState]) -> Bool {
        guard copiesHadTheirChance, windowOpenFor >= offAfter else { return false }
        let othersKeys = Set(profiles.filter { $0.id != profile.id }.compactMap(\.key))
        for copy in copies where copy.isLive && !othersKeys.contains(copy.key) {
            guard let key = profile.key else { return false }
            if copy.key == key || copy.reportsWindow {
                return false
            }
        }
        return true
    }

    // MARK: - Which window a switch brings forward

    /// Of Safari's windows, front to back, the one to bring forward for `profile`, in this order:
    /// 1. its frontmost open window, which is the one used last;
    /// 2. the window noted as used last when the profile was left (`usedLast`), which Side Tabs
    ///    minimized ("Minimize other profiles' windows", #42): once all of a profile's windows are
    ///    minimized, the order Accessibility lists them in says nothing about which was used last;
    /// 3. another window on Side Tabs' list of windows it minimized (`listed`);
    /// 4. a window the user minimized, only when the profile has no other.
    ///
    /// With the setting off the list is empty, and this is the frontmost open window, else a minimized
    /// one. Nil if the profile has no window, and a new one has to be opened.
    static func switchTarget(for profile: UUID, among windows: [WindowFacts], usedLast: Int? = nil, listed: Set<Int> = []) -> WindowFacts? {
        let own = windows.filter { $0.profile == .profile(profile) }
        return own.first(where: { !$0.isMinimized })
            ?? own.first(where: { $0.isMinimized && $0.number == usedLast && listed.contains($0.number) })
            ?? own.first(where: { $0.isMinimized && listed.contains($0.number) })
            ?? own.first
    }

    /// The window a swipe's switch brings forward (#72): the page decides. Of `profile`'s windows, the one Safari
    /// titles after the page's active tab (`pageTitle`, with `profileName` before it), so the window that arrives is
    /// the one the sidebar already shows. Only when two or more of them have that title, the frontmost of those by
    /// the rule above; and when none has it (the page has changed since, or it showed no window), the rule above
    /// as it is.
    static func switchTarget(for profile: UUID, among windows: [WindowFacts], pageTitle: String?, profileName: String,
                             usedLast: Int? = nil, listed: Set<Int> = []) -> WindowFacts? {
        if let pageTitle, !pageTitle.isEmpty {
            let titled = windows.filter {
                $0.profile == .profile(profile) && fits(windowTitle: $0.title, profileName: profileName, activeTitle: pageTitle)
            }
            if titled.count == 1 {
                return titled[0]
            }
            if !titled.isEmpty {
                return switchTarget(for: profile, among: titled, usedLast: usedLast, listed: listed)
            }
        }
        return switchTarget(for: profile, among: windows, usedLast: usedLast, listed: listed)
    }
}
