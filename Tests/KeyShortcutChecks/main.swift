import AppKit
import Carbon.HIToolbox

// Checks for the keys of the shortcut that shows or hides the sidebar (KeyShortcut.swift, #112). Registering them and
// hearing them pressed need the running app; these cover which keys can be used, how they're shown and how they're saved.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

func keys(_ code: Int, _ modifiers: NSEvent.ModifierFlags) -> KeyShortcut {
    KeyShortcut(keyCode: code, modifiers: modifiers)
}

// The top row's special keys, which have numbers above the other keys' 127.
let missionControl = 160
let dictation = 176

// MARK: - Which can be used

check(keys(kVK_ANSI_S, .command).problem == nil, "⌘S can be used, though Safari has it: that's the user's choice")
check(keys(kVK_ANSI_S, .control).problem == nil, "so can ⌃S")
check(keys(kVK_ANSI_S, .option).problem == nil, "and ⌥S")
check(keys(kVK_ANSI_S, []).problem == .needsModifier, "S alone can't: nothing could be typed in Safari")
check(keys(kVK_ANSI_S, .shift).problem == .needsModifier, "nor ⇧S")
check(keys(kVK_ANSI_S, .capsLock).problem == .needsModifier, "nor S with caps lock on")
check(keys(kVK_LeftArrow, [.function, .numericPad]).problem == .needsModifier, "nor an arrow, which scrolls")
check(keys(kVK_F5, .function).problem == nil, "F5 alone can: it types nothing")
check(keys(kVK_ANSI_S, [.command, .capsLock, .function]) == keys(kVK_ANSI_S, .command), "caps lock and fn aren't part of a shortcut")
check(keys(kVK_Escape, []).isEscape, "Escape calls off recording")
check(!keys(kVK_Escape, .command).isEscape, "⌘Escape is a shortcut")

// MARK: - What macOS has shortcuts for

// As CopySymbolicHotKeys lists them on macOS 27: arrows and F-keys with fn (0x20000), other keys without.
let system = [
    KeyShortcut.SystemKeys(keyCode: kVK_Space, carbonModifiers: 0x100),
    KeyShortcut.SystemKeys(keyCode: kVK_ANSI_3, carbonModifiers: 0x300),
    KeyShortcut.SystemKeys(keyCode: kVK_LeftArrow, carbonModifiers: 0x21000),
    KeyShortcut.SystemKeys(keyCode: kVK_F11, carbonModifiers: 0x20000),
    KeyShortcut.SystemKeys(keyCode: kVK_ANSI_F, carbonModifiers: 0x20000),
    KeyShortcut.SystemKeys(keyCode: kVK_ANSI_D, carbonModifiers: 0x21000),
    KeyShortcut.SystemKeys(keyCode: missionControl, carbonModifiers: 0x20100),
    KeyShortcut.SystemKeys(keyCode: dictation, carbonModifiers: 0x20000),
]
check(keys(kVK_Space, .command).isListed(in: system), "⌘Space is Spotlight's")
check(!keys(kVK_Space, [.command, .shift]).isListed(in: system), "⇧⌘Space isn't")
check(keys(kVK_ANSI_3, [.command, .shift]).isListed(in: system), "⇧⌘3 takes a screenshot")
check(keys(kVK_LeftArrow, .control).isListed(in: system), "⌃← switches Spaces, listed with fn")
check(!keys(kVK_LeftArrow, [.control, .command]).isListed(in: system), "⌃⌘← doesn't")
check(keys(kVK_F11, []).isListed(in: system), "F11 shows the desktop")
check(!keys(kVK_F12, []).isListed(in: system), "F12 is free")
check(!keys(kVK_ANSI_D, .control).isListed(in: system), "fn-⌃D being macOS's leaves ⌃D")
check(keys(missionControl, .command).isListed(in: system), "⌘ with the Mission Control key shows the desktop, listed with fn")
check(!keys(dictation, .command).isListed(in: system), "⌘ with the Dictation key is free")

check(keys(kVK_Space, .command).problem == nil, "being listed is a note in Settings, not a refusal")

// MARK: - Showing it

