import AppKit
@preconcurrency import ApplicationServices
import os

/// Minimizes the other profiles' windows and brings the current profile's back, for "Minimize other
/// profiles' windows" (#42), through Accessibility on ProfileReader's queue, one window at a time.
///
/// What to do comes from MinimizeRules; this reads Safari's windows and carries it out. Each window is a
/// work item of its own on the queue, so what's queued meanwhile (reading a new window's profile, a switch)
/// doesn't wait for the whole sweep, and a newer change stops a sweep before its next window, as the
/// generation counter does for switches.
///
/// One set at a time (#51, after the 1.4.2 live test): Safari plays one minimize or un-minimize animation at a time
/// and answers nothing meanwhile, so sets sent together only stack up in its queue, where a click waits behind all
/// of them. A step looks at its window first (no answer is never a yes: it looks again), sends one set with a short
/// messaging timeout (`setTimeout`), then confirms it with short looks every `StepTiming.lookInterval`, via
/// `asyncAfter`, until the window reads as asked. Between looks the queue is free: a switch or a toolbar read runs at
/// once, and a click waits at most the one animation in progress. A bring-back not confirmed within
/// `StepTiming.confirmCap` is sent again, a few times, then left on the list for the next change. Until it's
/// confirmed, the window is in flight and counts as it will be, for sweeps and switches alike.
///
/// It owns the list of windows Side Tabs minimized, and reports each change to it (`onListChanged`), so
/// SafariProfiles can save it. Only used on `reader.queue`, apart from `supersede` and `isLatest`.
nonisolated final class WindowMinimizer: @unchecked Sendable {
    /// A change of profile, gathered on the main thread.
    struct Sweep: @unchecked Sendable {
        let application: AXUIElement
        /// The profile now current.
        let current: UUID
        /// The profile it changed from, whose frontmost window is noted as used last.
        let left: UUID?
        /// The window in front, the target of the change, which is never touched. A switch fills it in
        /// once the window is Safari's main window.
        var front: Int?
        let reason: MinimizeReason
        /// Which profile a window belongs to, with what the app knew.
        let resolve: ProfileResolver
        /// Runs on the reader's queue when the sweep is over.
        let completion: @Sendable (Outcome) -> Void
        /// Windows to leave alone: the Dock icon's new window, while Side Tabs decides whether to close it.
        var spare: Set<Int> = []
        /// The window the tracker docked to when the sweep was asked for (#55): a window docked to after that is one
        /// the user brought forward, which the steps leave alone and which stops the sweep if it's another profile's.
        var dockedAtRequest: Int?
        /// `WindowMinimizer.frontSerial()` at the request.
        var frontSerialAtRequest = 0
        /// A return to the window docked at the request, after the sweep's front window, docked before this isn't the
        /// user's: the switch raised its target again over it (MinimizeRules.bounceUntil, #55 review).
        var ignoresReturnsUntil: Date?
        /// Takes the Dock icon rule's token when the sweep reads Safari's windows, so tokens follow the order reads ran
        /// in (#54 review). Nil for a sweep whose read doesn't decide the rule.
        var readToken: (@Sendable () -> Int)?
        /// Raise `front` first: it's the window the user clicked, and a window an earlier sweep brought back took
        /// main from it (#55).
        var raiseFirst = false
        /// Reads made again after one Safari didn't answer for every window.
        var readAttempts = 0
    }

    /// What a sweep did, for the log and the Dock icon rule.
    struct Outcome: Sendable {
        var reason: MinimizeReason
        var current: UUID?
        /// The profile of each window minimized, and of each brought back.
        var minimized: [UUID] = []
        var restored: [UUID] = []
        /// Windows Safari didn't minimize or bring back: the next change tries again.
        var notMinimized = 0
        /// Windows left open because they were in front when their step came: the user clicked them (#55).
        var spared = 0
        var notRestored = 0
        /// Windows that came off the list before the sweep: closed, or brought back by the user.
        var closed = 0
        var broughtBackByUser = 0
        /// The front window was raised again after the last window came back.
        var raisedFrontAgain = false
        /// A newer change stopped it.
        var superseded = false
        /// Safari didn't answer for every window, so none came off the list for having closed.
        var incompleteRead = false
        /// Windows on the list that read as open while their minimize may still land: kept, and looked at again (#53).
        var lateMinimizes = 0
        /// Sets not confirmed within `StepTiming.confirmCap`: a bring-back sent again, or a set left on the list.
        var unanswered = 0
        /// How the saved list was matched, when this sweep matched it.
        var matched: String?
        /// The Dock icon rule's token, taken when the sweep read Safari's windows.
        var readToken: Int?
        var milliseconds = 0
        /// Safari's windows once it's done, as far as known, for the Dock icon rule. Nil if not read.
        var windows: [ProfileWindow]?
    }

    /// How long Safari is given to answer a set of AXMinimized, a step's look before it, and each look confirming it
    /// (#51). Safari answers a set only once its animation is over, and nothing while one plays, so this is short: a
    /// set that times out has been delivered, and the step's looks confirm it. A look that times out is no answer,
    /// and is made again.
    static let setTimeout: TimeInterval = 0.05
    /// Raise the sweep's front window again when a window it brought back lands over it: Safari makes the window that
    /// lands main (the 1.4.2 live test). Right after each landing, and once more at the end.
    static let raisesFrontAfterRestoring = true

    private let reader: ProfileReader
    private var query: AXQuery { reader.query }
    /// For the sets and the look before each, with `setTimeout`.
    private let setQuery = AXQuery(timeout: WindowMinimizer.setTimeout)
    private let latest = OSAllocatedUnfairLock(initialState: 0)
    /// Counts switches asked for: a run started before the latest one doesn't raise over the user's choice.
    private let switches = OSAllocatedUnfairLock(initialState: 0)
    /// The window the tracker docks to, published from the main thread as soon as the tracker has read it (#55),
    /// without waiting for anything on the reader's queue.
    private let front = OSAllocatedUnfairLock(initialState: FrontState())

    /// The front window as published, and the windows docked to before it, each with the serial of the change.
    private struct FrontState {
        var current: PublishedFront?
        var serial = 0
        var history: [(serial: Int, docked: DockedWindow)] = []
    }
    private let log = Logger(subsystem: SideTabsBridge.appBundleIdentifier, category: "profiles")

    // Only used on `reader.queue`.
    /// The windows Side Tabs minimized.
    private(set) var list = MinimizedList()
    /// A saved list not matched yet against Safari's windows: from before a restart of Side Tabs (same
    /// Safari) or of Safari. Matched at the next complete read.
    private var unmatched: (list: MinimizedList, sameSafari: Bool)?
    /// Windows minimized or brought back a moment ago, whose animation may not be over.
    private var inFlight: [Int: WindowInFlight] = [:]
    /// A look again is due once the allowance is over (#53).
    private var lookAgainDue = false
    /// At most `LookAgainBudget.looks` looks again per window (#53 review).
    private var lookAgainBudget = LookAgainBudget()
    /// Windows kept on the list after an un-minimize Safari didn't confirm: they come off once a read shows them open,
    /// or Safari says they came out of the Dock (#53 review).
    private var awaitingOpen: [Int: AXUIElement] = [:] {
        didSet { awaitingOpenCount.withLock { $0 = awaitingOpen.count } }
    }
    private let awaitingOpenCount = OSAllocatedUnfairLock(initialState: 0)

    /// Whether any window waits to be read open, for the main thread: Safari's deminiaturized notices are looked at
    /// only then (#53 review). Any thread.
    var awaitsWindowsOut: Bool { awaitingOpenCount.withLock { $0 } > 0 }

    /// A set has gone out and Safari hasn't answered a look since: its animation plays, and anything that asks
    /// Safari now waits for it. Sweeps wait meanwhile, and so do background reads (`isSetInProgress`).
    private var setInProgress = false {
        didSet { setInProgressMirror.withLock { $0 = setInProgress } }
    }
    private let setInProgressMirror = OSAllocatedUnfairLock(initialState: false)
    /// A run has a set out that isn't confirmed or given up yet: a newer sweep waits for it to resolve, so two runs never
    /// touch the same window's entries at once (review of fdb7246, 7). A superseded run resolves at its first answered
    /// look, so the wait is one animation at most. Only on `reader.queue`.
    private var pendingSetOut = false

    /// Whether a set's animation is playing, as far as Side Tabs can tell: background reads wait while it is, rather
    /// than wait on Safari on the queue (#51, after the live test). Any thread.
    var isSetInProgress: Bool { setInProgressMirror.withLock { $0 } }

    /// The windows Side Tabs is bringing back, or brought back a moment ago (`StepTiming.landingGrace`), with the
    /// profile of the sweep or switch that did: one landing in front isn't the user's change of profile (#55).
    private let landings = OSAllocatedUnfairLock(initialState: [Int: (profile: UUID, until: Date)]())

    /// The profile of the sweep or switch bringing back window `number`, while it lands and for a moment after. Any
    /// thread.
    func landing(_ number: Int) -> UUID? {
        let now = Date()
        return landings.withLock { all in
            all = all.filter { $0.value.until > now }
            return all[number]?.profile
        }
    }

    /// Notes a bring-back: `profile` when it's sent (nil keeps the one noted), `until` when it lands or is given up.
    private func noteLanding(_ number: Int, profile: UUID?, until: Date) {
        landings.withLock { all in
            guard let profile = profile ?? all[number]?.profile else { return }
            all[number] = (profile, until)
        }
    }
    /// Set once, before the first sweep.
    var onListChanged: (@Sendable (MinimizedList) -> Void)?
    /// A window on the list read as open while its minimize may still land, or an un-minimize timed out: once the
    /// animation is over, the windows should be looked at again with a sweep (#53). Runs on the reader's queue.
    /// Set once, before the first sweep.
    var onLookAgain: (@Sendable () -> Void)?

    init(reader: ProfileReader) {
        self.reader = reader
    }

    // MARK: - Generations

    /// A new change: any sweep in progress stops before its next window. Any thread.
    func supersede() -> Int {
        latest.withLock { value -> Int in
            value += 1
            return value
        }
    }

    func isLatest(_ generation: Int) -> Bool {
        latest.withLock { $0 } == generation
    }

    /// A switch is asked for. Any thread.
    func switchAskedFor() {
        switches.withLock { $0 += 1 }
    }

    /// The switches asked for so far. Any thread.
    var switchCount: Int { switches.withLock { $0 } }

    // MARK: - The front window (#55)

    /// The window the tracker docks to now, for the steps of a sweep in progress: never minimized, and when it's
    /// another profile's, the sweep stops. Any thread; MinimizeOtherProfiles calls it on the main thread when the
    /// tracker docks to another window (`resolved` false) and again once its profile is known.
    func publishFront(_ published: PublishedFront?) {
        let changed = front.withLock { state -> Bool in
            defer { state.current = published }
            if state.current?.number != published?.number {
                state.serial += 1
                state.history.append((state.serial, DockedWindow(published?.number, at: Date())))
                if state.history.count > 32 { state.history.removeFirst(state.history.count - 32) }
            }
            return state.current != published
        }
        if changed {
            let what = published.map { "window \($0.number), \($0.resolved ? ($0.profile == nil ? "no profile" : "its profile known") : "its profile being read")" } ?? "none"
            log.info("the front window for sweeps: \(what, privacy: .public)")
        }
    }

    /// The serial of the last change of front window, for a sweep's request: the windows docked to after it are the
    /// ones a step compares with. Any thread.
    func frontSerial() -> Int {
        front.withLock { $0.serial }
    }

    /// The changes of front window since `serial`, with their serials, for the probe's log of a switch (#55 review).
    /// Any thread.
    func frontChanges(since serial: Int) -> [(serial: Int, number: Int?)] {
        front.withLock { state in state.history.filter { $0.serial > serial }.map { ($0.serial, $0.docked.number) } }
    }

    /// The front window now, with the windows docked to since `serial`, in order.
    private func frontSince(_ serial: Int) -> (front: PublishedFront?, dockedSince: [DockedWindow]) {
        front.withLock { state in
            (state.current, state.history.filter { $0.serial > serial }.map(\.docked))
        }
    }

    // MARK: - The list

    /// The saved list, at launch. For the same Safari its window numbers still apply, so a switch can use it
    /// right away; after a restart of Safari it waits to be matched by UUID. Call on `reader.queue`.
    func load(_ saved: MinimizedList, sameSafari: Bool) {
        unmatched = (saved, sameSafari)
        list = sameSafari ? saved : MinimizedList()
    }

    /// Safari quit: its window numbers mean nothing now, so the list waits to be matched against the next
    /// Safari's windows by UUID. The file keeps it meanwhile. Call on `reader.queue`.
    func safariQuit() {
        if !list.isEmpty {
            unmatched = (list, false)
        } else if let pending = unmatched {
            unmatched = (pending.list, false)
        }
        list = MinimizedList()
        inFlight = [:]
        awaitingOpen = [:]
        lookAgainBudget = LookAgainBudget()
        setInProgress = false
        pendingSetOut = false
    }

    /// Turning the setting on: windows already minimized count as the user's. Call on `reader.queue`.
    func clear() {
        unmatched = nil
        inFlight = [:]
        awaitingOpen = [:]
        lookAgainBudget = LookAgainBudget()
        setInProgress = false
        pendingSetOut = false
        setList(MinimizedList())
    }

    /// What became of the Dock icon's blank window.
    enum BlankClose: Equatable, Sendable {
        case closed
        /// Not closed, and why: it's minimized instead, as any other profile's window.
        case kept(String)
    }

    /// Closes Safari's window `number` with its close button: the blank window Safari opened on a click on its
    /// Dock icon (DockIconBlankWindow), and nothing else. Looks at it first, right before pressing close (#56): its
    /// copy's report may be older than what the user has done since, and the close may have waited behind a sweep.
    /// It closes only when the look says it's still blank (DockIconBlankWindow.lookKeeps); otherwise, or if Safari
    /// doesn't answer, it stays to be minimized. `copyTabCount`: the tabs its copy reports. Call on `reader.queue`.
    ///
    /// The close button rather than the extension: it acts on exactly the window Accessibility knows by that
    /// number, with no matching to the copy's window ids, and doesn't wait on the extension, which can run
    /// seconds late under load. A window with one tab closes without Safari asking.
    func closeBlankWindow(_ number: Int, copyTabCount: Int?, application: AXUIElement) -> BlankClose {
        if let reason = DockIconBlankWindow.lookKeeps(lookAtBlankWindow(number, application: application), copyTabCount: copyTabCount) {
            return .kept(reason.rawValue)
        }
        query.clearTimedOut()
        guard let window = query.elements(application, kAXWindowsAttribute).first(where: { reader.number(of: $0) == number }),
              let button = query.element(window, kAXCloseButtonAttribute) else { return .kept("its close button wasn't found") }
        return query.perform(button, kAXPressAction) == .success ? .closed : .kept("pressing its close button failed")
    }

    /// The look at the blank window right before the close: nil if it's gone or Safari didn't answer. Never reads out
    /// the address field's text, only whether it's empty.
    private func lookAtBlankWindow(_ number: Int, application: AXUIElement) -> DockIconBlankWindow.Look? {
        query.clearTimedOut()
        guard let window = query.elements(application, kAXWindowsAttribute).first(where: { reader.number(of: $0) == number }),
              let state = query.copyMultiple(window, [kAXMinimizedAttribute, "AXFullScreen", kAXMainAttribute, kAXFocusedAttribute]),
              state.count == 4, !query.timedOut else { return nil }
        guard let node = AXTabBarNode(window, query: query) else { return nil }
        let bar = TabBarFinder.tabBar(in: node)
        let tabCount = bar.map { TabBarFinder.buttons(in: $0).count }
        // With more than one tab it stays whatever the field says.
        var empty: Bool?
        if tabCount == nil || tabCount == 1, let field = TabBarFinder.addressField(in: node) {
            empty = (query.copy(field.element, kAXValueAttribute) as? String).map(\.isEmpty)
        }
        guard !query.timedOut else { return nil }
        return DockIconBlankWindow.Look(
            isMinimized: state[0] as? Bool == true, isFullScreen: state[1] as? Bool == true,
            isMain: state[2] as? Bool == true, isFocused: state[3] as? Bool == true,
            tabCount: tabCount, addressFieldIsEmpty: empty
        )
    }

    /// Whether window `number`, which Safari says it has just created, is a new window open behind the front one
    /// (#55): not one on the list or in flight (a minimize seems to make Safari post a window-created notification),
    /// and not minimized. Call on `reader.queue`.
    func isNewOpenWindow(_ number: Int, application: AXUIElement) -> Bool {
        guard MinimizeRules.mayHaveOpenedBehind(number, list: list, inFlight: inFlight, now: Date()) else {
            log.info("window \(number) was reported created, but it's \(self.list.contains(number) ? "on the list" : "in flight", privacy: .public): not a window opened behind")
            return false
        }
        query.clearTimedOut()
        guard let window = query.elements(application, kAXWindowsAttribute).first(where: { reader.number(of: $0) == number }) else { return false }
        let isNew = query.bool(window, kAXMinimizedAttribute) == false
        if !isNew {
            log.info("window \(number) was reported created, but it's minimized or Safari didn't say: not a window opened behind")
        }
        return isNew
    }

    /// For the probe (#51's live test): whether a window Safari says it created is on the list or in flight. Call on
    /// `reader.queue`.
    func noteCreated(_ number: Int) {
        let now = Date()
        let flight = inFlight[number].flatMap { now.timeIntervalSince($0.at) < MinimizeRules.animationAllowance ? $0 : nil }
        MinimizeProbe.shared.note("window \(number) reported created: \(list.contains(number) ? "on the list" : "not on the list"), \(flight.map { $0.minimized ? "being minimized" : "being brought back" } ?? "not in flight")")
    }

    /// Whether Side Tabs brought this window back a moment ago (a switch's target, or a sweep's), so its coming
    /// back isn't a change the user made (#44). Call on `reader.queue`.
    func restoredJustNow(_ number: Int) -> Bool {
        if landing(number) != nil { return true }
        guard let flight = inFlight[number], !flight.minimized else { return false }
        return Date().timeIntervalSince(flight.at) < MinimizeRules.animationAllowance
    }

    /// A switch has just un-minimized its target, for `profile`: it counts as open while its animation plays, and it
    /// comes off the list once Safari has said it's done (`confirmed`) or the switch sees it main (`switchLanded`).
    /// Until then it stays on the list (#53). Call on `reader.queue`.
    func broughtBack(_ number: Int, element: AXUIElement, profile: UUID, confirmed: Bool) {
        inFlight[number] = WindowInFlight(minimized: false, at: Date())
        // Until the switch sees it main (`switchLanded`), or a while if it never does: a switch that failed mustn't keep
        // its window counting as Side Tabs' landing for good.
        noteLanding(number, profile: profile, until: Date().addingTimeInterval(confirmed ? StepTiming.landingGrace : MinimizeRules.animationAllowance))
        guard confirmed else {
            if list.contains(number) {
                awaitingOpen[number] = element
            }
            return
        }
        settledOff(number)
    }

    /// How a switch whose target was in the Dock ended without the target becoming Safari's main window.
    enum SwitchEnd: Sendable {
        /// A newer switch: the un-minimize may still land, and that landing is Side Tabs' doing.
        case superseded
        /// The user's click won: the same.
        case lost
        /// Nobody else asked for anything: if it lands later, that's a change of profile like any other.
        case timedOut
    }

    /// A switch ended without its target landing (review of fdb7246, 1, 4, 6). If Safari says the window is still in the
    /// Dock, it's no longer in flight: the user's retry brings it back, and a sweep reads it as Safari says. Its landing
    /// counts as Side Tabs' for `MinimizeRules.animationAllowance` after a supersede or a lost switch, and not at all
    /// after a timeout. Call on `reader.queue`.
    func switchEnded(_ number: Int, element: AXUIElement, how: SwitchEnd) {
        if lookAt(element).answer?.minimized == true {
            inFlight[number] = nil
        }
        switch how {
        case .superseded, .lost:
            noteLanding(number, profile: nil, until: Date().addingTimeInterval(MinimizeRules.animationAllowance))
        case .timedOut:
            clearLanding(number)
        }
    }

    /// A switch opened `number` for `profile`: it counts as Side Tabs' landing for a while (review of fdb7246, 2a). Any
    /// thread.
    func switchOpened(_ number: Int, profile: UUID) {
        noteLanding(number, profile: profile, until: Date().addingTimeInterval(MinimizeRules.animationAllowance))
    }

    /// Window `number` no longer counts as Side Tabs' landing: it's minimized again, or its switch timed out.
    private func clearLanding(_ number: Int) {
        landings.withLock { _ = $0.removeValue(forKey: number) }
    }

    /// The switch's target, brought back from the Dock, is Safari's main window: it has landed. Call on `reader.queue`.
    func switchLanded(_ number: Int) {
        inFlight[number] = nil
        noteLanding(number, profile: nil, until: Date().addingTimeInterval(StepTiming.landingGrace))
        settledOff(number)
    }

    /// Whether window `number` reads as minimized now, with `setTimeout`; nil if Safari didn't answer. For a switch
    /// whose target hasn't come to the front. Call on `reader.queue`.
    func isMinimizedNow(_ window: AXUIElement) -> Bool? {
        lookAt(window).answer?.minimized
    }

    /// Safari says `window` came out of the Dock (#53 review): if it's on the list waiting to be read open after an
    /// un-minimize that timed out, it comes off now, so a ⌘M from the user afterwards stays theirs. Matched against
    /// the elements kept, without asking Safari. Call on `reader.queue`.
    func cameOutOfDock(_ window: AXUIElement) {
        guard let number = awaitingOpen.first(where: { CFEqual($0.value, window) })?.key else { return }
        let updated = MinimizeRules.cameOutOfDock(number, list: list, awaitingOpen: Set(awaitingOpen.keys))
        awaitingOpen[number] = nil
        guard updated != list else { return }
        lookAgainBudget.reset(number)
        setList(updated)
    }

    /// Takes window `number` off the list: it's back.
    private func settledOff(_ number: Int) {
        awaitingOpen[number] = nil
        lookAgainBudget.reset(number)
        var updated = list
        updated.remove(number)
        setList(updated)
    }

    /// Un-minimizes a window with `setTimeout`, for a switch (#51). The switch then waits, polling, for the window to be
    /// Safari's main window: its own animation is the one a click waits for. Call on `reader.queue`.
    func unminimize(_ window: AXUIElement, number: Int, application: AXUIElement) -> AXError {
        setQuery.clearTimedOut()
        return MinimizeProbe.shared.around("a switch's un-minimize of window \(number)", application: application, number: number) {
            setQuery.set(window, kAXMinimizedAttribute, kCFBooleanFalse)
        }
    }

    /// Whether each window will be minimized once the animations Side Tabs started are over, from Safari's
    /// report (`MinimizeRules.settledMinimized`), for a switch choosing its target (#51). Call on `reader.queue`.
    func settledMinimized(_ number: Int, reported: Bool) -> Bool {
        MinimizeRules.settledMinimized(number, reported: reported, inFlight: inFlight, now: Date())
    }

    /// Asks for a sweep once the animations in flight are over, for window `number`, at most `LookAgainBudget.looks`
    /// times per window.
    private func scheduleLookAgain(_ number: Int) {
        guard lookAgainBudget.spend(number) else {
            log.notice("window \(number) has been looked at again \(LookAgainBudget.looks) times and is still on its way: the next change tries again")
            return
        }
        guard !lookAgainDue else { return }
        lookAgainDue = true
        reader.queue.asyncAfter(deadline: .now() + MinimizeRules.animationAllowance + 0.1) { [self] in
            lookAgainDue = false
            lookAgainBudget.newRound()
            onLookAgain?()
        }
    }

    private func setList(_ new: MinimizedList) {
        guard new != list else { return }
        list = new
        onListChanged?(new)
    }

    // MARK: - Reading

    /// The same, as they will be once the animations Side Tabs started are over, for the Dock icon rule (#54): a
    /// window on its way out of the Dock is open. Call on `reader.queue`.
    func readSettledWindows(application: AXUIElement, resolve: ProfileResolver) -> (windows: [ProfileWindow], complete: Bool) {
        let read = readWindows(application: application, resolve: resolve)
        return (MinimizeRules.settled(read.windows, inFlight: inFlight, now: Date()), read.complete)
    }

    /// Safari's browser windows, front to back, as the rules need them, with each one's element and whether
    /// Safari answered for all of them. Call on `reader.queue`.
    func readWindows(application: AXUIElement, resolve: ProfileResolver) -> (windows: [ProfileWindow], elements: [Int: AXUIElement], complete: Bool) {
        let read = reader.windowsRead(application: application)
        var elements: [Int: AXUIElement] = [:]
        let windows = read.windows.map { info -> ProfileWindow in
            elements[info.number] = info.element
            return ProfileWindow(
                number: info.number,
                uuid: ProfileIdentifiers.windowUUID(info.identifier),
                profile: resolve(info.toolbar, info.title, number: info.number),
                isMinimized: info.isMinimized,
                isFullScreen: info.isFullScreen,
                // A minimized window is on no desktop; it doesn't matter where it was.
                isOnShownSpace: info.isMinimized || SafariTracker.isOnShownSpace(windowNumber: info.number),
                // Read before its profile button was there, or not answered: kept only once read for good (#54).
                toolbarIsSettled: reader.knownToolbar(info.number) != nil
            )
        }
        return (windows, elements, read.complete)
    }

    /// Matches a saved list against a complete read, once. Call on `reader.queue`.
    private func matchIfNeeded(_ windows: [ProfileWindow], complete: Bool, current: UUID?, outcome: inout Outcome) {
        guard let pending = unmatched, complete else { return }
        unmatched = nil
        let matched = MinimizeRules.matched(pending.list, sameSafari: pending.sameSafari, windows: windows, current: current)
        let how: String
        if pending.sameSafari {
            how = "the same Safari, by window number"
        } else if pending.list.isEmpty {
            how = "nothing saved"
        } else if MinimizeRules.uuidsSurvive(pending.list, windows: windows) {
            how = "Safari restarted; by UUID"
        } else {
            how = "Safari restarted and no UUID survived; every minimized window of another profile"
        }
        outcome.matched = "\(how): \(matched.windows.count) of \(pending.list.windows.count) saved"
        setList(matched)
    }

    // MARK: - Sweeping

    private enum Step {
        case minimize(Int, usedLast: Bool)
        case restore(Int)
        /// At the end: raise this window again if a window the sweep brought back came up in front of it.
        case raiseFront(Int)
        /// First: raise the window the user clicked, which a superseded sweep's bring-back took main from (#55).
        case raiseClicked(Int)
    }

    /// The one set a step sent and hasn't seen confirmed.
    private struct Pending {
        let number: Int
        let element: AXUIElement
        let minimizing: Bool
        var sentAt: Date
        var resends = 0
        /// A bring-back of a window still on its way into the Dock (#53).
        let keepListed: Bool
        /// When the bring-back was confirmed: its landing is watched for Safari making it main.
        var landedAt: Date?
        /// Looks at the landed window since.
        var mainLooks = 0
    }

    /// What a step asks of the run next.
    private enum Next {
        /// The step is done: on to the next one.
        case advance
        /// Look again at this step shortly.
        case retry(after: TimeInterval)
        /// It sent a set: confirm it before anything else.
        case sent
    }

    /// A sweep's steps, carried from one work item to the next.
    private struct Run: @unchecked Sendable {
        var steps: [Step]
        var next = 0
        let application: AXUIElement
        let elements: [Int: AXUIElement]
        var windows: [ProfileWindow]
        let generation: Int
        let started: Date
        var outcome: Outcome
        /// Turning the setting off: the list is cleared once it's done.
        let clearsList: Bool
        let completion: @Sendable (Outcome) -> Void
        /// The windows this sweep brought back: the front window is raised again only over one of these (#55).
        var restoredNumbers: Set<Int> = []
        /// The profile the sweep is for: it stops when the window in front turns out to be another's (#55). Nil when
        /// turning the setting off.
        let current: UUID?
        let dockedAtRequest: Int?
        /// `WindowMinimizer.frontSerial()` when the sweep was asked for.
        let frontSerialAtRequest: Int
        /// The sweep's own front window: a switch's target.
        let sweepFront: Int?
        let ignoresReturnsUntil: Date?
        /// The window kept on top: raised again when one the sweep brought back lands over it. The sweep's front, or
        /// Safari's main window when the setting is turned off.
        let keepOnTop: Int?
        /// The set sent and not yet confirmed.
        var pending: Pending?
        /// Looks at the current step that Safari didn't answer.
        var unansweredLooks = 0
        /// When the last set was confirmed or given up: the next step waits `StepTiming.beat` after it.
        var lastSettledAt: Date?
        /// Windows Side Tabs brought back for another profile that landed in front, which the sweep has raised its
        /// front window over (once each).
        var raisedOverLandings: Set<Int> = []
        /// `WindowMinimizer.switchCount` when the run started: once it has moved on, the user switched, and the run's
        /// raises give way.
        var switchesAtStart = 0

        /// The window docked to since the sweep was asked for, if any (MinimizeRules.freshFront).
        func freshFront(_ state: (front: PublishedFront?, dockedSince: [DockedWindow])) -> PublishedFront? {
            MinimizeRules.freshFront(state.front, dockedAtRequest: dockedAtRequest, sweepFront: sweepFront, dockedSince: state.dockedSince,
                                     ignoringUntil: ignoresReturnsUntil)
        }

        mutating func setMinimized(_ number: Int, _ minimized: Bool) {
            guard let index = windows.firstIndex(where: { $0.number == number }) else { return }
            windows[index].isMinimized = minimized
        }
    }

    /// A change of profile: reads Safari's windows, takes off the list the ones that closed or that the user
    /// brought back, then minimizes and brings back what MinimizeRules.plan says, one window at a time. Waits first
    /// while a set sent before is still playing its animation (Safari answers nothing then), and reads again a little
    /// later when Safari didn't answer for every window. Call on `reader.queue`.
    func sweep(_ sweep: Sweep, generation: Int) {
        var outcome = Outcome(reason: sweep.reason, current: sweep.current)
        guard isLatest(generation) else {
            outcome.superseded = true
            sweep.completion(outcome)
            return
        }
        if setInProgress || pendingSetOut {
            // A set of an earlier sweep isn't resolved yet: its animation plays, and a read now would only wait on it.
            reader.queue.asyncAfter(deadline: .now() + StepTiming.busyRetry) { [self] in self.sweep(sweep, generation: generation) }
            return
        }
        let started = Date()
        outcome.readToken = sweep.readToken?()
        let read = readWindows(application: sweep.application, resolve: sweep.resolve)
        if !read.complete, sweep.readAttempts < StepTiming.incompleteReadRetries {
            // Safari didn't answer for every window: look again shortly rather than do nothing (#55, after the live test).
            var again = sweep
            again.readAttempts += 1
            log.info("a sweep's read of Safari's windows was incomplete: reading again (\(again.readAttempts) of \(StepTiming.incompleteReadRetries))")
            reader.queue.asyncAfter(deadline: .now() + StepTiming.incompleteReadDelay) { [self] in self.sweep(again, generation: generation) }
            return
        }
        matchIfNeeded(read.windows, complete: read.complete, current: sweep.current, outcome: &outcome)
        let windows = settledWindows(read.windows, now: started)
        reconcile(read.windows, complete: read.complete, now: started, outcome: &outcome)
        let plan = MinimizeRules.plan(current: sweep.current, left: sweep.left, front: sweep.front, windows: windows, list: list, spare: sweep.spare)
        var steps = plan.minimize.map { Step.minimize($0, usedLast: plan.usedLast.contains($0)) } + plan.restore.map(Step.restore)
        if sweep.raiseFirst, let front = sweep.front {
            steps.insert(.raiseClicked(front), at: 0)
        }
        if !plan.restore.isEmpty, Self.raisesFrontAfterRestoring, let front = sweep.front {
            steps.append(.raiseFront(front))
        }
        run(Run(steps: steps, application: sweep.application, elements: read.elements, windows: windows, generation: generation,
                started: started, outcome: outcome, clearsList: false, completion: sweep.completion, current: sweep.current,
                dockedAtRequest: sweep.dockedAtRequest, frontSerialAtRequest: sweep.frontSerialAtRequest, sweepFront: sweep.front,
                ignoresReturnsUntil: sweep.ignoresReturnsUntil, keepOnTop: sweep.front, switchesAtStart: switchCount))
    }

    /// Turning the setting off: every window on the list comes back at its own spot, behind Safari's front
    /// window, one at a time, and the list is cleared. Windows the user minimized stay minimized. Call on
    /// `reader.queue`.
    func restoreAll(application: AXUIElement, current: UUID?, resolve: ProfileResolver,
                    generation: Int, readAttempts: Int = 0, completion: @escaping @Sendable (Outcome) -> Void) {
        var outcome = Outcome(reason: .settingOff, current: current)
        guard isLatest(generation) else {
            outcome.superseded = true
            completion(outcome)
            return
        }
        if setInProgress || pendingSetOut {
            reader.queue.asyncAfter(deadline: .now() + StepTiming.busyRetry) { [self] in
                self.restoreAll(application: application, current: current, resolve: resolve, generation: generation, readAttempts: readAttempts,
                                completion: completion)
            }
            return
        }
        let started = Date()
        let read = readWindows(application: application, resolve: resolve)
        if !read.complete, readAttempts < StepTiming.incompleteReadRetries {
            // As for a sweep: the list is cleared at the end, so every window on it should have been read (review of
            // fdb7246, 5).
            reader.queue.asyncAfter(deadline: .now() + StepTiming.incompleteReadDelay) { [self] in
                self.restoreAll(application: application, current: current, resolve: resolve, generation: generation,
                                readAttempts: readAttempts + 1, completion: completion)
            }
            return
        }
        matchIfNeeded(read.windows, complete: read.complete, current: current, outcome: &outcome)
        let windows = settledWindows(read.windows, now: started)
        reconcile(read.windows, complete: read.complete, now: started, outcome: &outcome)
        var steps = MinimizeRules.restoreAll(list, windows: windows).map(Step.restore)
        query.clearTimedOut()
        var keepOnTop: Int?
        if !steps.isEmpty, Self.raisesFrontAfterRestoring,
           let main = query.element(application, kAXMainWindowAttribute), let front = reader.number(of: main) {
            keepOnTop = front
            steps.append(.raiseFront(front))
        }
        run(Run(steps: steps, application: application, elements: read.elements, windows: windows, generation: generation,
                started: started, outcome: outcome, clearsList: true, completion: completion, current: nil, dockedAtRequest: nil,
                frontSerialAtRequest: 0, sweepFront: nil, ignoresReturnsUntil: nil, keepOnTop: keepOnTop,
                switchesAtStart: switchCount))
    }

    /// Safari's windows as they will be once the sets Side Tabs sent and hasn't seen confirmed have landed.
    private func settledWindows(_ windows: [ProfileWindow], now: Date) -> [ProfileWindow] {
        inFlight = inFlight.filter { now.timeIntervalSince($0.value.at) < MinimizeRules.animationAllowance }
        return MinimizeRules.settled(windows, inFlight: inFlight, now: now)
    }

    /// Takes off the list what a complete read shows closed or open, from Safari's report rather than the
    /// settled windows: a window whose minimize may still land stays, and is looked at again (#53).
    private func reconcile(_ windows: [ProfileWindow], complete: Bool, now: Date, outcome: inout Outcome) {
        guard complete else {
            outcome.incompleteRead = true
            return
        }
        let reconciled = MinimizeRules.reconciled(list, with: windows, inFlight: inFlight, now: now)
        let listed = Set(windows.map(\.number))
        for entry in list.windows where !reconciled.list.contains(entry.number) {
            if !listed.contains(entry.number) {
                outcome.closed += 1
            } else if inFlight[entry.number]?.minimized != false {
                // Not an un-minimize of Side Tabs' own landing.
                outcome.broughtBackByUser += 1
            }
        }
        if !reconciled.lookAgain.isEmpty {
            outcome.lateMinimizes += reconciled.lookAgain.count
            reconciled.lookAgain.forEach(scheduleLookAgain)
        }
        for entry in list.windows where !reconciled.list.contains(entry.number) {
            awaitingOpen[entry.number] = nil
            lookAgainBudget.reset(entry.number)
        }
        // A window read as expected, minimized with nothing in flight and nothing awaited, has settled: its looks
        // again start over (#53 review).
        let minimizedNow = Set(windows.filter(\.isMinimized).map(\.number))
        for entry in reconciled.list.windows where minimizedNow.contains(entry.number) && inFlight[entry.number] == nil
            && awaitingOpen[entry.number] == nil {
            lookAgainBudget.reset(entry.number)
        }
        setList(reconciled.list)
    }

    /// Runs the sweep's next piece of work: confirming the set in flight, or the next step. Each piece is a work
    /// item of its own, and the looks between them are `asyncAfter`, so the queue is free between them.
    private func run(_ run: Run) {
        var run = run
        if run.pending != nil {
            confirmPending(run)
            return
        }
        guard run.next < run.steps.count else {
            finish(run)
            return
        }
        guard isLatest(run.generation) else {
            run.outcome.superseded = true
            finish(run)
            return
        }
        if let current = run.current {
            let fresh = run.freshFront(frontSince(run.frontSerialAtRequest))
            let landing = fresh.flatMap { self.landing($0.number) }
            if MinimizeRules.frontStopsSweep(current: current, front: MinimizeRules.userFront(fresh, landingProfile: landing), windows: run.windows) {
                // The window in front is another profile's: the user clicked it, and its change of profile sweeps
                // next. This one stops as a supersede would (#55).
                run.outcome.superseded = true
                finish(run)
                return
            }
            if let fresh, let front = run.sweepFront, !run.raisedOverLandings.contains(fresh.number),
               MinimizeRules.raisesOverLanding(front: fresh, landingProfile: landing, current: current, sweepFront: front) {
                // A window Side Tabs brought back for another profile (a switch's target, a superseded sweep's
                // bring-back) landed in front: the user didn't click it. The sweep's front window, the one the click
                // picked, goes back on top first, and the landed window is minimized with the rest (live test, 16:01:04).
                log.notice("window \(fresh.number), brought back by Side Tabs for another profile, landed in front: raising window \(front) again and going on")
                run.raisedOverLandings.insert(fresh.number)
                run.steps.insert(.raiseClicked(front), at: run.next)
                if !run.steps[run.next...].contains(where: { if case .minimize(fresh.number, _) = $0 { return true } else { return false } }),
                   let window = run.windows.first(where: { $0.number == fresh.number }), MinimizeRules.isMinimizable(window, current: current) {
                    run.steps.insert(.minimize(fresh.number, usedLast: false), at: run.next + 1)
                }
            }
        }
        if let settled = run.lastSettledAt {
            // A beat after the last set: a click Safari held during the animation goes first, and the tracker
            // publishes the front window (#55).
            let wait = StepTiming.beat - Date().timeIntervalSince(settled)
            if wait > 0 {
                reader.queue.asyncAfter(deadline: .now() + wait) { [self, run] in self.run(run) }
                return
            }
        }
        switch perform(run.steps[run.next], in: &run) {
        case .advance:
            run.next += 1
            run.unansweredLooks = 0
            reader.queue.async { [self, run] in self.run(run) }
        case .retry(let delay):
            run.unansweredLooks += 1
            reader.queue.asyncAfter(deadline: .now() + delay) { [self, run] in self.run(run) }
        case .sent:
            run.next += 1
            run.unansweredLooks = 0
            reader.queue.asyncAfter(deadline: .now() + StepTiming.lookInterval) { [self, run] in self.run(run) }
        }
    }

    private func finish(_ run: Run) {
        var outcome = run.outcome
        if run.clearsList, !outcome.superseded {
            // Everything comes off, windows still awaited out of the Dock too: nothing would read them open with the
            // setting off, and turning it on clears the list. Keeping them waits for #53's retries after a turn-off.
            setList(MinimizedList())
            awaitingOpen = [:]
        }
        outcome.milliseconds = Int(Date().timeIntervalSince(run.started) * 1000)
        outcome.windows = run.windows
        run.completion(outcome)
    }

    private func perform(_ step: Step, in run: inout Run) -> Next {
        switch step {
        case .minimize(let number, let usedLast):
            guard let element = run.elements[number],
                  let window = run.windows.first(where: { $0.number == number }),
                  let profile = window.profile.profileID else { return .advance }
            let isFront = MinimizeRules.isSpared(number, front: userFront(run))
            let look = lookAt(element)
            if case .gone = look {
                run.outcome.notMinimized += 1
                return .advance
            }
            let decision = MinimizeRules.stepDecision(minimizing: true, number: number, look: look.answer, isFront: isFront,
                                                      unansweredLooks: run.unansweredLooks, inFlight: inFlight, now: Date(),
                                                      listed: list.contains(number))
            noteStep("minimize", number, look: look, decision: decision)
            switch decision {
            case .lookAgain:
                return .retry(after: StepTiming.lookInterval)
            case .skip(.spared):
                log.info("window \(number) is in front or Safari's main window at its step: left open")
                run.outcome.spared += 1
                return .advance
            case .skip(.noAnswer):
                log.notice("window \(number): Safari didn't answer \(StepTiming.unansweredLooks) looks; not minimized, and the next change tries again")
                run.outcome.notMinimized += 1
                return .advance
            case .skip:
                return .advance
            case .send:
                guard send(true, to: element, number: number, application: run.application) else {
                    run.outcome.notMinimized += 1
                    return .advance
                }
                // On the list as soon as it's sent: a minimize that lands late is still Side Tabs' (#53).
                awaitingOpen[number] = nil
                // No longer one coming out of the Dock: its earlier landing note mustn't make a later click on it Side
                // Tabs' doing (review of fdb7246, 1).
                clearLanding(number)
                lookAgainBudget.reset(number)
                inFlight[number] = WindowInFlight(minimized: true, at: Date())
                var updated = list
                updated.add(number, uuid: window.uuid, profile: profile, usedLast: usedLast)
                setList(updated)
                run.setMinimized(number, true)
                run.outcome.minimized.append(profile)
                run.pending = Pending(number: number, element: element, minimizing: true, sentAt: Date(), keepListed: false)
                pendingSetOut = true
                return .sent
            }
        case .restore(let number):
            guard let element = run.elements[number], let entry = list.windows.first(where: { $0.number == number }) else { return .advance }
            let look = lookAt(element)
            if case .gone = look {
                run.outcome.notRestored += 1
                return .advance
            }
            let decision = MinimizeRules.stepDecision(minimizing: false, number: number, look: look.answer, isFront: false,
                                                      unansweredLooks: run.unansweredLooks, inFlight: inFlight, now: Date())
            noteStep("bring-back", number, look: look, decision: decision)
            switch decision {
            case .lookAgain:
                return .retry(after: StepTiming.lookInterval)
            case .skip(.alreadyBack):
                // Back already: the user brought it back.
                settledOff(number)
                run.setMinimized(number, false)
                return .advance
            case .skip(.noAnswer):
                log.notice("window \(number): Safari didn't answer \(StepTiming.unansweredLooks) looks; not brought back, and the next change tries again")
                run.outcome.notRestored += 1
                return .advance
            case .skip:
                return .advance
            case .send(let keepListed):
                guard send(false, to: element, number: number, application: run.application) else {
                    run.outcome.notRestored += 1
                    return .advance
                }
                if keepListed { run.outcome.lateMinimizes += 1 }
                inFlight[number] = WindowInFlight(minimized: false, at: Date())
                noteLanding(number, profile: entry.profile, until: .distantFuture)
                run.restoredNumbers.insert(number)
                run.setMinimized(number, false)
                run.outcome.restored.append(entry.profile)
                run.pending = Pending(number: number, element: element, minimizing: false, sentAt: Date(), keepListed: keepListed)
                pendingSetOut = true
                return .sent
            }
        case .raiseFront(let number):
            guard let element = run.elements[number] else { return .advance }
            setQuery.clearTimedOut()
            let main = setQuery.element(run.application, kAXMainWindowAttribute)
            if main == nil, setQuery.timedOut {
                return run.unansweredLooks + 1 >= StepTiming.unansweredLooks ? .advance : .retry(after: StepTiming.lookInterval)
            }
            // Only over a window this sweep brought back: never over one the user clicked meanwhile (#55).
            let mainNumber = main.flatMap { reader.number(of: $0) }
            guard MinimizeRules.raisesFront(number, main: mainNumber, restored: run.restoredNumbers),
                  MinimizeRules.raisesAfterLanding(front: number, landed: mainNumber ?? -1, landedIsMain: true, restored: run.restoredNumbers,
                                                   freshFront: userFront(run), userSwitched: switchCount != run.switchesAtStart) else { return .advance }
            log.notice("window \(mainNumber ?? -1), which the sweep brought back, ended main at the end: raising window \(number) again")
            raise(element)
            run.outcome.raisedFrontAgain = true
            return .advance
        case .raiseClicked(let clicked):
            setQuery.clearTimedOut()
            let main = setQuery.element(run.application, kAXMainWindowAttribute)
            if main == nil, setQuery.timedOut {
                return run.unansweredLooks + 1 >= StepTiming.unansweredLooks ? .advance : .retry(after: StepTiming.lookInterval)
            }
            let mainNumber = main.flatMap { reader.number(of: $0) }
            // The clicked window may have closed since: then the current profile's frontmost open window (2b).
            let clickedIsOpen = run.elements[clicked].map { element -> Bool in
                if case .answer(let look) = lookAt(element) { return !look.minimized }
                return false
            } ?? false
            guard let number = MinimizeRules.windowToRaise(clicked: clicked, current: run.current, landed: mainNumber, windows: run.windows,
                                                           clickedIsOpen: clickedIsOpen),
                  let element = run.elements[number] else {
                log.notice("the window the user clicked, \(clicked), is gone, and the current profile has no other open window to raise")
                return .advance
            }
            if mainNumber != number {
                log.notice("raising window \(number) again: \(number == clicked ? "the user clicked it" : "the window the user clicked is gone", privacy: .public), and a window Side Tabs brought back came up over it")
                raise(element)
                run.outcome.raisedFrontAgain = true
            }
            return .advance
        }
    }

    /// The window the user brought forward since the sweep was asked for, if any: the fresh front window, unless Side
    /// Tabs' own bring-back put it there (MinimizeRules.userFront).
    private func userFront(_ run: Run) -> PublishedFront? {
        let fresh = run.freshFront(frontSince(run.frontSerialAtRequest))
        return MinimizeRules.userFront(fresh, landingProfile: fresh.flatMap { landing($0.number) })
    }

    /// Looks at the set in flight: once Safari answers and the window reads as asked, the step is done; otherwise it
    /// looks again, sends an un-minimize again, or gives up (MinimizeRules.confirm). A bring-back that has landed is
    /// watched a moment longer, until Safari makes it main or `StepTiming.landingMainLooks` looks have passed.
    private func confirmPending(_ run: Run) {
        var run = run
        guard var pending = run.pending else { return }
        if pending.landedAt != nil {
            watchLanding(run, pending)
            return
        }
        let look = lookAt(pending.element)
        let now = Date()
        let superseded = !isLatest(run.generation)
        let decision: MinimizeRules.ConfirmDecision
        if case .gone = look {
            decision = .giveUp
        } else {
            decision = MinimizeRules.confirm(minimizing: pending.minimizing, look: look.answer, sinceSet: now.timeIntervalSince(pending.sentAt),
                                             resends: pending.resends, superseded: superseded)
        }
        setInProgress = look.answer == nil && decision == .lookAgain
        let what = pending.minimizing ? "minimize" : "bring-back"
        switch decision {
        case .lookAgain:
            run.pending = pending
            reader.queue.asyncAfter(deadline: .now() + StepTiming.lookInterval) { [self, run] in self.run(run) }
            return
        case .resend:
            pending.resends += 1
            log.notice("window \(pending.number)'s bring-back wasn't confirmed within \(Int(StepTiming.confirmCap * 1000)) ms: sending it again (\(pending.resends) of \(StepTiming.unminimizeResends))")
            _ = send(false, to: pending.element, number: pending.number, application: run.application)
            pending.sentAt = Date()
            inFlight[pending.number] = WindowInFlight(minimized: false, at: pending.sentAt)
            run.pending = pending
            run.outcome.unanswered += 1
            reader.queue.asyncAfter(deadline: .now() + StepTiming.lookInterval) { [self, run] in self.run(run) }
            return
        case .confirmed:
            MinimizeProbe.shared.note("window \(pending.number)'s \(what) confirmed \(Int(now.timeIntervalSince(pending.sentAt) * 1000)) ms after its set\(pending.resends > 0 ? " (sent \(pending.resends + 1) times)" : "")")
            inFlight[pending.number] = nil
            if pending.minimizing {
                lookAgainBudget.reset(pending.number)
            } else {
                // Back: off the list, and its landing counts as Side Tabs' for a moment (#55).
                settledOff(pending.number)
                noteLanding(pending.number, profile: nil, until: now.addingTimeInterval(StepTiming.landingGrace))
                // Safari makes the window that lands main a moment after it reads open: watch it, and raise the
                // sweep's front window again over it once it's main.
                setInProgress = false
                pendingSetOut = false
                pending.landedAt = now
                run.pending = pending
                watchLanding(run, pending, look: look.answer)
                return
            }
        case .giveUp:
            if case .gone = look {
                inFlight[pending.number] = nil
                if !pending.minimizing {
                    noteLanding(pending.number, profile: nil, until: now)
                }
            } else if pending.minimizing {
                // It stays on the list and in flight: it may land late (#53), and is looked at again then.
                if !superseded {
                    log.notice("window \(pending.number)'s minimize wasn't confirmed within \(Int(StepTiming.confirmCap * 1000)) ms: it stays on the list in case it lands late")
                }
                run.outcome.unanswered += 1
                scheduleLookAgain(pending.number)
            } else {
                // Left on the list for the next change, and no longer in flight: a later sweep reads it as Safari says.
                if !superseded {
                    log.notice("window \(pending.number)'s bring-back wasn't confirmed after \(pending.resends + 1) sets: it stays on the list for the next change")
                    run.outcome.notRestored += 1
                }
                inFlight[pending.number] = nil
                awaitingOpen[pending.number] = pending.element
                // Safari may still carry it out (a superseded sweep gives up at its first answer): its coming out within
                // the cap is still Side Tabs' doing, not a click (live test, 16:30).
                noteLanding(pending.number, profile: nil, until: now.addingTimeInterval(MinimizeRules.animationAllowance))
            }
        }
        setInProgress = false
        pendingSetOut = false
        run.pending = nil
        run.lastSettledAt = now
        reader.queue.async { [self, run] in self.run(run) }
    }

    /// A bring-back that has landed: once Safari makes it main, the sweep's front window is raised again over it, at
    /// once (`raisesAfterLanding`); after `StepTiming.landingMainLooks` looks without that, the sweep goes on.
    /// `look`: the confirming look, when it's the first.
    private func watchLanding(_ run: Run, _ pending: Pending, look: MinimizeRules.WindowLook? = nil) {
        var run = run
        var pending = pending
        let main: Bool
        if let look {
            main = look.main
        } else {
            main = lookAt(pending.element).answer?.main ?? false
            pending.mainLooks += 1
        }
        if !main, MinimizeRules.watchesLanding(main: main, mainLooks: pending.mainLooks) {
            run.pending = pending
            reader.queue.asyncAfter(deadline: .now() + StepTiming.lookInterval) { [self, run] in self.run(run) }
            return
        }
        // Not for a superseded sweep: its successor decides what's on top (review of fdb7246, 9).
        if isLatest(run.generation), let front = run.keepOnTop, let element = run.elements[front],
           MinimizeRules.raisesAfterLanding(front: front, landed: pending.number, landedIsMain: main, restored: run.restoredNumbers,
                                            freshFront: userFront(run), userSwitched: switchCount != run.switchesAtStart) {
            log.notice("window \(pending.number) landed and Safari made it main: raising window \(front) again")
            raise(element)
            run.outcome.raisedFrontAgain = true
        }
        MinimizeProbe.shared.note("window \(pending.number)'s landing watched: main \(main ? "yes" : "no") after \(pending.mainLooks) more look(s)")
        run.pending = nil
        run.lastSettledAt = Date()
        reader.queue.async { [self, run] in self.run(run) }
    }

    /// What a look at a window found.
    private enum Look {
        case answer(MinimizeRules.WindowLook)
        case noAnswer
        /// It closed, or isn't a window any more.
        case gone

        var answer: MinimizeRules.WindowLook? {
            if case .answer(let look) = self { return look }
            return nil
        }
    }

    /// Whether the window is minimized, full screen and main, in one round trip, with `setTimeout`: while Safari plays
    /// an animation it answers nothing, and the queue mustn't wait for it.
    private func lookAt(_ window: AXUIElement) -> Look {
        setQuery.clearTimedOut()
        guard let state = setQuery.copyMultiple(window, [kAXMinimizedAttribute, "AXFullScreen", kAXMainAttribute]), state.count == 3 else {
            return setQuery.timedOut ? .noAnswer : .gone
        }
        return .answer(MinimizeRules.WindowLook(minimized: state[0] as? Bool ?? false, fullScreen: state[1] as? Bool ?? false,
                                                main: state[2] as? Bool ?? false))
    }

    /// Sends one set of AXMinimized, with `setTimeout`. A timeout counts as sent: Safari carries it out once its
    /// animation before is over, and the step confirms it with looks. Says whether it went out.
    private func send(_ minimized: Bool, to window: AXUIElement, number: Int, application: AXUIElement) -> Bool {
        setInProgress = true
        setQuery.clearTimedOut()
        let label = "a sweep's \(minimized ? "minimize" : "bring-back") of window \(number)"
        let error = MinimizeProbe.shared.around(label, application: application, number: number) {
            setQuery.set(window, kAXMinimizedAttribute, minimized ? kCFBooleanTrue : kCFBooleanFalse)
        }
        guard error == .success || error == .cannotComplete else {
            setInProgress = false
            return false
        }
        return true
    }

    /// Raises a window within Safari, which isn't brought forward: the user may be elsewhere (in Side Tabs' Settings,
    /// turning the setting off).
    private func raise(_ window: AXUIElement) {
        setQuery.clearTimedOut()
        setQuery.perform(window, kAXRaiseAction)
        setQuery.set(window, kAXMainAttribute, kCFBooleanTrue)
    }

    private func noteStep(_ what: String, _ number: Int, look: Look, decision: MinimizeRules.StepDecision) {
        MinimizeProbe.shared.note({
            let seen: String
            switch look {
            case .answer(let state): seen = "minimized \(state.minimized ? "yes" : "no"), full screen \(state.fullScreen ? "yes" : "no"), main \(state.main ? "yes" : "no")"
            case .noAnswer: seen = "no answer within \(Int(Self.setTimeout * 1000)) ms"
            case .gone: seen = "gone"
            }
            return "window \(number)'s \(what) step: \(seen); \(String(describing: decision))"
        }())
    }
}
