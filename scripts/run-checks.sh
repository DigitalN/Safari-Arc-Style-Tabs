#!/bin/bash
# Runs the logic checks that don't need Safari: the extension's scheduling and message
# ordering (node), and the Swift logic compiled together with small test programs.
# Nothing here touches the installed app, Safari, or your Side Tabs data.
#
#   scripts/run-checks.sh

set -euo pipefail
cd "$(dirname "$0")/.."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "== background.js"
node --check WebExtension/background.js
node Tests/ExtensionChecks/background-checks.js

echo "== content.js"
node --check WebExtension/content.js
node Tests/ExtensionChecks/content-checks.js

# The store checks give each TabStore a state file in a temporary folder, so nothing here
# reads or writes the real one in ~/Library/Application Support/Side Tabs.
echo "== TabStore"
swiftc -o "$WORK/store-checks" \
    Tests/StoreChecks/main.swift SideTabs/TabStore.swift SideTabs/Models.swift SideTabs/TabBarMatcher.swift \
    SideTabs/BookmarkTabs.swift Shared/Bridge.swift SideTabs/TabCleanup.swift SideTabs/FavoritesReveal.swift \
    SideTabs/BookmarkLists.swift SideTabs/PinnedTree.swift SideTabs/ProfileKey.swift SideTabs/SwitchPreviewRules.swift SideTabs/CopySilence.swift \
    SideTabs/ExtensionCopyCheck.swift SideTabs/TabAudio.swift SideTabs/FoldersOnSafariLaunch.swift SideTabs/SavedFile.swift
"$WORK/store-checks"

# Sync (docs/adr/0001-sync-through-a-folder.md): combining the Profile's lists of several Macs with made-up files from
# "other Macs": offline edits on two Macs, a deletion against an edit, moves into and out of folders, a profile matched by
# name, one this Mac doesn't have, the combine when first joining a folder that has lists, open or closed staying on each
# Mac, unreadable files, moving the folder, and when this Mac asks where its file went. Every folder is a temporary one:
# nothing here reads or writes Documents, the real Side Tabs folder, or Application Support.
echo "== sync"
swiftc -o "$WORK/sync-checks" \
    Tests/SyncChecks/main.swift SideTabs/SyncLists.swift SideTabs/SyncFolder.swift SideTabs/Sync.swift \
    SideTabs/TabStore.swift SideTabs/Models.swift SideTabs/TabBarMatcher.swift \
    SideTabs/BookmarkTabs.swift Shared/Bridge.swift SideTabs/TabCleanup.swift SideTabs/FavoritesReveal.swift \
    SideTabs/BookmarkLists.swift SideTabs/PinnedTree.swift SideTabs/ProfileKey.swift SideTabs/SwitchPreviewRules.swift SideTabs/CopySilence.swift \
    SideTabs/ExtensionCopyCheck.swift SideTabs/TabAudio.swift SideTabs/FoldersOnSafariLaunch.swift SideTabs/SavedFile.swift
"$WORK/sync-checks"
# Paths carry the user's name and file names the Mac's, so neither goes into the log from Sync.
if grep -nE '(\blog\.(notice|info|error|debug|warning|fault))\(.*\\\([^)]*\b(folder|path|url|URL|name|macName|fileName|own)\b' \
    SideTabs/Sync.swift SideTabs/SyncFolder.swift SideTabs/SyncLists.swift; then
    echo "FAIL: a Sync log line carries a path or a file's name; log counts and states only"
    exit 1
fi
echo "no paths or file names in Sync's log"

# Which tabs cleanup closes, the clocks it keeps, its list of closed tabs and reopening them (#27).
# Like the store checks, every store here keeps its state in a temporary folder.
echo "== tab cleanup"
swiftc -o "$WORK/cleanup-checks" \
    Tests/TabCleanupChecks/main.swift SideTabs/TabCleanup.swift SideTabs/TabStore.swift SideTabs/Models.swift \
    SideTabs/TabBarMatcher.swift SideTabs/AppSettings.swift SideTabs/KeyShortcut.swift SideTabs/BookmarkTabs.swift Shared/Bridge.swift \
    SideTabs/BookmarkLists.swift SideTabs/PinnedTree.swift SideTabs/ProfileKey.swift SideTabs/SwitchPreviewRules.swift SideTabs/CopySilence.swift \
    SideTabs/ExtensionCopyCheck.swift SideTabs/SavedFile.swift
