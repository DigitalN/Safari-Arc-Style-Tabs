import Foundation

// Sync's files (docs/adr/0001-sync-through-a-folder.md): reading the Side Tabs folder, writing this Mac's own file
// there, moving the files to another folder, and the backups, which stay in Application Support (decision 12). Off the
// main thread: a file iCloud Drive hasn't downloaded yet is downloaded as it's read. Kept apart from AppKit so
// Tests/SyncChecks can run it against temporary folders. Never logs a path or a file's name: both carry the user's or
// the Mac's name.

nonisolated enum SyncFolder {
    /// Whether the folder can be read.
    enum Reach: Equatable, Sendable {
        case reachable
        /// It isn't there, but the folder it would be in is: deleted, or moved by another Mac.
        case missing
        /// macOS didn't let Side Tabs in (Documents access declined, say).
        case denied
        /// Neither it nor the folder it would be in is there, or it can't be read: a drive unplugged, a network volume.
        case unreachable
    }

    /// This Mac's own file in the folder.
    struct OwnFile: Sendable {
        var name: String
        /// What it holds; nil when it can't be read (its bytes are in `data`) or iCloud Drive hasn't downloaded it yet.
        var record: SyncRecord?
        var data: Data?
    }

    /// What's in the folder.
    struct Scan: Sendable {
        var reach: Reach
        /// Every other Mac's file that could be read, at least in part.
        var others: [SyncRecord] = []
        /// The names of the other Macs' files, so this Mac's file doesn't take one.
        var otherNames: Set<String> = []
        var own: OwnFile?
        /// Other files that may be Side Tabs' but can't be read yet: iCloud Drive hasn't downloaded them, or macOS doesn't
        /// let Side Tabs read them. Joining waits for them (finding 2 of the review).
        var pending = 0
        /// Other Side Tabs files (JSON with a Mac id) that can't be read at all. Left alone.
        var broken = 0
        /// Whether a file can be written in the folder.
        var writable = true
        /// Names, sizes and dates of the files, to tell whether anything changed since.
        var fingerprint: [String] = []

        var othersHaveLists: Bool { others.contains(where: \.hasLists) }
        /// Every record in the folder, this Mac's own (from before Sync was last turned off) included: what joining it
        /// keeps (decision 9).
        var folderRecords: [SyncRecord] { others + (own?.record.map { [$0] } ?? []) }
        var folderHasLists: Bool { folderRecords.contains(where: \.hasLists) }
        var unreadable: Int { pending + broken }
        /// Whether there's any Side Tabs file at all, this Mac's or another's. Other files, like a `package.json`, don't
        /// count.
        var hasFiles: Bool { own != nil || !others.isEmpty || pending > 0 || broken > 0 }
    }

    /// The suffix iCloud Drive gives a file it hasn't downloaded: `.MacBook Air.json.icloud`.
    private static let placeholderSuffix = ".icloud"

    static func defaultFolder(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appending(path: "Documents", directoryHint: .isDirectory).appending(path: "Side Tabs", directoryHint: .isDirectory)
    }

    /// Whether the folder is in Documents, which macOS asks about before Side Tabs can go in.
    static func isInDocuments(_ folder: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let documents = home.appending(path: "Documents").standardizedFileURL.path(percentEncoded: false)
        let path = folder.standardizedFileURL.path(percentEncoded: false)
        return path == documents || path.hasPrefix(documents.hasSuffix("/") ? documents : documents + "/")
    }

    /// Whether two spellings name the same folder: the same path once links are followed (iCloud Drive's Documents is a
    /// link to the home's), or the same item on disk (S5).
    static func sameFolder(_ a: URL, _ b: URL) -> Bool {
        func path(_ url: URL) -> String { url.standardizedFileURL.path(percentEncoded: false) }
        if path(a) == path(b) || path(a.resolvingSymlinksInPath()) == path(b.resolvingSymlinksInPath()) { return true }
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let first = try? a.resourceValues(forKeys: key).fileResourceIdentifier,
              let second = try? b.resourceValues(forKeys: key).fileResourceIdentifier else { return false }
        return first.isEqual(second)
    }

    // MARK: Reading

    static func reach(_ folder: URL) -> Reach {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            return .reachable
        } catch {
            return reach(after: error, folder: folder)
        }
    }

    private static func reach(after error: Error, folder: URL) -> Reach {
        let error = error as NSError
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        let posix = underlying?.domain == NSPOSIXErrorDomain ? underlying?.code : (error.domain == NSPOSIXErrorDomain ? error.code : nil)
        if error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoPermission.rawValue || posix == Int(EPERM) || posix == Int(EACCES) {
            return .denied
        }
        if error.domain == NSCocoaErrorDomain && (error.code == CocoaError.fileReadNoSuchFile.rawValue || error.code == CocoaError.fileNoSuchFile.rawValue)
            || posix == Int(ENOENT) {
            var isFolder: ObjCBool = false
            let parent = folder.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
            // A volume picked as the folder is unmounted, not moved: it's waited for (decision 10).
            if ["/", "/Volumes", "/Volumes/"].contains(parent) {
                return .unreachable
            }
            return FileManager.default.fileExists(atPath: parent, isDirectory: &isFolder) && isFolder.boolValue ? .missing : .unreachable
        }
        return .unreachable
    }

    /// Reads every Side Tabs file in the folder. A file iCloud Drive hasn't downloaded is asked for, and counted as
    /// unreadable until it's there; this Mac's own file counts as there all the same. `ownName`: the name this Mac's file
    /// was last written as, which is how an unreadable one is still known as this Mac's.
    static func scan(_ folder: URL, mac: UUID, ownName: String?) -> Scan {
        let files = FileManager.default
        let names: [String]
        do {
            names = try files.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        } catch {
            return Scan(reach: reach(after: error, folder: folder))
        }
        var scan = Scan(reach: .reachable)
        for entry in names.sorted() {
            let url = folder.appending(path: entry)
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            if entry.hasPrefix("."), entry.hasSuffix(".json" + placeholderSuffix) {
                // Not downloaded yet (older iCloud Drive): ask for it; the folder changes when it's there.
                let name = String(entry.dropFirst().dropLast(placeholderSuffix.count))
                try? files.startDownloadingUbiquitousItem(at: folder.appending(path: name))
                scan.fingerprint.append("\(entry) placeholder")
                if name == ownName {
                    scan.own = OwnFile(name: name, record: nil, data: nil)
                } else {
                    scan.pending += 1
                    scan.otherNames.insert(name)
                }
                continue
            }
            guard !entry.hasPrefix("."), entry.hasSuffix(".json"), values?.isRegularFile == true else { continue }
            scan.fingerprint.append("\(entry) \(values?.fileSize ?? -1) \(values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0)")
            guard let data = try? Data(contentsOf: url) else {
                if entry == ownName {
                    scan.own = OwnFile(name: entry, record: nil, data: nil)
                } else {
                    scan.pending += 1
                    scan.otherNames.insert(entry)
                }
                continue
            }
            guard let record = decode(data) else {
                if entry == ownName {
                    scan.own = OwnFile(name: entry, record: nil, data: data)
                } else {
                    // Left alone either way, and its name isn't taken.
                    scan.otherNames.insert(entry)
                    if looksLikeSideTabs(data) {
                        scan.broken += 1
                    }
                }
                continue
            }
            if record.mac == mac {
                // Two files with this Mac's id (one copied in Finder): the one last written by this Mac wins.
                if scan.own == nil || entry == ownName {
                    scan.own = OwnFile(name: entry, record: record, data: data)
                }
            } else {
                scan.others.append(record)
                scan.otherNames.insert(entry)
            }
        }
        scan.writable = files.isWritableFile(atPath: folder.path(percentEncoded: false))
        return scan
    }

    /// Whether the data is a JSON object with a Mac id: a Side Tabs file, even if this build can't read it.
    static func looksLikeSideTabs(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["mac"] != nil
    }

    /// A Side Tabs file's record, read entry by entry; nil when it isn't one (no Mac id) or isn't JSON.
    static func decode(_ data: Data) -> SyncRecord? {
        let decoder = JSONDecoder()
        decoder.userInfo[SavedFileReport.userInfoKey] = SavedFileReport()
        return try? decoder.decode(SyncRecord.self, from: data)
    }

    /// Only the names, sizes and dates, to tell whether to read the files again. Nil when the folder can't be read.
    static func fingerprint(_ folder: URL) -> [String]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) else { return nil }
        return names.sorted().compactMap { entry in
            if entry.hasPrefix("."), entry.hasSuffix(".json" + placeholderSuffix) { return "\(entry) placeholder" }
            guard !entry.hasPrefix("."), entry.hasSuffix(".json") else { return nil }
            let values = try? folder.appending(path: entry).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { return nil }
            return "\(entry) \(values?.fileSize ?? -1) \(values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0)"
        }
    }

    // MARK: The vanished file (decision 17)

    /// Whether this Mac's own file has gone from a folder it has written it to: moved by another Mac (Change… there),
    /// or the folder moved or deleted. Only a folder that can be looked in counts, or one that isn't there while the
    /// folder it was in is; a folder that can't be reached at all (a drive unplugged) is waited for instead (decision 10).
    /// Another Mac's file going never counts.
    static func ownFileVanished(joined: Bool, reach: Reach, ownPresent: Bool) -> Bool {
        guard joined else { return false }
        switch reach {
        case .reachable: return !ownPresent
        case .missing: return true
        case .denied, .unreachable: return false
        }
    }

    // MARK: Writing

    /// The name for this Mac's file: the one it has, else the Mac's name (`MacBook Air.json`), or with " 2", " 3"… when
    /// another Mac's file has it.
    static func fileName(macName: String, current: String?, scan: Scan) -> String {
        if let own = scan.own?.name { return own }
        if let current, !scan.otherNames.contains(current) { return current }
        var stem = macName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while stem.hasPrefix(".") { stem.removeFirst() }
        if stem.isEmpty { stem = "Mac" }
        var name = "\(stem).json"
        var number = 2
        while scan.otherNames.contains(name) {
            name = "\(stem) \(number).json"
            number += 1
        }
        return name
    }

    /// Writes this Mac's file, atomically. A file of its name that couldn't be read is copied into `support` first
    /// (decision 12); if that fails, nothing is written.
    static func writeOwn(_ data: Data, named name: String, in folder: URL, unreadable: Data?, support: URL, at date: Date) throws {
        if let unreadable {
            try copyAside(unreadable, as: "Sync file", into: support, at: date)
        }
        let url = folder.appending(path: name)
        try data.write(to: url, options: .atomic)
    }

    /// Writes `data` into `support` as `<stem> unreadable <date>.json`, never over another file.
    @discardableResult
    static func copyAside(_ data: Data, as stem: String, into support: URL, at date: Date) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: support, withIntermediateDirectories: true)
        let base = String(SavedFile.asideName(for: URL(filePath: "/\(stem).json"), at: date).dropLast(5))
        var target = support.appending(path: base + ".json")
        var number = 2
        while files.fileExists(atPath: target.path(percentEncoded: false)) {
            target = support.appending(path: "\(base) \(number).json")
            number += 1
        }
        try data.write(to: target, options: .withoutOverwriting)
        return target
    }

    /// `state before Sync 2026-12-15 at 10.04.05.json` and `Side Tabs folder before Sync 2026-12-15 at 10.04.05`.
    static func backupNames(at date: Date) -> (state: String, folder: String) {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let stamp = format.string(from: date)
        return ("state before Sync \(stamp).json", "Side Tabs folder before Sync \(stamp)")
    }

    /// Before joining a folder that has lists while this Mac has its own (decision 9): copies state.json and the folder's
    /// Side Tabs files into `support`. Throws when a copy fails, and then nothing is combined.
    static func backUpBeforeJoining(state: URL, folder: URL, into support: URL, at date: Date) throws {
        let files = FileManager.default
        let names = backupNames(at: date)
        try files.createDirectory(at: support, withIntermediateDirectories: true)
        if files.fileExists(atPath: state.path(percentEncoded: false)) {
            try files.copyItem(at: state, to: unique(support.appending(path: names.state)))
        }
        let copies = unique(support.appending(path: names.folder, directoryHint: .isDirectory))
        try files.createDirectory(at: copies, withIntermediateDirectories: true)
        for entry in (try? files.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        where !entry.hasPrefix(".") && entry.hasSuffix(".json") {
            try files.copyItem(at: folder.appending(path: entry), to: copies.appending(path: entry))
        }
    }

    private static func unique(_ url: URL) -> URL {
        let files = FileManager.default
        guard files.fileExists(atPath: url.path(percentEncoded: false)) else { return url }
        let isJSON = url.pathExtension == "json"
        let stem = isJSON ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
        var number = 2
        while true {
            let name = isJSON ? "\(stem) \(number).json" : "\(stem) \(number)"
            let candidate = url.deletingLastPathComponent().appending(path: name)
            if !files.fileExists(atPath: candidate.path(percentEncoded: false)) { return candidate }
            number += 1
        }
    }

    // MARK: Moving (decision 11)

    /// The names of every Side Tabs file in the folder: each Mac's that can be read, this Mac's own, and ones iCloud
    /// Drive hasn't downloaded.
    static func sideTabsFiles(in folder: URL, mac: UUID, ownName: String?) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return names.compactMap { entry in
            if entry.hasPrefix("."), entry.hasSuffix(".json" + placeholderSuffix) {
                return String(entry.dropFirst().dropLast(placeholderSuffix.count))
            }
            guard !entry.hasPrefix("."), entry.hasSuffix(".json") else { return nil }
            if entry == ownName { return entry }
            // A file that can't be read is moved too: it may be another Mac's that isn't downloaded yet.
            guard let data = try? Data(contentsOf: folder.appending(path: entry)) else { return entry }
            return looksLikeSideTabs(data) ? entry : nil
        }
    }

    /// Moves every Mac's Side Tabs file from `old` to `new`, which is made if it isn't there. A name already taken in
    /// `new` gets " 2". Says how many moved; one that can't be moved stays, and so does the old folder.
    @discardableResult
    static func moveFiles(from old: URL, to new: URL, mac: UUID, ownName: String?) throws -> Int {
        let files = FileManager.default
        try files.createDirectory(at: new, withIntermediateDirectories: true)
        var moved = 0
        for name in sideTabsFiles(in: old, mac: mac, ownName: ownName) {
            let target = unique(new.appending(path: name))
            do {
                try files.moveItem(at: old.appending(path: name), to: target)
                moved += 1
            } catch {
                continue
            }
        }
        return moved
    }

    /// Takes this Mac's own file out of a folder it's leaving for one that already has lists.
    static func removeOwn(from folder: URL, mac: UUID, ownName: String?) {
        let scan = scan(folder, mac: mac, ownName: ownName)
        guard let own = scan.own else { return }
        try? FileManager.default.removeItem(at: folder.appending(path: own.name))
    }

    /// Deletes the folder if nothing's left in it but Finder's `.DS_Store` (decision 18). Says whether it did.
    @discardableResult
    static func deleteIfEmpty(_ folder: URL) -> Bool {
        let files = FileManager.default
        // Never one of the Mac's own folders, even if the lists were kept right in it.
        let path = folder.standardizedFileURL.path(percentEncoded: false)
        let home = files.homeDirectoryForCurrentUser
        let kept = [home, home.appending(path: "Documents"), home.appending(path: "Desktop"), home.appending(path: "Downloads"),
                    home.appending(path: "Library/Mobile Documents/com~apple~CloudDocs")]
            .map { $0.standardizedFileURL.path(percentEncoded: false) }
        func trimmed(_ path: String) -> String { path.hasSuffix("/") ? String(path.dropLast()) : path }
        guard !kept.map(trimmed).contains(trimmed(path)), folder.pathComponents.count > 3 else { return false }
        guard let names = try? files.contentsOfDirectory(atPath: folder.path(percentEncoded: false)),
              names.allSatisfy({ $0 == ".DS_Store" }) else { return false }
        return (try? files.removeItem(at: folder)) != nil
    }

    // MARK: Showing it

    /// The folder as Settings shows it: `Documents › Side Tabs`, `iCloud Drive › Side Tabs`, or the whole path for a
    /// folder outside the home folder. It never looks at the disk, so Settings and setup can show it before macOS has
    /// been asked about Documents.
    static func displayPath(_ folder: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        let path = folder.standardizedFileURL.path(percentEncoded: false)
        let homePath = home.standardizedFileURL.path(percentEncoded: false)
        let cloud = homePath + (homePath.hasSuffix("/") ? "" : "/") + "Library/Mobile Documents/com~apple~CloudDocs"
        func parts(under root: String, first: String?) -> [String] {
            (first.map { [$0] } ?? []) + path.dropFirst(root.count).split(separator: "/").map(String.init)
        }
        let names: [String]
        if path == cloud || path.hasPrefix(cloud + "/") {
            names = parts(under: cloud, first: "iCloud Drive")
        } else if path.hasPrefix(homePath.hasSuffix("/") ? homePath : homePath + "/") {
            names = parts(under: homePath, first: nil)
        } else {
            names = path.split(separator: "/").map(String.init)
        }
        return names.joined(separator: " › ")
    }

    /// “Side Tabs” in Documents: the folder's name and the one it's in, for the question when this Mac's file has gone.
    static func describe(_ folder: URL) -> (name: String, parent: String) {
        let files = FileManager.default
        let parent = folder.deletingLastPathComponent()
        let parentPath = parent.path(percentEncoded: false)
        let parentName = files.fileExists(atPath: parentPath) ? files.displayName(atPath: parentPath) : parent.lastPathComponent
        return (folder.lastPathComponent, parentName)
    }
}
