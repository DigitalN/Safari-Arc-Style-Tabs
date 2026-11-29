import Foundation

// The rules behind "Minimize other profiles' windows" (#42), kept apart from Accessibility and AppKit so
// the checks can run them (Tests/MinimizeChecks): the current profile, which windows a change of profile
// minimizes and which come back, the list of windows Side Tabs minimized and how it's matched after a
// restart, and when a click on Safari's Dock icon opens a window in the current profile. Which window a
// switch brings forward is ProfileRules.switchTarget, which takes what the list says.
//
// With the setting on, only the current profile's windows are open. Never touched: private windows,
// full-screen windows (macOS can't minimize them), windows on desktops not being shown, windows whose
// profile can't be told, and the window in front. A window the user minimized stays minimized: only
// windows on the list come back.

/// One of Safari's browser windows, as a change of profile needs to know it.
nonisolated struct ProfileWindow: Equatable, Sendable {
    /// The window server's number, which doesn't change while Safari runs.
    let number: Int
    /// The UUID in its `AXIdentifier` (`SafariWindow?IsSecure=…&UUID=…`), which may survive a relaunch.
    var uuid: String?
    /// `.profile` only when it's known; a private window and an unread toolbar are `.noProfile`.
    let profile: ProfileResolution
    var isMinimized = false
    var isFullScreen = false
    /// On a desktop being shown. Accessibility doesn't list windows on other desktops, so this is in case
    /// it does after all. Says nothing for a minimized window.
    var isOnShownSpace = true
    /// Its toolbar has been read for good (ProfileReader keeps it): false while Safari hasn't answered for it, or
    /// right after it opened, before Safari has added its profile button (#54).
    var toolbarIsSettled = true

    init(number: Int, uuid: String? = nil, profile: ProfileResolution, isMinimized: Bool = false, isFullScreen: Bool = false, isOnShownSpace: Bool = true,
         toolbarIsSettled: Bool = true) {
        self.number = number
        self.uuid = uuid
        self.profile = profile
        self.isMinimized = isMinimized
        self.isFullScreen = isFullScreen
        self.isOnShownSpace = isOnShownSpace
        self.toolbarIsSettled = toolbarIsSettled
    }

    /// Open where the user can see it: not minimized, and on a desktop being shown.
    var isOpenHere: Bool { !isMinimized && isOnShownSpace }

    /// Which profile it's in isn't known for sure: a toolbar not read yet or that timed out, a profile the list
    /// doesn't have (renamed, say), or one whose name it shares (#54).
    var profileIsUncertain: Bool {
        if !toolbarIsSettled { return true }
        switch profile {
        case .unknownName, .ambiguous: return true
        case .profile, .noProfile: return false
        }
    }
}

/// A window Side Tabs minimized.
nonisolated struct MinimizedWindow: Codable, Equatable, Sendable {
    var number: Int
    var uuid: String?
    /// Side Tabs' id for its profile (`SafariProfile.id`).
    var profile: UUID
    /// It was in front when its profile was left: a switch to the profile brings it forward.
    var usedLast: Bool

    init(number: Int, uuid: String? = nil, profile: UUID, usedLast: Bool = false) {
        self.number = number
        self.uuid = uuid
        self.profile = profile
        self.usedLast = usedLast
    }
}

/// The windows Side Tabs minimized, in the order it minimized them. A minimized window that isn't on it
/// is the user's.
nonisolated struct MinimizedList: Codable, Equatable, Sendable {
    var windows: [MinimizedWindow] = []

    init(_ windows: [MinimizedWindow] = []) {
        self.windows = windows
    }

    var isEmpty: Bool { windows.isEmpty }
    var numbers: Set<Int> { Set(windows.map(\.number)) }

    func contains(_ number: Int) -> Bool {
        windows.contains { $0.number == number }
    }

    /// The window noted as used last in `profile`, if it's on the list.
    func usedLast(in profile: UUID) -> Int? {
        windows.first { $0.profile == profile && $0.usedLast }?.number
    }

    /// Puts a window Side Tabs has just minimized on the list. Marked as used last, it takes the mark from
    /// its profile's other windows.
    mutating func add(_ number: Int, uuid: String?, profile: UUID, usedLast: Bool) {
        windows.removeAll { $0.number == number }
        if usedLast {
            for index in windows.indices where windows[index].profile == profile {
                windows[index].usedLast = false
            }
        }
        windows.append(MinimizedWindow(number: number, uuid: uuid, profile: profile, usedLast: usedLast))
    }

    /// Takes a window off: it came back, or closed.
    mutating func remove(_ number: Int) {
        windows.removeAll { $0.number == number }
    }
}

/// Why windows were minimized or brought back, for the log.
nonisolated enum MinimizeReason: String, Sendable {
    case switched = "a switch"
    case change = "another change of profile"
    case setting = "the setting was turned on"
    case settingOff = "the setting was turned off"
    case start = "Side Tabs started"
    case safariStarted = "Safari started"
    case openedBehind = "another profile's window opened behind"
    case dockIcon = "the Dock icon"
    case lookAgain = "a window was still on its way into or out of the Dock"
}

/// A set Side Tabs sent and hasn't seen confirmed: the one a sweep's step waits on, a switch's un-minimize before its
/// window is main, or a minimize whose step gave up (it may land late). Until it's confirmed, or for
/// `MinimizeRules.animationAllowance` at most, the window counts as it will be.
nonisolated struct WindowInFlight: Equatable, Sendable {
    let minimized: Bool
    let at: Date
}

/// A window the tracker docked to, and when (#55 review). `number` nil: no window.
nonisolated struct DockedWindow: Equatable, Sendable {
    let number: Int?
    let at: Date

    init(_ number: Int?, at: Date) {
        self.number = number
        self.at = at
    }
}

/// The window the tracker docks to, as the main thread last published it for sweeps in progress (#55).
nonisolated struct PublishedFront: Equatable, Sendable {
    let number: Int
    /// Its profile once known; nil for a private window, one whose profile can't be told, or one opened without a
    /// switch (#87).
    let profile: UUID?
    /// False while its toolbar is being read: then the sweep's own read says which profile it's in, if it can.
    let resolved: Bool

    init(number: Int, profile: UUID?, resolved: Bool) {
        self.number = number
        self.profile = profile
        self.resolved = resolved
    }
}

/// What a change of profile does.
nonisolated struct MinimizePlan: Equatable, Sendable {
    /// Windows to minimize, front to back.
    var minimize: [Int] = []
    /// Of those, the ones to note as used last in their profile.
    var usedLast: Set<Int> = []
    /// Windows to bring back, in order: back to front, ending with the one used last, so they keep their
    /// order behind the front window.
    var restore: [Int] = []

    var isEmpty: Bool { minimize.isEmpty && restore.isEmpty }
}

