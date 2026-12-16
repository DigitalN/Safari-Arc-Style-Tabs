import AppKit
import Observation
import SafariServices
import os
import os.log

/// Safari's profiles for the sidebar's bottom bar (#33): one button per profile, which one the front
/// window is in, switching in place, and whether Side Tabs is off in the front window's profile.
///
/// - **The list** comes from File → New Window, read at launch, when Safari launches, when a window of
///   a profile the list doesn't have appears, and when Settings closes. No timer. It's kept in
///   profiles.json, so the bar is right at launch.
/// - **The front window's profile** comes from its toolbar's profile button, which is there in every
///   profile, including ones where Side Tabs is off, and in no private window.
/// - **Each profile's extension copy** is learned when the docked window, whose profile is known, is
///   listed by exactly one copy.
///
/// Nothing here waits for Safari: ProfileReader and ProfileSwitcher do their Accessibility calls on
/// their own queue, and this class uses the answers when they arrive.
///
/// "Minimize other profiles' windows" (#42) is MinimizeOtherProfiles', which this tells about the docked
/// window, and whose switches (the Dock icon, a closed tab reopening) run here like the buttons'.
@Observable
final class SafariProfiles {
    /// In Safari's order, the order of File → New Window, which a switch finds a profile's item by. What the bar shows
    /// is `ordered`.
    private(set) var profiles: [SafariProfile] {
        didSet { followSafari() }
    }
    /// The user's order (#88): nil until they move a profile. Kept up to date with `profiles` as Safari's profiles
    /// change (ProfileOrder).
    private(set) var order: [ProfileOrder.Place]? = nil
    /// The profiles in the order the buttons, the dropdown's menu, swipe and Settings show them: the user's, else
    /// Safari's.
    var ordered: [SafariProfile] { ProfileOrder.arranged(profiles, by: order) }
    /// The docked window's profile. Nil for a private window, and while it isn't known.
    private(set) var dockedProfileID: UUID?
    /// The front window's profile while Side Tabs is off in it: the sidebar shows a row to turn it on.
    private(set) var profileToTurnOn: SafariProfile? {
        didSet {
            if store.profileToTurnOn != profileToTurnOn?.id { store.profileToTurnOn = profileToTurnOn?.id }
        }
    }
    /// The profiles Side Tabs was found off in the last time their window was in front, since launch: a swipe's page
    /// for one shows the row to turn it on while it still has no live copy (#72).
    @ObservationIgnored private var knownOff: Set<UUID> = []
    /// A switch that Safari hasn't shown yet. Its button is highlighted meanwhile.
    private var pendingSwitch: PendingSwitch?

    private struct PendingSwitch: Equatable {
        let id: UUID
        let at: Date
        /// After this, the highlight goes back to following Safari.
        static let lifetime: TimeInterval = 3
    }

    /// The button to highlight: the profile being switched to, else the front window's.
    var highlightedID: UUID? { pendingSwitch?.id ?? dockedProfileID }

    /// With one profile, only the + shows.
    var showsButtons: Bool { profiles.count > 1 }

    /// The profiles whose ids are known, by `ProfileKey.rawValue`, with their names: what Sync matches another Mac's
    /// profiles to, and saves with each profile's lists (decision 5).
    var syncNames: [String: String] {
        Dictionary(profiles.compactMap { profile in profile.key.map { ($0.rawValue, profile.name) } }, uniquingKeysWith: { first, _ in first })
    }

    @ObservationIgnored private let tracker: SafariTracker
    @ObservationIgnored private let store: TabStore
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let reader = ProfileReader()
    @ObservationIgnored private lazy var minimizer = WindowMinimizer(reader: reader)
    @ObservationIgnored private lazy var switcher = ProfileSwitcher(reader: reader, minimizer: minimizer)
    /// "Minimize other profiles' windows" (#42).
    @ObservationIgnored private lazy var minimizing = MinimizeOtherProfiles(
        host: self, settings: settings, tracker: tracker, store: store, reader: reader, minimizer: minimizer
    )
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let log = Logger(subsystem: SideTabsBridge.appBundleIdentifier, category: "profiles")

    /// When Side Tabs started listening. Copies already running send a heartbeat within 5 s, so until
    /// a little after that, or after Safari launches, a copy not listing the docked window says nothing
    /// (#41's settling). Whether Side Tabs is off in a profile waits longer, for the store's
    /// `copiesHaveHadTheirChance` (#45).
    @ObservationIgnored private var startedAt = Date()
    private static let listenGrace: TimeInterval = 6

    // The docked window, as last read.
    @ObservationIgnored private var dockedWindow: AXUIElement?
    @ObservationIgnored private var dockedNumber: Int?
    @ObservationIgnored private var dockedToolbar: ToolbarProfile = .unknown
    @ObservationIgnored private var dockedOpenSince: Date?
    /// `dockedProfileID` is the docked window's. False from a change of window until the new one's
    /// toolbar has been read: meanwhile the highlight stays, but nothing is learned or decided from it.
    @ObservationIgnored private var dockedResolved = false
    @ObservationIgnored private var toolbarRetries = 0
    /// When each window was first seen, by number, for the off rule.
    @ObservationIgnored private var windowFirstSeen: [Int: Date] = [:]
    /// Safari's windows as last read, with their toolbars and titles, by number: the docked one's as it was last
    /// read too. For learning symbols, and telling profiles apart by the symbols other windows show (#46).
    @ObservationIgnored private var knownWindows: [ToolbarWindow] = []
    /// `knownWindows` came from a read of every window, since Safari launched: windows can be counted from it.
    @ObservationIgnored private var knownWindowsComplete = false
    /// The docked window's profile is only a guess, by elimination or ⌘N: no symbol is learned from it (#46).
    @ObservationIgnored private var dockedGuessed = false
    /// The docked profile (its id, or "private") that `dockedLikeWindowCount` was counted for: a count for another
    /// profile's windows says nothing about this one's (#57).
    @ObservationIgnored private var likeWindowsCountedFor: String?
    /// When the cached toolbars were last forgotten because a profile's symbol changed (#46).
    @ObservationIgnored private var symbolChangeReadAt: Date?
    /// The position of the menu item with ⌘N, from a menu read made while `window` was docked.
    @ObservationIgnored private var newWindowShortcut: (window: Int, position: Int)?
    /// Toolbar profiles already looked up in the menu since it last changed, so a name the menu
    /// doesn't have doesn't make Side Tabs read it on every window change.
    @ObservationIgnored private var lookedUp: Set<String> = []
    /// Settings (or another window that isn't a browser window) had focus last time Safari said.
    @ObservationIgnored private var settingsFocused = false
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private var offCheck: DispatchWorkItem?
    @ObservationIgnored private var workspaceTokens: [NSObjectProtocol] = []

    // Reading the menu (#40).
    /// When each profile a read lacked, with nothing else showing it, was first missed.
    @ObservationIgnored private var missingSince: [UUID: Date] = [:]
    /// The next read after one that didn't agree with what else is known, and how many came before it.
    @ObservationIgnored private var rereadWork: DispatchWorkItem?
    @ObservationIgnored private var rereadStep = 0
    private static let rereadDelays: [TimeInterval] = [0.5, 1, 2, 4]
    /// A read for when the start-up grace is over, if one is waiting to drop a profile.
    @ObservationIgnored private var graceWork: DispatchWorkItem?
    /// When Safari last launched while Side Tabs was running.
    @ObservationIgnored private var safariLaunchedAt: Date?
    /// For this long after Side Tabs starts or Safari launches, no profile is dropped: the menu and the
    /// extension copies may not all be there yet.
    private static let dropGrace: TimeInterval = 10
    /// The keys of profiles kept because their copy was live while the menu lacked them. When one goes
    /// quiet, the menu is read again.
    @ObservationIgnored private var keysKeptForCopies: Set<ProfileKey> = []
    /// Of those, the ones whose copy listed a window when the menu was last read for it: a copy that starts listing
    /// one may be a second button's for a profile the menu has (#46), and the menu is read again once for it.
    @ObservationIgnored private var keysKeptListingWindows: Set<ProfileKey> = []

    /// The docked window's tabs from its tab bar, while its profile's copy can't see it (#41).
    @ObservationIgnored let unseenTabs: UnseenWindowTabs

    // What the sidebar shows while a switch's window comes back from the Dock (#44, TabStore.switchPreview).
    /// The newest switch's preview id: a target picked for an older one is ignored.
    @ObservationIgnored private var latestPreview = 0
    /// The docked window when the preview began: another one coming to the front ends it.
    @ObservationIgnored private var previewDockedNumber: Int?
    /// How long after the click a minimized switch target lands: from the Dock's minimize effect (read off the
    /// main thread) until switches have measured it. The sidebar's fade-in ends then.
    @ObservationIgnored private var arrivalEstimate = SwitchPreviewRules.arrivalEstimate(minimizeEffect: nil)
    /// The minimize effect the estimate is for; a new one starts it over.
    @ObservationIgnored private var minimizeEffect: String??
    /// A one-off look when the docked window has been open long enough to call it unseen.
    @ObservationIgnored private var settleCheck: DispatchWorkItem?

