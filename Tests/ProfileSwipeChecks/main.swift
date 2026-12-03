import CoreGraphics
import Foundation

// Checks for swiping left or right on the sidebar to switch profiles (#72): what each scroll event does, which way a
// gesture goes from its first movement, where the page is while the fingers move, the halfway-or-flick rule when they
// lift, the ends (a little stretch, no switch, no wrap-around), and the profiles a swipe goes to, counted from the one
// highlighted. Then quick swipes in a row, replayed as a trackpad reports them, through the same parts SidebarSwipe
// drives: each one moves one profile, however soon it starts after the last. No AppKit: the rules in
// ProfileSwipeRules.swift. Which window comes forward is among the profile checks, and what the incoming page shows
// among the checks of the sidebar during a switch.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

// MARK: - The direction lock

do {
    var lock = SwipeDirectionLock()
    check(lock.add(dx: 1, dy: 1) == .undecided, "a point or two either way doesn't decide anything yet")
    check(lock.add(dx: 3, dy: 0) == .horizontal, "a gesture whose first movement is mostly sideways is a swipe")
    check(lock.add(dx: 0, dy: 40) == .horizontal, "and stays one when it turns vertical: it never scrolls")
    check(lock.horizontal == 4, "the page starts from the sideways movement so far")

    var vertical = SwipeDirectionLock()
    check(vertical.add(dx: 1, dy: -5) == .vertical, "one whose first movement is mostly up or down scrolls the lists")
    check(vertical.add(dx: 200, dy: 0) == .vertical, "and stays a scroll however far sideways it goes later: it never switches")

    var diagonal = SwipeDirectionLock()
    check(diagonal.add(dx: 4, dy: 4) == .vertical, "exactly diagonal scrolls, the common case")
    var left = SwipeDirectionLock()
    check(left.add(dx: -6, dy: 2) == .horizontal, "either way sideways")
}

// MARK: - What each scroll event does

do {
    // Events are numbered; the sidebar's lists get the ones passed on.
    var gesture = SwipeGesture<Int>()
    check(gesture.handle(1, phase: [], momentum: false, dx: 0, dy: -3, mayStart: true) == ([1], []),
          "a plain mouse wheel has no phases: it scrolls the lists")
    check(gesture.handle(2, phase: .mayBegin, momentum: false, dx: 0, dy: 0, mayStart: true) == ([2], []),
          "fingers down and not moving yet stop a list coasting, as before")
    check(gesture.handle(3, phase: .began, momentum: false, dx: 0.5, dy: -1, mayStart: true) == ([], []),
          "a gesture's first events are held until its direction is known")
    check(gesture.handle(4, phase: .changed, momentum: false, dx: 0.5, dy: -4, mayStart: true) == ([3, 4], []),
          "one that turns out vertical gets them all, in order, and scrolls")
    check(gesture.handle(5, phase: .changed, momentum: false, dx: -30, dy: 0, mayStart: true) == ([5], []),
          "and keeps scrolling however far sideways it goes")

    _ = gesture.handle(6, phase: .began, momentum: false, dx: -2, dy: 0, mayStart: true)
    check(gesture.handle(7, phase: .changed, momentum: false, dx: -5, dy: 0.5, mayStart: true) == ([], [.begin(travel: -7)]),
          "one that turns out sideways starts a swipe from the movement so far, and the lists get none of it")
    check(gesture.handle(8, phase: .changed, momentum: false, dx: -12, dy: 3, mayStart: true) == ([], [.move(by: -12)]),
          "its movement moves the page")
    check(gesture.handle(9, phase: .ended, momentum: false, dx: 0, dy: 0, mayStart: true) == ([], [.end(cancelled: false)]),
          "lifting ends it")
    check(gesture.handle(10, phase: [], momentum: true, dx: -20, dy: 0, mayStart: true) == ([], []),
          "and its momentum is swallowed")

    _ = gesture.handle(11, phase: .began, momentum: false, dx: -6, dy: 0, mayStart: false)
    check(gesture.handle(12, phase: .changed, momentum: false, dx: -9, dy: 0, mayStart: true) == ([12], []),
          "while a swipe may not start (a tab renamed, a mouse button down), a gesture scrolls")

    _ = gesture.handle(13, phase: .began, momentum: false, dx: -2, dy: 0, mayStart: true)
    check(gesture.handle(14, phase: .cancelled, momentum: false, dx: -3, dy: 0, mayStart: true)
              == ([], [.begin(travel: -5), .end(cancelled: true)]),
          "a gesture cancelled as it's decided starts and ends at once")
}

