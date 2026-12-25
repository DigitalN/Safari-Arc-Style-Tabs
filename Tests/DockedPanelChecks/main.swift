import CoreGraphics
import Foundation

// Checks for keeping the docked sidebar beside Safari's window without redoing work on every move
// (DockedPanelRules.swift, #85): when the panel's shadow is worked out again, when ordering it behind
// Safari's window again can be skipped, and that a drag of Safari's window checks the order only once it
// settles. And that the sidebar is back behind Safari's window within a frame of Safari bringing its windows
// forward after a switch to it, not at the periodic look 1.2 s later. And that Safari makes room for the sidebar and
// has it back, however quickly the sidebar is turned on and off (#112). What the window server does with them needs
// the running app.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

// MARK: - The shadow

do {
    let docked = PanelShadowShape(size: CGSize(width: 288, height: 900), attached: true, scale: 2)
    check(DockedPanelRules.needsNewShadow(docked, last: nil), "the first time the panel is placed")
    check(!DockedPanelRules.needsNewShadow(docked, last: docked), "not when only its position changed: a move while Safari's window is dragged")

    var taller = docked
    taller.size.height = 901
    check(DockedPanelRules.needsNewShadow(taller, last: docked), "when Safari's window gets taller")
    var wider = docked
    wider.size.width = 320
    check(DockedPanelRules.needsNewShadow(wider, last: docked), "when the sidebar gets wider")

    var floating = docked
    floating.attached = false
    check(DockedPanelRules.needsNewShadow(floating, last: docked), "when it goes from attached to floating, at the same size: the corner fills go")
    check(DockedPanelRules.needsNewShadow(docked, last: floating), "and back")

    var otherDisplay = docked
    otherDisplay.scale = 1
    check(DockedPanelRules.needsNewShadow(otherDisplay, last: docked), "when it moves to a display with another scale")
}

// MARK: - Ordering behind Safari's window

do {
    let safari = 410, panel = 77, mail = 520, finder = 9, menuBar = 3
    check(DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: [menuBar, safari, panel, mail, finder]),
          "directly behind Safari's window: nothing to do")
    check(DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: [menuBar, mail, safari, panel]),
          "with another app's window in front of both, and the panel at the back")
    check(!DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: [menuBar, safari, mail, panel, finder]),
          "another app's window between them: ordered again")
    check(!DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: [menuBar, panel, safari, mail]),
          "in front of Safari's window (a click on it brings it forward): ordered again")
    check(!DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: [menuBar, safari, 411, panel]),
          "another of Safari's windows between them: ordered again")
    check(!DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: [menuBar, safari, mail]),
          "the panel not on screen")
    check(!DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: [menuBar, panel, mail]),
          "Safari's window not on screen")
    check(!DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: [menuBar, safari]),
          "Safari's window at the back")
    check(!DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: []),
          "no list from the window server")
}

// MARK: - While Safari's window is dragged

do {
    var rule = PanelOrderingRule()
    check(rule.layout(panelVisible: true, dragging: false) == .check, "a layout that isn't a drag checks the windows' order")
    check(rule.settled() == .skip, "and a move that settles without a drag doesn't check again")

    // A drag: many moves with the button held, then the mouse-up.
    var drag = rule
    for _ in 0..<50 {
        check(drag.layout(panelVisible: true, dragging: true) == .skip, "a move during a drag neither checks nor re-orders")
    }
    check(drag.settled() == .check, "the drag settling checks the order once")
    check(drag.settled() == .skip, "and only once")

    // Something else lays the sidebar out during the drag: Safari activated, its window focused.
    var interrupted = PanelOrderingRule()
    _ = interrupted.layout(panelVisible: true, dragging: true)
    check(interrupted.layout(panelVisible: true, dragging: false) == .check, "a focus change during a drag still checks")
    check(interrupted.settled() == .skip, "and then the drag's end has nothing left to check")
    _ = interrupted.layout(panelVisible: true, dragging: true)
    check(interrupted.settled() == .check, "unless the drag moved Safari's window again after it")

    // The panel isn't on screen: shown again, or ordered out to come to the Space being shown.
    var hidden = PanelOrderingRule()
    check(hidden.layout(panelVisible: false, dragging: false) == .order, "a panel that isn't on screen is ordered in")
    check(hidden.layout(panelVisible: false, dragging: true) == .order, "even during a drag")
    check(hidden.settled() == .skip, "after which the drag's end has nothing to check")
}