"$WORK/cleanup-checks"

# The import from Arc (#87): reading Arc's sidebar file (folders at any depth, split views, what's skipped, files it
# doesn't recognise, a missing reference, a loop, a file caught mid-save), where each space and its Favorites land and
# how fast, the window's rules (which profiles can be picked, when Import is on, the windows for new profiles, Stop
# Waiting), which windows "Minimize other profiles' windows" leaves alone meanwhile, the backup of state.json, and the
# save. Every Arc file is made up (Tests/ArcImportChecks/files), and every store keeps its state in a temporary folder.
echo "== import from Arc"
swiftc -o "$WORK/arc-import-checks" \
    Tests/ArcImportChecks/main.swift SideTabs/ArcSidebar.swift SideTabs/ArcImport.swift SideTabs/ArcImportFlow.swift \
    SideTabs/NewWindowExemption.swift SideTabs/TabStore.swift \
    SideTabs/Models.swift SideTabs/TabBarMatcher.swift SideTabs/BookmarkTabs.swift Shared/Bridge.swift SideTabs/TabCleanup.swift \
    SideTabs/FavoritesReveal.swift SideTabs/BookmarkLists.swift SideTabs/PinnedTree.swift SideTabs/ProfileKey.swift \
    SideTabs/SwitchPreviewRules.swift SideTabs/CopySilence.swift SideTabs/ExtensionCopyCheck.swift SideTabs/SavedFile.swift
"$WORK/arc-import-checks"
# The import's File → New Window (#87 review) only presses the item: waiting for the window on ProfileReader's queue
# would hold up a profile switch asked for meanwhile.
if awk '/func openNewWindow\(/,/^    }$/' SideTabs/ProfileSwitcher.swift | grep -nE 'usleep|newWindowWait|openWindow\(|while '; then
    echo "FAIL: ProfileSwitcher.openNewWindow waits for the window on the reader's queue"
    exit 1
fi
echo "the import's new windows don't hold up switches"

echo "== click actions"
swiftc -o "$WORK/click-checks" \
    Tests/ClickActionsChecks/main.swift SideTabs/ClickActions.swift SideTabs/AccessibilityQuery.swift Shared/Bridge.swift
"$WORK/click-checks"

echo "== tab bar matcher"
swiftc -o "$WORK/matcher-checks" Tests/TabBarMatcherChecks/main.swift SideTabs/TabBarMatcher.swift
"$WORK/matcher-checks"

echo "== tab bar finder"
swiftc -o "$WORK/finder-checks" \
    Tests/TabBarFinderChecks/main.swift SideTabs/TabBarFinder.swift SideTabs/TabBarMatcher.swift
"$WORK/finder-checks"

# Which of Safari's windows the sidebar docks to: browser windows only, never Settings and the like
# (#32). Uses the recorded trees in Tests/TabBarFinderChecks/trees.
echo "== browser windows"
swiftc -o "$WORK/browser-window-checks" Tests/BrowserWindowChecks/main.swift SideTabs/BrowserWindowRule.swift
"$WORK/browser-window-checks"

echo "== row hit testing"
swiftc -o "$WORK/row-hit-checks" Tests/RowHitChecks/main.swift SideTabs/RowHitTesting.swift SideTabs/Models.swift
"$WORK/row-hit-checks"

# When a tab's loading spinner shows: its first 10 s of loading, kept across rows made again, and fresh when it
# loads again (#83).
echo "== loading spinners"
swiftc -o "$WORK/tab-loading-checks" Tests/TabLoadingChecks/main.swift SideTabs/TabLoading.swift SideTabs/Models.swift
"$WORK/tab-loading-checks"

# The favicons kept (#83): downsampled to FaviconStore.pixelSize, from the best size in an ICO, SVGs too; each URL
# observed on its own; and only so many that no view shows, least recently used first. Compiled main-actor by
# default, as the app is.
echo "== favicons"
swiftc -default-isolation MainActor -o "$WORK/favicon-checks" Tests/FaviconChecks/main.swift SideTabs/FaviconStore.swift
"$WORK/favicon-checks"

echo "== row press"
swiftc -o "$WORK/row-press-checks" Tests/RowPressChecks/main.swift SideTabs/RowPress.swift
"$WORK/row-press-checks"

