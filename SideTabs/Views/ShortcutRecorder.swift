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
        .onDisappear { recorder.stop() }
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
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var resignObserver: NSObjectProtocol?

    func readSystemKeys() {
        systemKeys = KeyShortcut.systemKeys()
    }

    func start(_ record: @escaping (KeyShortcut) -> Void) {
        guard !isRecording else { return }
        isRecording = true
        problem = nil
        readSystemKeys()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self else { return event }
            guard event.type == .keyDown else {
                if !pointerIsOverButton { stop() }
                return event
            }
            typed(event, record)
            return nil
        }
        // Another window or app: what's typed there isn't for here.
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        problem = nil
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
        resignObserver.map(NotificationCenter.default.removeObserver)
        resignObserver = nil
    }

    private func typed(_ event: NSEvent, _ record: (KeyShortcut) -> Void) {
        guard !event.isARepeat else { return }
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
        stop()
        record(shortcut)
    }
}