// MARK: - Next and previous, counted from the profile highlighted

let a = UUID(), b = UUID(), c = UUID(), d = UUID()
let order = [a, b, c, d]

do {
    let middle = ProfileSwipeRules.neighbors(of: b, in: order)
    check(middle?.previous == a && middle?.next == c, "the profiles either side of the current one, in the bar's order")
    let first = ProfileSwipeRules.neighbors(of: a, in: order)
    check(first?.previous == nil && first?.next == b, "the first has nothing before it: no wrap-around")
    let last = ProfileSwipeRules.neighbors(of: d, in: order)
    check(last?.previous == c && last?.next == nil, "the last has nothing after it")
    check(ProfileSwipeRules.neighbors(of: nil, in: order) == nil, "no current profile (a private window): a swipe does nothing")
    check(ProfileSwipeRules.neighbors(of: UUID(), in: order) == nil, "nor for a profile the bar doesn't have")
    let single = ProfileSwipeRules.neighbors(of: a, in: [a])
    check(single?.previous == nil && single?.next == nil, "with one profile, both ways are ends")

    // Three quick swipes: each counts from the profile the last one is switching to (SafariProfiles.highlightedID is
    // the pending switch's), not the front window's, which hasn't changed yet.
    var highlighted = a
    for _ in 0..<3 {
        if let next = ProfileSwipeRules.neighbors(of: highlighted, in: order)?.next { highlighted = next }
    }
    check(highlighted == d, "three quick swipes move three profiles")
}

// MARK: - The page under the fingers

let width: CGFloat = 260

do {
    var swipe = ProfileSwipe(width: width, hasPrevious: true, hasNext: true)
    swipe.move(by: -50, at: 0)
    check(swipe.offset == -50 && swipe.incoming == .next, "fingers moving left move the page left, bringing in the next profile")
    swipe.move(by: 100, at: 0.1)
    check(swipe.offset == 50 && swipe.incoming == .previous, "back past where it started, the previous profile instead")
    swipe.move(by: 1000, at: 0.2)
    check(swipe.offset == width, "never more than one page: one profile per swipe, however far the drag goes")
}

// MARK: - Halfway or a flick

func swiped(_ distance: CGFloat, over duration: TimeInterval, steps: Int = 10, pause: TimeInterval = 0,
            hasPrevious: Bool = true, hasNext: Bool = true, cancelled: Bool = false) -> ProfileSwipe.Outcome {
    var swipe = ProfileSwipe(width: width, hasPrevious: hasPrevious, hasNext: hasNext)
    for step in 1...steps {
        swipe.move(by: distance / CGFloat(steps), at: duration * Double(step) / Double(steps))
    }
    return swipe.end(at: duration + pause, cancelled: cancelled)
}

do {
    check(swiped(-140, over: 1) == .switchTo(.next), "lifting slowly past halfway switches")
    check(swiped(140, over: 1) == .switchTo(.previous), "either way")
    check(swiped(-120, over: 1) == .springBack, "lifting slowly short of halfway springs back: nothing happens")
    check(swiped(-40, over: 0.05) == .switchTo(.next), "a quick flick switches well short of halfway")
    check(swiped(-8, over: 0.02) == .springBack, "but a flick has to have moved the page a little")
    check(swiped(-60, over: 0.1, pause: 0.3) == .springBack, "fingers that stopped before lifting aren't flicking")
    check(swiped(-140, over: 1, cancelled: true) == .springBack, "a cancelled gesture springs back")

    // Past halfway, then flicked back.
    var back = ProfileSwipe(width: width, hasPrevious: true, hasNext: true)
    back.move(by: -200, at: 0)
    for step in 1...5 { back.move(by: 12, at: 1 + Double(step) * 0.01) }
    check(back.offset < -width / 2 && back.end(at: 1.06) == .springBack, "past halfway but flicking back springs back")

    var speed = ProfileSwipe(width: width, hasPrevious: true, hasNext: true)
    speed.move(by: -10, at: 0)
    speed.move(by: -30, at: 0.05)
    check(abs(speed.speed(at: 0.05) + 800) < 1, "the speed is the fingers' last movement over the time it took")
}

