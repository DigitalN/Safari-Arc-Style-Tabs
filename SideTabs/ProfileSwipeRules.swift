import CoreGraphics
import Foundation

// Swiping left or right on the sidebar to switch profiles (#72), kept apart from AppKit and SwiftUI so the checks
// can run it (Tests/ProfileSwipeChecks), recorded scroll events included: what each scroll event does, which way a
// gesture goes, where the page is while the fingers move, and whether lifting them switches. The page follows the
// fingers, one profile per swipe, with no wrap-around.
//
// Offsets are in points, positive to the right: the page moves the way the scroll's content would
// (`scrollingDeltaX`), so it follows the user's scroll direction, as Safari's page swipe does. Moving right brings
// in the previous profile from the left; moving left, the next one from the right.

/// A scroll event's phase, with NSEvent.Phase's raw values.
nonisolated struct SwipeScrollPhase: OptionSet, Sendable {
    let rawValue: UInt
    static let began = SwipeScrollPhase(rawValue: 1 << 0)
    static let stationary = SwipeScrollPhase(rawValue: 1 << 1)
    static let changed = SwipeScrollPhase(rawValue: 1 << 2)
    static let ended = SwipeScrollPhase(rawValue: 1 << 3)
    static let cancelled = SwipeScrollPhase(rawValue: 1 << 4)
    static let mayBegin = SwipeScrollPhase(rawValue: 1 << 5)
}

/// What the sidebar does with each scroll event (SidebarSwipe). A gesture with phases (a trackpad's two fingers, a
/// Magic Mouse's one) is held until its first movement says which way it goes (SwipeDirectionLock): one that starts
/// vertical is passed on as it was, held events included, and never switches; one that starts horizontal moves the
/// page and never scrolls, its momentum included. A plain mouse wheel and Shift-scroll have no phases and are passed
/// on. Generic over the event it holds, so the checks can feed it recorded gestures without NSEvent.
nonisolated struct SwipeGesture<Event> {
    typealias Phase = SwipeScrollPhase

    /// What an event does to the page.
    enum Action: Equatable, Sendable {
        /// The gesture turned out horizontal: the swipe starts, with the fingers' sideways movement so far.
        case begin(travel: CGFloat)
        /// The fingers moved sideways.
        case move(by: CGFloat)
        /// They lifted, or the gesture was cancelled.
        case end(cancelled: Bool)
    }

    private enum Tracking {
        /// No gesture, or one that isn't the sidebar's to handle: its events pass.
        case passing
        /// Held until its first movement says which way it goes.
        case deciding(SwipeDirectionLock, held: [Event])
        /// Horizontal: its events, momentum included, move the page or nothing.
        case horizontal
    }
    private var tracking = Tracking.passing

    init() {}

    /// Takes a scroll event before the panel's views do: the events to pass on, in order (none while a horizontal
    /// swipe has them, or while the gesture's direction isn't known yet), and what it does to the page. `momentum`:
    /// the event is coasting after the fingers lifted. `mayStart`: whether a gesture beginning now may become a
    /// swipe, asked only when one begins.
    mutating func handle(_ event: Event, phase: Phase, momentum: Bool, dx: CGFloat, dy: CGFloat,
                         mayStart: @autoclosure () -> Bool) -> (pass: [Event], actions: [Action]) {
        // A plain mouse wheel, Shift-scroll: no gesture.
        guard !phase.isEmpty || momentum else { return ([event], []) }
        if momentum {
            // Coasting after the fingers lifted: a horizontal swipe's is swallowed.
            if case .horizontal = tracking { return ([], []) }
            return ([event], [])
        }
        if phase.contains(.mayBegin) {
            // Fingers down, not moving yet: stops a list coasting, as before.
            tracking = .passing
            return ([event], [])
        }
        if phase.contains(.began) {
            guard mayStart() else {
                tracking = .passing
                return ([event], [])
            }
            tracking = .deciding(SwipeDirectionLock(), held: [])
        }
        let ended = phase.contains(.ended) || phase.contains(.cancelled)
        switch tracking {
        case .passing:
            return ([event], [])
        case .deciding(var lock, var held):
            held.append(event)
            switch lock.add(dx: dx, dy: dy) {
            case .undecided where !ended:
                tracking = .deciding(lock, held: held)
                return ([], [])
            case .undecided, .vertical:
                tracking = .passing
                return (held, [])
            case .horizontal:
                tracking = .horizontal
                var actions = [Action.begin(travel: lock.horizontal)]
                if ended { actions.append(.end(cancelled: phase.contains(.cancelled))) }
                return ([], actions)
            }
        case .horizontal:
            var actions: [Action] = []
            if phase.contains(.changed) { actions.append(.move(by: dx)) }
            if ended { actions.append(.end(cancelled: phase.contains(.cancelled))) }
            return ([], actions)
        }
    }
}

