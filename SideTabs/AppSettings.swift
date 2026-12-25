import Foundation
import Observation
import ServiceManagement

@Observable
final class AppSettings {
    enum CloseButtonMode: String, CaseIterable, Identifiable {
        case hover, always
        var id: String { rawValue }
    }

    static let widthRange: ClosedRange<Double> = 180...420

    var sidebarVisible: Bool {
        didSet { defaults.set(sidebarVisible, forKey: "sidebarVisible") }
    }

    /// Keep the sidebar out of the way in normal windows too, as in full screen: Safari keeps its
    /// whole window, and the sidebar slides out over the page from the window's left edge.
    var hidesAutomatically: Bool {
        didSet { defaults.set(hidesAutomatically, forKey: "hidesSidebarAutomatically") }
    }

    /// The keys that show or hide the sidebar while Safari is in front (#112, SidebarShortcut). None until the user sets them.
    var sidebarShortcut: KeyShortcut? {
        didSet {
            if let sidebarShortcut {
                defaults.set(sidebarShortcut.saved, forKey: "sidebarShortcut")
            } else {
                defaults.removeObject(forKey: "sidebarShortcut")
            }
        }
    }

    var width: Double {
        didSet { defaults.set(width, forKey: "sidebarWidth") }
    }

    var closeButtonMode: CloseButtonMode {
        didSet { defaults.set(closeButtonMode.rawValue, forKey: "closeButtonMode") }
    }

    /// Show Favorites and Pinned (#34). The key is still the one from when they were Bookmarks.
    var showBookmarks: Bool {
        didSet { defaults.set(showBookmarks, forKey: "showBookmarks") }
    }

    /// Close every folder in every profile's Pinned list each time Safari launches (#90, FoldersOnSafariLaunch).
    var closesFoldersWhenSafariOpens: Bool {
        didSet { defaults.set(closesFoldersWhenSafariOpens, forKey: "closeFoldersWhenSafariOpens") }
    }

    /// Close tabs nobody has looked at for `unviewedTabInterval` (TabCleanup.swift).
    var closesUnviewedTabs: Bool {
        didSet { defaults.set(closesUnviewedTabs, forKey: "closeUnviewedTabs") }
    }

    var unviewedTabInterval: CleanupInterval {
        didSet { defaults.set(unviewedTabInterval.rawValue, forKey: "closeUnviewedTabsAfter") }
    }

    /// Minimize the windows of the profiles not in use, so Mission Control shows only the current
    /// profile's windows (#42).
    var minimizesOtherProfiles: Bool {
        didSet { defaults.set(minimizesOtherProfiles, forKey: "minimizesOtherProfiles") }
    }

    /// Check GitHub for new versions and install them in the background.
    var updatesAutomatically: Bool {
        didSet { defaults.set(updatesAutomatically, forKey: "updatesAutomatically") }
    }

    /// Accessibility and the Safari extension have both been turned on.
    var hasCompletedSetup: Bool {
        didSet { defaults.set(hasCompletedSetup, forKey: "hasCompletedSetup") }
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                NSLog("Side Tabs: could not change login item: \(error)")
            }
            launchAtLoginRevision += 1
        }
    }

    /// Bumped so views re-read `launchAtLogin`, which lives in ServiceManagement.
    private var launchAtLoginRevision = 0

    /// Open at login starts out on. It's only switched on once, so turning it off sticks.
    /// Call this from Applications: the login item points at wherever the app is running.
    func turnOnLaunchAtLoginByDefault() {
        guard !defaults.bool(forKey: "launchAtLoginDefaultApplied") else { return }
        defaults.set(true, forKey: "launchAtLoginDefaultApplied")
        if !launchAtLogin {
            launchAtLogin = true
        }
    }

    @ObservationIgnored private let defaults = UserDefaults.standard

    init() {
        defaults.register(defaults: [
            "sidebarVisible": true,
            "hidesSidebarAutomatically": false,
            "sidebarWidth": 260.0,
            "closeButtonMode": CloseButtonMode.hover.rawValue,
            "showBookmarks": true,
            "closeFoldersWhenSafariOpens": false,
            "closeUnviewedTabs": false,
            "closeUnviewedTabsAfter": CleanupInterval.oneDay.rawValue,
            "minimizesOtherProfiles": false,
            "hasCompletedSetup": false,
            "updatesAutomatically": true,
        ])
        sidebarVisible = defaults.bool(forKey: "sidebarVisible")
        hidesAutomatically = defaults.bool(forKey: "hidesSidebarAutomatically")
        sidebarShortcut = KeyShortcut(saved: defaults.object(forKey: "sidebarShortcut"))
        width = defaults.double(forKey: "sidebarWidth").clamped(to: Self.widthRange)
        closeButtonMode = CloseButtonMode(rawValue: defaults.string(forKey: "closeButtonMode") ?? "") ?? .hover
        showBookmarks = defaults.bool(forKey: "showBookmarks")
        closesFoldersWhenSafariOpens = defaults.bool(forKey: "closeFoldersWhenSafariOpens")
        closesUnviewedTabs = defaults.bool(forKey: "closeUnviewedTabs")
        unviewedTabInterval = CleanupInterval(rawValue: defaults.string(forKey: "closeUnviewedTabsAfter") ?? "") ?? .oneDay
        minimizesOtherProfiles = defaults.bool(forKey: "minimizesOtherProfiles")
        hasCompletedSetup = defaults.bool(forKey: "hasCompletedSetup")
        updatesAutomatically = defaults.bool(forKey: "updatesAutomatically")
    }

    func launchAtLoginStatus() -> Bool {
        _ = launchAtLoginRevision
        return launchAtLogin
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