// MARK: - At the ends

do {
    var first = ProfileSwipe(width: width, hasPrevious: false, hasNext: true)
    first.move(by: 100, at: 0)
    check(first.offset > 0 && first.offset < 40, "past the first profile the page stretches a little")
    first.move(by: 10_000, at: 0.1)
    check(first.offset < ProfileSwipe.stretchLimit(width: width) && first.offset > 40, "and never further than the limit, however far the fingers go")
    check(first.incoming == nil, "with nothing coming in")
    check(first.end(at: 0.2) == .springBack, "lifting there springs back and switches nothing")
    check(swiped(30, over: 0.03, hasPrevious: false) == .springBack, "nor does a flick")
    check(swiped(-200, over: 1, hasNext: false) == .springBack, "the same past the last profile")
    check(swiped(-200, over: 1, hasPrevious: false, hasNext: false) == .springBack
              && swiped(200, over: 1, hasPrevious: false, hasNext: false) == .springBack,
          "with one profile, neither way switches")

    let stretched = ProfileSwipe.stretched(80, width: width)
    check(abs(ProfileSwipe.unstretched(stretched, width: width) - 80) < 0.01,
          "a swipe that starts while the page springs back carries on from where it is")
    let resumed = ProfileSwipe(width: width, hasPrevious: false, hasNext: true, offset: stretched)
    check(abs(resumed.offset - stretched) < 0.01, "with no jump")
    let midSlide = ProfileSwipe(width: width, hasPrevious: true, hasNext: true, offset: -90)
    check(midSlide.offset == -90, "nor while the page is still sliding into place after a switch")
}

// MARK: - A swipe that starts while the last one's page is still sliding in

// The fingers decide, not which side of its place the page is on. After a switch to the next profile its page slides
// in from the right (a positive offset), and the next quick swipe left starts from there.
func midSlide(from offset: CGFloat, _ distance: CGFloat, over duration: TimeInterval, hasPrevious: Bool = true,
              hasNext: Bool = true) -> ProfileSwipe {
    var swipe = ProfileSwipe(width: width, hasPrevious: hasPrevious, hasNext: hasNext, offset: offset)
    for step in 1...10 {
        swipe.move(by: distance / 10, at: duration * Double(step) / 10)
    }
    return swipe
}

do {
    let flick = midSlide(from: 120, -60, over: 0.05)
    check(flick.offset == 60 && flick.incoming == .previous, "a quick flick left from a page still sliding in leaves it right of its place")
    check(flick.end(at: 0.05) == .switchTo(.next), "and still switches to the next profile: a flick goes the way the fingers went")
    check(midSlide(from: 250, -20, over: 0.02).end(at: 0.02) == .switchTo(.next),
          "even from a page that's barely started sliding in")
    check(midSlide(from: 120, -8, over: 0.02).end(at: 0.02) == .springBack, "the fingers still have to go a little way")
    check(midSlide(from: 120, -60, over: 0.05, hasNext: false).end(at: 0.05) == .springBack, "and not past the last profile")
    check(midSlide(from: 120, 30, over: 0.03).end(at: 0.03) == .switchTo(.previous), "a quick flick back switches back")

    let slowAway = midSlide(from: 190, -30, over: 0.6)
    check(slowAway.offset > width / 2 && slowAway.end(at: 0.9) == .springBack,
          "a slow drag left doesn't switch back to the profile on the right, though the page is past halfway that way")
    check(midSlide(from: 100, -100, over: 0.6).end(at: 0.9) == .springBack,
          "a slow drag that brings the page only into place switches nothing")
    check(midSlide(from: 150, 40, over: 0.6).end(at: 0.9) == .switchTo(.previous),
          "a slow drag further toward the profile showing past halfway switches to it, as from rest")
    check(midSlide(from: 150, 5, over: 0.6).end(at: 0.9) == .springBack,
          "but not when the fingers barely moved: brushing the trackpad switches nothing")

    var beyond = ProfileSwipe(width: width, hasPrevious: true, hasNext: true, offset: 380)
    check(beyond.offset == 380, "a page still more than a page away, after quick swipes in a row, doesn't jump")
    beyond.move(by: 50, at: 0)
    check(beyond.offset == 380, "nor goes further out")
    beyond.move(by: -70, at: 0.03)
    check(beyond.offset == 360 && beyond.end(at: 0.03) == .switchTo(.next), "and a flick left from there switches on")
}