/// Which way a scroll gesture over the sidebar goes, from its first movement.
nonisolated struct SwipeDirectionLock: Equatable, Sendable {
    enum Axis: Equatable, Sendable {
        /// Not far enough yet to tell.
        case undecided
        /// Switches profiles, and never scrolls.
        case horizontal
        /// Scrolls the lists, as before, and never switches.
        case vertical
    }

    /// How far the fingers move before the direction is decided. A trackpad's first events are a point or two,
    /// often both ways at once.
    static let decideAfter: CGFloat = 4

    private(set) var axis = Axis.undecided
    private var dx: CGFloat = 0
    private var dy: CGFloat = 0

    /// Adds a scroll event's movement; once decided, the direction stays for the rest of the gesture. Exactly
    /// diagonal counts as vertical: scrolling is the common case.
    @discardableResult
    mutating func add(dx: CGFloat, dy: CGFloat) -> Axis {
        guard axis == .undecided else { return axis }
        self.dx += dx
        self.dy += dy
        if (self.dx * self.dx + self.dy * self.dy).squareRoot() >= Self.decideAfter {
            axis = abs(self.dx) > abs(self.dy) ? .horizontal : .vertical
        }
        return axis
    }

    /// The horizontal movement so far: once horizontal, the page starts from it.
    var horizontal: CGFloat { dx }
}

/// The profiles a swipe can go to.
nonisolated enum ProfileSwipeRules {
    /// The profiles before and after `current` in the bar's order (Safari's), counted from the profile highlighted:
    /// the one a switch is already on its way to, else the front window's. Every profile in the bar counts. Nil
    /// when no profile is current (a private window): then a swipe does nothing.
    static func neighbors(of current: UUID?, in order: [UUID]) -> (previous: UUID?, next: UUID?)? {
        guard let current, let index = order.firstIndex(of: current) else { return nil }
        return (index > 0 ? order[index - 1] : nil, index + 1 < order.count ? order[index + 1] : nil)
    }
}

