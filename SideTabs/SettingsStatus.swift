import Foundation
import Observation

/// What Settings shows that changes outside Side Tabs, read while its window is open. It belongs to the window rather
/// than to a tab's view: only the selected tab's view is in the window, and the dot on General needs the permissions
/// whichever tab is showing.
@Observable
final class SettingsStatus {
    private(set) var accessibility: Bool
    /// Nil until Safari has first answered.
    private(set) var extensionEnabled: Bool?
    /// The Mac's "Minimize windows into application icon" option, so the recommendation goes away once the option is
    /// turned on in System Settings.
    private(set) var minimizesIntoApplicationIcon = DockMinimizeOption.readMinimizesIntoApplicationIcon()
    /// Whether Arc's sidebar file is there, for Import from Arc… (#87).
    private(set) var arcFileExists = ArcFile.exists()

    @ObservationIgnored private let readAccessibility: () -> Bool
    @ObservationIgnored private let readExtension: () async -> Bool
    @ObservationIgnored private var checking: Task<Void, Never>?

    init(
        accessibility: @escaping () -> Bool = { Permissions.accessibilityGranted },
        extensionEnabled: @escaping () async -> Bool = { await Permissions.extensionEnabled() }
    ) {
        readAccessibility = accessibility
        readExtension = extensionEnabled
        self.accessibility = accessibility()
    }

    /// Checks the permissions every 2 seconds while the window is open, and never while it's closed (#83): the window is
    /// kept when it closes.
    func windowIsOpen(_ open: Bool) {
        guard open else {
            checking?.cancel()
            checking = nil
            return
        }
        guard checking == nil else { return }
        checking = Task { [weak self] in
            while !Task.isCancelled, let self {
                await checkPermissions()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func checkPermissions() async {
        let accessibility = readAccessibility()
        let enabled = await readExtension()
        // Only on a change, so nothing is drawn again every 2 seconds.
        if self.accessibility != accessibility { self.accessibility = accessibility }
        if extensionEnabled != enabled { extensionEnabled = enabled }
    }

    /// The window became key: it opened, or came back to the front, say from System Settings.
    func windowBecameKey() {
        minimizesIntoApplicationIcon = DockMinimizeOption.readMinimizesIntoApplicationIcon()
        arcFileExists = ArcFile.exists()
    }
}