// MARK: - Sliding the rest of the way

do {
    var settle = SwipeSettle(offset: 120, velocity: -5000)
    var lowest: CGFloat = 120
    var time: TimeInterval = 0
    while !settle.isDone && time < 2 {
        settle.step(1.0 / 120)
        lowest = min(lowest, settle.offset)
        time += 1.0 / 120
    }
    check(settle.isDone && settle.offset == 0, "the page comes to rest in place")
    check(lowest >= -0.5, "without overshooting, however fast the fingers flicked: nothing past the page ever shows")
    check(time < 0.6, "in a fraction of a second")

    var long = SwipeSettle(offset: -100, velocity: 0)
    long.step(1)
    check(long.isDone, "a long frame can't throw it past its place")
}

// MARK: - The page slots

do {
    // Pages are profile names here; a switch's target is "to <profile>".
    typealias Slots = SwipeSlots<String, String>
    func neighbor(_ id: UUID, _ name: String) -> Slots.Neighbor { .init(profileID: id, target: "to \(name)") }
    func slot(at place: Int, in slots: Slots) -> Int? { (0..<3).first { slots.place(of: $0) == place } }

    // On B, swiping toward C: C's page is drawn only once the page moves its way.
    var slots = Slots()
    let inPlace = slot(at: 0, in: slots)!
    slots.begin(previous: neighbor(a, "A"), next: neighbor(c, "C"))
    check(slots.target(on: .next) == nil && slot(at: 1, in: slots) == nil, "a side's page isn't drawn until the page moves its way")
    var made = 0
    slots.reveal(.next) { target in made += 1; return "page " + target }
    slots.reveal(.next) { target in made += 1; return "page " + target }
    check(made == 1 && slots.target(on: .next) == "to C" && slot(at: 1, in: slots) != nil, "then once")
    let incoming = slot(at: 1, in: slots)!

    // The fingers lift: the switch to C starts.
    slots.switched(to: .next, outgoing: "B's page", outgoingProfile: b)
    check(slots.place(of: incoming) == 0, "the page that came in is in place, in the same slot, so it keeps its scroll position")
    check(slots.place(of: inPlace) == -1 && slots.content(of: inPlace) == "B's page", "B's page slides out to the left as it was, in its slot")
    check(slots.target(on: .previous) == nil, "and nothing switches to it while no swipe is going on")

    // A quick swipe back toward B, before B's page has finished sliding out (#72's review).
    slots.begin(previous: neighbor(b, "B"), next: neighbor(d, "D"))
    check(slots.place(of: inPlace) == -1 && slots.content(of: inPlace) == "B's page",
          "B's page, still sliding out, stays where it is, scrolled where it was")
    check(slots.target(on: .previous) == "to B", "and lifting toward it switches to B, as quick swipes in a row do")
    slots.reveal(.previous) { _ in "a new page" }
    check(slots.content(of: inPlace) == "B's page", "with no second page drawn over it")
    slots.switched(to: .previous, outgoing: "C's page", outgoingProfile: c)
    check(slots.place(of: inPlace) == 0 && slots.place(of: incoming) == 1 && slots.content(of: incoming) == "C's page",
          "B is in place again, and C's page slides out to the right")

    // A swipe on to another profile while a page slides out: the page of the profile left goes.
    slots.begin(previous: neighbor(a, "A"), next: neighbor(c, "C"))
    check(slots.target(on: .next) == "to C", "C's page, sliding out on the right, is C's: it stays, and can be swiped back to")
    var other = Slots()
    other.begin(previous: nil, next: neighbor(b, "B"))
    other.reveal(.next) { _ in "B's page" }
    other.switched(to: .next, outgoing: "A's page", outgoingProfile: a)
    other.begin(previous: neighbor(c, "C"), next: nil)
    check((0..<3).filter { other.place(of: $0) != nil } == [slot(at: 0, in: other)!],
          "a page sliding out that isn't the side's profile any more goes")
    check(other.target(on: .previous) == nil, "and the side's own page is drawn fresh once the page moves its way")
    other.reveal(.previous) { _ in "C's page" }
    check(other.target(on: .previous) == "to C", "and switches to C")

    // The page comes to rest.
    slots.settled()
    check((0..<3).compactMap { slots.place(of: $0) } == [0], "once the page is at rest, only it is drawn")
    check(slots.target(on: .previous) == nil && slots.target(on: .next) == nil, "and nothing beside it")

    // Quick swipes in a row: B to C, then a flick on to D while C's page is still sliding in from the right, so the
    // page is right of its place and B's page shows on the left.
    var quick = Slots()
    quick.begin(previous: neighbor(a, "A"), next: neighbor(c, "C"))
    quick.reveal(.next) { _ in "C's page" }
    quick.switched(to: .next, outgoing: "B's page", outgoingProfile: b)
    let bSlot = slot(at: -1, in: quick)!
    quick.begin(previous: neighbor(b, "B"), next: neighbor(d, "D"))
    check(quick.target(on: .next) == nil, "D's page isn't drawn: the page never moved its way")
    quick.reveal(.next) { _ in "D's page" }
    check(quick.target(on: .next) == "to D", "the flick that switches to D draws it then, in the free slot")
    quick.switched(to: .next, outgoing: "C's page", outgoingProfile: c)
    check(quick.place(of: bSlot) == -2 && quick.content(of: bSlot) == "B's page",
          "B's page, still showing on the left, moves over with the rest instead of vanishing")
    check(slot(at: -1, in: quick).map { quick.content(of: $0) } == "C's page" && slot(at: 0, in: quick) != nil,
          "C's page goes out to the left as it was, D's is in place")

    // And on to E before anything settles: B's slot is the one to reuse.
    quick.begin(previous: neighbor(c, "C"), next: neighbor(UUID(), "E"))
    check(quick.place(of: bSlot) == -2, "a page two over stays while the next swipe starts")
    check(quick.target(on: .previous) == "to C", "C's page, beside D's, is the one a swipe back brings in")
    quick.reveal(.next) { _ in "E's page" }
    check(quick.place(of: bSlot) == 1 && quick.target(on: .next) == "to E", "E's page takes the slot B's page had")

    // Back the other way, the page two over comes back beside the one in place.
    var back = Slots()
    back.begin(previous: neighbor(a, "A"), next: neighbor(c, "C"))
    back.reveal(.next) { _ in "C's page" }
    back.switched(to: .next, outgoing: "B's page", outgoingProfile: b)
    back.begin(previous: neighbor(b, "B"), next: neighbor(d, "D"))
    back.reveal(.next) { _ in "D's page" }
    back.switched(to: .next, outgoing: "C's page", outgoingProfile: c)
    back.switched(to: .previous, outgoing: "D's page", outgoingProfile: d)
    let leftOfC = slot(at: -1, in: back).map { back.content(of: $0) }
    check(leftOfC == "B's page" && slot(at: 1, in: back).map { back.content(of: $0) } == "D's page",
          "a swipe back to C brings B's page back beside it on the left, and D's goes out to the right")
    back.begin(previous: neighbor(b, "B"), next: neighbor(d, "D"))
    check(back.target(on: .previous) == "to B" && back.target(on: .next) == "to D", "and either can be swiped to")
}

