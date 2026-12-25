import AppKit
import ApplicationServices
import SwiftUI

@main
struct SideTabsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // AccessibilityWatcher runs us with this flag to get an up-to-date answer.
        if CommandLine.arguments.contains(AccessibilityWatcher.checkArgument) {
            exit(AccessibilityAccess.isGranted ? 0 : 1)
        }
    }

    var body: some Scene {
        MenuBarExtra("Side Tabs", systemImage: "sidebar.left") {
            MenuContent(app: appDelegate)
                .environment(appDelegate.settings)
                .environment(appDelegate.store)
                .environment(appDelegate.sync)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let settings = AppSettings()
    let store = TabStore()
    let favicons = FaviconStore()
    let rows = SidebarRows()
    /// Sync (docs/adr/0001-sync-through-a-folder.md): the Profile's lists kept in the Side Tabs folder.
    private(set) lazy var sync = Sync(store: store)
    private(set) lazy var updater = Updater(settings: settings)
    private lazy var tabCleanup = TabCleanupScheduler(store: store, settings: settings)
    /// "Close folders when Safari opens" (#90).
    private lazy var foldersOnSafariLaunch = FoldersOnSafariLaunch(store: store) { [settings] in settings.closesFoldersWhenSafariOpens }

    private let bridge = ExtensionBridge()
    private let tracker = SafariTracker()
    private let accessibilityWatcher = AccessibilityWatcher()
    /// Sleep, the screen locked and the like, when the extension's silence doesn't count (#45).
    private let holdWatcher = HoldWatcher()
    private var dock: DockController?
    /// The keyboard shortcut set in Settings → Sidebar (#112).
    private lazy var sidebarShortcut = SidebarShortcut(settings: settings) { [weak self] in self?.sidebarShortcutPressed() }
    /// The profile buttons in the bottom bar, and switching between profiles (#33).
    private lazy var safariProfiles = SafariProfiles(tracker: tracker, store: store, settings: settings)
    /// Swiping left or right on the sidebar to switch profiles (#72).
    private lazy var sidebarSwipe = SidebarSwipe(profiles: safariProfiles, store: store)
    private var welcomeWindow: FittedWindow?
    private var settingsWindow: FittedWindow?
    private var settingsTabs: SettingsTabs?
    /// Import from Arc (#87), and what it shows. A new one each time it's opened after closing.
    private var arcImportWindow: FittedWindow?
    private var arcImport: ArcImportModel?
    /// Side Tabs' own windows, any of which keeps Safari from being brought forward while it shows.
    private var ownWindows: [NSWindow?] { [welcomeWindow, settingsWindow, arcImportWindow] }
    /// Set while Side Tabs activates itself to show one of its own windows.
    private var presentingOwnWindow = false
    /// Set when quitting to relaunch into an update.
    private var relaunchingForUpdate = false
    private let launchedAt = Date()

    func applicationDidFinishLaunching(_ notification: Notification) {
        replaceOlderCopies()
        if !AppLocation.isInApplicationsFolder, AppLocation.offerToMove() {
            return
        }
        // Before the sidebar first shows, so it never shows folders that are about to close.
        foldersOnSafariLaunch.start()
        sync.profileNames = { [weak self] in self?.safariProfiles.syncNames ?? [:] }
        sync.onFileMoved = { [weak self] folder in
            // Not in the middle of the pass that noticed.
            DispatchQueue.main.async { self?.askWhereSyncFolderWent(folder) }
        }
        store.onSave = { [weak self] in self?.sync.listsSaved() }
        sync.start()

        let panel = SidebarPanel(rootView: SidebarView()
            .environment(store)
            .environment(settings)
            .environment(favicons)
            .environment(rows)
            .environment(safariProfiles)
            .environment(sidebarSwipe)
            // The gear in the sidebar's bottom bar (#43).
            .environment(\.showSideTabsSettings, ShowSettingsAction { [weak self] in self?.showSettings() }))
        let dock = DockController(panel: panel, tracker: tracker, settings: settings, store: store)
        // No looks at Safari's window while it's held back (#78).
        dock.currentHolds = { [holdWatcher] in holdWatcher.holds }
        self.dock = dock

        bridge.onMessage = { [store, favicons] message in
            favicons.extensionIsReachable()
            if message.type == "icon", let url = message.object["url"] as? String {
                favicons.receive(url: url, data: (message.object["data"] as? String).flatMap { Data(base64Encoded: $0) })
            }
            return store.handleMessage(message)
        }
        bridge.start()

        store.sendCommand = { [weak self] command, failed in
            self?.bridge.send(command, failed: failed)
        }
        // Safari running another copy's extension (#67): commands fail, and the store has this app's registered
        // in its place.
        bridge.onNoExtensionFound = { [store] in store.commandFoundNoExtension() }
        store.repairExtensionRegistration = { reported, done in
            ExtensionRegistration.repair(reported: reported, done: done)
        }
        store.currentHolds = { [holdWatcher] in holdWatcher.holds }
        holdWatcher.onChange = { [store, weak self] in
            store.holdsMayHaveChanged()
            self?.dock?.holdsMayHaveChanged()
            self?.safariProfiles.holdsMayHaveChanged()
        }
        holdWatcher.start()
        store.holdsMayHaveChanged()
        favicons.requestIcons = { [weak self] urls in
            guard let self else { return }
            var command: [String: Any] = ["action": "fetchIcons", "urls": urls]
            // Any profile can fetch any icon, so when one is known, only ask it.
            if let instance = store.currentWindow?.instance {
                command["instance"] = instance
            }
            bridge.send(command)
        }
        // Delete Folder on a folder with pinned items inside (#76). Asked from a menu, so only once it has closed.
        store.confirmFolderDeletion = { [weak self] answer in
            DispatchQueue.main.async {
                answer(self?.confirmFolderDeletion() ?? false)
            }
        }
        store.onToggleSidebar = { [weak self] in self?.toggleSidebar() }
        store.onRenameStateChanged = { [weak self] editing in self?.dock?.setEditing(editing) }
        store.onOpenAddressBar = { [weak self] in self?.dock?.openSafariAddressBar() }
        store.lastPointerDown = { [weak panel] in panel?.lastMouseDown ?? .distantPast }
        // A press on the Settings gear (#43) doesn't bring Safari forward, which is what normally puts the
        // docked sidebar back behind Safari's window after a click. Lay it out again instead, so it goes
        // back there even if the press opens nothing or macOS doesn't let Side Tabs come forward.
        panel.onMouseDownKeepingSafariBehind = { [weak self] in
            DispatchQueue.main.async { self?.dock?.update(makeRoom: false) }
        }
        // A middle click on a tab row closes the tab, and one on an open bookmark closes the
        // bookmark's tab, like its "−" (a closed bookmark has nothing to close). Neither switches to
        // the tab first: only a left press does that. (Safari has already been brought forward by
        // then, like for any click.)
        panel.onScroll = { [sidebarSwipe] event in sidebarSwipe.handle(event) }
        if let view = panel.contentView {
            sidebarSwipe.attach(to: view)
        }
        panel.onMiddleClick = { [weak self] point in
            guard let self else { return false }
            if let key = rows.tab(at: point), let tab = store.tab(for: key) {
                store.close([tab], instance: key.instance)
                return true
            }
            if let id = rows.bookmark(at: point) {
                return store.closeBookmarkTab(id)
            }
            return false
        }
        store.pressTab = { [weak self] target, completion in
            guard let self else {
                completion(.fallback("the app is shutting down"))
                return
            }
            tracker.pressTab(target, then: completion)
        }
        store.checkSelection = { [weak self] windowTitles, completion in
            guard let self else {
                completion(.unknown("the app is shutting down"))
                return
            }
            tracker.selectedTab(windowTitles: windowTitles, then: completion)
        }

        dock.start()
        sidebarShortcut.start()
        // Notices clicks on Safari's Dock icon while the minimize setting needs it (#42).
        safariProfiles.dockIconWatcher = SafariDockIconWatcher()
        safariProfiles.currentHolds = { [holdWatcher] in holdWatcher.holds }
        safariProfiles.start()
        store.requestSnapshot()
        tabCleanup.start()

        accessibilityWatcher.onGranted = { AccessibilityWatcher.relaunch() }
        accessibilityWatcher.start()

        if AppLocation.isInApplicationsFolder {
            settings.turnOnLaunchAtLoginByDefault()
        }
        showSetupIfNeeded()

        updater.isBusy = { [weak self] in
            guard let self else { return true }
            return self.store.renaming != nil || self.ownWindows.contains { $0?.isVisible == true }
        }
        updater.willRelaunch = { [weak self] in self?.relaunchingForUpdate = true }
        updater.start()
    }

    /// Setup shows until Accessibility and the Safari extension are both on, and again right
    /// after the restart that follows granting Accessibility. After that, Side Tabs starts
    /// quietly in the menu bar. (The sidebar itself explains website access if it's missing.)
    private func showSetupIfNeeded() {
        if CommandLine.arguments.contains(AccessibilityWatcher.resumeSetupArgument) || !Permissions.accessibilityGranted {
            showWelcome()
            return
        }
        // Copies set up before Sync ask for Documents access at their first launch after the update (decision 13).
        if sync.needsDocumentsStep {
            showWelcome()
            return
        }
        guard !settings.hasCompletedSetup else { return }
        Task { @MainActor in
            if await Permissions.extensionEnabled() {
                settings.hasCompletedSetup = true
            } else {
                showWelcome()
            }
        }
    }

    /// The most recently opened copy wins, so opening a freshly downloaded update takes
    /// over from the old one still running (and from a copy opened off the disk image).
    /// The old copy has to be gone first: it holds the extension's message port.
    private func replaceOlderCopies() {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0 != NSRunningApplication.current }
        guard !others.isEmpty else { return }
        others.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(3)
        while others.contains(where: { !$0.isTerminated }) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        others.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // After an update, the new copy docks right where this one is, so leave Safari's
        // window alone rather than widening it only to narrow it again a second later.
        if !relaunchingForUpdate {
            dock?.restoreSafariFrame(waiting: true)
        }
        store.save()
        sync.saveBeforeQuitting()
        safariProfiles.saveIfNeeded()
        // A quit right after launch would otherwise leave state.json.bak's temporary file half written (#59).
        SavedFile.waitForBackups()
    }

    /// Side Tabs only becomes the active app to show its own windows, or when the sidebar
    /// itself is picked, e.g. in Mission Control. In that case the user wants Safari.
    func applicationDidBecomeActive(_ notification: Notification) {
        let ownWindowShowing = ownWindows.contains { $0?.isVisible == true }
        guard !presentingOwnWindow, !ownWindowShowing, NSApp.modalWindow == nil else { return }
        dock?.bringSafariForward()
    }

    /// Opening Side Tabs again while it runs (from Finder, Spotlight or Launchpad) shows
    /// Settings, since it has no Dock icon. Not right after launch, though: those reopens
    /// come from two things starting it at once, such as an update relaunching it while
    /// Safari's extension starts it too, not from the user.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if Date().timeIntervalSince(launchedAt) > 10 {
            showSettings()
        }
        return false
    }

    /// The toolbar button, its keyboard shortcut, and the menu bar item. In full screen, and when
    /// the sidebar hides automatically, it's a hover overlay, so this slides it out or away instead
    /// of turning it off. Turning it on there slides it out too, once it has its place (#91).
    func toggleSidebar() {
        if settings.sidebarVisible, let dock, dock.togglesOverlay {
            dock.toggleOverlay()
        } else {
            if !settings.sidebarVisible {
                dock?.sidebarTurnedOnByPress()
            }
            settings.sidebarVisible.toggle()
        }
    }

    /// The shortcut set in Settings: what the toolbar button does, except where that button couldn't be clicked
    /// (`SidebarShortcutRules.acts`). A rename in progress ends first, keeping what's typed, as a click there ends it.
    private func sidebarShortcutPressed() {
        let wasOn = settings.sidebarVisible
        dock?.findPlace { [weak self] hasPlace in
            // Finding it can wait on Safari: by now the sidebar may have been turned on, or another app be in front.
            guard let self, settings.sidebarVisible == wasOn, tracker.isSafariFrontmost,
                  SidebarShortcutRules.acts(hasPlace: hasPlace, dragging: NSEvent.pressedMouseButtons != 0) else { return }
            store.renameClick(at: nil)
            toggleSidebar()
        }
    }

    func showWelcome() {
        if welcomeWindow == nil {
            let view = WelcomeView(
                onFinish: { [weak self] in
                    self?.welcomeWindow?.close()
                    self?.dock?.bringSafariForward()
                },
                onLater: { [weak self] in
                    self?.welcomeWindow?.close()
                },
                onStepCompleted: { [weak self] in
                    // The step was finished in System Settings or Safari; show what's next.
                    guard let window = self?.welcomeWindow, window.isVisible else { return }
                    self?.present(window)
                }
            )
            .environment(store)
            .environment(settings)
            .environment(sync)
            welcomeWindow = makeWindow(title: "Set Up Side Tabs", content: view)
        }
        present(welcomeWindow)
    }

    func showSettings() {
        if settingsWindow == nil {
            let tabs = SettingsTabs(sync: sync, status: SettingsStatus(), updater: updater) { tab in
                tab
                    .environment(settings)
                    .environment(safariProfiles)
                    .environment(\.showArcImport, ShowArcImportAction { [weak self] in self?.showArcImport() })
            }
            let window = FittedWindow(title: "Side Tabs Settings", content: tabs)
            window.toolbarStyle = .preference
            window.delegate = self
            tabs.follow(window)
            settingsTabs = tabs
            settingsWindow = window
        }
        settingsTabs?.willShow()
        present(settingsWindow)
        settingsTabs?.didShow()
    }

    /// Import from Arc (#87), in front of Safari as Settings is. Arc's file is read once as it opens, off the main
    /// thread; one already open just comes forward.
    func showArcImport() {
        if let window = arcImportWindow, window.isVisible {
            present(window)
            return
        }
        let model = ArcImportModel(profiles: safariProfiles, store: store)
        let view = ArcImportWindow(model: model) { [weak self] in self?.arcImportWindow?.close() }
        let window = makeWindow(title: "Import from Arc", content: view)
        model.bringForward = { [weak self, weak window] in
            guard let window, window.isVisible else { return }
            self?.present(window)
        }
        arcImport = model
        arcImportWindow = window
        model.read()
        present(window)
    }

    /// Asks whether to delete a folder that holds pinned items (#76), with No as the default (Return or Escape).
    /// The sidebar is ordered behind Safari's window, so a sheet on it would be hidden: the question comes up in
    /// front of Safari, as Settings does, and Safari comes back in front once it's answered.
    private func confirmFolderDeletion() -> Bool {
        presentingOwnWindow = true
        defer {
            presentingOwnWindow = false
            dock?.bringSafariForward()
        }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = TabStore.folderDeletionQuestion
        alert.alertStyle = .warning
        alert.addButton(withTitle: "No").keyEquivalent = "\r"
        alert.addButton(withTitle: "Yes").keyEquivalent = ""
        // In front of Safari even if macOS doesn't let Side Tabs come forward.
        alert.window.level = .modalPanel
        let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, NSApp.modalWindow === alert.window else { return event }
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
            return nil
        }
        defer {
            if let escape { NSEvent.removeMonitor(escape) }
        }
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// This Mac's file has gone from the Side Tabs folder (decision 17): most likely another Mac moved the folder with
    /// Change…. Asked once, in front of Safari, as setup comes up when Accessibility access is lost.
    private func askWhereSyncFolderWent(_ folder: URL) {
        presentingOwnWindow = true
        defer {
            presentingOwnWindow = false
        }
        NSApp.activate()
        let place = SyncFolder.describe(folder)
        let alert = NSAlert()
        alert.messageText = "Did you move your Side Tabs folder on another Mac?"
        alert.informativeText = "Your Favorites and Pinned aren't in “\(place.name)” in \(place.parent) anymore. Choose where they are now to keep syncing on this Mac."
        alert.addButton(withTitle: "Choose Folder…")
        alert.addButton(withTitle: "Turn Off Sync")
        alert.window.level = .modalPanel
        if alert.runModal() == .alertFirstButtonReturn {
            if let chosen = SyncFolderPicker.choose(startingAt: folder, message: "Choose the folder your Favorites and Pinned are in now.") {
                sync.changeFolder(to: chosen)
            }
        } else {
            sync.turnOffAfterMove()
        }
        dock?.bringSafariForward()
    }

    private func makeWindow<Content: View>(title: String, content: Content) -> FittedWindow {
        let window = FittedWindow(title: title, content: FittedContent(rootView: content))
        window.delegate = self
        return window
    }

    /// Side Tabs has nothing to show once its last window closes, so step aside and let
    /// macOS give focus back to the previous app instead of leaving keystrokes going nowhere.
    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        if closing != nil, closing === arcImportWindow {
            arcImport?.stop()
            arcImport = nil
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let stillOpen = self.ownWindows.contains { $0 !== closing && $0?.isVisible == true }
            if !stillOpen && NSApp.isActive {
                NSApp.deactivate()
            }
        }
    }

    /// macOS may refuse to make Side Tabs the active app, e.g. right after it restarts itself
    /// while System Settings is in front. Then `makeKeyAndOrderFront` leaves the window
    /// behind the active app, so also order it front regardless; clicking it activates us.
    private func present(_ window: FittedWindow?) {
        window?.fit(because: .showing)
        presentingOwnWindow = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.presentingOwnWindow = false
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

/// The core of #42 talks to the Dock icon watcher through this protocol (SafariDockIconWatching.swift).
/// Declared here, where both are compiled, since the checks compile each on its own.
extension SafariDockIconWatcher: SafariDockIconWatching {}
