import AppKit
import os
import os.log

/// "Minimize other profiles' windows" (#42), on the main thread: which profile is current, when the other
/// profiles' windows are minimized and the current one's come back, the Dock icon rule, and the saved
/// list. Owned by SafariProfiles, which tells it about the docked window and runs the switches.
///
/// The rules are MinimizeRules'; the Accessibility work is WindowMinimizer's, on ProfileReader's queue,
/// one window at a time. Nothing here waits for Safari.
///
/// - **The current profile** is the profile of the last browser window in front whose profile is known.
///   A private window, or one whose profile can't be told, doesn't change it, and neither does a window on
///   a desktop that isn't shown (Safari's next window after a close can be one): `dockedProfileID` is nil
///   for those, so the two are kept apart.
/// - **A sweep** follows every change of the current profile: the other profiles' windows are minimized
///   and the new one's come back. Also when the setting is turned on, when Side Tabs starts with Safari
///   running, once Safari has started, and when another profile's window opens behind the front one.
///   A button switch sweeps itself once its window is main (ProfileSwitcher); while it's in progress,
///   changes don't sweep, and when it's done, whatever is current is swept for if it wasn't.
final class MinimizeOtherProfiles {
    private unowned let host: SafariProfiles
    private let settings: AppSettings
    private let tracker: SafariTracker
    private let reader: ProfileReader
    private let minimizer: WindowMinimizer
    private let fileURL: URL
    private let log = Logger(subsystem: SideTabsBridge.appBundleIdentifier, category: "profiles")

    private var isOn: Bool { settings.minimizesOtherProfiles }

    /// The profile of the last browser window in front whose profile is known.
    private(set) var currentProfileID: UUID?

    /// The window last reported in front, so a repeated report of it isn't a change.
    private struct Front: Equatable {
        let number: Int?
        let profile: UUID?
    }
    private var lastFront: Front?
    /// The last window in front whose profile was the current one: the window the user clicked, raised again when a
    /// window an earlier sweep brought back lands over it (#55).
    private var currentFront: Int?

    /// The profile the last sweep was asked for.
    private var sweptFor: UUID?
    /// A sweep that couldn't run when it was wanted (during a switch, while Safari starts, before the current
    /// profile is known, while Safari isn't running), and why.
    private var deferred: (reason: MinimizeReason, left: UUID?)?

    /// A switch in progress. Until it's done, changes of the front window don't sweep: it does.
    private struct SwitchInFlight {
        let token: Int
        let profile: UUID
        let left: UUID?
        let reason: MinimizeReason
        /// For the Dock icon: the window macOS brought out, whose change is applied if the switch fails.
        let broughtOut: Front?
        /// The window the tracker docked to at the click (#55), and the windows it docked to since, in order.
        let dockedAtClick: Int?
        var dockedSince: [DockedWindow] = []
        /// `WindowMinimizer.frontSerial()` at the click, for the probe's log.
        let frontSerialAtClick: Int
        /// The window the Dock icon brought out, which the switch's sweep spared while its fate was decided (#56 review).
        let spared: Set<Int>
        /// It sweeps itself once its window is main.
        let sweeps: Bool
    }
    private var switchInFlight: SwitchInFlight?
    private var switchToken = 0
    /// Until then, Safari's notices of windows minimized, brought back or created are taken for the doing of a sweep
    /// or switch of Side Tabs' own, whose outcome decides the Dock icon rule: no read of every window for them (#51).
    private var ownSetsUntil = Date.distantPast

    // Safari starting.
    /// Safari launched while Side Tabs was running: no sweep until it stops opening windows and the front
    /// window's profile is known, so a window about to come to the front isn't minimized.
    private var safariStarting = false
    private var lastWindowCreatedAt = Date.distantPast
    private var startCheck: DispatchWorkItem?
    /// No new window for this long: Safari has stopped opening windows.
    static let startQuiet: TimeInterval = 1
    /// Side Tabs starting this soon after Safari launched counts as Safari starting.
    static let safariJustLaunched: TimeInterval = 10

    // The list, as WindowMinimizer last reported it, and saving it.
    private var list = MinimizedList()
    private var saveWork: DispatchWorkItem?

    // The Dock icon (DockIconRule).
    /// Watches for a click on Safari's Dock icon. Nil until wired.
    var dockIconWatcher: (any SafariDockIconWatching)? {
        didSet {
            oldValue?.disarm()
            oldValue?.onClick = nil
            dockIconArmed = false
            dockIconWatcher?.onClick = { [weak self] in self?.dockIconClicked() }
            scheduleDockIconCheck()
        }
    }
    /// The rule applies: the current profile has no open window.
    private var dockIconArmed = false
    /// While the Dock icon rule applies, another profile's window coming to the front may be the icon's doing,
    /// and not a change of profile (#44 leaves the sidebar alone then).
    var watchesDockIcon: Bool { isOn && dockIconArmed }
    private var dockIconClickAt: Date?
    private var dockIconCheck: DispatchWorkItem?
    /// A window of another profile came to the front while the rule applied, and it isn't known yet that the click
    /// brought it: its change waits `DockIconRule.lateClick` for a click reported after it, and with the click in,
    /// until `DockIconRule.clickWindow` after it for Safari's word that it created the window (#54).
    private var lateClick: (work: DispatchWorkItem, front: Front, at: Date)?
    /// Each check of the rule, and each sweep, takes a token when it's asked for; an answer older than the last one
    /// applied is dropped, so a sweep's read from its start never overrides a newer check (#54).
    /// Taken on the main thread for a decision made there, and on the reader's queue when a read starts (a check's or a
    /// sweep's), so tokens follow the order the reads ran in (#54 review).
    private let dockIconReads = ReadTokens()
    /// Looks again after a read that couldn't tell, up to `DockIconRule.unsureRetries`.
    private var dockIconRetries = 0
    /// The windows minimized in the last read applied: one of them coming to the front came out of the Dock (#54).
    private var minimizedAtLastRead: Set<Int> = []
    /// What holds Safari back now (asleep, the screen locked and the like): the rule isn't armed meanwhile (#54).
    var currentHolds: (() -> Set<CopySilence.Hold>)?
    /// Where the current profile's window last was, for the window the Dock icon opens.
    private var closedFrame: CGRect?