// MARK: - Quick swipes in a row, as a trackpad reports them

// A scroll event as a trackpad reports it: when, its phase, whether it's coasting after the fingers lifted, and its
// movement (natural scrolling: fingers moving left are negative, bringing in the next profile).
struct Recorded {
    let time: TimeInterval
    let phase: SwipeScrollPhase
    let momentum: Bool
    let dx: CGFloat
    let dy: CGFloat

    init(_ time: TimeInterval, _ phase: SwipeScrollPhase, _ dx: CGFloat, _ dy: CGFloat = 0, momentum: Bool = false) {
        self.time = time
        self.phase = phase
        self.momentum = momentum
        self.dx = dx
        self.dy = dy
    }
}

/// The sidebar during a replay: each event goes through SwipeGesture, and its actions drive ProfileSwipe, SwipeSlots
/// and SwipeSettle as SidebarSwipe's begin, move and end do, with a switch counted from the profile highlighted (the
/// one the last switch is on its way to). Between events the page slides at the display link's 120 frames a second,
/// a frame's step capped as SidebarSwipe caps it, and not at all while the main thread is `busy`: a switch starting,
/// pages being drawn.
struct Replay {
    let order: [UUID]
    let busy: [ClosedRange<TimeInterval>]
    private(set) var highlighted: UUID
    /// The profiles switched to, in order.
    private(set) var switches: [UUID] = []
    /// How far the events the lists got would scroll them, both ways together.
    private(set) var scrolled: CGFloat = 0
    private(set) var slots = SwipeSlots<String, UUID>()
    private(set) var offset: CGFloat = 0
    /// The most pages drawn at once, and whether a page showed a gap beside it: a page's edge on screen with nothing
    /// drawn past it.
    private(set) var mostDrawn = 1
    private(set) var gaps = 0

