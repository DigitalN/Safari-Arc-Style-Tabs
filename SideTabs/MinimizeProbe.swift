@preconcurrency import ApplicationServices
import Foundation
import os

/// The window server's id for an Accessibility window (as in ProfileReader and SafariWindowReader).
@_silgen_name("_AXUIElementGetWindow")
nonisolated private func minimizeProbeWindowNumber(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

/// A measurement for the live test of #51, off unless turned on: whether Safari's main thread is held while a
/// window it was asked to minimize or bring back plays its animation. Turn it on, then restart Side Tabs:
///
///     defaults write com.digitaln.sidetabs MinimizeProbe -bool YES
///
/// and off again with `defaults delete com.digitaln.sidetabs MinimizeProbe`. Everything goes to the `probe` category.
///
/// While it's on, each set of `AXMinimized` (a sweep's steps, a switch's un-minimize) is wrapped: from just before the
/// set until `followFor` after it, Safari's focused window is read every 10 ms, and the window's `AXMinimized` every
/// 20 ms, on a queue of the probe's own, with an AXQuery and Accessibility elements of its own (messaging timeouts are
/// per element, so the reader's elements are never touched). Each set logs its duration and error, how many reads were
/// answered while it was pending, the longest gap between answers, and when `AXMinimized` read what. `note` adds lines
/// of its own (each step's look, each window Safari says it created). Never a title.
nonisolated final class MinimizeProbe: @unchecked Sendable {
    static let shared = MinimizeProbe()

    /// Read once, at launch.
    let isOn = UserDefaults.standard.bool(forKey: "MinimizeProbe")
    /// How long after the set the probe goes on reading: longer than either animation.
    static let followFor: TimeInterval = 1.2
    static let interval: TimeInterval = 0.01

    private let queue = DispatchQueue(label: "com.digitaln.sidetabs.minimize-probe", qos: .userInitiated)
    private let query = AXQuery(timeout: 2)
    private let log = Logger(subsystem: SideTabsBridge.appBundleIdentifier, category: "probe")

    private struct Probe {
        let label: String
        let started: Date
        let application: AXUIElement
        let window: AXUIElement?
        var setDone: Date?
        var error: AXError = .success
        var answers: [Date] = []
        var ticks = 0
        /// `AXMinimized` as read, when it changed: milliseconds from the start, and the value (nil: no answer).
        var minimized: [(ms: Int, value: Bool?)] = []
        var stopAt: Date?
    }

    /// Only on `queue`.
    private var probes: [Int: Probe] = [:]
    /// The probe's own element for Safari, by process.
    private var applications: [pid_t: AXUIElement] = [:]
    private let counter = OSAllocatedUnfairLock(initialState: 0)

    /// A line for the live test, when the probe is on. Never a title or a name.
    func note(_ line: @autoclosure () -> String) {
        guard isOn else { return }
        let text = line()
        log.notice("\(text, privacy: .public)")
    }

    /// Runs `set` (an Accessibility set of `AXMinimized` on window `number`), probing Safari around it when the probe
    /// is on. `label` says what it was, with a window number at most. Call on any queue but the probe's.
    func around(_ label: String, application: AXUIElement, number: Int, _ set: () -> AXError) -> AXError {
        guard isOn else { return set() }
        var pid: pid_t = 0
        guard AXUIElementGetPid(application, &pid) == .success else { return set() }
        let id = counter.withLock { value -> Int in
            value += 1
            return value
        }
        let started = Date()
        queue.async { [self] in
            let app = applications[pid] ?? AXUIElementCreateApplication(pid)
            applications[pid] = app
            query.clearTimedOut()
            let window = query.elements(app, kAXWindowsAttribute).first { element in
                var windowID: CGWindowID = 0
                return minimizeProbeWindowNumber(element, &windowID) == .success && Int(windowID) == number
            }
            probes[id] = Probe(label: label, started: started, application: app, window: window)
            poll(id)
        }
        let error = set()
        let done = Date()
        queue.async { [self] in
            probes[id]?.setDone = done
            probes[id]?.error = error
            probes[id]?.stopAt = done.addingTimeInterval(Self.followFor)
        }
        return error
    }

    private func poll(_ id: Int) {
        guard var probe = probes[id] else { return }
        if let stopAt = probe.stopAt, Date() >= stopAt {
            probes[id] = nil
            report(probe)
            return
        }
        query.clearTimedOut()
        if query.element(probe.application, kAXFocusedWindowAttribute) != nil || !query.timedOut {
            probe.answers.append(Date())
        }
        if probe.ticks % 2 == 0, let window = probe.window {
            query.clearTimedOut()
            let value = query.bool(window, kAXMinimizedAttribute)
            if probe.minimized.last.map({ $0.value != value }) ?? true {
                probe.minimized.append((Int(Date().timeIntervalSince(probe.started) * 1000), value))
            }
        }
        probe.ticks += 1
        probes[id] = probe
        queue.asyncAfter(deadline: .now() + Self.interval) { [self] in poll(id) }
    }

    private func report(_ probe: Probe) {
        let setDone = probe.setDone ?? probe.started
        let setMilliseconds = Int(setDone.timeIntervalSince(probe.started) * 1000)
        let duringSet = probe.answers.filter { $0 <= setDone }.count
        var longestGap: TimeInterval = 0
        var previous = probe.started
        for answer in probe.answers {
            longestGap = max(longestGap, answer.timeIntervalSince(previous))
            previous = answer
        }
        if let stopAt = probe.stopAt {
            longestGap = max(longestGap, stopAt.timeIntervalSince(previous))
        }
        let minimized = probe.window == nil ? "window not found"
            : probe.minimized.map { "\($0.value.map { $0 ? "minimized" : "open" } ?? "no answer") from \($0.ms) ms" }.joined(separator: ", ")
        log.notice("\(probe.label, privacy: .public): set took \(setMilliseconds) ms, error \(probe.error.rawValue); \(duringSet) reads answered while it was pending, \(probe.answers.count) in all; longest gap between answers \(Int(longestGap * 1000)) ms; AXMinimized read \(minimized, privacy: .public)")
    }
}
