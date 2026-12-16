import AppKit
import SwiftUI

/// The Settings window's content: the tabs across its top, in its toolbar as in Safari's own Settings, and the selected
/// one's settings under them. The window (FittedWindow) resizes to fit the selected tab.
final class SettingsTabs: NSTabViewController, IdealSizeReporting {
    var onIdealSize: ((NSSize) -> Void)?

    private let sync: Sync
    private let status: SettingsStatus
    private let contents: [NSViewController & IdealSizeReporting]
    /// The tabs showing a dot.
    private(set) var dots: Set<SettingsTab> = []
    /// Set when the window closes, so that it opens on General again.
    private var hasClosed = false
    private var tokens: [NSObjectProtocol] = []

    /// `environment` gives each tab's view what it reads besides `sync` and `status`.
    init<Tab: View>(sync: Sync, status: SettingsStatus, updater: Updater, environment: (SettingsTabView) -> Tab) {
        self.sync = sync
        self.status = status
        contents = SettingsTab.allCases.map { tab in
            FittedContent(rootView: environment(SettingsTabView(tab: tab, updater: updater))
                .environment(sync)
                .environment(status))
        }
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        transitionOptions = []
        // The title stays "Side Tabs Settings": Safari's Settings has tabs with the same names.
        canPropagateSelectedChildViewControllerTitle = false
        for (tab, content) in zip(SettingsTab.allCases, contents) {
            content.onIdealSize = { [weak self] size in
                guard let self, selected === content else { return }
                onIdealSize?(size)
            }
            let item = NSTabViewItem(viewController: content)
            item.identifier = tab.rawValue
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            addTabViewItem(item)
        }
        followDots()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var selected: (NSViewController & IdealSizeReporting)? {
        contents.indices.contains(selectedTabViewItemIndex) ? contents[selectedTabViewItemIndex] : nil
    }

    func reportIdealSize() { selected?.reportIdealSize() }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        reportIdealSize()
    }

    // MARK: - Opening and closing

    /// Before the window shows. Opened again after closing, it's on General; only brought forward, it stays where it is.
    func willShow() {
        if hasClosed {
            hasClosed = false
            selectedTabViewItemIndex = 0
        }
    }

    /// Once the window shows, or has been brought forward.
    func didShow() {
        status.windowIsOpen(view.window?.isVisible == true)
    }

    /// Follows `window`, which shows this: what's read outside Side Tabs is read only while it's open.
    func follow(_ window: NSWindow) {
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.status.windowBecameKey() }
            },
            // Hiding Side Tabs (Hide Others) and showing it again.
            center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.didShow() }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.hasClosed = true
                    self?.status.windowIsOpen(false)
                }
            }
        ]
    }

    // MARK: - Dots

    private func followDots() {
        dots = withObservationTracking {
            SettingsTab.needingAttention(
                accessibility: status.accessibility, extensionEnabled: status.extensionEnabled,
                syncEnabled: sync.isEnabled, syncStatus: sync.status
            )
        } onChange: { [weak self] in
            // Called before the change: read again after it.
            DispatchQueue.main.async { self?.followDots() }
        }
        for item in view.window?.toolbar?.items ?? [] {
            showDot(on: item)
        }
    }

    private func showDot(on item: NSToolbarItem) {
        guard let tab = SettingsTab(rawValue: item.itemIdentifier.rawValue) else { return }
        item.badge = dots.contains(tab) ? .indicator : nil
    }

    override func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = super.toolbar(toolbar, itemForItemIdentifier: itemIdentifier, willBeInsertedIntoToolbar: flag)
        if let item { showDot(on: item) }
        return item
    }
}