    // The Dock icon's blank window (DockIconBlankWindow).
    /// The window the Dock icon brought out that isn't on the list, while the current profile's window comes: once
    /// it's in front, this one is closed if Safari opened it on the click and it's untouched, and otherwise
    /// minimized. Sweeps leave it alone meanwhile.
    private struct BlankCandidate {
        let number: Int
        let profile: UUID
        let clickAt: Date
    }
    private var blankCandidate: BlankCandidate?
    /// When each window was created, from Safari's notification, for a few seconds.
    private var windowCreatedAt: [Int: Date] = [:]
    /// The copies' windows at the click on the Dock icon, by instance, or when the window it brought came to the
    /// front, if that was first (#54): a window not among them is new. Not from when the watcher armed, which can be
    /// hours before.
    private var copyWindowsAtClick: [String: Set<Int>]?

    private var workspaceTokens: [NSObjectProtocol] = []

    private let store: TabStore

    init(host: SafariProfiles, settings: AppSettings, tracker: SafariTracker, store: TabStore, reader: ProfileReader, minimizer: WindowMinimizer,
         fileURL: URL = MinimizedWindowsFile.defaultURL) {
        self.host = host
        self.settings = settings
        self.tracker = tracker
        self.store = store
        self.reader = reader
        self.minimizer = minimizer
        self.fileURL = fileURL
    }

    // MARK: - Lifecycle