# When Settings recommends the Mac's "Minimize windows into application icon" option (#42): only while
# "Minimize other profiles' windows" is on and the option is off. The rule only; nothing reads this Mac's Dock.
echo "== dock recommendation"
swiftc -o "$WORK/dock-recommendation-checks" Tests/DockRecommendationChecks/main.swift SideTabs/DockMinimizeOption.swift
"$WORK/dock-recommendation-checks"

# How tall Side Tabs' own windows may be and where they go on their screen: never taller than its visible frame, never
# past its bottom edge because they grew, and back on a screen when theirs is gone.
echo "== fitting windows to the screen"
swiftc -o "$WORK/window-fit-checks" Tests/WindowFitChecks/main.swift SideTabs/WindowFit.swift
"$WORK/window-fit-checks"

# The tabs across the top of Settings: their order, and when each shows a dot. Sync's states are the app's own
# (Sync.Status), so this compiles Sync too, but makes none.
echo "== Settings' tabs"
swiftc -o "$WORK/settings-tab-checks" \
    Tests/SettingsTabChecks/main.swift SideTabs/SettingsTab.swift SideTabs/SyncLists.swift SideTabs/SyncFolder.swift SideTabs/Sync.swift \
    SideTabs/TabStore.swift SideTabs/Models.swift SideTabs/TabBarMatcher.swift \
    SideTabs/BookmarkTabs.swift Shared/Bridge.swift SideTabs/TabCleanup.swift SideTabs/FavoritesReveal.swift \
    SideTabs/BookmarkLists.swift SideTabs/PinnedTree.swift SideTabs/ProfileKey.swift SideTabs/SwitchPreviewRules.swift SideTabs/CopySilence.swift \
    SideTabs/ExtensionCopyCheck.swift SideTabs/TabAudio.swift SideTabs/FoldersOnSafariLaunch.swift SideTabs/SavedFile.swift
"$WORK/settings-tab-checks"

# What Check for Updates… shows in each of the updater's states, in the menu bar menu and Settings → General
# (#70), and which states can be clicked.
echo "== update control"
swiftc -o "$WORK/update-control-checks" Tests/UpdateControlChecks/main.swift SideTabs/UpdateControl.swift
"$WORK/update-control-checks"

# When the dock looks again at Safari's window for changes macOS doesn't announce (#78): never with the sidebar
# off, Safari not running, Safari behind another app, or while something holds Safari back (asleep, the screen
# locked and the like); and often enough while it's in front that each case is caught within about two seconds.
# With the timer's tolerance.
echo "== looking again at Safari's window"
swiftc -o "$WORK/health-check-checks" Tests/HealthCheckChecks/main.swift SideTabs/HealthCheck.swift SideTabs/CopySilence.swift
"$WORK/health-check-checks"
# The reader's queue is at .utility for the dock's periodic looks. Anything else sent to it is something the user
# waits on and has to raise itself to .userInitiated, or it runs on the efficiency cores behind a look.
if grep -nE 'reader\.queue\.async *(\{|\(execute)' SideTabs/SafariTracker.swift; then
    echo "FAIL: a read of Safari's windows is sent at the queue's .utility; use qos: .userInitiated, flags: .enforceQoS"
    exit 1
fi
echo "reads the user waits on are .userInitiated"

echo "== docked window notifications"
swiftc -o "$WORK/docked-window-checks" Tests/DockedWindowChecks/main.swift SideTabs/DockedWindowNotifications.swift
"$WORK/docked-window-checks"

# Dragging Safari's window moves the docked sidebar without working its shadow out again, and without
# checking or redoing its order behind Safari's window until the drag settles (#85). After a switch to Safari,
# the sidebar is back behind Safari's window within a frame of Safari bringing its windows forward (#102). Safari
# makes room for the sidebar and has it back, also when it's turned off before Safari has moved (#112).
echo "== docked panel"
swiftc -o "$WORK/docked-panel-checks" Tests/DockedPanelChecks/main.swift SideTabs/DockedPanelRules.swift
"$WORK/docked-panel-checks"

# Also when the overlay reads Safari's bars again (#78 review): not on looks while it's away; at once out at the last
# layout, then a fresh read; and as the pointer nears the edge, so a strip whose top moved isn't followed.
echo "== sidebar overlay"
swiftc -o "$WORK/overlay-checks" Tests/SidebarOverlayChecks/main.swift SideTabs/SidebarOverlay.swift \
    SideTabs/SafariBars.swift SideTabs/TabBarFinder.swift SideTabs/TabBarMatcher.swift
"$WORK/overlay-checks"

