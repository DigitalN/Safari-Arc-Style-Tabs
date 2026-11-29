import Foundation

// Safari's profiles as Side Tabs knows them, and what it keeps of them in profiles.json (#33).
// Kept apart from Accessibility and AppKit so the checks can run them (Tests/ProfileChecks).
//
// Safari tells three things about profiles, each in its own place (#28):
// - File → New Window lists every profile, in Safari's order, by name and whether it's the default.
// - Each window's toolbar has a button that names the window's profile and its SF Symbol.
// - Each profile's copy of the extension sends the profile's UUID (`ProfileKey`).
// Names aren't unique, so a profile is told apart by position, the default flag, its symbol and,
// once known, its key.

/// One Safari profile.
nonisolated struct SafariProfile: Codable, Hashable, Identifiable, Sendable {
    /// Side Tabs' own id for the profile, kept across menu reads and restarts. Safari has no id it
    /// shows before the extension's copy has reported (and none for a profile where it's off).
    var id: UUID
    /// The name as Safari's identifiers carry it. Not unique.
    var name: String
    var isDefault: Bool
    /// The profile's SF Symbol, from a window's toolbar. Nil until a window of it has been seen.
    var symbol: String?
    /// The profile's extension copy, once one has been matched to a window of the profile. Always
    /// `.defaultProfile` for the default profile, whose copy sends no UUID.
    var key: ProfileKey?

    init(id: UUID = UUID(), name: String, isDefault: Bool, symbol: String? = nil, key: ProfileKey? = nil) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
        self.symbol = symbol
        self.key = isDefault ? .defaultProfile : key
    }

    /// What the button shows while the symbol isn't known: the name's first letter.
    var initial: String {
        name.first.map { String($0).uppercased() } ?? "?"
    }
}

/// One item of File → New Window.
nonisolated struct MenuProfile: Equatable, Sendable {
    var name: String
    var isDefault: Bool
    /// The item has ⌘N, which Safari gives the front window's profile. Only a hint: a recorded
    /// menu (#28) had it on a profile other than the one its window was said to be in front for.
    var hasNewWindowShortcut = false
}

/// What a window's toolbar says about its profile.
nonisolated enum ToolbarProfile: Equatable, Sendable {
    /// `TabGroupPickerButton?Profile=<name>&Icon=<symbol>`.
    case profile(name: String, symbol: String?)
    /// The toolbar has no profile button: a private window (or a toolbar customized without it).
    case noProfileButton
    /// The toolbar couldn't be read (Safari didn't answer, or the window isn't ready yet).
    case unknown
}

// MARK: - Identifiers

