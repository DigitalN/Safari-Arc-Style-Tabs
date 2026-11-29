import Foundation

// Speakers for the tabs of pinned items, favorites and collapsed folders (#89). Since #25 those tabs aren't listed
// under Tabs, so without these a tab playing sound would show nowhere in the sidebar. The rules are kept here, apart
// from SwiftUI, so Tests/StoreChecks can check them.

/// What a speaker shows for some tabs, and what a click on it does. For one tab it's the tab row's speaker: it
/// shows while the tab plays sound or is muted, muted if the tab is, and a click toggles that. For a collapsed
/// folder's tabs, at any depth, it shows while any of them plays sound or is muted, muted only once all of those are
/// muted; a click mutes every one that's playing, or unmutes them all when they're all muted.
nonisolated struct TabAudio: Equatable {
    /// Tabs playing sound that can be heard: audible and not muted. A muted tab can be audible too (Safari's
    /// `audible` says the page makes sound, heard or not), and counts as muted.
    let playing: [Int]
    /// Muted tabs, whether they make sound or not.
    let muted: [Int]
    /// Tabs that aren't muted, whether they make sound or not.
    let unmuted: [Int]

    init(_ tabs: [BrowserTab]) {
        playing = tabs.filter { $0.audible && !$0.muted }.map(\.id)
        muted = tabs.filter(\.muted).map(\.id)
        unmuted = tabs.filter { !$0.muted }.map(\.id)
    }

    /// Whether a speaker shows.
    var shows: Bool { !playing.isEmpty || !muted.isEmpty }

    /// Whether it shows muted: there's sound or a mute, and nothing can be heard.
    var isMuted: Bool { playing.isEmpty && !muted.isEmpty }

    /// A tab row's symbols (TabRow).
    var symbol: String { isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill" }

    /// The tooltip, and the name VoiceOver reads: for one tab or several, by how many a click changes.
    var help: String {
        if (click?.tabIds.count ?? 1) == 1 {
            return isMuted ? "Unmute Tab" : "Mute Tab"
        }
        return isMuted ? "Unmute Tabs" : "Mute Tabs"
    }

    /// What a click does: which tabs change, and whether they end up muted. Nothing when no speaker shows.
    var click: (tabIds: [Int], mute: Bool)? {
        if !playing.isEmpty {
            return (playing, true)
        }
        if !muted.isEmpty {
            return (muted, false)
        }
        return nil
    }

    /// What Mute Tabs or Unmute Tabs in a folder's menu does, open or closed, for every tab inside it that's open,
    /// silent or not, so a tab can be muted before it plays: mutes each one that isn't muted, or unmutes them all when
    /// they're all muted. Nothing, and no item in the menu, while none is open.
    var menuClick: (tabIds: [Int], mute: Bool)? {
        if !unmuted.isEmpty {
            return (unmuted, true)
        }
        if !muted.isEmpty {
            return (muted, false)
        }
        return nil
    }

    /// The menu item's name: "Tabs" for any number, like Close Tabs beside it.
    var menuTitle: String? {
        menuClick.map { $0.mute ? "Mute Tabs" : "Unmute Tabs" }
    }
}

extension TabStore {
    /// The speaker for a favorite's or pinned item's tab in the window a page of the sidebar shows, or nil while it
    /// has none there.
    func audio(of bookmark: Bookmark, inPage page: SidebarPageWindow?) -> TabAudio? {
        openTab(for: bookmark, inPage: page).map { TabAudio([$0]) }
    }

    /// A click on a pinned row's or favorite's speaker, or Mute Tab and Unmute Tab in its menu: mutes or unmutes its
    /// tab in the window the sidebar shows, at once (`setMuted`). Says whether it has a tab open there.
    @discardableResult
    func toggleBookmarkTabMute(_ id: UUID) -> Bool {
        guard let selection = shownWindow,
              let bookmark = bookmarkLists.bookmark(id),
              let tab = openTab(for: bookmark) else { return false }
        // What its speaker's click does, and from the menu also for a tab that's silent: it stays muted when it plays.
        setMuted(!tab.muted, tab: tab, instance: selection.instance)
        return true
    }

    /// A click on a collapsed folder's speaker: mutes every tab inside it, at any depth, that's playing in the window
    /// the sidebar shows, or unmutes them all when they're all muted. Each shows at once (`setMuted`).
    @discardableResult
    func toggleMute(inFolder id: UUID) -> Bool {
        setMuted(inFolder: id) { $0.click }
    }

    /// Mute Tabs or Unmute Tabs in a folder's menu (`TabAudio.menuClick`): mutes every tab inside it, at any depth,
    /// that's open in the window the sidebar shows and isn't muted, playing or not, or unmutes them all when they're
    /// all muted. Each shows at once (`setMuted`).
    @discardableResult
    func toggleMuteFromMenu(inFolder id: UUID) -> Bool {
        setMuted(inFolder: id) { $0.menuClick }
    }

    private func setMuted(inFolder id: UUID, by rule: (TabAudio) -> (tabIds: [Int], mute: Bool)?) -> Bool {
        guard let selection = shownWindow, let folder = folder(id) else { return false }
        let tabs = folder.children.flattenedBookmarks.compactMap(openTab(for:))
        guard let click = rule(TabAudio(tabs)) else { return false }
        let changing = Set(click.tabIds)
        for tab in tabs where changing.contains(tab.id) {
            setMuted(click.mute, tab: tab, instance: selection.instance)
        }
        return true
    }

    /// Reload Tab in a pinned row's or favorite's menu: reloads its tab in the window the sidebar shows.
    func reloadBookmarkTab(_ id: UUID) {
        guard let selection = shownWindow,
              let bookmark = bookmarkLists.bookmark(id),
              let tab = openTab(for: bookmark) else { return }
        reload(tab, instance: selection.instance)
    }
}