// What a settled check does with the windows' order: re-orders only when something is between them.
do {
    let safari = 410, panel = 77, mail = 520
    var rule = PanelOrderingRule()
    _ = rule.layout(panelVisible: true, dragging: true)
    let afterDrag = rule.settled()
    func reorders(_ frontToBack: [Int]) -> Bool {
        afterDrag == .order || afterDrag == .check && !DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: frontToBack)
    }
    check(!reorders([safari, panel, mail]), "after a drag, a panel still directly behind isn't ordered again")
    check(reorders([safari, mail, panel]), "a window that came between them during the drag puts it back")
}

// MARK: - After Safari comes to the front (#102)

// What a real switch to Safari did, timed on the maintainer's Mac: macOS announced the activation at 0, the layout
// that follows it checked the order 65 ms later, and only then, at 72 ms, did the window server bring Safari's window
// forward, past the app that had been in front. The layout found the panel still directly behind Safari's window
// (both behind that app) and left it, so that app's window covered the sidebar until the dock's periodic look, 1.2 s
// in. Played here against a stand-in for the window server: when the panel is directly behind Safari's window again.
func whenSidebarRight(raisedAt raise: TimeInterval, before: [Int], after: [Int], followUp: Bool = true,
                      leaveAt: TimeInterval? = nil) -> TimeInterval? {
    let safari = 410, panel = 77
    var stack = before
    var raised = false
    var rule = PanelOrderingFollowUp()
    if followUp { rule.start(now: 0) }
    // Every moment something looks at the order, in time order: the activation's layout, each frame of the
    // follow-up, and the periodic look.
    var moments: [(TimeInterval, String)] = [(0.065, "layout"), (1.2, "look"), (2.2, "look")]
    var t = PanelOrderingFollowUp.interval
    while t < 2.5 {
        moments.append((t, "frame"))
        t += PanelOrderingFollowUp.interval
    }
    moments.sort { $0.0 < $1.0 }
    for (time, kind) in moments {
        if !raised && time >= raise {
            raised = true
            // The window server keeps the panel where it was in the list and moves Safari's windows forward.
            let panelWasThere = stack.contains(panel)
            stack = after.filter { $0 != panel || panelWasThere }
            if !panelWasThere { stack.append(panel) }
            if DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: stack) { return time }
        }
        let safariInFront = leaveAt.map { time < $0 } ?? true
        let checks = kind != "frame" || rule.tick(now: time, safariInFront: safariInFront, docked: true)
        guard checks, safariInFront else { continue }
        // The layout and the look order it whenever it isn't directly behind; the follow-up waits for Safari's window.
        let reorders = kind == "frame"
            ? DockedPanelRules.followUpReorders(panel: panel, window: safari, frontToBack: stack)
            : !DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: stack)
        if reorders, let index = stack.firstIndex(of: safari) {
            stack.removeAll { $0 == panel }
            stack.insert(panel, at: index + 1)
        }
        if raised && DockedPanelRules.isDirectlyBehind(panel: panel, window: safari, frontToBack: stack) {
            return time
        }
    }
    return nil
}

