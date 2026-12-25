import CoreGraphics
import Foundation

// Keeping the docked sidebar beside Safari's window without redoing work on every move (#85).
//
// While Safari's window is dragged, every move places the panel again. Moving it is all a move needs:
// its shadow and its place behind Safari's window stay as they are. Kept apart from AppKit so
// Tests/DockedPanelChecks can check them.

/// What the panel's shadow depends on. The shadow follows the outline the panel draws (it isn't opaque),
/// which changes with its size, with its style (attached to Safari's window, with corner fills, or
/// floating, rounded on both sides) and with the display's scale, never with where it is.
nonisolated struct PanelShadowShape: Equatable {
    var size: CGSize
    var attached: Bool
    var scale: CGFloat
}

nonisolated enum DockedPanelRules {
    /// Whether the window server has to work the shadow out again: the first time, and when its shape
    /// changed since. A move alone never does.
    static func needsNewShadow(_ shape: PanelShadowShape, last: PanelShadowShape?) -> Bool {
        shape != last
    }

    /// Whether `panel` is directly behind `window`, with nothing between them, in the window server's
    /// order of the windows on screen (front to back, every app and level). Only then can ordering the
    /// panel behind Safari's window again be skipped. Windows sit in bands by level, so anything between
    /// two normal windows is a normal window, and anything there (another app's window raised between
    /// them, Safari's window brought forward past another app's) means the panel goes back behind Safari.
    /// When either isn't in the list, it isn't.
    static func isDirectlyBehind(panel: Int, window: Int, frontToBack: [Int]) -> Bool {
        guard let index = frontToBack.firstIndex(of: window), index + 1 < frontToBack.count else { return false }
        return frontToBack[index + 1] == panel
    }

    /// Whether a check that follows Safari coming to the front orders the panel behind Safari's window
    /// (`PanelOrderingFollowUp`): when something is between them, and only once Safari's window is on screen. Before
    /// a hidden Safari's windows are back there's nothing to order it behind, so the check waits for the next frame.
    static func followUpReorders(panel: Int, window: Int, frontToBack: [Int]) -> Bool {
        frontToBack.contains(window) && !isDirectlyBehind(panel: panel, window: window, frontToBack: frontToBack)
    }
}

/// Where Safari's window goes to make room for the docked sidebar, and to have it back. AX coordinates, like `visible`,
/// the screen's part without the menu bar and the Dock.
nonisolated enum SafariRoom {
    /// Nil if the window is already clear of the sidebar.
    static func making(for frame: CGRect, visible: CGRect, sidebar: CGFloat, minimumWidth: CGFloat) -> CGRect? {
        let left = visible.minX + sidebar
        guard frame.minX < left - 0.5 else { return nil }
        let width = max(min(frame.width, visible.maxX - left), minimumWidth)
        return CGRect(x: left, y: frame.minY, width: width, height: frame.height)
    }

    /// Nil if the window isn't right against a sidebar `inset` wide at the screen's edge: the user put it where it is.
    static func givingBack(from frame: CGRect, visible: CGRect, inset: CGFloat) -> CGRect? {
        guard abs(frame.minX - (visible.minX + inset)) < 2 else { return nil }
        return CGRect(x: visible.minX, y: frame.minY, width: frame.maxX - visible.minX, height: frame.height)
    }
}

/// The frame Side Tabs last asked Safari's window to take, until Safari has taken it, 0.1 seconds or so later (#112).
/// The window's last read still says where it was. Turned off before then, the sidebar would find a window that isn't
/// beside it and leave it alone, and then Safari would move over for a sidebar that's gone.
nonisolated struct FrameOnItsWay: Equatable {
    private(set) var frame: CGRect?
    private var writes = 0

    /// Safari is being asked for `frame`. Returns the write, for `landed`.
    mutating func asked(for frame: CGRect) -> Int {
        self.frame = frame
        writes += 1
        return writes
    }

    /// The write is over, and the window has been read again. A later one is still on its way.
    mutating func landed(_ write: Int) {
        if write == writes {
            frame = nil
        }
    }
}

/// What ordering the panel behind Safari's window takes on one layout.
nonisolated enum PanelOrdering: Equatable {
    /// Order it behind Safari's window: it isn't on screen.
    case order
    /// Ask the window server for the windows' order, and order it only if it isn't directly behind.
    case check
    /// Nothing: Safari's window is being dragged.
    case skip
}

/// When the docked panel is ordered behind Safari's window again (#85).
///
/// While Safari's window is dragged or resized with the mouse button held, every move lays the sidebar out
/// again. Safari's window moving doesn't change what's stacked between it and the panel, and asking the
/// window server for every app's windows on each move costs about what skipping the re-order saves, so a
/// move during a drag does neither. Once the drag settles (the mouse button is up), the order is checked
/// once. Every other layout (Safari activated, its window focused or new, a change of Space, the health
/// look) checks it as before, and a panel that isn't on screen is always ordered in.
nonisolated struct PanelOrderingRule: Equatable {
    /// A drag skipped the check, so the drag's end has to make it.
    private(set) var checkWhenSettled = false

    /// For a layout of the docked panel. `dragging` is a move or resize of Safari's window with the mouse
    /// button held.
    mutating func layout(panelVisible: Bool, dragging: Bool) -> PanelOrdering {
        if !panelVisible {
            checkWhenSettled = false
            return .order
        }
        if dragging {
            checkWhenSettled = true
            return .skip
        }
        checkWhenSettled = false
        return .check
    }

    /// When a move or resize of Safari's window has settled with the mouse button up: the one check a
    /// drag put off, if it put one off.
    mutating func settled() -> PanelOrdering {
        guard checkWhenSettled else { return .skip }
        checkWhenSettled = false
        return .check
    }
}

/// Checking the panel's order again, every frame for a second, after Safari comes to the front (#102).
///
/// macOS announces Safari's activation before Safari has brought its windows forward. The window server moves them
/// past the app that was in front only once Safari has handled it, some 50–100 ms later (more when Safari is busy),
/// and by then the layout that follows the announcement has already checked the order: it found the panel still
/// directly behind Safari's window, both of them behind that app, and left it there. Once Safari's windows came
/// forward, that app's window was between them, covering the sidebar until the periodic look 1.2 s later
/// (HealthCheck.swift), unless Safari happened to announce something else meanwhile. ⌘Tab mostly didn't.
///
/// So for a second after Safari comes to the front, its windows change or it's shown again, the order is checked
/// every frame, as a layout checks it: the window server's numbers only, about 0.15 ms each, and the panel is
/// ordered behind Safari's window only when something is between them. From then on the periodic look does it.
nonisolated struct PanelOrderingFollowUp: Equatable {
    static let interval: TimeInterval = 1.0 / 60
    static let span: TimeInterval = 1

    /// When the checks end, while they run.
    private(set) var endsAt: TimeInterval?

    var isRunning: Bool { endsAt != nil }

    /// Safari came to the front, its windows changed or it was shown again: a second of checks from now, starting
    /// over if they were already running.
    mutating func start(now: TimeInterval) {
        endsAt = now + Self.span
    }

    /// A frame's check is due: whether to make it. Ends the checks once the second is up, when another app comes to
    /// the front (Safari's window is behind it then, and the panel with it, as they should be), or when the sidebar
    /// isn't docked: hidden, turned off, or the overlay, which isn't kept behind Safari's window.
    mutating func tick(now: TimeInterval, safariInFront: Bool, docked: Bool) -> Bool {
        guard let endsAt, now <= endsAt, safariInFront, docked else {
            endsAt = nil
            return false
        }
        return true
    }
}
