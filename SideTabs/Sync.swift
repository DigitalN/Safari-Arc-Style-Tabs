import CryptoKit
import Foundation
import IOKit
import Observation
import os
import SystemConfiguration

// Sync (docs/adr/0001-sync-through-a-folder.md): keeps the Profile's lists in the Side Tabs folder and combines in what
// other Macs save there. Each pass reads the folder off the main thread (SyncFolder), combines on the main thread where
// the lists are (SyncLists), gives the store what changed, and then writes this Mac's file, off the main thread again,
// if its lists changed. A pass runs at launch, after each save of the lists here, within a moment of a file in the folder
// changing, and every so often.
//
// What's kept where:
// - The folder: one file per Mac (decision 19).
// - Application Support/Side Tabs/synced-lists.json: this Mac's lists as it last combined them, the base for finding
//   what changed here (decision 6), and the file it writes to the folder. It's kept while the folder can't be reached,
//   so changes made meanwhile keep the time they were made (decision 10).
// - The app's defaults: the setting, the folder, this Mac's id and file name, and which folder it last wrote to.
//
// Nothing here looks inside Documents before setup's Documents step is answered (decision 13): not a read, not even
// whether a file is there, so macOS's question never comes early.
//
// iCloud Drive and NSFileCoordinator: Side Tabs doesn't coordinate. Each Mac writes only its own file, always by an
// atomic rename, so no reader ever sees half a file and no two writers meet; nothing else edits these files, so there's
// no file presenter to tell. iCloud Drive (a File Provider since macOS 14) picks up the rename by itself, and a file it
// hasn't downloaded is downloaded as it's read, on this queue. A file that can't be read yet counts as pending and is
// read again at the next pass.

@Observable
final class Sync {
    enum Status: Equatable {
        /// Sync is off.
        case off
        /// Waiting for Documents access, asked in setup (decision 13).
        case needsAccess
        case on
        /// Joining waits for other Macs' files iCloud Drive hasn't downloaded yet, or that can't be read yet.
        case waiting
        /// The folder can't be reached: changes stay on this Mac until it's back (decision 10).
        case unreachable
        /// The folder can be read but not written (a read-only share, a view-only shared folder).
        case readOnly
        /// The backup before combining couldn't be made, so nothing was combined.
        case backupFailed
        /// This Mac's file has gone from the folder (decision 17). Nothing is written there again until another folder,
        /// or this one, is chosen with Change….
        case moved
    }

    /// Why Sync was turned off by Side Tabs rather than by the user.
    enum OffReason: String {
        /// Documents access was declined (decision 16).
        case documentsDeclined
    }

    private(set) var status: Status = .off
    private(set) var isEnabled: Bool
    private(set) var folder: URL
    private(set) var offReason: OffReason?

    /// The line Settings shows under the folder, only when something's wrong (decision 21).
    var problem: String? {
        if !isEnabled {
            return offReason == .documentsDeclined ? "Turned off: Side Tabs wasn't allowed into Documents." : nil
        }
        switch status {
        case .unreachable: return "Can't reach the folder. Changes stay on this Mac until it's back."
        case .readOnly: return "Can't save in the folder. Changes stay on this Mac until Side Tabs can."
        case .backupFailed: return "Couldn't back up your lists before combining them with the folder's, so nothing was combined."
        case .waiting: return "Waiting for your other Macs' files in the folder to download."
        case .moved: return "Your Favorites and Pinned aren't in this folder anymore. Choose where they are now, or turn off Sync."
        case .needsAccess: return "Waiting for access to Documents."
        case .off, .on: return nil
        }
    }

    var folderDisplay: String { SyncFolder.displayPath(folder, home: home) }

    /// Whether setup still has to ask for Documents access (decision 13): Sync is on, its folder is in Documents, and
    /// nobody's answered yet.
    var needsDocumentsStep: Bool {
        isEnabled && !documentsAsked && SyncFolder.isInDocuments(folder, home: home)
    }

    // MARK: Hooks

