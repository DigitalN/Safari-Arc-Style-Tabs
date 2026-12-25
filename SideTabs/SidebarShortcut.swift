import AppKit
import Carbon.HIToolbox
import Observation
import os.log

/// The keyboard shortcut set in Settings → Sidebar that shows or hides the sidebar (#112).
///
/// Registered with macOS only while Safari is in front, so every other app keeps those keys, and Side Tabs' Settings gets
/// them when they're typed as a new shortcut. Safari doesn't see them: its own command with the same keys doesn't run.
/// Registering needs no permission and wakes nothing until the keys are pressed.
final class SidebarShortcut {
    private let settings: AppSettings
    private let onPress: () -> Void
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var registered: KeyShortcut?
    private var activationObserver: NSObjectProtocol?
    private var menus = MenuPresses()
    private var menuObservers: [NSObjectProtocol] = []
    private let log = Logger(subsystem: SideTabsBridge.appBundleIdentifier, category: "shortcut")

    /// "STab", which tells the app's shortcut from any other.
    nonisolated private static let id = EventHotKeyID(signature: 0x5354_6162, id: 1)

    init(settings: AppSettings, onPress: @escaping () -> Void) {
        self.settings = settings
        self.onPress = onPress
    }

    func start() {
        guard handler == nil else { return }
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetEventDispatcherTarget(), { _, event, context in
            var id = EventHotKeyID()
            guard let event, let context,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == SidebarShortcut.id.signature, id.id == SidebarShortcut.id.id else { return OSStatus(eventNotHandledErr) }
            let shortcut = Unmanaged<SidebarShortcut>.fromOpaque(context).takeUnretainedValue()
            let time = GetEventTime(event)
            // Carbon calls this on the main thread.
            MainActor.assumeIsolated { shortcut.pressed(at: time) }
            return noErr
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if status != noErr {
            log.error("can't listen for the shortcut: \(status)")
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let safariInFront = app?.bundleIdentifier == SafariTracker.safariBundleID
            MainActor.assumeIsolated { self?.register(safariInFront: safariInFront) }
        }
        // Menus post these on the main thread. With no queue they're heard at once, before a press the menu held back.
        menuObservers = [
            NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.menus.opened() }
            },
            NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.menus.closed(at: GetCurrentEventTime()) }
            },
        ]
        followSetting()
    }

    /// Whether macOS takes `shortcut`: registers it and lets it go again.
    static func isAccepted(_ shortcut: KeyShortcut) -> Bool {
        var hotKey: EventHotKeyRef?
        let status = add(shortcut, &hotKey)
        if let hotKey { UnregisterEventHotKey(hotKey) }
        return status == noErr
    }

    private static func add(_ shortcut: KeyShortcut, _ hotKey: inout EventHotKeyRef?) -> OSStatus {
        RegisterEventHotKey(UInt32(shortcut.keyCode), UInt32(shortcut.carbonModifiers), id, GetEventDispatcherTarget(), 0, &hotKey)
    }

    private var safariIsInFront: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == SafariTracker.safariBundleID
    }

    private func followSetting() {
        let shortcut = withObservationTracking {
            settings.sidebarShortcut
        } onChange: { [weak self] in
            // Called before the change: read it after.
            DispatchQueue.main.async { self?.followSetting() }
        }
        log.notice("shortcut \(shortcut == nil ? "not set" : "set", privacy: .public)")
        register(safariInFront: safariIsInFront)
    }

    /// Registers the shortcut, or lets it go, for the app in front now.
    private func register(safariInFront: Bool) {
        let wanted = safariInFront ? settings.sidebarShortcut : nil
        guard wanted != registered else { return }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        registered = nil
        guard let wanted else { return }
        let status = Self.add(wanted, &hotKey)
        if status == noErr {
            registered = wanted
        } else {
            log.error("macOS refused the shortcut: \(status)")
        }
    }

    private func pressed(at time: EventTime) {
        // Another app may have come to the front since the keys were pressed.
        guard safariIsInFront, !menus.includes(time) else { return }
        onPress()
    }
}
