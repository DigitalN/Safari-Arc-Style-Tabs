@preconcurrency import ApplicationServices
import Foundation
import os

/// A measurement for the live test of #51, off unless turned on: whether Safari's main thread is held while a
/// window it was asked to minimize or bring back plays its animation. Turn it on, then restart Side Tabs:
///
///     defaults write com.digitaln.sidetabs MinimizeProbe -bool YES
///
/// and off again with `defaults delete com.digitaln.sidetabs MinimizeProbe`. While it's on, each set of
/// `AXMinimized` (a sweep's steps, a switch's un-minimize) is wrapped: from just before the set until
/// `followFor` after it, Safari's focused window is read every 10 ms, on a queue and with an AXQuery of the
/// probe's own. Each set logs, in the `probe` category, its duration and error, how many reads were answered
/// while it was pending, and the longest gap between answers over the whole time. Never a title.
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
        var setDone: Date?
        var error: AXError = .success
        var answers: [Date] = []
        var stopAt: Date?
    }

    /// Only on `queue`.
    private var probes: [Int: Probe] = [:]
    private let counter = OSAllocatedUnfairLock(initialState: 0)

    /// Runs `set` (an Accessibility set of `AXMinimized`), probing Safari around it when the probe is on.
    /// `label` says what it was, with a window number at most. Call on any queue but the probe's.
    func around(_ label: String, application: AXUIElement, _ set: () -> AXError) -> AXError {
        guard isOn else { return set() }
        let id = counter.withLock { value -> Int in
            value += 1
            return value
        }
        let started = Date()
        queue.async { [self] in
            probes[id] = Probe(label: label, started: started)
            poll(id, application: application)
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

    private func poll(_ id: Int, application: AXUIElement) {
        guard var probe = probes[id] else { return }
        if let stopAt = probe.stopAt, Date() >= stopAt {
            probes[id] = nil
            report(probe)
            return
        }
        query.clearTimedOut()
        if query.element(application, kAXFocusedWindowAttribute) != nil || !query.timedOut {
            probe.answers.append(Date())
        }
        probes[id] = probe
        queue.asyncAfter(deadline: .now() + Self.interval) { [self] in poll(id, application: application) }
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
        log.notice("\(probe.label, privacy: .public): set took \(setMilliseconds) ms, error \(probe.error.rawValue); \(duringSet) reads answered while it was pending, \(probe.answers.count) in all; longest gap between answers \(Int(longestGap * 1000)) ms")
    }
}
