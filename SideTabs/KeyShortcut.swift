import AppKit
import Carbon.HIToolbox

// The keys of the shortcut that shows or hides the sidebar (#112): which can be used, how they're shown and how they're
// saved. Kept apart from registering them (SidebarShortcut) so the rules can be checked (Tests/KeyShortcutChecks).

/// A key with the modifiers held with it. The key is its place on the keyboard, as macOS registers shortcuts, so it's
/// named by the keyboard layout in use.
nonisolated struct KeyShortcut: Equatable {
    /// Why keys can't be the shortcut.
    enum Problem: Equatable {
        /// Only a key, or ⇧ and a key: Safari's pages couldn't be typed in.
        case needsModifier
        /// macOS wouldn't register them, as when another app has them for itself.
        case refused

        var message: String {
            switch self {
            case .needsModifier: "Hold ⌘, ⌃ or ⌥ with another key."
            case .refused: "macOS didn't accept those keys. Try others."
            }
        }
    }

    /// Keys macOS has a shortcut for (Spotlight, screenshots, Mission Control), as it lists them.
    struct SystemKeys: Equatable {
        var keyCode: Int
        var carbonModifiers: Int
    }

    let keyCode: Int
    let modifiers: NSEvent.ModifierFlags

    init(keyCode: Int, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        // Not caps lock, nor the fn that arrows and F-keys come with.
        self.modifiers = modifiers.intersection([.control, .option, .shift, .command])
    }

    // MARK: - Which can be used

    var problem: Problem? {
        let types = modifiers.isDisjoint(with: [.control, .option, .command]) && !Self.functionKeys.keys.contains(keyCode)
        return types ? .needsModifier : nil
    }

    /// Whether macOS lists a shortcut of its own with these keys. That isn't enough to refuse them: macOS takes the ones it
    /// acts on, like ⌘Space, before any app sees them typed, and it also lists ones with no use that's known, like ⌃⌘S on
    /// macOS 27, which many apps show their sidebar with. Settings says so and leaves it to the user.
    func isListed(in systemKeys: [SystemKeys]) -> Bool {
        // macOS lists arrows, F-keys and the top row's special keys with fn, which they always come with. With any other
        // key, fn is one more modifier: fn-F isn't F.
        let comesWithFn = Self.functionKeys.keys.contains(keyCode) || Self.arrowsAndPaging.contains(keyCode) || Self.topRowKeys.keys.contains(keyCode)
        let ignored = comesWithFn ? Self.carbonFn : 0
        return systemKeys.contains { $0.keyCode == keyCode && $0.carbonModifiers & ~ignored == carbonModifiers }
    }

    /// The keys macOS has shortcuts for on this Mac now, without those turned off in System Settings → Keyboard.
    static func systemKeys() -> [SystemKeys] {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let keys = list?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return keys.compactMap { key in
            guard key[kHISymbolicHotKeyEnabled] as? Bool == true,
                  let code = key[kHISymbolicHotKeyCode] as? Int, let modifiers = key[kHISymbolicHotKeyModifiers] as? Int else { return nil }
            return SystemKeys(keyCode: code, carbonModifiers: modifiers)
        }
    }

    /// Escape alone, which calls off recording.
    var isEscape: Bool {
        keyCode == kVK_Escape && modifiers.isEmpty
    }

    /// The modifiers as Carbon, which registers shortcuts, has them.
    var carbonModifiers: Int {
        var carbon = 0
        if modifiers.contains(.control) { carbon |= controlKey }
        if modifiers.contains(.option) { carbon |= optionKey }
        if modifiers.contains(.shift) { carbon |= shiftKey }
        if modifiers.contains(.command) { carbon |= cmdKey }
        return carbon
    }

    // MARK: - Showing it

    /// As menus show it, like ⌃⌘S.
    var label: String {
        label(keyName: Self.typed(by: keyCode))
    }

    /// `keyName`: what the key types with no modifiers.
    func label(keyName: String) -> String {
        var label = ""
        if modifiers.contains(.control) { label += "⌃" }
        if modifiers.contains(.option) { label += "⌥" }
        if modifiers.contains(.shift) { label += "⇧" }
        if modifiers.contains(.command) { label += "⌘" }
        if let name = Self.functionKeys[keyCode] ?? Self.namedKeys[keyCode] ?? Self.topRowKeys[keyCode] {
            return label + name
        }
        let typed = keyName.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        // A key that types nothing by itself, like an accent.
        guard !typed.isEmpty else { return label + "Key \(keyCode)" }
        // ß has no capital of its own: uppercased it's SS.
        let capital = typed.uppercased()
        return label + (capital.count == typed.count ? capital : typed)
    }

    /// What a key types by itself in the keyboard layout in use.
    private static func typed(by keyCode: Int) -> String {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(keyCode)
        )
        return event?.characters(byApplyingModifiers: []) ?? ""
    }

    // MARK: - Saving it

    /// For the app's defaults.
    var saved: [String: Int] {
        ["key": keyCode, "modifiers": Int(modifiers.rawValue)]
    }

    /// Nil for anything that isn't a shortcut `saved` could have written. Any key a keyboard event can carry is one: the top
    /// row's special keys have numbers above the other keys' 127.
    init?(saved: Any?) {
        guard let saved = saved as? [String: Int], let key = saved["key"], let modifiers = saved["modifiers"],
              UInt16(exactly: key) != nil, modifiers >= 0 else { return nil }
        self.init(keyCode: key, modifiers: NSEvent.ModifierFlags(rawValue: UInt(modifiers)))
        guard problem == nil else { return nil }
    }

    // MARK: - Keys

    /// Carbon's bit for fn (`kEventKeyModifierFnMask`).
    private static let carbonFn = 1 << 17

    private static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    private static let arrowsAndPaging: Set<Int> = [
        kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete,
    ]

    private static let namedKeys: [Int: String] = [
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌅",
        kVK_Tab: "⇥", kVK_Escape: "⎋", kVK_Space: "Space",
    ]

    /// What the top row's keys are when they aren't F-keys, on Apple's keyboards. Carbon has no names for them; macOS's own
    /// shortcuts use these numbers. The sound and media keys never arrive as keys typed.
    private static let topRowKeys: [Int: String] = [
        131: "Launchpad", 144: "Brightness Up", 145: "Brightness Down", 160: "Mission Control",
        176: "Dictation", 177: "Spotlight", 178: "Do Not Disturb",
    ]
}

/// Which keys the recorder in Settings (ShortcutRecorder) keeps from the window. A key it took while recording stays its
/// own until it's let go: held down, it goes on repeating after the recording has ended, and the window would beep at
/// it, or close at a held ⌘W.
nonisolated struct RecorderKeys: Equatable {
    enum Press: Equatable {
        /// Typed as the shortcut.
        case typed
        /// Not the shortcut, and not for the window either.
        case kept
        /// The window's.
        case passed
    }

    /// The last key typed while recording, until it's let go.
    private(set) var held: Int?

    mutating func down(_ keyCode: Int, isRepeat: Bool, isRecording: Bool) -> Press {
        if isRepeat {
            return isRecording || keyCode == held ? .kept : .passed
        }
        held = isRecording ? keyCode : nil
        return isRecording ? .typed : .passed
    }

    mutating func up(_ keyCode: Int) {
        if keyCode == held {
            held = nil
        }
    }
}
