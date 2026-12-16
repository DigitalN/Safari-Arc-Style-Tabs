import Foundation

// Checks for the tabs across the top of Settings (SettingsTab.swift): their order, and when each shows a dot. No Sync or
// store is made here, so nothing reads the Side Tabs folder or the app's settings.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

func dots(accessibility: Bool = true, extensionEnabled: Bool? = true, sync: Bool = true, _ status: Sync.Status = .on) -> Set<SettingsTab> {
    SettingsTab.needingAttention(accessibility: accessibility, extensionEnabled: extensionEnabled, syncEnabled: sync, syncStatus: status)
}

check(SettingsTab.allCases.map(\.title) == ["General", "Sidebar", "Tabs", "Profiles", "Sync"], "the tabs, in order, General first")
check(SettingsTab.sync.accessibilityLabel(hasDot: true) == "Sync, needs attention", "VoiceOver reads that a tab with a dot needs attention")
check(SettingsTab.sync.accessibilityLabel(hasDot: false) == "Sync", "and only its name without one")
check(dots().isEmpty, "everything on and working: no dots")

// MARK: - General

check(dots(accessibility: false) == [.general], "Accessibility off")
check(dots(extensionEnabled: false) == [.general], "the Safari extension off")
check(dots(accessibility: false, extensionEnabled: false) == [.general], "both off")
check(dots(extensionEnabled: nil).isEmpty, "Safari hasn't answered yet: no dot that goes away a moment later")
check(dots(accessibility: false, extensionEnabled: nil) == [.general], "but Accessibility is known at once")

// MARK: - Sync

let wrong: [Sync.Status] = [.needsAccess, .unreachable, .readOnly, .backupFailed, .moved]
for status in wrong {
    check(dots(status) == [.sync], "\(status): a dot while Sync is on")
    check(dots(sync: false, status).isEmpty, "\(status): none with Sync off")
}
check(dots(.waiting).isEmpty, "files still downloading from iCloud Drive need nothing from the user")
check(dots(sync: false, .off).isEmpty, "Sync off, by the user or because Documents access was declined: no dot")
check(dots(accessibility: false, .moved) == [.general, .sync], "both tabs at once")

if failures > 0 {
    print("\(failures) Settings tab check(s) failed")
    exit(1)
}
print("Settings tab checks passed")
