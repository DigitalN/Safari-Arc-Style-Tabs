import AppKit
import os

// "Close folders when Safari opens" (#90). With it on, each time Safari launches every folder in every profile's
// Pinned list closes, at every depth, and that's saved. It's Safari launching that counts, not Side Tabs: Side Tabs
// usually runs for days, and an update or restart of it while Safari keeps running leaves the folders alone. A Mac
// restart counts, since Safari opens again.
//
// Side Tabs sees a launch as it happens when it's running. When it starts with Safari already running, it compares
// Safari's launch date with the one it last saw, which it saves: a different one is a Safari it hasn't seen launch
// yet. The rule is kept apart from AppKit, so Tests/StoreChecks can check it.

/// Which launches of Safari close the folders.
nonisolated enum SafariLaunchRule {
    /// How far apart two launch dates can be and still be one launch. `NSRunningApplication.launchDate` doesn't
    /// change while Safari runs, but a saved date may not come back to the last fraction of a second.
    static let sameLaunch: TimeInterval = 1

    /// Whether Safari, running since `launch`, launched since the launch Side Tabs last saw (`lastSeen`).
    /// `sawItLaunch` says Side Tabs was told of this launch as it happened, rather than finding Safari running when it
    /// started. Seeing one launch both ways (Side Tabs starting while Safari is still launching) counts once. With no
    /// launch saved, only one seen happening counts: Side Tabs can't tell whether a Safari it finds running is new.
    static func isNewLaunch(_ launch: Date, lastSeen: Date?, sawItLaunch: Bool) -> Bool {
        if let lastSeen {
            return abs(launch.timeIntervalSince(lastSeen)) > sameLaunch
        }
        return sawItLaunch
    }
}

extension TabStore {
    /// Closes every folder in every profile's Pinned list, at every depth, and saves that at once. A closed folder
    /// still shows its active item under it (`PinnedOutline`), so the current tab is never hidden. Says how many
    /// folders were open.
    @discardableResult
    func closeEveryPinnedFolder() -> Int {
        let open = bookmarkLists.pinned.values.flatMap(\.allFolders).filter(\.isOpen)
        guard !open.isEmpty else { return 0 }
        for folder in open {
            setFolderOpen(folder.id, false)
        }
        save()
        return open.count
    }
}

/// Watches Safari launch, and closes the Pinned folders when the setting is on (`SafariLaunchRule`). It's told of
/// launches by NSWorkspace; nothing polls.
final class FoldersOnSafariLaunch {
    static let safariBundleID = "com.apple.Safari"

    /// Where the launch date Side Tabs last saw is kept: in the app's defaults, beside the setting.
    struct LaunchMemory {
        var load: () -> Date?
        var save: (Date) -> Void

        static let key = "safariLaunchSeen"

        static var standard: LaunchMemory {
            LaunchMemory(
                load: { UserDefaults.standard.object(forKey: key) as? Date },
                save: { UserDefaults.standard.set($0, forKey: key) }
            )
        }
    }

    private let store: TabStore
    private let isOn: () -> Bool
    private var memory: LaunchMemory
    private var token: NSObjectProtocol?
    private let log = Logger(subsystem: SideTabsBridge.appBundleIdentifier, category: "folders")

    init(store: TabStore, isOn: @escaping () -> Bool, memory: LaunchMemory = .standard) {
        self.store = store
        self.isOn = isOn
        self.memory = memory
    }

    /// Looks at the Safari running now, if one is, and starts watching for launches.
    func start() {
        guard token == nil else { return }
        token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.safariBundleID else { return }
            let launch = app.launchDate
            MainActor.assumeIsolated {
                self?.safariIsRunning(launchedAt: launch, sawItLaunch: true)
            }
        }
        if let safari = NSRunningApplication.runningApplications(withBundleIdentifier: Self.safariBundleID).first {
            safariIsRunning(launchedAt: safari.launchDate, sawItLaunch: false)
        }
    }

    /// Safari is running since `launch`: Side Tabs saw it launch (`sawItLaunch`), or found it running when it started.
    /// The date is kept whether the setting is on or not, so turning it on later doesn't count a launch from before.
    func safariIsRunning(launchedAt launch: Date?, sawItLaunch: Bool) {
        guard let launch else {
            log.notice("Safari's launch date is unknown; folders left as they are")
            return
        }
        guard SafariLaunchRule.isNewLaunch(launch, lastSeen: memory.load(), sawItLaunch: sawItLaunch) else { return }
        if isOn() {
            let closed = store.closeEveryPinnedFolder()
            log.notice("Safari launched; closed \(closed) open folder(s) in Pinned")
        }
        memory.save(launch)
    }
}