    init(tracker: SafariTracker, store: TabStore, settings: AppSettings, fileURL: URL = ProfilesFile.defaultURL) {
        self.tracker = tracker
        self.store = store
        self.settings = settings
        self.fileURL = fileURL
        let file = ProfilesFile.read(from: fileURL)
        profiles = file.profiles
        order = ProfileOrder.merged(file.order, with: file.profiles)
        unseenTabs = UnseenWindowTabs(tracker: tracker, store: store)
    }

    // MARK: - Lifecycle

    /// Watches for a click on Safari's Dock icon, for "Minimize other profiles' windows" (#42). Nil until
    /// wired; set it before `start`.
    var dockIconWatcher: (any SafariDockIconWatching)? {
        get { minimizing.dockIconWatcher }
        set { minimizing.dockIconWatcher = newValue }
    }

    /// What holds Safari back now (asleep, the screen locked and the like), for the Dock icon rule, which isn't armed
    /// meanwhile (#54). Set it before `start`.
    var currentHolds: (() -> Set<CopySilence.Hold>)? {
        get { minimizing.currentHolds }
        set { minimizing.currentHolds = newValue }
    }

    /// Something holding Safari back started or ended: the Dock icon rule is looked at again (#54).
    func holdsMayHaveChanged() {
        minimizing.holdsChanged()
    }

