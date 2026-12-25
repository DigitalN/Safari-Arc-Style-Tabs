import CoreGraphics
import Foundation

// Where the sidebar goes when it isn't docked beside Safari's window, and when it slides out over
// the page and away again. Kept apart from AppKit so the rules can be checked without Safari
// (Tests/SidebarOverlayChecks): DockController reads Safari's window and the pointer, feeds them in,
// and moves the panel.

/// How the sidebar sits by the Safari window it follows.
nonisolated enum SidebarPlacement: Equatable {
    /// Beside the window, which is narrowed or moved to make room.
    case docked
    /// Hidden until the pointer or the toolbar button brings it out over the page.
    case overlay(OverlayPlace)

    /// Full screen always gets the overlay at the screen's edge, whatever the setting says. A normal
    /// window gets one at its own left edge only when "Hide sidebar automatically" is on.
    static func choose(fullScreen: Bool, hidesAutomatically: Bool) -> SidebarPlacement {
        if fullScreen {
            return .overlay(.fullScreen)
        }
        return hidesAutomatically ? .overlay(.window) : .docked
    }
}

nonisolated enum OverlayPlace: Equatable {
    /// Safari is full screen: the sidebar comes out from the screen's left edge.
    case fullScreen
    /// A normal window, with the sidebar hiding automatically: it comes out from the window's left
    /// edge, and Safari keeps its whole window.
    case window
}

/// Where the pointer has to be to bring the sidebar out. Its edges count as inside. It runs beside
/// the panel, up to the bottom of Safari's lowest bar, or to the panel's top if the panel's minimum
/// height takes it higher (a very short window, or a toolbar reported lower than the screen goes).
nonisolated struct RevealStrip: Equatable {
    var minX: CGFloat
    var maxX: CGFloat
    var minY: CGFloat
    var maxY: CGFloat

    func contains(_ point: CGPoint) -> Bool {
        point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }
}