    private var gesture = SwipeGesture<Int>()
    private var swipe: ProfileSwipe?
    private var settle: SwipeSettle?
    private var lastFrame: TimeInterval?
    private var frames = 0

    init(_ order: [UUID], at start: UUID, busy: [ClosedRange<TimeInterval>] = []) {
        self.order = order
        self.busy = busy
        highlighted = start
    }

    /// Plays `events`, then lets the page come to rest.
    mutating func play(_ events: [Recorded]) {
        for (index, event) in events.enumerated() {
            run(until: event.time)
            let step = gesture.handle(index, phase: event.phase, momentum: event.momentum, dx: event.dx, dy: event.dy,
                                      mayStart: true)
            scrolled += step.pass.reduce(0) { $0 + abs(events[$1].dx) + abs(events[$1].dy) }
            for action in step.actions {
                switch action {
                case .begin(let travel): begin(at: event.time, travel: travel)
                case .move(let delta): move(by: delta, at: event.time)
                case .end(let cancelled): end(at: event.time, cancelled: cancelled)
                }
            }
        }
        run(until: (events.last?.time ?? 0) + 2)
    }

    // The display link.
    private mutating func run(until time: TimeInterval) {
        while Double(frames + 1) / 120 <= time {
            frames += 1
            let now = Double(frames) / 120
            guard var current = settle, !busy.contains(where: { $0.contains(now) }) else { continue }
            let dt = lastFrame.map { now - $0 } ?? 1.0 / 120
            lastFrame = now
            current.step(min(max(dt, 0), 0.05))
            settle = current
            if current.isDone {
                finishSettling()
            } else {
                show(current.offset)
            }
        }
    }

    private mutating func begin(at time: TimeInterval, travel: CGFloat) {
        guard let found = ProfileSwipeRules.neighbors(of: highlighted, in: order) else { return }
        settle = nil
        lastFrame = nil
        slots.begin(previous: found.previous.map { .init(profileID: $0, target: $0) },
                    next: found.next.map { .init(profileID: $0, target: $0) })
        var model = ProfileSwipe(width: width, hasPrevious: found.previous != nil, hasNext: found.next != nil, offset: offset)
        model.move(by: travel, at: time)
        swipe = model
        show(model.offset)
    }

    private mutating func move(by delta: CGFloat, at time: TimeInterval) {
        guard var model = swipe else { return }
        model.move(by: delta, at: time)
        swipe = model
        show(model.offset)
    }

    private mutating func show(_ offset: CGFloat) {
        if let side = swipe?.incoming {
            reveal(side)
        }
        self.offset = offset
        look()
    }

