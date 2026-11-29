import Foundation
import os
import Synchronization

// Reading and writing the files Side Tabs keeps in ~/Library/Application Support/Side Tabs (#59): state.json,
// profiles.json and minimized-windows.json.
//
// - Each file is read key by key and entry by entry (`lenient`, `LenientList`, `LenientDictionary`), so something
//   this build can't read costs only itself, never the whole file.
// - A file that isn't there is told apart from one that is there but can't be read.
// - A file whose read dropped anything, or that couldn't be read at all, is copied aside as
//   `<name> unreadable <yyyy-MM-dd at HH.mm.ss>.json` before the first save over it. If that copy fails, the file
//   isn't saved again until Side Tabs restarts. The guard is in `write`, which every save of these files goes
//   through, the quit's included.
// - The log gets key names and counts only, never what's in them.
// Kept apart from AppKit so the checks can run it (Tests/StoreChecks, ProfileChecks, MinimizeChecks).

/// What a saved file's read found: how many entries each key had, and what couldn't be read. Key names and
/// counts only, for the log. One read fills it in, through the decoder's `userInfo`.
nonisolated final class SavedFileReport: @unchecked Sendable {
    enum Outcome: Equatable {
        /// There's no file: nothing to lose.
        case noFile
        /// There's a file, but it can't be read (or isn't a JSON object).
        case unreadable
        /// It was read, maybe with some keys or entries left out (`dropped`).
        case read
    }

    static let userInfoKey = CodingUserInfoKey(rawValue: "SideTabs.SavedFileReport")!

    fileprivate(set) var outcome = Outcome.read
    /// Entries read, by key, in the order they were noted.
    private(set) var counts: [(key: String, count: Int)] = []
    /// Keys, entries and fields left out because they couldn't be read, by where they were (`label`).
    private(set) var dropped: [(key: String, count: Int)] = []

    /// Whether anything in the file is lost if it's saved over: it couldn't be read, or something in it was left out.
    var lostAnything: Bool { outcome == .unreadable || !dropped.isEmpty }

    /// How many were left out at `key` ("cleanup.closedTabs"), 0 if none.
    func droppedCount(_ key: String) -> Int {
        dropped.first { $0.key == key }?.count ?? 0
    }

    func noteCount(_ key: String, _ count: Int) {
        counts.append((key, count))
    }

    /// Something at `path` couldn't be read and was left out.
    func noteDropped(at path: [CodingKey]) {
        let key = Self.label(path)
        if let index = dropped.firstIndex(where: { $0.key == key }) {
            dropped[index].count += 1
        } else {
            dropped.append((key, 1))
        }
    }

    /// A path as the log shows it: its field names, like `pinnedTree.folder.children`. Never a dictionary's own keys
    /// (a profile's UUID, a page's address in `orphanNames`) or an index.
    static func label(_ path: [CodingKey]) -> String {
        let names = path.compactMap { key -> String? in
            guard key.intValue == nil, key.stringValue != "default", !key.stringValue.isEmpty,
                  key.stringValue.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
            return key.stringValue
        }
        return names.isEmpty ? "the file" : names.joined(separator: ".")
    }

    /// For the log: "bookmarks 2, favorites 3, …", then what was dropped.
    var summary: String {
        let read = counts.map { "\($0.key) \($0.count)" }.joined(separator: ", ")
        guard !dropped.isEmpty else { return "\(read); nothing dropped" }
        return "\(read); dropped \(dropped.map { "\($0.key) \($0.count)" }.joined(separator: ", "))"
    }
}

extension Decoder {
    /// The report of the read this decoder is part of, if it's one of `SavedFile.load`'s.
    nonisolated var savedFileReport: SavedFileReport? {
        userInfo[SavedFileReport.userInfoKey] as? SavedFileReport
    }
}

