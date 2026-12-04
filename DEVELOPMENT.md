# Developing Side Tabs

Notes for building Side Tabs from source and publishing releases. For installing and using
it, see the [README](README.md).

## Build from source

You need macOS 26 or later, Xcode 26 or later, and an **Apple Development** signing
certificate. A free Apple ID works: Xcode → Settings → Apple Accounts → sign in → select
your **Personal Team** → Manage Certificates… → **+** → **Apple Development**. Without a
certificate, Safari switches the extension off every time it restarts.

```bash
scripts/install.sh
```

This builds a Release copy, signs it with your certificate, installs it to
`/Applications/Side Tabs.app`, and launches it. Run it again after making changes.
`scripts/install.sh --adhoc` builds without a certificate; Safari then needs *Allow
unsigned extensions* turned on after every restart.

Builds go to `~/Library/Developer/Xcode/DerivedData/SideTabs-CLI`, not the repository.
Folders synced by iCloud Drive (such as `~/Documents`) add Finder metadata to app
bundles, and codesign rejects bundles that have it. `install.sh` and `package.sh` delete the
built app and extension from there once they're installed or packaged (the `.dSYM`s stay): a
copy left on disk can be registered again after a restart, and then Safari runs its extension,
which the installed app's commands can't reach. `scripts/check-installed.sh` checks that the
copy in `/Applications` is the only one.

## Checks

```bash
scripts/run-checks.sh
```