nonisolated enum ProfileIdentifiers {
    static let newWindowSubmenuItem = "NewWindowSubmenuItem"
    static let newWindowSubmenu = "NewWindowSubmenu"
    static let fileMenu = "SafariFileMenu"
    static let applicationMenu = "ApplicationMenu"
    static let manageProfilesItem = "ManageProfilesMenuItem"
    static let profileButtonPrefix = "TabGroupPickerButton"
    static let browserWindowPrefix = "SafariWindow"
    static let profilesPane = "SafariProfilesPreferencesView"

    /// `New<name>Window?isDefaultProfile=true|false` → the name and the flag. Nil for anything else.
    /// The name is everything between "New" and the last "Window?isDefaultProfile=", so a name with
    /// "Window", "?", "&" or "=" in it still parses.
    static func menuItem(_ identifier: String?) -> (name: String, isDefault: Bool)? {
        guard let identifier, identifier.hasPrefix("New") else { return nil }
        let marker = "Window?isDefaultProfile="
        guard let range = identifier.range(of: marker, options: .backwards) else { return nil }
        let flag = identifier[range.upperBound...]
        guard flag == "true" || flag == "false" else { return nil }
        let name = identifier[identifier.index(identifier.startIndex, offsetBy: 3)..<range.lowerBound]
        return (decoded(String(name)), flag == "true")
    }

    /// `TabGroupPickerButton?Profile=<name>&Icon=<symbol>` → the name and symbol. The name runs to
    /// the last "&Icon=", since symbol names never contain "&" and a profile name might.
    /// `TabGroupPickerButton?Profile` with no value (what Safari 26 showed in #20's recording)
    /// gives nil: the button is there but names no profile.
    static func toolbarButton(_ identifier: String?) -> (name: String, symbol: String?)? {
        guard let identifier, identifier.hasPrefix(profileButtonPrefix),
              let query = identifier.range(of: "?Profile=") else { return nil }
        let rest = identifier[query.upperBound...]
        if let icon = rest.range(of: "&Icon=", options: .backwards) {
            let symbol = String(rest[icon.upperBound...])
            return (decoded(String(rest[..<icon.lowerBound])), symbol.isEmpty ? nil : decoded(symbol))
        }
        return (decoded(String(rest)), nil)
    }

    static func isProfileButton(_ identifier: String?) -> Bool {
        identifier?.hasPrefix(profileButtonPrefix) == true
    }

    /// Browser windows have `SafariWindow?IsSecure=…&UUID=…`; Settings has `_NS:…`.
    static func isBrowserWindow(_ identifier: String?) -> Bool {
        identifier?.hasPrefix(browserWindowPrefix) == true
    }

    /// The UUID in a browser window's identifier, `SafariWindow?IsSecure=…&UUID=<uuid>`, which may
    /// survive a relaunch (#42). Nil for any other identifier, or an empty UUID. `IsSecure` isn't
    /// whether the window is private: recorded private windows say false.
    static func windowUUID(_ identifier: String?) -> String? {
        guard let identifier, isBrowserWindow(identifier), let query = identifier.firstIndex(of: "?") else { return nil }
        for pair in identifier[identifier.index(after: query)...].split(separator: "&") where pair.hasPrefix("UUID=") {
            let uuid = pair.dropFirst("UUID=".count)
            return uuid.isEmpty ? nil : String(uuid)
        }
        return nil
    }

    /// Nobody has checked yet how Safari writes a name with spaces or symbols into these
    /// identifiers (#28). If it percent-encodes them, decode; otherwise leave the name as it is.
    static func decoded(_ text: String) -> String {
        guard text.contains("%") else { return text }
        return text.removingPercentEncoding ?? text
    }

    /// Whether a name from one identifier is the same as one from another. Equal, or equal without
    /// whitespace, in case one of the two leaves the spaces out.
    static func sameName(_ a: String, _ b: String) -> Bool {
        a == b || a.filter { !$0.isWhitespace } == b.filter { !$0.isWhitespace }
    }

    /// The items of File → New Window, in order, with what they say. Items that aren't a profile's
    /// (none are known) are skipped.
    static func menuProfiles(_ items: [(identifier: String?, commandCharacter: String?, commandModifiers: Int?)]) -> [MenuProfile] {
        items.compactMap { item in
            guard let parsed = menuItem(item.identifier) else { return nil }
            let shortcut = item.commandCharacter?.uppercased() == "N" && (item.commandModifiers ?? 0) == 0
            return MenuProfile(name: parsed.name, isDefault: parsed.isDefault, hasNewWindowShortcut: shortcut)
        }
    }
}

// MARK: - The list of profiles