do {
    let safari = 410, claude = 300, menuBar = 3, otherSafari = 411, finder = 9, finder2 = 10, panel = 77
    let frame = PanelOrderingFollowUp.interval

    // Without the follow-up (as before): only the periodic look puts it right.
    let before = whenSidebarRight(raisedAt: 0.072, before: [menuBar, claude, safari, panel], after: [menuBar, safari, claude, panel], followUp: false)
    check(before == 1.2, "without checking again, the sidebar stays covered until the periodic look (got \(before ?? -1))")

    // ⌘Tab back to Safari from a window that covers the sidebar.
    let cmdTab = whenSidebarRight(raisedAt: 0.072, before: [menuBar, claude, safari, panel], after: [menuBar, safari, claude, panel])
    check(cmdTab.map { $0 - 0.072 <= frame + 0.0001 } == true,
          "⌘Tab: the sidebar is directly behind Safari's window within a frame of Safari bringing it forward (got \(cmdTab ?? -1))")

    // ⌘Tab brings Safari's other windows forward too (another profile's), in front of the other app's.
    let allWindows = whenSidebarRight(raisedAt: 0.072, before: [menuBar, claude, safari, otherSafari, panel],
                                      after: [menuBar, safari, otherSafari, claude, panel])
    check(allWindows.map { $0 - 0.072 <= frame + 0.0001 } == true,
          "⌘Tab with two Safari windows: within a frame too (got \(allWindows ?? -1))")

    // Safari was hidden: its windows come back on screen only when it brings them forward, after the layout.
    let unhidden = whenSidebarRight(raisedAt: 0.067, before: [menuBar, finder, finder2, panel],
                                    after: [menuBar, safari, otherSafari, finder, finder2, panel])
    check(unhidden.map { $0 - 0.067 <= frame + 0.0001 } == true,
          "switching to a hidden Safari: within a frame of its windows coming back (got \(unhidden ?? -1))")

    // A busy Safari that takes over half a second to bring its windows forward.
    let slow = whenSidebarRight(raisedAt: 0.6, before: [menuBar, claude, safari, panel], after: [menuBar, safari, claude, panel])
    check(slow.map { $0 - 0.6 <= frame + 0.0001 } == true, "a slow Safari: within a frame too (got \(slow ?? -1))")

    // Slower than the follow-up lasts: the periodic look still puts it right, as before.
    let slower = whenSidebarRight(raisedAt: 1.1, before: [menuBar, claude, safari, panel], after: [menuBar, safari, claude, panel])
    check(slower == 1.2, "a Safari slower than a second: the periodic look, as before (got \(slower ?? -1))")

    // Nothing was in front of Safari's window (the app switched from had no window there): nothing to re-order.
    let uncovered = whenSidebarRight(raisedAt: 0.072, before: [menuBar, safari, panel, claude], after: [menuBar, safari, panel, claude])
    check(uncovered.map { $0 <= 0.072 + frame } == true, "a sidebar nothing covers is right as Safari's window comes forward (got \(uncovered ?? -1))")
}

do {
    let safari = 410, panel = 77, claude = 300, menuBar = 3
    check(!DockedPanelRules.followUpReorders(panel: panel, window: safari, frontToBack: [menuBar, claude, safari, panel]),
          "before Safari's window comes forward the panel is still directly behind it: nothing to do yet")
    check(DockedPanelRules.followUpReorders(panel: panel, window: safari, frontToBack: [menuBar, safari, claude, panel]),
          "once it has, the app that was in front is between them: ordered behind Safari's window")
    check(!DockedPanelRules.followUpReorders(panel: panel, window: safari, frontToBack: [menuBar, claude, panel]),
          "a hidden Safari's window not back on screen yet: nothing to order it behind, so it waits")
    check(DockedPanelRules.followUpReorders(panel: panel, window: safari, frontToBack: [menuBar, panel, safari, claude]),
          "in front of Safari's window: ordered behind it")
}

do {
    var rule = PanelOrderingFollowUp()
    check(!rule.isRunning && !rule.tick(now: 5, safariInFront: true, docked: true), "nothing to check before Safari comes to the front")

    rule.start(now: 10)
    check(rule.isRunning, "Safari came to the front: checking every frame")
    check(rule.tick(now: 10.5, safariInFront: true, docked: true), "half a second in, still checking")
    check(rule.tick(now: 10.99, safariInFront: true, docked: true), "until the second is up")
    check(!rule.tick(now: 11.01, safariInFront: true, docked: true) && !rule.isRunning, "then the periodic look takes over")

    var again = PanelOrderingFollowUp()
    again.start(now: 10)
    again.start(now: 10.8)
    check(again.tick(now: 11.5, safariInFront: true, docked: true), "coming to the front again starts the second over")

    var away = PanelOrderingFollowUp()
    away.start(now: 10)
    check(!away.tick(now: 10.2, safariInFront: false, docked: true) && !away.isRunning,
          "another app came to the front within the second: no more checks, Safari's window is behind it now")

    var notDocked = PanelOrderingFollowUp()
    notDocked.start(now: 10)
    check(!notDocked.tick(now: 10.2, safariInFront: true, docked: false) && !notDocked.isRunning,
          "the sidebar isn't docked (hidden, turned off, or the overlay): nothing to keep behind Safari's window")
}