check(keys(kVK_ANSI_S, [.command, .control]).label(keyName: "s") == "⌃⌘S", "⌃⌘S")
check(keys(kVK_ANSI_S, [.command, .shift, .option, .control]).label(keyName: "s") == "⌃⌥⇧⌘S", "modifiers in the menus' order")
check(keys(kVK_Space, .option).label(keyName: " ") == "⌥Space", "Space by name")
check(keys(kVK_LeftArrow, .command).label(keyName: "\u{1C}") == "⌘←", "arrows by symbol")
check(keys(kVK_F5, []).label(keyName: "\u{10}") == "F5", "F-keys by name")
check(keys(dictation, .command).label(keyName: "") == "⌘Dictation", "the top row's special keys by name")
check(keys(kVK_ANSI_Minus, .command).label(keyName: "ß") == "⌘ß", "ß isn't shown as SS")
check(keys(kVK_ANSI_Equal, .command).label(keyName: "") == "⌘Key 24", "a key that types nothing by itself")
check(keys(kVK_ANSI_S, .command).label.hasPrefix("⌘") && keys(kVK_ANSI_S, .command).label.count == 2,
      "the keyboard layout in use names the key")

// MARK: - Saving it

for shortcut in [keys(kVK_ANSI_S, [.command, .control]), keys(kVK_F5, []), keys(kVK_LeftArrow, [.option, .shift])] {
    check(KeyShortcut(saved: shortcut.saved) == shortcut, "\(shortcut.label) comes back as it was saved")
    let data = try PropertyListSerialization.data(fromPropertyList: shortcut.saved, format: .xml, options: 0)
    check(KeyShortcut(saved: try PropertyListSerialization.propertyList(from: data, format: nil)) == shortcut,
          "\(shortcut.label) through a preferences file")
}
// Whatever the recorder takes has to be there after a restart, whichever key it is.
let forgotten = (0...Int(UInt16.max)).filter { code in
    let shortcut = keys(code, .command)
    return shortcut.problem == nil && KeyShortcut(saved: shortcut.saved) != shortcut
}
check(forgotten.isEmpty, "every key that can be recorded comes back: \(forgotten.count) don't, like \(forgotten.first ?? 0)")
check(KeyShortcut(saved: nil) == nil, "none saved: no shortcut")
check(KeyShortcut(saved: "⌘S") == nil, "something else saved: no shortcut")
check(KeyShortcut(saved: ["key": 1]) == nil, "half of one: none")
check(KeyShortcut(saved: ["key": 70000, "modifiers": 1 << 20]) == nil, "a key no keyboard has: none")
check(KeyShortcut(saved: ["key": -1, "modifiers": 1 << 20]) == nil, "nor a negative one")
check(KeyShortcut(saved: ["key": 1, "modifiers": -1]) == nil, "nor negative modifiers")
check(KeyShortcut(saved: ["key": 1, "modifiers": 0]) == nil, "a plain letter, put there by hand, wouldn't let Safari have it: none")

// MARK: - Keys held down while recording

do {
    let w = kVK_ANSI_W
    var held = RecorderKeys()
    check(held.down(w, isRepeat: false, isRecording: true) == .typed, "⌘W is typed as the shortcut")
    // It was accepted, so the recording has ended.
    check(held.down(w, isRepeat: true, isRecording: false) == .kept, "held down, its repeats don't close Settings")
    check(held.down(kVK_ANSI_S, isRepeat: true, isRecording: false) == .passed, "another key's repeats are the window's")
    held.up(kVK_ANSI_S)
    check(held.held == w, "letting another key go changes nothing")
    held.up(w)
    check(held.held == nil, "once it's let go, nothing is kept")
    check(held.down(w, isRepeat: false, isRecording: false) == .passed, "and ⌘W closes Settings again")

    // The key-up can go missing, as when another app comes to the front.
    _ = held.down(w, isRepeat: false, isRecording: true)
    check(held.down(w, isRepeat: false, isRecording: false) == .passed && held.held == nil, "a new press ends it as well")

    // Keys that can't be the shortcut leave it recording, then a click elsewhere ends it.
    check(held.down(kVK_ANSI_S, isRepeat: false, isRecording: true) == .typed, "S alone, which is refused")
    check(held.down(kVK_ANSI_S, isRepeat: true, isRecording: true) == .kept, "it's refused once, not at each repeat")
    check(held.down(kVK_ANSI_S, isRepeat: true, isRecording: false) == .kept, "nor does the window get them after the click")

    var early = RecorderKeys()
    check(early.down(kVK_Space, isRepeat: true, isRecording: true) == .kept, "a key already held as recording starts isn't the shortcut")
    check(early.held == nil, "nor kept after it")
}

if failures > 0 {
    print("\(failures) keyboard shortcut check(s) failed")
    exit(1)
}
print("keyboard shortcut checks passed")