nonisolated enum ProfileList {
    /// The profiles File → New Window lists, in its order, carrying over what was known about each
    /// one: its id, symbol and key. The menu decides which profiles exist. Matched in this order:
    ///
    /// 1. The default profile is the default profile.
    /// 2. The same name at the same position.
    /// 3. The same name elsewhere: a profile before it was deleted, or the order changed. Profiles
    ///    sharing a name keep their order among themselves.
    /// 4. A different name at the same position, when the menu has as many profiles as before: a
    ///    rename. It keeps its symbol (shown until a window of it says otherwise) but not its key,
    ///    which is learned again, so a guess can't make another profile's copy count as its own.
    ///
    /// The rest are new profiles. Remembered ones left over were deleted.
    static func reconcile(remembered: [SafariProfile], menu: [MenuProfile]) -> [SafariProfile] {
        var result: [SafariProfile?] = Array(repeating: nil, count: menu.count)
        var used = Set<Int>()

        func take(_ menuIndex: Int, _ rememberedIndex: Int, keepKey: Bool = true) {
            var profile = remembered[rememberedIndex]
            // A single-profile menu names no profile; the default keeps the name it had.
            if !menu[menuIndex].name.isEmpty || profile.name.isEmpty {
                profile.name = menu[menuIndex].name
            }
            profile.isDefault = menu[menuIndex].isDefault
            if profile.isDefault {
                profile.key = .defaultProfile
            } else if !keepKey || profile.key == .defaultProfile {
                profile.key = nil
            }
            result[menuIndex] = profile
            used.insert(rememberedIndex)
        }

        // 1. The default.
        if let menuIndex = menu.firstIndex(where: \.isDefault),
           let rememberedIndex = remembered.firstIndex(where: \.isDefault) {
            take(menuIndex, rememberedIndex)
        }
        // 2. Same name, same position.
        for index in menu.indices where result[index] == nil && !menu[index].isDefault {
            guard remembered.indices.contains(index), !used.contains(index), !remembered[index].isDefault,
                  ProfileIdentifiers.sameName(remembered[index].name, menu[index].name) else { continue }
            take(index, index)
        }
        // 3. Same name elsewhere, in order.
        for index in menu.indices where result[index] == nil && !menu[index].isDefault {
            guard let rememberedIndex = remembered.indices.first(where: {
                !used.contains($0) && !remembered[$0].isDefault && ProfileIdentifiers.sameName(remembered[$0].name, menu[index].name)
            }) else { continue }
            take(index, rememberedIndex)
        }
        // 4. Renamed in place.
        if menu.count == remembered.count {
            for index in menu.indices where result[index] == nil && !menu[index].isDefault {
                guard !used.contains(index), !remembered[index].isDefault else { continue }
                take(index, index, keepKey: false)
            }
        }
        return menu.indices.map { index in
            result[index] ?? SafariProfile(name: menu[index].name, isDefault: menu[index].isDefault)
        }
    }

    /// Gives `key` to the profile with `id`, and takes it from any other profile that had it (it
    /// was a guess that turned out wrong). The default profile's key never moves.
    static func assign(_ key: ProfileKey, to id: UUID, in profiles: inout [SafariProfile]) -> Bool {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return false }
        guard profiles[index].isDefault == key.isDefault, profiles[index].key != key else { return false }
        for other in profiles.indices where other != index && profiles[other].key == key {
            profiles[other].key = nil
        }
        profiles[index].key = key
        return true
    }
}

// MARK: - Checking a read against what else is known (#40)

/// What else says which profiles exist, to check a read of the menu against.
nonisolated struct ProfileEvidence: Equatable, Sendable {
    /// What the open windows' toolbars say.
    var toolbars: [ToolbarProfile] = []
    /// The profiles of the extension copies sending heartbeats.
    var liveKeys: Set<ProfileKey> = []
    /// The profiles of the live copies that list a window that isn't private: a deleted profile's windows close with
    /// it, so its copy lists none (#46).
    var keysListingWindows: Set<ProfileKey> = []
}

/// The list after a read of the menu, and how the read compared with the evidence.
nonisolated struct ProfileListUpdate: Equatable {
    var profiles: [SafariProfile]
    /// When each profile the read lacked, and nothing else showed, was first missed.
    var missingSince: [UUID: Date] = [:]
    /// The read lacked them, but an open window shows them: kept.
    var keptForWindows: [UUID] = []
    /// The read lacked them, but their extension copy is live: kept.
    var keptForCopies: [UUID] = []
    /// Open windows show them, and neither the read nor the list had them: added.
    var addedFromWindows: [UUID] = []
    /// The read lacked them and nothing else shows them: kept until a second read agrees.
    var awaitingSecondRead: [UUID] = []
    /// Gone: two reads agree, and nothing else shows them. Also the ones in `merged`.
    var removed: [UUID] = []
    /// Second buttons for a profile the read lists (#46), whose copy and symbol went to it.
    var merged: [UUID] = []

    /// The read agrees with everything else known; otherwise it's read again.
    var agrees: Bool {
        keptForWindows.isEmpty && keptForCopies.isEmpty && addedFromWindows.isEmpty && awaitingSecondRead.isEmpty
    }
}

extension ProfileList {
    /// How long after the first read that lacked a profile a second one has to be, to agree it's gone.
    static let secondReadAfter: TimeInterval = 0.8

