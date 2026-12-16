import AppKit
import SwiftUI

/// One of Side Tabs' own windows: Settings, Set Up Side Tabs and Import from Arc. It's as tall as its content needs, up
/// to the visible frame of the screen it's on (WindowFit), and follows as the content changes, the window moves to
/// another screen, or the screen itself changes. Its content scrolls what doesn't fit.
final class FittedWindow: NSWindow {
    /// The size at which everything in the window shows without scrolling.
    private var idealContentSize: NSSize?
    /// The Mac's screens. Replaced to try a window on a screen this Mac doesn't have.
    var screenAreas: () -> [ScreenArea] = {
        NSScreen.screens.map { ScreenArea(frame: $0.frame, visible: $0.visibleFrame) }
    }
    /// Whether the mouse button is down, in whichever app. Replaced to try a drag without one.
    var mouseIsDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    /// What the window was last fitted for.
    private var fitted: WindowFit.Needs?
    private var waitingForMouseUp = false
    private var tokens: [NSObjectProtocol] = []

    /// `content` reports the size it needs through `IdealSizeReporting`.
    convenience init(title: String, content: NSViewController & IdealSizeReporting) {
        self.init(contentViewController: content)
        styleMask = [.titled, .closable]
        self.title = title
        isReleasedWhenClosed = false
        content.onIdealSize = { [weak self] size, cause in
            self?.idealContentSize = size
            self?.fit(because: cause)
        }
        content.reportIdealSize(because: .showing)
        center()
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fit(because: .screenChanged) }
            },
            // A display's resolution, the Dock's size or place, a display plugged in or out.
            center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fit(because: .screenChanged) }
            }
        ]
    }

    isolated deinit {
        tokens.forEach(NotificationCenter.default.removeObserver)
    }

    /// Sizes the window for its content and its screen, if `cause` calls for it (`WindowFit.timing`). Called with
    /// `.showing` before the window shows: while it was closed, its screen may have changed.
    func fit(because cause: WindowFit.Cause) {
        guard let ideal = idealContentSize, ideal.width > 0, ideal.height > 0 else { return }
        let screens = screenAreas()
        guard let main = screens.first else { return }
        let screen = WindowFit.screen(of: frame, among: screens)
        let needs = WindowFit.Needs(
            content: ideal, chrome: frame.height - contentLayoutRect.height, visible: (screen ?? main).visible
        )
        switch WindowFit.timing(for: cause, needs: needs, fitted: fitted, mouseIsDown: mouseIsDown()) {
        case .no:
            return
        case .afterMouseUp:
            fitAfterMouseUp(because: cause)
            return
        case .now:
            break
        }
        fitted = needs
        var new = WindowFit.frame(from: frame, content: needs.content, chrome: needs.chrome, visible: needs.visible)
        if screen == nil {
            new = WindowFit.centered(new.size, in: needs.visible)
        }
        if new != frame {
            setFrame(new, display: true)
        }
    }

    /// Decides again once the button is up: by then the window may have been fitted, or need nothing after all.
    private func fitAfterMouseUp(because cause: WindowFit.Cause) {
        guard !waitingForMouseUp else { return }
        waitingForMouseUp = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.waitingForMouseUp = false
            self?.fit(because: cause)
        }
    }
}

/// Window content that says what size it needs: when asked, and after each time it's laid out.
protocol IdealSizeReporting: AnyObject {
    var onIdealSize: ((NSSize, WindowFit.Cause) -> Void)? { get set }
    func reportIdealSize(because cause: WindowFit.Cause)
}

/// A SwiftUI view as a FittedWindow's content. The view has to be able to be shorter than it would like, by scrolling.
///
/// AppKit constrains a controller's view to the controller's preferred size more strongly than a window to the size it's
/// given, so a hosting controller whose view's edges are tied to the window's keeps the window that tall even where the
/// screen is shorter. Here it's a child, and its view is given its frame instead (`Filled`), which ties nothing.
final class FittedContent<Content: View>: NSViewController, IdealSizeReporting {
    var onIdealSize: ((NSSize, WindowFit.Cause) -> Void)?
    private let hosting: NSHostingController<LayoutWatcher<Content>>
    private var reportPending = false

    init(rootView: Content) {
        hosting = NSHostingController(rootView: LayoutWatcher(content: rootView))
        super.init(nibName: nil, bundle: nil)
        hosting.rootView.laidOut = { [weak self] in self?.reportAfterLayout() }
        // Only the size the view would like: no minimum or maximum for the window.
        hosting.sizingOptions = .preferredContentSize
        addChild(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = Filled(with: hosting.view, size: hosting.preferredContentSize)
    }

    /// The hosting controller keeps its preferred size right but doesn't say when it changes, so it's read after each
    /// layout. Not from inside the layout, which resizing the window would start again.
    private func reportAfterLayout() {
        guard !reportPending else { return }
        reportPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            reportPending = false
            onIdealSize?(hosting.preferredContentSize, .laidOut)
        }
    }

    func reportIdealSize(because cause: WindowFit.Cause) {
        view.layoutSubtreeIfNeeded()
        onIdealSize?(hosting.preferredContentSize, cause)
    }
}

/// Lays `content` out in all the room there is, and calls `laidOut` each time it does, or the size it would like changes.
private struct LayoutWatcher<Content: View>: View {
    let content: Content
    var laidOut: () -> Void = {}

    var body: some View {
        Watching(laidOut: laidOut) { content }
    }

    private struct Watching: Layout {
        let laidOut: () -> Void

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            subviews.first?.sizeThatFits(proposal) ?? .zero
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard let content = subviews.first else { return }
            // Asked for so that SwiftUI lays this out again when it changes.
            _ = content.sizeThatFits(.unspecified)
            content.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
            laidOut()
        }
    }
}

/// A view whose one subview always has its size, with nothing for Auto Layout between the two.
private final class Filled: NSView {
    init(with subview: NSView, size: NSSize) {
        super.init(frame: NSRect(origin: .zero, size: size))
        subview.autoresizingMask = []
        subview.frame = bounds
        addSubview(subview)
    }

    required init?(coder: NSCoder) { nil }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        subviews.first?.frame = bounds
    }
}