nonisolated enum MinimizeRules {
    // MARK: - The current profile

    /// The current profile once a window is in front: the window's profile when it's known and the window is
    /// on a desktop being shown. A private window, one whose profile can't be told, or one on a desktop that
    /// isn't shown leaves it as it was, so the profile you were in stays open behind it.
    static func currentProfile(_ current: UUID?, front: ProfileResolution, onShownSpace: Bool) -> UUID? {
        guard onShownSpace, let id = front.profileID else { return current }
        return id
    }

    // MARK: - The list

    /// How long a set Side Tabs sent and hasn't seen confirmed counts as in flight: past it, Safari's report goes.
    /// Since the 1.4.2 live test, sets go out one at a time and each is confirmed by a look (`StepTiming`); a
    /// confirmed one leaves the in-flight list at once, and an un-minimize Safari never carried out is taken off it
    /// when its step gives up. So this only bounds a minimize whose step gave up (it may still land late, #53) and a
    /// switch's un-minimize whose switch didn't finish: longer than the cap a step waits for its confirmation.
    static let animationAllowance: TimeInterval = StepTiming.confirmCap * 2

    /// `windows` as they will be once the animations Side Tabs started are over.
    static func settled(_ windows: [ProfileWindow], inFlight: [Int: WindowInFlight], now: Date) -> [ProfileWindow] {
        windows.map { window in
            var settled = window
            settled.isMinimized = settledMinimized(window.number, reported: window.isMinimized, inFlight: inFlight, now: now)
            return settled
        }
    }

    /// Whether window `number`, which Safari reports as `reported`, will be minimized once the animations Side Tabs
    /// started are over (#51). A switch reads Safari's windows with this too, so a target still on its way into the
    /// Dock is brought back rather than taken for open.
    static func settledMinimized(_ number: Int, reported: Bool, inFlight: [Int: WindowInFlight], now: Date) -> Bool {
        guard let flight = inFlight[number], now.timeIntervalSince(flight.at) < animationAllowance else { return reported }
        return flight.minimized
    }

    /// Side Tabs asked Safari to minimize window `number` less than `animationAllowance` ago: if Safari reports it
    /// open, its minimize may not have landed yet (#53).
    static func isMinimizing(_ number: Int, inFlight: [Int: WindowInFlight], now: Date) -> Bool {
        guard let flight = inFlight[number] else { return false }
        return flight.minimized && now.timeIntervalSince(flight.at) < animationAllowance
    }

    // MARK: - One set at a time (#51, after the live test)

    /// What a step's look at its window found, in one round trip. Nil where it's used: Safari didn't answer.
    struct WindowLook: Equatable, Sendable {
        var minimized: Bool
        var fullScreen: Bool
        /// Safari's main window.
        var main: Bool

        init(minimized: Bool, fullScreen: Bool = false, main: Bool = false) {
            self.minimized = minimized
            self.fullScreen = fullScreen
            self.main = main
        }
    }

    /// What a sweep's step does after looking at its window.
    enum StepDecision: Equatable, Sendable {
        /// Send the set. `keepListed`: an un-minimize of a window still on its way into the Dock (#53), which stays on
        /// the list until a read shows it open.
        case send(keepListed: Bool)
        /// Safari didn't answer (it plays one animation at a time and answers nothing meanwhile): look again in
        /// `StepTiming.lookInterval`. No answer is never a yes.
        case lookAgain
        case skip(StepSkip)
    }

    enum StepSkip: Equatable, Sendable {
        /// Minimized (or full screen) already, for a minimize.
        case already
        /// It's in front or Safari's main window: the user clicked it (#55).
        case spared
        /// Open already, for a bring-back: the user brought it back.
        case alreadyBack
        /// Safari didn't answer for `StepTiming.unansweredLooks` looks: the next change tries again.
        case noAnswer
    }

    /// A sweep's step, after a fresh look at its window. A window is minimized only once a look Safari answered says it
    /// isn't main, and it isn't the window in front (`isFront`: the window the tracker docked to since the sweep was
    /// asked for, MinimizeRules.freshFront). `unansweredLooks`: looks so far that Safari didn't answer.
    static func stepDecision(minimizing: Bool, number: Int, look: WindowLook?, isFront: Bool, unansweredLooks: Int,
                             inFlight: [Int: WindowInFlight], now: Date, listed: Bool = true) -> StepDecision {
        if minimizing, isFront { return .skip(.spared) }
        guard let look else {
            return unansweredLooks + 1 >= StepTiming.unansweredLooks ? .skip(.noAnswer) : .lookAgain
        }
        if minimizing {
            switch minimizeLook(number, minimizedNow: look.minimized, fullScreen: look.fullScreen, main: look.main, inFlight: inFlight, now: now,
                                listed: listed) {
            case .send: return .send(keepListed: false)
            case .already: return .skip(.already)
            case .spared: return .skip(.spared)
            }
        }
        switch restoreLook(number, minimizedNow: look.minimized, inFlight: inFlight, now: now) {
        case .send: return .send(keepListed: false)
        case .sendKeepingListed: return .send(keepListed: true)
        case .alreadyBack: return .skip(.alreadyBack)
        }
    }

    /// What a step does with the set it sent, at each look after it.
    enum ConfirmDecision: Equatable, Sendable {
        /// The window reads as asked: on to the next step, after `StepTiming.beat`.
        case confirmed
        case lookAgain
        /// An un-minimize not confirmed within `StepTiming.confirmCap`: sent again (Safari may never carry one out).
        case resend
        /// Past the cap (and the resends): a minimize stays on the list in case it lands late (#53); a bring-back
        /// stays on it for the next change. Also for a window that closed, and, once Safari answers, for a superseded
        /// sweep, whose successor decides anew.
        case giveUp
    }

    /// `look` nil: Safari didn't answer. `sinceSet`: since the set was last sent; `resends`: how often it was sent again.
    static func confirm(minimizing: Bool, look: WindowLook?, sinceSet: TimeInterval, resends: Int, superseded: Bool) -> ConfirmDecision {
        guard let look else {
            return sinceSet < StepTiming.confirmCap ? .lookAgain : .giveUp
        }
        if look.minimized == minimizing || (minimizing && look.fullScreen) { return .confirmed }
        if superseded { return .giveUp }
        if sinceSet < StepTiming.confirmCap { return .lookAgain }
        if !minimizing, resends < StepTiming.unminimizeResends { return .resend }
        return .giveUp
    }

    /// Whether to raise the sweep's front window again right after a bring-back landed (#51, after the live test):
    /// Safari makes the window that lands main. Only over a window the sweep itself brought back (`raisesFront`), and
    /// not once the user has brought another window forward (`freshFront`: one docked to since the sweep was asked
    /// for, other than its own front).
    ///
    /// `userSwitched`: a switch was asked for since the sweep started. Its window is the user's choice, whatever the
    /// tracker has published yet: no raise over it (live test 16:40:17, where turning the setting off raised the old
    /// profile's window over the one just switched to).
    static func raisesAfterLanding(front: Int?, landed: Int, landedIsMain: Bool, restored: Set<Int>, freshFront: PublishedFront?,
                                   userSwitched: Bool = false) -> Bool {
        guard let front, landedIsMain, !userSwitched else { return false }
        if let fresh = freshFront, fresh.number != front { return false }
        return raisesFront(front, main: landed, restored: restored)
    }

    /// Whether a window coming to the front is one Side Tabs brought back for another profile than the current one
    /// (`landingProfile`), a sweep since superseded by the user's click: its landing isn't a change of profile, and
    /// doesn't take the current profile away from the click (#55). Not a switch's own window (`switchProfile`).
    static func isCausedLanding(landingProfile: UUID, current: UUID?, switchProfile: UUID?) -> Bool {
        landingProfile != current && landingProfile != switchProfile
    }

    /// The list after a complete read of Safari's windows, as Safari reports them (not `settled`): a window that
    /// closed comes off it, and so does one that reads as open (the user brought it back, an un-minimize Side Tabs
    /// sent has landed, or Safari didn't minimize it after all, in which case the next change minimizes it again).
    ///
    /// Two kinds stay on (#51, #53). A window Side Tabs minimized less than `animationAllowance` ago that reads as
    /// open: its minimize may land late, and dropping it then would lose it in the Dock. It's in `lookAgain`, to be
    /// looked at once the allowance is over. And a window whose un-minimize timed out and that still reads as
    /// minimized: it comes off only once a read shows it open.
    static func reconciled(_ list: MinimizedList, with windows: [ProfileWindow], inFlight: [Int: WindowInFlight], now: Date) -> (list: MinimizedList, lookAgain: Set<Int>) {
        let byNumber = Dictionary(windows.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
        var lookAgain = Set<Int>()
        let kept = list.windows.filter { entry in
            guard let window = byNumber[entry.number] else { return false }
            if window.isMinimized { return true }
            if isMinimizing(entry.number, inFlight: inFlight, now: now) {
                lookAgain.insert(entry.number)
                return true
            }
            return false
        }
        return (MinimizedList(kept), lookAgain)
    }

    /// What a sweep's step to bring back a window on the list does, after looking at it once more (#53).
    enum RestoreLook: Equatable, Sendable {
        /// It's minimized, or Safari didn't answer: send the un-minimize.
        case send
        /// It reads as open but Side Tabs minimized it a moment ago: it's on its way into the Dock. The un-minimize
        /// goes out all the same, as a switch's does, and it stays on the list until a read shows it open.
        case sendKeepingListed
        /// It's open: the user brought it back. It comes off the list.
        case alreadyBack
    }

    /// `minimizedNow`: what the look said, nil if Safari didn't answer.
    static func restoreLook(_ number: Int, minimizedNow: Bool?, inFlight: [Int: WindowInFlight], now: Date) -> RestoreLook {
        guard let minimizedNow, !minimizedNow else { return .send }
        return isMinimizing(number, inFlight: inFlight, now: now) ? .sendKeepingListed : .alreadyBack
    }

    /// Side Tabs asked Safari to bring window `number` back less than `animationAllowance` ago: if Safari reports it
    /// minimized, it may be on its way out of the Dock still.
    static func isRestoring(_ number: Int, inFlight: [Int: WindowInFlight], now: Date) -> Bool {
        guard let flight = inFlight[number] else { return false }
        return !flight.minimized && now.timeIntervalSince(flight.at) < animationAllowance
    }

    /// What a sweep's step to minimize a window does, after looking at it once more (#53 review), as `restoreLook` for
    /// the other way: one that reads as minimized while Side Tabs brought it back a moment ago is on its way out of the
    /// Dock, and is minimized all the same (and listed). `minimizedNow` nil: Safari didn't answer.
    enum MinimizeLook: Equatable, Sendable {
        case send
        /// It's minimized or full screen already.
        case already
        /// Safari's main window: the user clicked it (#55).
        case spared
    }

    /// `listed`: the window is on the list. Only then does a bring-back in flight make a minimized-looking window one on
    /// its way out: a window the user minimized, which a failed switch tried to bring back, stays theirs (review of
    /// fdb7246, 6b).
    static func minimizeLook(_ number: Int, minimizedNow: Bool?, fullScreen: Bool?, main: Bool?, inFlight: [Int: WindowInFlight], now: Date,
                             listed: Bool = true) -> MinimizeLook {
        if fullScreen == true { return .already }
        if minimizedNow == true, !(listed && isRestoring(number, inFlight: inFlight, now: now)) { return .already }
        if main == true { return .spared }
        return .send
    }

    /// Safari says a window has come out of the Dock (its deminiaturized notification): one kept on the list until a
    /// read showed it open, after an un-minimize that timed out (`awaitingOpen`), comes off now, so a ⌘M from the
    /// user afterwards is theirs and isn't undone.
    static func cameOutOfDock(_ number: Int, list: MinimizedList, awaitingOpen: Set<Int>) -> MinimizedList {
        guard awaitingOpen.contains(number) else { return list }
        var updated = list
        updated.remove(number)
        return updated
    }

    /// The list after a complete read of Safari's windows: a window that closed comes off it, and so does one
    /// that isn't minimized any more (the user brought it back, or Safari didn't minimize it after all, in
    /// which case the next change minimizes it again).
    static func reconciled(_ list: MinimizedList, with windows: [ProfileWindow]) -> MinimizedList {
        let minimized = Set(windows.filter(\.isMinimized).map(\.number))
        return MinimizedList(list.windows.filter { minimized.contains($0.number) })
    }

    /// The saved list, matched against Safari's windows when Side Tabs starts or Safari has restarted.
    ///
    /// - The same Safari (`sameSafari`, by process ID): window numbers still apply. Windows that closed, or
    ///   that the user brought back meanwhile, drop off.
    /// - After Safari restarted, window numbers are new. When a saved UUID is still a window's, the list is
    ///   matched by UUID. When none is, every minimized window of a profile other than `current` counts as
    ///   Side Tabs': with the setting on nearly all of them are, and the cost is that a window the user
    ///   minimized in another profile comes back once.
    static func matched(_ saved: MinimizedList, sameSafari: Bool, windows: [ProfileWindow], current: UUID?) -> MinimizedList {
        if sameSafari {
            return reconciled(saved, with: windows)
        }
        guard !saved.isEmpty else { return MinimizedList() }
        var list = MinimizedList()
        if uuidsSurvive(saved, windows: windows) {
            for window in windows where window.isMinimized {
                guard let uuid = window.uuid, let entry = saved.windows.first(where: { $0.uuid == uuid }) else { continue }
                list.windows.append(MinimizedWindow(number: window.number, uuid: uuid, profile: window.profile.profileID ?? entry.profile, usedLast: entry.usedLast))
            }
            return list
        }
        guard let current else { return list }
        for window in windows where window.isMinimized {
            guard let profile = window.profile.profileID, profile != current else { continue }
            list.windows.append(MinimizedWindow(number: window.number, uuid: window.uuid, profile: profile))
        }
        return list
    }

    /// Whether any of the saved windows' UUIDs is still a window's: then UUIDs survive a relaunch, and the
    /// list is matched by them.
    static func uuidsSurvive(_ saved: MinimizedList, windows: [ProfileWindow]) -> Bool {
        let savedUUIDs = Set(saved.windows.compactMap(\.uuid))
        return windows.contains { $0.uuid.map(savedUUIDs.contains) ?? false }
    }

    // MARK: - Which windows a change minimizes and brings back

    /// Whether a change of profile would minimize this window: another profile's, open on a desktop being
    /// shown, and not full screen. Never a private window or one whose profile can't be told.
    static func isMinimizable(_ window: ProfileWindow, current: UUID) -> Bool {
        guard let profile = window.profile.profileID, profile != current else { return false }
        return window.isOpenHere && !window.isFullScreen
    }

    /// What a change to profile `current` does. `front` is the window in front (the target of the change),
    /// `left` the profile it changed from, `windows` Safari's windows front to back, and `list` the windows
    /// Side Tabs minimized, already matched and reconciled.
    ///
    /// - **Minimized:** every other profile's window that's open on a desktop being shown, on every display,
    ///   except `front`. Never private or full-screen windows, or windows whose profile can't be told.
    /// - **Used last:** each profile left behind notes its frontmost window, which was in front when it was
    ///   left. Only for `left`, or a profile with no window noted yet: a stray window of a profile left
    ///   earlier (one opened while Side Tabs wasn't running, say) doesn't take the mark.
    /// - **Brought back:** the current profile's windows on the list. Back to front, ending with the one used last,
    ///   and then `front` if it's on the list and minimized: the user clicked a window that a sweep still minimized,
    ///   and their click wins (#55). After a switch, its target is off the list or counts as open in flight. A
    ///   window the user minimized isn't on the list, and stays minimized.
    ///
    /// `spare`: windows to leave alone for now, such as the window the Dock icon brought out while Side Tabs
    /// decides whether to close it.
    static func plan(current: UUID, left: UUID?, front: Int?, windows: [ProfileWindow], list: MinimizedList, spare: Set<Int> = []) -> MinimizePlan {
        var plan = MinimizePlan()
        var marked = Set<UUID>()
        for window in windows where window.number != front && !spare.contains(window.number) && isMinimizable(window, current: current) {
            plan.minimize.append(window.number)
            guard let profile = window.profile.profileID, !marked.contains(profile) else { continue }
            marked.insert(profile)
            if profile == left || list.usedLast(in: profile) == nil {
                plan.usedLast.insert(window.number)
            }
        }
        let minimized = Set(windows.filter(\.isMinimized).map(\.number))
        let own = list.windows.filter { $0.profile == current && $0.number != front && minimized.contains($0.number) }
        plan.restore = own.reversed().filter { !$0.usedLast }.map(\.number) + own.filter(\.usedLast).map(\.number)
        if let front, minimized.contains(front), list.windows.contains(where: { $0.number == front && $0.profile == current }) {
            plan.restore.append(front)
        }
        return plan
    }

    // MARK: - The user's click wins (#55)

    /// The window the tracker docks to, when it's another than the one docked when the sweep was asked for
    /// (`dockedAtRequest`): one the user has brought forward since. A switch's sweep starts before the tracker has
    /// followed Safari to the target, so the window docked at its request is the one being left, which it minimizes.
    ///
    /// The window docked at the request counts as fresh again once the tracker has docked to the sweep's own front
    /// window (`sweepFront`: a switch's target, the Dock icon's new window) since the request and then back to it
    /// (`dockedSince`, in order): the user clicked the window being left, or the one macOS brought out (#55 review).
    ///
    /// `ignoringUntil`: returns docked before then aren't the user's. The switch raised its target again over the window
    /// docked at the click (the click bringing Safari forward with it), so a return before it landed, or tracked a
    /// little after (`trackerLag`), is that bounce. A return after it is the user's (#55 review).
    static func freshFront(_ published: PublishedFront?, dockedAtRequest: Int?, sweepFront: Int? = nil, dockedSince: [DockedWindow] = [],
                           ignoringUntil: Date? = nil) -> PublishedFront? {
        guard let published else { return nil }
        if published.number != dockedAtRequest { return published }
        return cameBack(to: published.number, after: sweepFront, dockedSince: dockedSince, ignoringUntil: ignoringUntil) ? published : nil
    }

    /// Whether the tracker docked to `target` and, after that, to `number` again, in `dockedSince`, the return docked
    /// no earlier than `ignoringUntil`.
    static func cameBack(to number: Int, after target: Int?, dockedSince: [DockedWindow], ignoringUntil: Date? = nil) -> Bool {
        guard let target, target != number else { return false }
        var sawTarget = false
        for docked in dockedSince {
            if docked.number == target {
                sawTarget = true
            } else if docked.number == number, sawTarget {
                if ignoringUntil.map({ docked.at >= $0 }) ?? true { return true }
                sawTarget = false
            }
        }
        return false
    }

    /// How long after a switch's window landed the tracker may still report the bounce of the window docked at the
    /// click: the tracker reads Safari off the main thread, after its notifications.
    static let trackerLag: TimeInterval = 0.3

    /// Until when a return to the window docked at the click is the bounce, not the user (#55 review): only when the
    /// switch raised its window again over it, until `trackerLag` after it landed. Nil otherwise, as after a switch
    /// that opened a new window (the Dock icon's), where nothing is ignored.
    static func bounceUntil(raisedAgain: Bool, landedAt: Date) -> Date? {
        raisedAgain ? landedAt.addingTimeInterval(trackerLag) : nil
    }

    /// Whether a window in front when a switch finishes is the user's click, which wins over the switch (#55): the
    /// tracker's docked window (`docked`, of `dockedProfile`), neither the switch's own window (`target`) nor the one
    /// docked at the click (unless the tracker came back to it after the target, `cameBack`), of another profile than
    /// the switch's. Never a window whose arrival Side Tabs caused (`landingProfile`, any profile, within the landing
    /// grace): a superseded sweep's bring-back landing during the switch is no click (live test, 16:30). The switch's
    /// own target never counts as that landing for it: it's `target`.
    static func clickWins(docked: Int, dockedProfile: UUID?, target: Int?, switchProfile: UUID, dockedAtClick: Int?,
                          dockedSince: [DockedWindow], bounceUntil: Date?, landingProfile: UUID?) -> Bool {
        guard docked != target, landingProfile == nil, let dockedProfile, dockedProfile != switchProfile else { return false }
        return docked != dockedAtClick || cameBack(to: docked, after: target, dockedSince: dockedSince, ignoringUntil: bounceUntil)
    }

    /// Whether a switch stops the sweep in progress. Not with the setting off: then the only run is turning it off, which
    /// brings back every window on the list, and stopping it would strand the rest in the Dock with nothing left to
    /// bring them out (live test 16:40:17). Its raises then give way to the switch (`raisesAfterLanding`).
    static func switchSupersedes(isOn: Bool) -> Bool {
        isOn
    }

    /// Whether a switch's own sweep covers what waited while the switch ran (#56 review). Not when it spared the Dock
    /// icon's window and that window is no longer waiting for its verdict (`candidate`, the one waiting now): its
    /// verdict came, or was dropped, meanwhile, so a sweep runs after the switch, whatever reason waited (`deferred`
    /// keeps the first, so a Dock icon sweep can be folded into another). Otherwise the window would stay open until
    /// the next change.
    static func switchCovers(deferred: MinimizeReason?, switchSpared: Set<Int>, candidate: Int?) -> Bool {
        guard !switchSpared.isEmpty else { return true }
        return candidate.map(switchSpared.contains) ?? false
    }

    /// A sweep's step leaves the window the tracker docks to alone, once it's a fresh one (`freshFront`): it's in
    /// front, whatever the plan said.
    ///
    /// `landingProfile`: the profile of the sweep or switch that brought the front window back, while it lands and for a
    /// moment after (WindowMinimizer.landing). A landing Side Tabs caused for another profile than the sweep's is no
    /// click of the user's: it isn't spared (live test, 16:01:04).
    static func isSpared(_ number: Int, front: PublishedFront?, landingProfile: UUID? = nil, current: UUID? = nil) -> Bool {
        guard front?.number == number else { return false }
        return !isLandingOfAnother(landingProfile, current: current)
    }

    /// The fresh front window (`freshFront`) as far as the user is concerned: none when its arrival is Side Tabs' own
    /// doing (`landingProfile`, any profile: a switch's target or a sweep's bring-back landing, or landed less than
    /// `StepTiming.landingGrace` ago), since Safari makes the window that lands main and the tracker docks to it. Such a
    /// landing doesn't count as a click: it neither stops a sweep, nor is spared, nor blocks a raise (live test, 16:14).
    static func userFront(_ fresh: PublishedFront?, landingProfile: UUID?) -> PublishedFront? {
        landingProfile == nil ? fresh : nil
    }

    /// Whether to watch a confirmed bring-back a little longer before deciding about the raise: Safari makes the
    /// window main a moment after it first reads open (the 16:14 live test). `mainLooks`: looks after the first that
    /// read it open.
    static func watchesLanding(main: Bool, mainLooks: Int) -> Bool {
        !main && mainLooks < StepTiming.landingMainLooks
    }

    /// The window to raise for the user's click (`clicked`), or, when it has closed since (`openWindows` doesn't have it),
    /// the current profile's frontmost open window other than `landed`; nil when the current profile has none (review
    /// of fdb7246, 2b). `windows` front to back.
    static func windowToRaise(clicked: Int, current: UUID?, landed: Int?, windows: [ProfileWindow], clickedIsOpen: Bool) -> Int? {
        if clickedIsOpen { return clicked }
        guard let current else { return nil }
        return windows.first { $0.number != clicked && $0.number != landed && $0.profile == .profile(current) && $0.isOpenHere }?.number
    }

    /// Whether the front window's arrival is Side Tabs' own doing for another profile than `current`: a switch's
    /// target or a sweep's bring-back still landing, or landed a moment ago. Such a landing neither changes the current
    /// profile nor stops a sweep.
    static func isLandingOfAnother(_ landingProfile: UUID?, current: UUID?) -> Bool {
        guard let landingProfile, let current else { return false }
        return isCausedLanding(landingProfile: landingProfile, current: current, switchProfile: nil)
    }

    /// Whether a sweep for `current` raises its own front window (`sweepFront`) before its next step: the window in
    /// front is a landing Side Tabs caused for another profile, which Safari made main. The sweep then minimizes that
    /// window like any other of another profile's, and the window the user's click picked is on top again.
    static func raisesOverLanding(front: PublishedFront?, landingProfile: UUID?, current: UUID, sweepFront: Int?) -> Bool {
        guard let front, let sweepFront, front.number != sweepFront else { return false }
        return isLandingOfAnother(landingProfile, current: current)
    }

    /// Whether a sweep for `current` stops before its next step: the fresh window in front (`freshFront`) is another
    /// profile's, so the user has clicked it, and its change of profile sweeps next. Its profile is the published one once known, else
    /// what the sweep read. A private window, or one whose profile can't be told, doesn't stop it.
    ///
    /// Never a landing Side Tabs caused for another profile (`landingProfile`, see `isSpared`): the user didn't click it.
    static func frontStopsSweep(current: UUID, front: PublishedFront?, windows: [ProfileWindow], landingProfile: UUID? = nil) -> Bool {
        guard let front else { return false }
        if isLandingOfAnother(landingProfile, current: current) { return false }
        let profile = front.resolved ? front.profile : windows.first { $0.number == front.number }?.profile.profileID
        guard let profile else { return false }
        return profile != current
    }

    /// Whether a sweep raises its front window again after bringing windows back: only when Safari's main window is
    /// one this sweep brought back, which came up over it. Never over a window the user clicked meanwhile.
    static func raisesFront(_ front: Int, main: Int?, restored: Set<Int>) -> Bool {
        guard let main, main != front else { return false }
        return restored.contains(main)
    }

    /// Whether a window Safari says it has just created may be one opened behind the front one: not one on the list
    /// or in flight, since a minimize seems to make Safari post a window-created notification. (A minimized one
    /// isn't either; that takes a look at it.)
    static func mayHaveOpenedBehind(_ number: Int, list: MinimizedList, inFlight: [Int: WindowInFlight], now: Date) -> Bool {
        if list.contains(number) { return false }
        if let flight = inFlight[number], now.timeIntervalSince(flight.at) < animationAllowance { return false }
        return true
    }

    /// Turning the setting off: every window on the list that's still minimized comes back, back to front,
    /// and the list is cleared. Windows the user minimized stay minimized.
    static func restoreAll(_ list: MinimizedList, windows: [ProfileWindow]) -> [Int] {
        let minimized = Set(windows.filter(\.isMinimized).map(\.number))
        return list.windows.reversed().map(\.number).filter(minimized.contains)
    }
}

// MARK: - The Dock icon

/// When the current profile's last window closes, Safari is left with no window of it, and macOS answers a
/// click on Safari's Dock icon by bringing back the window minimized most recently: with the setting on,
/// another profile's. So while the current profile has no open window, a click on the icon that brings back
/// another profile's window within about a second opens a window in the current profile instead (or brings
/// back one the user minimized), and the window macOS brought out goes back into the Dock.
nonisolated enum DockIconRule {
    /// How long after a click on the icon a window of another profile counts as its doing.
    static let clickWindow: TimeInterval = 1
    /// How long to wait for the click after such a window comes to the front, in case the window is
    /// reported first. An unknown the live test settles.
    static let lateClick: TimeInterval = 0.3

    /// What a check of the rule decides (#54).
    enum Decision: Equatable, Sendable {
        /// Watch for a click: the current profile has no open window.
        case arm
        case disarm
        /// The read can't tell: a window whose profile isn't known for sure, or one Safari didn't answer for. Nothing
        /// changes; it's looked at again after `ProfileReader.settleTime`, up to `unsureRetries` times.
        case unsure
    }

    static let unsureRetries = 5

    /// The holds that keep the watcher off: asleep, the displays asleep, the screen locked, the screen saver, the
    /// session switched away. Not Safari hidden: a click on the Dock icon is how a hidden Safari comes back, and the
    /// rule has to see it then.
    static func holdsThatCount(_ holds: Set<CopySilence.Hold>) -> Set<CopySilence.Hold> {
        holds.subtracting([.safariHidden])
    }

    /// Whether to watch for a click on the icon (#54), judged when the answer is applied, so an old read can't arm it
    /// over what's in front now. Watching takes:
    /// - the setting on, a current profile, and nothing holding Safari back (asleep, the screen locked and the like);
    /// - the window in front not one of the current profile's, open on a desktop being shown (`frontIsCurrentAndShown`):
    ///   that settles it without a read;
    /// - no open window of the current profile in `windows`, on any desktop or in full screen: those count as open,
    ///   since a click on the icon goes to them. A window the user minimized doesn't count: the click brings it back
    ///   itself when it's the one minimized most recently, and otherwise a switch would;
    /// - a read that can tell: complete, with every open window's profile known for sure.
    static func decide(isOn: Bool, current: UUID?, held: Bool, frontIsCurrentAndShown: Bool, windows: [ProfileWindow]?, complete: Bool) -> Decision {
        guard isOn, let current, !held, !frontIsCurrentAndShown else { return .disarm }
        guard let windows else { return .unsure }
        if windows.contains(where: { $0.profile == .profile(current) && !$0.isMinimized }) {
            return .disarm
        }
        if !complete || windows.contains(where: { !$0.isMinimized && $0.profileIsUncertain }) {
            return .unsure
        }
        return .arm
    }

    /// Whether the rule applies, from a complete read alone.
    static func applies(isOn: Bool, current: UUID?, windows: [ProfileWindow]) -> Bool {
        decide(isOn: isOn, current: current, held: false, frontIsCurrentAndShown: false, windows: windows, complete: true) == .arm
    }

    /// Whether the window in front, as the tracker docks to it, settles the rule without a read of every window: it's
    /// the current profile's, open on a desktop being shown, so the current profile has an open window (#51, #54).
    static func frontRulesOut(current: UUID?, frontProfile: UUID?, frontShown: Bool) -> Bool {
        guard let current, frontProfile == current else { return false }
        return frontShown
    }

    /// Where a window that has come to the front came from, as far as Side Tabs knows (#54).
    struct Origin: Equatable, Sendable {
        /// It came out of the Dock: Side Tabs minimized it, or the last read had it minimized.
        var cameOutOfDock = false
        /// When Safari said it created it, if it did lately.
        var createdAt: Date?

        init(cameOutOfDock: Bool = false, createdAt: Date? = nil) {
            self.cameOutOfDock = cameOutOfDock
            self.createdAt = createdAt
        }
    }

    /// Whether a window that has come to the front was brought by a click on the icon: it's another profile's (never
    /// a private window or one whose profile can't be told), it came within `clickWindow` of the click, or the click
    /// came within `lateClick` after it, and it's one the click can bring: one that came out of the Dock, or one Safari
    /// created on the click (#54). A window on another desktop that macOS took the user to is neither, and stays a
    /// normal change of profile: windows on other desktops are never touched (#42).
    static func broughtByClick(windowProfile: ProfileResolution, current: UUID?, clickAt: Date?, windowAt: Date, origin: Origin) -> Bool {
        guard let current, let clickAt, let profile = windowProfile.profileID, profile != current else { return false }
        let after = windowAt.timeIntervalSince(clickAt)
        guard after >= -lateClick && after <= clickWindow else { return false }
        if origin.cameOutOfDock { return true }
        guard let createdAt = origin.createdAt else { return false }
        let created = createdAt.timeIntervalSince(clickAt)
        return created >= -lateClick && created <= clickWindow
    }

    /// Whether the origin of the window may still be learned: Safari reports a window it created a moment after it
    /// comes to the front. So with the click in, a window whose origin isn't known yet is waited for until
    /// `clickWindow` after the click.
    static func mayStillLearnOrigin(_ origin: Origin, clickAt: Date, now: Date) -> Bool {
        !origin.cameOutOfDock && origin.createdAt == nil && now.timeIntervalSince(clickAt) < clickWindow
    }
}

/// The holds the Dock icon rule last decided with (#54 review): a change of them takes a look, and nothing else that
/// HoldWatcher reports does (every app's hiding, unhiding and quitting). Seeded by every decision, so holds that
/// were there when Side Tabs started, and end, are a change.
nonisolated struct HoldGate: Equatable, Sendable {
    private var last: Set<CopySilence.Hold> = []

    init() {}

    /// The rule decided with these holds.
    mutating func decided(with holds: Set<CopySilence.Hold>) {
        last = DockIconRule.holdsThatCount(holds)
    }

    /// HoldWatcher reported a change: whether the holds the rule uses changed, which takes a look.
    mutating func changed(to holds: Set<CopySilence.Hold>) -> Bool {
        let counted = DockIconRule.holdsThatCount(holds)
        guard counted != last else { return false }
        last = counted
        return true
    }
}

/// `NewestRead` for the Dock icon rule, shared by the main thread, where decisions that need no read take their
/// token, and the reader's queue, where each read takes its token when it starts, a check's or a sweep's alike: so
/// tokens follow the order the reads ran in (#54 review).
nonisolated final class ReadTokens: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = NewestRead()

    init() {}

    /// A token: call when a read starts, on the queue it runs on, or when a decision is made.
    func take() -> Int {
        lock.withLock { reads.take() }
    }

    func accepts(_ token: Int) -> Bool {
        lock.withLock { reads.accepts(token) }
    }
}

