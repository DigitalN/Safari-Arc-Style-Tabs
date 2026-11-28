import Foundation
import Observation
import os.log

/// The import from Arc window (#87, ArcImportView): reads Arc's file once when it opens (and on Refresh), off the main
/// thread; keeps which Safari profile each Arc space goes to; runs "Create Safari profiles for these first?"; and
/// imports exactly what the preview showed, never a fresh read of a file Arc rewrites on every tab change.
///
/// Nothing here waits on the main thread, and nothing polls: the create-profiles flow follows `SafariProfiles`, which
/// reads Safari's profiles again when its Settings closes, and the store, whose copies report when Side Tabs comes on.
@Observable
final class ArcImportModel {
    enum Phase: Equatable {
        case reading
        case read(ArcSidebar)
        /// Arc was saving its file each time it was read.
        case saving
        /// A file the reader doesn't recognise: nothing can be imported from it.
        case unreadable
        /// Arc's file has gone.
        case missing
        case importing
        /// `backup`: the copy of state.json made first; nil when there was none to copy.
        case imported(ArcImport.Outcome, backup: URL?)
        /// state.json couldn't be backed up, so nothing was imported.
        case failed
    }

    /// A pick in a space's menu.
    enum Pick: Hashable {
        case skip
        case profile(UUID)
    }

    /// Where a space goes as things stand.
    enum Choice: Equatable {
        case skip
        case profile(SafariProfile)
        /// Picked, but the profile is no longer ready (Side Tabs went off in it): Import waits.
        case notReady(SafariProfile)
        /// Waiting for a profile being created for it (`creating`): Import waits.
        case awaiting
    }

    /// Why a profile can't be picked yet.
    enum NotReady: Equatable {
        /// Its extension copy is known, but isn't running: Side Tabs is off in it.
        case off
        /// No window of it has been matched to an extension copy yet.
        case unmatched
    }

    /// The answer to "Create Safari profiles for these first?".
    enum CreateAnswer: Equatable {
        case unasked
        case declined
        case creating
    }

    private(set) var phase: Phase = .reading
    /// What the user picked in each space's menu, by Arc's id for the space. A space with no pick starts on the
    /// profile named after it once that's ready.
    private(set) var picks: [String: Pick] = [:]
    private(set) var createAnswer: CreateAnswer = .unasked
    /// The spaces "Create Safari profiles" is waiting on, by id.
    private(set) var awaiting: Set<String> = []
    /// The new profile a window is being opened in, so its copy can be matched.
    private(set) var opening: UUID?
    /// The profiles that can be picked (`SafariProfiles.isReady`). Kept here and set only when it changes, so the
    /// window doesn't redraw for every tab change the extension reports.
    private(set) var readyIDs: Set<UUID> = []

    @ObservationIgnored private let profiles: SafariProfiles
    @ObservationIgnored private let store: TabStore
    /// Brings the import window back in front once the new profiles' windows are open.
    @ObservationIgnored var bringForward: () -> Void = {}
    @ObservationIgnored private var reads = 0
    @ObservationIgnored private var stopped = false
    /// The profiles there were when "Create Safari profiles" began. Any other is new.
    @ObservationIgnored private var profilesBefore: Set<UUID> = []
    /// New profiles a window has been opened in, or is queued to be.
    @ObservationIgnored private var windowsOpened: Set<UUID> = []
    @ObservationIgnored private var toOpen: [UUID] = []
    /// Gives up waiting for a new profile's copy to report after its window opened, and moves on to the next.
    @ObservationIgnored private var openingTimeout: DispatchWorkItem?
    @ObservationIgnored private let log = Logger(subsystem: SideTabsBridge.appBundleIdentifier, category: "arc-import")

    /// How long a new profile's window is given for its copy to report before the next window opens.
    static let matchWait: TimeInterval = 4

    init(profiles: SafariProfiles, store: TabStore) {
        self.profiles = profiles
        self.store = store
        track()
    }

    /// The window has closed: nothing more happens for it.
    func stop() {
        stopped = true
        openingTimeout?.cancel()
        openingTimeout = nil
        toOpen = []
        opening = nil
    }

    // MARK: - Reading Arc's file