/// One horizontal swipe on the sidebar: the page under the fingers, and what lifting them does.
nonisolated struct ProfileSwipe: Equatable, Sendable {
    enum Side: Int, Equatable, Sendable {
        /// The previous profile's page, on the left: the page moves right to bring it in.
        case previous = -1
        /// The next profile's page, on the right.
        case next = 1
    }

    enum Outcome: Equatable, Sendable {
        /// Switch to the profile on that side; the page finishes sliding.
        case switchTo(Side)
        /// Nothing happens: the page springs back.
        case springBack
    }

    /// Past this many points a second in one direction, lifting the fingers is a flick.
    static let flickSpeed: CGFloat = 400
    /// A flick still has to have moved the page this far its way.
    static let flickDistance: CGFloat = 12
    /// How much of the fingers' last movement the speed is taken from.
    static let speedWindow: TimeInterval = 0.1

    /// The page's width: halfway is half of it, and the page never goes further than one page.
    let width: CGFloat
    let hasPrevious: Bool
    let hasNext: Bool
    /// How far the fingers have moved, positive to the right, counted from the page at rest.
    private(set) var travel: CGFloat
    /// `travel` when the fingers went down: not 0 when the swipe starts while the last one's page is still sliding.
    private let start: CGFloat
    private var samples: [Sample] = []

    private struct Sample: Equatable, Sendable {
        let time: TimeInterval
        let delta: CGFloat
    }

    /// `offset`: where the page is when the fingers go down. Not 0 when a swipe starts while the last one's page is
    /// still sliding: it carries on from there.
    init(width: CGFloat, hasPrevious: Bool, hasNext: Bool, offset: CGFloat = 0) {
        self.width = max(width, 1)
        self.hasPrevious = hasPrevious
        self.hasNext = hasNext
        let toward = offset > 0 ? hasPrevious : hasNext
        travel = toward ? offset : Self.unstretched(offset, width: self.width)
        start = travel
    }

    mutating func move(by delta: CGFloat, at time: TimeInterval) {
        travel += delta
        samples.append(Sample(time: time, delta: delta))
        samples.removeAll { time - $0.time > 0.5 }
    }

    /// How far the fingers have moved in this swipe, positive to the right.
    var moved: CGFloat { travel - start }

    /// Where the page is: with the fingers, as far as one page toward a profile that's there, and stretched a little
    /// toward one that isn't (past the first or last profile). Further than a page only where the page already was
    /// when the fingers went down, after quick swipes in a row: it never jumps.
    var offset: CGFloat {
        if travel > 0 {
            return hasPrevious ? min(travel, max(width, start)) : Self.stretched(travel, width: width)
        }
        if travel < 0 {
            return hasNext ? max(travel, min(-width, start)) : -Self.stretched(-travel, width: width)
        }
        return 0
    }

    /// Whether there's a profile on `side`.
    func has(_ side: Side) -> Bool {
        side == .previous ? hasPrevious : hasNext
    }

    /// The side whose page is coming in: the one the page has moved away from. Nil at rest, or past an end.
    var incoming: Side? {
        if offset > 0, hasPrevious { return .previous }
        if offset < 0, hasNext { return .next }
        return nil
    }

    /// How fast the fingers were moving at `time`, in points a second, positive to the right: their movement in the
    /// last tenth of a second. Fingers that stopped before lifting have no speed.
    func speed(at time: TimeInterval) -> CGFloat {
        let recent = samples.filter { time - $0.time <= Self.speedWindow }
        guard let first = recent.first else { return 0 }
        let span = max(min(Self.speedWindow, time - first.time), 1.0 / 60)
        return recent.reduce(0) { $0 + $1.delta } / span
    }

    /// The fingers lifted at `time`, like Safari's page swipe: a quick flick switches to the profile the way it went,
    /// once the fingers have gone a little that way, and a flick back springs back. Lifted slowly, the page switches
    /// to the profile the fingers went toward once it's past halfway. Otherwise it springs back. Never past an end. A
    /// cancelled gesture always springs back.
    ///
    /// What the fingers did in this swipe decides, not which side of its place the page is on: a swipe that starts
    /// while the last one's page is still sliding in counts as much as one from rest, so quick swipes in a row each
    /// switch, however far the last page still had to go.
    func end(at time: TimeInterval, cancelled: Bool = false) -> Outcome {
        guard !cancelled else { return .springBack }
        let speed = speed(at: time)
        if abs(speed) >= Self.flickSpeed {
            let side: Side = speed > 0 ? .previous : .next
            return has(side) && Self.distance(moved, toward: side) >= Self.flickDistance ? .switchTo(side) : .springBack
        }
        let side: Side = moved > 0 ? .previous : .next
        guard has(side), Self.distance(moved, toward: side) >= Self.flickDistance else { return .springBack }
        return Self.distance(offset, toward: side) >= width / 2 ? .switchTo(side) : .springBack
    }

    /// `distance`, positive to the right, measured toward `side`'s page.
    private static func distance(_ distance: CGFloat, toward side: Side) -> CGFloat {
        distance * CGFloat(-side.rawValue)
    }

    // MARK: - Past an end

    /// How far the page stretches past the first or last profile, at most: a little.
    static func stretchLimit(width: CGFloat) -> CGFloat { width * 0.2 }

    /// The page's offset for `travel` points of finger movement past an end: less and less, never past the limit.
    static func stretched(_ travel: CGFloat, width: CGFloat) -> CGFloat {
        guard travel > 0 else { return 0 }
        let limit = stretchLimit(width: width)
        return limit * (1 - 1 / (travel / limit * 0.55 + 1))
    }

    /// The finger movement that stretches the page to `offset` (signed): for a swipe that starts while the page is
    /// still springing back.
    static func unstretched(_ offset: CGFloat, width: CGFloat) -> CGFloat {
        let limit = stretchLimit(width: width)
        let amount = min(abs(offset), limit * 0.999)
        guard amount > 0 else { return 0 }
        let travel = limit / 0.55 * (1 / (1 - amount / limit) - 1)
        return offset < 0 ? -travel : travel
    }
}

/// The page sliding the rest of the way after the fingers lift: into place after a switch, or back after one that
/// didn't. A critically damped spring, which starts at the fingers' speed and never overshoots, so nothing past the
/// page ever shows.
nonisolated struct SwipeSettle: Equatable, Sendable {
    /// How quickly it settles: about a quarter of a second.
    static let stiffness: CGFloat = 20

    private(set) var offset: CGFloat
    private(set) var velocity: CGFloat

    init(offset: CGFloat, velocity: CGFloat) {
        self.offset = offset
        // Faster than this toward the target would carry the page past it.
        let most = Self.stiffness * abs(offset)
        let toward = offset > 0 ? -velocity : velocity
        self.velocity = toward > 0 ? (offset > 0 ? -1 : 1) * min(toward, most) : 0
    }

    var isDone: Bool { abs(offset) < 0.5 && abs(velocity) < 5 }

    /// Moves `dt` seconds on, toward 0. Exact for the spring, so a long frame can't make it overshoot.
    mutating func step(_ dt: TimeInterval) {
        let w = Self.stiffness
        let t = CGFloat(max(dt, 0))
        let decay = CGFloat(exp(Double(-w * t)))
        let b = velocity + w * offset
        let next = (offset + b * t) * decay
        velocity = (b - w * (offset + b * t)) * decay
        offset = next
        if isDone {
            offset = 0
            velocity = 0
        }
    }
}