/// Where the overlay's panel goes, and the strip that brings it out, in AppKit screen coordinates
/// (origin at the bottom left of the main display, y up). Worked out again whenever Safari's window
/// moves, changes size or is replaced by another, so the strip follows the window and bringing the
/// sidebar out never has to wait for a layout.
nonisolated struct OverlayLayout: Equatable {
    var panel: CGRect
    var strip: RevealStrip
    /// Where the pointer is nearing the strip: beside it, from its foot up to the top of the screen or window,
    /// and `approachDistance` into the page. Safari's bars are read again when the pointer comes into it while
    /// the sidebar is away (`OverlayBars`), so the strip's top and the panel's are fresh by the time it gets
    /// there. Up to the top, since that's where the full-screen toolbar slides down from, and bars that have
    /// grown or shrunk since the last read move the strip's top.
    var approach: CGRect

    /// Space between the panel and the edges around it, Safari's bars included.
    static let inset: CGFloat = 8
    /// Safari's toolbar is about 52 pt tall. When Safari reports none of its bars (SafariBars.swift),
    /// as with its full-screen toolbar slid out of sight, the panel keeps this far below the top. Only
    /// then: a toolbar Safari reports is followed even when it's shorter (#35).
    static let minimumToolbar: CGFloat = 60
    static let minimumHeight: CGFloat = 200
    /// How far the strip along a window's left edge reaches out of the window and into it. A
    /// window's edge doesn't stop the pointer the way the screen's edge does, so the strip is a
    /// little wider than the screen's.
    static let stripOutside: CGFloat = 4
    static let stripInside: CGFloat = 4
    /// How far the full-screen strip reaches past the screen's left edge, where the pointer stops
    /// unless another display is there. Only enough to allow for rounding: beyond it is the other
    /// display, whose every point is left of this screen's edge (#30).
    static let screenStripOutside: CGFloat = 1
    /// How far into the page past the strip the pointer counts as nearing it: about a fast flick's worth of the
    /// time a read of the bars takes.
    static let approachDistance: CGFloat = 160

    /// Full screen: the panel runs down the screen's left side below Safari's toolbar and the bars
    /// under it, and the strip is the screen's left edge beside it. Not above that: pointing at the
    /// top of the screen slides Safari's toolbar down, and a strip in that corner would bring the
    /// sidebar out where the pointer isn't, so it would go away again at once, and come back (#30).
    ///
    /// `toolbarBottom` is where the lowest of Safari's bars ends (its toolbar, the Favourites bar, the
    /// tab bar, the find bar), in Accessibility coordinates (y down from the top of the main display),
    /// if Safari reported any. `mainHeight` is the main display's height, which converts between the two.
    static func fullScreen(screen: CGRect, toolbarBottom: CGFloat?, mainHeight: CGFloat, width: CGFloat) -> OverlayLayout {
        let top = belowToolbar(areaTop: screen.maxY, toolbarBottom: toolbarBottom, mainHeight: mainHeight)
        let panel = panelFrame(left: screen.minX, bottom: screen.minY, top: top, width: width)
        let strip = RevealStrip(minX: screen.minX - screenStripOutside, maxX: screen.minX + 2, minY: screen.minY, maxY: max(top, panel.maxY))
        return OverlayLayout(panel: panel, strip: strip, approach: approach(beside: strip, top: screen.maxY))
    }

    /// A normal window: the panel runs down the window's left side below its bars, over the
    /// page, and the strip is the window's left edge beside the page. Only the part of the window
    /// inside `visible` counts (the visible frame of the screen that has most of the window), so a
    /// window pushed partly off the screen, or under the Dock, still has its strip and panel where
    /// they can be reached and seen.
    static func window(frame: CGRect, visible: CGRect, toolbarBottom: CGFloat?, mainHeight: CGFloat, width: CGFloat) -> OverlayLayout {
        let shown = frame.intersection(visible)
        let area = shown.isNull || shown.isEmpty ? frame : shown
        let top = min(belowToolbar(areaTop: frame.maxY, toolbarBottom: toolbarBottom, mainHeight: mainHeight), area.maxY)
        let panel = panelFrame(left: area.minX, bottom: area.minY, top: top, width: width)
        let strip = RevealStrip(minX: area.minX - stripOutside, maxX: area.minX + stripInside, minY: area.minY, maxY: max(top, panel.maxY))
        return OverlayLayout(panel: panel, strip: strip, approach: approach(beside: strip, top: area.maxY))
    }

    /// Up to the top of the screen or window (`top`), or the strip's own top if that's higher. A little past
    /// the strip's edges, so the pointer on the strip, edges included, is in it too.
    private static func approach(beside strip: RevealStrip, top: CGFloat) -> CGRect {
        let minX = strip.minX - 1
        let maxY = max(top, strip.maxY) + 1
        return CGRect(x: minX, y: strip.minY - 1, width: strip.maxX + approachDistance - minX, height: maxY - (strip.minY - 1))
    }

    private static func panelFrame(left: CGFloat, bottom: CGFloat, top: CGFloat, width: CGFloat) -> CGRect {
        let bottom = bottom + inset
        let top = top - inset
        return CGRect(x: left + inset, y: bottom, width: width, height: max(top - bottom, minimumHeight)).integral
    }

    /// The AppKit y of the bottom of Safari's lowest bar, or `minimumToolbar` below `areaTop` (the
    /// AppKit y of the top of the screen or window) if Safari reported none. A bottom at or above
    /// `areaTop` isn't a bar Safari shows, so it counts as none.
    private static func belowToolbar(areaTop: CGFloat, toolbarBottom: CGFloat?, mainHeight: CGFloat) -> CGFloat {
        let areaTopFromAbove = mainHeight - areaTop
        if let toolbarBottom, toolbarBottom > areaTopFromAbove {
            return mainHeight - toolbarBottom
        }
        return mainHeight - (areaTopFromAbove + minimumToolbar)
    }
}

