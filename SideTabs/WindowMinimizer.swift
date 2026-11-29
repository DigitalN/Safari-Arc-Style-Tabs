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
/// Each set goes out with a short messaging timeout (`setTimeout`), so the queue never waits for Safari's
/// animation and a sweep's windows shrink all at once (#51). A set that timed out counts as sent: the window
/// goes on the in-flight list when it's sent, and until its animation is over (`MinimizeRules.animationAllowance`)
/// it counts as it will be, for sweeps and switches alike.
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
        /// Sets Safari didn't answer within `setTimeout`, which count as sent (#51).
        var unanswered = 0
        /// How the saved list was matched, when this sweep matched it.
        var matched: String?
        /// The Dock icon rule's token, taken when the sweep read Safari's windows.
        var readToken: Int?
        var milliseconds = 0
        /// Safari's windows once it's done, as far as known, for the Dock icon rule. Nil if not read.
        var windows: [ProfileWindow]?
    }

    /// How long Safari is given to answer a minimize or an un-minimize, and the look just before it (#51). Safari
    /// may answer a set only once its animation is over, so this is short: the set has been delivered, and Safari
    /// carries it out when it gets to it. A window it doesn't answer for in time still goes on the list and in
    /// flight; if Safari didn't minimize it after all, the next change minimizes it again. A minimize that lands
    /// late stays on the list (#53), and an un-minimize that timed out keeps its window on the list until a read
    /// shows it open.
    static let setTimeout: TimeInterval = 0.05
    /// Raise the front window again after the last window comes back, if one came up in front of it: an
    /// unknown the live test settles (whether the animation draws over the front window).
    static let raisesFrontAfterRestoring = true

    private let reader: ProfileReader
    private var query: AXQuery { reader.query }
    /// For the sets and the look before each, with `setTimeout`.
    private let setQuery = AXQuery(timeout: WindowMinimizer.setTimeout)
    private let latest = OSAllocatedUnfairLock(initialState: 0)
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
    }

    /// Turning the setting on: windows already minimized count as the user's. Call on `reader.queue`.
    func clear() {
        unmatched = nil
        inFlight = [:]
        awaitingOpen = [:]
        lookAgainBudget = LookAgainBudget()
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
        guard let flight = inFlight[number], !flight.minimized else { return false }
        return Date().timeIntervalSince(flight.at) < MinimizeRules.animationAllowance
    }

    /// A switch has just un-minimized its target: it counts as open while its animation plays, and it comes off
    /// the list once Safari has said it's done (`confirmed`). An un-minimize that timed out keeps it on the list
    /// until a read shows it open (#53). Call on `reader.queue`.
    func broughtBack(_ number: Int, element: AXUIElement, confirmed: Bool) {
        inFlight[number] = WindowInFlight(minimized: false, at: Date())
        guard confirmed else {
            if list.contains(number) {
                awaitingOpen[number] = element
            }
            scheduleLookAgain(number)
            return
        }
        settledOff(number)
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

    /// Un-minimizes a window with `setTimeout`, for a switch (#51): the switch's work item doesn't wait for the
    /// animation. Call on `reader.queue`.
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

    /// Asks for a sweep once the animations in flight are over, once however often it's asked meanwhile.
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
        /// Raise this window again if another came up in front of it.
        case raiseFront(Int)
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
        /// When the last un-minimize was sent: the front window is raised again only once they've landed (#51).
        var lastRestoreAt: Date?
        var waitedForLanding = false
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
    /// brought back, then minimizes and brings back what MinimizeRules.plan says. The first window is done
    /// right away, so a switch's sweep starts with no delay once its window is main. Call on `reader.queue`.
    func sweep(_ sweep: Sweep, generation: Int) {
        let started = Date()
        var outcome = Outcome(reason: sweep.reason, current: sweep.current)
        guard isLatest(generation) else {
            outcome.superseded = true
            sweep.completion(outcome)
            return
        }
        outcome.readToken = sweep.readToken?()
        let read = readWindows(application: sweep.application, resolve: sweep.resolve)
        matchIfNeeded(read.windows, complete: read.complete, current: sweep.current, outcome: &outcome)
        let windows = settledWindows(read.windows, now: started)
        reconcile(read.windows, complete: read.complete, now: started, outcome: &outcome)
        let plan = MinimizeRules.plan(current: sweep.current, left: sweep.left, front: sweep.front, windows: windows, list: list, spare: sweep.spare)
        var steps = plan.minimize.map { Step.minimize($0, usedLast: plan.usedLast.contains($0)) } + plan.restore.map(Step.restore)
        if !plan.restore.isEmpty, Self.raisesFrontAfterRestoring, let front = sweep.front {
            steps.append(.raiseFront(front))
        }
        run(Run(steps: steps, application: sweep.application, elements: read.elements, windows: windows, generation: generation,
                started: started, outcome: outcome, clearsList: false, completion: sweep.completion, current: sweep.current,
                dockedAtRequest: sweep.dockedAtRequest, frontSerialAtRequest: sweep.frontSerialAtRequest, sweepFront: sweep.front,
                ignoresReturnsUntil: sweep.ignoresReturnsUntil))
    }

    /// Turning the setting off: every window on the list comes back at its own spot, behind Safari's front
    /// window, and the list is cleared. Windows the user minimized stay minimized. Call on `reader.queue`.
    func restoreAll(application: AXUIElement, current: UUID?, resolve: ProfileResolver,
                    generation: Int, completion: @escaping @Sendable (Outcome) -> Void) {
        let started = Date()
        var outcome = Outcome(reason: .settingOff, current: current)
        guard isLatest(generation) else {
            outcome.superseded = true
            completion(outcome)
            return
        }
        let read = readWindows(application: application, resolve: resolve)
        matchIfNeeded(read.windows, complete: read.complete, current: current, outcome: &outcome)
        let windows = settledWindows(read.windows, now: started)
        reconcile(read.windows, complete: read.complete, now: started, outcome: &outcome)
        var steps = MinimizeRules.restoreAll(list, windows: windows).map(Step.restore)
        query.clearTimedOut()
        if !steps.isEmpty, Self.raisesFrontAfterRestoring,
           let main = query.element(application, kAXMainWindowAttribute), let front = reader.number(of: main) {
            steps.append(.raiseFront(front))
        }
        run(Run(steps: steps, application: application, elements: read.elements, windows: windows, generation: generation,
                started: started, outcome: outcome, clearsList: true, completion: completion, current: nil, dockedAtRequest: nil,
                frontSerialAtRequest: 0, sweepFront: nil, ignoresReturnsUntil: nil))
    }

    /// Safari's windows as they will be once the animations Side Tabs started are over.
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

    private func run(_ run: Run) {
        var run = run
        guard run.next < run.steps.count else {
            finish(run)
            return
        }
        guard isLatest(run.generation) else {
            run.outcome.superseded = true
            finish(run)
            return
        }
        if let current = run.current,
           MinimizeRules.frontStopsSweep(current: current, front: run.freshFront(frontSince(run.frontSerialAtRequest)), windows: run.windows) {
            // The window in front is another profile's: the user clicked it, and its change of profile sweeps
            // next. This one stops as a supersede would (#55).
            run.outcome.superseded = true
            finish(run)
            return
        }
        if case .raiseFront = run.steps[run.next], !run.waitedForLanding, let sent = run.lastRestoreAt {
            // The un-minimizes went out without waiting for their animations: raise once they've landed (#51).
            run.waitedForLanding = true
            let wait = MinimizeRules.animationAllowance - Date().timeIntervalSince(sent)
            if wait > 0 {
                reader.queue.asyncAfter(deadline: .now() + wait) { [self, run] in self.run(run) }
                return
            }
        }
        perform(run.steps[run.next], in: &run)
        run.next += 1
        reader.queue.async { [self, run] in self.run(run) }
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

    private func perform(_ step: Step, in run: inout Run) {
        switch step {
        case .minimize(let number, let usedLast):
            guard let element = run.elements[number],
                  let window = run.windows.first(where: { $0.number == number }),
                  let profile = window.profile.profileID else { return }
            if MinimizeRules.isSpared(number, front: run.freshFront(frontSince(run.frontSerialAtRequest))) {
                // The tracker docks to it: it's in front now (#55).
                log.info("window \(number) is the front window at its step: left open")
                run.outcome.spared += 1
                return
            }
            switch setMinimized(true, element, number: number, application: run.application) {
            case .spared:
                log.info("window \(number) is Safari's main window at its step: left open")
                run.outcome.spared += 1
            case .sent(let answered, _):
                if !answered { run.outcome.unanswered += 1 }
                // Minimized again: a word from Safari about an earlier un-minimize mustn't take it off the list.
                awaitingOpen[number] = nil
                lookAgainBudget.reset(number)
                inFlight[number] = WindowInFlight(minimized: true, at: Date())
                var updated = list
                updated.add(number, uuid: window.uuid, profile: profile, usedLast: usedLast)
                setList(updated)
                run.setMinimized(number, true)
                run.outcome.minimized.append(profile)
            case .already:
                break
            case .failed:
                run.outcome.notMinimized += 1
            }
        case .restore(let number):
            guard let element = run.elements[number], let entry = list.windows.first(where: { $0.number == number }) else { return }
            switch setMinimized(false, element, number: number, application: run.application) {
            case .sent(let answered, let lateMinimize):
                inFlight[number] = WindowInFlight(minimized: false, at: Date())
                run.lastRestoreAt = Date()
                run.restoredNumbers.insert(number)
                if !answered { run.outcome.unanswered += 1 }
                if lateMinimize { run.outcome.lateMinimizes += 1 }
                if answered && !lateMinimize {
                    settledOff(number)
                } else {
                    // It stays on the list until a read shows it open, or Safari says it came out of the Dock (#53):
                    // Safari didn't confirm it, or it was still on its way into the Dock.
                    awaitingOpen[number] = element
                    scheduleLookAgain(number)
                }
                run.setMinimized(number, false)
                run.outcome.restored.append(entry.profile)
            case .already:
                // Back already: the user brought it back.
                settledOff(number)
                run.setMinimized(number, false)
            case .spared:
                break
            case .failed:
                run.outcome.notRestored += 1
            }
        case .raiseFront(let number):
            guard let element = run.elements[number] else { return }
            query.clearTimedOut()
            // Only over a window this sweep brought back: never over one the user clicked meanwhile (#55).
            let main = query.element(run.application, kAXMainWindowAttribute).flatMap { reader.number(of: $0) }
            guard MinimizeRules.raisesFront(number, main: main, restored: run.restoredNumbers) else { return }
            // Within Safari only: Safari isn't brought forward, since the user may be elsewhere (in Side
            // Tabs' Settings, turning the setting off).
            query.perform(element, kAXRaiseAction)
            query.set(element, kAXMainAttribute, kCFBooleanTrue)
            run.outcome.raisedFrontAgain = true
        }
    }

    private enum StepResult {
        /// The set went out; `answered` is false when Safari didn't answer within `setTimeout`, which still counts.
        /// `lateMinimize`: an un-minimize of a window that read as open while its minimize may still land (#53).
        case sent(answered: Bool, lateMinimize: Bool)
        /// It already was so, or it's full screen now.
        case already
        /// A minimize of Safari's main window: the user clicked it since the plan was made (#55). Left open, and not
        /// put on the list.
        case spared
        case failed
    }

    /// Minimizes or un-minimizes a window, after looking at it once more: the plan may be a few windows old. Both
    /// with `setTimeout` (#51). When Safari doesn't answer the look in time (it may be busy with the animation of a
    /// set sent a moment ago), the set goes out anyway, on the sweep's own read.
    private func setMinimized(_ minimized: Bool, _ window: AXUIElement, number: Int, application: AXUIElement) -> StepResult {
        let label = "a sweep's \(minimized ? "minimize" : "un-minimize") of window \(number)"
        setQuery.clearTimedOut()
        // Whether it's main in the same round trip: the user may have clicked it since the plan was made (#55).
        let state = setQuery.copyMultiple(window, [kAXMinimizedAttribute, "AXFullScreen", kAXMainAttribute])
        if state == nil, !setQuery.timedOut {
            // Closed: the next change tries again.
            return .failed
        }
        var lateMinimize = false
        MinimizeProbe.shared.note({
            guard let state, state.count == 3 else { return "\(label)'s look: Safari didn't answer within \(Int(Self.setTimeout * 1000)) ms" }
            func yes(_ value: CFTypeRef?) -> String { (value as? Bool).map { $0 ? "yes" : "no" } ?? "?" }
            return "\(label)'s look: minimized \(yes(state[0])), full screen \(yes(state[1])), main \(yes(state[2]))"
        }())
        if let state, state.count == 3 {
            let isMinimized = state[0] as? Bool ?? false
            if minimized {
                // One brought back a moment ago that still reads minimized is on its way out: minimized all the same.
                switch MinimizeRules.minimizeLook(number, minimizedNow: isMinimized, fullScreen: state[1] as? Bool, main: state[2] as? Bool,
                                                  inFlight: inFlight, now: Date()) {
                case .send: break
                case .already: return .already
                case .spared: return .spared
                }
            } else {
                switch MinimizeRules.restoreLook(number, minimizedNow: isMinimized, inFlight: inFlight, now: Date()) {
                case .send: break
                case .sendKeepingListed: lateMinimize = true
                case .alreadyBack: return .already
                }
            }
        }
        setQuery.clearTimedOut()
        let error = MinimizeProbe.shared.around(label, application: application, number: number) {
            setQuery.set(window, kAXMinimizedAttribute, minimized ? kCFBooleanTrue : kCFBooleanFalse)
        }
        switch error {
        case .success: return .sent(answered: true, lateMinimize: lateMinimize)
        case .cannotComplete: return .sent(answered: false, lateMinimize: lateMinimize)
        default: return .failed
        }
    }
}