extension DockIconRule {
    /// A decision about the watcher, made with `holds`, applied unless a newer one has been: then, and only then, the
    /// hold gate is seeded with the holds it used (#54 review). Nil when it's older than one applied.
    static func apply(_ decision: Decision, holds: Set<CopySilence.Hold>, token: Int, tokens: ReadTokens, gate: inout HoldGate) -> Decision? {
        guard tokens.accepts(token) else { return nil }
        gate.decided(with: holds)
        return decision
    }
}

/// The timings of a sweep's steps (#51, after the 1.4.2 live test): Safari plays one minimize (about 0.53 s) or
/// un-minimize (about 0.74 s) at a time and answers nothing meanwhile, so a sweep sends one set, confirms it, then
/// sends the next. Between looks the reader's queue is free: a switch or a toolbar read runs at once, and a click waits
/// at most the one animation in progress. All of these are guesses for the next live test to check.
nonisolated enum StepTiming {
    /// After a confirmed set, before the next step's look: a click Safari held during the animation is handled, and
    /// the tracker publishes the front window, first.
    static let beat: TimeInterval = 0.08
    /// Between looks at a window, for a step's look or its confirmation.
    static let lookInterval: TimeInterval = 0.1
    /// How long a set waits for its confirmation before it's sent again (an un-minimize) or given up.
    static let confirmCap: TimeInterval = 2
    /// How often an un-minimize not confirmed is sent again before it's left on the list for the next change.
    static let unminimizeResends = 2
    /// Looks Safari doesn't answer before a step is left for the next change.
    static let unansweredLooks = 20
    /// A sweep whose read is incomplete reads again this often, this long apart, before going on with what it read.
    static let incompleteReadRetries = 5
    static let incompleteReadDelay: TimeInterval = 0.3
    /// How long after its bring-back landed a window still counts as Side Tabs' doing.
    static let landingGrace: TimeInterval = 1
    /// After a bring-back first reads open, how many more looks (`lookInterval` apart) wait for Safari to make it
    /// main, before the sweep decides whether to raise its front window over it.
    static let landingMainLooks = 2
    /// While a set's animation plays, a background read or a sweep that would wait on Safari looks again this soon.
    static let busyRetry: TimeInterval = 0.05
}