# The shortcut that shows or hides the sidebar (#112): which keys can be one, those macOS lists too, how they're shown,
# and saving them, unreadable ones included, and the repeats of keys held down while they're recorded, which Settings'
# window never gets. When a press acts, and what it leaves the strip doing, are among the
# overlay checks. Registers nothing and saves nothing in the app's defaults.
echo "== keyboard shortcut"
swiftc -o "$WORK/key-shortcut-checks" Tests/KeyShortcutChecks/main.swift SideTabs/KeyShortcut.swift
"$WORK/key-shortcut-checks"

# Safari's profiles (#33): their identifiers in File → New Window and each window's toolbar, found in
# trees #28 recorded; keeping the list and profiles.json; which profile a window is in, which extension
# copy is a profile's, when Side Tabs counts as off in a profile, and which window a switch brings forward.
# Also where the profile buttons go in the bottom bar, and when a dropdown takes their place (#39), and the user's
# order of them (#88): Move Left and Move Right, the list in Settings, and keeping it as Safari's profiles change.
echo "== profiles"
swiftc -o "$WORK/profile-checks" \
    Tests/ProfileChecks/main.swift SideTabs/ProfileKey.swift SideTabs/SafariProfile.swift \
    SideTabs/ProfileTree.swift SideTabs/ProfileRules.swift SideTabs/ProfileBarLayout.swift SideTabs/ProfileOrder.swift SideTabs/SavedFile.swift
"$WORK/profile-checks"

# "Minimize other profiles' windows" (#42): the current profile, which windows a change of profile minimizes and
# which come back, in what order, which window a switch brings forward, the list of windows Side Tabs minimized,
# saving it and matching it after a restart, and when a click on Safari's Dock icon opens a window in the current
# profile.
echo "== minimizing other profiles' windows"
swiftc -o "$WORK/minimize-checks" \
    Tests/MinimizeChecks/main.swift SideTabs/MinimizeRules.swift SideTabs/ProfileRules.swift \
    SideTabs/SafariProfile.swift SideTabs/ProfileOrder.swift SideTabs/ProfileKey.swift SideTabs/Models.swift \
    SideTabs/CopySilence.swift SideTabs/SavedFile.swift
"$WORK/minimize-checks"

# What the sidebar shows while a profile switch's window comes back from the Dock (#44): the switch's target matched
# to a window of the profile's extension copy, the placeholder when it can't be told, what Safari's report does to
# the guess, and when the sidebar fades. How the store shows it is among the store checks.
echo "== the sidebar during a switch"
swiftc -o "$WORK/switch-preview-checks" \
    Tests/SwitchPreviewChecks/main.swift SideTabs/SwitchPreviewRules.swift SideTabs/Models.swift SideTabs/ProfileKey.swift
"$WORK/switch-preview-checks"

