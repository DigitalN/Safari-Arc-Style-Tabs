import AppKit
import SwiftUI

/// Settings → Sidebar: the shortcut that shows or hides the sidebar (#112). A click on the button takes the next keys
/// typed; Escape, a click elsewhere or leaving the window keeps the shortcut there was.
struct ShortcutRecorderRow: View {
    @Binding var shortcut: KeyShortcut?
    @State private var recorder = ShortcutRecorder()

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                Button(recorder.isRecording ? "Type Shortcut…" : shortcut?.label ?? "Record Shortcut") {
                    recorder.isRecording ? recorder.stop() : recorder.start { shortcut = $0 }
                }
                .onHover { recorder.pointerIsOverButton = $0 }
                .accessibilityLabel(recorder.isRecording ? "Type shortcut" : shortcut.map { "Shortcut, \($0.label)" } ?? "Record shortcut")
                if shortcut != nil && !recorder.isRecording {
                    Button { shortcut = nil } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Remove shortcut")
                    .accessibilityLabel("Remove shortcut")
                }
            }
        } label: {
            Text("Shortcut to show or hide sidebar")
            Text(caption)
        }
        .onAppear { recorder.readSystemKeys() }
        .onDisappear { recorder.end() }
    }

    private var caption: String {
        if let problem = recorder.problem {
            return problem.message
        }
        if !recorder.isRecording, let shortcut, shortcut.isListed(in: recorder.systemKeys) {
            return "macOS has a shortcut with the same keys, so this one may not work. If it doesn't, try others."
        }
        return "Works while Safari is in front, in place of anything Safari does with the same keys. In full screen, it slides the sidebar out or away."
    }
}

/// Takes the keys typed in Settings for a new shortcut, before the window or the menus see them.
@Observable
final class ShortcutRecorder {
    private(set) var isRecording = false
    /// What was wrong with the last keys typed.
    private(set) var problem: KeyShortcut.Problem?
    /// The keys macOS has shortcuts for, read as the tab shows and as recording starts.
    private(set) var systemKeys: [KeyShortcut.SystemKeys] = []
    /// A click on the button stops the recording itself, so it isn't also a click elsewhere.
    @ObservationIgnored var pointerIsOverButton = false
    @ObservationIgnored private var keys = RecorderKeys()
    @ObservationIgnored private var record: ((KeyShortcut) -> Void)?
    /// While recording, and after it until the last key typed is let go (`RecorderKeys`).
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var resignObserver: NSObjectProtocol?

    func readSystemKeys() {
        systemKeys = KeyShortcut.systemKeys()
    }

    func start(_ record: @escaping (KeyShortcut) -> Void) {
        guard !isRecording else { return }
        isRecording = true
        self.record = record
        problem = nil
        readSystemKeys()
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                self?.isKept(event) == true ? nil : event
            }
        }
        // Another window or app: what's typed there isn't for here.
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        record = nil
        problem = nil
        resignObserver.map(NotificationCenter.default.removeObserver)
        resignObserver = nil
        stopWatchingIfDone()
    }

    /// The button is gone: stops, whatever is held down.
    func end() {
        stop()
        keys = RecorderKeys()
        stopWatchingIfDone()
    }

    private func stopWatchingIfDone() {
        guard !isRecording, keys.held == nil else { return }
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
    }

    /// Whether `event` is the recorder's, not the window's.
    private func isKept(_ event: NSEvent) -> Bool {
        defer { stopWatchingIfDone() }
        switch event.type {
        case .keyDown:
            switch keys.down(Int(event.keyCode), isRepeat: event.isARepeat, isRecording: isRecording) {
            case .typed: typed(event)
            case .kept: break
            case .passed: return false
            }
            return true
        case .keyUp:
            keys.up(Int(event.keyCode))
            return false
        default:
            if !pointerIsOverButton { stop() }
            return false
        }
    }

    private func typed(_ event: NSEvent) {
        let shortcut = KeyShortcut(keyCode: Int(event.keyCode), modifiers: event.modifierFlags)
        if shortcut.isEscape {
            stop()
            return
        }
        problem = shortcut.problem ?? (SidebarShortcut.isAccepted(shortcut) ? nil : .refused)
        guard problem == nil else {
            NSSound.beep()
            return
        }
        let record = record
        stop()
        record?(shortcut)
    }
}
