import SwiftUI

/// One tab of Settings. SettingsTabs puts each in the window under the tabs across its top.
struct SettingsTabView: View {
    let tab: SettingsTab
    /// The app's one updater, the menu bar menu's too, so the two show the same state at the same moment.
    let updater: Updater

    var body: some View {
        switch tab {
        case .general: GeneralSettings(updater: updater)
        case .sidebar: SidebarSettings()
        case .tabs: TabsSettings()
        case .profiles: ProfilesSettings()
        case .sync: SyncSettings()
        }
    }
}

/// A tab's settings, as tall as they need when the window gives them that (FittedWindow), and scrolling when it can't.
private struct SettingsForm<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .frame(width: 480)
    }
}

private struct GeneralSettings: View {
    let updater: Updater

    @Environment(AppSettings.self) private var settings
    @Environment(SettingsStatus.self) private var status

    var body: some View {
        @Bindable var settings = settings
        SettingsForm {
            Section {
                Toggle("Open at login", isOn: Binding(
                    get: { settings.launchAtLoginStatus() },
                    set: { settings.launchAtLogin = $0 }
                ))
                Toggle(isOn: $settings.updatesAutomatically) {
                    Text("Update automatically")
                    Text("Checks GitHub when Safari starts and installs new versions when you're not using your Mac.")
                }
                // The menu bar menu's control, beside the same version line (#70). While the updater is
                // busy it's a button that can't be clicked, as the menu greys its item out.
                LabeledContent("Side Tabs \(Updater.currentVersion)") {
                    let update = UpdateControl(updater.status)
                    Button(update.title) { updater.checkNow() }
                        .disabled(!update.isButton)
                }
                ArcImportButton(fileExists: status.arcFileExists)
            }

            Section("Permissions") {
                LabeledContent("Accessibility") {
                    if status.accessibility {
                        Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Grant Access…") { Permissions.requestAccessibility() }
                    }
                }
                LabeledContent("Safari extension") {
                    if status.extensionEnabled == true {
                        Label("On", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Open Safari Extensions") { Permissions.openExtensionSettings() }
                    }
                }
            }
        }
    }
}

private struct SidebarSettings: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        SettingsForm {
            Section {
                Toggle("Show sidebar", isOn: $settings.sidebarVisible)
                Toggle(isOn: $settings.hidesAutomatically) {
                    Text("Hide sidebar automatically")
                    Text("Safari keeps its whole window. The sidebar slides out when you point at the window's left edge or click the Side Tabs button.")
                }
                ShortcutRecorderRow(shortcut: $settings.sidebarShortcut)
                LabeledContent("Width") {
                    HStack {
                        Slider(value: $settings.width, in: AppSettings.widthRange, step: 10)
                        Text("\(Int(settings.width)) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }
                Toggle("Show Favorites and Pinned", isOn: $settings.showBookmarks)
                Toggle("Close folders when Safari opens", isOn: $settings.closesFoldersWhenSafariOpens)
            }
        }
    }
}

private struct TabsSettings: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        SettingsForm {
            Section {
                Picker("Close buttons", selection: $settings.closeButtonMode) {
                    Text("Current tab and on hover").tag(AppSettings.CloseButtonMode.hover)
                    Text("Every tab").tag(AppSettings.CloseButtonMode.always)
                }
                Toggle(isOn: $settings.closesUnviewedTabs) {
                    Text("Close tabs I haven't looked at")
                    Text("Closed tabs are listed at the bottom left of the sidebar, where you can reopen them. Tabs of favorites and pinned items, tabs pinned in Safari, tabs playing sound and private windows stay open.")
                }
                Picker("Close after", selection: $settings.unviewedTabInterval) {
                    ForEach(CleanupInterval.allCases) { interval in
                        Text(interval.label).tag(interval)
                    }
                }
                .disabled(!settings.closesUnviewedTabs)
            }
        }
    }
}

/// Always there, even with one profile, where it does nothing, so Settings doesn't change with what Safari reports.
private struct ProfilesSettings: View {
    @Environment(AppSettings.self) private var settings
    @Environment(SettingsStatus.self) private var status

    var body: some View {
        @Bindable var settings = settings
        SettingsForm {
            Section {
                ProfileOrderList()
                Toggle(isOn: $settings.minimizesOtherProfiles) {
                    Text("Minimize other profiles' windows")
                    Text("When you switch profiles, the other profiles' windows are minimized, so Mission Control shows only the profile you're using. Private and full-screen windows stay open.")
                }
                if DockMinimizeOption.recommends(
                    minimizesOtherProfiles: settings.minimizesOtherProfiles,
                    minimizesIntoApplicationIcon: status.minimizesIntoApplicationIcon
                ) {
                    LabeledContent {
                        Button("Open Desktop & Dock") {
                            if let url = DockMinimizeOption.settingsURL {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    } label: {
                        Text("Turn on “Minimize windows into application icon” so these windows don't fill the Dock. The Scale effect makes switching quicker.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

/// Settings → Sync (decision 21): the toggle, the Side Tabs folder with Change…, and a line only when something's wrong.
private struct SyncSettings: View {
    @Environment(Sync.self) private var sync

    var body: some View {
        SettingsForm {
            Section { rows }
        }
    }

    @ViewBuilder private var rows: some View {
        Toggle(isOn: Binding(get: { sync.isEnabled }, set: { sync.setEnabled($0) })) {
            Text("Sync Favorites and Pinned")
            Text("Your other Macs that use the same folder show the same lists.")
        }
        LabeledContent("Folder") {
            HStack {
                Text(sync.folderDisplay)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Change…") {
                    if let chosen = SyncFolderPicker.choose(startingAt: sync.folder, message: "Choose a folder for your Favorites and Pinned. They move there from the folder they're in now.") {
                        sync.changeFolder(to: chosen)
                    }
                }
            }
        }
        if let problem = sync.problem {
            LabeledContent {
                if sync.status == .needsAccess && sync.isEnabled {
                    Button("Allow Access…") { sync.askForDocumentsAccess() }
                } else if !sync.isEnabled {
                    Button("Open Privacy & Security") { SyncFolderPicker.openFilesAndFoldersSettings() }
                }
            } label: {
                Text(problem)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Picking the Side Tabs folder: Settings' Change…, and the question when this Mac's file has gone (decision 17).
enum SyncFolderPicker {
    static func choose(startingAt folder: URL, message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = message
        // Opens where the folder is. The panel itself looks (it runs outside Side Tabs), so nothing here touches
        // Documents before setup asks for it (decision 13); one that isn't there opens the panel at its usual place.
        panel.directoryURL = folder
        NSApp.activate()
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Privacy & Security → Files & Folders, where Documents access can be given after it was declined.
    static func openFilesAndFoldersSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }
}
