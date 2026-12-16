import Foundation

// Checks for how tall Side Tabs' own windows may be and where they go (WindowFit.swift). The screens are made up; nothing
// here opens a window or reads this Mac's displays.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

/// A 16" MacBook Pro's screen with the Dock at the bottom.
let visible = CGRect(x: 0, y: 80, width: 2056, height: 1210)
let chrome: CGFloat = 90

func fit(_ frame: CGRect, height: CGFloat, in visible: CGRect = visible) -> CGRect {
    WindowFit.frame(from: frame, content: CGSize(width: 480, height: height), chrome: chrome, visible: visible)
}

// MARK: - When everything fits

let middle = CGRect(x: 700, y: 600, width: 480, height: 400)
check(fit(middle, height: 310) == middle, "a window that already fits its content isn't touched")
check(fit(middle, height: 510) == CGRect(x: 700, y: 400, width: 480, height: 600), "a taller tab: the top edge stays and the bottom goes down")
check(fit(middle, height: 110) == CGRect(x: 700, y: 800, width: 480, height: 200), "a shorter tab: the top edge stays and the bottom goes up")
check(fit(middle, height: 309.3).height == 400, "a fraction of a point is rounded up, so what fits doesn't scroll")

// MARK: - Low on the screen

let low = CGRect(x: 700, y: 80, width: 480, height: 300)
let grown = fit(low, height: 510)
check(grown.minY == visible.minY && grown.height == 600, "a taller tab while the window is low: it moves up, all of it above the bottom edge")
check(grown.minX == low.minX, "and not sideways")
let hanging = CGRect(x: 700, y: -100, width: 480, height: 300)
check(fit(hanging, height: 310).minY == visible.minY, "dragged partly off the bottom, then grown: all of it shows")

// MARK: - Too tall for the screen

check(fit(middle, height: 1430) == CGRect(x: 700, y: 80, width: 480, height: 1210), "taller than the screen: exactly the visible frame, title bar and toolbar included")
let small = CGRect(x: 0, y: 70, width: 1000, height: 600)
for height in stride(from: CGFloat(50), through: 2000, by: 50) {
    for y in stride(from: CGFloat(-500), through: 1500, by: 100) {
        let fitted = fit(CGRect(x: 10, y: y, width: 480, height: 700), height: height, in: small)
        check(fitted.height <= small.height && fitted.minY >= small.minY && fitted.maxY <= small.maxY,
              "content \(height) tall, window at \(y): inside a small screen's visible frame")
    }
}
check(fit(middle, height: 300, in: CGRect(x: 0, y: 70.5, width: 1000, height: 300.5)).height == 300, "the limit is rounded down, never past the visible frame")
check(fit(fit(middle, height: 1430, in: small), height: 1430).height == 1210, "back on a taller screen, it grows again")

// MARK: - Which screen

let laptop = ScreenArea(frame: CGRect(x: 0, y: 0, width: 2056, height: 1329), visible: visible)
let beside = ScreenArea(frame: CGRect(x: 2056, y: 0, width: 1280, height: 720), visible: CGRect(x: 2056, y: 0, width: 1280, height: 695))
let both = [laptop, beside]
check(WindowFit.screen(of: middle, among: both) == laptop, "on one screen: that one")
check(WindowFit.screen(of: CGRect(x: 1956, y: 100, width: 480, height: 400), among: both) == beside, "across two: the one with more of it")
check(WindowFit.screen(of: CGRect(x: 1700, y: 100, width: 480, height: 400), among: both) == laptop, "and the other way round")
check(WindowFit.screen(of: CGRect(x: 2500, y: 100, width: 480, height: 400), among: [laptop]) == nil, "its display was unplugged while it was closed: none")
check(WindowFit.centered(CGSize(width: 480, height: 400), in: CGRect(x: 0, y: 100, width: 1480, height: 800)) == CGRect(x: 500, y: 300, width: 480, height: 400),
      "then it goes in the middle of the main screen")

// MARK: - When a window is fitted

let needs = WindowFit.Needs(content: CGSize(width: 480, height: 310), chrome: chrome, visible: visible)
var taller = needs
taller.content.height = 510
var elsewhere = needs
elsewhere.visible = small

func timing(_ cause: WindowFit.Cause, _ new: WindowFit.Needs, after fitted: WindowFit.Needs? = needs, mouse: Bool = false) -> WindowFit.Timing {
    WindowFit.timing(for: cause, needs: new, fitted: fitted, mouseIsDown: mouse)
}

for mouse in [false, true] {
    check(timing(.laidOut, needs, mouse: mouse) == .no,
          "laid out with the same needs (setup's clock, a toggle, a step of the Width slider): the window stays where the user put it")
    check(timing(.screenChanged, needs, mouse: mouse) == .no, "a screen changed, but not the part this window is on: it stays")
    check(timing(.tabSelected, needs, mouse: mouse) == .no, "another tab of the same size: it stays")
    check(timing(.tabSelected, taller, mouse: mouse) == .now, "a tab of another size: at once, even if the click isn't over")
    check(timing(.showing, needs, mouse: mouse) == .now, "opened or brought forward: all of it shows again")
}
check(timing(.laidOut, taller) == .now, "a line appeared: fitted now")
check(timing(.laidOut, taller, mouse: true) == .afterMouseUp, "a line appeared while the window or a slider is dragged: once the button is up")
check(timing(.screenChanged, elsewhere) == .now, "the display's resolution changed: now")
check(timing(.screenChanged, elsewhere, mouse: true) == .afterMouseUp, "dragged to another screen: once the button is up")
check(timing(.laidOut, elsewhere, mouse: true) == .afterMouseUp, "and a layout on the way there waits too")
check(timing(.laidOut, needs, after: nil) == .now, "never fitted yet: now")

if failures > 0 {
    print("\(failures) window fit check(s) failed")
    exit(1)
}
print("window fit checks passed")