    /// This Mac's profiles whose ids are known, with their names (SafariProfiles), for matching another Mac's profiles.
    @ObservationIgnored var profileNames: () -> [String: String] = { [:] }
    /// This Mac's file has gone from the folder: ask the user where it went (decision 17). Called once per folder.
    @ObservationIgnored var onFileMoved: ((URL) -> Void)?
    @ObservationIgnored var now: () -> Date = Date.init

    // MARK: State

    @ObservationIgnored private let store: TabStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let support: URL
    @ObservationIgnored private let home: URL
    @ObservationIgnored private let macName: String
    /// A hash of this Mac's hardware id (`deviceID`).
    @ObservationIgnored private let device: String
    @ObservationIgnored private let io = DispatchQueue(label: "com.digitaln.sidetabs.sync", qos: .utility)
    @ObservationIgnored private let log = Logger(subsystem: "com.digitaln.sidetabs", category: "sync")
    /// This Mac's lists as it last combined them (decision 6). Nil until loaded.
    @ObservationIgnored private var base: SyncRecord?
    /// The lists as the last pass left them, to tell a change here from a save that changed nothing.
    @ObservationIgnored private var lastLists: BookmarkLists?
    /// A pass (its read, its combining and its write) is under way. Nothing else touches the folder meanwhile.
    @ObservationIgnored private var passRunning = false
    @ObservationIgnored private var passPending = false
    @ObservationIgnored private var passWork: DispatchWorkItem?
    /// A Change… asked for while a pass ran: it runs once the pass is done (finding 7 of the review).
    @ObservationIgnored private var pendingChange: (folder: URL, done: () -> Void)?
    @ObservationIgnored private var lastFingerprint: [String]?
    /// The profiles' names the last pass matched with: a profile whose id becomes known can match another Mac's.
    @ObservationIgnored private var lastNames: [String: String]?
    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?
    @ObservationIgnored private var watchedFolder: URL?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var started = false
    /// The folder chosen again in "Did you move…" though this Mac's file isn't there: the next pass writes it from the
    /// record instead of asking again (S2).
    @ObservationIgnored private var rewriteOwnFile = false
    /// How many writes of this Mac's file have failed in a row: while any has, the folder's own events don't start passes,
    /// and retries back off up to the periodic look (S4).
    @ObservationIgnored private var failedWrites = 0

    private enum Key {
        static let enabled = "syncEnabled"
        /// The folder's path. Also the override for a test build: `defaults write com.digitaln.sidetabs SyncFolder /path`.
        static let folder = "SyncFolder"
        static let documentsAsked = "syncDocumentsAsked"
        static let offReason = "syncOffReason"
        static let mac = "syncMac"
        /// `deviceID` when `mac` was made or last checked: another value means the defaults came from another Mac.
        static let device = "syncDevice"
        static let fileName = "syncFileName"
        /// The folder this Mac last wrote its file to: set once it has joined that folder.
        static let joined = "syncJoinedFolder"
        /// The folder the question about this Mac's file going was asked for. Nothing is written there again until
        /// it's chosen with Change….
        static let movedAsked = "syncMovedAsked"
        /// The Macs whose files this Mac has combined since it joined the folder.
        static let knownMacs = "syncKnownMacs"
        /// The folder the last backup before joining was made for, so a join that keeps failing backs up once.
        static let joinBackup = "syncJoinBackup"
        /// The folder and the Macs read for the first time that the last backup before combining them was made for, so a
        /// write that keeps failing doesn't back up at each pass (S4).
        static let newcomerBackup = "syncNewcomerBackup"

        static let all = [enabled, folder, documentsAsked, offReason, mac, device, fileName, joined, movedAsked, knownMacs, joinBackup,
                          newcomerBackup]
    }

    /// Every key Sync keeps in the app's defaults, for the live-test cleanup in DEVELOPMENT.md.
    static var defaultsKeys: [String] { Key.all }

    /// How often the folder is looked at besides when it says it changed.
    static let lookEvery: TimeInterval = 15

