import CoreGraphics

// How tall one of Side Tabs' own windows may be, and where it goes on its screen: never taller than the part of the
// screen the menu bar and the Dock leave free (its visible frame), and never past that part's bottom edge because it
// grew. What doesn't fit scrolls inside the window. FittedWindow does the resizing; the rules are kept apart from AppKit
// so a check can compile them on their own. Frames are AppKit's: the origin is at the bottom left, so `maxY` is the top.

/// A display: all of it, and the part the menu bar and the Dock leave free.
nonisolated struct ScreenArea: Equatable {
    var frame: CGRect
    var visible: CGRect
}

nonisolated enum WindowFit {
    /// The window's new frame on a screen whose visible frame is `visible`.
    ///
    /// - `frame`: where the window is now.
    /// - `content`: the size at which everything in it shows without scrolling.
    /// - `chrome`: the height of its title bar and toolbar.
    ///
    /// The top edge stays where it is, as when any Mac window's content changes, unless the window would then pass the
    /// visible frame's bottom edge: it moves up by as much as it needs. It isn't moved sideways.
    static func frame(from frame: CGRect, content: CGSize, chrome: CGFloat, visible: CGRect) -> CGRect {
        // Rounded up, so a fraction of a point doesn't make everything that fits scroll.
        let height = min((content.height + chrome).rounded(.up), visible.height.rounded(.down))
        let top = min(frame.maxY, visible.maxY)
        return CGRect(x: frame.minX, y: max(top - height, visible.minY), width: content.width.rounded(.up), height: height)
    }

    /// The screen a window is on: the one that shows the most of it. Nil when none shows any, as when the display it was
    /// on has been unplugged while it was closed.
    static func screen(of frame: CGRect, among screens: [ScreenArea]) -> ScreenArea? {
        var best: (screen: ScreenArea, area: CGFloat)?
        for screen in screens {
            let shared = screen.frame.intersection(frame)
            let area = shared.isNull ? 0 : shared.width * shared.height
            if area > (best?.area ?? 0) {
                best = (screen, area)
            }
        }
        return best?.screen
    }

    /// Where a window of `size` goes when no screen shows it: the middle of `visible`.
    static func centered(_ size: CGSize, in visible: CGRect) -> CGRect {
        CGRect(x: (visible.midX - size.width / 2).rounded(), y: (visible.midY - size.height / 2).rounded(), width: size.width, height: size.height)
    }
}