// MARK: - Making room for the sidebar and giving it back (#112)

/// Safari's window as the dock sees it: `frame` is the last read, and a frame asked for lands later.
struct StandInSafari {
    var frame: CGRect
    var onItsWay = FrameOnItsWay()
    var asked: [(write: Int, frame: CGRect)] = []

    /// `SafariTracker.frameOnceMoved`.
    var frameOnceMoved: CGRect { onItsWay.frame ?? frame }

    mutating func ask(for target: CGRect?) {
        guard let target else { return }
        asked.append((onItsWay.asked(for: target), target))
    }

    /// Safari takes the oldest frame asked for, and is read again.
    mutating func land() {
        let next = asked.removeFirst()
        frame = next.frame
        onItsWay.landed(next.write)
    }

    mutating func turnOn() { ask(for: SafariRoom.making(for: frameOnceMoved, visible: visible, sidebar: 240, minimumWidth: 480)) }
    mutating func turnOff() { ask(for: SafariRoom.givingBack(from: frameOnceMoved, visible: visible, inset: 240)) }
}

let visible = CGRect(x: 0, y: 30, width: 1440, height: 870)

do {
    let whole = visible
    let beside = CGRect(x: 240, y: 30, width: 1200, height: 870)
    var safari = StandInSafari(frame: whole)
    safari.turnOn()
    safari.land()
    check(safari.frame == beside && safari.onItsWay.frame == nil, "on: Safari makes room")
    safari.turnOff()
    safari.land()
    check(safari.frame == whole, "off: it has its space back")

    // The shortcut pressed twice, the second time before Safari has moved.
    safari.turnOn()
    safari.turnOff()
    check(safari.asked.count == 2, "off before Safari has made room: it's asked to go back all the same")
    safari.land()
    check(safari.onItsWay.frame == whole, "the first frame landing doesn't end the second")
    safari.land()
    check(safari.frame == whole && safari.onItsWay.frame == nil, "so no gap is left beside it")

    // And three times.
    safari.turnOn()
    safari.turnOff()
    safari.turnOn()
    while !safari.asked.isEmpty { safari.land() }
    check(safari.frame == beside, "on, off and on again leaves room for the sidebar")

    // Another layout while Safari is moving over doesn't ask again.
    safari = StandInSafari(frame: whole)
    safari.turnOn()
    safari.turnOn()
    check(safari.asked.count == 1, "room already being made isn't made twice")
}

do {
    let apart = CGRect(x: 400, y: 100, width: 900, height: 700)
    check(SafariRoom.making(for: apart, visible: visible, sidebar: 240, minimumWidth: 480) == nil, "a window clear of the sidebar stays where it is")
    check(SafariRoom.givingBack(from: apart, visible: visible, inset: 240) == nil, "and isn't widened when the sidebar goes")
    let small = CGRect(x: 10, y: 100, width: 900, height: 700)
    check(SafariRoom.making(for: small, visible: visible, sidebar: 240, minimumWidth: 480) == CGRect(x: 240, y: 100, width: 900, height: 700),
          "with space on the right the window moves over, and isn't narrowed")
    let narrow = CGRect(x: 0, y: 0, width: 600, height: 700)
    check(SafariRoom.making(for: narrow, visible: CGRect(x: 0, y: 0, width: 600, height: 700), sidebar: 240, minimumWidth: 480)?.width == 480,
          "never narrower than Safari can be used at")
}

if failures == 0 {
    print("docked panel checks passed")
} else {
    print("\(failures) docked panel check(s) failed")
    exit(1)
}