    /// Call from SafariProfiles.start, before the docked window is first reported.
    func start() {
        minimizer.onListChanged = { [weak self] list in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.listChanged(list) }
            }
        }
        minimizer.onLookAgain = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.lookAgain() }
            }
        }
        loadFile()
        observeSetting()
        let center = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            // The tracker reads the front window again when the desktop changes; look once it has.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                MainActor.assumeIsolated {
                    self?.reconsiderFront()
                    // Which windows are on a desktop being shown has changed (#54).
                    self?.scheduleDockIconCheck()
                }
            }
        })

        guard isOn, let app = tracker.app, !app.isTerminated else { return }
        if let launched = app.launchDate, Date().timeIntervalSince(launched) < Self.safariJustLaunched {
            // Both starting together, at login say: wait for Safari as when it launches.
            safariLaunched()
        } else {
            // Login, an update, after a crash: right away, which catches windows opened meanwhile.
            deferred = (.start, nil)
        }
    }

    /// The saved list, at launch. For the same Safari its window numbers still apply; after a restart of
    /// Safari it's matched by UUID at the first sweep.
    private func loadFile() {
        guard let file = MinimizedWindowsFile.load(from: fileURL) else { return }
        list = file.list
        let pid = tracker.app.flatMap { $0.isTerminated ? nil : $0.processIdentifier }
        let sameSafari = pid != nil && file.safariProcessIdentifier == pid
        if sameSafari, let id = file.currentProfile, host.profiles.contains(where: { $0.id == id }) {
            currentProfileID = id
        }
        let minimizer = minimizer
        let saved = file.list
        reader.queue.async { minimizer.load(saved, sameSafari: sameSafari) }
        log.notice("minimized windows: \(saved.windows.count) on the saved list, for \(sameSafari ? "the Safari running now" : "a Safari that has quit since", privacy: .public)")
    }

    /// Writes the list now if a change is waiting to be saved. For when the app quits.
    func saveIfNeeded() {
        guard saveWork != nil else { return }
        save()
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func save() {
        saveWork?.cancel()
        saveWork = nil
        let pid = tracker.app.flatMap { $0.isTerminated ? nil : $0.processIdentifier }
        let file = MinimizedWindowsFile(safariProcessIdentifier: pid, currentProfile: currentProfileID, windows: list.windows)
        do {
            try MinimizedWindowsFile.save(file, to: fileURL)
        } catch {
            log.error("could not save minimized-windows.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func listChanged(_ new: MinimizedList) {
        guard new != list else { return }
        list = new
        scheduleSave()
    }

    // MARK: - The setting

    private func observeSetting() {
        withObservationTracking {
            _ = settings.minimizesOtherProfiles
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.settingChanged()
                    self?.observeSetting()
                }
            }
        }
    }

    private func settingChanged() {
        let minimizer = minimizer
        if isOn {
            // Windows already minimized count as the user's.
            log.notice("minimizing other profiles' windows: turned on")
            reader.queue.async { minimizer.clear() }
            list = MinimizedList()
            scheduleSave()
            deferred = nil
            // If Safari isn't running, or no profile window has been in front yet, it waits until one is.
            wantSweep(.setting, left: nil)
            scheduleDockIconCheck()
            return
        }
        log.notice("minimizing other profiles' windows: turned off; bringing back the \(self.list.windows.count) windows on the list")
        deferred = nil
        cancelLateClick()
        disarmDockIconNow()
        blankCandidate = nil
        restoreAllRuns = 0
        restoreAll()
    }

    /// How often turning the setting off has brought the windows back since it was turned off: a run superseded (by a
    /// switch, say: one window takes about a second now) runs again, a few times (review of fdb7246, 5).
    private var restoreAllRuns = 0
    static let restoreAllRunsAtMost = 3

    /// Turning the setting off: every window on the list comes back.
    private func restoreAll() {
        let minimizer = minimizer
        let generation = minimizer.supersede()
        guard let app = host.application else {
            reader.queue.async { minimizer.clear() }
            return
        }
        restoreAllRuns += 1
        let resolve = host.makeResolver()
        let current = currentProfileID
        reader.queue.async { [weak self] in
            minimizer.restoreAll(application: app.element, current: current, resolve: resolve, generation: generation) { outcome in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.sweepFinished(outcome) }
                }
            }
        }
    }

    // MARK: - The front window

    /// Remembers where the current profile's window was, from the tracker's last read of the window docked
    /// before: if it closed, a window the Dock icon opens goes there. Call before the docked window's
    /// profile is forgotten.
    func dockedWindowChanging(from previous: WindowReading, profile: UUID?) {
        guard let profile, profile == currentProfileID, let frame = previous.frame, !previous.isFullScreen else { return }
        closedFrame = frame
    }

    /// The windows the import from Arc opened in new profiles without a switch (#87): one in front isn't a change of
    /// profile, and one opening behind isn't swept, until the import window closes (NewWindowExemption).
    private var exemption = NewWindowExemption()

    /// A window is being opened in the profile without a switch.
    func expectExemptWindow(in profile: UUID) {
        exemption.expect(profile, at: Date())
    }

    /// It didn't open.
    func exemptWindowFailed(in profile: UUID) {
        exemption.failed(profile)
    }

    /// The import window closed: those windows count as usual again. If one is in front, its profile becomes the
    /// current one now, as any change of profile does (with a sweep when the setting is on).
    func endExemption() {
        guard exemption.end(front: lastFront?.number) else { return }
        log.notice("a window opened without a switch is in front as that ends: a change of profile")
        reconsiderFront()
    }

    /// The tracker docks to another window, whose profile is being read: sweeps in progress leave it alone from now
    /// on, and stop once it turns out to be another profile's (#55).
    func dockedWindowIs(number: Int?) {
        minimizer.publishFront(number.map { PublishedFront(number: $0, profile: nil, resolved: false) })
        switchInFlight?.dockedSince.append(DockedWindow(number, at: Date()))
    }

    /// The window the tracker docks to now, for a sweep's front window (#55): fresher than `lastFront`, which waits
    /// for the docked window's profile.
    private var trackerFront: Int? {
        tracker.window.flatMap { tracker.windowNumber(of: $0) }
    }

    /// The docked window's profile, once read: `id` is nil for a private window, one whose profile can't be
    /// told, or no window. `isFinal`: not a toolbar Safari hasn't answered for yet.
    func frontResolved(_ id: UUID?, number: Int?, isFinal: Bool) {
        // For sweeps in progress (#55), once any claim of a window opened without a switch (#87) below is made.
        defer {
            if let number {
                let profile = exemption.isExempt(number) ? nil : id
                minimizer.publishFront(PublishedFront(number: number, profile: profile, resolved: isFinal))
            } else {
                minimizer.publishFront(nil)
            }
        }
        guard isFinal else { return }
        let front = Front(number: number, profile: id)
        guard front != lastFront else { return }
        lastFront = front
        if let id, id == currentProfileID, number.map({ minimizer.landing($0) == nil }) ?? true {
            // Not a window Side Tabs brought back: the window the user clicked stays the one raised again (review of
            // fdb7246, 11).
            currentFront = number
        }
        cancelLateClick()
        let onShownSpace = number.map { tracker.isOnActiveSpace(windowNumber: $0) } ?? true
        if dockIconArmed, let id, id == currentProfileID, onShownSpace {
            // The current profile's window is in front: it has an open window, and the rule can't apply (#54).
            disarmDockIconNow()
        } else {
            // Every change of the front window: the last window closed, say, and the rule may apply now (#54).
            scheduleDockIconCheck()
        }
        defer { checkSafariStarted() }
        let resolution: ProfileResolution = id.map { .profile($0) } ?? .noProfile
        guard let next = MinimizeRules.currentProfile(currentProfileID, front: resolution, onShownSpace: onShownSpace),
              next != currentProfileID else {
            runDeferred()
            return
        }
        if exemption.claims(number: number, profile: next, at: Date()) {
            // A window opened without a switch (#87): the current profile stays, and nothing is swept.
            return
        }
        if let inFlight = switchInFlight, inFlight.reason == .dockIcon {
            // The window macOS brought out, while the new one is on its way: not a change of profile.
            return
        }
        if isOn, let number, let landing = minimizer.landing(number),
           MinimizeRules.isCausedLanding(landingProfile: landing, current: currentProfileID, switchProfile: switchInFlight?.profile),
           let clicked = currentFront, clicked != number {
            // A window Side Tabs brought back for a sweep the user's click superseded landed, and Safari made it main:
            // the click still wins. The current profile stays; a sweep raises the clicked window again and minimizes
            // this one (#55, after the live test).
            log.notice("window \(number), which Side Tabs brought back for profile \(self.position(landing), privacy: .public) before the user's click, came to the front: not a change of profile; the clicked window comes back on top")
            wantSweep(.change, left: nil, front: clicked, raiseFirst: true)
            return
        }
        if isOn, dockIconArmed {
            let now = Date()
            if DockIconRule.broughtByClick(windowProfile: resolution, current: currentProfileID, clickAt: dockIconClickAt, windowAt: now,
                                           origin: origin(of: number)) {
                dockIconBroughtOut(front)
                return
            }
            if dockIconClickAt == nil {
                // The copies' windows now, if the click comes after this window (#54).
                copyWindowsAtClick = copyWindows()
            }
            // The click may be reported after the window, and Safari's word that it created the window may come after
            // it too: wait for them a moment before calling it a change.
            lateClick = (DispatchWorkItem {}, front, now)
            schedulePendingFront(at: now.addingTimeInterval(DockIconRule.lateClick))
            considerPendingFront(timedOut: false)
            return
        }
        changeCurrent(to: next, front: number)
    }

    /// Looks at the front window again when the desktop changes: going to a desktop where a Safari window
    /// is in front is a change of profile like any other.
    private func reconsiderFront() {
        guard let front = lastFront, front.profile != nil, front.profile != currentProfileID else { return }
        lastFront = nil
        frontResolved(front.profile, number: front.number, isFinal: true)
    }

    private func changeCurrent(to id: UUID, front: Int?) {
        let left = currentProfileID
        currentProfileID = id
        currentFront = front
        if isOn {
            log.notice("the current profile is now \(self.position(id), privacy: .public) (was \(left.map(self.position) ?? "none", privacy: .public))")
            scheduleSave()
            scheduleDockIconCheck()
        }
        guard switchInFlight == nil else { return }
        wantSweep(.change, left: left)
    }

    // MARK: - Sweeps

    /// A sweep for the current profile, now or once it can run.
    /// `front`: the window in front, when it's known better than the tracker knows it (a switch's that has just worked).
    /// `raiseFirst`: raise `front` before the steps: the user's click, which a superseded sweep's bring-back covered.
    private func wantSweep(_ reason: MinimizeReason, left: UUID?, front: Int? = nil, raiseFirst: Bool = false) {
        guard isOn else {
            deferred = nil
            return
        }
        // A start or the setting waiting for this keeps its reason.
        let reason = deferred?.reason ?? reason
        let left = left ?? deferred?.left
        guard switchInFlight == nil, !safariStarting, let current = currentProfileID, let app = host.application else {
            deferred = (reason, left)
            return
        }
        deferred = nil
        sweptFor = current
        noteOwnSets()
        let generation = minimizer.supersede()
        // The window the tracker docks to now, not `lastFront`, which lags behind the reader's queue (#55).
        var sweep = makeSweep(reason, current: current, left: left, front: front ?? trackerFront, application: app.element)
        sweep.raiseFirst = raiseFirst && front != nil
        let minimizer = minimizer
        reader.queue.async { minimizer.sweep(sweep, generation: generation) }
    }

    /// A window on the list was still on its way into or out of the Dock when a sweep looked (#53): a sweep once its
    /// animation is over decides about it from what Safari says then.
    private func lookAgain() {
        guard isOn else { return }
        wantSweep(.lookAgain, left: nil)
    }

    private func runDeferred() {
        guard let deferred else { return }
        wantSweep(deferred.reason, left: deferred.left)
    }

    private func makeSweep(_ reason: MinimizeReason, current: UUID, left: UUID?, front: Int?, application: AXUIElement) -> WindowMinimizer.Sweep {
        // Its read decides the Dock icon rule unless a newer one has (#54): its token is taken when it reads.
        let reads = dockIconReads
        return WindowMinimizer.Sweep(
            application: application, current: current, left: left, front: front, reason: reason,
            resolve: host.makeResolver(),
            completion: { [weak self] outcome in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.sweepFinished(outcome, dockIconToken: outcome.readToken) }
                }
            },
            // The Dock icon's new window waits to be closed or minimized.
            spare: blankCandidate.map { [$0.number] } ?? [],
            dockedAtRequest: trackerFront,
            frontSerialAtRequest: minimizer.frontSerial(),
            readToken: { reads.take() }
        )
    }

    /// A sweep or switch is about to minimize or bring back windows, or has just done so.
    private func noteOwnSets() {
        ownSetsUntil = max(ownSetsUntil, Date().addingTimeInterval(MinimizeRules.animationAllowance))
    }

    /// `dockIconToken`: the token the sweep took for the Dock icon rule when it was asked for; nil when it doesn't
    /// decide it (turning the setting off).
    private func sweepFinished(_ outcome: WindowMinimizer.Outcome, dockIconToken token: Int? = nil) {
        logOutcome(outcome)
        if outcome.reason == .settingOff, outcome.superseded, !isOn, restoreAllRuns < Self.restoreAllRunsAtMost {
            // Turning the setting off was cut short (a switch meanwhile): the windows still on the list come back now.
            log.notice("bringing back the windows still on the list after turning the setting off was cut short")
            restoreAll()
        }
        if !outcome.minimized.isEmpty || !outcome.restored.isEmpty {
            // Their animations play on after the sets went out.
            noteOwnSets()
        }
        if let token, outcome.reason != .settingOff, let windows = outcome.windows, !outcome.superseded {
            applyDockIcon(decideDockIcon(windows: windows, complete: !outcome.incompleteRead), token: token, windows: windows)
        }
    }

    /// What was minimized and brought back, as counts and profile positions, why, and how long it took.
    /// Never titles or names.
    private func logOutcome(_ outcome: WindowMinimizer.Outcome) {
        func positions(_ ids: [UUID]) -> String {
            ids.isEmpty ? "" : " (profile \(ids.map(position).joined(separator: " ")))"
        }
        var notes: [String] = []
        if let matched = outcome.matched { notes.append("saved list matched: \(matched)") }
        if outcome.closed > 0 { notes.append("\(outcome.closed) on the list had closed") }
        if outcome.broughtBackByUser > 0 { notes.append("\(outcome.broughtBackByUser) on the list the user brought back") }
        if outcome.notMinimized > 0 { notes.append("\(outcome.notMinimized) didn't minimize") }
        if outcome.notRestored > 0 { notes.append("\(outcome.notRestored) didn't come back") }
        if outcome.spared > 0 { notes.append("\(outcome.spared) left open: in front when their turn came") }
        if outcome.unanswered > 0 { notes.append("\(outcome.unanswered) set(s) not confirmed within \(Int(StepTiming.confirmCap * 1000)) ms (sent again, or left on the list)") }
        if outcome.lateMinimizes > 0 { notes.append("\(outcome.lateMinimizes) on the list read as open while their minimize may still land: looking again") }
        if outcome.raisedFrontAgain { notes.append("raised the front window again") }
        if outcome.incompleteRead { notes.append("Safari didn't answer for every window") }
        if outcome.superseded { notes.append("stopped by a newer change") }
        let target = outcome.current.map { " for profile \(position($0))" } ?? ""
        let line = "minimized \(outcome.minimized.count)\(positions(outcome.minimized)), brought back \(outcome.restored.count)\(positions(outcome.restored))\(target) in \(outcome.milliseconds) ms, because \(outcome.reason.rawValue)\(notes.isEmpty ? "" : "; " + notes.joined(separator: "; ")); \(list.windows.count) on the list"
        if outcome.minimized.isEmpty && outcome.restored.isEmpty && notes.isEmpty {
            log.info("\(line, privacy: .public)")
        } else {
            log.notice("\(line, privacy: .public)")
        }
    }

    /// A profile's place for the log: its position in Safari's order, and in the bar if that's elsewhere (#88).
    private func position(_ id: UUID) -> String {
        host.logPlace(id)
    }

    // MARK: - Switches

    /// A switch to `profile` is starting (a button, the dropdown, the Dock icon, a closed tab reopening): what
    /// it sweeps once its window is main, with the generation, and a token for `switchFinished`. No sweep with
    /// the setting off, or while Safari starts.
    func switchStarting(to profile: UUID, reason: MinimizeReason, dockedAtClick: Int?) -> (sweep: WindowMinimizer.Sweep?, generation: Int, token: Int) {
        // A switch is a change: a sweep in progress stops before its next window. Not turning the setting off, which
        // brings every window on the list back; its raises give way to the switch instead (live test 16:40:17).
        minimizer.switchAskedFor()
        let generation = MinimizeRules.switchSupersedes(isOn: isOn) ? minimizer.supersede() : 0
        switchToken += 1
        let left = reason == .dockIcon ? nil : currentProfileID
        let broughtOut = reason == .dockIcon ? lastFront : nil
        let sweeps = isOn && !safariStarting && host.application != nil
        switchInFlight = SwitchInFlight(token: switchToken, profile: profile, left: left, reason: reason, broughtOut: broughtOut,
                                        dockedAtClick: dockedAtClick, frontSerialAtClick: minimizer.frontSerial(),
                                        spared: sweeps ? blankCandidate.map { [$0.number] } ?? [] : [], sweeps: sweeps)
        guard sweeps, let app = host.application else {
            return (nil, generation, switchToken)
        }
        sweptFor = profile
        noteOwnSets()
        let sweep = makeSweep(reason, current: profile, left: left, front: nil, application: app.element)
        return (sweep, generation, switchToken)
    }

    /// A switch is done. Once its window was in front, its profile is current. A change made meanwhile, or a
    /// switch that didn't get its window in front, is swept for now. `front`: the switch's window.
    ///
    /// The user's click wins (#55): if the tracker docks to another profile's window that's neither the switch's
    /// nor the one docked at the click, the user brought it forward meanwhile. The switch then counts as not done,
    /// and the current profile follows that window.
    ///
    /// `bounceUntil`: the switch raised its window again over the one docked at the click, so a return to that one
    /// docked before then is the click's own bounce, not the user's (MinimizeRules.bounceUntil, #55 review).
    func switchFinished(token: Int, profile: UUID, succeeded: Bool, front: Int? = nil, bounceUntil: Date? = nil) {
        guard let inFlight = switchInFlight, inFlight.token == token else { return }
        switchInFlight = nil
        if MinimizeProbe.shared.isOn {
            let docked = minimizer.frontChanges(since: inFlight.frontSerialAtClick)
                .map { "\($0.serial):\($0.number.map(String.init) ?? "none")" }.joined(separator: " ")
            MinimizeProbe.shared.note("a switch to window \(front.map(String.init) ?? "none") finished (\(succeeded ? "done" : "not done"), raised again: \(bounceUntil != nil ? "yes" : "no")); docked at the click: \(inFlight.dockedAtClick.map(String.init) ?? "none"), then: \(docked.isEmpty ? "nothing" : docked)")
        }
        var succeeded = succeeded
        // The user's click won: nothing else becomes current over it, the window macOS brought out included (review of
        // fdb7246, 11).
        var clickWon = false
        if succeeded, let docked = host.dockedFront, let number = docked.number,
           MinimizeRules.clickWins(docked: number, dockedProfile: docked.profile, target: front, switchProfile: profile,
                                   dockedAtClick: inFlight.dockedAtClick, dockedSince: inFlight.dockedSince, bounceUntil: bounceUntil,
                                   landingProfile: minimizer.landing(number)),
           let clicked = docked.profile {
            log.notice("a window of profile \(self.position(clicked), privacy: .public) came to the front during the switch: the user's click wins")
            succeeded = false
            clickWon = true
            currentFront = number
            if currentProfileID != clicked {
                let left = currentProfileID
                currentProfileID = clicked
                if isOn {
                    log.notice("the current profile is now \(self.position(clicked), privacy: .public) (was \(left.map(self.position) ?? "none", privacy: .public))")
                    scheduleSave()
                }
            }
        }
        // The switch's own sweep, with its window in front, covers what waited meanwhile: another sweep now would stop
        // it, and take the window being left for the front one (#55). Not when it spared the Dock icon's window and
        // that one no longer waits for its verdict: a sweep runs now, with the switch's window as its front, whatever
        // reason waited (#56 review).
        let followUp = !MinimizeRules.switchCovers(deferred: deferred?.reason, switchSpared: inFlight.spared, candidate: blankCandidate?.number)
        if succeeded, inFlight.sweeps, deferred != nil, !followUp {
            deferred = nil
        }
        if succeeded {
            currentFront = front ?? currentFront
            if currentProfileID != profile {
                let left = currentProfileID
                currentProfileID = profile
                if isOn {
                    log.notice("the current profile is now \(self.position(profile), privacy: .public) (was \(left.map(self.position) ?? "none", privacy: .public))")
                    scheduleSave()
                }
            }
        } else {
            // Its sweep runs only once its window is main.
            if sweptFor == inFlight.profile {
                sweptFor = nil
            }
            if !clickWon, let broughtOut = inFlight.broughtOut, let id = broughtOut.profile, id != currentProfileID {
                // The Dock icon's window didn't come: the window macOS brought out stays, as a change of profile.
                changeCurrent(to: id, front: broughtOut.number)
                return
            }
        }
        scheduleDockIconCheck()
        if let current = currentProfileID, current != sweptFor || deferred != nil || followUp {
            // After a switch that worked, its window is the front one, though the tracker may not have followed yet.
            wantSweep(followUp && deferred == nil ? .dockIcon : .change, left: inFlight.left, front: succeeded ? front : nil)
        }
        if inFlight.reason == .dockIcon {
            if succeeded {
                // The current profile's window is in front: now the window Safari brought out goes.
                settleBlankCandidate(waitingUntil: Date().addingTimeInterval(DockIconBlankWindow.reportWait), currentAtSwitch: currentProfileID)
            } else {
                blankCandidate = nil
            }
        }
    }

    // MARK: - Windows opening, Safari starting and quitting

    /// One of Safari's Accessibility notifications.
    func notified(_ name: String, element: AXUIElement? = nil) {
        if name == kAXWindowDeminiaturizedNotification, let element, isOn, minimizer.awaitsWindowsOut {
            // A window kept on the list after an un-minimize Safari didn't confirm comes off once it's out (#53 review):
            // matched against the elements kept, without asking Safari, as a read nobody waits on.
            let minimizer = minimizer
            host.backgroundRead("came out of the Dock \(CFHash(element))") {
                minimizer.cameOutOfDock(element)
            }
        }
        switch name {
        case kAXWindowCreatedNotification:
            lastWindowCreatedAt = Date()
            if safariStarting {
                scheduleStartCheck(after: Self.startQuiet)
            }
            // A minimize seems to make Safari post one too (#55): during Side Tabs' own sets, the sweep decides.
            if Date() >= ownSetsUntil {
                scheduleDockIconCheck()
            }
        case kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification:
            // Right after a sweep, its outcome has decided already (#51).
            if Date() >= ownSetsUntil {
                scheduleDockIconCheck()
            }
        case kAXFocusedWindowChangedNotification, kAXUIElementDestroyedNotification:
            scheduleDockIconCheck()
        default:
            break
        }
    }

    /// A window has appeared and its profile has been read. One that comes to the front is a change of
    /// profile; one of another profile that stays behind (History → Reopen All Windows from Last Session, say)
    /// is decided once it has settled.
    func windowAppeared(number: Int?, profile: ProfileResolution, createdAt: Date) {
        if let number, MinimizeProbe.shared.isOn {
            let minimizer = minimizer
            reader.queue.async { minimizer.noteCreated(number) }
        }
        if let number {
            windowCreatedAt = windowCreatedAt.filter { createdAt.timeIntervalSince($0.value) < 10 }
            windowCreatedAt[number] = createdAt
            if lateClick?.front.number == number {
                // Safari created the window waiting to be told apart: the click may have (#54).
                considerPendingFront(timedOut: false)
            }
        }
        // A window opened without a switch (#87) isn't swept for opening behind.
        if exemption.claims(number: number, profile: profile.profileID, at: Date()) { return }
        guard isOn, let number, let id = profile.profileID, id != currentProfileID else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + ProfileReader.settleTime) { [weak self] in
            guard let self, self.isOn, self.lastFront?.number != number, self.trackerFront != number, self.currentProfileID != id,
                  !self.exemption.isExempt(number), let app = self.host.application else { return }
            // Not a window on the list or in flight, nor a minimized one: a minimize seems to make Safari post a
            // window-created notification (#55).
            let minimizer = self.minimizer
            self.reader.queue.async { [weak self] in
                guard minimizer.isNewOpenWindow(number, application: app.element) else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.isOn, self.trackerFront != number, self.currentProfileID != id else { return }
                        self.log.notice("a window of profile \(self.position(id), privacy: .public) opened behind the front one")
                        self.wantSweep(.openedBehind, left: nil)
                    }
                }
            }
        }
    }

    /// Safari launched while Side Tabs was running.
    func safariLaunched() {
        safariStarting = true
        lastWindowCreatedAt = Date()
        lastFront = nil
        scheduleStartCheck(after: Self.startQuiet)
    }

    private func scheduleStartCheck(after delay: TimeInterval) {
        startCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.startCheck = nil
            self?.checkSafariStarted()
        }
        startCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Once Safari stops opening windows (none new for `startQuiet`) and the front window's profile is known.
    private func checkSafariStarted() {
        guard safariStarting else { return }
        let quiet = Date().timeIntervalSince(lastWindowCreatedAt)
        guard quiet >= Self.startQuiet else {
            if startCheck == nil {
                scheduleStartCheck(after: Self.startQuiet - quiet + 0.05)
            }
            return
        }
        // Until a profile window is in front, frontResolved looks again.
        guard isOn, let front = lastFront, let id = front.profile else { return }
        safariStarting = false
        if currentProfileID != id {
            log.notice("the current profile is now \(self.position(id), privacy: .public), the front window's once Safari started")
            currentProfileID = id
        }
        deferred = nil
        wantSweep(.safariStarted, left: nil)
        scheduleDockIconCheck()
    }

    func safariQuit() {
        // A sweep in progress stops: its elements are dead (review of fdb7246, 10).
        _ = minimizer.supersede()
        safariStarting = false
        startCheck?.cancel()
        startCheck = nil
        lastFront = nil
        switchInFlight = nil
        deferred = nil
        blankCandidate = nil
        windowCreatedAt = [:]
        cancelLateClick()
        disarmDockIconNow()
        // The list waits to be matched by UUID against the next Safari's windows; the file keeps it meanwhile.
        let minimizer = minimizer
        reader.queue.async { minimizer.safariQuit() }
    }

    // MARK: - Reopening a closed tab

    /// With the setting on, a closed tab of another profile reopens after a switch to that profile, the way
    /// its button switches: Safari's own way of bringing that profile's window forward may not bring back a
    /// minimized window. `profileKey` is the profile of the window cleanup picked, as its copy's snapshots
    /// carry it. Says whether a switch started; `then` runs on the main thread once it's done, with whether
    /// the profile's window came to the front.
    func switchBeforeReopening(profileKey: String?, then: @escaping (Bool) -> Void) -> Bool {
        guard isOn else { return false }
        let key = ProfileKey(snapshotProfile: profileKey)
        guard let profile = host.profiles.first(where: { $0.key == key }), profile.id != currentProfileID else { return false }
        log.notice("reopening a closed tab of profile \(self.position(profile.id), privacy: .public): switching to it first")
        return host.beginSwitch(to: profile, reason: .switched, then: then)
    }

    // MARK: - The Dock icon

    /// Decides about the window the Dock icon brought out, once the current profile's window is in front
    /// (DockIconBlankWindow): closes it if Safari opened it on the click and its copy reports it untouched, and
    /// otherwise minimizes it with a sweep, as before. Waits a little for the copy's report, and for Safari's word
    /// that the window was created, if they haven't come yet.
    /// `currentAtSwitch`: the current profile once the switch was done; a change since leaves the window open (#56).
    private func settleBlankCandidate(waitingUntil deadline: Date, currentAtSwitch: UUID?) {
        guard let candidate = blankCandidate else { return }
        let createdAt = windowCreatedAt[candidate.number]
        let newWindows = newCopyWindows(of: candidate.profile)
        let verdict = DockIconBlankWindow.verdict(
            onList: list.contains(candidate.number), createdAt: createdAt, clickAt: candidate.clickAt,
            newWindows: newWindows
        )
        let waiting = verdict == .keep(.noReport) || (verdict == .keep(.notNew) && createdAt == nil)
        if waiting, Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.settleBlankCandidate(waitingUntil: deadline, currentAtSwitch: currentAtSwitch)
            }
            return
        }
        blankCandidate = nil
        let position = position(candidate.profile)
        switch verdict {
        case .close:
            // The copy's report may be older than what the user has done since: a window they picked, or a change of
            // profile, stays open, and that change's sweep does the rest (#56).
            // While a switch is on its way, the tracker's window in front says nothing yet (#56 review).
            switch DockIconBlankWindow.beforeClose(candidate: candidate.number, front: trackerFront,
                                                   currentAtSwitch: currentAtSwitch, currentNow: currentProfileID,
                                                   switchInFlight: switchInFlight != nil) {
            case .look:
                break
            case .leaveOpen:
                log.notice("left the window Safari brought out in profile \(position, privacy: .public) on the Dock click open: it's in front now")
                return
            case .minimize:
                log.notice("didn't close the window Safari brought out in profile \(position, privacy: .public) on the Dock click: a switch is on its way, or the current profile has changed since; minimizing it instead")
                wantSweep(.dockIcon, left: nil)
                return
            }
            guard let app = host.application else { return }
            let minimizer = minimizer
            let copyTabCount = newWindows?.first?.tabs.count
            reader.queue.async { [weak self] in
                let result = minimizer.closeBlankWindow(candidate.number, copyTabCount: copyTabCount, application: app.element)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        switch result {
                        case .closed:
                            self.log.notice("closed the blank window Safari opened in profile \(position, privacy: .public) on the Dock click")
                        case .kept(let reason):
                            // When in doubt, minimize; never close (#56).
                            self.log.notice("didn't close the window Safari opened in profile \(position, privacy: .public) on the Dock click: \(reason, privacy: .public); minimizing it instead")
                            self.wantSweep(.dockIcon, left: nil)
                        }
                    }
                }
            }
        case .keep(let reason):
            log.notice("kept the window Safari brought out in profile \(position, privacy: .public) on the Dock click, and minimized it: \(reason.rawValue, privacy: .public)")
            wantSweep(.dockIcon, left: nil)
        }
    }

    /// The windows of `profile`'s copy that weren't there at the click (`copyWindowsAtClick`), private ones left
    /// out. Nil when the profile's copy isn't known or isn't live, or nothing was noted at the click.
    private func newCopyWindows(of profile: UUID) -> [BrowserWindow]? {
        guard let key = host.profiles.first(where: { $0.id == profile })?.key, let atClick = copyWindowsAtClick else { return nil }
        let copies = store.liveSnapshots.values.filter { ProfileKey(snapshotProfile: $0.profile) == key }
        guard !copies.isEmpty else { return nil }
        return copies.flatMap { snapshot in
            snapshot.windows.filter { !$0.incognito && !(atClick[snapshot.instance]?.contains($0.id) ?? false) }
        }
    }

    /// The copies' windows now, by instance.
    private func copyWindows() -> [String: Set<Int>] {
        store.liveSnapshots.mapValues { Set($0.windows.map(\.id)) }
    }

    /// Something holding Safari back started or ended (#54): asleep, the screen locked and the like.
    func holdsChanged() {
        // HoldWatcher tells of every app's hiding, unhiding and quitting: only a change of the holds the rule uses
        // takes a look (#54 review).
        guard holdGate.changed(to: currentHolds?() ?? []) else { return }
        scheduleDockIconCheck()
    }

    /// The holds the rule decided with last, seeded by every decision (HoldGate).
    private var holdGate = HoldGate()

    /// `retry`: a look again after a read that couldn't tell; anything else starts the count of those over.
    private func scheduleDockIconCheck(retry: Bool = false) {
        guard isOn else {
            disarmDockIconNow()
            return
        }
        if !retry {
            dockIconRetries = 0
        }
        dockIconCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.dockIconCheck = nil
            self?.checkDockIconRule()
        }
        dockIconCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (retry ? ProfileReader.settleTime : 0.1), execute: work)
    }

    /// Arms or disarms the watcher (DockIconRule.decide). No read while the docked window is an open window of the
    /// current profile on a desktop being shown, or while something holds Safari back: the rule can't apply then
    /// (#51, #54). Otherwise reads Safari's windows off the main thread, as a read nobody waits on, and decides once
    /// the answer is in, with what's in front then.
    private func checkDockIconRule() {
        let token = nextDockIconToken()
        guard isOn, let current = currentProfileID, let app = host.application else {
            applyDockIcon(.disarm, token: token, windows: nil)
            return
        }
        let first = decideDockIcon(windows: nil, complete: false)
        guard first == .unsure else {
            applyDockIcon(first, token: token, windows: nil)
            return
        }
        let resolve = host.makeResolver()
        let minimizer = minimizer
        // The read takes its token when it starts, not when it's asked for: a check asked for while an older one's
        // read is still queued is skipped (backgroundRead), and tokens follow the order reads ran in (#54 review).
        let reads = dockIconReads
        host.backgroundRead("the Dock icon rule") { [weak self] in
            let token = reads.take()
            let read = minimizer.readSettledWindows(application: app.element, resolve: resolve)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.currentProfileID == current else { return }
                    self.applyDockIcon(self.decideDockIcon(windows: read.windows, complete: read.complete), token: token, windows: read.windows)
                }
            }
        }
    }

    private func nextDockIconToken() -> Int {
        dockIconReads.take()
    }

    /// The rule's decision with what's known now: the setting, the current profile, what holds Safari back, and the
    /// docked window, with `windows` from a read if there is one.
    private func decideDockIcon(windows: [ProfileWindow]?, complete: Bool) -> DockIconRule.Decision {
        let holds = currentHolds?() ?? []
        return DockIconRule.decide(isOn: isOn, current: currentProfileID, held: !DockIconRule.holdsThatCount(holds).isEmpty,
                            frontIsCurrentAndShown: currentProfileID.map(dockedIsCurrentAndShown) ?? false,
                            windows: windows, complete: complete)
    }

    /// Applies a decision unless a newer one has been applied (#54). A read that couldn't tell changes nothing, and
    /// is made again after `ProfileReader.settleTime`, up to `DockIconRule.unsureRetries` times.
    ///
    /// Once applied, it seeds the hold gate with the holds it was made with: holds there when Side Tabs started (the
    /// screen locked during an update, say) and ending later are then a change, which takes a look (#54 review).
    private func applyDockIcon(_ decision: DockIconRule.Decision, token: Int, windows: [ProfileWindow]?) {
        // On the same turn of the main thread as the decision, so the holds it was made with.
        guard let decision = DockIconRule.apply(decision, holds: currentHolds?() ?? [], token: token, tokens: dockIconReads, gate: &holdGate) else {
            log.info("an older read of Safari's windows for the Dock icon rule came in after a newer one: ignored")
            return
        }
        if let windows {
            minimizedAtLastRead = Set(windows.filter(\.isMinimized).map(\.number))
        }
        switch decision {
        case .arm:
            dockIconRetries = 0
            setDockIconRule(applies: true)
        case .disarm:
            dockIconRetries = 0
            setDockIconRule(applies: false)
        case .unsure:
            guard dockIconRetries < DockIconRule.unsureRetries else {
                log.info("Safari's windows still can't tell whether the current profile has an open window: the Dock icon rule stays as it is")
                return
            }
            dockIconRetries += 1
            scheduleDockIconCheck(retry: true)
        }
    }

    /// Disarms now, over any read still on its way.
    private func disarmDockIconNow() {
        applyDockIcon(.disarm, token: nextDockIconToken(), windows: nil)
    }

    /// Whether the tracker's docked window, not `lastFront`, which lags behind the reader's queue, is a window of
    /// `current` on a desktop being shown (#51, #54).
    private func dockedIsCurrentAndShown(_ current: UUID) -> Bool {
        guard let docked = host.dockedFront, let number = docked.number else { return false }
        return DockIconRule.frontRulesOut(current: current, frontProfile: docked.profile,
                                          frontShown: docked.profile == current && tracker.isOnActiveSpace(windowNumber: number))
    }

    private func setDockIconRule(applies: Bool) {
        guard applies != dockIconArmed else { return }
        dockIconArmed = applies
        dockIconClickAt = nil
        if applies {
            dockIconWatcher?.arm()
            log.notice("the current profile has no open window: watching for a click on Safari's Dock icon\(self.dockIconWatcher == nil ? " (no watcher yet)" : "", privacy: .public)")
        } else {
            dockIconWatcher?.disarm()
            cancelLateClick()
            log.notice("no longer watching for a click on Safari's Dock icon")
        }
    }

    private func dockIconClicked() {
        guard isOn, dockIconArmed else { return }
        dockIconClickAt = Date()
        log.notice("a click on Safari's Dock icon")
        if lateClick == nil {
            // What the copies have now: a window the click makes Safari open is one not among these (#54). When the
            // window it brought out came first, they were noted then.
            copyWindowsAtClick = copyWindows()
        }
        // The window it brought out came first.
        considerPendingFront(timedOut: false)
    }

    /// Where the window `number` came from, as far as is known now (#54).
    private func origin(of number: Int?) -> DockIconRule.Origin {
        guard let number else { return DockIconRule.Origin() }
        return DockIconRule.Origin(cameOutOfDock: list.contains(number) || minimizedAtLastRead.contains(number),
                                   createdAt: windowCreatedAt[number])
    }

    /// Looks again at a window of another profile that came to the front while the rule applied: with the click in
    /// and the window one the click can bring, it's the click's doing. Otherwise, while the click or Safari's word
    /// that it created the window may still come, it waits; and once that's over, it's a change of profile.
    private func considerPendingFront(timedOut: Bool) {
        guard let pending = lateClick else { return }
        let resolution: ProfileResolution = pending.front.profile.map { .profile($0) } ?? .noProfile
        let origin = origin(of: pending.front.number)
        if DockIconRule.broughtByClick(windowProfile: resolution, current: currentProfileID, clickAt: dockIconClickAt, windowAt: pending.at,
                                       origin: origin) {
            cancelLateClick()
            dockIconBroughtOut(pending.front)
            return
        }
        if let clickAt = dockIconClickAt, DockIconRule.mayStillLearnOrigin(origin, clickAt: clickAt, now: Date()) {
            // Safari reports a window it created a moment after it comes to the front.
            schedulePendingFront(at: clickAt.addingTimeInterval(DockIconRule.clickWindow))
            return
        }
        guard timedOut else { return }
        cancelLateClick()
        guard let id = pending.front.profile else { return }
        changeCurrent(to: id, front: pending.front.number)
    }

    /// When the window waiting in `lateClick` is looked at for the last time.
    private func schedulePendingFront(at deadline: Date) {
        guard let pending = lateClick else { return }
        pending.work.cancel()
        let work = DispatchWorkItem { [weak self] in self?.considerPendingFront(timedOut: true) }
        lateClick = (work, pending.front, pending.at)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow), execute: work)
    }

    private func cancelLateClick() {
        lateClick?.work.cancel()
        lateClick = nil
    }

    /// A click on the Dock icon brought out another profile's window: a window opens in the current profile
    /// instead (or one the user minimized comes back, as a switch would), where the closed one was, and the
    /// window macOS brought out goes back into the Dock once it's in front (the switch's sweep minimizes it).
    private func dockIconBroughtOut(_ front: Front) {
        let clickAt = dockIconClickAt
        dockIconClickAt = nil
        guard let current = currentProfileID, let profile = host.profiles.first(where: { $0.id == current }),
              let other = front.profile else { return }
        let onList = front.number.map(list.contains) ?? false
        log.notice("the Dock icon brought out a window of profile \(self.position(other), privacy: .public) (\(onList ? "one Side Tabs minimized" : "not on the list: Safari may have opened it", privacy: .public)); a window of profile \(self.position(current), privacy: .public) comes instead")
        // One that isn't on the list may be a blank window Safari opened on the click: closed rather than minimized
        // once the current profile's window is in front, if it's still untouched.
        if !onList, let number = front.number, let clickAt {
            blankCandidate = BlankCandidate(number: number, profile: other, clickAt: clickAt)
        }
        // Timed from the click on the icon, not from the sidebar's last press.
        if !host.beginSwitch(to: profile, reason: .dockIcon, frame: closedFrame, clickAt: clickAt) {
            // The window macOS brought out stays, as a change of profile.
            blankCandidate = nil
            changeCurrent(to: other, front: front.number)
        }
    }
}