/// The sidebar's three page slots during swipes (#72): which page each holds, and where. Place 0 is the page in place
/// (the sidebar's own contents), -1 the one on its left (the previous profile's), +1 the one on its right, ±2 a page
/// two over that's still sliding out after quick swipes in a row, nil none. A slot keeps its identity as its place
/// changes, so a page keeps its scroll position as it goes from sliding in to in place, or from in place to sliding
/// out. Generic over what a page shows and what a switch to it starts with, so the checks can run it without the store.
nonisolated struct SwipeSlots<Content: Equatable, Target: Equatable>: Equatable {
    struct Slot: Equatable {
        var place: Int?
        /// Its profile: a side keeps the page it has while it's the same profile's.
        var profileID: UUID?
        /// What it shows, for a slot not in place (the one in place shows the sidebar's own contents).
        var content: Content?
        /// What a switch to its profile starts with: set for every page beside the one in place while a swipe goes on.
        var target: Target?
    }

    /// A profile's page that a swipe can bring in.
    struct Neighbor: Equatable {
        let profileID: UUID
        let target: Target
    }

    private(set) var slots: [Slot] = [Slot(place: 0), Slot(), Slot()]
    /// The pages the current swipe can bring in, drawn when the page first moves their way.
    private var neighbors: [Int: Neighbor] = [:]

    init() {}

    func place(of slot: Int) -> Int? { slots[slot].place }
    func content(of slot: Int) -> Content? { slots[slot].content }

    /// A swipe starts, with the pages either side of the profile highlighted. A page still sliding out on a side,
    /// from the swipe before, stays there, scrolled where it was, if it's that side's profile's: it becomes the page
    /// that side brings in, with the target just built, so a quick swipe back to the profile just left switches. Any
    /// other page beside the one in place goes. One two over stays while it may still show, until its slot is needed.
    mutating func begin(previous: Neighbor?, next: Neighbor?) {
        neighbors = [:]
        if let previous { neighbors[ProfileSwipe.Side.previous.rawValue] = previous }
        if let next { neighbors[ProfileSwipe.Side.next.rawValue] = next }
        for index in slots.indices {
            guard let place = slots[index].place, abs(place) == 1 else { continue }
            if let neighbor = neighbors[place], slots[index].profileID == neighbor.profileID {
                slots[index].target = neighbor.target
            } else {
                slots[index] = Slot()
            }
        }
    }

    /// The page moved toward `side`, or a swipe is switching to it: draws that side's page, made by `content`, unless
    /// it's there already. In a free slot, or else the one of a page two over.
    mutating func reveal(_ side: ProfileSwipe.Side, content: (Target) -> Content) {
        let place = side.rawValue
        guard !slots.contains(where: { $0.place == place }), let neighbor = neighbors[place],
              let free = slots.firstIndex(where: { $0.place == nil }) ?? slots.firstIndex(where: { abs($0.place ?? 0) >= 2 })
        else { return }
        slots[free] = Slot(place: place, profileID: neighbor.profileID, content: content(neighbor.target), target: neighbor.target)
    }

    /// What a switch to the page on `side` starts with, if a page is drawn there.
    func target(on side: ProfileSwipe.Side) -> Target? {
        slots.first { $0.place == side.rawValue }?.target
    }

    /// The switch to the page on `side` started: that page is in place from now on, and the one that was goes out to
    /// the other side as it is (`outgoing`, of profile `outgoingProfile`). Every page moves over a place with them, so
    /// one still sliding out on the other side, after quick swipes in a row, stays where it is on screen, two over;
    /// one that would be three over goes.
    mutating func switched(to side: ProfileSwipe.Side, outgoing: Content?, outgoingProfile: UUID?) {
        guard let incoming = slots.firstIndex(where: { $0.place == side.rawValue }),
              let live = slots.firstIndex(where: { $0.place == 0 }) else { return }
        for index in slots.indices {
            guard let place = slots[index].place else { continue }
            let moved = place - side.rawValue
            if abs(moved) > 2 {
                slots[index] = Slot()
            } else {
                slots[index].place = moved
                slots[index].target = nil
            }
        }
        slots[incoming] = Slot(place: 0)
        slots[live] = Slot(place: -side.rawValue, profileID: outgoingProfile, content: outgoing)
        neighbors = [:]
    }

    /// The page has come to rest in place: the pages beside it go.
    mutating func settled() {
        for index in slots.indices where slots[index].place != 0 {
            slots[index] = Slot()
        }
    }
}