/// How often a window is looked at again after its animation (#53 review): a window whose un-minimize Safari never
/// carries out would otherwise be looked at again every second for good. Past that, the next change tries again.
nonisolated struct LookAgainBudget: Equatable, Sendable {
    static let looks = 3
    private var spent: [Int: Int] = [:]
    /// The windows counted for the look again being asked for: each counts once per round, however many times a
    /// sweep asks for it (#53 review).
    private var round: Set<Int> = []

    init() {}

    /// Whether window `number` may be looked at again once more; if so, that look is counted, once per round.
    mutating func spend(_ number: Int) -> Bool {
        if round.contains(number) { return true }
        let count = spent[number, default: 0]
        guard count < Self.looks else { return false }
        spent[number] = count + 1
        round.insert(number)
        return true
    }

    /// The look again asked for has run: the next request starts a new round.
    mutating func newRound() {
        round = []
    }

    /// It settled (came off the list, or Safari answered for it): the count starts over.
    mutating func reset(_ number: Int) {
        spent[number] = nil
    }
}

/// The newest read wins (#54): each check of the Dock icon rule, and each sweep, takes a token when it's asked for,
/// and an answer is applied only if no newer one has been. So a sweep's read from its start never overrides a check
/// asked for after it, such as the one that finds a new window's profile button once Safari has added it.
nonisolated struct NewestRead: Equatable, Sendable {
    private var issued = 0
    private var applied = 0

    init() {}

    mutating func take() -> Int {
        issued += 1
        return issued
    }

    /// Whether the answer of `token` may be applied; if so, it's the newest applied from now on. The same token can be
    /// applied twice: two reads of one check that both started after it was taken, the later one last.
    mutating func accepts(_ token: Int) -> Bool {
        guard token >= applied else { return false }
        applied = token
        return true
    }
}