    init(store: TabStore, defaults: UserDefaults = .standard, support: URL = Sync.defaultSupport,
         home: URL = FileManager.default.homeDirectoryForCurrentUser, macName: String = Sync.computerName,
         device: String = Sync.deviceID) {
        self.store = store
        self.defaults = defaults
        self.support = support
        self.home = home
        self.macName = macName
        self.device = device
        defaults.register(defaults: [Key.enabled: true])
        isEnabled = defaults.bool(forKey: Key.enabled)
        folder = defaults.string(forKey: Key.folder).map { URL(filePath: $0, directoryHint: .isDirectory) } ?? SyncFolder.defaultFolder(home: home)
        offReason = defaults.string(forKey: Key.offReason).flatMap(OffReason.init(rawValue:))
    }

    /// The Mac's name, as Sharing in System Settings has it, for naming its file when first made.
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    }

    /// A hash of the Mac's hardware id (IOPlatformUUID), which Migration Assistant and Time Machine don't carry to
    /// another Mac. Only the hash is kept or written.
    static var deviceID: String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        let uuid = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String ?? ""
        let digest = SHA256.hash(data: Data("side-tabs-sync-device\(uuid)".utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static var defaultSupport: URL {
        TabStore.defaultStateURL.deletingLastPathComponent()
    }

    private var recordURL: URL { support.appending(path: "synced-lists.json") }

    private var documentsAsked: Bool {
        get { defaults.bool(forKey: Key.documentsAsked) }
        set { defaults.set(newValue, forKey: Key.documentsAsked) }
    }

    private var mac: UUID {
        if let saved = defaults.string(forKey: Key.mac).flatMap(UUID.init(uuidString:)) { return saved }
        return newMacID()
    }

    /// A new id for this Mac: its file is a new one, and it joins the folder again.
    @discardableResult
    private func newMacID() -> UUID {
        let made = UUID()
        defaults.set(made.uuidString, forKey: Key.mac)
        defaults.set(device, forKey: Key.device)
        defaults.removeObject(forKey: Key.fileName)
        defaults.removeObject(forKey: Key.knownMacs)
        joinedFolder = nil
        base = nil
        return made
    }

    private var joinedFolder: String? {
        get { defaults.string(forKey: Key.joined) }
        set { defaults.set(newValue, forKey: Key.joined) }
    }

    nonisolated private static func path(_ url: URL) -> String { url.standardizedFileURL.path(percentEncoded: false) }

    private var isJoined: Bool { joinedFolder == Self.path(folder) }

    /// The folder this Mac was told its file had gone from: nothing is made or written there (decision 17).
    private var isMovedAway: Bool { defaults.string(forKey: Key.movedAsked) == Self.path(folder) }

    private var knownMacs: Set<UUID> {
        get { Set((defaults.stringArray(forKey: Key.knownMacs) ?? []).compactMap(UUID.init(uuidString:))) }
        set { defaults.set(newValue.map(\.uuidString).sorted(), forKey: Key.knownMacs) }
    }

    private func emptyRecord() -> SyncRecord { SyncRecord(mac: mac, macName: macName) }

    // MARK: Starting

    /// Loads this Mac's record and starts syncing, unless setup still has to ask for Documents access.
    func start() {
        guard !started else { return }
        started = true
        // Defaults from another Mac (Migration Assistant, a Time Machine restore): a new id, so the two Macs don't share
        // one file (finding 4).
        if defaults.string(forKey: Key.mac) != nil, let saved = defaults.string(forKey: Key.device), saved != device {
            log.notice("this Mac's settings came from another Mac: it gets its own file")
            newMacID()
        } else if defaults.string(forKey: Key.device) == nil {
            defaults.set(device, forKey: Key.device)
        }
        let (loaded, report) = SavedFile.load(SyncRecord.self, from: recordURL, rollingBackup: true)
        // A record of another Mac's id isn't this Mac's base, and one read in part would make what it lost look like new
        // edits here (finding 12).
        base = loaded.flatMap { $0.mac == mac && !report.lostAnything ? $0 : nil }
        let localLost = !store.bookmarkLists.hasLists && base?.hasLists == true
        if base == nil || !store.listsLoadedWhole || localLost {
            // Without the base, every item here would look just changed and win over other Macs' newer edits; and lists
            // that weren't loaded whole would look like deletions (finding 1). Join the folder again instead, keeping its
            // arrangement (decision 9).
            if joinedFolder != nil {
                log.notice("joining the folder again: \(self.base == nil ? "no record of the last combine" : "the lists weren't read whole", privacy: .public)")
            }
            joinedFolder = nil
            // Not to be trusted either: this Mac's file in the folder doesn't make a combine out of this join (S1).
            base = nil
        }
        resume()
    }

    private func resume() {
        guard isEnabled else {
            status = .off
            stopWatching()
            return
        }
        guard !needsDocumentsStep else {
            status = .needsAccess
            log.notice("waiting for setup to ask for Documents access")
            return
        }
        if status == .needsAccess || status == .off {
            status = .on
        }
        startWatching()
        requestPass(after: 0)
    }

    /// Setup's Documents step (decision 13): reaching the folder makes macOS ask, once. Declined, Sync turns off and
    /// Settings says why (decision 16).
    func askForDocumentsAccess(then done: @escaping () -> Void = {}) {
        let folder = folder, home = home
        let documents = home.appending(path: "Documents", directoryHint: .isDirectory)
        io.async { [weak self] in
            // Documents itself, so the question comes even before the Side Tabs folder is there.
            let reach = SyncFolder.reach(SyncFolder.isInDocuments(folder, home: home) ? documents : folder)
            DispatchQueue.main.async {
                guard let self else { return }
                self.documentsAsked = true
                if reach == .denied {
                    self.turnOff(because: .documentsDeclined)
                } else {
                    self.log.notice("Documents access allowed")
                    self.resume()
                }
                done()
            }
        }
    }

    /// Setup's "Don't Sync": Sync turns off, and setup doesn't ask again.
    func declineInSetup() {
        documentsAsked = true
        setEnabled(false)
    }

    // MARK: Settings

    /// The toggle (decision 21). Off: this Mac keeps its lists, and the folder's files are left alone, but changes here
    /// are still stamped into this Mac's record (synced-lists.json) with the time they were made. On again with the same
    /// folder and that record: they're combined item by item with what other Macs did meanwhile, as changes made offline
    /// are (Q28). Without the record, or with another folder, the folder's lists and this Mac's are combined as when first
    /// joining (decision 9). A folder this Mac was told its file had gone from stays alone until a folder is chosen with
    /// Change… (decision 17).
    func setEnabled(_ on: Bool) {
        guard on != isEnabled || (on && offReason != nil) else { return }
        if !on, isEnabled, base != nil {
            // What changed since the last pass keeps the time it was made.
            stampHere()
        }
        isEnabled = on
        defaults.set(on, forKey: Key.enabled)
        offReason = nil
        defaults.removeObject(forKey: Key.offReason)
        if on, base == nil {
            joinedFolder = nil
        }
        log.notice("Sync turned \(on ? "on" : "off", privacy: .public)")
        if on {
            // Turned on in Settings is answer enough to macOS's question, which comes now if it hasn't.
            documentsAsked = true
            resume()
        } else {
            status = .off
            stopWatching()
        }
    }

    /// Sync turns itself off (Documents access taken away): as when turned off in Settings, this Mac keeps its record and
    /// which folder it joined, and stamps what changes while off (L1).
    private func turnOff(because reason: OffReason) {
        if isEnabled, base != nil {
            stampHere()
        }
        isEnabled = false
        defaults.set(false, forKey: Key.enabled)
        offReason = reason
        defaults.set(reason.rawValue, forKey: Key.offReason)
        status = .off
        stopWatching()
        log.notice("Sync turned off: \(reason.rawValue, privacy: .public)")
    }

    /// **Change…** (decision 11): the lists move to `new`. If `new` already has Side Tabs files, this Mac's are combined
    /// with them as when first joining (decision 9), unless one of them is this Mac's own, which it carries on from. The
    /// old folder is deleted if nothing's left in it (decision 18). With Sync off, it's only where Sync will go. Choosing
    /// the folder this Mac was told its file had gone from means using it again. Waits for a pass under way.
    func changeFolder(to new: URL, then done: @escaping () -> Void = {}) {
        let new = new.standardizedFileURL
        if passRunning {
            pendingChange = (new, done)
            return
        }
        let wasMovedAway = isMovedAway
        defaults.removeObject(forKey: Key.movedAsked)
        guard Self.path(new) != Self.path(folder) else {
            keepFolder(rewritingOwnFile: wasMovedAway, then: done)
            return
        }
        // With Sync off, or before setup has asked for Documents access (nothing looks in Documents until then), it's only
        // where Sync will go. Which folder this Mac joined is kept: if the new one holds this Mac's file (another Mac moved
        // it there), or it's the same folder again, the first pass there combines (S1).
        guard isEnabled, !needsDocumentsStep else {
            setFolder(new)
            if isEnabled {
                resume()
            }
            done()
            return
        }
        let old = folder, mac = mac, ownName = defaults.string(forKey: Key.fileName), wasJoined = isJoined
        stopWatching()
        // No pass while files move.
        passWork?.cancel()
        passWork = nil
        passRunning = true
        io.async { [weak self] in
            // The same folder by another spelling (iCloud Drive's Documents is a link to the home's): nothing moves and
            // nothing is removed (S5).
            if SyncFolder.sameFolder(old, new) {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.passRunning = false
                    self.keepFolder(rewritingOwnFile: wasMovedAway, then: done)
                }
                return
            }
            let newScan = SyncFolder.scan(new, mac: mac, ownName: ownName)
            let oldScan = SyncFolder.scan(old, mac: mac, ownName: ownName)
            var carriesOn = newScan.own != nil
            var moved = 0
            if newScan.hasFiles {
                if wasJoined, oldScan.own != nil {
                    SyncFolder.removeOwn(from: old, mac: mac, ownName: ownName)
                    SyncFolder.deleteIfEmpty(old)
                }
            } else if wasJoined, oldScan.reach == .reachable, oldScan.own != nil {
                moved = (try? SyncFolder.moveFiles(from: old, to: new, mac: mac, ownName: ownName)) ?? 0
                carriesOn = SyncFolder.scan(new, mac: mac, ownName: ownName).own != nil
                SyncFolder.deleteIfEmpty(old)
            }
            let ownNow = carriesOn ? SyncFolder.scan(new, mac: mac, ownName: ownName).own?.name : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.log.notice("folder changed: \(moved) files moved; \(carriesOn ? "carrying on" : "joining", privacy: .public)")
                self.setFolder(new)
                self.joinedFolder = carriesOn ? Self.path(new) : nil
                if let ownNow {
                    self.defaults.set(ownNow, forKey: Key.fileName)
                }
                self.passRunning = false
                self.status = .on
                self.resume()
                done()
            }
        }
    }

    /// Change… to the folder already in use. Chosen in "Did you move…", this Mac's file is written there again from its
    /// record, rather than asked about again (S2).
    private func keepFolder(rewritingOwnFile: Bool, then done: () -> Void) {
        if rewritingOwnFile {
            rewriteOwnFile = true
        }
        if isEnabled {
            status = .on
            resume()
        }
        done()
    }

    /// **Turn Off Sync** in the question about this Mac's file going (decision 17): this Mac keeps its copy and never
    /// writes to that folder again.
    func turnOffAfterMove() {
        setEnabled(false)
    }

    private func setFolder(_ new: URL) {
        folder = new
        if Self.path(new) == Self.path(SyncFolder.defaultFolder(home: home)) {
            defaults.removeObject(forKey: Key.folder)
        } else {
            defaults.set(new.path(percentEncoded: false), forKey: Key.folder)
        }
        lastFingerprint = nil
    }

    // MARK: Changes here

    /// The store saved: if the lists changed, they go to the folder. With Sync off, they're stamped into this Mac's
    /// record, so they count like changes made offline when Sync is turned back on (Q28).
    func listsSaved() {
        guard started, store.bookmarkLists != lastLists else { return }
        if isEnabled {
            requestPass(after: 0.2)
        } else if stampsWhileOff {
            stampHere()
        }
    }

    /// With Sync off: whether this Mac has a record of combining with the folder it would sync with, which changes here
    /// are stamped into.
    private var stampsWhileOff: Bool { !isEnabled && base != nil }

    /// At quit: this Mac's changes since the last pass are written now, without reading the other Macs' files. What
    /// they saved meanwhile is combined at the next launch. Only over this Mac's own file where it still is: one moved
    /// away moments ago isn't made again (finding 11).
    func saveBeforeQuitting() {
        if stampsWhileOff {
            if store.bookmarkLists != lastLists {
                stampHere()
            }
            io.sync {}
            return
        }
        guard isEnabled, status == .on || status == .unreachable || status == .readOnly, isJoined, !passRunning,
              store.bookmarkLists != lastLists else { return }
        let record = stampHere()
        guard status == .on, let name = defaults.string(forKey: Key.fileName) else { return }
        let folder = folder, mac = mac, support = support, time = now()
        var saved = record
        saved.savedAt = time
        saved.device = device
        io.sync {
            guard SyncFolder.scan(folder, mac: mac, ownName: name).own?.name == name, let data = try? saved.encoded() else { return }
            try? SyncFolder.writeOwn(data, named: name, in: folder, unreadable: nil, support: support, at: time)
        }
    }

    /// This Mac's changes since the last pass, stamped into its record and saved in Application Support.
    @discardableResult
    private func stampHere() -> SyncRecord {
        let record = SyncLists.stamp(store.bookmarkLists, base: base ?? emptyRecord(), names: profileNames(), now: now())
        commit(record, lists: store.bookmarkLists)
        return record
    }

    /// Keeps `record` as this Mac's base, and saves it in Application Support, on the io queue.
    private func commit(_ record: SyncRecord, lists: BookmarkLists) {
        lastLists = lists
        guard base.map({ !$0.sameLists(as: record) }) ?? true else { return }
        base = record
        var saved = record
        saved.savedAt = now()
        saved.device = device
        let url = recordURL, log = log
        io.async {
            do {
                try SavedFile.write(saved.encoded(), to: url)
            } catch {
                log.error("synced-lists.json couldn't be saved (error \((error as NSError).code))")
            }
        }
    }

    // MARK: Passes

    private func requestPass(after delay: TimeInterval) {
        guard isEnabled, !needsDocumentsStep else { return }
        passWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.runPass() }
        passWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// For the checks: runs a pass now.
    func passNow() {
        runPass()
    }

    /// For the checks: the look every `lookEvery` seconds, now.
    func lookNow() {
        look()
    }

    /// For the checks: whether a pass is asked for or under way.
    var isBusy: Bool { passRunning || passWork != nil || pendingChange != nil }

    /// For the checks: waits for the reads and writes asked for so far.
    func waitForFiles() {
        io.sync {}
    }

    private func runPass() {
        passWork = nil
        guard isEnabled, !needsDocumentsStep else { return }
        if passRunning {
            passPending = true
            return
        }
        passRunning = true
        let folder = folder, mac = mac, ownName = defaults.string(forKey: Key.fileName), joined = isJoined
        let movedAway = isMovedAway, known = knownMacs, hasBase = base != nil
        let localHasLists = store.bookmarkLists.hasLists
        let state = store.stateFileURL, support = support, time = now()
        let backedUpFor = defaults.string(forKey: Key.joinBackup), newcomersBackedUp = defaults.string(forKey: Key.newcomerBackup)
        io.async { [weak self] in
            var scan = SyncFolder.scan(folder, mac: mac, ownName: ownName)
            var backup = Backup.notNeeded
            // A folder that holds this Mac's own file, with a record of this Mac's lists: combined, not joined, even when
            // this Mac doesn't know it wrote there (Change… with Sync off, to where another Mac moved the files) (S1).
            let combines = joined || hasBase && scan.own?.record?.mac == mac
            // Joining: the folder is made if it isn't there yet, unless this Mac was told its file went from it.
            if !joined, !movedAway, scan.reach == .missing {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                scan = SyncFolder.scan(folder, mac: mac, ownName: ownName)
            }
            // Both have lists: both are backed up first (decisions 9 and 12). When joining, and when a Mac's file is read
            // for the first time since (its sites may be this Mac's under other ids). Once per folder while a join keeps
            // failing (finding 8).
            let newcomers = scan.others.filter { !known.contains($0.mac) && $0.hasLists }.map(\.mac.uuidString).sorted()
            let newcomerBackup = Self.path(folder) + " " + newcomers.joined(separator: " ")
            let joining = !combines && scan.folderHasLists && scan.pending == 0
            if scan.reach == .reachable, scan.writable, !movedAway, localHasLists,
               joining && backedUpFor != Self.path(folder) || combines && !newcomers.isEmpty && newcomersBackedUp != newcomerBackup {
                do {
                    try SyncFolder.backUpBeforeJoining(state: state, folder: folder, into: support, at: time)
                    backup = .made
                } catch {
                    backup = .failed
                }
            }
            DispatchQueue.main.async {
                self?.finishPass(scan, folder: folder, wasJoined: joined, joined: combines, backup: backup, newcomerBackup: newcomerBackup)
            }
        }
    }

    private enum Backup {
        case notNeeded, made, failed
    }

    /// Ends a pass: runs a Change… or another pass asked for meanwhile.
    private func endPass() {
        passRunning = false
        if let change = pendingChange {
            pendingChange = nil
            changeFolder(to: change.folder, then: change.done)
        } else if passPending {
            passPending = false
            requestPass(after: 0)
        }
    }

    private func finishPass(_ scan: SyncFolder.Scan, folder: URL, wasJoined: Bool, joined: Bool, backup: Backup, newcomerBackup: String) {
        // Turned off, moved to another folder, or a Change… waiting: nothing from this pass is kept or written.
        guard isEnabled, folder == self.folder, wasJoined == isJoined, pendingChange == nil else {
            endPass()
            return
        }
        lastFingerprint = scan.fingerprint
        let local = store.bookmarkLists
        let names = profileNames()
        lastNames = names
        let match = SyncProfileMatch(names: names)

        func stop(_ new: Status, stamp: Bool) {
            if status != new {
                log.notice("sync: \(String(describing: new), privacy: .public) (\(String(describing: scan.reach), privacy: .public))")
            }
            status = new
            if stamp, joined {
                stampHere()
            }
            endPass()
        }

        if scan.reach == .denied, SyncFolder.isInDocuments(folder, home: home) {
            turnOff(because: .documentsDeclined)
            endPass()
            return
        }
        if let other = scan.own?.record?.device, other != device {
            // Another Mac writes this Mac's file: they share an id, from Migration Assistant or a Time Machine restore
            // before this check was kept in the defaults (finding 4). This Mac takes a new one and joins again.
            log.notice("another Mac has this Mac's id: this Mac gets its own file")
            newMacID()
            passPending = true
            endPass()
            return
        }
        if isMovedAway {
            // Asked already: nothing is made or written here (decision 17), even with Sync turned off and on again.
            stop(.moved, stamp: true)
            return
        }
        if !rewriteOwnFile, SyncFolder.ownFileVanished(joined: joined, reach: scan.reach, ownPresent: scan.own != nil) {
            defaults.set(Self.path(folder), forKey: Key.movedAsked)
            stop(.moved, stamp: true)
            onFileMoved?(folder)
            return
        }
        guard scan.reach == .reachable else {
            stop(.unreachable, stamp: true)
            return
        }
        guard scan.writable else {
            stop(.readOnly, stamp: true)
            return
        }
        guard backup != .failed else {
            log.error("couldn't back up before combining; nothing combined")
            stop(.backupFailed, stamp: true)
            return
        }
        if backup == .made {
            if joined {
                defaults.set(newcomerBackup, forKey: Key.newcomerBackup)
            } else {
                defaults.set(Self.path(folder), forKey: Key.joinBackup)
            }
        }

        let result: SyncLists.Result
        let others = scan.others.map(\.mac)
        if joined {
            let newcomers = Set(others).subtracting(knownMacs)
            result = SyncLists.combine(local: local, base: base ?? emptyRecord(), others: scan.others, newcomers: newcomers, match: match, now: now())
            if !newcomers.isEmpty {
                log.notice("read \(newcomers.count) Macs' files for the first time")
            }
        } else {
            // A file that may be another Mac's isn't readable yet: joining without it would give this Mac's items new ids
            // beside that Mac's (finding 2). Wait for it.
            guard scan.pending == 0 else {
                stop(.waiting, stamp: false)
                return
            }
            result = SyncLists.join(local: local, others: scan.folderRecords, mac: mac, macName: macName, match: match, now: now())
            log.notice("joined the folder: \(scan.others.count) other Macs' files, \(result.record.items.count) entries in all")
        }
        if result.lists != local {
            store.applySyncedLists(result.lists)
        }
        commit(result.record, lists: store.bookmarkLists)
        if scan.unreadable > 0 {
            log.notice("\(scan.unreadable) files in the folder couldn't be read yet")
        }

        let name = SyncFolder.fileName(macName: macName, current: defaults.string(forKey: Key.fileName), scan: scan)
        let needsWrite = scan.own?.record.map { !$0.sameLists(as: result.record) || $0.device != device } ?? true
        var record = result.record
        record.savedAt = now()
        record.device = device
        let unreadable = scan.own?.record == nil ? scan.own?.data : nil
        let support = support, time = now()
        // Written off the main thread (finding 10); the pass ends once it's written.
        io.async { [weak self] in
            var failure: Int?
            if needsWrite {
                do {
                    try SyncFolder.writeOwn(record.encoded(), named: name, in: folder, unreadable: unreadable, support: support, at: time)
                } catch {
                    failure = (error as NSError).code
                }
            }
            let print = SyncFolder.fingerprint(folder)
            DispatchQueue.main.async {
                self?.finishWrite(folder: folder, name: name, others: others, joined: joined, failure: failure, fingerprint: print)
            }
        }
    }

    private func finishWrite(folder: URL, name: String, others: [UUID], joined: Bool, failure: Int?, fingerprint: [String]?) {
        guard folder == self.folder, isEnabled else {
            endPass()
            return
        }
        if let failure {
            log.error("this Mac's file couldn't be written (error \(failure))")
            status = .readOnly
            // Tried again after 1, 2, 4, 8 seconds, then at the periodic look; the folder's events (the failed write's
            // own among them) don't start passes meanwhile (S4).
            failedWrites += 1
            endPass()
            if failedWrites < 5 {
                requestPass(after: Double(1 << (failedWrites - 1)))
            }
            return
        }
        failedWrites = 0
        rewriteOwnFile = false
        lastFingerprint = fingerprint
        defaults.set(name, forKey: Key.fileName)
        if joined {
            knownMacs = knownMacs.union(others)
        } else {
            knownMacs = Set(others)
            defaults.removeObject(forKey: Key.joinBackup)
        }
        joinedFolder = Self.path(folder)
        if status != .on {
            log.notice("syncing")
        }
        status = .on
        startWatching()
        endPass()
    }

    // MARK: Watching the folder (decision 7)

    private func startWatching() {
        if timer == nil {
            let timer = Timer(timeInterval: Self.lookEvery, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.look() }
            }
            timer.tolerance = 5
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        if watcher != nil, watchedFolder.map(Self.path) != Self.path(folder) {
            stopWatchingFolder()
        }
        guard watcher == nil else { return }
        let descriptor = open(folder.path(percentEncoded: false), O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .link], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let source = self.watcher, source.data.contains(.delete) || source.data.contains(.rename) {
                    // The folder itself went: watch again on the next look, and let a pass see what happened.
                    self.stopWatchingFolder()
                }
                guard self.failedWrites == 0 else { return }
                self.requestPass(after: 0.5)
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watcher = source
        watchedFolder = folder
    }

    private func stopWatchingFolder() {
        watcher?.cancel()
        watcher = nil
        watchedFolder = nil
    }

    private func stopWatching() {
        stopWatchingFolder()
        timer?.invalidate()
        timer = nil
    }

    /// Every `lookEvery` seconds: a pass if anything in the folder changed, a profile's id became known, or while the
    /// folder can't be used.
    private func look() {
        guard isEnabled, !passRunning, !needsDocumentsStep else { return }
        if isMovedAway {
            return
        }
        if watcher == nil { startWatching() }
        if let lastNames, profileNames() != lastNames {
            requestPass(after: 0)
            return
        }
        let folder = folder, last = lastFingerprint, settled = status == .on
        io.async { [weak self] in
            let print = SyncFolder.fingerprint(folder)
            guard print == nil || print != last || !settled else { return }
            DispatchQueue.main.async { self?.requestPass(after: 0) }
        }
    }
}