# Swiping left or right on the sidebar to switch profiles (#72): what each scroll event does, which way a gesture goes
# from its first movement, where the page is under the fingers, the halfway-or-flick rule, the ends, the profiles a
# swipe goes to, counted from the one highlighted, and the page slots, so a quick swipe back to the profile just left
# switches. And quick swipes in a row, replayed as a trackpad reports them: each moves one profile, even one that
# starts while the last page is still sliding in. Which window a swipe's switch brings forward is among the minimize
# checks, what its page shows among the checks above, and how the store shows it among the store checks.
echo "== swiping between profiles"
swiftc -o "$WORK/swipe-checks" Tests/ProfileSwipeChecks/main.swift SideTabs/ProfileSwipeRules.swift
"$WORK/swipe-checks"
# A profile's name is the user's own words, so it stays out of the log like titles and URLs do.
# Positions, symbols and the copy's profile UUID are fine.
if grep -nE '(\blog\.(notice|info|error|debug|warning|fault)|\bnote)\(.*\\\([^)]*\b(name|names|profileName|rowName)\b' \
    SideTabs/*.swift SideTabs/Views/*.swift; then
    echo "FAIL: a log line carries a profile's name; log its position instead"
    exit 1
fi
echo "no profile names in the log"

# A window the extension can't see (#41): its tabs read from its tab bar, in order, with the selected one,
# its tab buttons' close actions, and presses made from what was read, against the recorded trees.
echo "== windows Safari doesn't share"
swiftc -o "$WORK/unseen-checks" \
    Tests/UnseenWindowChecks/main.swift SideTabs/TabBarFinder.swift SideTabs/TabBarMatcher.swift
"$WORK/unseen-checks"

# A click on Safari's Dock icon (#42): Safari's item found in the Dock's tree by its bundle, never its
# title or a minimized window's tile, wherever the Dock is; and only a plain click on it counts, not a
# press held long enough for the icon's menu, a choice in that menu, a drag, or a press that starts or
# ends elsewhere. And the Dock is only asked about presses in its strip along the screen's edge or near
# where Safari's icon was, never every click on the screen (#85). Against constructed trees in
# Tests/DockIconChecks/trees.
echo "== Dock icon"
swiftc -o "$WORK/dock-icon-checks" \
    Tests/DockIconChecks/main.swift SideTabs/SafariDockIconWatcher.swift SideTabs/AccessibilityQuery.swift Shared/Bridge.swift
"$WORK/dock-icon-checks"

# Commands go to the extension one way only, SFSafariApplication.dispatchMessage (ExtensionBridge.send). Not
# also in replies to its messages, though background.js still runs a reply's `commands`: a heartbeat's reply
# comes up to 5 s late, replies are lost for minutes after the extension reloads, and a late command is what
# #20 was about. A command that fails puts its window back instead (#67).
echo "== one way for commands"
if grep -nE '"commands"' SideTabs/*.swift SideTabs/Views/*.swift; then
    echo "FAIL: the app puts commands in a reply to the extension; send them with ExtensionBridge.send"
    exit 1
fi
echo "no commands in replies"

# A row has one mouse gesture, the one sidebarRowGesture attaches. A press gesture of its own,
# inside the reorder gesture, wins every press and the reorder never starts (#20).
# How the favorites' grid lays out tiles, at every width SwiftUI proposes (#34).
# The extension's way to the app: the port kept between messages, messages sent at once, a stalled app, and
# the app quitting and relaunching (#84). Against a stand-in port with a name of its own, never the app's.
# Compiled as the extension target is: Swift 5, nonisolated by default.
echo "== app port"
swiftc -swift-version 5 -target arm64-apple-macosx26.0 -o "$WORK/app-port-checks" \
    Tests/AppPortChecks/main.swift SideTabsExtension/SafariWebExtensionHandler.swift Shared/Bridge.swift
"$WORK/app-port-checks"

echo "== tile grid"
swiftc -o "$WORK/tile-grid-checks" Tests/TileGridChecks/main.swift SideTabs/TileGridMetrics.swift
"$WORK/tile-grid-checks"

echo "== row gestures"
if grep -n "DragGesture" SideTabs/Views/TabRow.swift SideTabs/Views/BookmarkRow.swift SideTabs/Views/FavoritesSection.swift \
    SideTabs/Views/FolderRow.swift; then
    echo "FAIL: rows must not attach a DragGesture of their own; use sidebarRowGesture (SidebarDrag.swift)"
    exit 1
fi
echo "rows have no gesture of their own"

# A window's title is the page's, and a tab's title is too, so neither goes into the system log: it
# would keep browsing history in plain text (#22 item 5). Lengths and counts are fine.
echo "== log privacy"
if grep -nE '(\blog\.(notice|info|error|debug|warning|fault)|\bnote)\(.*[Tt]itle' SideTabs/*.swift \
    || grep -nE '\\\(.*kAXTitleAttribute' SideTabs/*.swift; then
    echo "FAIL: a log line carries a window or tab title; leave it out or log only its length"
    exit 1
fi
echo "no titles in the log"
# Nor a page's address, which is browsing history too. Cleanup's list of closed tabs holds both, and
# they belong in state.json only (#27).
if grep -nE '(\blog\.(notice|info|error|debug|warning|fault)|\bnote)\(.*\\\([^)]*\b(url|URL|urls|faviconURL|favIconUrl)\b' \
    SideTabs/*.swift SideTabs/Views/*.swift; then
    echo "FAIL: a log line carries a page's URL; leave it out"
    exit 1
fi
echo "no URLs in the log"

# A quick compile check of the app's Swift sources (no signing, no packaging). The full
# build is scripts/build.sh.
echo "== app sources"
# The same upcoming feature as the app target (SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY), so a
# file that uses a module it doesn't import fails here, as it does in Xcode.
swiftc -typecheck -swift-version 5 -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
    -target arm64-apple-macosx26.0 -parse-as-library \
    SideTabs/*.swift SideTabs/Views/*.swift Shared/Bridge.swift
