import Foundation

// What the import from Arc window (#87) decides, kept apart from Safari, AppKit and the store so Tests/ArcImportChecks
// can check it: which profiles can be picked, where each space goes, when Import is on, and the queue of new profiles
// that get a window in "Create Safari profiles for these first?". ArcImportModel feeds it what SafariProfiles knows
// and carries out what it asks for.

/// What the window needs to know about one Safari profile.
nonisolated struct ArcImportProfile: Equatable, Sendable, Identifiable {
    var id: UUID
    var name: String
    var isDefault: Bool
    /// Its extension copy, once matched to a window of it (`SafariProfile.key`). The lists are kept by it.
    var key: ProfileKey?
    /// Whether its copy is sending heartbeats now.
    var isLive: Bool
    /// Whether Side Tabs was found off in it the last time its window was in front.
    var isKnownOff: Bool
    /// Whether its copy went quiet while Safari was in the background, where Safari can hold its timers back: quiet,
    /// not off.
    var isQuietInBackground = false

    /// Its name in the window (`ArcImport.profileLabel`). `ArcImportFlow.label` tells blank-named ones apart.
    var label: String { ArcImport.profileLabel(name: name, isDefault: isDefault) }
}

nonisolated struct ArcImportFlow: Equatable, Sendable {
    /// A pick in a space's menu.
    enum Pick: Hashable, Sendable {
        case skip
        case profile(UUID)
    }

    /// Where a space goes as things stand.
    enum Choice: Equatable, Sendable {
        case skip
        case profile(ArcImportProfile)
        /// Picked, by hand or to begin with, but the profile isn't ready any more: Import waits.
        case notReady(ArcImportProfile)
        /// Waiting for a profile being created for it: Import waits.
        case awaiting
    }

    /// Why a profile can't be picked.
    enum NotReady: Equatable, Sendable {
        /// Its copy is known, but Side Tabs is off in it: found off, or gone quiet with Safari in front.
        case off
        /// No window of it has been matched to an extension copy yet.
        case unmatched
    }

    /// The answer to "Create Safari profiles for these first?".
    enum CreateAnswer: Equatable, Sendable {
        case unasked
        case declined
        case creating
    }

    /// Safari's profiles, in the order the window lists them (the user's, #88), as last told (`update`).
    private(set) var profiles: [ArcImportProfile] = []
    /// What the user picked in each space's menu, by Arc's id for the space.
    private(set) var picks: [String: Pick] = [:]
    /// The profile each space without a pick started on, once that profile was ready. It stays the space's choice,
    /// shown as not ready if the profile stops being ready, so a space never drops to Don't import unseen.
    private(set) var startingPicks: [String: UUID] = [:]
    private(set) var createAnswer: CreateAnswer = .unasked
    /// The spaces "Create Safari profiles" is waiting on.
    private(set) var awaiting: Set<String> = []
    /// The new profile a window is being opened in, so its copy can be matched.
    private(set) var opening: UUID?
    /// Profiles that have been ready since the window opened. Safari's extension timers can be held back while it's
    /// behind the window, and its copies then go quiet; that alone doesn't make a profile unready again.
    private(set) var everReady: Set<UUID> = []
    /// The profiles there were when "Create Safari profiles" began. Any other is new.
    private(set) var profilesBefore: Set<UUID> = []
    /// New profiles a window was opened in.
    private(set) var windowsOpened: Set<UUID> = []
    /// New profiles waiting for a window, in order.
    private(set) var toOpen: [UUID] = []
    /// Profiles the user asked for a window of ("Open a Window"), in order. They come before `toOpen`.
    private(set) var requested: [UUID] = []
    /// How many times opening a window failed, by profile. One that failed `openAttempts` times isn't tried again.
    private(set) var failedOpens: [UUID: Int] = [:]

    static let openAttempts = 3

    init() {}

    // MARK: - Profiles

    /// Safari's profiles changed, or whether they're ready did, or Arc's file was read again.
    mutating func update(profiles: [ArcImportProfile], sidebar: ArcSidebar?) {
        self.profiles = profiles
        for profile in profiles where profile.key != nil && profile.isLive {
            everReady.insert(profile.id)
        }
        if let sidebar {
            let ids = Set(sidebar.spaces.map(\.id))
            picks = picks.filter { ids.contains($0.key) }
            startingPicks = startingPicks.filter { ids.contains($0.key) }
            awaiting.formIntersection(ids)
            for space in sidebar.spaces where picks[space.id] == nil && startingPicks[space.id] == nil {
                if let namesake = namesake(of: space), isReady(namesake) {
                    startingPicks[space.id] = namesake.id
                }
            }
        }
        guard createAnswer == .creating else { return }
        for profile in profiles where !profilesBefore.contains(profile.id) && !isReady(profile) && !windowsOpened.contains(profile.id)
            && !toOpen.contains(profile.id) && opening != profile.id && failedOpens[profile.id, default: 0] < Self.openAttempts {
            toOpen.append(profile.id)
        }
    }

    func profile(_ id: UUID) -> ArcImportProfile? {
        profiles.first { $0.id == id }
    }

    /// Whether the profile can be picked: its copy is known, and Side Tabs is on in it, or was when last heard from
    /// (live since the window opened, or gone quiet only with Safari in the background) and hasn't been found off.
    func isReady(_ profile: ArcImportProfile) -> Bool {
        guard profile.key != nil else { return false }
        if profile.isLive { return true }
        return (everReady.contains(profile.id) || profile.isQuietInBackground) && !profile.isKnownOff
    }

    /// The profile's name in the window: its own, "Default profile" for a default one with a blank name, and
    /// "Unnamed profile", "Unnamed profile 2"… for the others with blank names, in the order they're listed.
    func label(_ profile: ArcImportProfile) -> String {
        let label = profile.label
        guard !profile.isDefault, label != profile.name else { return label }
        let blank = profiles.filter { !$0.isDefault && $0.label != $0.name }
        guard let index = blank.firstIndex(where: { $0.id == profile.id }), index > 0 else { return label }
        return "\(label) \(index + 1)"
    }

    func notReady(_ profile: ArcImportProfile) -> NotReady? {
        guard !isReady(profile) else { return nil }
        return profile.key == nil ? .unmatched : .off
    }

    /// The profile named after the space: the only one with its name, ready or not.
    func namesake(of space: ArcSidebar.Space) -> ArcImportProfile? {
        ArcImport.namesake(of: space.name, among: profiles.map { ($0.id, $0.name) }).flatMap(profile)
    }

    // MARK: - Choices

    func choice(for space: ArcSidebar.Space) -> Choice {
        let chosen: UUID?
        switch picks[space.id] {
        case .skip?:
            return .skip
        case .profile(let id)?:
            chosen = id
        case nil:
            chosen = startingPicks[space.id] ?? namesake(of: space).flatMap { isReady($0) ? $0.id : nil }
        }
        if let chosen {
            // A profile deleted in Safari since it was picked: nothing to go into.
            guard let profile = profile(chosen) else { return .notReady(ArcImportProfile(id: chosen, name: "Profile no longer in Safari", isDefault: false, key: nil, isLive: false, isKnownOff: false)) }
            return isReady(profile) ? .profile(profile) : .notReady(profile)
        }
        return awaiting.contains(space.id) ? .awaiting : .skip
    }

    /// A pick in a space's menu. A profile that isn't ready can't be picked.
    mutating func pick(_ pick: Pick, for space: ArcSidebar.Space) {
        if case .profile(let id) = pick {
            guard let profile = profile(id), isReady(profile) else { return }
        }
        picks[space.id] = pick
    }

    /// The Safari profile of each space that's going in, by Arc's id for the space.
    func importPicks(_ sidebar: ArcSidebar) -> [String: ProfileKey] {
        var result: [String: ProfileKey] = [:]
        for space in sidebar.spaces {
            if case .profile(let profile) = choice(for: space), let key = profile.key {
                result[space.id] = key
            }
        }
        return result
    }

    /// What Import would add.
    func preview(_ sidebar: ArcSidebar) -> ArcImport.Outcome {
        ArcImport.preview(sidebar, picks: importPicks(sidebar))
    }

    /// Import is on when something would come in, and no space is waiting for a profile or picked for one that isn't
    /// ready. A space with nothing to bring in, whose Arc profile has no Favorites either, holds nothing back.
    func canImport(_ sidebar: ArcSidebar) -> Bool {
        let waiting = sidebar.spaces.contains { space in
            guard Self.bringsSomething(space, sidebar) else { return false }
            switch choice(for: space) {
            case .awaiting, .notReady: return true
            case .skip, .profile: return false
            }
        }
        return !waiting && !preview(sidebar).isEmpty
    }

    // MARK: - Creating profiles first

    /// The spaces no Safari profile is named after, that have something to bring in, and that nothing was picked for:
    /// the ones "Create Safari profiles for these first?" names.
    func spacesWithoutProfile(_ sidebar: ArcSidebar) -> [ArcSidebar.Space] {
        let names = profiles.map { ($0.id, $0.name) }
        return sidebar.spaces.filter { space in
            Self.bringsSomething(space, sidebar) && picks[space.id] == nil && !ArcImport.hasNamesake(space.name, among: names)
        }
    }

    /// Whether importing the space could bring anything in: its pinned section, or its Arc profile's Favorites.
    static func bringsSomething(_ space: ArcSidebar.Space, _ sidebar: ArcSidebar) -> Bool {
        !space.isEmpty || !(sidebar.favorites[space.profile] ?? []).isEmpty
    }

    func asksToCreate(_ sidebar: ArcSidebar) -> Bool {
        createAnswer == .unasked && !spacesWithoutProfile(sidebar).isEmpty
    }

    mutating func declineCreating() {
        createAnswer = .declined
    }

    /// Yes: wait for profiles for the spaces without one. Says whether there were any.
    @discardableResult
    mutating func createProfiles(_ sidebar: ArcSidebar) -> Bool {
        let spaces = spacesWithoutProfile(sidebar)
        guard !spaces.isEmpty else { return false }
        if createAnswer != .creating {
            profilesBefore = Set(profiles.map(\.id))
        }
        createAnswer = .creating
        awaiting.formUnion(spaces.map(\.id))
        return true
    }

    /// Stops waiting: the spaces still waiting go to Don't import, and no more windows open. Returns the profile a
    /// window was being opened in, if any, so its wait can be called off.
    @discardableResult
    mutating func stopWaiting(_ sidebar: ArcSidebar) -> UUID? {
        for space in sidebar.spaces where choice(for: space) == .awaiting {
            picks[space.id] = .skip
        }
        awaiting = []
        createAnswer = .declined
        toOpen = []
        requested = []
        let wasOpening = opening
        opening = nil
        return wasOpening
    }

    /// The window has closed: nothing more opens.
    mutating func stop() {
        toOpen = []
        requested = []
        opening = nil
    }

    func isBeingCreated(_ space: ArcSidebar.Space) -> Bool {
        createAnswer == .creating && awaiting.contains(space.id)
    }

    // MARK: - Windows for new profiles

    /// "Open a Window" for a profile that isn't ready. Says whether it was queued: not when a window of it is being
    /// opened or already waits to be, so repeated clicks, or one racing the create flow's own window, open one window.
    @discardableResult
    mutating func requestWindow(_ id: UUID) -> Bool {
        guard opening != id, !requested.contains(id), !toOpen.contains(id), let profile = profile(id), !isReady(profile) else {
            return false
        }
        requested.append(id)
        return true
    }

    /// The next profile to open a window in, now marked as being opened: one the user asked for, else a new one while
    /// "Create Safari profiles" waits. Nil while one is being opened, or when there's none.
    mutating func nextToOpen() -> UUID? {
        guard opening == nil else { return nil }
        while let id = requested.first {
            requested.removeFirst()
            guard let profile = profile(id), !isReady(profile) else { continue }
            opening = id
            return id
        }
        guard createAnswer == .creating else { return nil }
        while let id = toOpen.first {
            toOpen.removeFirst()
            guard let profile = profile(id), !isReady(profile) else { continue }
            opening = id
            return id
        }
        return nil
    }

    /// The window for `id` opened, or didn't. One that didn't is tried again on a later change, a few times at most,
    /// and the queue moves on. Says whether to wait for its copy (it opened, and is still the one being opened).
    mutating func windowOpened(_ id: UUID, _ opened: Bool) -> Bool {
        guard opening == id else { return false }
        if opened {
            windowsOpened.insert(id)
            return true
        }
        failedOpens[id, default: 0] += 1
        opening = nil
        return false
    }

    /// Done with the window being opened in `id`: its profile became ready, or the wait ran out. Says whether it was
    /// the one being opened.
    mutating func finishOpening(_ id: UUID) -> Bool {
        guard opening == id else { return false }
        opening = nil
        return true
    }

    /// Whether the profile being opened in has become ready.
    var openingIsReady: Bool {
        guard let opening, let profile = profile(opening) else { return false }
        return isReady(profile)
    }

    /// Whether there's nothing left to open.
    var isDoneOpening: Bool { opening == nil && toOpen.isEmpty && requested.isEmpty }
}