// MARK: - The Dock icon's blank window

/// With every window minimized, a click on Safari's Dock icon can make Safari open a new window, in whatever
/// profile it picks, rather than bring one back. The Dock icon rule then opens a window in the current profile,
/// and Safari's new window would be minimized and left in the Dock, empty, one more on every such click. So,
/// decided with the maintainer (#42): once the current profile's window is in front, Side Tabs closes that
/// window instead, while it's still untouched. It never closes any other window it didn't open.
nonisolated enum DockIconBlankWindow {
    /// What happens to the window the Dock icon brought out.
    enum Verdict: Equatable, Sendable {
        case close
        /// Minimized, as any other profile's window: with why it wasn't closed, for the log.
        case keep(Reason)
    }

    enum Reason: String, Equatable, Sendable {
        case onList = "it's one Side Tabs minimized"
        case notNew = "it didn't appear on the click"
        case noReport = "its profile's copy hasn't reported it"
        case unclear = "its profile's copy reports more than one new window"
        case severalTabs = "it has more than one tab"
        case loading = "a page is loading in it"
        case notBlank = "a page is open in it"
    }

    /// How long after the click a window can appear and count as the click's doing (and how long before, for a
    /// click reported late).
    static let appearedWithin: TimeInterval = DockIconRule.clickWindow
    /// How long to wait, once the current profile's window is in front, for the window's copy to report it.
    static let reportWait: TimeInterval = 1

    /// Whether a tab's address is Safari's blank Start Page (or an empty page): no page loaded. Addresses, not
    /// titles, which are translated.
    static func isBlank(url: String?) -> Bool {
        guard let url, !url.isEmpty else { return true }
        return url == "about:blank" || url.hasPrefix("favorites:")
    }

    /// Untouched, as the window's copy reports it: one tab, on the Start Page, with no page loading.
    static func isUntouched(_ window: BrowserWindow) -> Bool {
        verdict(of: window) == .close
    }

    private static func verdict(of window: BrowserWindow) -> Verdict {
        // Reported before its tab was: not reported yet, as far as this goes.
        guard let tab = window.tabs.first else { return .keep(.noReport) }
        guard window.tabs.count == 1 else { return .keep(.severalTabs) }
        if tab.loading { return .keep(.loading) }
        return isBlank(url: tab.url) ? .close : .keep(.notBlank)
    }

    /// What happens to the window the Dock icon brought out, once the current profile's window is in front.
    /// Closed only when it isn't on the list, it appeared on the click (`createdAt`, from Safari's window-created
    /// notification, against `clickAt`), and its copy reports it untouched: of the copy's windows that weren't
    /// there before the click (`newWindows`; nil without a live copy), it's the only one, with one tab, on the
    /// Start Page, nothing loading. Anything else, or anything unclear, and it's minimized as before.
    static func verdict(onList: Bool, createdAt: Date?, clickAt: Date, newWindows: [BrowserWindow]?) -> Verdict {
        if onList { return .keep(.onList) }
        guard let createdAt else { return .keep(.notNew) }
        let after = createdAt.timeIntervalSince(clickAt)
        guard after >= -DockIconRule.lateClick, after <= appearedWithin else { return .keep(.notNew) }
        guard let newWindows, !newWindows.isEmpty else { return .keep(.noReport) }
        guard newWindows.count == 1 else { return .keep(.unclear) }
        return verdict(of: newWindows[0])
    }

    // MARK: - Right before the close (#56)

    /// What happens to the window, on the main thread, once the copy's verdict is `.close`.
    enum BeforeClose: Equatable, Sendable {
        /// The look on the reader's queue decides.
        case look
        /// It's the window in front: the user picked it, and the copy's report is older than that. It stays open, and
        /// its change of profile's sweep does the rest.
        case leaveOpen
        /// The current profile has changed since the switch: no close. It's minimized, as any other profile's window
        /// in a normal change of profile, since sweeps spared it while it was the candidate (#56 review).
        case minimize
    }

    /// `switchInFlight`: a switch is on its way, so the tracker's window in front says nothing yet; the user has moved
    /// on, and the window is minimized as in that change of profile (#56 review).
    static func beforeClose(candidate: Int, front: Int?, currentAtSwitch: UUID?, currentNow: UUID?, switchInFlight: Bool = false) -> BeforeClose {
        if switchInFlight { return .minimize }
        if candidate == front { return .leaveOpen }
        return currentAtSwitch == currentNow ? .look : .minimize
    }

    /// What the window looks like through Accessibility right before the close, read when its turn on the reader's
    /// queue comes: the copy's report may be older than what the user has done since. Never the address field's text.
    struct Look: Equatable, Sendable {
        var isMinimized = false
        var isFullScreen = false
        /// Safari's main or focused window: the user picked it.
        var isMain = false
        var isFocused = false
        /// The tab bar's tab buttons, nil when the window has no tab bar (the separate tab layout hides it for a lone
        /// tab).
        var tabCount: Int?
        /// The address field is empty: nothing typed and no page's address. Nil when it wasn't found or Safari didn't
        /// give its value.
        var addressFieldIsEmpty: Bool?

        init(isMinimized: Bool = false, isFullScreen: Bool = false, isMain: Bool = false, isFocused: Bool = false, tabCount: Int?, addressFieldIsEmpty: Bool?) {
            self.isMinimized = isMinimized
            self.isFullScreen = isFullScreen
            self.isMain = isMain
            self.isFocused = isFocused
            self.tabCount = tabCount
            self.addressFieldIsEmpty = addressFieldIsEmpty
        }
    }

    /// Why the look keeps the window, for the log.
    enum LookReason: String, Equatable, Sendable {
        case noAnswer = "Safari didn't answer for it"
        case notOpen = "it's minimized or in full screen"
        case front = "it's Safari's main or focused window"
        case severalTabs = "its tab bar has more than one tab"
        case noTabButtons = "its tab bar shows no tab"
        case tabsUnclear = "it shows no tab bar, and its copy doesn't say it has one tab"
        case addressField = "its address field isn't empty, or wasn't found"
    }

    /// Whether the look lets the window close: an open window that isn't Safari's main or focused one, with one tab (a
    /// tab bar with exactly one tab button; no tab bar counts as one only when its copy says one, `copyTabCount`), and
    /// an empty address field. Text
    /// typed there and not submitted is something in the window. Nil `look`: Safari didn't answer. When in doubt, the
    /// window is minimized, never closed (#56).
    static func lookKeeps(_ look: Look?, copyTabCount: Int?) -> LookReason? {
        guard let look else { return .noAnswer }
        if look.isMinimized || look.isFullScreen { return .notOpen }
        if look.isMain || look.isFocused { return .front }
        if let tabs = look.tabCount {
            if tabs > 1 { return .severalTabs }
            // A tab bar whose buttons weren't read: when in doubt, minimize.
            if tabs < 1 { return .noTabButtons }
        } else if copyTabCount != 1 {
            return .tabsUnclear
        }
        guard look.addressFieldIsEmpty == true else { return .addressField }
        return nil
    }
}