    private mutating func reveal(_ side: ProfileSwipe.Side) {
        guard slots.target(on: side) == nil else { return }
        slots.reveal(side) { "page of \($0)" }
    }

    private mutating func end(at time: TimeInterval, cancelled: Bool) {
        guard let model = swipe else { return }
        swipe = nil
        let speed = model.speed(at: time)
        guard case .switchTo(let side) = model.end(at: time, cancelled: cancelled) else {
            startSettling(from: offset, speed: speed)
            return
        }
        reveal(side)
        guard let target = slots.target(on: side) else {
            startSettling(from: offset, speed: speed)
            return
        }
        let outgoing = highlighted
        highlighted = target
        switches.append(target)
        slots.switched(to: side, outgoing: "page of \(outgoing)", outgoingProfile: outgoing)
        offset += CGFloat(side.rawValue) * width
        startSettling(from: offset, speed: speed)
    }

    private mutating func startSettling(from offset: CGFloat, speed: CGFloat) {
        settle = SwipeSettle(offset: offset, velocity: speed)
        lastFrame = nil
        if settle?.isDone == true {
            finishSettling()
        }
        look()
    }

    private mutating func finishSettling() {
        settle = nil
        offset = 0
        slots.settled()
    }

    /// What's on screen now: the sidebar shows 0 to `width`, and each page is drawn at its place times `width` from
    /// `offset`. A gap is part of that span with no page over it, beside a profile that has one.
    private mutating func look() {
        let places = (0..<3).compactMap { slots.place(of: $0) }
        mostDrawn = max(mostDrawn, places.count)
        guard let index = order.firstIndex(of: highlighted) else { return }
        let covered = places.map { offset + CGFloat($0) * width }.sorted()
        // The span left of the leftmost page and right of the rightmost, where there's a profile to show.
        if let first = covered.first, first > 0.5, index + places.min()! > 0 { gaps += 1 }
        if let last = covered.last, last + width < width - 0.5, index + places.max()! < order.count - 1 { gaps += 1 }
        for (left, right) in zip(covered, covered.dropFirst()) where right - left > width + 0.5 && left < 0 && right > 0 {
            gaps += 1
        }
    }
}

/// A trackpad's flick: the fingers touch at `touch`, move by `steps`, 8 ms apart, and lift.
func flick(at touch: TimeInterval, _ steps: [CGFloat], mayBegin: Bool = true) -> [Recorded] {
    var events = mayBegin ? [Recorded(touch, .mayBegin, 0)] : []
    var time = touch + 0.010
    for (index, step) in steps.enumerated() {
        events.append(Recorded(time, index == 0 ? .began : .changed, step, index == 0 ? 0.3 : 0))
        time += 0.008
    }
    events.append(Recorded(time, .ended, 0))
    return events
}

/// The momentum after a flick that lifted at `lift`: coasting from `speed` a step, until the next touch cuts it short.
func coast(after lift: TimeInterval, until next: TimeInterval?, from speed: CGFloat) -> [Recorded] {
    var events: [Recorded] = []
    var time = lift + 0.008
    var dx = speed
    let stop = next ?? lift + 0.6
    while time < stop - 0.001 {
        events.append(Recorded(time, [], dx, momentum: true))
        dx *= 0.88
        time += 0.008
    }
    events.append(Recorded(stop, [], 0, momentum: true))
    return events
}

/// Flicks touching at the times given, each with its momentum until the next touch.
func flicks(_ list: [(touch: TimeInterval, steps: [CGFloat])]) -> [Recorded] {
    var events: [Recorded] = []
    for (index, item) in list.enumerated() {
        let one = flick(at: item.touch, item.steps)
        events += one
        let next = index + 1 < list.count ? list[index + 1].touch : nil
        events += coast(after: one.last!.time, until: next, from: (item.steps.last ?? 0) * 1.4)
    }
    return events.sorted { $0.time < $1.time }
}

// A quick flick of about 60 points in 50 ms, about 1500 points a second, as a fast swipe goes.
let flickLeft: [CGFloat] = [-1.5, -4, -9, -15, -18, -14]
let flickRight = flickLeft.map { -$0 }
let profiles = (0..<8).map { _ in UUID() }