extension KeyedDecodingContainer {
    /// The value at `key`, or nil when it's missing or null. A value that can't be read is nil too, and noted as
    /// dropped. `expected`: a missing key counts as dropped as well.
    nonisolated func lenient<T: Decodable>(_ type: T.Type, forKey key: Key, report: SavedFileReport?, expected: Bool = false) -> T? {
        guard contains(key), (try? decodeNil(forKey: key)) != true else {
            if expected { report?.noteDropped(at: codingPath + [key]) }
            return nil
        }
        do {
            return try decode(type, forKey: key)
        } catch {
            report?.noteDropped(at: codingPath + [key])
            return nil
        }
    }

    /// The list at `key`, entry by entry: an entry that can't be read is left out, and noted. Nil when the key is
    /// missing, or isn't a list at all (noted).
    nonisolated func lenientList<T: Decodable>(_ type: T.Type, forKey key: Key, report: SavedFileReport?) -> [T]? {
        lenient(LenientList<T>.self, forKey: key, report: report)?.elements
    }
}

/// A list read entry by entry: an entry that can't be read is left out, and noted in the read's report. Decoding
/// fails only when it isn't a list at all.
nonisolated struct LenientList<Element: Decodable>: Decodable {
    var elements: [Element] = []
    /// How many entries were left out.
    var dropped = 0

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        while !container.isAtEnd {
            // An entry never fails to decode, so the container always moves on to the next.
            if let element = try container.decode(Entry.self).value {
                elements.append(element)
            } else {
                dropped += 1
            }
        }
    }

    private struct Entry: Decodable {
        var value: Element?

        init(from decoder: Decoder) {
            do {
                value = try decoder.singleValueContainer().decode(Element.self)
            } catch {
                value = nil
                decoder.savedFileReport?.noteDropped(at: decoder.codingPath)
            }
        }
    }
}

/// A JSON object read key by key: a value that can't be read is left out, noted, and its key kept in `unreadable`,
/// so the caller can fall back to an older twin for it. Decoding fails only when it isn't an object at all.
nonisolated struct LenientDictionary<Value: Decodable>: Decodable {
    var values: [String: Value] = [:]
    var unreadable: Set<String> = []

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        for key in container.allKeys {
            do {
                values[key.stringValue] = try container.decode(Value.self, forKey: key)
            } catch {
                unreadable.insert(key.stringValue)
                decoder.savedFileReport?.noteDropped(at: container.codingPath + [key])
            }
        }
    }
}

