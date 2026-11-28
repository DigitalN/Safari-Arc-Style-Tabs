import Foundation
import Observation
import os.log

/// The import from Arc window (#87, ArcImportWindow): reads Arc's file once when it opens (and on Refresh), off the
/// main thread; feeds `ArcImportFlow`, which decides where each space goes, what Safari's profiles say; carries out the
/// windows "Create Safari profiles for these first?" opens; and imports exactly what the preview showed, never a fresh
/// read of a file Arc rewrites on every tab change.
///
/// Nothing here waits on the main thread, and nothing polls: the create-profiles flow follows `SafariProfiles`, which
/// reads Safari's profiles again when its Settings closes, and the store, whose copies report when Side Tabs comes on.
@Observable
final class ArcImportModel {
    enum Phase: Equatable {
        case reading
        case read(ArcSidebar)
        /// Arc's file changed between reads.
        case saving
        /// A file the reader doesn't recognise: nothing can be imported from it.
        case unreadable
        /// The file is there but couldn't be opened.
        case cannotOpen
        /// Arc's file has gone.
        case missing
        case importing
        /// `backup`: the copy of state.json made first; nil when there was none to copy.
        case imported(ArcImport.Outcome, backup: URL?)
        /// state.json couldn't be backed up, so nothing was imported.
        case failed
    }

    private(set) var phase: Phase = .reading
    /// Picks, readiness and the create-profiles queue. Set only when it changes, so the window doesn't redraw for every
    /// tab change the extension reports.
    private(set) var flow = ArcImportFlow()

    @ObservationIgnored private let profiles: SafariProfiles
    @ObservationIgnored private let store: TabStore
    /// Brings the import window back in front once the new profiles' windows are open.
    @ObservationIgnored var bringForward: () -> Void = {}
    @ObservationIgnored private var reads = 0
    @ObservationIgnored private var stopped = false
    /// Gives up waiting for a new profile's copy to report after its window opened, and moves on to the next.
    @ObservationIgnored private var openingTimeout: DispatchWorkItem?
    /// Whether a window has been opened (in a new profile, or by "Open a Window") since the import window was last
    /// brought back.
    @ObservationIgnored private var openedSinceBroughtBack = false
    @ObservationIgnored private let log = Logger(subsystem: SideTabsBridge.appBundleIdentifier, category: "arc-import")

    /// How long a new profile's window is given for its copy to report before the next window opens.
    static let matchWait: TimeInterval = 4

    init(profiles: SafariProfiles, store: TabStore) {
        self.profiles = profiles
        self.store = store
        track()
    }

    /// The window has closed: nothing more happens for it, and the new profiles' windows count as changes of profile
    /// again.
    func stop() {
        stopped = true
        cancelTimeout()
        change { $0.stop() }
        profiles.endPassingThrough()
    }

    private func change(_ body: (inout ArcImportFlow) -> Void) {
        var next = flow
        body(&next)
        if next != flow {
            flow = next
        }
    }

    // MARK: - Reading Arc's file