    /// The list after a read of the menu (`menu`), checked against open windows and live extension
    /// copies. The bar never loses a profile because of one read:
    ///
    /// - A profile the read has, or a new one it lists, is taken as the menu says (`reconcile`).
    /// - The menu decides names (#46). A name the read lists never gets a profile added from windows, whatever
    ///   symbol they show: a profile's icon changes in Safari's Settings, and windows opened before may still
    ///   show the old one. Nor does a window keep a profile of that name the read lacks: its live copy does, or
    ///   else it goes when two reads agree.
    /// - Only for a name the read doesn't list (a short read, #40), open windows count: a profile the list has
    ///   by that name, which the read lacks, is kept in its place with its symbol and key; and a name, or more
    ///   symbols of it than the list has profiles by it, are added at the end from what the toolbars say. That
    ///   repairs a profiles.json left with too few profiles.
    /// - A profile a live copy shows is kept too, unless it's a second button for a profile the read lists
    ///   (#46, made by an earlier version when a profile's icon changed): when the read lists its name with one
    ///   profile whose copy isn't known, and lacks no profile of another name, that profile is the same one. The
    ///   duplicate's copy and symbol go to it, and the duplicate goes. Only while that copy is live, and lists a
    ///   window that isn't private or an open window of the name shows the duplicate's symbol: a deleted profile of
    ///   the same name, whose windows closed with it, goes after two reads as usual, and its copy and icon go
    ///   nowhere.
    /// - A profile the read lacks that nothing else shows goes only when a read at least
    ///   `secondReadAfter` after the first that lacked it agrees (`missingSince`), and `mayDrop` (not
    ///   while Safari or Side Tabs is starting). Until then it's kept.
    static func update(_ remembered: [SafariProfile], read menu: [MenuProfile], evidence: ProfileEvidence,
                       missingSince: [UUID: Date], now: Date, mayDrop: Bool) -> ProfileListUpdate {
        var profiles = reconcile(remembered: remembered, menu: menu)
        var update = ProfileListUpdate(profiles: [])
        let readIDs = Set(profiles.map(\.id))

        func listed(_ name: String) -> Bool {
            menu.contains { !$0.name.isEmpty && ProfileIdentifiers.sameName($0.name, name) }
        }
        // What the windows show, by name: each name once, with the symbols seen for it.
        var shown: [(name: String, symbols: [String])] = []
        for toolbar in evidence.toolbars {
            guard case .profile(let name, let symbol) = toolbar, !name.isEmpty else { continue }
            if let index = shown.firstIndex(where: { ProfileIdentifiers.sameName($0.name, name) }) {
                if let symbol, !shown[index].symbols.contains(symbol) { shown[index].symbols.append(symbol) }
            } else {
                shown.append((name, symbol.map { [$0] } ?? []))
            }
        }
        var windowsShow = Set<UUID>()
        var unknown: [(name: String, symbol: String?)] = []
        for group in shown where !listed(group.name) {
            let kept = remembered.filter { !readIDs.contains($0.id) && ProfileIdentifiers.sameName($0.name, group.name) }
            kept.forEach { windowsShow.insert($0.id) }
            // The default keeps its name through a read that names no profile, so it counts too.
            let have = profiles.filter { ProfileIdentifiers.sameName($0.name, group.name) } + kept
            if have.isEmpty, group.symbols.isEmpty {
                unknown.append((group.name, nil))
                continue
            }
            // Symbols no profile of the name has, past as many profiles as the list has by it.
            let unexplained = group.symbols.filter { symbol in !have.contains { $0.symbol == symbol } }
            for symbol in unexplained.prefix(max(0, group.symbols.count - have.count)) {
                unknown.append((group.name, symbol))
            }
        }

        for (index, profile) in remembered.enumerated() where !readIDs.contains(profile.id) {
            // The read lacks a profile of another name too: it may be short (#40), and this a real profile.
            let lacksOthers = remembered.contains { !readIDs.contains($0.id) && !ProfileIdentifiers.sameName($0.name, profile.name) }
            let keep: Bool
            // The read's own profiles of the name, whose copy isn't known.
            let sameNamed = profiles.indices.filter {
                readIDs.contains(profiles[$0].id) && !profiles[$0].isDefault && profiles[$0].key == nil
                    && ProfileIdentifiers.sameName(profiles[$0].name, profile.name)
            }
            if windowsShow.contains(profile.id) {
                update.keptForWindows.append(profile.id)
                keep = true
            } else if let key = profile.key, evidence.liveKeys.contains(key), !profile.isDefault, listed(profile.name), !lacksOthers,
                      sameNamed.count == 1,
                      evidence.keysListingWindows.contains(key) || profile.symbol.map({ symbol in
                          shown.contains { ProfileIdentifiers.sameName($0.name, profile.name) && $0.symbols.contains(symbol) }
                      }) == true {
                // A second button for the listed profile (#46): it takes over the duplicate's copy and symbol.
                profiles[sameNamed[0]].key = key
                if let symbol = profile.symbol { profiles[sameNamed[0]].symbol = symbol }
                update.merged.append(profile.id)
                update.removed.append(profile.id)
                keep = false
            } else if let key = profile.key, evidence.liveKeys.contains(key) {
                update.keptForCopies.append(profile.id)
                keep = true
            } else if mayDrop, let since = missingSince[profile.id], now.timeIntervalSince(since) >= secondReadAfter {
                update.removed.append(profile.id)
                keep = false
            } else {
                update.awaitingSecondRead.append(profile.id)
                update.missingSince[profile.id] = missingSince[profile.id] ?? now
                keep = true
            }
            guard keep else { continue }
            // Back in its place: after the nearest profile before it that's still listed.
            let previous = remembered[..<index].last { candidate in profiles.contains { $0.id == candidate.id } }
            let at = previous.flatMap { candidate in profiles.firstIndex { $0.id == candidate.id } }.map { $0 + 1 } ?? 0
            profiles.insert(profile, at: at)
        }
        for found in unknown {
            let profile = SafariProfile(name: found.name, isDefault: false, symbol: found.symbol)
            update.addedFromWindows.append(profile.id)
            profiles.append(profile)
        }
        update.profiles = profiles
        return update
    }
}

