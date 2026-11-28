import Foundation

/// The windows the import from Arc opens in new profiles (#87), which "Minimize other profiles' windows" (#42) leaves
/// alone: one of them coming to the front isn't a change of profile, and one opening behind isn't swept. Kept by window
/// number, so the user's own clicks on other windows of those profiles, and the Dock icon's window, count as usual.
///
/// A window is asked for before its number is known (File → New Window is pressed and nothing waits for the window),
/// so its profile is held for a few seconds until the first window of that profile is seen, which takes the number.
/// Kept apart from AppKit so Tests/ArcImportChecks can check it; MinimizeOtherProfiles keeps one.
nonisolated struct NewWindowExemption: Equatable, Sendable {
    /// Profiles a window was asked for in, whose window hasn't been seen yet, and when it was asked for.
    private(set) var pending: [UUID: Date] = [:]
    /// The windows opened that way, by number, with their profiles.
    private(set) var windows: [Int: UUID] = [:]

    /// How long a window asked for is waited for. File → New Window takes about 0.5–0.8 s.
    static let pendingFor: TimeInterval = 5

    var isEmpty: Bool { pending.isEmpty && windows.isEmpty }

    /// A window is being opened in the profile.
    mutating func expect(_ profile: UUID, at now: Date) {
        pending[profile] = now
    }

    /// Pressing File → New Window didn't work: no window is coming.
    mutating func failed(_ profile: UUID) {
        pending[profile] = nil
    }

    /// A window seen, as it appears or comes to the front. Says whether it's exempt: one of the windows opened, or the
    /// first window seen of a profile one was asked for in (which it then is).
    mutating func claims(number: Int?, profile: UUID?, at now: Date) -> Bool {
        guard let number else { return false }
        if windows[number] != nil { return true }
        guard let profile, let since = pending[profile] else { return false }
        pending[profile] = nil
        guard now.timeIntervalSince(since) < Self.pendingFor else { return false }
        windows[number] = profile
        return true
    }

    func isExempt(_ number: Int?) -> Bool {
        number.map { windows[$0] != nil } ?? false
    }

    /// The exemption ends (the import window closed). Says whether the front window was exempt: then it's looked at
    /// again, and its profile becomes the current one as any change of profile does.
    mutating func end(front: Int?) -> Bool {
        let wasExempt = isExempt(front)
        pending = [:]
        windows = [:]
        return wasExempt
    }
}
