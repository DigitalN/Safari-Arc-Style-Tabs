// The tabs across the top of Settings, and when each shows a dot. Kept apart from the window and its views so a check can
// compile the rules without them.

/// A tab of Settings, in the order they show.
nonisolated enum SettingsTab: String, CaseIterable {
    case general, sidebar, tabs, profiles, sync

    var title: String {
        switch self {
        case .general: "General"
        case .sidebar: "Sidebar"
        case .tabs: "Tabs"
        case .profiles: "Profiles"
        case .sync: "Sync"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .sidebar: "sidebar.left"
        case .tabs: "square.on.square"
        case .profiles: "person.crop.circle"
        case .sync: "arrow.triangle.2.circlepath"
        }
    }

    /// What VoiceOver reads for the tab.
    func accessibilityLabel(hasDot: Bool) -> String {
        hasDot ? "\(title), needs attention" : title
    }

    /// The tabs with a dot: something in them needs the user. Never for something the user chose to turn off.
    ///
    /// `extensionEnabled` is nil until Safari has first been asked, which shows no dot.
    static func needingAttention(
        accessibility: Bool, extensionEnabled: Bool?, syncEnabled: Bool, syncStatus: Sync.Status
    ) -> Set<SettingsTab> {
        var tabs: Set<SettingsTab> = []
        if !accessibility || extensionEnabled == false {
            tabs.insert(.general)
        }
        if syncEnabled && needsUser(syncStatus) {
            tabs.insert(.sync)
        }
        return tabs
    }

    /// Whether what's wrong with Sync needs the user. Files iCloud Drive is still downloading (`.waiting`) don't: they
    /// arrive by themselves. `Sync.problem` has a line for that one and, with Sync off, for Documents access declined;
    /// neither gets a dot.
    private static func needsUser(_ status: Sync.Status) -> Bool {
        switch status {
        case .needsAccess, .unreachable, .readOnly, .backupFailed, .moved: true
        case .off, .on, .waiting: false
        }
    }
}