Runs what can be checked without Safari: `background.js` against a stand-in `browser`, and
`content.js` against a stand-in page and its `MutationObserver` (`Tests/ExtensionChecks`), the extension's
way to the app against a stand-in for the app's port (`Tests/AppPortChecks`), the Swift logic compiled with small test programs (`TabStore`'s
handling of messages, its favorites and pinned items, and the folders in Pinned: the tree, the rows it shows,
where a drop lands and how it's saved; the import from Arc, against made-up Arc files (how Arc's sidebar file is read,
what's skipped, files it doesn't recognise, where each space and its Favorites land, and the backup of state.json); where Safari's tab bar is in a window's Accessibility tree and which
of its buttons a tab matches and which one Safari has selected, checked against trees kept as data in
`Tests/TabBarFinderChecks/trees`; which of Safari's windows are browser windows the sidebar
docks to, and never Settings, against the same trees; what a press on a row turns into; which row is under a
middle click; which queued
Accessibility requests are still wanted; which notifications the docked window is watched for; when the docked
sidebar's shadow is worked out again and when it's ordered behind Safari's window again, including within a frame
of Safari bringing its windows forward after a switch to it (⌘Tab, a hidden Safari, a busy one); when the sidebar looks
again at Safari's window for changes macOS doesn't announce (only while it's on and Safari is in front), how often,
and what each look reads;
where the sidebar slides out over the page in full screen or when it hides automatically, below which
of Safari's bars (against trees in `Tests/SidebarOverlayChecks/trees`), and what
brings it out and puts it away, which pointer movements it needs to look at, and when it reads Safari's bars
again (only while it's out, right after it comes out, and as the pointer nears the edge); which tabs cleanup closes, the clocks it keeps, its list of closed tabs
and where they reopen; with *Minimize other profiles' windows* on, which windows a change of profile
minimizes and brings back, which window a switch brings forward, the list of windows Side Tabs minimized
and how it's matched after a restart, windows still on their way into or out of the Dock, when a sweep gives way to
a window the user clicked, when a click on Safari's Dock icon opens a window and which presses the Dock is asked about
at all, and what the window Safari opened on that click must look like right before it's closed; what the
sidebar shows while a switch's window comes back from the Dock, and when Safari's report ends it, or another window
coming to the front does, and what clicks act on meanwhile; the user's order of the profile buttons
and how it follows Safari's profiles as they're added, deleted and renamed; swiping between profiles (which way a gesture goes, the
halfway-or-flick rule, the ends, what the incoming page shows, which window comes forward, and what the sidebar shows
after the fingers lift);
what Check for Updates… shows in each of the updater's states, in the menu and in Settings;
what a command that doesn't reach the extension puts back, and when the extension Safari runs is another
copy's and the app registers its own), a check that no log line carries a window or tab title or a page's
URL, that commands only go to the extension one way, and a compile check of the app's sources. The store checks also
cover the speakers of pinned rows, favorites' tiles and collapsed folders and what a click on each mutes, and which of
Safari's launches close Pinned's folders, by the launch date Side Tabs last saw. And what's kept of a state.json,
profiles.json or minimized-windows.json that a build can't read whole, against made-up files: what each loses, the
older keys it falls back to, and the copy set aside before it's saved over (#59). It doesn't touch the
installed app, Safari, or your saved bookmarks and names. Anything that needs the real
Safari (clicks, windows, timing) still has to be tried by hand.

## Release checklist

Go through all of it for every release. Releases are public, and installed copies update
themselves from the latest one the next time Safari starts, so a mistake reaches everyone.
Merging a pull request doesn't release anything: the download links only change when a
release is published.

### Before building

- [ ] Everything going out is merged into `main`, and the local `main` matches GitHub
  (`git pull`).
- [ ] `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` are raised in
  `SideTabs.xcodeproj` for both targets, the app and the extension (four build
  configurations). The version must be higher than the latest release, or installed
  copies won't update.
- [ ] The signing certificate is valid and not about to expire:
  `security find-identity -v -p codesigning` lists an *Apple Development* identity from the
  same team as the last release. If the certificate's name has changed since then,
  everyone has to allow Accessibility again after updating (see *Signing* below).
- [ ] The README matches what's shipping: install steps, features, troubleshooting. It's
  only for people using Side Tabs and kept short; developer notes go in this file.

### Build and check the disk image

- [ ] `scripts/package.sh` makes `dist/Side-Tabs-<version>.dmg`. That's the only file a
  release has: people download it, and installed copies update from it. No `.zip`.
- [ ] Open the DMG: Side Tabs and Applications with the arrow between them, and the
  first-launch card at the bottom easy to read.
- [ ] The app inside has the new version, a valid signature, and the right team:
  ```bash
  M=$(hdiutil attach -nobrowse -readonly -noautoopen dist/Side-Tabs-1.2.dmg | grep -o '/Volumes/.*$')
  defaults read "$M/Side Tabs.app/Contents/Info" CFBundleShortVersionString
  codesign --verify --deep --strict "$M/Side Tabs.app" && codesign -dvv "$M/Side Tabs.app" 2>&1 | grep TeamIdentifier
  hdiutil detach "$M"
  ```

### Test updating, if the updater, packaging or signing changed

- [ ] An installed copy updates to a higher-version build from a stand-in release (see
  *Testing the updater* below): it downloads, swaps, relaunches, keeps Accessibility, and
  the extension reconnects.
- [ ] It refuses a build changed after signing, a build signed by someone else, and a
  release whose tag is newer than the app inside it.
- [ ] Afterwards, `UpdateFeedURL` is removed, the test builds are deleted, and the release
  that was installed before is put back from its DMG on GitHub, opened with
  `hdiutil attach -nobrowse` so no Finder window opens (see *Putting the release back*
  below). Side Tabs quits for this; Safari doesn't. Then `scripts/check-installed.sh`
  passes.

### Publish

- [ ] Release notes: what's new in this version, then the README's Install section. Only
  the current version: no notes for people on older versions, and nothing about files
  that aren't attached.
- [ ] Publish it, tagged `v<version>`, from the commit it was built from:
  ```bash
  gh release create v1.2 dist/Side-Tabs-1.2.dmg --title "Side Tabs 1.2" --notes-file notes.md
  ```
  Drafts and pre-releases are skipped by the updater, so publish a pre-release first to
  try a build before everyone gets it.
- [ ] Turn the previous release into a draft, so the page lists only the current one.
  This hides it without deleting it:
  ```bash
  gh release edit v1.1 --draft=true
  ```

### After publishing

- [ ] `https://github.com/DigitalN/Safari-Arc-Style-Tabs/releases/latest` goes to the new
  tag.
- [ ] GitHub's API, which the updater reads, shows the new tag with only the `.dmg`:
  ```bash
  curl -s https://api.github.com/repos/DigitalN/Safari-Arc-Style-Tabs/releases/latest | grep -E '"tag_name"|"name": "Side-Tabs'
  ```
- [ ] The DMG downloaded from the page is identical to the one in `dist/`
  (`shasum -a 256`).
- [ ] The repository's main page shows *Releases 1* with the new version, and the release
  page has nothing stale in it.
- [ ] An installed copy, restarted while Safari is open, logs `up to date at <version>` (or
  updates itself, if it was older).
- [ ] `scripts/check-installed.sh` passes: no development copy is left on the Mac, and no
  disk image is still mounted.

### Signing

Releases are signed with a free development certificate. They aren't notarized by Apple,
so people have to click **Open Anyway** the first time (see Install in the README). An
[Apple Developer Program](https://developer.apple.com/programs/) membership would allow
signing with Developer ID and notarizing, which removes that step. Development
certificates last a year, so package a new release with a fresh certificate before the
old one expires.

Installed copies only accept an update signed by the same team (the `OU` of the signing
certificate), so always sign releases with a certificate from the same Apple account.
macOS ties the Accessibility permission to the certificate's full name, though: if a
renewed certificate has a different name, people have to allow Accessibility again once
after that update. Side Tabs notices and opens setup to walk them through it.

## How it works

Safari doesn't let extensions add a sidebar or replace the tab bar, so the sidebar is a
separate window that the app keeps attached to Safari's window:

```
 Safari ──tabs API──▶ background.js ──sendNativeMessage──▶ SafariWebExtensionHandler (sandboxed .appex)
                          ▲                                         │ CFMessagePort
                          │ connectNative port                      ▼
                          └──── SFSafariApplication.dispatchMessage ── Side Tabs.app (menu bar app)
                                                                     │ Accessibility API
                                                                     ▼
                                                     sidebar panel docked to Safari's window
```

- `WebExtension/`: the Safari web extension. `background.js` sends windows and tabs to
  the app (with retries, and a heartbeat after 10 seconds without any other message, so missed
  updates are noticed and the app knows it's still running)
  and carries out the app's commands: switch, close, open, move, and so on. After a first
  full snapshot it sends only what changed since the last state the app took, which the
  app turns back into a full snapshot; when the app hasn't got the state they're counted
  from, it asks that copy for a full snapshot again. A change of focus alone is sent
  without asking Safari for every tab, and a page's `data:` icon goes to the app once,
  under a short name. It also
  fetches favicons for the app, which never connects to websites itself: reaching a
  device on the local network, like a router, would make macOS ask for Local Network
  access. `content.js` reports each page's favicon URL, which Safari's tabs API doesn't
  provide. Safari can lose a native message's reply, so `background.js` gives up on each
  message after 4 seconds and counts it as not delivered. Each Safari profile runs its own
  copy of `background.js`; the app hides a copy's windows after 40 seconds without a
  message from it, and drops the copy once a newer copy of the same profile reports (after
  the extension reloads or is reinstalled). Those 40 seconds are awake time in which the copy
  could have spoken: sleep, a locked screen, the screen saver, a switched-away session and
  Safari hidden don't count, and each copy gets 40 seconds again when they end
  (`CopySilence`, `HoldWatcher`). When one of those lasts 30 seconds, the app asks the
  copies to stop heartbeating for 5 minutes, again every 4 minutes while it lasts, and to
  start again when it ends. A copy heard from after that counts as usual; one that says its
  heartbeats are still paused, or isn't heard from at all, counts only once its pause has
  run out, since it may have missed the word. Every command from the app carries an id, and
  `background.js` skips one it has already run, since Safari has delivered commands twice.
- `SideTabsExtension/`: the extension's native handler. It passes messages to the app
  over a CFMessagePort named after the app group, which is what lets the sandboxed
  extension reach the app, and adds its own path to each (`extensionPath`). Any copy of the
  extension can reach the app that way, but `dispatchMessage` only reaches the extension
  inside the app that calls it, so commands fail when Safari runs another copy's.
- `SideTabs/`: the app.
  - `SafariTracker` follows Safari's front window through the Accessibility API and
    brings Safari forward.
  - `DockController` positions the panel directly behind Safari's window, narrows Safari
    to fit, and handles full screen. macOS announces Safari coming to the front before Safari
    brings its windows forward, so for a second after that the panel's order is checked every
    frame, from the window server's numbers alone (`PanelOrderingFollowUp`, #102); otherwise the app
    switched from would cover the sidebar until the next periodic look. In full screen, and in any window when *Hide sidebar
    automatically* is on, the sidebar is an overlay that slides out from the left edge;
    `SidebarOverlay` holds where it goes and when it comes out and goes away. It starts below
    the lowest of Safari's bars (toolbar, Favourites bar, tab bar, find bar), which `SafariBars`
    finds among the window's children.
  - `TabStore` holds tabs, bookmarks and custom names. A click, a close, a move or a mute
    changes the sidebar at once; if its command doesn't reach the extension, the window goes
    back to how its copy last reported it. `BookmarkLists` keeps each profile's Favorites and
    Pinned list; a Pinned list is a tree of pinned items and folders (`PinnedTree`), and
    `PinnedOutline` is the rows it shows and where a drop among them lands. `TabAudio` is the speaker of a pinned
    row, a favorite's tile and a collapsed folder, whose tabs aren't listed under Tabs (#89).
    `FoldersOnSafariLaunch` closes every Pinned folder when Safari launches, with *Close folders when Safari
    opens* on (#90); it keeps the launch date it last saw in the app's defaults (`safariLaunchSeen`), so a restart
    of Side Tabs alone isn't a launch.
  - `ExtensionCopyCheck` tells when Safari runs another copy's extension: a message whose
    `extensionPath` isn't inside the running app, or a command that fails with
    `SFErrorNoExtensionFound`. `ExtensionRegistration` then unregisters the other copies from
    LaunchServices and pluginkit and registers this app's extension, as `install.sh` does; it
    never deletes anything. If Safari keeps running the other copy, the sidebar shows where it is.
  - `TabCleanup` closes tabs nobody has looked at for a while, when that's turned on, and keeps
    the list of them for reopening. `TabCleanupScheduler` runs it every few minutes and when
    Safari comes forward.
  - Settings → General's *Import from Arc…* (shown while Arc's `StorableSidebar.json` is there) brings Arc spaces'
    pinned tabs and folders, and Arc profiles' Favorites, into Safari profiles. `ArcSidebar` reads Arc's file, off the
    main thread and never writing to it; `ArcImport` decides where things land; `ArcImportFlow` holds the window's rules (which
    profiles can be picked, when Import is on, the windows opened in new profiles), and `ArcImportModel` carries them
    out, including "Create Safari profiles for these first?" through Safari's Manage Profiles. Those windows open from
    File → New Window without a switch (nothing waits for them on ProfileReader's queue), and *Minimize other
    profiles' windows* leaves those windows, by number, alone until the import window closes (`NewWindowExemption`). state.json is copied next to
    itself (`state before Arc import <date>.json`) before the import's one save.
  - `FaviconStore` asks the extension for icons and keeps them.
  - `SafariProfiles` runs the profile buttons in the bottom bar. `ProfileReader` reads Safari's
    profiles through Accessibility (File → New Window, and each window's toolbar profile button),
    `ProfileSwitcher` brings a profile's window forward in place of the current one, and
    `ProfileRules` decides which profile a window is in and when Side Tabs counts as off in one.
    `ProfileBarLayout` keeps the buttons centred and says when a dropdown takes their place.
    `ProfileOrder` keeps the user's order of the buttons (Move Left and Move Right on a button, the
    list in Settings → Profiles) as Safari's profiles change; the buttons, the dropdown and swipe
    follow it, while switching still finds a profile by its place in File → New Window. Log lines
    name a profile by that place, counting from 0, and add its place in the bar when the user's order
    puts it elsewhere: `profile 2 (bar 0)`. Never by name.
    When the docked window is one its profile's extension copy can't see (Safari keeps windows that were
    open when the extension reloaded from it), `UnseenWindowTabs` lists its tabs from its tab bar instead.
    Until then, while that copy hasn't listed the window, the sidebar shows the profile's lists and a placeholder for
    Tabs, never another profile's window, and New Tab, pinning and opening a bookmark wait for the window (#57).
    What it learns (names, symbols, Safari's order, each profile's extension copy) and the user's order
    are kept in `profiles.json`, beside `state.json`.
  - With *Minimize other profiles' windows* on, `MinimizeOtherProfiles` keeps the current profile and
    decides when to sweep, `WindowMinimizer` minimizes the other profiles' windows and brings the
    current one's back, on `ProfileReader`'s queue one window at a time, and `MinimizeRules` holds the
    rules. Safari plays one minimize or un-minimize at a time and answers nothing meanwhile, so a sweep sends
    one set, confirms it with short looks (every 100 ms, via `asyncAfter`, so the queue is free between them), then
    sends the next (`StepTiming`); an un-minimize that isn't confirmed is sent again. Until it's confirmed, a window
    counts as it will be (the in-flight list), and background reads wait. For a live test, `defaults write
    com.digitaln.sidetabs MinimizeProbe -bool YES` and a restart log, in the `probe` category, whether Safari
    answered while each set's animation played (`MinimizeProbe`); `defaults delete` it afterwards. The windows Side Tabs minimized are listed in `minimized-windows.json`, beside
    `profiles.json`; a minimized window that isn't on it is the user's. Quitting Side Tabs brings
    nothing back: turning the setting off does.
  - While a switch's window comes back from the Dock, the sidebar doesn't wait for Safari
    (`TabStore.switchPreview`): one set of sections fades out over the old contents, then back in with
    the target profile's, ending as the window lands (`SidebarFade`), never both at once. It shows the window `SwitchPreviewRules` guesses from the
    store, or the profile's lists and a placeholder for Tabs, until Safari reports.
    Commands from the sidebar act on the window it shows, never on the old profile's still in front; while it shows
    no window yet, they wait for Safari's report.
  - `SidebarSwipe` turns a horizontal two-finger swipe (or a Magic Mouse's one-finger one) over the sidebar into a
    switch to the previous or next profile, with the page following the fingers. `SidebarPanel` hands it every scroll
    event before the vertical list sees one; `ProfileSwipeRules` decides what each event does (`SwipeGesture`), the
    direction, where the page is, and whether lifting switches. What the fingers did in a swipe decides, not where the
    page was, so a swipe that starts while the last page still slides in switches too. The incoming page is built from the store, and the switch brings forward the window it showed,
    matched by title (`ProfileRules.switchTarget`); the sidebar keeps showing it until Safari reports, with no fade.
  - `AccessibilityWatcher` restarts the app once Accessibility access is granted.
  - `AppLocation` offers to move the app into Applications.
  - `Updater` checks GitHub for new releases, verifies the download's code signature
    against the app's own team, and swaps it in at a quiet moment. `UpdateControl` is what
    Check for Updates… shows for each of its states, in the menu bar menu and in Settings.
  - `Views/` is the SwiftUI sidebar, setup window and settings. `SidebarDrag` handles
    reordering with its own drag gesture rather than system drag and drop, including dragging
    into folders and the folders that spring open on the way.
- `scripts/`: `install.sh` builds and installs, `package.sh` makes the release disk
  image (with artwork from `make-dmg-background.swift`), `build.sh` is shared by both,
  `check-installed.sh` checks that `/Applications` has the only copy, `run-checks.sh` runs
  the checks, and `make-icons.swift` regenerates the icons.

Bookmarks and tab names are stored in `~/Library/Application Support/Side Tabs/state.json`,
and so are tab cleanup's clocks (when each tab was last looked at) and its list of closed tabs.
The list holds titles and URLs, so it stays out of the log. Pinned's folders are under `pinnedTree`
key; the flat `pinned` key is still written, with every pinned item in display order, so a version
without folders can still read the file, and a file without `pinnedTree` loads from it.

state.json, profiles.json and minimized-windows.json are read key by key and entry by entry (`SavedFile`, #59), so
something a build can't read, like a node of a kind it doesn't know, costs only itself. A folder with a field it
can't read keeps its place and its items. What the newer key loses its older twin gives back: a pinned item missing
from `pinnedTree` that the flat `pinned` list has goes back at the end of its list, out of the folder it was in, unless
it's already in some profile's Favorites or Pinned. The default profile's favorites take from `bookmarks` the same way,
but only when their own list lost something. So a hand edit to Pinned has to change both `pinnedTree` and `pinned`:
an item left in the flat list comes back. Every save writes every key, empty (or null) rather than left out. A file that's there but can't be read,
or was read with anything left out, is copied aside before the first save over it, as
`state unreadable <yyyy-MM-dd at HH.mm.ss>.json` (likewise `profiles unreadable …` and `minimized-windows unreadable …`),
beside it. Side Tabs never reads those copies: they're there to put back by hand. If the copy fails, that file isn't
saved again until Side Tabs restarts. A state.json read with nothing left out is also copied to `state.json.bak` at
launch, over the last one. The log's `saved` category says, for each file, the keys read and how many entries each had,
and anything left out, by key name: never what's in them. Nothing shows in the app.

To try cleanup without waiting 12 hours, leave Safari open (tab ids are only good until it
restarts), quit Side Tabs, move times in `cleanup.lastViewed` back by a day or more (they're
seconds since 2001), and start Side Tabs again within five minutes, or set `cleanup.savedAt` to
the present too: after longer away, Side Tabs starts every clock over, because tabs may have been
looked at meanwhile. The next run, within five minutes or a few seconds after Safari comes
forward, closes those tabs. A typo in `cleanup` costs only cleanup's clocks or the entry it's in, and the file is
copied aside first, as above.

To watch live logs from the app and the extension, run the command below. In zsh, plain
`log` is a shell built-in, so use the full path:

```bash
/usr/bin/log stream --info --predicate 'subsystem BEGINSWITH "com.digitaln.sidetabs"'
```

The extension's own console is in Safari → Develop → Web Extension Background Content →
Side Tabs.

## Testing the updater

Copies installed with `scripts/install.sh` update themselves too, so a local build with an
older version number than the latest release gets replaced. Turn off *Update automatically*
in Settings while working on an older version.

To try an update without publishing anything:

1. Build a copy with a higher version, signed the same way as `build.sh` signs, outside
   the usual build folder:
   ```bash
   xcodebuild -project SideTabs.xcodeproj -scheme "Side Tabs" -configuration Release \
     -derivedDataPath ~/Library/Developer/Xcode/DerivedData/SideTabs-UpdateTest \
     CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=Apple Development" DEVELOPMENT_TEAM=<team id> \
     PROVISIONING_PROFILE_SPECIFIER= MARKETING_VERSION=9.9 build
   ```
   Then run `lsregister -u` on it (the full path is in `install.sh`) and `pluginkit -r` on
   its extension, so Safari doesn't pick up a second copy of the extension.
2. Put it in a disk image with `hdiutil create -srcfolder`, and write a stand-in for
   GitHub's
   [latest release](https://docs.github.com/en/rest/releases/releases#get-the-latest-release)
   response whose `.dmg` asset's `browser_download_url` is a `file://` URL.
3. Point the installed copy at it and restart Side Tabs with Safari open:
   ```bash
   defaults write com.digitaln.sidetabs UpdateFeedURL file:///path/to/latest.json
   ```
   The signature check still applies. `log stream` (above) shows `downloading`,
   `ready to install`, then `installed <version>; relaunching` once the Mac has been idle
   for 10 seconds.
4. To check that bad updates are refused, change the test app's `Info.plist` after it's
   signed, or re-sign it with `codesign --force --deep -s -`. Each should log
   `update check failed` and leave the installed copy alone.
5. Clean up: `defaults delete com.digitaln.sidetabs UpdateFeedURL`, delete the test build
   folder and the stand-in disk image, and put back the release that was installed before
   (below).

The updater mounts the disk image in `/Volumes`, like any other disk image, but hidden
from Finder. Mounted anywhere else, macOS's file access protection stops Side Tabs from
reading it. `hdiutil attach` is deprecated in macOS 27 in favor of `diskutil image attach`;
it still works.

## Putting the release back

After an updater test or any test with a build of its own, `/Applications` gets back the
release it had before, from that release's DMG on GitHub, even if a newer release exists:
the copy there updates itself with Check for Updates. Note its version before the test:

```bash
V=$(defaults read "/Applications/Side Tabs.app/Contents/Info" CFBundleShortVersionString)
```

Afterwards, download and open its DMG without a Finder window:

```bash
D=$(mktemp -d)
gh release download "v$V" --repo DigitalN/Safari-Arc-Style-Tabs --pattern '*.dmg' --dir "$D"
M=$(hdiutil attach -nobrowse -readonly -noautoopen "$D"/*.dmg | grep -o '/Volumes/.*$')
defaults read "$M/Side Tabs.app/Contents/Info" CFBundleShortVersionString
codesign --verify --deep --strict "$M/Side Tabs.app"
```

Once those show the version and a valid signature, quit Side Tabs (not Safari), swap the
copy, register it as `install.sh` does, and start it again:

```bash
osascript -e 'tell application id "com.digitaln.sidetabs" to quit'
rm -rf "/Applications/Side Tabs.app"
ditto "$M/Side Tabs.app" "/Applications/Side Tabs.app"
hdiutil detach "$M"
rm -rf "$D"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -R "/Applications/Side Tabs.app"
pluginkit -a "/Applications/Side Tabs.app/Contents/PlugIns/Side Tabs Extension.appex"
open "/Applications/Side Tabs.app"
scripts/check-installed.sh
```
