import ApplicationServices
import SafariServices
import SwiftUI

enum Permissions {
    static var accessibilityGranted: Bool { AccessibilityAccess.isGranted }

    /// macOS 27 renamed the Accessibility list in Privacy & Security.
    static var accessibilityPaneName: String {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
            ? "Device Control and Data Access"
            : "Accessibility"
    }

    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func extensionEnabled() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSafariExtensionManager.getStateOfSafariExtension(withIdentifier: SideTabsBridge.extensionBundleIdentifier) { state, _ in
                continuation.resume(returning: state?.isEnabled ?? false)
            }
        }
    }

    static func openExtensionSettings() {
        SFSafariApplication.showPreferencesForExtension(withIdentifier: SideTabsBridge.extensionBundleIdentifier)
    }
}

/// First-run setup: one step at a time, coming back to the front as each step is done in
/// System Settings or Safari, and ending on a summary of where things are.
struct WelcomeView: View {
    /// "Start Browsing" on the final screen.
    let onFinish: () -> Void
    /// "Finish Later": close without marking setup complete.
    let onLater: () -> Void
    /// A step was just completed elsewhere; bring this window back to the front.
    let onStepCompleted: () -> Void

    @Environment(TabStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(Sync.self) private var sync
    @State private var accessibility = Permissions.accessibilityGranted
    @State private var extensionEnabled = false
    @State private var askedForAccessibilityAt: Date?
    @State private var now = Date()
    /// The window is kept when it closes, so the checks below go by whether it's open (#83).
    @State private var windowIsOpen = false

    private var websiteAccess: Bool { store.hasData && !store.lacksWebsiteAccess }

    /// The first step that isn't done yet; nil once everything is.
    private var currentStep: Int? {
        [accessibility, extensionEnabled, websiteAccess, !sync.needsDocumentsStep].firstIndex(of: false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Welcome to Side Tabs")
                        .font(.title2.bold())
                    Text("Your Safari tabs, in a sidebar. Setup takes about a minute.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(24)

            if let current = currentStep {
                VStack(spacing: 8) {
                    accessibilityStep(state(of: 0, current: current))
                    extensionStep(state(of: 1, current: current))
                    websiteStep(state(of: 2, current: current))
                    syncStep(state(of: 3, current: current))
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            } else {
                finished
            }

            Divider()

            HStack {
                if let current = currentStep {
                    Text("Step \(current + 1) of 4")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Finish Later", action: onLater)
                } else {
                    Toggle("Open Side Tabs when I log in", isOn: Binding(
                        get: { settings.launchAtLoginStatus() },
                        set: { settings.launchAtLogin = $0 }
                    ))
                    Spacer()
                    Button("Start Browsing", action: onFinish)
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: 520)
        .animation(.snappy(duration: 0.25), value: currentStep)
        .onChange(of: currentStep) { previous, current in
            if let previous, current != previous {
                onStepCompleted()
            }
        }
        .onWindowVisibilityChange { windowIsOpen = $0.isOpen }
        // Steps are done in System Settings and Safari, which say nothing, so they're checked every second while
        // the window is open, even behind them, and not at all once it's closed.
        .task(id: windowIsOpen) {
            while windowIsOpen && !Task.isCancelled {
                accessibility = Permissions.accessibilityGranted
                extensionEnabled = await Permissions.extensionEnabled()
                if accessibility && extensionEnabled && !settings.hasCompletedSetup {
                    // From here on, Side Tabs starts quietly even if setup is left open.
                    settings.hasCompletedSetup = true
                }
                now = Date()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func state(of step: Int, current: Int) -> SetupStepState {
        step < current ? .done : step == current ? .current : .upcoming
    }

    // MARK: Steps

    private func accessibilityStep(_ state: SetupStepState) -> some View {
        SetupStepCard(number: 1, title: "Let Side Tabs follow Safari's window", state: state) {
            Text("It keeps the sidebar attached to Safari and makes room for it. Turn on Side Tabs in the list that opens, and it restarts itself when it's done.")
                .foregroundStyle(.secondary)
            HStack(spacing: 14) {
                Button("Allow Access…") {
                    askedForAccessibilityAt = Date()
                    Permissions.requestAccessibility()
                }
                .buttonStyle(.borderedProminent)
                Button("Open Privacy & Security") {
                    askedForAccessibilityAt = Date()
                    Permissions.openAccessibilitySettings()
                }
                .buttonStyle(.link)
            }
            if let asked = askedForAccessibilityAt, now.timeIntervalSince(asked) > 15 {
                SetupHint("Already turned on? In Privacy & Security → \(Permissions.accessibilityPaneName), select Side Tabs and click −, then click + and choose Side Tabs from Applications.")
            }
        }
    }

    private func extensionStep(_ state: SetupStepState) -> some View {
        SetupStepCard(number: 2, title: "Turn on the extension in Safari", state: state) {
            Text("In the Safari Settings window that opens, check the box next to Side Tabs.")
                .foregroundStyle(.secondary)
            Button("Open Safari Settings") { Permissions.openExtensionSettings() }
                .buttonStyle(.borderedProminent)
        }
    }

    private func websiteStep(_ state: SetupStepState) -> some View {
        SetupStepCard(number: 3, title: "Let it see your tabs' names and icons", state: state) {
            Text("Safari asks before an extension can read pages. In Safari Settings → Extensions:")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Label("Click **Edit Websites…** next to Side Tabs", systemImage: "1.circle.fill")
                Label("Set **When visiting other websites** to **Allow**", systemImage: "2.circle.fill")
            }
            .foregroundStyle(.secondary)
            Button("Open Safari Settings") { Permissions.openExtensionSettings() }
                .buttonStyle(.borderedProminent)
        }
    }

    /// Documents access for Sync (decision 13). macOS asks once; declined, Sync turns off and Settings says why.
    private func syncStep(_ state: SetupStepState) -> some View {
        SetupStepCard(number: 4, title: "Keep Favorites and Pinned the same on your Macs", state: state) {
            Text("Side Tabs keeps them in \(sync.folderDisplay), so your other Macs that use the same folder show the same lists. macOS asks once whether Side Tabs can use Documents.")
                .foregroundStyle(.secondary)
            HStack(spacing: 14) {
                Button("Allow Access to Documents…") { sync.askForDocumentsAccess() }
                    .buttonStyle(.borderedProminent)
                Button("Don't Sync") { sync.declineInSetup() }
                    .buttonStyle(.link)
            }
        }
    }

    private var finished: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("You're all set")
                        .font(.title3.bold())
                    Text("Your tabs are now in the sidebar next to Safari.")
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                SetupTip(systemImage: "sidebar.left", text: "Side Tabs lives in your menu bar. Use it to show or hide the sidebar and to open Settings.")
                SetupTip(systemImage: "pin", text: "Drag a tab up into Pinned or Favorites to keep a site at the top.")
                SetupTip(systemImage: "pencil", text: "Double-click a tab to rename it.")
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
    }
}

enum SetupStepState {
    case done, current, upcoming
}

/// One setup step. Only the current step shows its instructions and buttons.
private struct SetupStepCard<Content: View>: View {
    let number: Int
    let title: String
    let state: SetupStepState
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(state == .done ? Color.green : state == .current ? Color.accentColor : Color.secondary.opacity(0.2))
                if state == .done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                } else {
                    Text("\(number)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(state == .current ? .white : .secondary)
                }
            }
            .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(state == .upcoming ? .secondary : .primary)
                    .padding(.top, 3)
                if state == .current {
                    content
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(state == .current ? Color.accentColor.opacity(0.08) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(state == .current ? Color.accentColor.opacity(0.3) : Color.clear)
        )
    }
}

private struct SetupHint: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "lightbulb")
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.yellow.opacity(0.15)))
    }
}

