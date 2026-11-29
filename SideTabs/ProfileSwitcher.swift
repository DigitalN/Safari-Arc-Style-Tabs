import AppKit
@preconcurrency import ApplicationServices
import os

/// Switches Safari to another profile in place, opens Settings at Profiles, and takes the user to a
/// profile's extensions, all through Accessibility and off the main thread (#33, measured in #28).
///
/// A switch brings the profile's most recently used window forward in exactly the docked window's
/// spot: while it's still behind, it gets the docked window's frame, then it's raised and made main,
/// and Safari is activated (8–115 ms in #28). The old window stays open behind it, and the sidebar
/// follows on its own. A profile with no window gets one from File → New Window, which works for
/// every profile, including ones where Side Tabs is off; the new window gets the frame as soon as it
/// appears (about 0.5–0.8 s).
///
/// With "Minimize other profiles' windows" on (#42), the target is chosen with the list of windows Side
/// Tabs minimized (ProfileRules.switchTarget), and once it's Safari's main window, with no delay, the
/// windows left behind are minimized and the profile's other windows come back behind it
/// (WindowMinimizer). Not before: that would show the empty desktop for a moment, and Safari answers
/// Accessibility on its main thread, so a minimize sent first could hold up the raise.
///
/// Runs on ProfileReader's queue, so it uses what the reader keeps (each window's profile, the menu).
nonisolated final class ProfileSwitcher: @unchecked Sendable {
    enum Outcome: Sendable {
        /// The profile's window, `window`, was brought forward and was Safari's main window this many ms
        /// after the click. `bounceUntil`: the window docked at the click came back in front meanwhile (the click
        /// bringing Safari forward with it), and the switch raised its window over it once more; a return to it docked
        /// before then is that bounce, not the user (MinimizeRules.bounceUntil, #55 review). Nil otherwise.
        case raised(milliseconds: Int, minimized: Bool, window: Int, bounceUntil: Date?)
        /// A new window, `window`, was opened for the profile; it appeared this many ms after the click.
        case opened(milliseconds: Int, window: Int)
        /// File → New Window has no item for the profile: the list is out of date.
        case menuOutOfDate
        /// A newer switch was asked for before this one was done.
        case superseded
        case failed(String)
    }

    /// What a switch needs, gathered on the main thread at the click.
    struct Request: @unchecked Sendable {
        let application: AXUIElement
        let processIdentifier: pid_t
        let profile: SafariProfile
        /// Its position in File → New Window.
        let position: Int
        /// The docked window's frame (AX coordinates), which the window brought forward gets. Nil when
        /// it isn't known, or the docked window is full screen.
        let frame: CGRect?
        /// Which profile a window belongs to, from its toolbar and title (ProfileRules.resolve, with
        /// what the app knew at the click).
        let resolve: ProfileResolver
        /// "Minimize other profiles' windows" (#42): the sweep to run once the window is Safari's main
        /// window, and the generation it was asked for in. Nil with the setting off.
        var sweep: WindowMinimizer.Sweep? = nil
        var sweepGeneration = 0
        /// Told which window the switch picked, before it's brought forward, so the sidebar can show that
        /// window while it comes back from the Dock (#44). Runs on the reader's queue.
        var onTarget: (@Sendable (TargetChoice) -> Void)? = nil
        /// A swipe's switch (#72): the active tab's title of the window its page showed. The switch brings forward
        /// the profile's window Safari titles after it (ProfileRules.switchTarget). Nil for every other switch.
        var pageTitle: String? = nil
        /// The window the tracker docked to at the click (#55). Right after the click it may come back to the front
        /// (the click brings Safari forward with it), and the target is raised again over it; any other window
        /// coming to the front is the user's, and the switch gives way to it.
        var dockedAtClick: Int? = nil
    }

    /// The window a switch picked, before it's brought forward (#44).
    struct TargetChoice: @unchecked Sendable {
        /// Nil when the profile has no window and one is opened from File → New Window.
        let window: AXUIElement?
        /// Safari's title for it. Never logged.
        let title: String?
        let isMinimized: Bool
        /// How many of Safari's browser windows are the profile's.
        let profileWindowCount: Int
    }

    private let reader: ProfileReader
    private let minimizer: WindowMinimizer
    private var query: AXQuery { reader.query }
    private let latest = OSAllocatedUnfairLock(initialState: 0)
    /// Switches asked for whose work hasn't started on the reader's queue yet: background reads queued before them
    /// step aside meanwhile (#51).
    private let pending = OSAllocatedUnfairLock(initialState: 0)
    private let log = Logger(subsystem: SideTabsBridge.appBundleIdentifier, category: "profiles")

    /// Whether a switch is waiting for the reader's queue. Any thread.
    var hasPendingSwitch: Bool { pending.withLock { $0 } > 0 }

    /// How long to wait for a window opened from the menu to appear.
    private static let newWindowWait: TimeInterval = 3
    /// How long to wait for a raised window to become Safari's main window before raising it again.
    private static let mainWindowWait: TimeInterval = 0.4
    /// How much longer for a window that was minimized: it plays the un-minimize animation, which apps
    /// can't skip or shorten (#42). An unknown the live test settles.
    static let unminimizeAllowance: TimeInterval = 0.6

    init(reader: ProfileReader, minimizer: WindowMinimizer) {
        self.reader = reader
        self.minimizer = minimizer
    }

    // MARK: - Switching

    /// Switches to `request.profile`. `completion` runs on a background queue.
    func switchTo(_ request: Request, clickAt: Date, then completion: @escaping @Sendable (Outcome) -> Void) {
        let generation = latest.withLock { value -> Int in
            value += 1
            return value
        }
        pending.withLock { $0 += 1 }
        reader.queue.async { [self] in
            pending.withLock { $0 -= 1 }
            let isStale = { [latest] in latest.withLock { $0 } != generation }
            guard !isStale() else {
                completion(.superseded)
                return
            }
            let windows = reader.windows(application: request.application)
            // A window still on its way into the Dock counts as minimized, and one on its way out as open (#51).
            let minimized = Dictionary(windows.map { ($0.number, minimizer.settledMinimized($0.number, reported: $0.isMinimized)) },
                                       uniquingKeysWith: { first, _ in first })
            let facts = windows.map {
                WindowFacts(number: $0.number, profile: request.resolve($0.toolbar, $0.title, number: $0.number), isMinimized: minimized[$0.number] ?? $0.isMinimized, title: $0.title)
            }
            let list = minimizer.list
            let target = ProfileRules.switchTarget(for: request.profile.id, among: facts, pageTitle: request.pageTitle,
                                                   profileName: request.profile.name,
                                                   usedLast: list.usedLast(in: request.profile.id), listed: list.numbers)
            let chosen = target.flatMap { target in windows.first { $0.number == target.number } }
            let chosenMinimized = chosen.map { minimized[$0.number] ?? $0.isMinimized } ?? false
            request.onTarget?(TargetChoice(
                window: chosen?.element, title: chosen?.title, isMinimized: chosenMinimized,
                profileWindowCount: facts.filter { $0.profile == .profile(request.profile.id) }.count
            ))
            let outcome: Outcome
            let front: Int?
            if let window = chosen {
                outcome = bringForward(window, minimized: chosenMinimized, request: request, clickAt: clickAt, isStale: isStale)
                front = window.number
            } else {
                (outcome, front) = openWindow(request, clickAt: clickAt, generation: generation, isStale: isStale)
            }
            completion(outcome)
            sweepAfter(outcome, front: front, request: request)
        }
    }

    /// Once the profile's window is Safari's main window: the windows left behind are minimized, and the
    /// profile's other windows come back behind it. After a switch that didn't get that far, SafariProfiles
    /// sweeps for whatever ended up in front.
    private func sweepAfter(_ outcome: Outcome, front: Int?, request: Request) {
        guard var sweep = request.sweep else { return }
        switch outcome {
        case .raised, .opened:
            sweep.front = front
            // The window docked at the click coming back in front before the switch's window landed (or tracked a
            // moment after) is the click's doing when the switch raised its window again over it: not the user's click
            // (#55 review). After that, or after a switch that didn't raise again, any return is the user's.
            if case .raised(_, _, _, let until) = outcome {
                sweep.ignoresReturnsUntil = until
            }
            minimizer.sweep(sweep, generation: request.sweepGeneration)
        case .menuOutOfDate, .superseded, .failed:
            break
        }
    }

    /// `minimized`: the window is in the Dock or on its way there (#51), and is brought back.
    private func bringForward(_ window: SafariWindowInfo, minimized: Bool, request: Request, clickAt: Date, isStale: () -> Bool) -> Outcome {
        // A newer switch was asked for while the windows were read: don't bring this one's window back from the Dock
        // only for the newer sweep to minimize it again, or for it to land in front first (#58).
        guard !isStale() else { return .superseded }
        query.clearTimedOut()
        let frame = window.isFullScreen ? nil : request.frame
        if minimized {
            // Into place, not where it was before it was minimized: the frame before and after, in
            // case Safari ignores one made while the window is in the Dock.
            if let frame { setFrame(frame, of: window.element) }
            // With the short timeout: the switch doesn't wait for the animation (#51). Also when Safari still
            // reports the window open, on its way into the Dock: the set brings it back.
            let error = minimizer.unminimize(window.element, number: window.number, application: request.application)
            minimizer.broughtBack(window.number, element: window.element, profile: request.profile.id, confirmed: error == .success)
        }
        if let frame { setFrame(frame, of: window.element) }
        guard !isStale() else { return .superseded }
        raise(window.element, application: request.application)
        activate(request.processIdentifier)
        let wait = Self.mainWindowWait * 2 + (minimized ? Self.unminimizeAllowance : 0)
        var result = waitUntilMain(window, request: request, within: wait, isStale: isStale)
        if case .timedOut = result, minimized, minimizer.isMinimizedNow(window.element) == true {
            // Safari may never carry an un-minimize out (the 1.4.2 live test): once more, and wait again.
            log.notice("the switch's window \(window.number) is still in the Dock: bringing it back once more")
            _ = minimizer.unminimize(window.element, number: window.number, application: request.application)
            raise(window.element, application: request.application)
            result = waitUntilMain(window, request: request, within: wait, isStale: isStale)
        }
        switch result {
        case .main(let raisedAgain):
            if minimized {
                minimizer.switchLanded(window.number)
            }
            return .raised(milliseconds: milliseconds(since: clickAt), minimized: minimized, window: window.number,
                           bounceUntil: MinimizeRules.bounceUntil(raisedAgain: raisedAgain, landedAt: Date()))
        case .stale:
            if minimized { minimizer.switchEnded(window.number, element: window.element, how: .superseded) }
            return .superseded
        case .lost:
            if minimized { minimizer.switchEnded(window.number, element: window.element, how: .lost) }
            return .failed("another window came to the front: the user's click wins")
        case .timedOut:
            if minimized { minimizer.switchEnded(window.number, element: window.element, how: .timedOut) }
            return .failed(query.timedOut ? "Safari didn't answer in time" : "the window didn't become Safari's main window")
        }
    }

    /// File → New Window in the request's profile, and nothing more: no window is brought forward in its place and
    /// nothing is minimized (the import from Arc's new profiles, #87). Safari is brought forward once the item is
    /// pressed. Nothing waits for the window on the reader's queue, so a switch asked for meanwhile isn't held up; the
    /// import gives up on a window that never shows. `completion` runs on a background queue with whether the item was
    /// pressed.
    func openNewWindow(_ request: Request, then completion: @escaping @Sendable (Bool) -> Void) {
        reader.queue.async { [self] in
            if let failure = pressNewWindowItem(request) {
                log.notice("no new window for profile \(request.position): \(String(describing: failure), privacy: .public)")
                completion(false)
                return
            }
            activate(request.processIdentifier)
            completion(true)
        }
    }

    /// Presses the profile's File → New Window item, reading the menu again if it has changed. Nil once pressed.
    private func pressNewWindowItem(_ request: Request) -> Outcome? {
        var item = ProfileTree.newWindowItem(for: request.profile, at: request.position, among: reader.newWindowItems)
        if item == nil {
            _ = reader.readMenu(application: request.application)
            item = ProfileTree.newWindowItem(for: request.profile, at: request.position, among: reader.newWindowItems)
        }
        guard let item else { return .menuOutOfDate }
        query.clearTimedOut()
        guard query.perform(item.element, kAXPressAction) != .success else { return nil }
        // The menu has changed since it was read (Safari keeps its items for a launch, but a profile added or removed
        // rebuilds them): read it again and press once more.
        _ = reader.readMenu(application: request.application)
        guard let again = ProfileTree.newWindowItem(for: request.profile, at: request.position, among: reader.newWindowItems) else {
            return .menuOutOfDate
        }
        return query.perform(again.element, kAXPressAction) == .success ? nil : .failed("pressing File → New Window failed")
    }

    /// Opens a window for the profile; with the outcome, the new window's number.
    private func openWindow(_ request: Request, clickAt: Date, generation: Int, isStale: () -> Bool) -> (Outcome, Int?) {
        let before = reader.windowNumbers(application: request.application)
        guard !isStale() else { return (.superseded, nil) }
        if let failure = pressNewWindowItem(request) {
            return (failure, nil)
        }
        let deadline = Date().addingTimeInterval(Self.newWindowWait)
        while Date() < deadline {
            if isStale() { return (.superseded, nil) }
            for element in query.elements(request.application, kAXWindowsAttribute) {
                guard let number = reader.number(of: element), !before.contains(number) else { continue }
                let appeared = milliseconds(since: clickAt)
                // Side Tabs' doing, for a while: if the user's click wins over this switch, the window's coming to the
                // front afterwards isn't a change of profile (review of fdb7246, 2a).
                minimizer.switchOpened(number, profile: request.profile.id)
                activate(request.processIdentifier)
                if let frame = request.frame {
                    setFrame(frame, of: element)
                    settle(element, at: frame, generation: generation)
                }
                return (.opened(milliseconds: appeared, window: number), number)
            }
            usleep(15_000)
        }
        return (.failed("no new window within \(Int(Self.newWindowWait)) s"), nil)
    }

    // MARK: - Settings

    /// Opens Safari's Settings at Profiles, through Safari → Manage Profiles… `completion` runs on a
    /// background queue with whether the item was pressed.
    func openManageProfiles(application: AXUIElement, processIdentifier: pid_t, then completion: @escaping @Sendable (Bool) -> Void) {
        reader.queue.async { [self] in
            completion(pressManageProfiles(application: application, processIdentifier: processIdentifier))
        }
    }

    /// Takes the user to a profile's extensions, where they turn Side Tabs on: Manage Profiles…,
    /// then the profile's row, then its Extensions tab. Never the checkbox: a scripted tick makes
    /// Safari ask for Touch ID (#28). Not for the default profile, which has no Extensions tab there.
    /// `completion` runs on a background queue with what went wrong, if anything.
    /// A switch asked for meanwhile interrupts it (#51): it looks for Settings for up to 4 s on the reader's queue.
    func showExtensions(of profile: SafariProfile, position: Int, profileCount: Int, application: AXUIElement, processIdentifier: pid_t, then completion: @escaping @Sendable (String?) -> Void) {
        let started = latest.withLock { $0 }
        reader.queue.async { [self] in
            let interrupted = { [latest] in latest.withLock { $0 } != started }
            guard pressManageProfiles(application: application, processIdentifier: processIdentifier) else {
                completion("Manage Profiles… not found")
                return
            }
            // Settings appears about 440 ms after the press (#28).
            var pane: AXProfileNode?
            let deadline = Date().addingTimeInterval(3)
            while pane == nil, Date() < deadline {
                if interrupted() {
                    completion("a switch was asked for while Settings opened")
                    return
                }
                query.clearTimedOut()
                for element in query.elements(application, kAXWindowsAttribute) {
                    if let found = ProfileTree.profilesPane(in: AXProfileNode(element, query: query)) {
                        pane = found
                        break
                    }
                }
                if pane == nil { usleep(20_000) }
            }
            guard let pane else {
                completion("Settings didn't show Profiles within 3 s")
                return
            }
            guard let table = ProfileTree.profilesTable(in: pane) else {
                completion("no list of profiles in Settings")
                return
            }
            let rows = query.elements(table.element, kAXRowsAttribute)
            guard let row = Self.row(for: profile, position: position, profileCount: profileCount, rows: rows, name: rowName) else {
                completion("no row for the profile among \(rows.count)")
                return
            }
            if query.set(row, kAXSelectedAttribute, kCFBooleanTrue) != .success {
                query.set(table.element, kAXSelectedRowsAttribute, [row] as CFArray)
            }
            // The tabs belong to the selected profile, so look for them once the row is selected.
            var tabs: [AXProfileNode] = []
            let tabsDeadline = Date().addingTimeInterval(1)
            repeat {
                usleep(30_000)
                if interrupted() {
                    completion("a switch was asked for while the profile's tabs appeared")
                    return
                }
                tabs = ProfileTree.profileTabs(in: pane)
            } while tabs.count <= ProfileTree.extensionsTabIndex && Date() < tabsDeadline
            guard tabs.count > ProfileTree.extensionsTabIndex else {
                completion("the profile has no Extensions tab")
                return
            }
            let error = query.perform(tabs[ProfileTree.extensionsTabIndex].element, kAXPressAction)
            completion(error == .success ? nil : "pressing the Extensions tab failed (\(error.rawValue))")
        }
    }

    /// The row for `profile` in Settings → Profiles, which lists profiles in Safari's order. By
    /// position when the list is as long as the menu; otherwise the one row with the profile's name.
    private static func row(for profile: SafariProfile, position: Int, profileCount: Int, rows: [AXUIElement], name: (AXUIElement) -> String?) -> AXUIElement? {
        if rows.count == profileCount, rows.indices.contains(position) {
            return rows[position]
        }
        let named = rows.filter { name($0).map { ProfileIdentifiers.sameName($0, profile.name) } ?? false }
        return named.count == 1 ? named[0] : nil
    }

    /// The name in a row of Settings → Profiles: its text field's value. Never logged.
    private func rowName(_ row: AXUIElement) -> String? {
        for cell in query.elements(row, kAXChildrenAttribute) {
            for child in query.elements(cell, kAXChildrenAttribute) where query.string(child, kAXRoleAttribute) == kAXTextFieldRole {
                return query.string(child, kAXValueAttribute)
            }
        }
        return nil
    }

    private func pressManageProfiles(application: AXUIElement, processIdentifier: pid_t) -> Bool {
        query.clearTimedOut()
        guard let item = reader.manageProfiles(application: application) else { return false }
        guard query.perform(item, kAXPressAction) == .success else { return false }
        activate(processIdentifier)
        return true
    }

    // MARK: - Steps

    /// Position, size, position: shrinking can be blocked until the window has moved, and a
    /// constrained resize can nudge the origin (the same as SafariWindowReader.setFrame).
    private func setFrame(_ frame: CGRect, of window: AXUIElement) {
        var position = frame.origin
        var size = frame.size
        guard let positionValue = AXValueCreate(.cgPoint, &position), let sizeValue = AXValueCreate(.cgSize, &size) else { return }
        query.set(window, kAXPositionAttribute, positionValue)
        query.set(window, kAXSizeAttribute, sizeValue)
        query.set(window, kAXPositionAttribute, positionValue)
    }

    /// A new window opens at Safari's default frame, and the sidebar docks to it and may move it out
    /// of its way (DockController.makeRoom) from what it read before the frame above was set. Looks
    /// twice more, a quarter of a second apart, and puts it back if it was moved. Each look is a work item
    /// of its own, so nothing waits behind the switch meanwhile (#51); a newer switch stops them.
    private func settle(_ window: AXUIElement, at frame: CGRect, generation: Int, looks: Int = 2) {
        guard looks > 0 else { return }
        reader.queue.asyncAfter(deadline: .now() + 0.25) { [self] in
            guard latest.withLock({ $0 }) == generation, let current = currentFrame(of: window) else { return }
            if abs(current.minX - frame.minX) > 1 || abs(current.minY - frame.minY) > 1
                || abs(current.width - frame.width) > 1 || abs(current.height - frame.height) > 1 {
                setFrame(frame, of: window)
            }
            settle(window, at: frame, generation: generation, looks: looks - 1)
        }
    }

    private func currentFrame(of window: AXUIElement) -> CGRect? {
        guard let positionValue = query.value(window, kAXPositionAttribute),
              let sizeValue = query.value(window, kAXSizeAttribute) else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position), AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func raise(_ window: AXUIElement, application: AXUIElement) {
        query.perform(window, kAXRaiseAction)
        query.set(window, kAXMainAttribute, kCFBooleanTrue)
        query.set(application, kAXFrontmostAttribute, kCFBooleanTrue)
    }

    /// Safari is usually in front already: the click brought it forward.
    private func activate(_ processIdentifier: pid_t) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                _ = NSRunningApplication(processIdentifier: processIdentifier)?.activate(from: .current, options: [])
            }
        }
    }

    private enum MainWait {
        case main(raisedAgain: Bool)
        case stale
        /// Another window than the target or the one docked at the click came to the front: the user's (#55).
        case lost
        case timedOut
    }

    /// Waits for `window` to be Safari's main window. When the window docked at the click comes back to the front
    /// (the click itself brings it forward, from another queue), the target is raised over it once more, right away
    /// (#55); any other window coming to the front is the user's click, which wins.
    private func waitUntilMain(_ window: SafariWindowInfo, request: Request, within wait: TimeInterval, isStale: () -> Bool) -> MainWait {
        let deadline = Date().addingTimeInterval(wait)
        var raisedAgain = false
        var raisedOverLandings: Set<Int> = []
        repeat {
            query.clearTimedOut()
            if let main = query.element(request.application, kAXMainWindowAttribute), let number = reader.number(of: main) {
                // A window Side Tabs brought back for an earlier sweep, landing meanwhile, is no click (live test, 16:30).
                let isLanding = number != request.dockedAtClick && minimizer.landing(number) != nil
                switch ProfileRules.switchWait(main: number, target: window.number, dockedAtClick: request.dockedAtClick, raisedAgain: raisedAgain,
                                               mainIsLanding: isLanding, raisedOverLanding: raisedOverLandings.contains(number)) {
                case .landed:
                    return .main(raisedAgain: raisedAgain)
                case .raiseAgain:
                    if isLanding {
                        raisedOverLandings.insert(number)
                        log.notice("window \(number), which Side Tabs brought back for an earlier change, came up during the switch: raising the switch's window over it")
                    } else {
                        raisedAgain = true
                    }
                    raise(window.element, application: request.application)
                case .wait:
                    break
                case .lost:
                    return .lost
                }
            }
            if isStale() { return .stale }
            usleep(8_000)
        } while Date() < deadline
        return .timedOut
    }

    private func milliseconds(since date: Date) -> Int {
        Int(Date().timeIntervalSince(date) * 1000)
    }
}