    /// Call after the tracker has started.
    func start() {
        startedAt = Date()
        // Safari may have launched just now and started Side Tabs itself (the extension's first message opens it):
        // the grace for restored windows counts from Safari's launch either way (#57).
        safariLaunchedAt = NSRunningApplication.runningApplications(withBundleIdentifier: SafariTracker.safariBundleID)
            .compactMap(\.launchDate).max()
        minimizing.start()
        store.switchProfileFirst = { [weak self] profile, then in
            self?.minimizing.switchBeforeReopening(profileKey: profile, then: then) ?? false
        }
        tracker.onWindowChange = { [weak self] in self?.dockedWindowChanged() }
        tracker.onNotification = { [weak self] name, element in self?.safariNotified(name, element: element) }

        let center = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == SafariTracker.safariBundleID else { return }
            MainActor.assumeIsolated {
                self?.safariLaunchedAt = Date()
                self?.minimizing.safariLaunched()
                // The tracker attaches half a second after launch; the menus take a moment longer.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.readMenu(because: "Safari launched", attempts: 5)
                }
            }
        })
        workspaceTokens.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == SafariTracker.safariBundleID else { return }
            MainActor.assumeIsolated { self?.safariQuit() }
        })

        observeStore()
        refreshArrivalEstimate()
        unseenTabs.start()
        // The docked window's toolbar first, on the reader's queue: until it's read the sidebar can't tell which
        // profile's copy to show (#57), and the menu and every other window take longer.
        dockedWindowChanged()
        readMenu(because: "launch", attempts: 3)
    }

    /// Writes profiles.json, and the list of windows Side Tabs minimized, now if a change is waiting to be
    /// saved. For when the app quits.
    func saveIfNeeded() {
        minimizing.saveIfNeeded()
        guard saveWork != nil else { return }
        save()
    }

    private func save() {
        saveWork?.cancel()
        saveWork = nil
        do {
            try ProfilesFile.save(profiles, order: order, to: fileURL)
        } catch {
            log.error("could not save profiles.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // MARK: - The user's order (#88)

    /// A profile's place for the log, from its position in Safari's order (File → New Window, from 0): that position,
    /// and its place in the bar when the user's order puts it elsewhere, as "2 (bar 0)". Never its name.
    func logPlace(_ position: Int) -> String {
        guard profiles.indices.contains(position) else { return String(position) }
        let id = profiles[position].id
        guard let bar = ordered.firstIndex(where: { $0.id == id }), bar != position else { return String(position) }
        return "\(position) (bar \(bar))"
    }

    /// The same for the profile `id`; "?" if it isn't known.
    func logPlace(_ id: UUID) -> String {
        profiles.firstIndex { $0.id == id }.map(logPlace) ?? "?"
    }

    /// A profile added goes at the end, one deleted drops out, and one whose extension copy turns out to be another
    /// place's moves there. Saved with the change to `profiles` that caused it.
    private func followSafari() {
        let merged = ProfileOrder.merged(order, with: profiles)
        if merged != order { order = merged }
    }

    /// Move Left (-1) and Move Right (1) on a profile button.
    func canMove(_ profile: SafariProfile, by offset: Int) -> Bool {
        ProfileOrder.canMove(profile.id, by: offset, in: ordered)
    }

    func move(_ profile: SafariProfile, by offset: Int) {
        guard let moved = ProfileOrder.moving(profile.id, by: offset, in: ordered) else { return }
        setOrder(moved)
    }

    /// A drag in Settings → Profiles' list, which shows `ordered`.
    func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        setOrder(ProfileOrder.moving(fromOffsets: offsets, toOffset: destination, in: ordered))
    }

    private func setOrder(_ moved: [UUID]) {
        // Dropped where it was: nothing changes, and Safari's order isn't fixed in place by it.
        guard moved != ordered.map(\.id) else { return }
        order = ProfileOrder.reordered(order, to: moved, profiles: profiles)
        // The bar from left to right, as positions in Safari's order.
        let bar = moved.compactMap { id in profiles.firstIndex { $0.id == id } }.map(String.init).joined(separator: " ")
        log.notice("the profiles' order changed: the bar shows \(bar, privacy: .public)")
        scheduleSave()
    }

    private func safariQuit() {
        let reader = reader
        reader.queue.async { reader.forget() }
        minimizing.safariQuit()
        store.endSwitchPreview(because: "Safari quit")
        windowFirstSeen = [:]
        knownWindows = []
        knownWindowsComplete = false
        newWindowShortcut = nil
        settingsFocused = false
        pendingSwitch = nil
        // Reads made while it quit say nothing; the next launch starts over.
        rereadWork?.cancel()
        rereadWork = nil
        graceWork?.cancel()
        graceWork = nil
        missingSince = [:]
        keysKeptForCopies = []
        keysKeptListingWindows = []
        safariLaunchedAt = nil
    }

    /// Changes to the store's snapshots or the docked window's title can tell which copy lists the
    /// docked window, and whether Side Tabs is on in its profile.
    private func observeStore() {
        withObservationTracking {
            _ = store.snapshots
            _ = store.dockedWindowTitle
            // A copy going quiet changes no snapshot, but can turn its profile off.
            _ = store.liveInstances
            // Nor does the time the copies have to speak running out, after Side Tabs starts or Safari
            // launches (#45).
            _ = store.copiesHaveHadTheirChance
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !self.keysKeptForCopies.subtracting(self.keysKeptListingWindows).isDisjoint(with: self.keysListingWindows) {
                        // The copy of a profile the menu lacked lists a window now: a second button's, perhaps (#46).
                        self.keysKeptListingWindows.formUnion(self.keysKeptForCopies.intersection(self.keysListingWindows))
                        self.readMenu(because: "the extension copy of a profile the menu lacked lists a window")
                    }
                    if !self.keysKeptForCopies.isEmpty, !self.keysKeptForCopies.isSubset(of: self.liveKeys) {
                        // A profile the menu lacked was kept for its copy, which has now gone quiet.
                        self.keysKeptForCopies = []
                        self.readMenu(because: "the extension copy of a profile the menu lacked went quiet")
                    }
                    if let id = self.dockedProfileID, self.dockedResolved {
                        if self.sharesItsName(id) {
                            // Its copy may now tell it from another profile of the name, over a guess or a symbol (#46).
                            self.resolveDocked(again: true)
                        } else {
                            self.learn(about: id)
                        }
                    } else if case .profile = self.dockedToolbar {
                        // Profiles sharing a name may now be told apart by the copy listing the window.
                        self.resolveDocked()
                    }
                    self.evaluateOff()
                    // A copy's first snapshot starts the docked window's settling (#57).
                    self.tellStoreWhetherSettled()
                    self.observeStore()
                }
            }
        }
    }

    // MARK: - The menu

    var application: (element: AXUIElement, pid: pid_t)? {
        guard tracker.isTrusted, let app = tracker.app, !app.isTerminated else { return nil }
        return (AXUIElementCreateApplication(app.processIdentifier), app.processIdentifier)
    }

    // MARK: - Reads nobody waits on (#51)

    /// The background reads on the reader's queue, by kind, from when they're queued until they start.
    @ObservationIgnored private let queuedReads = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    /// A read nobody is waiting on, on the reader's queue (#51): skipped while the same one (`key`) is queued and
    /// hasn't started, and stepping aside, to the back of the queue, while a switch asked for after it waits there.
    /// So a click never waits behind it.
    func backgroundRead(_ key: String, _ work: @escaping @Sendable () -> Void) {
        guard queuedReads.withLock({ $0.insert(key).inserted }) else { return }
        Self.runAside(key, queued: queuedReads, reader: reader, switcher: switcher, minimizer: minimizer, work)
    }

    /// Forgets every window's toolbar, the reader's cache and its mirror, when a profile's name or symbol may have
    /// changed (#51 review). The mirror says nothing from now until the forget has run on the reader's queue, and reads
    /// still queued no longer count as duplicates: every read asked for after this, `backgroundRead` or not, runs
    /// after the forget and reads the toolbars afresh. Always forget through this: the reader's own forget is
    /// `carryOutForgetToolbars()`, for this alone.
    ///
    /// `knownWindows` no longer counts as a read of every window either (#46, #57): until the next one, a change of
    /// docked profile isn't counted from windows read before the forget.
    func forgetToolbars() {
        knownWindowsComplete = false
        let reader = reader
        reader.forgetComing()
        queuedReads.withLock { $0.removeAll() }
        reader.queue.async { reader.carryOutForgetToolbars() }
    }

    /// Also waits while a sweep's set is playing its animation (#51, after the 1.4.2 live test): Safari answers nothing
    /// then, and a read would hold the queue for its whole timeout. It runs between the sweep's steps, or once it's done.
    nonisolated private static func runAside(_ key: String, queued: OSAllocatedUnfairLock<Set<String>>, reader: ProfileReader,
                                             switcher: ProfileSwitcher, minimizer: WindowMinimizer, after delay: TimeInterval = 0,
                                             _ work: @escaping @Sendable () -> Void) {
        let attempt: @Sendable () -> Void = {
            if switcher.hasPendingSwitch {
                // The switch was queued after this: let it go first.
                runAside(key, queued: queued, reader: reader, switcher: switcher, minimizer: minimizer, work)
                return
            }
            if minimizer.isSetInProgress {
                runAside(key, queued: queued, reader: reader, switcher: switcher, minimizer: minimizer, after: StepTiming.busyRetry, work)
                return
            }
            queued.withLock { _ = $0.remove(key) }
            work()
        }
        // In order with the work queued after it (a forget, a switch), unless it's waiting out an animation.
        if delay > 0 {
            reader.queue.asyncAfter(deadline: .now() + delay, execute: attempt)
        } else {
            reader.queue.async(execute: attempt)
        }
    }

    /// Reads the File menu and every window's profile, off the main thread, and checks the one against
    /// the other (`menuRead`). `trigger`: something happened that may have changed the profiles, which
    /// starts the reads again from the shortest wait; reads again after one that didn't agree aren't.
    private func readMenu(because reason: String, attempts: Int = 1, trigger: Bool = true, again: Int = 0) {
        guard let app = application else { return }
        if trigger {
            rereadWork?.cancel()
            rereadWork = nil
            rereadStep = 0
        }
        let window = dockedNumber
        let reader = reader
        let element = app.element
        let pid = app.pid
        backgroundRead("menu") { [weak self] in
            let reading = reader.readMenu(application: element)
            // What the windows say, to check the read against. Each window's profile is read once and
            // kept, so this is cheap after the first time, and the first switch after a launch is quick.
            let windows = reading != nil ? reader.windows(application: element).map {
                ToolbarWindow(number: $0.number, toolbar: $0.toolbar, title: $0.title)
            } : []
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let label = again > 0 ? "\(reason), read again \(again)" : reason
                    // Safari quit, or quit and launched again, while this was read: it says nothing now.
                    guard let current = self.tracker.app, !current.isTerminated, current.processIdentifier == pid else {
                        self.log.notice("ignoring a read of File → New Window from before Safari quit (\(label, privacy: .public))")
                        return
                    }
                    guard let reading else {
                        if attempts > 1 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                                self?.readMenu(because: reason, attempts: attempts - 1, trigger: false, again: again)
                            }
                        } else {
                            self.log.notice("couldn't read File → New Window (\(label, privacy: .public))")
                            self.scheduleReread(because: reason)
                        }
                        return
                    }
                    self.menuRead(reading, windows: windows, because: label, baseReason: reason, window: window)
                }
            }
        }
    }

    /// Takes a read of the menu, checked against the open windows and the live extension copies
    /// (`ProfileList.update`): a read that comes up short never takes a button away, and is read again
    /// with back-off; a profile goes only when two reads agree and nothing else shows it.
    private func menuRead(_ reading: ProfileReader.MenuReading, windows: [ToolbarWindow], because label: String, baseReason: String, window: Int?) {
        let now = Date()
        let toolbars = windows.map(\.toolbar)
        knownWindows = windows
        let startedAt = max(self.startedAt, safariLaunchedAt ?? .distantPast)
        let starting = now.timeIntervalSince(startedAt) < Self.dropGrace
        let before = profiles
        let update = ProfileList.update(
            before, read: reading.profiles,
            evidence: ProfileEvidence(toolbars: toolbars, liveKeys: liveKeys, keysListingWindows: keysListingWindows),
            missingSince: missingSince, now: now, mayDrop: !starting
        )
        missingSince = update.missingSince
        keysKeptForCopies = Set(update.keptForCopies.compactMap { id in before.first { $0.id == id }?.key })
        keysKeptListingWindows = keysKeptForCopies.intersection(keysListingWindows)
        let changed = update.profiles != before
        if !update.merged.isEmpty {
            // The profile a second button copied keeps its own place, not the duplicate's (#46).
            order = ProfileOrder.forgetting(update.merged, in: order)
        }
        if changed {
            profiles = update.profiles
            lookedUp = []
            scheduleSave()
        }

        // ⌘N's item, among the profiles the read listed, as a position in `profiles`: Safari's order, which
        // `ProfileRules.resolve` matches it against. Not the bar's order (`ordered`, #88).
        let shortcut = reading.profiles.firstIndex(where: \.hasNewWindowShortcut)
        if let window, let shortcut {
            let notRead = Set(update.keptForWindows + update.keptForCopies + update.awaitingSecondRead + update.addedFromWindows)
            let listed = profiles.indices.filter { !notRead.contains(profiles[$0].id) }
            if listed.indices.contains(shortcut) {
                newWindowShortcut = (window, listed[shortcut])
            }
        }
        let defaultPosition = reading.profiles.firstIndex(where: \.isDefault).map(String.init) ?? "none"
        log.notice("read File → New Window (\(label, privacy: .public)) in \(reading.milliseconds) ms: \(reading.profiles.count) profiles, default at \(defaultPosition, privacy: .public), ⌘N at \(shortcut.map(String.init) ?? "none", privacy: .public)\(changed ? "; the list changed" : "", privacy: .public)")
        for id in update.merged {
            guard let from = before.firstIndex(where: { $0.id == id }), let key = before[from].key,
                  let to = profiles.firstIndex(where: { $0.key == key }) else { continue }
            log.notice("profile \(from) was a second button for profile \(self.logPlace(to), privacy: .public), from a changed icon: it goes, and its extension copy is that profile's")
        }
        if !update.agrees || reading.profiles.count < before.count {
            func positions(_ ids: [UUID], in list: [SafariProfile]) -> String {
                let found = ids.compactMap { id in list.firstIndex { $0.id == id } }
                return found.isEmpty ? "none" : found.map(String.init).joined(separator: " ")
            }
            log.notice("""
                the read lists fewer profiles than are known (\(before.count) before, \(self.profiles.count) now): \
                kept for open windows: \(positions(update.keptForWindows, in: before), privacy: .public); \
                kept for live extension copies: \(positions(update.keptForCopies, in: before), privacy: .public); \
                kept until a second read agrees: \(positions(update.awaitingSecondRead, in: before), privacy: .public); \
                added from open windows: \(positions(update.addedFromWindows, in: self.profiles), privacy: .public); \
                dropped: \(positions(update.removed, in: before), privacy: .public). \
                File menu: \(reading.shape, privacy: .public)
                """)
        } else {
            // The same, without names, for a live test to see how Safari lays the menu out
            // (`log show --info`).
            log.info("File menu: \(reading.shape, privacy: .public)")
        }

        if update.agrees {
            rereadWork?.cancel()
            rereadWork = nil
            rereadStep = 0
        } else {
            scheduleReread(because: baseReason)
        }
        if !update.awaitingSecondRead.isEmpty, starting, graceWork == nil {
            // Nothing is dropped while starting up; look again once that's over.
            let work = DispatchWorkItem { [weak self] in
                self?.graceWork = nil
                self?.readMenu(because: "after starting up")
            }
            graceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.dropGrace - now.timeIntervalSince(startedAt) + 0.2, execute: work)
        }
        resolveDocked()
        windowsRead(windows)
    }

    /// Reads again after a read that didn't agree with what else is known: after 0.5, 1, 2 and 4 s, then
    /// not until something happens that may change the profiles.
    private func scheduleReread(because reason: String) {
        guard rereadWork == nil, rereadStep < Self.rereadDelays.count else { return }
        let delay = Self.rereadDelays[rereadStep]
        rereadStep += 1
        let step = rereadStep
        let work = DispatchWorkItem { [weak self] in
            self?.rereadWork = nil
            self?.readMenu(because: reason, trigger: false, again: step)
        }
        rereadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The profiles of the extension copies sending heartbeats.
    /// A copy that has just replaced another and hasn't sent its snapshot yet counts too (#57).
    private var liveKeys: Set<ProfileKey> {
        Set(store.liveCopyProfiles.values)
    }

    /// The live copies that list a window that isn't private (#46).
    private var keysListingWindows: Set<ProfileKey> {
        Set(store.liveSnapshots.values.filter { $0.windows.contains { !$0.incognito } }.map { ProfileKey(snapshotProfile: $0.profile) })
    }

    /// Reads the menu for a toolbar profile the list couldn't place: once per profile until the list
    /// changes. The read is checked against the window, and read again with back-off while they disagree;
    /// a profile windows show that the menu doesn't list is added from what its toolbar says.
    private func lookUp(_ toolbar: ToolbarProfile, because reason: String) {
        guard case .profile(let name, let symbol) = toolbar else { return }
        guard lookedUp.insert("\(name)\u{1}\(symbol ?? "")").inserted else { return }
        readMenu(because: reason)
    }

    // MARK: - The docked window

    private func dockedWindowChanged() {
        // Where the current profile's window was, if it's the one going (#42).
        minimizing.dockedWindowChanging(from: tracker.previousReading, profile: dockedResolved ? dockedProfileID : nil)
        let window = tracker.window
        dockedWindow = window
        // Sweeps in progress leave it alone from now on, before its profile is read (#55).
        minimizing.dockedWindowIs(number: window.flatMap { tracker.windowNumber(of: $0) })
        // A window just docked may be one Safari restored without telling its copy (#82).
        store.dockedWindowChanged()
        dockedNumber = nil
        dockedToolbar = .unknown
        dockedResolved = false
        dockedGuessed = false
        toolbarRetries = 0
        // Until the new window's profile is read, the store mustn't prefer the previous one's copy.
        tellStoreDockedProfile()
        unseenTabs.dockedWindowChanged(to: window)
        guard let window else {
            setDocked(nil)
            return
        }
        // A window whose toolbar has been read before resolves here and now, from the mirror of the reader's cache,
        // rather than behind whatever is on the reader's queue, such as a sweep's minimizes: a switch's preview, and
        // the commands held for it, don't wait for those (#51). The tracker's reading is the new window's by now.
        if let number = tracker.windowNumber(of: window), let toolbar = reader.knownToolbar(number) {
            // On the next turn of the main thread, as a read from the queue would arrive, not inside the tracker's
            // own update.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let docked = self.dockedWindow, CFEqual(docked, window) else { return }
                    self.dockedToolbarRead(toolbar, number: number, window: window, isKept: true)
                }
            }
            return
        }
        readDockedToolbar(window)
    }

    /// Tells the store the docked window's profile, so it takes the docked window from that profile's copy
    /// rather than going by the copies' focus reports alone (#36).
    ///
    /// While the profile is known but not its copy, the store gets the copies known to be other profiles', so it never
    /// shows theirs for it (#57).
    private func tellStoreDockedProfile() {
        let profile = dockedResolved ? dockedProfileID.flatMap { id in profiles.first { $0.id == id } } : nil
        let key = profile?.key
        let others = profile != nil && key == nil
            ? Set(profiles.filter { $0.id != profile?.id }.compactMap(\.key?.rawValue))
            : nil
        if let kind = likeWindowsKind, kind != likeWindowsCountedFor {
            // Counted for another profile's windows: counted again at once from the windows as last read, so the store
            // never takes a window of the copy it can't confirm is this one (#57). Unknown until a read of every
            // window, which the store takes as not confirmed.
            if knownWindowsComplete {
                countLikeWindows(from: knownWindows)
            } else if store.dockedLikeWindowCount != nil {
                store.dockedLikeWindowCount = nil
            }
        }
        let othersKnown = others != nil && profiles.allSatisfy { $0.id == profile?.id || $0.key != nil }
        if store.everyOtherProfilesCopyKnown != othersKnown {
            store.everyOtherProfilesCopyKnown = othersKnown
        }
        if store.copiesOfOtherProfiles != others {
            store.copiesOfOtherProfiles = others
        }
        if store.dockedWindowProfile != key?.rawValue {
            store.dockedWindowProfile = key?.rawValue
        }
        tellStoreWhetherSettled()
    }

    /// What `dockedLikeWindowCount` counts for the docked window: "private", its profile's id, or nil while neither is
    /// known.
    private var likeWindowsKind: String? {
        guard dockedResolved else { return nil }
        if dockedToolbar == .noProfileButton, profiles.count > 1 { return "private" }
        return dockedProfileID?.uuidString
    }

    /// Tells the store what it needs to tell a docked window its copy can't see (#41): whether it's private,
    /// and whether it has been open long enough (`ProfileRules.offAfter`, as for the off rule) for its copy to
    /// have reported it. A window opened a moment ago isn't unseen just because its report is on its way.
    private func tellStoreWhetherSettled() {
        settleCheck?.cancel()
        settleCheck = nil
        // A window without a profile button, in a Safari with profiles. Right after a window opens its button
        // may not be there yet, but nothing is decided from this until the window has settled, and by then
        // the toolbar has been read again.
        let isPrivate = dockedResolved && dockedToolbar == .noProfileButton && profiles.count > 1
        if store.dockedWindowIsPrivate != isPrivate {
            store.dockedWindowIsPrivate = isPrivate
        }
        var settled = false
        let key = isPrivate ? .defaultProfile : dockedProfileID.flatMap { id in profiles.first { $0.id == id }?.key }
        // Settled `offAfter` after the latest of: the window was first seen (by any read, not only when docked), the
        // profile's copy sent its first snapshot, and Safari launched plus `listenGrace`, while it reports restored
        // windows (#57). Not before that copy has sent anything: until then nothing can tell it can't see the window.
        if dockedResolved, let key, let reported = store.firstSnapshot(of: key) {
            let now = Date()
            let firstSeen = dockedNumber.flatMap { windowFirstSeen[$0] } ?? dockedOpenSince ?? now
            let settlesAt = ProfileRules.settlesAt(firstSeen: firstSeen, copyFirstSnapshot: reported,
                                                   safariLaunchedAt: safariLaunchedAt, listenGrace: Self.listenGrace) ?? .distantFuture
            settled = now >= settlesAt
            if !settled {
                let work = DispatchWorkItem { [weak self] in
                    self?.tellStoreWhetherSettled()
                    self?.countLikeWindows()
                }
                settleCheck = work
                DispatchQueue.main.asyncAfter(deadline: .now() + settlesAt.timeIntervalSince(now) + 0.05, execute: work)
            }
        }
        if store.dockedWindowSettled != settled {
            store.dockedWindowSettled = settled
        }
    }

    /// Counts Safari's windows like the docked one (of its profile, or private), for the store to tell a
    /// copy that's behind on a title from one that can't see the window (#41). Each window's profile is read
    /// once and kept, so this is cheap.
    private func countLikeWindows() {
        guard let element = application?.element else { return }
        let reader = reader
        backgroundRead("count") { [weak self] in
            let windows = reader.windows(application: element).map {
                ToolbarWindow(number: $0.number, toolbar: $0.toolbar, title: $0.title)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.windowsRead(windows) }
            }
        }
    }

    /// Every window read: what they say about the profiles' symbols, and how many are like the docked one.
    private func windowsRead(_ windows: [ToolbarWindow]) {
        knownWindows = windows
        knownWindowsComplete = true
        // Windows are first seen when a read finds them, not when they're first docked (#57).
        let now = Date()
        for case let number? in windows.map(\.number) where windowFirstSeen[number] == nil {
            windowFirstSeen[number] = now
        }
        if let number = dockedNumber, let read = windows.first(where: { $0.number == number }),
           case .profile = read.toolbar, read.toolbar != dockedToolbar {
            // Read again since the docked toolbar was (after Settings closed, say).
            dockedToolbar = read.toolbar
            resolveDocked()
        } else {
            learnSymbols()
        }
        countLikeWindows(from: windows)
    }

    private func countLikeWindows(from windows: [ToolbarWindow]) {
        var count: Int?
        if likeWindowsKind == "private" {
            count = windows.filter { $0.toolbar == .noProfileButton }.count
        } else if let id = dockedProfileID, dockedResolved {
            let copies = copyWindows
            count = windows.filter { window in
                (window.number != nil && window.number == dockedNumber)
                    || ProfileRules.resolve(window.toolbar, windowTitle: window.title, profiles: profiles, copyWindows: copies,
                                            windows: windows, windowNumber: window.number).profileID == id
            }.count
        }
        likeWindowsCountedFor = count == nil ? nil : likeWindowsKind
        if store.dockedLikeWindowCount != count {
            store.dockedLikeWindowCount = count
        }
    }

    private func readDockedToolbar(_ window: AXUIElement) {
        guard tracker.isTrusted else { return }
        let reader = reader
        reader.queue.async { [weak self] in
            let (number, toolbar) = reader.toolbarProfile(of: window)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let docked = self.dockedWindow, CFEqual(docked, window) else { return }
                    self.dockedToolbarRead(toolbar, number: number, window: window)
                }
            }
        }
    }

    /// `isKept`: the reader's cache had it, so it's final and isn't read again.
    private func dockedToolbarRead(_ toolbar: ToolbarProfile, number: Int?, window: AXUIElement, isKept: Bool = false) {
        // A read again of the same window that Safari didn't answer keeps what was read before (#46: the toolbars
        // are read again when a profile's symbol changes).
        if toolbar == .unknown, case .profile = dockedToolbar, number != nil, number == dockedNumber {
            return
        }
        dockedNumber = number
        dockedToolbar = toolbar
        if let number, case .profile = toolbar {
            let read = ToolbarWindow(number: number, toolbar: toolbar, title: dockedTitle)
            if let index = knownWindows.firstIndex(where: { $0.number == number }) {
                knownWindows[index] = read
            } else {
                knownWindows.append(read)
            }
        }
        let firstSeen: Date
        if let number {
            firstSeen = windowFirstSeen[number] ?? Date()
            windowFirstSeen[number] = firstSeen
        } else {
            firstSeen = Date()
        }
        // Safari's copies start with it, and report its restored windows over a few seconds.
        let listening = max(startedAt, safariLaunchedAt ?? .distantPast)
        dockedOpenSince = max(firstSeen, listening.addingTimeInterval(Self.listenGrace))
        // Right after a window opens, Safari may not have added the profile button yet (up to 50 ms
        // in #28), or may not have answered: look again shortly.
        let retry = isKept ? 0 : toolbar == .unknown ? 5 : toolbar == .noProfileButton ? 2 : 0
        if toolbarRetries < retry {
            toolbarRetries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, let docked = self.dockedWindow, CFEqual(docked, window) else { return }
                self.readDockedToolbar(window)
            }
        }
        resolveDocked()
    }

    /// The docked window's title, as the tracker last read it. Taken from the tracker rather than the
    /// store, so it can't be the previous window's while the store catches up.
    private var dockedTitle: String? {
        guard let window = dockedWindow, let tracked = tracker.window, CFEqual(window, tracked) else { return nil }
        return tracker.title(of: window)
    }

    /// `again`: only to see whether the copies now place the window otherwise (a snapshot came). The same profile
    /// as before just learns from it.
    private func resolveDocked(again: Bool = false) {
        let shortcut = newWindowShortcut.flatMap { $0.window == dockedNumber ? $0.position : nil }
        let title = dockedTitle
        let copies = copyWindows
        let resolution = ProfileRules.resolve(dockedToolbar, windowTitle: title, profiles: profiles, copyWindows: copies,
                                              windows: knownWindows, windowNumber: dockedNumber, newWindowShortcut: shortcut)
        // Placed by elimination or ⌘N: shown, but neither its symbol nor its copy is learned from it (#46).
        let guessed = ProfileRules.isGuess(resolution, dockedToolbar, windowTitle: title, profiles: profiles, copyWindows: copies,
                                           windows: knownWindows, windowNumber: dockedNumber)
        if again, let current = dockedProfileID {
            // Only a move to another profile counts: a window placed before isn't un-placed by a read that can't tell.
            let symbol: String? = if case .profile(_, let symbol) = dockedToolbar { symbol } else { nil }
            guard ProfileRules.movedOnReresolve(resolution, from: current, symbol: symbol, profiles: profiles) != nil else {
                // Learned from only while it's still placed there.
                if resolution.profileID == current {
                    dockedGuessed = guessed
                    learn(about: current)
                }
                return
            }
        }
        dockedGuessed = guessed
        switch resolution {
        case .profile(let id):
            learn(about: id)
            setDocked(id)
        case .unknownName:
            setDocked(nil)
            lookUp(dockedToolbar, because: "a window of a profile the list doesn't have")
        case .ambiguous:
            setDocked(nil)
            lookUp(dockedToolbar, because: "a window whose profile shares its name")
        case .noProfile:
            setDocked(nil)
        }
    }

    private func setDocked(_ id: UUID?) {
        dockedResolved = true
        if dockedProfileID != id {
            dockedProfileID = id
            let position = id.flatMap { id in profiles.firstIndex { $0.id == id } }
            switch (position, dockedToolbar) {
            case (let position?, _):
                log.notice("the front window is in profile \(self.logPlace(position), privacy: .public)")
            case (nil, .noProfileButton):
                log.notice("the front window is in no profile (a private window)")
            default:
                log.notice("the front window's profile isn't known yet")
            }
        }
        if let pending = pendingSwitch, pending.id == id {
            pendingSwitch = nil
        }
        tellStoreDockedProfile()
        countLikeWindows()
        evaluateOff()
        // Not while a toolbar Safari hasn't answered for yet is being read again.
        let isFinal = dockedWindow == nil || dockedToolbar != .unknown || toolbarRetries >= 5
        settlePreview(id, isFinal: isFinal)
        minimizing.frontResolved(id, number: dockedNumber, isFinal: isFinal)
    }

    /// What the docked window says about the sidebar's guess during a switch (#44): Safari shows the switch's
    /// profile, so the sidebar's own choice takes over once it's that profile's; or another window came to the
    /// front, and the sidebar follows Safari again, but not while the switch to the preview's profile is still on
    /// its way: an older switch's window landing first mustn't end the newest one's preview (#58).
    private func settlePreview(_ id: UUID?, isFinal: Bool) {
        guard let preview = store.switchPreview else { return }
        let key = id.flatMap { id in profiles.first(where: { $0.id == id })?.key }
        // A preview from before its profile's id was passed (none now) is matched by its key.
        let previewProfile = preview.profileID ?? preview.profile.flatMap { key in profiles.first(where: { $0.key == key })?.id }
        switch SwitchPreviewRules.docked(profile: id, number: dockedNumber, isFinal: isFinal, previewProfile: previewProfile,
                                         previewDockedNumber: previewDockedNumber, switchInFlight: pendingSwitch?.id) {
        case .confirm:
            store.confirmSwitchPreview(profile: key, profileID: id)
        case .end:
            store.endSwitchPreview(because: "another window came to the front")
        case .keep:
            if isFinal, dockedNumber != previewDockedNumber {
                log.notice("another window came to the front while the switch to the sidebar's profile is still on its way: the sidebar keeps showing it")
            }
        }
    }

    private func sharesItsName(_ id: UUID) -> Bool {
        guard let profile = profiles.first(where: { $0.id == id }) else { return false }
        return profiles.contains { $0.id != id && ProfileIdentifiers.sameName($0.name, profile.name) }
    }

    /// What the docked window, now known to be in profile `id`, tells about that profile: its symbol (unless a
    /// newer window of it shows another, #46), and which extension copy is its.
    private func learn(about id: UUID) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        learnSymbols(docked: id)
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles
        if !dockedGuessed, let key = ProfileRules.keyToLearn(for: updated[index], windowTitle: dockedTitle, in: copyWindows, profiles: updated),
           ProfileList.assign(key, to: id, in: &updated) {
            log.notice("profile \(self.logPlace(index), privacy: .public) is the extension copy with profile \(key.rawValue.prefix(8), privacy: .public)")
        }
        if updated != profiles {
            profiles = updated
            scheduleSave()
            tellStoreDockedProfile()
        }
    }

    /// The symbols Safari's windows show (`knownWindows`, and the docked one), each profile's from its newest window
    /// (`ProfileRules.learnedSymbols`). `docked`: the docked window's profile, when it's just been decided.
    /// When a symbol known before changes, the toolbars Side Tabs keeps are read again: an old one kept from
    /// before the change would otherwise set the button back to the old icon (#46).
    private func learnSymbols(docked: UUID? = nil) {
        var windows = knownWindows
        var known: [Int: UUID] = [:]
        if !dockedGuessed, let id = docked ?? (dockedResolved ? dockedProfileID : nil) {
            if let number = dockedNumber {
                known[number] = id
                if !windows.contains(where: { $0.number == number }) {
                    windows.append(ToolbarWindow(number: number, toolbar: dockedToolbar, title: dockedTitle))
                }
            } else {
                windows.append(ToolbarWindow(number: nil, toolbar: dockedToolbar, title: dockedTitle))
            }
        }
        let updated = ProfileRules.learnedSymbols(from: windows, profiles: profiles, copyWindows: copyWindows, known: known)
        guard updated != profiles else { return }
        var changedKnown = false
        for (index, profile) in updated.enumerated() where profile.symbol != profiles[index].symbol {
            guard let symbol = profile.symbol else { continue }
            if profiles[index].symbol != nil { changedKnown = true }
            log.notice("profile \(self.logPlace(index), privacy: .public) has the symbol \(symbol, privacy: .public)")
        }
        profiles = updated
        scheduleSave()
        if changedKnown {
            readToolbarsAgain()
        }
    }

    /// Forgets the toolbars ProfileReader keeps, and reads the docked window's and every window's again. At most
    /// every 2 s, so windows that keep disagreeing can't keep it reading.
    private func readToolbarsAgain() {
        let now = Date()
        if let at = symbolChangeReadAt, now.timeIntervalSince(at) < 2 { return }
        symbolChangeReadAt = now
        forgetToolbars()
        if let window = dockedWindow {
            readDockedToolbar(window)
        }
        countLikeWindows()
    }

    // MARK: - Side Tabs off in a profile

    /// Every window the extension copies list, from their snapshots.
    private var copyWindows: [CopyWindow] {
        store.snapshots.values.flatMap { snapshot in
            let key = ProfileKey(snapshotProfile: snapshot.profile)
            return snapshot.windows.map { CopyWindow(key: key, incognito: $0.incognito, activeTitle: $0.tabs.first(where: \.active)?.title) }
        }
    }

    /// The extension copies sending heartbeats: the store leaves out a copy that has gone quiet (Side
    /// Tabs turned off in its profile) or been replaced by a newer copy of its profile (#31). That's
    /// what lets an "on" profile become "off".
    private var liveInstances: Set<String> {
        store.liveInstances
    }

    private func evaluateOff() {
        // While the docked window's profile is being read, keep what's shown.
        guard dockedResolved else { return }
        offCheck?.cancel()
        offCheck = nil
        var off: SafariProfile?
        if profiles.count > 1, let id = dockedProfileID, let since = dockedOpenSince,
           let profile = profiles.first(where: { $0.id == id }) {
            let title = dockedTitle
            let live = liveInstances
            let snapshots = store.snapshots.values.map { snapshot in
                let key = ProfileKey(snapshotProfile: snapshot.profile)
                return (key: key, isLive: live.contains(snapshot.instance), windows: snapshot.windows.map {
                    CopyWindow(key: key, incognito: $0.incognito, activeTitle: $0.tabs.first(where: \.active)?.title)
                })
            }
            // A copy that has just replaced another, before its first snapshot, is on (#57).
            let unreported = store.liveCopyProfiles.filter { store.snapshots[$0.key] == nil }.map(\.value)
            let copies = ProfileRules.copyStates(snapshots: snapshots, liveWithoutSnapshot: unreported, windowTitle: title, profileName: profile.name)
            let openFor = Date().timeIntervalSince(since)
            // The store says when the copies have had their chance; observeStore looks again then.
            let hadChance = store.copiesHaveHadTheirChance
            if ProfileRules.isOff(profile, profiles: profiles, windowOpenFor: openFor, copiesHadTheirChance: hadChance, copies: copies) {
                off = profile
                knownOff.insert(profile.id)
            } else if openFor >= ProfileRules.offAfter, hadChance {
                knownOff.remove(profile.id)
            }
            if off == nil, openFor < ProfileRules.offAfter {
                // Look again when the window has been open long enough.
                let work = DispatchWorkItem { [weak self] in self?.evaluateOff() }
                offCheck = work
                DispatchQueue.main.asyncAfter(deadline: .now() + ProfileRules.offAfter - openFor + 0.05, execute: work)
            }
        }
        guard off != profileToTurnOn else { return }
        let before = profileToTurnOn?.id
        profileToTurnOn = off
        guard off?.id != before else { return }
        if let off, let position = profiles.firstIndex(where: { $0.id == off.id }) {
            log.notice("Side Tabs counts as off in profile \(self.logPlace(position), privacy: .public): no live copy of it, and none lists its window")
        } else {
            log.notice("Side Tabs no longer counts as off in the front window's profile")
        }
    }

    // MARK: - Actions

    /// Switches to `profile` in place. On mouse-down; does nothing for the current profile, or
    /// without Accessibility access. Says whether a switch started (it brings Safari forward).
    @discardableResult
    func select(_ profile: SafariProfile) -> Bool {
        guard profile.id != highlightedID else { return false }
        return beginSwitch(to: profile)
    }

    /// The docked window's number and profile, once its toolbar has been read (`profile` nil for a private window or
    /// one whose profile can't be told); nil while it's being read. Fresher than what MinimizeOtherProfiles last
    /// heard in `frontResolved` (#51, #54).
    var dockedFront: (number: Int?, profile: UUID?)? {
        guard dockedResolved, dockedWindow != nil else { return nil }
        return (dockedNumber, dockedProfileID)
    }

    /// Which profile a window belongs to, with what's known now, for work done off the main thread.
    func makeResolver() -> ProfileResolver {
        ProfileResolver(profiles: profiles, copyWindows: copyWindows, windows: knownWindows)
    }

    /// A press on the sidebar this recent is the one that started a switch.
    private static let clickStartsSwitch: TimeInterval = 1

    /// Brings `profile`'s window forward in place of the docked one, or opens one. `frame`: where it goes,
    /// if not the docked window's spot. `clickAt`: the click that asked for it, outside the sidebar (the Dock
    /// icon); otherwise a press on the sidebar just now, or else the switch's own start, is what it's timed
    /// from. `then` runs on the main thread when it's done, with whether the profile's window came to the
    /// front. Says whether a switch started.
    /// `swipe`: the page a swipe brought in (#72). The switch brings forward the window it showed, and the sidebar
    /// keeps showing it, with no fade, until Safari reports; the switch is timed from the fingers lifting.
    @discardableResult
    func beginSwitch(to profile: SafariProfile, reason: MinimizeReason = .switched, frame override: CGRect? = nil,
                     clickAt click: Date? = nil, swipe: SwipePage? = nil, then: ((Bool) -> Void)? = nil) -> Bool {
        guard let app = application,
              let position = profiles.firstIndex(where: { $0.id == profile.id }) else { return false }
        // Not an older press: a switch nobody clicked for in the sidebar (the Dock icon, say) would otherwise be
        // timed from whenever the sidebar was last pressed.
        let now = Date()
        let press = swipe != nil ? nil : (store.lastPointerDown?()).flatMap { now.timeIntervalSince($0) < Self.clickStartsSwitch ? $0 : nil }
        let clickAt = click ?? press ?? now
        let since = click != nil ? "the click on the Dock icon" : swipe != nil ? "the swipe" : press != nil ? "the click" : "the switch began"
        let pending = PendingSwitch(id: profile.id, at: Date())
        pendingSwitch = pending
        DispatchQueue.main.asyncAfter(deadline: .now() + PendingSwitch.lifetime) { [weak self] in
            guard let self, self.pendingSwitch == pending else { return }
            self.pendingSwitch = nil
            self.log.notice("the switch to profile \(self.logPlace(position), privacy: .public) didn't show in time; the highlight follows Safari again")
        }

        let docked = tracker.window
        let frame = override ?? docked.flatMap { tracker.isFullScreen($0) ? nil : tracker.frame(of: $0) }
        var request = ProfileSwitcher.Request(
            application: app.element,
            processIdentifier: app.pid,
            profile: profile,
            position: position,
            frame: frame,
            resolve: makeResolver()
        )
        request.pageTitle = swipe?.pageTitle
        request.dockedAtClick = docked.flatMap { tracker.windowNumber(of: $0) }
        let sweepStart = minimizing.switchStarting(to: profile.id, reason: reason, dockedAtClick: request.dockedAtClick)
        request.sweep = sweepStart.sweep
        request.sweepGeneration = sweepStart.generation
        // What the sidebar shows while the window comes in (#44): only for the buttons, the dropdown and a closed
        // tab reopening. The Dock icon's window replaces one the sidebar may already be showing.
        latestPreview += 1
        let previewID = latestPreview
        if reason == .switched {
            if let swipe {
                previewDockedNumber = dockedNumber
                store.beginSwipePreview(id: previewID, page: swipe)
            } else {
                previewAtClick(id: previewID, profile: profile, clickAt: clickAt)
            }
            request.onTarget = { [weak self] choice in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.switchPicked(choice, preview: previewID, profile: profile, clickAt: clickAt) }
                }
            }
        }
        log.notice("switching to profile \(self.logPlace(position), privacy: .public)\(reason == .switched ? (swipe != nil ? " (a swipe)" : "") : " (\(reason.rawValue))", privacy: .public)")
        let profileID = profile.id
        switcher.switchTo(request, clickAt: clickAt) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.switchFinished(outcome, pending: pending, position: position, since: since)
                    let succeeded: Bool
                    var front: Int?
                    var bounceUntil: Date?
                    switch outcome {
                    case .raised(_, _, let window, let until):
                        succeeded = true
                        front = window
                        bounceUntil = until
                    case .opened(_, let window):
                        succeeded = true
                        front = window
                    case .menuOutOfDate, .superseded, .failed: succeeded = false
                    }
                    if case .superseded = outcome {
                        // A newer click has its own preview.
                    } else if !succeeded, self.store.switchPreview?.id == previewID {
                        self.store.endSwitchPreview(because: "the switch didn't work")
                    }
                    self.minimizing.switchFinished(token: sweepStart.token, profile: profileID, succeeded: succeeded, front: front,
                                                   bounceUntil: bounceUntil)
                    then?(succeeded)
                }
            }
        }
        return true
    }

    // MARK: - Swiping (#72)

    /// The pages a swipe can bring in, before and after the profile highlighted (the one a switch is already on its
    /// way to, else the front window's), in the bar's order, built from what the store has now: nothing here waits on
    /// Safari. Nil when no profile is current (a private window): the swipe does nothing.
    func swipePages() -> (previous: SwipePage?, next: SwipePage?)? {
        guard let neighbors = ProfileSwipeRules.neighbors(of: highlightedID, in: ordered.map(\.id)) else { return nil }
        let copies = Array(store.liveSnapshots.values)
        func page(_ id: UUID?) -> SwipePage? {
            guard let id, let profile = profiles.first(where: { $0.id == id }) else { return nil }
            let guess = SwitchPreviewRules.incomingPage(profile: profile.key, knownOff: knownOff.contains(id), copies: copies)
            var title: String?
            if case .window(let instance, let windowId) = guess {
                title = store.liveSnapshots[instance]?.windows.first { $0.id == windowId }?.tabs.first(where: \.active)?.title
            }
            return SwipePage(profileID: id, profile: profile.key, guess: guess, pageTitle: title)
        }
        return (page(neighbors.previous), page(neighbors.next))
    }

    /// A swipe's fingers lifted past halfway or with a flick: switches to the page's profile at once, while the page
    /// finishes sliding, and brings Safari forward as a profile button does. Says whether a switch started; if not,
    /// the page springs back.
    func swipe(to page: SwipePage) -> Bool {
        guard let profile = profiles.first(where: { $0.id == page.profileID }), profile.id != highlightedID else { return false }
        guard beginSwitch(to: profile, swipe: page) else { return false }
        if !tracker.isSafariFrontmost {
            tracker.focusSafari()
        }
        return true
    }

    /// `since`: what the times are from, for the log.
    private func switchFinished(_ outcome: ProfileSwitcher.Outcome, pending: PendingSwitch, position: Int, since: String) {
        switch outcome {
        case .raised(let milliseconds, let minimized, _, _):
            log.notice("switched to profile \(self.logPlace(position), privacy: .public): its window was Safari's main window \(milliseconds) ms after \(since, privacy: .public)\(minimized ? " (it was minimized)" : "", privacy: .public)")
            if minimized {
                // How long a minimized window takes to land, for the next fade (#44).
                arrivalEstimate = SwitchPreviewRules.arrivalEstimate(after: arrivalEstimate, measured: Double(milliseconds) / 1000)
            }
        case .opened(let milliseconds, _):
            log.notice("switched to profile \(self.logPlace(position), privacy: .public): it had no window; a new one appeared \(milliseconds) ms after \(since, privacy: .public)")
        case .superseded:
            break
        case .menuOutOfDate:
            log.notice("File → New Window has no item for profile \(self.logPlace(position), privacy: .public); reading it again")
            if pendingSwitch == pending { pendingSwitch = nil }
            readMenu(because: "a profile with no item")
        case .failed(let reason):
            log.notice("the switch to profile \(self.logPlace(position), privacy: .public) failed: \(reason, privacy: .public)")
            if pendingSwitch == pending { pendingSwitch = nil }
        }
    }

    // MARK: - The sidebar while the window comes in (#44)

    /// At the click: with "Minimize other profiles' windows" on, the target is nearly always in the Dock, so the
    /// sidebar fades over to the profile now, with its guess from the store alone (the copy's last focused
    /// window). Without the setting, it waits for the switch to say whether the target is minimized.
    private func previewAtClick(id: Int, profile: SafariProfile, clickAt: Date) {
        guard let key = profile.key,
              SwitchPreviewRules.fades(targetIsMinimized: nil, minimizesOtherProfiles: settings.minimizesOtherProfiles) else { return }
        let guess = SwitchPreviewRules.guess(SwitchTarget(profile: key), copies: Array(store.liveSnapshots.values))
        beginPreview(id: id, profile: key, profileID: profile.id, guess: guess, arrivesAt: clickAt.addingTimeInterval(arrivalEstimate))
    }

    /// The switch has picked its window, through Accessibility, before bringing it forward: a better guess from
    /// its title, or, when the target is in the Dock and nothing is shown yet, the fade starts now. A target that's
    /// already open stays as it was: Safari reports it in about 0.1 s.
    private func switchPicked(_ choice: ProfileSwitcher.TargetChoice, preview id: Int, profile: SafariProfile, clickAt: Date) {
        guard id == latestPreview, let key = profiles.first(where: { $0.id == profile.id })?.key ?? profile.key else { return }
        let target = SwitchTarget(profile: key, title: choice.title, isNewWindow: choice.window == nil, profileWindowCount: choice.profileWindowCount)
        let guess = SwitchPreviewRules.guess(target, copies: Array(store.liveSnapshots.values))
        if let preview = store.switchPreview, preview.id == id, preview.swiped {
            // A swipe's page stays until Safari reports, unless the switch picked a window it can tell is another
            // (#72): the turn-on row, or a window it can't place, isn't replaced by a guess.
            switch (preview.guess, guess) {
            case (.turnOn, _), (_, .placeholder): break
            default: store.refineSwitchPreview(id: id, guess: guess)
            }
        } else if store.switchPreview?.id == id {
            store.refineSwitchPreview(id: id, guess: guess)
        } else if choice.window != nil,
                  SwitchPreviewRules.fades(targetIsMinimized: choice.isMinimized, minimizesOtherProfiles: settings.minimizesOtherProfiles) {
            beginPreview(id: id, profile: key, profileID: profile.id, guess: guess, arrivesAt: clickAt.addingTimeInterval(arrivalEstimate))
        }
        if guess == .unseen, let window = choice.window, store.switchPreview?.id == id {
            unseenTabs.preview(window)
        }
    }

    private func beginPreview(id: Int, profile key: ProfileKey, profileID: UUID?, guess: SwitchGuess, arrivesAt: Date) {
        previewDockedNumber = dockedNumber
        store.beginSwitchPreview(id: id, profile: key, profileID: profileID, guess: guess, arrivesAt: arrivesAt)
        refreshArrivalEstimate()
    }

    /// A minimized window is coming back some other way (a Dock tile, the Window menu, App Exposé): if it's
    /// another profile's and isn't in front yet, the sidebar fades over to it now, rather than once Safari
    /// reports it. Not for the windows Side Tabs brings back itself (a switch's, a sweep's), and not while the
    /// Dock icon rule may turn the window away (#42).
    private func windowComingBack(_ window: AXUIElement) {
        guard tracker.isTrusted, !minimizing.watchesDockIcon else { return }
        if let docked = dockedWindow, CFEqual(docked, window) { return }
        let reader = reader
        let minimizer = minimizer
        backgroundRead("back \(CFHash(window))") { [weak self] in
            let (number, toolbar) = reader.toolbarProfile(of: window)
            guard let number, !minimizer.restoredJustNow(number) else { return }
            reader.query.clearTimedOut()
            let title = reader.query.string(window, kAXTitleAttribute)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.otherWindowComingBack(window, number: number, toolbar: toolbar, title: title)
                }
            }
        }
    }

    private func otherWindowComingBack(_ window: AXUIElement, number: Int, toolbar: ToolbarProfile, title: String?) {
        // Already in front: the sidebar follows it as it is.
        guard number != dockedNumber, !(dockedWindow.map { CFEqual($0, window) } ?? false) else { return }
        let resolution = ProfileRules.resolve(toolbar, windowTitle: title, profiles: profiles, copyWindows: copyWindows,
                                              windows: knownWindows, windowNumber: number)
        guard let id = resolution.profileID, let position = profiles.firstIndex(where: { $0.id == id }),
              let key = profiles[position].key, key != store.shownProfile else { return }
        latestPreview += 1
        let guess = SwitchPreviewRules.guess(SwitchTarget(profile: key, title: title), copies: Array(store.liveSnapshots.values))
        log.notice("a minimized window of profile \(self.logPlace(position), privacy: .public) is coming back: the sidebar fades over to it")
        // Its animation has begun already.
        beginPreview(id: latestPreview, profile: key, profileID: id, guess: guess, arrivesAt: Date().addingTimeInterval(SwitchPreviewRules.alreadyOnItsWay))
    }

    /// The Dock's minimize effect sets how long a window takes to come back from the Dock, until switches have
    /// measured it. A change of effect starts the estimate over.
    private func refreshArrivalEstimate() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let effect = Self.minimizeEffect()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.minimizeEffect != .some(effect) else { return }
                    self.minimizeEffect = .some(effect)
                    self.arrivalEstimate = SwitchPreviewRules.arrivalEstimate(minimizeEffect: effect)
                }
            }
        }
    }

    /// The Dock's `mineffect` ("genie", "scale"). Side Tabs only reads the Dock's settings.
    nonisolated private static func minimizeEffect() -> String? {
        let dock = "com.apple.dock" as CFString
        _ = CFPreferencesAppSynchronize(dock)
        return CFPreferencesCopyAppValue("mineffect" as CFString, dock) as? String
    }

    // MARK: - For the import from Arc (#87)

    /// Whether the profile's extension copy is known (`key`) and sending heartbeats.
    func hasLiveCopy(_ profile: SafariProfile) -> Bool {
        guard let key = profile.key else { return false }
        return liveKeys.contains(key)
    }

    /// Whether Side Tabs was found off in the profile the last time its window was in front. Changes along with
    /// `profileToTurnOn`, which observers can watch.
    func isKnownOff(_ profile: SafariProfile) -> Bool {
        knownOff.contains(profile.id)
    }

    /// Opens a new window in the profile from File → New Window, without switching to it: no highlight or preview in
    /// the sidebar, and with "Minimize other profiles' windows" on, it isn't a change of profile and sweeps nothing.
    /// The window comes in front, so the profile's copy can be matched to it. `then` runs on the main thread with
    /// whether File → New Window was pressed; nothing waits for the window itself. Says whether it started.
    @discardableResult
    func openNewWindow(in profile: SafariProfile, then: @escaping (Bool) -> Void) -> Bool {
        guard let app = application, let position = profiles.firstIndex(where: { $0.id == profile.id }) else { return false }
        minimizing.expectExemptWindow(in: profile.id)
        let request = ProfileSwitcher.Request(
            application: app.element,
            processIdentifier: app.pid,
            profile: profile,
            position: position,
            frame: nil,
            resolve: makeResolver()
        )
        log.notice("opening a new window in profile \(position) without switching to it")
        let id = profile.id
        switcher.openNewWindow(request) { [weak self] pressed in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if !pressed { self?.minimizing.exemptWindowFailed(in: id) }
                    then(pressed)
                }
            }
        }
        return true
    }

    /// The windows `openNewWindow` opened count as usual again. When the import window closes.
    func endPassingThrough() {
        minimizing.endExemption()
    }

    /// Whether the profile's extension copy is known (`key`), isn't live, and went quiet while Safari was in the
    /// background, where Safari can hold its timers back: quiet, but not known to be off.
    func isQuietInBackground(_ profile: SafariProfile) -> Bool {
        guard let key = profile.key, !hasLiveCopy(profile) else { return false }
        return store.hasCopyQuietInBackground(profile: key.isDefault ? nil : key.rawValue)
    }

    /// The +: Safari's Settings at Profiles, where the user adds a profile. Side Tabs doesn't press
    /// Add Profile itself.
    func newProfile() {
        guard let app = application else { return }
        log.notice("opening Safari → Manage Profiles…")
        switcher.openManageProfiles(application: app.element, processIdentifier: app.pid) { [log] pressed in
            if !pressed {
                log.notice("Manage Profiles… not found in Safari's menu")
            }
        }
    }

    /// The "Turn on Side Tabs for this profile" row of profile `id`: takes the user to where they tick the box. The
    /// row's own profile, which during a swipe's switch isn't yet the front window's (#72).
    func turnOnSideTabs(_ id: UUID) {
        guard let position = profiles.firstIndex(where: { $0.id == id }) else { return }
        let profile = profiles[position]
        if profile.isDefault {
            // The default profile has no Extensions tab under Profiles; Settings → Extensions is its.
            log.notice("opening Safari's extension settings for the default profile")
            SFSafariApplication.showPreferencesForExtension(withIdentifier: SideTabsBridge.extensionBundleIdentifier) { [log] error in
                if let error {
                    log.error("could not open the extension settings: \(error.localizedDescription, privacy: .public)")
                }
            }
            return
        }
        guard let app = application else { return }
        let place = logPlace(position)
        log.notice("opening the extensions of profile \(place, privacy: .public)")
        switcher.showExtensions(of: profile, position: position, profileCount: profiles.count, application: app.element, processIdentifier: app.pid) { [log] problem in
            if let problem {
                log.notice("couldn't open the extensions of profile \(place, privacy: .public): \(problem, privacy: .public)")
            }
        }
    }

    // MARK: - Safari's notifications

    private func safariNotified(_ name: String, element: AXUIElement) {
        switch name {
        case kAXWindowCreatedNotification:
            // Read its profile now, so a switch to it later doesn't have to. A window of a profile
            // the list doesn't have means the list is out of date.
            let createdAt = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.windowAppeared(element, createdAt: createdAt)
            }
        case kAXFocusedWindowChangedNotification:
            checkSettingsClosed()
            // A window closed, or another came forward: the windows like the docked one may have changed.
            countLikeWindows()
        case kAXWindowDeminiaturizedNotification:
            windowComingBack(element)
        default:
            break
        }
        minimizing.notified(name, element: element)
    }

    private func windowAppeared(_ window: AXUIElement, createdAt: Date) {
        guard tracker.isTrusted else { return }
        let reader = reader
        backgroundRead("appeared \(CFHash(window))") { [weak self] in
            let (number, toolbar) = reader.toolbarProfile(of: window)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.countLikeWindows()
                    if let number, self.windowFirstSeen[number] == nil {
                        self.windowFirstSeen[number] = createdAt
                    }
                    if let number, case .profile = toolbar {
                        self.knownWindows.removeAll { $0.number == number }
                        self.knownWindows.append(ToolbarWindow(number: number, toolbar: toolbar))
                    }
                    let resolution = ProfileRules.resolve(toolbar, windowTitle: nil, profiles: self.profiles, copyWindows: [],
                                                          windows: self.knownWindows, windowNumber: number)
                    self.minimizing.windowAppeared(number: number, profile: resolution, createdAt: createdAt)
                    guard case .profile(let name, _) = toolbar, !name.isEmpty else { return }
                    if self.profiles.contains(where: { ProfileIdentifiers.sameName($0.name, name) }) {
                        self.learnSymbols()
                    } else {
                        self.lookUp(toolbar, because: "a window of a profile the list doesn't have")
                    }
                }
            }
        }
    }

    /// Profiles are added, renamed and deleted in Settings, so the list is read again when it closes.
    private func checkSettingsClosed() {
        guard let element = application?.element else { return }
        let reader = reader
        backgroundRead("settings") { [weak self] in
            let isBrowser = reader.focusedWindowIsBrowser(application: element)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let isBrowser else { return }
                    if !isBrowser {
                        self.settingsFocused = true
                    } else if self.settingsFocused {
                        self.settingsFocused = false
                        // Names and symbols change in Settings, so every window's profile is read again.
                        self.forgetToolbars()
                        self.readMenu(because: "Settings closed")
                        if let window = self.dockedWindow {
                            self.readDockedToolbar(window)
                        }
                        // Safari may rebuild its menu a moment later, and a profile just added has no
                        // window yet to show the first read was short: one more look.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                            self?.readMenu(because: "Settings closed, a second look")
                        }
                    }
                }
            }
        }
    }
}