/// Whether the overlay is out, and what puts it away. DockController asks it about the pointer when
/// the pointer moves or a mouse button comes up over Safari, at the few moments listed under
/// `watchesPointer`, and when the toolbar button or its shortcut is used. Nothing runs on a timer (#79).
nonisolated struct OverlayReveal: Equatable {
    enum Action: Equatable {
        case none
        /// Show the panel, at once.
        case reveal
        /// Fade the panel out.
        case conceal
    }

    /// How far outside the panel the pointer can stray before the sidebar slides away.
    static let margin: CGFloat = 24

    private(set) var isRevealed = false
    /// Brought out with the toolbar button or its shortcut, rather than by the pointer.
    private(set) var isPinned = false
    /// The pointer has been over the sidebar since it came out.
    private(set) var pointerVisited = false
    /// Put away with the shortcut while the pointer was on the strip, as it is right after bringing the sidebar out: the
    /// strip does nothing until the pointer has been off it, or its next small movement would bring the sidebar back (#112).
    private(set) var waitsForPointerToLeave = false

    /// One look at the pointer.
    ///
    /// - `safariInFront`: Safari is the active app. The sidebar only ever shows over Safari.
    /// - `holding`: something needs the sidebar to stay out wherever the pointer is: a rename, a
    ///   context menu or drag in progress, a mouse button held down.
    /// - `mayReveal`: asked only when the pointer has reached the strip, for checks too slow to make
    ///   on every movement, such as whether Safari's window is on the Space being shown.
    mutating func poll(
        pointer: CGPoint,
        strip: RevealStrip,
        panel: CGRect,
        safariInFront: Bool,
        holding: Bool,
        mayReveal: () -> Bool = { true }
    ) -> Action {
        guard safariInFront else {
            waitsForPointerToLeave = false
            return isRevealed ? conceal() : .none
        }
        guard isRevealed else {
            guard strip.contains(pointer) else {
                waitsForPointerToLeave = false
                return .none
            }
            return !waitsForPointerToLeave && mayReveal() ? reveal() : .none
        }
        let inside = panel.insetBy(dx: -Self.margin, dy: -Self.margin).contains(pointer)
        if inside {
            pointerVisited = true
        }
        // Brought out with the shortcut: it stays until the pointer has been over it and left.
        if isPinned && !pointerVisited {
            return .none
        }
        return holding || inside ? .none : conceal()
    }

    /// Whether the pointer is watched at all: only while there is an overlay and Safari is the active
    /// app, since the sidebar only ever shows over Safari. Then every movement, drag and mouse-up,
    /// over any app's window or the sidebar, is a look; a pointer that stays still wakes nothing.
    /// It's also looked at once when the watching starts (the overlay starts, or Safari comes to the
    /// front), whenever the layout is done again, when a rename ends and when a menu closes, since the
    /// pointer may already be on the strip or away from the sidebar then. When Safari stops being the
    /// active app, one last look with `safariInFront` false puts the sidebar away before the watching ends.
    static func watchesPointer(overlay: Bool, safariInFront: Bool) -> Bool {
        overlay && safariInFront
    }

    /// Whether a movement to `pointer` needs a look. While the sidebar is away only the strip can bring
    /// it out, so a movement anywhere else is passed over with this one rectangle check, before
    /// anything else is read. Except the first one off the strip after `waitsForPointerToLeave`. Whenever this
    /// is false, `poll` with Safari in front would do nothing.
    func needsLook(at pointer: CGPoint, strip: RevealStrip) -> Bool {
        isRevealed || waitsForPointerToLeave || strip.contains(pointer)
    }

    /// After a press of the toolbar button, its shortcut or the menu bar item that turned the sidebar on (#91): whether
    /// the first layout, when it's an overlay (full screen, or hiding automatically), brings it out, as a press does
    /// while it's on. Only over Safari: the press came with Safari in front, and Safari still is. The menu bar item used
    /// from another app turns the sidebar on without bringing it out, since it can't come out over Safari then.
    static func revealsAfterTurningOn(pressedWithSafariInFront: Bool, safariInFront: Bool) -> Bool {
        pressedWithSafariInFront && safariInFront
    }

    /// The toolbar button or its shortcut: bring the sidebar out, or put it away. `pointerOnStrip`: the pointer is on
    /// the strip as it's put away (`waitsForPointerToLeave`). `mayReveal`: as in `poll`, asked before it comes out.
    mutating func toggle(pointerOnStrip: Bool = false, mayReveal: () -> Bool = { true }) -> Action {
        if isRevealed {
            waitsForPointerToLeave = pointerOnStrip
            return conceal()
        }
        guard mayReveal() else { return .none }
        isPinned = true
        return reveal()
    }

    private mutating func reveal() -> Action {
        isRevealed = true
        pointerVisited = false
        waitsForPointerToLeave = false
        return .reveal
    }

    private mutating func conceal() -> Action {
        isRevealed = false
        isPinned = false
        return .conceal
    }
}