do {
    // B, then two quick flicks left: the second touches 80 ms after the first lifts, while C's page is still sliding
    // in from the right, about a quarter of the way out. (On main as of 1.4.2 the second sprang back.)
    let four = Array(profiles[0..<4])
    var replay = Replay(four, at: four[1])
    replay.play(flicks([(0, flickLeft), (0.140, flickLeft)]))
    check(replay.switches == [four[2], four[3]], "two quick flicks move two profiles")
    check(replay.offset == 0 && replay.scrolled == 0, "the page comes to rest, and the lists never scroll")
    check(replay.gaps == 0, "with no gap beside a page while they slide")

    // The same while the main thread is busy after the first switch: the page hasn't moved since, and the second
    // flick starts with C's page still most of a page out.
    var busy = Replay(four, at: four[1], busy: [0.06...0.30])
    busy.play(flicks([(0, flickLeft), (0.140, flickLeft)]))
    check(busy.switches == [four[2], four[3]], "and while the page hasn't moved since the first switch")
    check(busy.gaps == 0 && busy.mostDrawn == 3, "B's page stays drawn on the left while it still shows")

    // A flick, then a quick one back.
    var back = Replay(four, at: four[1])
    back.play(flicks([(0, flickLeft), (0.140, flickRight)]))
    check(back.switches == [four[2], four[1]], "a quick flick back goes back")

    // The second gesture starts without fingers-down first, and the first one's momentum is still arriving after it
    // has: both happen when swipes come this close together.
    var events = flick(at: 0, flickLeft)
    events += coast(after: events.last!.time, until: 0.170, from: -20)
    events += flick(at: 0.120, flickLeft, mayBegin: false)
    var interleaved = Replay(four, at: four[1])
    interleaved.play(events.sorted { $0.time < $1.time })
    check(interleaved.switches == [four[2], four[3]], "with the last one's momentum still coming in")
}

do {
    // Eight profiles, nine quick flicks left at an uneven pace, most starting while the last page still slides.
    var replay = Replay(profiles, at: profiles[0])
    let touches: [TimeInterval] = [0, 0.13, 0.30, 0.42, 0.61, 0.74, 0.95, 1.10, 1.25]
    replay.play(flicks(touches.map { ($0, flickLeft) }))
    check(replay.switches == Array(profiles[1...7]), "every flick moves one profile, all the way to the last")
    check(replay.offset == 0 && replay.gaps == 0, "the last two stretch past the end and spring back, switching nothing")

    // And back and forth: left, left, right, right, left.
    var turns = Replay(profiles, at: profiles[0])
    let steps = [flickLeft, flickLeft, flickRight, flickRight, flickLeft]
    turns.play(flicks(steps.enumerated().map { (Double($0.offset) * 0.15, $0.element) }))
    check(turns.switches == [profiles[1], profiles[2], profiles[1], profiles[0], profiles[1]], "each way, one profile a flick")
    check(turns.gaps == 0, "with no gap beside a page")
}

do {
    // After a switch to C, with the main thread busy so C's page is still most of a page out, the fingers come down
    // and drag slowly left, then stop and lift. That isn't a flick, and the page never got past halfway toward D: no
    // switch. (On main as of 1.4.2 it switched back to B, the opposite way.)
    let four = Array(profiles[0..<4])
    var events = flick(at: 0, flickLeft)
    events += coast(after: events.last!.time, until: 0.150, from: -20)
    var time = 0.150
    events.append(Recorded(time, .mayBegin, 0))
    events.append(Recorded(time + 0.01, .began, -2, 0.2))
    time += 0.018
    for _ in 0..<28 {
        events.append(Recorded(time, .changed, -1))
        time += 0.010
    }
    events.append(Recorded(time + 0.15, .ended, 0))
    var replay = Replay(four, at: four[1], busy: [0.06...0.5])
    replay.play(events)
    check(replay.switches == [four[2]], "a slow drag the way the last swipe went never switches back")
}

if failures > 0 {
    print("\(failures) swipe check(s) failed")
    exit(1)
}
print("swipe checks passed")