nonisolated enum SavedFile {
    private static let log = Logger(subsystem: "com.digitaln.sidetabs", category: "saved")

    /// What each file's next save has to do first, by path.
    private enum Guard: Sendable {
        /// Nothing: save over it.
        case clear
        /// Copy aside what was read (or the file itself, when it couldn't be read at all) first.
        case copyFirst(Data?)
        /// The copy failed: don't save it again this run.
        case blocked
    }

    private static let guards = Mutex<[String: Guard]>([:])

    /// Where the rolling backups are written, one after another.
    private static let backups = DispatchQueue(label: "com.digitaln.sidetabs.saved-backups", qos: .utility)

    /// Waits until every backup asked for so far is written. For the checks.
    static func waitForBackups() {
        backups.sync {}
    }

    private static func guardKey(_ url: URL) -> String {
        url.standardizedFileURL.path(percentEncoded: false)
    }

    /// Reads the file at `url` as `T`, whose decoder should read leniently and note what it drops in the decoder's
    /// `savedFileReport`. Nil when there's no file, or it can't be read at all. Logs what was read, by key names
    /// and counts, and arms the guard on the file's next save when anything was lost. `rollingBackup`: after a read
    /// that dropped nothing, the file is also copied to `<name>.bak`, over the last one, on a utility queue.
    static func load<T: Decodable>(_ type: T.Type, from url: URL, rollingBackup: Bool = false) -> (value: T?, report: SavedFileReport) {
        let file = url.lastPathComponent
        let report = SavedFileReport()
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            report.outcome = .noFile
            setGuard(.clear, for: url)
            log.notice("\(file, privacy: .public): no file yet")
            return (nil, report)
        } catch {
            report.outcome = .unreadable
            setGuard(.copyFirst(nil), for: url)
            let code = (error as NSError).code
            log.error("\(file, privacy: .public) is there but can't be read (error \(code)); it's copied aside before it's saved over")
            return (nil, report)
        }
        let decoder = JSONDecoder()
        decoder.userInfo[SavedFileReport.userInfoKey] = report
        // Every key is read leniently, so this fails only for a file that isn't JSON, or isn't a JSON object.
        guard let value = try? decoder.decode(T.self, from: data) else {
            report.outcome = .unreadable
            setGuard(.copyFirst(data), for: url)
            log.error("\(file, privacy: .public) can't be read: it isn't a JSON object (\(data.count) bytes); it's copied aside before it's saved over")
            return (nil, report)
        }
        if report.lostAnything {
            setGuard(.copyFirst(data), for: url)
            log.error("\(file, privacy: .public) read: \(report.summary, privacy: .public); it's copied aside before it's saved over")
        } else {
            setGuard(.clear, for: url)
            log.notice("\(file, privacy: .public) read: \(report.summary, privacy: .public)")
            if rollingBackup {
                // From the bytes already read, off the thread that's launching. Nothing else writes the .bak.
                let backup = backupURL(of: url)
                backups.async {
                    do {
                        try data.write(to: backup, options: .atomic)
                    } catch {
                        log.error("\(file, privacy: .public) couldn't be backed up (error \((error as NSError).code))")
                    }
                }
            }
        }
        return (value, report)
    }

    /// Writes `data` over the file at `url`, atomically. First, if its read lost anything this run, copies what was
    /// read aside; if that fails, writes nothing, now or for the rest of the run. Returns whether it wrote.
    @discardableResult
    static func write(_ data: Data, to url: URL) throws -> Bool {
        let file = url.lastPathComponent
        let mayWrite = guards.withLock { guards -> Bool in
            let key = guardKey(url)
            switch guards[key] {
            case nil, .clear?:
                return true
            case .blocked?:
                return false
            case .copyFirst(let original)?:
                do {
                    let aside = try copyAside(original, of: url, at: Date())
                    guards[key] = .clear
                    log.notice("\(file, privacy: .public) copied aside as \(aside.lastPathComponent, privacy: .public) before it's saved over")
                    return true
                } catch {
                    guards[key] = .blocked
                    log.error("\(file, privacy: .public) couldn't be copied aside (error \((error as NSError).code)), so it isn't saved until Side Tabs restarts")
                    return false
                }
            }
        }
        guard mayWrite else { return false }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return true
    }

    /// `state.json.bak` beside `state.json`.
    static func backupURL(of url: URL) -> URL {
        url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".bak")
    }

    /// The name a file is copied aside as: `state unreadable 2026-11-29 at 14.05.09.json` for state.json. The date
    /// as the Arc import's backup has it (`ArcImport.backupName`).
    static func asideName(for url: URL, at date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "\(stem(of: url)) unreadable \(format.string(from: date)).json"
    }

    private static func stem(of url: URL) -> String {
        let name = url.lastPathComponent
        return name.hasSuffix(".json") ? String(name.dropLast(5)) : name
    }

    private static func setGuard(_ new: Guard, for url: URL) {
        guards.withLock { guards in
            // Once a copy has failed, the file stays unsaved for the rest of the run, whatever a later read finds.
            if case .blocked? = guards[guardKey(url)] { return }
            guards[guardKey(url)] = new
        }
    }

    /// Writes `original` (or copies the file, when it couldn't be read) next to the file, never over another file:
    /// " 2", " 3"… go before ".json" if the name is taken.
    private static func copyAside(_ original: Data?, of url: URL, at date: Date) throws -> URL {
        let files = FileManager.default
        let folder = url.deletingLastPathComponent()
        let name = asideName(for: url, at: date)
        let stem = String(name.dropLast(5))
        var target = folder.appending(path: name)
        var number = 2
        while files.fileExists(atPath: target.path(percentEncoded: false)) {
            target = folder.appending(path: "\(stem) \(number).json")
            number += 1
        }
        if let original {
            try original.write(to: target, options: .withoutOverwriting)
        } else {
            try files.copyItem(at: url, to: target)
        }
        return target
    }
}
