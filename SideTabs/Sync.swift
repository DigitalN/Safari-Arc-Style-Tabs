import Foundation
import Observation
import os
import SystemConfiguration

// Sync (docs/adr/0001-sync-through-a-folder.md): keeps the Profile's lists in the Side Tabs folder and combines in what
// other Macs save there. Each pass reads the folder off the main thread (SyncFolder), combines on the main thread where
// the lists are (SyncLists), gives the store what changed, and writes this Mac's file if its lists changed. A pass runs
// at launch, after each save of the lists here, within a moment of a file in the folder changing, and every so often.
//
// What's kept where:
// - The folder: one file per Mac (decision 19).
// - Application Support/Side Tabs/synced-lists.json: this Mac's lists as it last combined them, the base for finding
//   what changed here (decision 6), and the file it writes to the folder. It's kept while the folder can't be reached,
//   so changes made meanwhile keep the time they were made (decision 10).
// - The app's defaults: the setting, the folder, this Mac's id and file name, and which folder it last wrote to.

@Observable
final class Sync {
    enum Status: Equatable {
        /// Sync is off.
        case off
        /// Waiting for Documents access, asked in setup (decision 13).
        case needsAccess
        case on
        /// The folder can't be reached: changes stay on this Mac until it's back (decision 10).
        case unreachable
        /// This Mac's file has gone from the folder (decision 17).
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
        case .moved: return "Your Favorites and Pinned aren't in this folder anymore. Choose where they are now, or turn off Sync."
        case .needsAccess: return "Waiting for access to Documents."
        case .off, .on: return nil
        }
    }

    var folderDisplay: String { SyncFolder.displayPath(folder) }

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
    @ObservationIgnored private let io = DispatchQueue(label: "com.digitaln.sidetabs.sync", qos: .utility)
    @ObservationIgnored private let log = Logger(subsystem: "com.digitaln.sidetabs", category: "sync")
    /// This Mac's lists as it last combined them (decision 6). Nil until loaded.
    @ObservationIgnored private var base: SyncRecord?
    /// The lists as the last pass left them, to tell a change here from a save that changed nothing.
    @ObservationIgnored private var lastLists: BookmarkLists?
    @ObservationIgnored private var passRunning = false
    @ObservationIgnored private var passPending = false
    @ObservationIgnored private var passWork: DispatchWorkItem?
    @ObservationIgnored private var lastFingerprint: [String]?
    /// The profiles' names the last pass matched with: a profile whose id becomes known can match another Mac's.
    @ObservationIgnored private var lastNames: [String: String]?
    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var started = false

    private enum Key {
        static let enabled = "syncEnabled"
        /// The folder's path. Also the override for a test build: `defaults write com.digitaln.sidetabs SyncFolder /path`.
        static let folder = "SyncFolder"
        static let documentsAsked = "syncDocumentsAsked"
        static let offReason = "syncOffReason"
        static let mac = "syncMac"
        static let fileName = "syncFileName"
        /// The folder this Mac last wrote its file to: set once it has joined that folder.
        static let joined = "syncJoinedFolder"
        /// The folder the question about this Mac's file going was last asked for.
        static let movedAsked = "syncMovedAsked"
    }

    /// How often the folder is looked at besides when it says it changed.
    static let lookEvery: TimeInterval = 15

    init(store: TabStore, defaults: UserDefaults = .standard, support: URL = Sync.defaultSupport,
         home: URL = FileManager.default.homeDirectoryForCurrentUser, macName: String = Sync.computerName) {
        self.store = store
        self.defaults = defaults
        self.support = support
        self.home = home
        self.macName = macName
        defaults.register(defaults: [Key.enabled: true])
        isEnabled = defaults.bool(forKey: Key.enabled)
        folder = defaults.string(forKey: Key.folder).map { URL(filePath: $0, directoryHint: .isDirectory) } ?? SyncFolder.defaultFolder(home: home)
        offReason = defaults.string(forKey: Key.offReason).flatMap(OffReason.init(rawValue:))
    }

    /// The Mac's name, as Sharing in System Settings has it, for naming its file when first made.
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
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
        let made = UUID()
        defaults.set(made.uuidString, forKey: Key.mac)
        return made
    }

    private var joinedFolder: String? {
        get { defaults.string(forKey: Key.joined) }
        set { defaults.set(newValue, forKey: Key.joined) }
    }

    private var isJoined: Bool { joinedFolder == folder.standardizedFileURL.path(percentEncoded: false) }

    private func emptyRecord() -> SyncRecord { SyncRecord(mac: mac, macName: macName) }

    // MARK: Starting

    /// Loads this Mac's record and starts syncing, unless setup still has to ask for Documents access.
    func start() {
        guard !started else { return }
        started = true
        let loaded = SavedFile.load(SyncRecord.self, from: recordURL, rollingBackup: true).value
        // A record of another Mac's id (copied over from another Mac's Application Support) isn't this Mac's base.
        base = loaded.flatMap { $0.mac == mac ? $0 : nil }
        if base == nil {
            // Without the base, every item here would look just changed and win over other Macs' newer edits: join the
            // folder again instead, keeping its arrangement (decision 9).
            joinedFolder = nil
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
        startWatching()
        requestPass(after: 0)
    }

    /// Setup's Documents step (decision 13): reaching the folder makes macOS ask, once. Declined, Sync turns off and
    /// Settings says why (decision 16).
    func askForDocumentsAccess(then done: @escaping () -> Void = {}) {
        let folder = folder
        let documents = home.appending(path: "Documents", directoryHint: .isDirectory)
        io.async { [weak self] in
            // Documents itself, so the question comes even before the Side Tabs folder is there.
            let reach = SyncFolder.reach(SyncFolder.isInDocuments(folder, home: documents.deletingLastPathComponent()) ? documents : folder)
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

    /// The toggle (decision 21). Off: this Mac keeps its lists, and the folder's files are left alone (decision 15). On
    /// again: the folder's lists and this Mac's are combined as when first joining (decision 9).
    func setEnabled(_ on: Bool) {
        guard on != isEnabled || (on && offReason != nil) else { return }
        isEnabled = on
        defaults.set(on, forKey: Key.enabled)
        offReason = nil
        defaults.removeObject(forKey: Key.offReason)
        joinedFolder = nil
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

    private func turnOff(because reason: OffReason) {
        isEnabled = false
        defaults.set(false, forKey: Key.enabled)
        offReason = reason
        defaults.set(reason.rawValue, forKey: Key.offReason)
        joinedFolder = nil
        status = .off
        stopWatching()
        log.notice("Sync turned off: \(reason.rawValue, privacy: .public)")
    }

    /// **Change…** (decision 11): the lists move to `new`. If `new` already has Side Tabs files, this Mac's are combined
    /// with them as when first joining (decision 9), unless one of them is this Mac's own, which it carries on from. The
    /// old folder is deleted if nothing's left in it (decision 18). With Sync off, it's only where Sync will go.
    func changeFolder(to new: URL, then done: @escaping () -> Void = {}) {
        let new = new.standardizedFileURL
        guard new.path(percentEncoded: false) != folder.standardizedFileURL.path(percentEncoded: false) else {
            if isEnabled { requestPass(after: 0) }
            done()
            return
        }
        guard isEnabled else {
            setFolder(new)
            joinedFolder = nil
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
            DispatchQueue.main.async {
                guard let self else { return }
                self.log.notice("folder changed: \(moved) files moved; \(carriesOn ? "carrying on" : "joining", privacy: .public)")
                self.setFolder(new)
                self.joinedFolder = carriesOn ? new.path(percentEncoded: false) : nil
                if let own = newScan.own?.name, carriesOn {
                    self.defaults.set(own, forKey: Key.fileName)
                }
                self.passRunning = false
                self.status = .on
                self.resume()
                done()
            }
        }
    }

    /// **Turn Off Sync** in the question about this Mac's file going (decision 17): this Mac keeps its copy and never
    /// writes to that folder again.
    func turnOffAfterMove() {
        setEnabled(false)
    }

    private func setFolder(_ new: URL) {
        folder = new
        if new.path(percentEncoded: false) == SyncFolder.defaultFolder(home: home).standardizedFileURL.path(percentEncoded: false) {
            defaults.removeObject(forKey: Key.folder)
        } else {
            defaults.set(new.path(percentEncoded: false), forKey: Key.folder)
        }
        lastFingerprint = nil
    }

    // MARK: Changes here

    /// The store saved: if the lists changed, they go to the folder.
    func listsSaved() {
        guard isEnabled, started, store.bookmarkLists != lastLists else { return }
        requestPass(after: 0.2)
    }

    /// At quit: this Mac's changes since the last pass are written now, without reading the folder. What other Macs
    /// saved meanwhile is combined at the next launch.
    func saveBeforeQuitting() {
        guard isEnabled, status == .on || status == .unreachable, store.bookmarkLists != lastLists else { return }
        let record = stampHere()
        guard status == .on, isJoined, let name = defaults.string(forKey: Key.fileName) else { return }
        try? write(record, named: name, unreadable: nil)
    }

    /// This Mac's changes since the last pass, stamped into its record and saved in Application Support.
    @discardableResult
    private func stampHere() -> SyncRecord {
        let record = SyncLists.stamp(store.bookmarkLists, base: base ?? emptyRecord(), names: profileNames(), now: now())
        commit(record, lists: store.bookmarkLists)
        return record
    }

    private func commit(_ record: SyncRecord, lists: BookmarkLists) {
        lastLists = lists
        guard base.map({ !$0.sameLists(as: record) }) ?? true else { return }
        base = record
        var saved = record
        saved.savedAt = now()
        if let data = try? saved.encoded() {
            do {
                try SavedFile.write(data, to: recordURL)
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

    /// For the checks: whether a pass is asked for or under way.
    var isBusy: Bool { passRunning || passWork != nil }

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
        let localHasLists = store.bookmarkLists.hasLists
        let state = store.stateFileURL, support = support, time = now()
        io.async { [weak self] in
            var scan = SyncFolder.scan(folder, mac: mac, ownName: ownName)
            var backedUp = true
            if !joined {
                // Joining: the folder is made if it isn't there yet.
                if scan.reach == .missing {
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    scan = SyncFolder.scan(folder, mac: mac, ownName: ownName)
                }
                // Both have lists: both are backed up first (decisions 9 and 12).
                if scan.reach == .reachable, localHasLists, scan.folderHasLists {
                    do {
                        try SyncFolder.backUpBeforeJoining(state: state, folder: folder, into: support, at: time)
                    } catch {
                        backedUp = false
                    }
                }
            }
            DispatchQueue.main.async {
                self?.finishPass(scan, folder: folder, joined: joined, backedUp: backedUp)
            }
        }
    }

    private func finishPass(_ scan: SyncFolder.Scan, folder: URL, joined: Bool, backedUp: Bool) {
        passRunning = false
        defer {
            if passPending {
                passPending = false
                requestPass(after: 0)
            }
        }
        // Turned off, or moved to another folder, meanwhile.
        guard isEnabled, folder == self.folder, joined == isJoined else { return }
        lastFingerprint = scan.fingerprint
        let local = store.bookmarkLists
        let names = profileNames()
        lastNames = names
        let match = SyncProfileMatch(names: names)

        if scan.reach == .denied, SyncFolder.isInDocuments(folder, home: home) {
            turnOff(because: .documentsDeclined)
            return
        }
        if SyncFolder.ownFileVanished(joined: joined, reach: scan.reach, ownPresent: scan.own != nil) {
            if status != .moved {
                log.notice("this Mac's file has gone from the folder; it isn't made again there")
            }
            status = .moved
            stampHere()
            if defaults.string(forKey: Key.movedAsked) != folder.path(percentEncoded: false) {
                defaults.set(folder.path(percentEncoded: false), forKey: Key.movedAsked)
                onFileMoved?(folder)
            }
            return
        }
        guard scan.reach == .reachable else {
            if status != .unreachable {
                log.notice("can't reach the folder (\(String(describing: scan.reach), privacy: .public)); changes stay on this Mac")
            }
            status = .unreachable
            if joined {
                stampHere()
            }
            return
        }
        guard backedUp else {
            log.error("couldn't back up before joining the folder; nothing combined")
            status = .unreachable
            return
        }

        let result: SyncLists.Result
        if joined {
            result = SyncLists.combine(local: local, base: base ?? emptyRecord(), others: scan.others, match: match, now: now())
        } else {
            result = SyncLists.join(local: local, others: scan.folderRecords, mac: mac, macName: macName, match: match, now: now())
            log.notice("joined the folder: \(scan.others.count) other Macs' files, \(result.record.items.count) entries in all")
        }
        if result.lists != local {
            store.applySyncedLists(result.lists)
            log.notice("lists changed by other Macs: \(result.lists.all.count) favorites and pinned items now")
        }
        commit(result.record, lists: store.bookmarkLists)
        if scan.unreadable > 0 {
            log.notice("\(scan.unreadable) files in the folder couldn't be read yet")
        }

        let name = SyncFolder.fileName(macName: macName, current: defaults.string(forKey: Key.fileName), scan: scan)
        let needsWrite = scan.own?.record.map { !$0.sameLists(as: result.record) } ?? true
        defaults.set(name, forKey: Key.fileName)
        if needsWrite {
            do {
                try write(result.record, named: name, unreadable: scan.own?.record == nil ? scan.own?.data : nil)
            } catch {
                log.error("this Mac's file couldn't be written (error \((error as NSError).code))")
                status = .unreachable
                return
            }
        }
        joinedFolder = folder.standardizedFileURL.path(percentEncoded: false)
        if status != .on {
            log.notice("syncing")
        }
        status = .on
        startWatching()
    }

    private func write(_ record: SyncRecord, named name: String, unreadable: Data?) throws {
        var record = record
        record.savedAt = now()
        let data = try record.encoded()
        try SyncFolder.writeOwn(data, named: name, in: folder, unreadable: unreadable, support: support, at: now())
        lastFingerprint = SyncFolder.fingerprint(folder)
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
                self.requestPass(after: 0.5)
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watcher = source
    }

    private func stopWatchingFolder() {
        watcher?.cancel()
        watcher = nil
    }

    private func stopWatching() {
        stopWatchingFolder()
        timer?.invalidate()
        timer = nil
    }

    /// Every `lookEvery` seconds: a pass if anything in the folder changed, or while it can't be reached or this Mac's
    /// file is gone.
    private func look() {
        guard isEnabled, !passRunning, !needsDocumentsStep else { return }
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