    /// Reads Arc's file on a dispatch queue (the read waits between tries, which a Swift task shouldn't). When the
    /// window opens, and on Refresh.
    func read() {
        reads += 1
        let read = reads
        phase = .reading
        DispatchQueue.global(qos: .userInitiated).async {
            let result = ArcFile.read()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, !self.stopped, read == self.reads else { return }
                    self.show(result)
                }
            }
        }
    }

    private func show(_ result: ArcFileRead) {
        switch result {
        case .read(let sidebar):
            let folders = sidebar.spaces.reduce(0) { $0 + $1.folderCount }
            let items = sidebar.spaces.reduce(0) { $0 + $1.pinnedItemCount }
            log.notice("read Arc's file: \(sidebar.spaces.count) spaces, \(items) pinned items, \(folders) folders")
            phase = .read(sidebar)
            change { $0.update(profiles: profileFacts(), sidebar: sidebar) }
        case .saving:
            log.notice("Arc's file changed between reads: Arc is writing it")
            phase = .saving
        case .unreadable(let why):
            log.notice("Arc's file couldn't be read: \(why, privacy: .public)")
            phase = .unreadable
        case .cannotOpen:
            log.notice("Arc's file couldn't be opened")
            phase = .cannotOpen
        case .missing:
            log.notice("Arc's file isn't there")
            phase = .missing
        }
    }

    var sidebar: ArcSidebar? {
        if case .read(let sidebar) = phase { return sidebar }
        return nil
    }

    // MARK: - Profiles

    /// What the flow needs from SafariProfiles, read in `track` with observation on. In the user's order (#88), which
    /// the window's picker and its list of profiles that aren't ready show; File → New Window positions stay
    /// SafariProfiles' own (`openNewWindow`).
    private func profileFacts() -> [ArcImportProfile] {
        profiles.ordered.map { profile in
            ArcImportProfile(id: profile.id, name: profile.name, isDefault: profile.isDefault, key: profile.key,
                             isLive: profiles.hasLiveCopy(profile), isKnownOff: profiles.isKnownOff(profile),
                             isQuietInBackground: profiles.isQuietInBackground(profile))
        }
    }

    /// Follows Safari's profiles and whether they're ready, from when the window opens until it closes.
    private func track() {
        let facts = withObservationTracking {
            // Side Tabs found off in a profile changes this along with `isKnownOff`.
            _ = profiles.profileToTurnOn
            return profileFacts()
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    self.track()
                }
            }
        }
        change { $0.update(profiles: facts, sidebar: sidebar) }
        driveWindows()
    }

    func pick(_ pick: ArcImportFlow.Pick, for space: ArcSidebar.Space) {
        change { $0.pick(pick, for: space) }
    }

    /// "Open a Window": a window of a profile that isn't ready, from File → New Window, so its copy can be matched.
    /// Through the same queue as the create flow's windows, so it never opens two at once, and the import window comes
    /// back in front afterwards.
    func openWindow(of profile: ArcImportProfile) {
        change { $0.requestWindow(profile.id) }
        driveWindows()
    }

    /// Takes the user to where they turn Side Tabs on in the profile, as the sidebar's row does.
    func turnOnSideTabs(in profile: ArcImportProfile) {
        profiles.turnOnSideTabs(profile.id)
    }

    // MARK: - Creating profiles first

    /// No: those spaces stay on Don't import, unless the user picks a profile for them.
    func declineCreating() {
        change { $0.declineCreating() }
    }

    /// Yes: opens Safari's Manage Profiles, where the user adds the profiles and ticks Side Tabs in each one's
    /// Extensions tab. When Safari's Settings closes, `SafariProfiles` reads the profiles again; each new one gets a
    /// window, so its copy can be matched, and each space is checked off as its profile becomes ready.
    func createProfiles() {
        guard let sidebar else { return }
        var started = false
        change { started = $0.createProfiles(sidebar) }
        guard started else { return }
        log.notice("creating profiles for \(self.flow.awaiting.count) Arc spaces: opening Manage Profiles")
        profiles.newProfile()
    }

    /// Opens Manage Profiles again, while waiting.
    func openManageProfiles() {
        profiles.newProfile()
    }

    /// Stops waiting: the spaces still waiting go to Don't import, and no more windows open. If a window was opened,
    /// the import window comes back in front of Safari.
    func stopWaiting() {
        guard let sidebar else { return }
        cancelTimeout()
        var wasOpening: UUID?
        change { wasOpening = $0.stopWaiting(sidebar) }
        if wasOpening != nil || openedSinceBroughtBack {
            openedSinceBroughtBack = false
            bringForward()
        }
    }

    /// Opens the next new profile's window, or moves on once the one being opened is ready.
    private func driveWindows() {
        guard !stopped else { return }
        if let opening = flow.opening {
            guard flow.openingIsReady else { return }
            log.notice("a new profile is ready")
            finishOpening(opening)
            return
        }
        var next: UUID?
        change { next = $0.nextToOpen() }
        guard let id = next else { return }
        guard let profile = profiles.profiles.first(where: { $0.id == id }),
              profiles.openNewWindow(in: profile, then: { [weak self] opened in self?.windowOpened(id, opened) }) else {
            windowOpened(id, false)
            return
        }
        log.notice("opening a window in a new profile")
    }

    private func windowOpened(_ id: UUID, _ opened: Bool) {
        guard !stopped else { return }
        var wait = false
        change { wait = $0.windowOpened(id, opened) }
        guard wait else {
            if flow.opening == nil { afterOpening() }
            return
        }
        openedSinceBroughtBack = true
        // Its copy reports the window within moments when Side Tabs is on in it; `track` moves on then.
        let timeout = DispatchWorkItem { [weak self] in self?.finishOpening(id) }
        openingTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.matchWait, execute: timeout)
        if flow.openingIsReady {
            finishOpening(id)
        }
    }

    private func finishOpening(_ id: UUID) {
        var finished = false
        change { finished = $0.finishOpening(id) }
        guard finished else { return }
        cancelTimeout()
        afterOpening()
    }

    /// The next window, or once there's none left, back to the preview to see what's checked off.
    private func afterOpening() {
        driveWindows()
        guard flow.opening == nil else { return }
        if openedSinceBroughtBack {
            openedSinceBroughtBack = false
            bringForward()
        }
    }

    private func cancelTimeout() {
        openingTimeout?.cancel()
        openingTimeout = nil
    }

    // MARK: - Importing

    var canImport: Bool { sidebar.map(flow.canImport) ?? false }

    var preview: ArcImport.Outcome { sidebar.map(flow.preview) ?? ArcImport.Outcome() }

    /// Backs up state.json off the main thread, then adds the preview's spaces in one change and saves. Uses what
    /// the preview read, never the file again.
    func runImport() {
        guard let sidebar, flow.canImport(sidebar) else { return }
        let picks = flow.importPicks(sidebar)
        let stateURL = store.stateFileURL
        let name = ArcImport.backupName(at: Date())
        phase = .importing
        DispatchQueue.global(qos: .userInitiated).async {
            let backup = Result { try ArcImport.backUp(stateAt: stateURL, as: name) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    switch backup {
                    case .failure(let error):
                        self.log.error("didn't import from Arc: state.json couldn't be backed up: \(error.localizedDescription, privacy: .public)")
                        self.phase = .failed
                    case .success(let copy):
                        var outcome = ArcImport.Outcome()
                        self.store.importIntoLists { outcome = ArcImport.apply(sidebar, picks: picks, to: &$0) }
                        self.log.notice("imported from Arc into \(outcome.profiles) profiles: \(outcome.pinnedItems) pinned items, \(outcome.folders) folders, \(outcome.favorites) favorites; backed up first: \(copy != nil)")
                        self.phase = .imported(outcome, backup: copy)
                    }
                }
            }
        }
    }
}