private struct SetupTip: View {
    let systemImage: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(Color.accentColor)
                .frame(width: 20)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SettingsView: View {
    /// The app's one updater, the menu bar menu's too, so the two show the same state at the same moment.
    let updater: Updater

    @Environment(AppSettings.self) private var settings
    /// The Mac's "Minimize windows into application icon" option. Read when Settings opens and each
    /// time it comes back to the front, so the recommendation goes away once the option is turned on
    /// in System Settings.
    @State private var minimizesIntoApplicationIcon = DockMinimizeOption.readMinimizesIntoApplicationIcon()
    /// Whether Arc's sidebar file is there, for Import from Arc… (#87). Looked for at the same times.
    @State private var arcFileExists = ArcFile.exists()

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Sidebar") {
                Toggle("Show sidebar", isOn: $settings.sidebarVisible)
                Toggle(isOn: $settings.hidesAutomatically) {
                    Text("Hide sidebar automatically")
                    Text("Safari keeps its whole window. The sidebar slides out when you point at the window's left edge or click the Side Tabs button.")
                }
                LabeledContent("Width") {
                    HStack {
                        Slider(value: $settings.width, in: AppSettings.widthRange, step: 10)
                        Text("\(Int(settings.width)) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }
                Picker("Close buttons", selection: $settings.closeButtonMode) {
                    Text("Current tab and on hover").tag(AppSettings.CloseButtonMode.hover)
                    Text("Every tab").tag(AppSettings.CloseButtonMode.always)
                }
                Toggle("Show Favorites and Pinned", isOn: $settings.showBookmarks)
                Toggle("Close folders when Safari opens", isOn: $settings.closesFoldersWhenSafariOpens)
            }

            Section("Tabs") {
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

            // Shown even with one profile, where it does nothing, so Settings doesn't change with
            // what Safari reports.
            Section("Profiles") {
                ProfileOrderList()
                Toggle(isOn: $settings.minimizesOtherProfiles) {
                    Text("Minimize other profiles' windows")
                    Text("When you switch profiles, the other profiles' windows are minimized, so Mission Control shows only the profile you're using. Private and full-screen windows stay open.")
                }
                if DockMinimizeOption.recommends(
                    minimizesOtherProfiles: settings.minimizesOtherProfiles,
                    minimizesIntoApplicationIcon: minimizesIntoApplicationIcon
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

            Section("Sync") {
                SyncSettings()
            }

            Section("General") {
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
                ArcImportButton(fileExists: arcFileExists)
            }

            Section {
                PermissionRow()
            } header: {
                Text("Permissions")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .background(WindowBecameKey {
            minimizesIntoApplicationIcon = DockMinimizeOption.readMinimizesIntoApplicationIcon()
            arcFileExists = ArcFile.exists()
        })
    }
}

/// Calls `action` each time the window showing this view becomes key: when it opens, and each time it
/// comes back to the front, say from System Settings. The window is kept when it closes, so SwiftUI's
/// `onAppear` alone wouldn't see it open again.
private struct WindowBecameKey: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> Watcher { Watcher(action: action) }

    func updateNSView(_ watcher: Watcher, context: Context) { watcher.action = action }

    final class Watcher: NSView {
        var action: () -> Void
        private var token: NSObjectProtocol?

        init(action: @escaping () -> Void) {
            self.action = action
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token {
                NotificationCenter.default.removeObserver(token)
            }
            token = nil
            guard let window else { return }
            token = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.action() }
            }
        }

        /// Clicks go to the settings in front of it.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Settings → Sync (decision 21): the toggle, the Side Tabs folder with Change…, and a line only when something's wrong.
private struct SyncSettings: View {
    @Environment(Sync.self) private var sync

    var body: some View {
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

private struct PermissionRow: View {
    @State private var accessibility = Permissions.accessibilityGranted
    @State private var extensionEnabled = false
    /// The Settings window is kept when it closes, so the checks below go by whether it's open (#83).
    @State private var windowIsOpen = false

    var body: some View {
        Group {
            LabeledContent("Accessibility") {
                if accessibility {
                    Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Grant Access…") { Permissions.requestAccessibility() }
                }
            }
            LabeledContent("Safari extension") {
                if extensionEnabled {
                    Label("On", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Open Safari Extensions") { Permissions.openExtensionSettings() }
                }
            }
        }
        .onWindowVisibilityChange { windowIsOpen = $0.isOpen }
        .task(id: windowIsOpen) {
            while windowIsOpen && !Task.isCancelled {
                accessibility = Permissions.accessibilityGranted
                extensionEnabled = await Permissions.extensionEnabled()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

struct MenuContent: View {
    let app: AppDelegate

    @Environment(AppSettings.self) private var settings
    @Environment(TabStore.self) private var store

    var body: some View {
        Button(settings.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") {
            app.toggleSidebar()
        }
        Divider()
        Text(store.isConnected ? "Safari extension: connected" : "Safari extension: not connected")
        if !Permissions.accessibilityGranted {
            Text("Accessibility access needed")
        }
        Button("Set Up…") { app.showWelcome() }
        Button("Settings…") { app.showSettings() }
            .keyboardShortcut(",")
        Divider()
        Text("Side Tabs \(Updater.currentVersion)")
        let update = UpdateControl(app.updater.status)
        if update.isButton {
            Button(update.title) { app.updater.checkNow() }
        } else {
            Text(update.title)
        }
        Divider()
        Button("Quit Side Tabs") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