    /// Reads Arc's file, off the main thread. When the window opens, and on Refresh.
    func read() {
        reads += 1
        let read = reads
        phase = .reading
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { ArcFile.read() }.value
            guard let self, !self.stopped, read == self.reads else { return }
            self.show(result)
        }
    }

    private func show(_ result: ArcFileRead) {
        switch result {
        case .read(let sidebar):
            let folders = sidebar.spaces.reduce(0) { $0 + $1.folderCount }
            let items = sidebar.spaces.reduce(0) { $0 + $1.pinnedItemCount }
            log.notice("read Arc's file: \(sidebar.spaces.count) spaces, \(items) pinned items, \(folders) folders")
            // Picks for spaces that are gone go too.
            let ids = Set(sidebar.spaces.map(\.id))
            picks = picks.filter { ids.contains($0.key) }
            awaiting = awaiting.intersection(ids)
            phase = .read(sidebar)
        case .saving:
            log.notice("Arc's file changed between reads: Arc is saving it")
            phase = .saving
        case .unreadable(let why):
            log.notice("Arc's file couldn't be read: \(why, privacy: .public)")
            phase = .unreadable
        case .missing:
            log.notice("Arc's file isn't there")
            phase = .missing
        }
    }

    var sidebar: ArcSidebar? {
        if case .read(let sidebar) = phase { return sidebar }
        return nil
    }

    // MARK: - Profiles

    /// Safari's profiles, in Safari's order.
    var safariProfiles: [SafariProfile] { profiles.profiles }

    func isReady(_ profile: SafariProfile) -> Bool { readyIDs.contains(profile.id) }

    func notReady(_ profile: SafariProfile) -> NotReady? {
        guard !isReady(profile) else { return nil }
        return profile.key == nil ? .unmatched : .off
    }

    /// The profiles that can't be picked yet, for the list that says why.
    var profilesNotReady: [SafariProfile] {
        safariProfiles.filter { !isReady($0) }
    }

    private var profileNames: [(id: UUID, name: String)] {
        safariProfiles.map { ($0.id, $0.name) }
    }

    /// The profile named after the space: the only one with its name, ready or not.
    func namesake(of space: ArcSidebar.Space) -> SafariProfile? {
        guard let id = ArcImport.namesake(of: space.name, among: profileNames) else { return nil }
        return safariProfiles.first { $0.id == id }
    }

    /// Where the space goes as things stand.
    func choice(for space: ArcSidebar.Space) -> Choice {
        switch picks[space.id] {
        case .skip?:
            return .skip
        case .profile(let id)?:
            guard let profile = safariProfiles.first(where: { $0.id == id }) else { return .skip }
            return isReady(profile) ? .profile(profile) : .notReady(profile)
        case nil:
            if let profile = namesake(of: space), isReady(profile) {
                return .profile(profile)
            }
            return awaiting.contains(space.id) ? .awaiting : .skip
        }
    }

    func pick(_ pick: Pick, for space: ArcSidebar.Space) {
        if case .profile(let id) = pick, let profile = safariProfiles.first(where: { $0.id == id }), !isReady(profile) {
            return
        }
        picks[space.id] = pick
    }

    /// The Safari profile of each space that's going in, by Arc's id for the space.
    var importPicks: [String: ProfileKey] {
        guard let sidebar else { return [:] }
        var result: [String: ProfileKey] = [:]
        for space in sidebar.spaces {
            if case .profile(let profile) = choice(for: space), let key = profile.key {
                result[space.id] = key
            }
        }
        return result
    }

    /// Import is on when at least one space has a ready profile, and none is waiting for one.
    var canImport: Bool {
        guard let sidebar else { return false }
        let choices = sidebar.spaces.map(choice(for:))
        let waiting = choices.contains {
            switch $0 {
            case .awaiting, .notReady: true
            case .skip, .profile: false
            }
        }
        return !waiting && !importPicks.isEmpty
    }

    /// What Import would add, for the line beside it.
    var preview: ArcImport.Outcome {
        guard let sidebar else { return ArcImport.Outcome() }
        let picks = importPicks
        var outcome = ArcImport.Outcome()
        for space in sidebar.spaces where picks[space.id] != nil {
            outcome.pinnedItems += space.pinnedItemCount
            outcome.folders += space.folderCount
        }
        // A folder for each space sharing a profile.
        let shared = Dictionary(grouping: sidebar.spaces.filter { picks[$0.id] != nil && !$0.isEmpty }) { picks[$0.id]! }
        outcome.folders += shared.values.filter { $0.count > 1 }.reduce(0) { $0 + $1.count }
        outcome.favorites = ArcImport.favoritesCount(sidebar, picks: picks)
        outcome.profiles = Set(picks.values).count
        return outcome
    }

    // MARK: - Creating profiles first

    /// The spaces no Safari profile is named after, and that have something to bring in: the ones "Create Safari
    /// profiles for these first?" names.
    var spacesWithoutProfile: [ArcSidebar.Space] {
        guard let sidebar else { return [] }
        return sidebar.spaces.filter { space in
            let hasSomething = !space.isEmpty || !(sidebar.favorites[space.profile] ?? []).isEmpty
            return hasSomething && picks[space.id] == nil && !ArcImport.hasNamesake(space.name, among: profileNames)
        }
    }

    /// Whether to ask "Create Safari profiles for these first?".
    var asksToCreate: Bool { createAnswer == .unasked && !spacesWithoutProfile.isEmpty }

    /// No: those spaces stay on Don't import, unless the user picks a profile for them.
    func declineCreating() {
        createAnswer = .declined
    }

    /// Yes: opens Safari's Manage Profiles, where the user adds the profiles and ticks Side Tabs in each one's
    /// Extensions tab. When Safari's Settings closes, `SafariProfiles` reads the profiles again; each new one gets a
    /// window, so its copy can be matched, and each space is checked off as its profile becomes ready.
    func createProfiles() {
        let spaces = spacesWithoutProfile
        guard !spaces.isEmpty else { return }
        if createAnswer != .creating {
            profilesBefore = Set(safariProfiles.map(\.id))
        }
        createAnswer = .creating
        awaiting.formUnion(spaces.map(\.id))
        log.notice("creating profiles for \(spaces.count) Arc spaces: opening Manage Profiles")
        profiles.newProfile()
    }

    /// Opens Manage Profiles again, while waiting.
    func openManageProfiles() {
        profiles.newProfile()
    }

    /// Stops waiting: the spaces still waiting go to Don't import.
    func stopWaiting() {
        guard let sidebar else { return }
        for space in sidebar.spaces where choice(for: space) == .awaiting {
            picks[space.id] = .skip
        }
        awaiting = []
        createAnswer = .declined
    }

    /// Whether the space is one "Create Safari profiles" is waiting on, or was.
    func isBeingCreated(_ space: ArcSidebar.Space) -> Bool {
        createAnswer == .creating && awaiting.contains(space.id)
    }

    /// Follows Safari's profiles and whether they're ready, from when the window opens until it closes.
    private func track() {
        let ready = withObservationTracking {
            Set(profiles.profiles.filter(profiles.isReady).map(\.id))
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    self.track()
                }
            }
        }
        if ready != readyIDs {
            readyIDs = ready
        }
        profilesChanged()
    }

    /// Safari's profiles, or whether Side Tabs is on in them, changed.
    private func profilesChanged() {
        guard createAnswer == .creating else { return }
        for profile in safariProfiles where !profilesBefore.contains(profile.id) && !isReady(profile)
            && windowsOpened.insert(profile.id).inserted {
            toOpen.append(profile.id)
        }
        if let opening, let profile = safariProfiles.first(where: { $0.id == opening }), isReady(profile) {
            log.notice("a new profile is ready")
            finishOpening(opening)
        } else if opening == nil {
            openNext()
        }
    }

    /// Opens a window in the next new profile (File → New Window), so the profile's copy is matched to it.
    private func openNext() {
        guard opening == nil, !stopped else { return }
        while let id = toOpen.first {
            toOpen.removeFirst()
            guard let profile = safariProfiles.first(where: { $0.id == id }), !isReady(profile) else { continue }
            opening = id
            log.notice("opening a window in a new profile")
            let started = profiles.beginSwitch(to: profile) { [weak self] cameForward in
                guard let self, self.opening == id else { return }
                guard cameForward else {
                    self.finishOpening(id)
                    return
                }
                // Its copy reports the window within moments when Side Tabs is on in it; profilesChanged moves on then.
                let timeout = DispatchWorkItem { [weak self] in self?.finishOpening(id) }
                self.openingTimeout = timeout
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.matchWait, execute: timeout)
            }
            if !started {
                opening = nil
                continue
            }
            return
        }
    }

    private func finishOpening(_ id: UUID) {
        guard opening == id else { return }
        openingTimeout?.cancel()
        openingTimeout = nil
        opening = nil
        openNext()
        if opening == nil {
            // Every new profile has had its window: back to the preview, to see what's checked off.
            bringForward()
        }
    }

    /// Opens a window of the profile, so its copy can be matched: for a profile that isn't ready yet.
    func openWindow(of profile: SafariProfile) {
        profiles.beginSwitch(to: profile)
    }

    /// Takes the user to where they turn Side Tabs on in the profile, as the sidebar's row does.
    func turnOnSideTabs(in profile: SafariProfile) {
        profiles.turnOnSideTabs(profile.id)
    }

    // MARK: - Importing

    /// Backs up state.json off the main thread, then adds the preview's spaces in one change and saves. Uses what
    /// the preview read, never the file again.
    func runImport() {
        guard let sidebar, canImport else { return }
        let picks = importPicks
        let stateURL = store.stateFileURL
        let name = ArcImport.backupName(at: Date())
        phase = .importing
        Task { [weak self] in
            let backup = await Task.detached(priority: .userInitiated) {
                Result { try ArcImport.backUp(stateAt: stateURL, as: name) }
            }.value
            guard let self else { return }
            switch backup {
            case .failure(let error):
                self.log.error("didn't import from Arc: state.json couldn't be backed up: \(error.localizedDescription, privacy: .public)")
                self.phase = .failed
            case .success(let copy):
                var outcome = ArcImport.Outcome()
                self.store.importIntoLists { outcome = ArcImport.apply(sidebar, picks: picks, to: &$0) }
                self.log.notice("imported from Arc into \(outcome.profiles) profiles: \(outcome.pinnedItems) pinned items, \(outcome.folders) folders, \(outcome.favorites) favorites; backed up first: \(copy != nil)")
                self.phase = .imported(outcome, backup: copy)
            }
        }
    }
}