/// When a press of the keyboard shortcut set in Settings (SidebarShortcut) does what the toolbar button does.
nonisolated enum SidebarShortcutRules {
    /// - `hasPlace`: the sidebar is beside Safari's window or waiting at its edge, or would be if it were on. Without
    ///   one (a full-screen video, no Safari window), a press would turn it on or off with nothing to see, and it would
    ///   be there or missing later. The toolbar button can't be clicked then.
    /// - `dragging`: a mouse button is down, in the sidebar or in Safari.
    static func acts(hasPlace: Bool, dragging: Bool) -> Bool {
        hasPlace && !dragging
    }
}

/// Side Tabs' own menus (a row's, the profiles', the menu bar's), so a press of the shortcut while one is open does
/// nothing. macOS can hold such a press back until the menu has closed, so it's told by when the keys went down.
/// Safari's menus aren't known here, and a press while one is open acts.
nonisolated struct MenuPresses: Equatable {
    private var isOpen = false
    private var closedAt: TimeInterval?

    mutating func opened() {
        isOpen = true
    }

    mutating func closed(at time: TimeInterval) {
        isOpen = false
        closedAt = time
    }

    /// Whether keys that went down at `time` did while a menu was open.
    func includes(_ time: TimeInterval) -> Bool {
        isOpen || closedAt.map { time <= $0 } ?? false
    }
}

/// When the overlay reads Safari's bars again (#78 review). Where they end decides the panel's top and the
/// strip's (`OverlayLayout`), and nothing announces them coming and going (#35). Reading them is 10 to 15 round
/// trips to Safari's main thread, so not on every look while the sidebar is away; it comes out at once where
/// the last layout says, and the bars are made fresh around that:
///
/// - while it's out, every look reads them, so a change is fixed within about a second;
/// - when it comes out, by the pointer or the shortcut, they're read right after, and the panel moves if they
///   changed;
/// - when the pointer comes near the strip while it's away (`OverlayLayout.approach`), they're read then, so the
///   layout is fresh by the time the pointer gets to the edge, and a strip whose top moved neither brings the
///   sidebar out over Safari's toolbar nor misses the edge;
/// - every read for a window event reads them, and so does a look whose window has moved, changed size or
///   gone into or out of full screen since they were last read (`SafariBars.readsAgain`): a new window, and
///   entering or leaving full screen, are laid out fresh before the first reveal.
nonisolated struct OverlayBars: Equatable {
    /// Coming near the strip again sooner than this after the last read doesn't read again.
    static let minimumInterval: TimeInterval = 1

    /// The pointer was near the strip at the last movement.
    private(set) var pointerNear = false
    /// When the bars were last read for the overlay, by the system's uptime.
    private(set) var lastRead: TimeInterval?

    /// Whether a look reads the bars: only while the sidebar is out.
    static func lookReadsBars(revealed: Bool) -> Bool {
        revealed
    }

    /// The pointer moved to `pointer` while the sidebar is away. Whether to read the bars now: when it has just
    /// come into `approach`, unless they were read less than `minimumInterval` ago.
    mutating func pointerMoved(to pointer: CGPoint, approach: CGRect, now: TimeInterval) -> Bool {
        let near = approach.contains(pointer)
        let arrived = near && !pointerNear
        pointerNear = near
        guard arrived else { return false }
        if let lastRead, now - lastRead < Self.minimumInterval {
            return false
        }
        lastRead = now
        return true
    }

    /// The sidebar came out, at the last layout. Always read the bars right after.
    mutating func revealed(now: TimeInterval) -> Bool {
        lastRead = now
        return true
    }
}