// MARK: - Remembering the list

/// The list of windows Side Tabs minimized, beside profiles.json, written whenever it changes. No titles,
/// names or URLs: window numbers, UUIDs and Side Tabs' own profile ids.
///
/// Quitting Side Tabs never brings windows back, and neither does an update, a crash or logging out:
/// turning the setting off is the way. So the list is matched again when Side Tabs starts.
nonisolated struct MinimizedWindowsFile: Codable, Equatable {
    /// The Safari whose window numbers the list has.
    var safariProcessIdentifier: Int32?
    /// The current profile (`SafariProfile.id`).
    var currentProfile: UUID?
    var windows: [MinimizedWindow]

    private enum CodingKeys: String, CodingKey {
        case safariProcessIdentifier, currentProfile, windows
    }

    init(safariProcessIdentifier: Int32?, currentProfile: UUID?, windows: [MinimizedWindow]) {
        self.safariProcessIdentifier = safariProcessIdentifier
        self.currentProfile = currentProfile
        self.windows = windows
    }

    /// Key by key and window by window (#59): a window this build can't read is left out, the others kept. What's
    /// left out is noted in the read's report (`SavedFile`).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let report = decoder.savedFileReport
        safariProcessIdentifier = container.lenient(Int32.self, forKey: .safariProcessIdentifier, report: report)
        currentProfile = container.lenient(UUID.self, forKey: .currentProfile, report: report)
        windows = container.lenientList(MinimizedWindow.self, forKey: .windows, report: report) ?? []
        report?.noteCount("windows", windows.count)
    }

    /// Every key, every time (#59): what isn't known is null rather than left out.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(safariProcessIdentifier, forKey: .safariProcessIdentifier)
        try container.encode(currentProfile, forKey: .currentProfile)
        try container.encode(windows, forKey: .windows)
    }

    var list: MinimizedList { MinimizedList(windows) }

    static var defaultURL: URL {
        ProfilesFile.defaultURL.deletingLastPathComponent().appending(path: "minimized-windows.json")
    }

    /// The saved list, read leniently, or nil if there's no file or it can't be read. A file read with anything left
    /// out, or not at all, is copied aside before the first save over it (`SavedFile`).
    static func load(from url: URL) -> MinimizedWindowsFile? {
        SavedFile.load(MinimizedWindowsFile.self, from: url).value
    }

    static func save(_ file: MinimizedWindowsFile, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try SavedFile.write(encoder.encode(file), to: url)
    }
}