// MARK: - profiles.json

extension ProfileOrder.Place {
    /// Read field by field (#59): a place needs its profile's id, but a `key` this build can't read is nil, noted in
    /// the read's report, so the place keeps its profile where the user put it.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PlaceKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        key = container.lenient(ProfileKey.self, forKey: .key, report: decoder.savedFileReport)
    }

    private enum PlaceKeys: String, CodingKey {
        case id, key
    }
}

/// What Side Tabs remembers about Safari's profiles, beside state.json, so the bottom bar is right
/// at launch, and icons show for profiles with no windows open.
nonisolated struct ProfilesFile: Codable, Equatable {
    /// In Safari's order.
    var profiles: [SafariProfile]
    /// The order the user put the profiles in (#88, ProfileOrder). Nil until the user moves a profile (saved as
    /// null), and optional so a version without it still reads the file. Read place by place (#59): a place that
    /// can't be read is left out, and `ProfileOrder.merged` puts its profile back. An order that isn't a list, or
    /// whose every place can't be read, is dropped, and the profiles show in Safari's order, rather than losing the file.
    var order: [ProfileOrder.Place]?

    private enum CodingKeys: String, CodingKey {
        case profiles, order
    }

    init(profiles: [SafariProfile], order: [ProfileOrder.Place]? = nil) {
        self.profiles = profiles
        self.order = order
    }

    /// Profile by profile and place by place (#59): one this build can't read is left out, and the others keep their
    /// places in the order. What's left out is noted in the read's report (`SavedFile`).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let report = decoder.savedFileReport
        profiles = container.lenientList(SafariProfile.self, forKey: .profiles, report: report) ?? []
        order = container.lenient(LenientList<ProfileOrder.Place>.self, forKey: .order, report: report).flatMap { read in
            read.elements.isEmpty && read.dropped > 0 ? nil : read.elements
        }
        report?.noteCount("profiles", profiles.count)
        report?.noteCount("order", order?.count ?? 0)
    }

    /// Every key, every time (#59): an order not chosen yet is null rather than left out.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(profiles, forKey: .profiles)
        try container.encode(order, forKey: .order)
    }

    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appending(path: "Side Tabs", directoryHint: .isDirectory).appending(path: "profiles.json")
    }

    /// The saved profiles, or none if there's no file or it can't be read.
    static func load(from url: URL) -> [SafariProfile] {
        read(from: url).profiles
    }

    /// The whole file, read leniently, or an empty one if there's no file or it can't be read. A file read with
    /// anything left out, or not at all, is copied aside before the first save over it (`SavedFile`).
    static func read(from url: URL) -> ProfilesFile {
        SavedFile.load(ProfilesFile.self, from: url).value ?? ProfilesFile(profiles: [])
    }

    static func save(_ profiles: [SafariProfile], order: [ProfileOrder.Place]? = nil, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try SavedFile.write(encoder.encode(ProfilesFile(profiles: profiles, order: order)), to: url)
    }
}
