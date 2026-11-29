import Foundation
import Observation

// Checks for TabStore's handling of messages from the extension. Run with scripts/run-checks.sh,
// which compiles this together with the real TabStore.swift and Models.swift.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

let instance = "test-instance"

func tab(_ id: Int, active: Bool = false, windowId: Int = 1) -> [String: Any] {
    ["id": id, "windowId": windowId, "index": id - 1, "title": "Tab \(id)", "url": "https://example.com/\(id)",
     "active": active, "pinned": false, "audible": false, "muted": false, "loading": false]
}

func snapshotObject(seq: Int, active: Int, tabs: [Int] = [1, 2, 3, 4], startedAt: Double? = nil) -> [String: Any] {
    var object: [String: Any] = ["type": "snapshot", "instance": instance, "seq": seq, "focusedWindowId": 1, "lastFocusedWindowId": 1,
     "focusChangedAt": 1.0,
     "windows": [["id": 1, "focused": true, "incognito": false, "tabs": tabs.map { tab($0, active: $0 == active) }]]]
    if let startedAt { object["startedAt"] = startedAt }
    return object
}

/// Lets time pass with the main run loop going, since the store schedules work on it.
func wait(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

func send(_ store: TabStore, _ object: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: object)
    _ = store.handleMessage(type: object["type"] as! String, payload: data, object: object)
}

/// The clock the extension stamps its messages with (`Date.now()`): milliseconds since 1970.
func nowMilliseconds() -> Double {
    (Date().timeIntervalSince1970 * 1000).rounded(.down)
}

func activated(_ store: TabStore, tab id: Int, seq: Int? = nil, at: Double? = nil) {
    var object: [String: Any] = ["type": "activated", "instance": instance, "windowId": 1, "tabId": id]
    if let seq { object["seq"] = seq }
    if let at { object["at"] = at }
    send(store, object)
}

func highlighted(_ store: TabStore) -> Int? {
    store.snapshots[instance]?.windows.first?.tabs.first(where: \.active)?.id
}

/// Every store here keeps its bookmarks and names in a folder of its own, never the Mac's real one.
let stateFolder = FileManager.default.temporaryDirectory.appending(path: "side-tabs-store-checks-\(UUID().uuidString)")
var storeCount = 0
/// How many times a store here would have asked macOS to open Safari: never for real (`TabStore.openSafari`).
nonisolated(unsafe) var safariOpens = 0

func makeStore(active: Int = 1) -> (TabStore, sent: () -> [[String: Any]]) {
    storeCount += 1
    let store = TabStore(stateURL: stateFolder.appending(path: "state-\(storeCount).json"))
    store.openSafari = { _ in safariOpens += 1 }
    var commands: [[String: Any]] = []
    store.sendCommand = { command, _ in commands.append(command) }
    send(store, snapshotObject(seq: 1, active: active))
    return (store, { commands })
}

func click(_ store: TabStore, tab id: Int) {
    let tab = store.tab(for: TabKey(instance: instance, tabId: id))!
    store.activate(tab, instance: instance)
}

// MARK: - A stuck pending switch must not freeze the highlight (#17 item 1)

do {
    // Lost switch: the click on tab 3 never produces a report; later Safari goes to tab 2 by itself.
    let (store, _) = makeStore()
    click(store, tab: 3)
    check(highlighted(store) == 3, "click highlights the tab at once")
    activated(store, tab: 2)
    check(highlighted(store) == 3, "a report right after a click on another tab is held back (the first click's report)")
    wait(1.1)
    activated(store, tab: 2)
    check(highlighted(store) == 2, "once the click is stale, Safari's report moves the highlight")
    activated(store, tab: 4)
    check(highlighted(store) == 4, "and the stale click doesn't hold back later reports")
}

do {
    // Stale pending is also dropped by a snapshot, so a late report isn't held back by it.
    let (store, _) = makeStore()
    click(store, tab: 3)
    wait(1.1)
    send(store, snapshotObject(seq: 2, active: 1))
    check(highlighted(store) == 1, "a snapshot after a lost switch shows where Safari is")
    activated(store, tab: 2)
    check(highlighted(store) == 2, "a report after the stale pending was dropped moves the highlight")
}

do {
    // Normal quick double click still works: the first switch's report is ignored while the second is pending.
    let (store, _) = makeStore()
    click(store, tab: 2)
    click(store, tab: 3)
    activated(store, tab: 2)
    check(highlighted(store) == 3, "report for the first of two quick clicks doesn't move the highlight back")
    activated(store, tab: 3)
    check(highlighted(store) == 3, "report for the second click confirms it")
}

// MARK: - Reports that arrive out of order (#17 item 2)

do {
    // An `activated` report numbered below a snapshot already applied is older than it.
    let (store, _) = makeStore()
    send(store, snapshotObject(seq: 5, active: 3))
    activated(store, tab: 2, seq: 4)
    check(highlighted(store) == 3, "a report older than the last snapshot is ignored")
    activated(store, tab: 4, seq: 6)
    check(highlighted(store) == 4, "a report newer than the last snapshot is applied")
}

do {
    // Two reports swapped on the way.
    let (store, _) = makeStore()
    activated(store, tab: 4, seq: 7)
    activated(store, tab: 2, seq: 6)
    check(highlighted(store) == 4, "an older report arriving after a newer one is ignored")
    activated(store, tab: 4, seq: 7)
    check(highlighted(store) == 4, "a repeated report changes nothing")
}

do {
    // The report overtakes the snapshot that was started before it.
    let (store, _) = makeStore()
    activated(store, tab: 4, seq: 8)
    send(store, snapshotObject(seq: 7, active: 2))
    check(highlighted(store) == 4, "a snapshot started before a report doesn't move the highlight back")
    send(store, snapshotObject(seq: 9, active: 1))
    check(highlighted(store) == 1, "a snapshot started after the report is believed")
    activated(store, tab: 3, seq: 10)
    check(highlighted(store) == 3, "and reports after it apply again")
}

do {
    // An older extension page that sends no number still works.
    let (store, _) = makeStore()
    activated(store, tab: 2)
    check(highlighted(store) == 2, "a report without a seq is applied")
    activated(store, tab: 3)
    check(highlighted(store) == 3, "and so is the next one")
}

// MARK: - Switching through the tab bar, with the extension as fallback (#18)

/// Runs `body` with a store whose tab-bar presses are answered by the test, and the commands sent
/// to the extension collected.
///
/// With `reading: true`, reads of Safari's selected tab (`selectionReads`) are answered by the test too;
/// without it the store can't ask, and takes the extension's messages as it always did.
func withPresser(
    activeTab: Int = 1,
    reading: Bool = false,
    _ body: (TabStore, _ presses: () -> [(target: TabBarTarget, finish: (TabBarPressOutcome) -> Void)], _ commands: () -> [[String: Any]]) -> Void
) {
    let (store, commands) = makeStore(active: activeTab)
    var presses: [(target: TabBarTarget, finish: (TabBarPressOutcome) -> Void)] = []
    store.pressTab = { target, finish in presses.append((target, finish)) }
    selectionReads = []
    if reading {
        store.checkSelection = { titles, finish in selectionReads.append((titles, finish)) }
    }
    body(store, { presses }, commands)
}

/// The reads of Safari's selected tab the store asked for, with the titles it gave and how to answer.
nonisolated(unsafe) var selectionReads: [(titles: [String?], finish: (TabBarSelection) -> Void)] = []

func activations(_ commands: [[String: Any]]) -> [Int] {
    commands.filter { $0["action"] as? String == "activate" }.compactMap { $0["tabId"] as? Int }
}

func snapshotRequests(_ commands: [[String: Any]]) -> Int {
    commands.filter { $0["action"] as? String == "snapshot" }.count
}

withPresser { store, presses, commands in
    click(store, tab: 3)
    check(presses().count == 1, "by default a click asks for the tab bar's button")
    check(activations(commands()).isEmpty, "and doesn't send the extension's command yet")
    let target = presses().first?.target
    check(target?.title == "Tab 3" && target?.position == 2, "the target is the clicked tab and where it sits")
    check(target?.windowTitles.compactMap { $0 } == ["Tab 1", "Tab 2", "Tab 3", "Tab 4"], "with the titles of its window's tabs")
    check(highlighted(store) == 3, "the highlight still moves at once")
}

withPresser { store, presses, commands in
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    check(activations(commands()).isEmpty, "a press that worked sends nothing")
    activated(store, tab: 3, seq: 2)
    wait(1.2)
    check(activations(commands()).isEmpty, "and nothing follows once Safari confirms the switch")
}

withPresser { store, presses, commands in
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    wait(1.2)
    check(activations(commands()).isEmpty, "a press Safari doesn't confirm in time is not followed by a command that could pull Safari back (#20 item 3)")
    check(snapshotRequests(commands()) == 1, "Safari is asked where it is instead")
    check(commands().filter { $0["action"] as? String == "snapshot" }.allSatisfy { $0["instance"] as? String == instance },
          "and only the clicked tab's copy is asked (#47)")
}

withPresser { store, presses, commands in
    click(store, tab: 3)
    presses()[0].finish(.fallback("the window has no tab bar"))
    check(activations(commands()) == [3], "when the press can't be made, the extension's command is sent")
    check(highlighted(store) == 3, "and the highlight stays")
}

withPresser { store, presses, commands in
    click(store, tab: 2)
    click(store, tab: 4)
    presses()[0].finish(.fallback("the buttons don't line up"))
    check(activations(commands()).isEmpty, "a fallback for a click that a newer click replaced sends nothing")
    presses()[1].finish(.fallback("the buttons don't line up"))
    check(activations(commands()) == [4], "the newer click's own fallback does")
}

withPresser { store, presses, commands in
    click(store, tab: 3)
    presses()[0].finish(.superseded)
    check(activations(commands()).isEmpty, "a press that a newer one replaced before it ran sends nothing")
}

withPresser { store, presses, commands in
    click(store, tab: 3)
    activated(store, tab: 3, seq: 2)
    presses()[0].finish(.fallback("Safari didn't answer in time"))
    check(activations(commands()).isEmpty, "a fallback that arrives after Safari confirmed the switch sends nothing")
}

do {
    // A tab in a window other than the one the sidebar shows can't be pressed in the docked tab bar.
    var object = snapshotObject(seq: 5, active: 1)
    var windows = object["windows"] as! [[String: Any]]
    windows.append(["id": 2, "focused": false, "incognito": false, "tabs": [tab(10, active: true, windowId: 2), tab(11, windowId: 2)]])
    object["windows"] = windows
    withPresser { store, presses, commands in
        send(store, object)
        click(store, tab: 11)
        check(presses().isEmpty, "a tab in another window isn't pressed")
        check(activations(commands()) == [11], "it goes through the extension")
    }
}

// MARK: - Reports from before and after the click (#19 item 1)
//
// The extension stamps each `activated` report with the time it ran (`at`). Anything before the
// click asked for its switch can't be the click's doing; anything after is Safari moving on.

withPresser { store, presses, commands in
    // The failure in the issue: the press took, Safari is slow to confirm, and meanwhile the user
    // picks another tab in Safari. The one-second command must not drag Safari back to tab 3.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    wait(0.3)
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    check(highlighted(store) == 2, "a switch Safari made after the click moves the highlight there")
    wait(1.2)
    check(activations(commands()).isEmpty, "and the click's one-second command is cancelled, so it can't undo that switch")
    activated(store, tab: 4, seq: 3, at: nowMilliseconds())
    check(highlighted(store) == 4, "later reports follow Safari too")
}

withPresser { store, presses, commands in
    // The same, without the tab-bar press: the extension's command is already out and nothing is waiting.
    click(store, tab: 3)
    presses()[0].finish(.fallback("the window has no tab bar"))
    activated(store, tab: 1, seq: 2, at: nowMilliseconds())
    check(highlighted(store) == 1, "after the extension's command is sent, Safari moving on still moves the highlight")
}

withPresser { store, presses, commands in
    // A report from before the click describes a switch the click didn't make, even for the very
    // tab that was clicked: it doesn't answer the click, so the one-second command stays.
    let earlier = nowMilliseconds() - 50
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: earlier)
    check(highlighted(store) == 3, "a report from before the click for the clicked tab leaves the highlight there")
    wait(1.2)
    check(snapshotRequests(commands()) == 1, "but doesn't count as Safari confirming the click, so Safari is asked where it is")
}

withPresser { store, presses, commands in
    // ...and a report from before the click for another tab doesn't undo the click's highlight.
    let earlier = nowMilliseconds() - 50
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 2, seq: 2, at: earlier)
    check(highlighted(store) == 3, "a report from before the click for another tab doesn't move the highlight back")
    wait(1.2)
    check(snapshotRequests(commands()) == 1, "and the click is still being waited for")
}

withPresser { store, presses, commands in
    // Two quick clicks. The report for the first can reach the app after the second click even
    // though the extension stamped it a moment after it, because the stamp is when its page ran
    // the event, not when Safari switched. The first click's tab is still its own switch.
    click(store, tab: 2)
    click(store, tab: 4)
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    check(highlighted(store) == 4, "a late report for an earlier click's tab doesn't move the highlight back")
    presses()[1].finish(.pressed(milliseconds: 4))
    activated(store, tab: 4, seq: 3, at: nowMilliseconds())
    wait(1.2)
    check(activations(commands()).isEmpty, "and the second click is confirmed by its own report")
}

withPresser { store, presses, commands in
    // Reports without a stamp (an extension page from before this change) keep working as before.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 2, seq: 2)
    check(highlighted(store) == 3, "an unstamped report for another tab is taken as an earlier click's")
    activated(store, tab: 3, seq: 3)
    wait(1.2)
    check(activations(commands()).isEmpty, "an unstamped report for the clicked tab confirms it")
}

// MARK: - Snapshots from before the click (#19 item 2)
//
// The extension stamps each snapshot with the time its build started (`startedAt`). One started
// before the click asked for its switch shows the state the click is about to change.

do {
    // The blink in the issue: a snapshot started just before the click arrives just after it.
    let (store, _) = makeStore()
    let earlier = nowMilliseconds() - 50
    click(store, tab: 3)
    send(store, snapshotObject(seq: 2, active: 1, startedAt: earlier))
    check(highlighted(store) == 3, "a snapshot started before the click doesn't move the highlight back to the old tab")
    activated(store, tab: 3, seq: 3, at: nowMilliseconds())
    check(highlighted(store) == 3, "and the report for the clicked tab confirms it")
}

withPresser { store, presses, commands in
    // It also doesn't stand for Safari having made the switch.
    let earlier = nowMilliseconds() - 50
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    send(store, snapshotObject(seq: 2, active: 3, startedAt: earlier))
    check(highlighted(store) == 3, "a snapshot started before the click that shows the clicked tab leaves the highlight there")
    wait(1.2)
    check(snapshotRequests(commands()) == 1, "but it isn't Safari's answer to the click, so Safari is asked where it is")
}

withPresser { store, presses, commands in
    // A snapshot started after the click is believed, and one that shows the clicked tab confirms it.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    send(store, snapshotObject(seq: 2, active: 3, startedAt: nowMilliseconds()))
    wait(1.2)
    check(activations(commands()).isEmpty, "a snapshot started after the click that shows the clicked tab confirms it")
}

do {
    // A snapshot started before the click shows the state the click replaced, however late it arrives (#22 item 3).
    let (store, _) = makeStore()
    let earlier = nowMilliseconds() - 50
    click(store, tab: 3)
    wait(1.1)
    send(store, snapshotObject(seq: 2, active: 1, startedAt: earlier))
    check(highlighted(store) == 3, "even after the first second, a snapshot started before the click doesn't move the highlight")
    send(store, snapshotObject(seq: 3, active: 1, startedAt: nowMilliseconds()))
    check(highlighted(store) == 1, "but one started after it, once the click is no longer waited for, shows where Safari is")
}

do {
    // A snapshot without a stamp (an extension page from before this change) is applied as before.
    let (store, _) = makeStore()
    click(store, tab: 3)
    send(store, snapshotObject(seq: 2, active: 1))
    check(highlighted(store) == 1, "an unstamped snapshot is believed")
}

do {
    // A snapshot for another window or profile has nothing to say about this click.
    let (store, _) = makeStore()
    let earlier = nowMilliseconds() - 50
    click(store, tab: 3)
    var other = snapshotObject(seq: 1, active: 2, startedAt: earlier)
    other["instance"] = "other-instance"
    other["profile"] = "OTHER-PROFILE"
    send(store, other)
    check(highlighted(store) == 3, "a snapshot of another extension instance doesn't touch this click's highlight")
    check(store.snapshots["other-instance"]?.windows.first?.tabs.first(where: \.active)?.id == 2, "and is applied as it is")
}

do {
    // A report held back because a click is waiting for another tab mustn't come back through a
    // snapshot that was started before the report.
    let (store, _) = makeStore()
    click(store, tab: 2)
    click(store, tab: 3)
    activated(store, tab: 2, seq: 5, at: nowMilliseconds())
    check(highlighted(store) == 3, "the earlier click's report is held back")
    send(store, snapshotObject(seq: 4, active: 3, startedAt: nowMilliseconds()))
    check(highlighted(store) == 3, "and a snapshot started before that report doesn't bring it back")
}

// MARK: - What the live test of the branch found (#20)

withPresser { store, presses, commands in
    // Item 3: under load the extension's reports come seconds late. Two clicks 1.2 s apart, both
    // pressed, no report in time: the first click's one-second command used to be sent, run
    // after the second click, and put Safari back on the first tab.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    wait(1.2)
    click(store, tab: 4)
    presses()[1].finish(.pressed(milliseconds: 4))
    wait(1.2)
    check(activations(commands()).isEmpty, "no command is ever sent for a click whose press worked, so none can run late and undo a newer click")
}

withPresser { store, presses, commands in
    // ...and when Safari's report finally arrives, it is believed as before.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    wait(1.2)
    activated(store, tab: 3, seq: 2, at: nowMilliseconds() - 1000)
    check(highlighted(store) == 3, "a late report for the clicked tab keeps the highlight there")
}

do {
    // Item 4: a snapshot that started after the click but before Safari switched shows the old tab.
    let (store, _) = makeStore()
    click(store, tab: 3)
    send(store, snapshotObject(seq: 2, active: 1, startedAt: nowMilliseconds()))
    check(highlighted(store) == 3, "a snapshot started after the click that still shows the old tab doesn't move the highlight")
    send(store, snapshotObject(seq: 3, active: 1, startedAt: nowMilliseconds()))
    check(highlighted(store) == 3, "nor does the next one while the click is waiting")
    activated(store, tab: 3, seq: 4, at: nowMilliseconds())
    check(highlighted(store) == 3, "and Safari's report for the clicked tab settles it")
    send(store, snapshotObject(seq: 5, active: 3, startedAt: nowMilliseconds()))
    check(highlighted(store) == 3, "with nothing left to hold back")
}

do {
    // The same without Accessibility: a click while another app is in front makes Safari take
    // focus, which sends a snapshot at once.
    let (store, commands) = makeStore()
    click(store, tab: 2)
    send(store, snapshotObject(seq: 2, active: 1, startedAt: nowMilliseconds()))
    check(highlighted(store) == 2, "a snapshot sent by Safari coming forward doesn't blink the highlight back")
    wait(1.2)
    check(snapshotRequests(commands()) == 1, "if Safari never confirms, it is asked where it is")
    send(store, snapshotObject(seq: 3, active: 1, startedAt: nowMilliseconds()))
    check(highlighted(store) == 1, "and the answer is believed")
}

do {
    // A snapshot may not hold the highlight on a tab that is gone.
    let (store, _) = makeStore()
    click(store, tab: 3)
    send(store, snapshotObject(seq: 2, active: 1, tabs: [1, 2, 4], startedAt: nowMilliseconds()))
    check(highlighted(store) == 1, "a snapshot without the clicked tab (closed meanwhile) is believed")
    activated(store, tab: 2, seq: 3, at: nowMilliseconds())
    check(highlighted(store) == 2, "and the closed tab's click isn't waited for any longer")
}

do {
    // Safari moving on after the click still wins: its report arrives ahead of the snapshot, and
    // ends the wait.
    let (store, _) = makeStore()
    click(store, tab: 3)
    wait(0.1)
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    check(highlighted(store) == 2, "Safari's own report of another tab moves the highlight")
    send(store, snapshotObject(seq: 3, active: 2, startedAt: nowMilliseconds()))
    check(highlighted(store) == 2, "and the snapshot after it agrees")
}

withPresser { store, presses, commands in
    // Item 5: two tabs clicked in turn, every report arriving late (under load, the extension's
    // page runs its listener seconds after Safari switched). A report that belongs to an earlier
    // click mustn't confirm a later click on the same tab, or move the highlight off the newest.
    click(store, tab: 3)    // A
    click(store, tab: 2)    // B
    click(store, tab: 3)    // A again
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())    // the first click on A
    click(store, tab: 2)    // B again
    check(highlighted(store) == 2, "the newest click holds the highlight")
    activated(store, tab: 2, seq: 3, at: nowMilliseconds())    // the first click on B
    check(highlighted(store) == 2, "a late report for an earlier click on the newest tab doesn't confirm it")
    activated(store, tab: 3, seq: 4, at: nowMilliseconds())    // the second click on A
    check(highlighted(store) == 2, "a late report for an earlier click on the other tab doesn't move the highlight (no \"Safari switched to another tab\")")
    activated(store, tab: 2, seq: 5, at: nowMilliseconds())    // the second click on B
    check(highlighted(store) == 2, "the newest click's own report confirms it")
    presses()[3].finish(.pressed(milliseconds: 4))
    wait(1.2)
    check(activations(commands()).isEmpty && snapshotRequests(commands()) == 0, "and nothing is sent once everything is confirmed")
}

withPresser { store, presses, commands in
    // Item 5, the case from the issue: the first click on A's report arrives and is taken for the
    // second click's own; the second click's report then arrives after the click on B.
    click(store, tab: 3)    // A
    click(store, tab: 2)    // B
    click(store, tab: 3)    // A again
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())    // belongs to the first click on A
    click(store, tab: 2)    // B again
    activated(store, tab: 3, seq: 3, at: nowMilliseconds())    // belongs to the second click on A
    check(highlighted(store) == 2, "the second click on A's report, arriving after the click on B, isn't Safari moving on")
}

withPresser { store, presses, commands in
    // Reports for tabs the sidebar asked for are matched one to one with its clicks, so a second
    // report for a tab it asked for once really is Safari moving on.
    click(store, tab: 3)
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    click(store, tab: 2)
    activated(store, tab: 3, seq: 3, at: nowMilliseconds())
    check(highlighted(store) == 3, "a report for a tab clicked once, already answered, is Safari going there itself")
}

withPresser { store, presses, commands in
    // The wait for a click is one second, but the click is remembered much longer: the extension
    // can be that late.
    click(store, tab: 3)
    wait(1.2)
    click(store, tab: 2)
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    check(highlighted(store) == 2, "a report that fits a click made a second ago is still its answer, not Safari moving on")
}

withPresser { store, presses, commands in
    // Item 6, as decided by Safari (#22 item 1): the sidebar's highlight can be wrong, so a click
    // on the tab it shows as active is asked of Safari too. Safari's own tab bar does nothing for
    // the tab that's already selected, and neither does this.
    click(store, tab: 1)
    check(presses().count == 1, "a click on the tab shown as active still asks the tab bar, because the highlight can be wrong")
    check(commands().isEmpty, "and sends nothing yet")
    presses()[0].finish(.alreadySelected)
    check(commands().isEmpty, "Safari already shows the tab: nothing is sent")
    check(highlighted(store) == 1, "and the highlight stays on it")
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    check(highlighted(store) == 2, "nothing is waited for, so Safari's next switch moves the highlight")
    wait(1.2)
    check(commands().isEmpty, "and nothing follows a second later: no snapshot request, no command")
}

withPresser { store, presses, commands in
    // The case from the retest: the highlight went back to tab 1 while Safari showed tab 3. The
    // click on tab 1 used to do nothing at all.
    click(store, tab: 1)
    presses()[0].finish(.pressed(milliseconds: 4))
    check(commands().isEmpty, "a click on the tab shown as active is pressed when Safari isn't on it")
    activated(store, tab: 1, seq: 2, at: nowMilliseconds())
    wait(1.2)
    check(commands().isEmpty && highlighted(store) == 1, "and Safari's report settles it as for any click")
}

withPresser { store, presses, commands in
    // The highlight is on tab 3, Safari is on tab 1, and tab 1 is clicked: that is a switch the sidebar
    // didn't know it needed. If Safari says it's already there, the highlight just corrects itself.
    send(store, snapshotObject(seq: 5, active: 3))
    click(store, tab: 1)
    check(highlighted(store) == 1, "the highlight moves to the clicked tab")
    presses()[0].finish(.alreadySelected)
    check(highlighted(store) == 1 && commands().isEmpty, "and stays there when Safari is already on it")
    wait(1.2)
    check(commands().isEmpty, "with no check a second later either")
}

withPresser { store, presses, commands in
    // The press can't be made for a tab shown as active: the extension's command is the fallback, and
    // for a tab Safari is already on it does no harm.
    click(store, tab: 1)
    presses()[0].finish(.fallback("the window has no tab bar"))
    check(activations(commands()) == [1], "the fallback command is sent for the tab shown as active too")
}

withPresser { store, presses, commands in
    // The answer for a click that a newer click replaced is dropped like any other late answer.
    click(store, tab: 1)
    click(store, tab: 3)
    presses()[0].finish(.alreadySelected)
    check(highlighted(store) == 3, "the older click's answer doesn't move the highlight back")
    presses()[1].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    wait(1.2)
    check(commands().isEmpty, "and the newer click is still confirmed by its own report")
}

// MARK: - Late messages after a click was confirmed (#22 item 2)
//
// Under extreme load the extension runs its listeners seconds late, so reports of old clicks arrive after
// a newer click was confirmed, and look like Safari moving on by itself. Safari's tab bar, read through
// Accessibility, stays fast: a message that would move the highlight off the clicked tab asks it.

withPresser(reading: true) { store, presses, commands in
    // The retest: click 3, then 2; 2 is confirmed; then the late report for the first click arrives.
    click(store, tab: 3)
    click(store, tab: 2)
    presses()[1].finish(.pressed(milliseconds: 4))
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    check(highlighted(store) == 2, "the newer click is confirmed")
    activated(store, tab: 3, seq: 3, at: nowMilliseconds())
    check(highlighted(store) == 2, "the late report for the replaced click doesn't move the highlight, even with nothing pending")
    check(selectionReads.count == 1, "but a click whose report was lost leaves its ask behind, so Safari is asked what it shows")
    selectionReads[0].finish(.tab(position: 1))
    check(highlighted(store) == 2, "Safari is on tab 2: the report was old")
    wait(1.2)
    check(commands().isEmpty, "and nothing is sent")
}

withPresser(reading: true) { store, presses, commands in
    // A click on tab 3 whose report was lost (its ask is still remembered), and tab 3 later is where Safari goes by itself.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    click(store, tab: 2)
    presses()[1].finish(.pressed(milliseconds: 4))
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    activated(store, tab: 3, seq: 3, at: nowMilliseconds())
    check(highlighted(store) == 2, "it can't be told from the late report of the click on tab 3, so the highlight waits")
    selectionReads[0].finish(.tab(position: 2))
    check(highlighted(store) == 3, "until Safari says it is on tab 3")
}

withPresser(reading: true) { store, presses, commands in
    // ...and when Safari can't say, such a report stays held back (it most likely answers an old click).
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    click(store, tab: 2)
    presses()[1].finish(.pressed(milliseconds: 4))
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    activated(store, tab: 3, seq: 3, at: nowMilliseconds())
    selectionReads[0].finish(.unknown("2 buttons for 4 tabs"))
    check(highlighted(store) == 2, "an answer of \"can't tell\" leaves it held back")
    send(store, snapshotObject(seq: 4, active: 3, startedAt: nowMilliseconds()))
    selectionReads.last?.finish(.unknown("2 buttons for 4 tabs"))
    check(highlighted(store) == 3, "and the next snapshot, started after the click, shows where Safari is")
}

withPresser(reading: true) { store, presses, commands in
    // A report that answers no click the sidebar remembers (the ask expired), after the click was confirmed.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    activated(store, tab: 4, seq: 3, at: nowMilliseconds())
    check(highlighted(store) == 3, "a report of a switch to another tab doesn't move the highlight at once")
    check(selectionReads.count == 1, "it asks Safari's tab bar which tab is selected")
    check(selectionReads.first?.titles.compactMap { $0 } == ["Tab 1", "Tab 2", "Tab 3", "Tab 4"], "with the titles of the window's tabs")
    selectionReads[0].finish(.tab(position: 2))
    check(highlighted(store) == 3, "Safari is on the clicked tab: the highlight stays, as the late report was old")
    activated(store, tab: 4, seq: 4, at: nowMilliseconds())
    selectionReads[1].finish(.tab(position: 3))
    check(highlighted(store) == 4, "when Safari really did move on, the highlight follows its answer")
    wait(1.2)
    check(commands().isEmpty, "and nothing was sent")
}

withPresser(reading: true) { store, presses, commands in
    // Safari can't say: the report is taken as it was before the check existed.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    activated(store, tab: 4, seq: 3, at: nowMilliseconds())
    selectionReads[0].finish(.unknown("2 buttons for 4 tabs"))
    check(highlighted(store) == 4, "when the tab bar can't be mapped to the tabs, the report moves the highlight after all")
    send(store, snapshotObject(seq: 4, active: 2))
    check(highlighted(store) == 2, "and the sidebar follows Safari from there")
}

withPresser(reading: true) { store, presses, commands in
    // Only the newest word counts: a click or a report since the question makes its answer old.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    activated(store, tab: 4, seq: 3, at: nowMilliseconds())
    click(store, tab: 2)
    selectionReads[0].finish(.tab(position: 3))
    check(highlighted(store) == 2, "an answer that comes after a newer click is dropped")
    presses()[1].finish(.pressed(milliseconds: 4))
    activated(store, tab: 2, seq: 4, at: nowMilliseconds())

    activated(store, tab: 4, seq: 5, at: nowMilliseconds())
    let first = selectionReads.count - 1
    activated(store, tab: 1, seq: 6, at: nowMilliseconds())
    selectionReads[first].finish(.tab(position: 3))
    check(highlighted(store) == 2, "and so is one that comes after a newer report")
    selectionReads[first + 1].finish(.tab(position: 0))
    check(highlighted(store) == 1, "the newest report's own answer is used")
}

withPresser(reading: true) { store, presses, commands in
    // A report stamped before the sidebar put the window on its tab describes a state it has replaced.
    let earlier = nowMilliseconds() - 50
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    activated(store, tab: 2, seq: 3, at: earlier)
    check(highlighted(store) == 3, "a report from before the click doesn't move the highlight")
    check(selectionReads.isEmpty, "and needs no question: it is older than what the sidebar knows")
}

withPresser(reading: true) { store, presses, commands in
    // Item 1's pending click, answered by Safari instead of the extension: Safari moved on after the press.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    wait(0.1)
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    check(highlighted(store) == 3 && selectionReads.count == 1, "Safari seems to have moved on after the click: the tab bar is asked first")
    selectionReads[0].finish(.tab(position: 1))
    check(highlighted(store) == 2, "it says tab 2, and the highlight goes there")
    wait(1.2)
    check(commands().isEmpty, "the click isn't waited for any more: no snapshot request")
}

withPresser(reading: true) { store, presses, commands in
    // ...or Safari is on the clicked tab after all, and the report was old.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    wait(0.1)
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    selectionReads[0].finish(.tab(position: 2))
    check(highlighted(store) == 3, "the highlight stays on the clicked tab")
    wait(1.2)
    check(commands().isEmpty, "and Safari's answer was the confirmation, so nothing is asked a second later")
}

withPresser(reading: true) { store, presses, commands in
    // The press fell back and the extension's command is on its way: Safari is still on the old tab,
    // so the tab bar says that, and the highlight must not go back to it.
    click(store, tab: 3)
    presses()[0].finish(.fallback("the window has no tab bar"))
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    selectionReads[0].finish(.tab(position: 0))
    check(highlighted(store) == 3, "while the extension's command is on its way, the old tab is not where the click is going")
    activated(store, tab: 3, seq: 3, at: nowMilliseconds())
    check(highlighted(store) == 3, "and the command's own report confirms it")
    wait(1.2)
    check(snapshotRequests(commands()) == 0, "with nothing asked a second later")
}

do {
    // Another window than the one the sidebar shows can't be read from the docked window's tab bar.
    var object = snapshotObject(seq: 5, active: 1)
    var windows = object["windows"] as! [[String: Any]]
    windows.append(["id": 2, "focused": false, "incognito": false, "tabs": [tab(10, active: true, windowId: 2), tab(11, windowId: 2), tab(12, windowId: 2)]])
    object["windows"] = windows
    withPresser(reading: true) { store, presses, commands in
        send(store, object)
        click(store, tab: 11)
        func report(tab id: Int, seq: Int) {
            send(store, ["type": "activated", "instance": instance, "windowId": 2, "tabId": id, "seq": seq, "at": nowMilliseconds()])
        }
        report(tab: 11, seq: 6)
        report(tab: 12, seq: 7)
        check(selectionReads.isEmpty, "nothing is read for a window the sidebar isn't docked to")
        let other = store.snapshots[instance]?.windows.first(where: { $0.id == 2 })?.tabs.first(where: \.active)?.id
        check(other == 12, "its report is taken as it always was")
    }
}

// MARK: - Old snapshots, and a one-second check that can't be starved (#22 item 3)
//
// Under load a snapshot arrives seconds after the extension started building it. Once the click is
// confirmed nothing holds the highlight against it, and it used to be believed.

withPresser(reading: true) { store, presses, commands in
    // The first second is over, the click was confirmed, and a snapshot started before the click arrives.
    let earlier = nowMilliseconds() - 50
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    wait(1.1)
    send(store, snapshotObject(seq: 3, active: 1, startedAt: earlier))
    check(highlighted(store) == 3, "a snapshot started before the click doesn't move the highlight, even after the click was confirmed")
    check(selectionReads.isEmpty, "it is older than what the sidebar knows, so Safari isn't asked")
    send(store, snapshotObject(seq: 4, active: 2, tabs: [1, 2, 4], startedAt: earlier))
    check(highlighted(store) == 2, "unless the clicked tab is gone from the window: then the snapshot is believed")
}

withPresser(reading: true) { store, presses, commands in
    // A snapshot started after the click that shows another tab: right, or built before the switch took effect.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    wait(1.1)
    send(store, snapshotObject(seq: 3, active: 1, startedAt: nowMilliseconds()))
    check(highlighted(store) == 3, "a snapshot that shows another tab doesn't move the highlight by itself")
    check(selectionReads.count == 1, "it asks Safari's tab bar which tab is selected")
    selectionReads[0].finish(.tab(position: 2))
    check(highlighted(store) == 3, "Safari is on the clicked tab: the snapshot was wrong")
    send(store, snapshotObject(seq: 4, active: 1, startedAt: nowMilliseconds()))
    selectionReads[1].finish(.tab(position: 0))
    check(highlighted(store) == 1, "when Safari is on the other tab, the highlight goes there")
    send(store, snapshotObject(seq: 5, active: 1, startedAt: nowMilliseconds()))
    check(highlighted(store) == 1 && selectionReads.count == 2, "and a snapshot that agrees with it needs no question")
}

withPresser(reading: true) { store, presses, commands in
    // Safari's answer is also the anchor from then on: a snapshot older than the answer is old.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    wait(1.1)
    let before = nowMilliseconds()
    wait(0.05)
    send(store, snapshotObject(seq: 3, active: 1, startedAt: nowMilliseconds()))
    selectionReads[0].finish(.tab(position: 0))
    check(highlighted(store) == 1, "Safari moved on")
    send(store, snapshotObject(seq: 4, active: 3, startedAt: before))
    check(highlighted(store) == 1, "a snapshot started before that answer doesn't take the highlight back to the clicked tab")
    check(selectionReads.count == 1, "and needs no question")
}

withPresser(reading: true) { store, presses, commands in
    // The answer is dropped if a click has come since.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    wait(1.1)
    send(store, snapshotObject(seq: 3, active: 1, startedAt: nowMilliseconds()))
    click(store, tab: 4)
    selectionReads[0].finish(.tab(position: 0))
    check(highlighted(store) == 4, "an answer that arrives after a newer click doesn't move the highlight")
}

withPresser(reading: true) { store, presses, commands in
    // Safari can't say, and the click is long confirmed: the snapshot is believed.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    wait(1.1)
    send(store, snapshotObject(seq: 3, active: 1, startedAt: nowMilliseconds()))
    selectionReads[0].finish(.unknown("2 buttons for 4 tabs"))
    check(highlighted(store) == 1, "when the tab bar can't be mapped to the tabs, the snapshot is taken as before")
}

withPresser(reading: true) { store, presses, commands in
    // While the click is still waited for, a snapshot that can't be checked keeps the highlight on the clicked tab.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    send(store, snapshotObject(seq: 2, active: 1, startedAt: nowMilliseconds()))
    selectionReads[0].finish(.unknown("Safari didn't answer in time"))
    check(highlighted(store) == 3, "within the first second, a snapshot that Safari's tab bar can't settle doesn't move the highlight either")
}

withPresser(reading: true) { store, presses, commands in
    // The one-second check asks the tab bar as well as the extension, and settles the highlight from it.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    wait(1.2)
    check(snapshotRequests(commands()) == 1, "the extension is still asked for a snapshot")
    check(selectionReads.count == 1, "and so is Safari's tab bar")
    selectionReads[0].finish(.tab(position: 2))
    check(highlighted(store) == 3, "Safari is on the clicked tab: the highlight stays")
    activated(store, tab: 2, seq: 2, at: nowMilliseconds())
    check(highlighted(store) == 3 && selectionReads.count == 2, "and the click counts as confirmed: a report of another tab is then checked like any")
}

withPresser(reading: true) { store, presses, commands in
    // The press was acknowledged but Safari didn't switch (or moved on) and the starved extension says nothing.
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    wait(1.2)
    selectionReads[0].finish(.tab(position: 0))
    check(highlighted(store) == 1, "Safari is on another tab: the highlight goes back there, without waiting for the extension")
    check(activations(commands()).isEmpty, "and no command is sent")
}

withPresser(reading: true) { store, presses, commands in
    // A click on the tab the highlight is on, Safari being elsewhere, then a lost report: the next click still presses.
    send(store, snapshotObject(seq: 5, active: 3))
    click(store, tab: 1)
    presses()[0].finish(.pressed(milliseconds: 4))
    wait(1.2)
    selectionReads[0].finish(.tab(position: 2))
    check(highlighted(store) == 3, "Safari stayed on tab 3: the highlight returns to it")
    click(store, tab: 3)
    check(presses().count == 2, "and a click on tab 3 is still looked into rather than ignored")
}

// MARK: - Fixes found alongside (#21)

/// A snapshot of windows whose active tabs have these titles; `focused` is the window id Safari says has focus.
func windowsSnapshot(seq: Int, focused: Int, _ windows: [(id: Int, activeTitle: String, incognito: Bool)]) -> [String: Any] {
    ["type": "snapshot", "instance": instance, "seq": seq, "focusedWindowId": focused, "lastFocusedWindowId": focused,
     "focusChangedAt": 1.0,
     "windows": windows.map { window -> [String: Any] in
        ["id": window.id, "focused": window.id == focused, "incognito": window.incognito,
         "tabs": [["id": window.id * 100, "windowId": window.id, "index": 0, "title": window.activeTitle,
                   "url": "https://example.com/\(window.id)", "active": true, "pinned": false, "audible": false,
                   "muted": false, "loading": false] as [String: Any]]]
     }]
}

do {
    // Item 3: Safari titles a window in a profile "<profile> — <page title>".
    let (store, commands) = makeStore(active: 2)
    store.dockedWindowTitle = "Tab 2"
    check(snapshotRequests(commands()) == 0, "a window titled like its page is known")
    store.dockedWindowTitle = "Personal — Tab 2"
    check(snapshotRequests(commands()) == 0, "so is one titled with its profile's name in front")
    store.dockedWindowTitle = "Personal — Something else"
    check(snapshotRequests(commands()) == 0, "a title that fits no window doesn't ask at once: the extension's report may be on its way (#82)")
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotRequests(commands()) == 1, "but once it has fitted nothing for a while, it asks for a snapshot")
}

do {
    // #22 item 4: a window opened while Safari wasn't the active app. The extension's focus report still
    // names the other window, and the title the store held was the new window's before its page loaded.
    // Once the store follows the window's title, the right window is listed.
    let (store, commands) = makeStore()
    send(store, windowsSnapshot(seq: 5, focused: 1, [(1, "Test tab 29", false), (2, "Test tab 30", false)]))
    store.dockedWindowTitle = "Personal — Untitled"
    check(store.currentWindow?.window.id == 1, "with a title that fits no window, the window the extension focused is listed")
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotRequests(commands()) == 1, "and Safari is asked for a snapshot")
    store.dockedWindowTitle = "Personal — Test tab 30"
    check(store.currentWindow?.window.id == 2, "as soon as the docked window's title is updated, its own window is listed")
}

do {
    // The same page title in two windows, in a profile window and one without: the docked window's title picks.
    let (store, _) = makeStore()
    send(store, windowsSnapshot(seq: 5, focused: 2, [(1, "Docs — Intro", false), (2, "Intro", false)]))
    check(store.currentWindow?.window.id == 2, "the focused window is shown to begin with")
    store.dockedWindowTitle = "Docs — Intro"
    check(store.currentWindow?.window.id == 1, "a page title that itself contains \" — \" matches its window exactly, not the one it ends with")
    store.dockedWindowTitle = "Personal — Docs — Intro"
    check(store.currentWindow?.window.id == 1, "with a profile name in front, the window whose title is longest and fits is the one")
    store.dockedWindowTitle = "Personal — Intro"
    check(store.currentWindow?.window.id == 2, "and \"Intro\" in that profile is the other window")
}

do {
    // A title that only ends the same way isn't a match without the separator.
    let (store, commands) = makeStore()
    send(store, windowsSnapshot(seq: 5, focused: 1, [(1, "Home", false)]))
    store.dockedWindowTitle = "My Home"
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotRequests(commands()) == 1, "\"My Home\" is not the window titled \"Home\"")
}

do {
    // Private windows keep their rule: the page title is somewhere in the title.
    let (store, commands) = makeStore()
    send(store, windowsSnapshot(seq: 5, focused: 1, [(1, "Apple", true)]))
    store.dockedWindowTitle = "Apple, Private Browsing"
    check(snapshotRequests(commands()) == 0, "a private window's title only has to contain the page title")
}

// MARK: - Focus moving to another profile's window (#36)

/// A snapshot from extension copy `copy` (of profile `profile`; the default profile's copy sends none) with one
/// window, whose active tab is titled `title`. `focused` says whether that window has focus, as of `at`
/// (`focusChangedAt`). A copy that loses focus to another profile's window reports none.
func copySnapshot(_ copy: String, profile: String?, seq: Int, window: Int, title: String, focused: Bool, at: Double) -> [String: Any] {
    var object: [String: Any] = [
        "type": "snapshot", "instance": copy, "seq": seq,
        "focusedWindowId": focused ? window : -1, "lastFocusedWindowId": window, "focusChangedAt": at,
        "windows": [["id": window, "focused": focused, "incognito": false,
                     "tabs": [["id": window * 100, "windowId": window, "index": 0, "title": title,
                               "url": "https://example.com/\(window)", "active": true, "pinned": false, "audible": false,
                               "muted": false, "loading": false] as [String: Any]]]],
    ]
    if let profile { object["profile"] = profile }
    return object
}

let workProfile = "WWWWWWWW-0000-0000-0000-000000000000"

/// A store with no extension copy yet (makeStore's has one, whose window has focus).
func storeWithoutCopies() -> TabStore {
    storeCount += 1
    let store = TabStore(stateURL: stateFolder.appending(path: "state-\(storeCount).json"))
    store.openSafari = { _ in safariOpens += 1 }
    return store
}

do {
    // A (the default profile's copy) had focus; it moves to B's window (Work). B reports the gain, then A
    // reports the loss, with a newer time.
    let store = storeWithoutCopies()
    send(store, copySnapshot("A", profile: nil, seq: 1, window: 1, title: "Mail", focused: true, at: 100))
    send(store, copySnapshot("B", profile: workProfile, seq: 1, window: 7, title: "Docs", focused: false, at: 50))
    store.dockedWindowTitle = nil
    check(store.currentWindow?.instance == "A", "A's window has focus to begin with")
    send(store, copySnapshot("B", profile: workProfile, seq: 2, window: 7, title: "Docs", focused: true, at: 200))
    send(store, copySnapshot("A", profile: nil, seq: 2, window: 1, title: "Mail", focused: false, at: 201))
    check(store.currentWindow?.instance == "B", "A losing focus after B gained it: B's window is shown")
}

do {
    // The same reports in the other order: A's loss arrives first, then B's gain.
    let store = storeWithoutCopies()
    send(store, copySnapshot("A", profile: nil, seq: 1, window: 1, title: "Mail", focused: true, at: 100))
    send(store, copySnapshot("B", profile: workProfile, seq: 1, window: 7, title: "Docs", focused: false, at: 50))
    store.dockedWindowTitle = nil
    send(store, copySnapshot("A", profile: nil, seq: 2, window: 1, title: "Mail", focused: false, at: 201))
    send(store, copySnapshot("B", profile: workProfile, seq: 2, window: 7, title: "Docs", focused: true, at: 200))
    check(store.currentWindow?.instance == "B", "B gaining focus after A reported losing it: B's window is shown")

    // Both still claim focus (A's loss not in yet): the newer focus change wins.
    send(store, copySnapshot("A", profile: nil, seq: 3, window: 1, title: "Mail", focused: true, at: 300))
    check(store.currentWindow?.instance == "A", "of two copies with a focused window, the newer focus change")
    // Safari in the background: no copy has a focused window, and the one that lost focus last decides, as before.
    send(store, copySnapshot("A", profile: nil, seq: 4, window: 1, title: "Mail", focused: false, at: 400))
    send(store, copySnapshot("B", profile: workProfile, seq: 3, window: 7, title: "Docs", focused: false, at: 350))
    check(store.currentWindow?.instance == "A", "no copy with a focused window: the newest focus change's last focused window")
}

do {
    // B's gain hasn't arrived, but the docked window's toolbar says it's in Work: Work's copy is used.
    let store = storeWithoutCopies()
    send(store, copySnapshot("A", profile: nil, seq: 1, window: 1, title: "Mail", focused: false, at: 201))
    send(store, copySnapshot("B", profile: workProfile, seq: 1, window: 7, title: "Docs", focused: false, at: 50))
    store.dockedWindowTitle = nil
    // SafariProfiles counts the docked profile's windows as soon as it knows the profile (#57): one each here.
    store.dockedLikeWindowCount = 1
    check(store.currentWindow?.instance == "A", "without the docked window's profile, A (the newest report) is shown")
    store.dockedWindowProfile = workProfile
    check(store.currentWindow?.instance == "B", "with it, Work's copy is shown")
    send(store, copySnapshot("A", profile: nil, seq: 2, window: 1, title: "Mail", focused: true, at: 300))
    check(store.currentWindow?.instance == "B", "even while A still claims focus")
    store.dockedWindowProfile = "default"
    check(store.currentWindow?.instance == "A", "the default profile's copy is the one that sends no profile")
    store.dockedWindowProfile = "XXXXXXXX-0000-0000-0000-000000000000"
    // #57 changed this on purpose: the focus reports used to decide, showing another profile's window.
    check(store.currentWindow == nil && store.shownContent == .placeholder(nil),
          "a profile with no live copy (Side Tabs off there): no other profile's window, and the placeholder with no lists")
    store.dockedWindowProfile = nil
    check(store.currentWindow?.instance == "A", "and in a private window, too")
}

do {
    // The docked window's title fits another profile's window: once the docked window's profile is known, only
    // its copy's windows can be the docked one.
    let store = storeWithoutCopies()
    send(store, copySnapshot("A", profile: nil, seq: 1, window: 1, title: "Google", focused: true, at: 300))
    send(store, copySnapshot("B", profile: workProfile, seq: 1, window: 7, title: "Mail", focused: false, at: 200))
    store.dockedWindowTitle = "Work — Google"
    store.dockedLikeWindowCount = 1
    check(store.currentWindow?.instance == "A", "without the profile, the title picks A's Google window")
    store.dockedWindowProfile = workProfile
    check(store.currentWindow?.instance == "B", "with it, A's window on the same page isn't taken")

    // Two profiles named alike, on the same page: the title fits both, the docked window's profile decides.
    send(store, copySnapshot("B", profile: workProfile, seq: 2, window: 7, title: "Google", focused: false, at: 200))
    store.dockedWindowTitle = "Personal — Google"
    check(store.currentWindow?.instance == "B", "two windows on the same page: the docked profile's")
    store.dockedWindowProfile = "default"
    check(store.currentWindow?.instance == "A", "and the other way round")
}

// MARK: - A docked window its profile's copy can't see (#41)

/// A snapshot from copy `copy` with these windows, each with tabs titled as given (the first active unless
/// `active` says otherwise). `focused` is the focused window's id, or -1.
func windowsOf(_ copy: String, profile: String?, seq: Int, focused: Int = -1, at: Double = 100,
               _ windows: [(id: Int, tabs: [String], incognito: Bool)]) -> [String: Any] {
    var object: [String: Any] = [
        "type": "snapshot", "instance": copy, "seq": seq,
        "focusedWindowId": focused, "lastFocusedWindowId": windows.first?.id ?? -1, "focusChangedAt": at,
        "windows": windows.map { window -> [String: Any] in
            ["id": window.id, "focused": window.id == focused, "incognito": window.incognito,
             "tabs": window.tabs.enumerated().map { index, title -> [String: Any] in
                ["id": window.id * 100 + index, "windowId": window.id, "index": index, "title": title,
                 "url": "https://example.com/\(window.id)/\(index)", "active": index == 0, "pinned": false,
                 "audible": false, "muted": false, "loading": false]
             }]
        },
    ]
    if let profile { object["profile"] = profile }
    return object
}

/// A store docked to a Work window titled `title`, settled, with the default profile's copy (A) showing
/// its own focused window.
func dockedToWork(_ title: String, likeWindows: Int? = 1) -> (TabStore, sent: () -> [[String: Any]]) {
    let store = storeWithoutCopies()
    var commands: [[String: Any]] = []
    store.sendCommand = { command, _ in commands.append(command) }
    send(store, windowsOf("A", profile: nil, seq: 1, focused: 1, at: 300, [(1, ["Mail"], false)]))
    store.dockedWindowProfile = workProfile
    store.dockedWindowTitle = title
    store.dockedLikeWindowCount = likeWindows
    store.dockedWindowSettled = true
    return (store, { commands })
}

do {
    // After a reload, Work's copy (B) gets no windows at all, though its window is open and in front.
    let (store, _) = dockedToWork("Work — Docs")
    send(store, windowsOf("B", profile: workProfile, seq: 1, at: 200, []))
    let work = ProfileKey(rawValue: workProfile)
    check(store.unseenDockedWindow == TabStore.UnseenWindow(profile: work, instance: "B"), "Work's copy lists no window: the docked window is unseen")
    check(store.currentWindow == nil, "no other profile's window is shown for it, though A reports a focused one")
    check(store.currentWindowProfile == work && store.currentPinnedList == .pinned(work), "its own profile's Favorites and Pinned are")
    store.dockedWindowSettled = false
    check(store.unseenDockedWindow == nil, "not before it has been open long enough for its copy to report it")
    store.dockedWindowSettled = true

    // The copy starts listing it: the full list comes back at once.
    send(store, windowsOf("B", profile: workProfile, seq: 2, focused: 7, at: 400, [(7, ["Docs"], false)]))
    check(store.unseenDockedWindow == nil && store.currentWindow?.instance == "B" && store.currentWindow?.window.id == 7,
          "once the copy lists the window, its own tabs are shown")
}

do {
    // B sees a window opened after the reload, but not the docked one, which was open before.
    let (store, _) = dockedToWork("Work — Docs", likeWindows: 2)
    send(store, windowsOf("B", profile: workProfile, seq: 1, focused: 8, at: 400, [(8, ["New"], false)]))
    check(store.unseenDockedWindow?.instance == "B" && store.currentWindow == nil, "two Work windows, the copy lists one that isn't this: unseen")
    store.dockedLikeWindowCount = 1
    check(store.unseenDockedWindow == nil, "the copy lists every Work window: only behind on a title")
    store.dockedLikeWindowCount = nil
    check(store.unseenDockedWindow != nil, "without a count, a title that fits none of its windows is unseen")

    // A tab switch in a window the copy can see, before its report: another of its tabs has the title. Two Work windows, so
    // the count alone wouldn't clear it.
    store.dockedLikeWindowCount = 2
    send(store, windowsOf("B", profile: workProfile, seq: 2, focused: 7, at: 500, [(7, ["Docs", "Mail"], false)]))
    store.dockedWindowTitle = "Work — Mail"
    check(store.unseenDockedWindow == nil, "any tab's title fits, not only the active one's: not unseen")
    store.dockedLikeWindowCount = 1
    check(store.currentWindow?.instance == "B", "and with every Work window listed, its focused one shows")
}

do {
    // Work has no live copy (Side Tabs is off there): not unseen; SafariProfiles shows its row to turn it on.
    let (store, _) = dockedToWork("Work — Docs")
    check(store.unseenDockedWindow == nil, "a profile without a live copy isn't unseen")
    store.dockedWindowProfile = nil
    check(store.unseenDockedWindow == nil, "nor a window whose profile isn't known")
}

do {
    // A private window: the default profile's copy is the one that should list it.
    let store = storeWithoutCopies()
    send(store, windowsOf("A", profile: nil, seq: 1, focused: 1, at: 300, [(1, ["Mail"], false)]))
    store.dockedWindowIsPrivate = true
    store.dockedWindowTitle = "Apple, Private Browsing"
    store.dockedLikeWindowCount = 1
    store.dockedWindowSettled = true
    check(store.unseenDockedWindow == TabStore.UnseenWindow(profile: nil, instance: "A"), "the default copy lists no private window: unseen")
    check(store.currentWindow == nil && store.currentWindowProfile == nil, "and the default profile's window isn't shown for it, nor its lists")
    send(store, windowsOf("A", profile: nil, seq: 2, focused: 2, at: 400, [(1, ["Mail"], false), (2, ["Apple"], true)]))
    check(store.unseenDockedWindow == nil && store.currentWindow?.window.id == 2, "once it lists the private window, that's shown")
}

do {
    // A pinned item clicked in an unseen window opens through its profile's copy, in a window it can see.
    let (store, sent) = dockedToWork("Work — Docs", likeWindows: 2)
    send(store, windowsOf("B", profile: workProfile, seq: 1, at: 400, [(8, ["New"], false)]))
    store.open(Bookmark(title: "Docs", url: "https://example.com/docs"))
    let create = sent().last
    check(create?["action"] as? String == "create" && create?["windowId"] as? Int == 8 && create?["focus"] as? Bool == true
          && create?["instance"] as? String == "B", "in Work's window its copy can see, brought forward")

    // And when it sees none, in a new window of the profile.
    let (alone, sentAlone) = dockedToWork("Work — Docs")
    send(alone, windowsOf("B", profile: workProfile, seq: 1, at: 200, []))
    alone.open(Bookmark(title: "Docs", url: "https://example.com/docs"))
    let open = sentAlone().last
    check(open?["action"] as? String == "openWindow" && open?["instance"] as? String == "B" && open?["url"] as? String == "https://example.com/docs",
          "with no window it can see, a new window of the profile")
}

do {
    // Item 2: the icon changes at once, and the snapshot that follows settles it.
    let (store, commands) = makeStore()
    let tab = store.tab(for: TabKey(instance: instance, tabId: 2))!
    store.setMuted(true, tab: tab, instance: instance)
    check(store.tab(for: TabKey(instance: instance, tabId: 2))?.muted == true, "muting shows the muted icon at once")
    check(commands().contains { $0["action"] as? String == "mute" && $0["muted"] as? Bool == true }, "and tells the extension")
    let muted = store.tab(for: TabKey(instance: instance, tabId: 2))!
    store.setMuted(false, tab: muted, instance: instance)
    check(store.tab(for: TabKey(instance: instance, tabId: 2))?.muted == false, "unmuting shows it at once too")
}

// MARK: - A docked window its copy hasn't reported yet (#57)

/// A store docked to Work's window titled `title`, not settled yet (just after Side Tabs starts, say), with the default
/// profile's copy (A) showing its own focused window 1, and Work's lists.
func dockedToUnreportedWork(_ title: String = "Work — Docs", likeWindows: Int? = 1) -> (TabStore, sent: () -> [[String: Any]]) {
    let store = storeWithoutCopies()
    var commands: [[String: Any]] = []
    store.sendCommand = { command, _ in commands.append(command) }
    send(store, windowsOf("A", profile: nil, seq: 1, focused: 1, at: 300, [(1, ["Mail"], false)]))
    store.dockedWindowProfile = workProfile
    store.dockedWindowTitle = title
    store.dockedLikeWindowCount = likeWindows
    return (store, { commands })
}

do {
    // Work's copy (B) is live and lists no window yet; the docked window hasn't settled.
    let (store, _) = dockedToUnreportedWork()
    let work = ProfileKey(rawValue: workProfile)
    send(store, windowsOf("B", profile: workProfile, seq: 1, at: 200, []))
    check(store.unseenDockedWindow == nil, "(not settled: not yet a window its copy can't see)")
    check(store.currentWindow == nil, "no window of another copy, though A reports a focused one")
    check(store.shownContent == .placeholder(work) && store.currentPinnedList == .pinned(work) && store.currentFavoritesList == .favorites(work),
          "Work's lists, with the placeholder for Tabs")
    // The copy reports the window: shown at once, without waiting for it to settle.
    send(store, windowsOf("B", profile: workProfile, seq: 2, focused: 7, at: 400, [(7, ["Docs"], false)]))
    check(store.currentWindow?.instance == "B" && store.currentWindow?.window.id == 7, "once its copy reports it, its tabs show")
    // A title that's behind: the copy lists every Work window, so its focused one is it.
    store.dockedWindowTitle = "Work — Loading"
    check(store.currentWindow?.window.id == 7, "a title its copy is behind on, with every Work window listed: still its window")
}

do {
    // Work's copy can see a newer Work window (8) but not the docked one, which was open before an update.
    let (store, _) = dockedToUnreportedWork(likeWindows: 2)
    send(store, windowsOf("B", profile: workProfile, seq: 1, focused: 8, at: 400, [(8, ["New"], false)]))
    check(store.currentWindow == nil && store.shownContent == .placeholder(ProfileKey(rawValue: workProfile)),
          "the copy lists fewer Work windows than Safari has: the placeholder, not the newer window's tabs")
    store.dockedWindowSettled = true
    check(store.unseenDockedWindow?.instance == "B" && store.shownContent == .unseen(profile: ProfileKey(rawValue: workProfile)),
          "settled: its tabs from the tab bar")
    store.dockedWindowSettled = false
    store.dockedLikeWindowCount = 1
    check(store.currentWindow?.window.id == 8, "one Work window, and the copy lists one: that's it")
}

do {
    // Side Tabs is off in Work: no live copy. Until the turn-on row, the placeholder with no lists.
    let (store, _) = dockedToUnreportedWork()
    check(store.currentWindow == nil && store.shownContent == .placeholder(nil) && store.currentPinnedList == nil,
          "a profile with no live copy: no other profile's tabs, and no lists")
    let id = UUID()
    store.profileToTurnOn = id
    check(store.shownContent == .turnOn(id), "then the row to turn it on")
}

do {
    // A private window the default copy doesn't list (Side Tabs not allowed in private browsing): Work's window was shown.
    let store = storeWithoutCopies()
    send(store, windowsOf("A", profile: nil, seq: 1, focused: 1, at: 300, [(1, ["Mail"], false)]))
    send(store, windowsOf("B", profile: workProfile, seq: 1, focused: 7, at: 400, [(7, ["Docs"], false)]))
    store.dockedWindowIsPrivate = true
    store.dockedWindowTitle = "Apple, Private Browsing"
    store.dockedLikeWindowCount = 1
    check(store.currentWindow == nil && store.shownContent == .placeholder(nil), "a private window not listed: the placeholder")
    check(store.currentPinnedList == nil && store.currentFavoritesList == nil, "and no profile's lists")
    send(store, windowsOf("A", profile: nil, seq: 2, focused: 2, at: 500, [(1, ["Mail"], false), (2, ["Apple"], true)]))
    check(store.currentWindow?.window.id == 2 && store.currentWindow?.instance == "A", "once the default copy lists it, it shows")
}

do {
    // Work's copy isn't known yet (a new or renamed profile): the store gets the copies known to be other profiles'.
    let store = storeWithoutCopies()
    send(store, windowsOf("A", profile: nil, seq: 1, focused: 1, at: 300, [(1, ["Docs"], false)]))
    send(store, windowsOf("B", profile: workProfile, seq: 1, focused: 7, at: 400, [(7, ["Docs"], false)]))
    store.dockedWindowTitle = "Travel — Docs"
    store.copiesOfOtherProfiles = ["default", workProfile]
    check(store.currentWindow == nil && store.shownContent == .placeholder(nil),
          "only other profiles' copies: never their windows, even on the same page; the placeholder with no lists")
    let travel = "TTTTTTTT-0000-0000-0000-000000000000"
    send(store, windowsOf("C", profile: travel, seq: 1, focused: 9, at: 500, [(9, ["Docs"], false)]))
    check(store.currentWindow?.instance == "C" && store.currentWindowProfile == ProfileKey(rawValue: travel),
          "a copy no profile is known to have, listing a window on its page: that one, with its lists")
    store.dockedWindowTitle = "Travel — Elsewhere"
    store.dockedLikeWindowCount = 1
    check(store.currentWindow == nil && store.shownContent == .placeholder(nil),
          "a title it doesn't fit, while another profile's copy isn't known either: C may be that one's, so the placeholder")
    store.everyOtherProfilesCopyKnown = true
    check(store.currentWindow?.instance == "C", "with every other profile's copy known, the one such copy is this one's: its focused window")
    store.dockedLikeWindowCount = nil
    check(store.currentWindow == nil, "not while Safari's windows like it haven't been counted")
    store.dockedLikeWindowCount = 1
    send(store, windowsOf("D", profile: "DDDDDDDD-0000-0000-0000-000000000000", seq: 1, focused: 10, at: 600, [(10, ["Other"], false)]))
    check(store.currentWindow == nil, "two such copies and a title neither fits: can't tell which, the placeholder")
}

do {
    // Commands made while the placeholder shows act on the docked window once it shows, or are dropped.
    let (store, sent) = dockedToUnreportedWork()
    let work = ProfileKey(rawValue: workProfile)
    send(store, windowsOf("B", profile: workProfile, seq: 1, at: 200, []))
    let docs = bookmark(store, "https://example.com/docs", to: .pinned(work))
    let opens = safariOpens
    store.newTab()
    store.open(docs)
    check(creates(sent()).isEmpty && safariOpens == opens, "New Tab and a pinned item wait: nothing goes to A's window, and no window opens in Safari")
    store.addBookmarkForCurrentTab()
    check(store.bookmarks(in: .pinned(work)).count == 1 && store.bookmarks(in: .pinned(.defaultProfile)).isEmpty, "and pinning the current tab pins nothing yet")
    send(store, windowsOf("B", profile: workProfile, seq: 2, focused: 7, at: 400, [(7, ["Docs"], false)]))
    check(creates(sent()).count == 2 && creates(sent()).allSatisfy { sentTo($0) == ("B", 7) }, "once Work's window shows, both open in it, through its copy")
    check(store.bookmarks(in: .pinned(work)).count == 2 && store.bookmarks(in: .pinned(.defaultProfile)).isEmpty,
          "and its current tab is pinned in Work's list")

    // Another window comes to the front first: they're dropped.
    let (other, sentOther) = dockedToUnreportedWork()
    send(other, windowsOf("B", profile: workProfile, seq: 1, at: 200, []))
    other.newTab()
    other.dockedWindowChanged()
    other.dockedWindowProfile = "default"
    other.dockedWindowTitle = "Mail"
    check(other.currentWindow?.instance == "A" && creates(sentOther()).isEmpty && safariOpens == opens,
          "a command held for a window that's no longer in front is dropped")

    // The window turns out to be one its copy can't see: they run then, as they do for such a window.
    let (unseen, sentUnseen) = dockedToUnreportedWork(likeWindows: 2)
    send(unseen, windowsOf("B", profile: workProfile, seq: 1, at: 400, [(8, ["New"], false)]))
    let pinnedDocs = bookmark(unseen, "https://example.com/docs", to: .pinned(work))
    unseen.open(pinnedDocs)
    check(sentUnseen().isEmpty, "(held)")
    unseen.dockedWindowSettled = true
    check(sentTo(creates(sentUnseen()).last) == ("B", 8), "once its tabs show from the tab bar, it opens through its copy")
}

do {
    // The review's case (#57): Work's copy isn't known (Side Tabs off there, or Work just renamed), and Travel's copy is live
    // but not learned yet either. Travel's focused window mustn't show for Work's, nor get its commands.
    let store = storeWithoutCopies()
    var commands: [[String: Any]] = []
    store.sendCommand = { command, _ in commands.append(command) }
    send(store, windowsOf("A", profile: nil, seq: 1, focused: 1, at: 300, [(1, ["Mail"], false)]))
    send(store, windowsOf("T", profile: "TTTTTTTT-0000-0000-0000-000000000000", seq: 1, focused: 5, at: 400, [(5, ["Elsewhere"], false)]))
    store.dockedWindowTitle = "Work — Docs"
    store.dockedLikeWindowCount = 1
    store.everyOtherProfilesCopyKnown = false
    store.copiesOfOtherProfiles = ["default"]
    check(store.currentWindow == nil && store.shownContent == .placeholder(nil), "Travel's window isn't shown for Work's: the placeholder, no lists")
    let opens = safariOpens
    store.newTab()
    check(creates(commands).isEmpty && safariOpens == opens, "and New Tab waits, rather than opening in Travel's window")
}

do {
    // Safari's windows like the docked one not counted yet (#57): a copy's focused window isn't taken unconfirmed. After an
    // update, Work's old window W1 is docked; its copy can't see it, and lists a newer W2.
    let (store, sent) = dockedToUnreportedWork("Work — Old page", likeWindows: nil)
    send(store, windowsOf("B", profile: workProfile, seq: 1, focused: 8, at: 400, [(8, ["New page"], false)]))
    check(store.currentWindow == nil && store.shownContent == .placeholder(ProfileKey(rawValue: workProfile)),
          "without the count, the placeholder, not W2's tabs")
    store.newTab()
    check(creates(sent()).isEmpty, "and New Tab doesn't go to W2")
    store.dockedWindowTitle = "Work — New page"
    check(store.currentWindow?.window.id == 8, "a title that fits W2 is W2, count or not")
}

do {
    // Commands held for the placeholder (#57): one New Tab however many clicks, and none after the preview's lifetime.
    var now = Date(timeIntervalSince1970: 5_000_000)
    let (store, sent) = dockedToUnreportedWork()
    store.clock = { now }
    send(store, windowsOf("B", profile: workProfile, seq: 1, at: 200, []))
    store.newTab()
    store.newTab()
    store.newTab()
    send(store, windowsOf("B", profile: workProfile, seq: 2, focused: 7, at: 400, [(7, ["Docs"], false)]))
    check(creates(sent()).count == 1 && sentTo(creates(sent()).first) == ("B", 7), "three clicks on New Tab meanwhile open one tab")

    let (late, sentLate) = dockedToUnreportedWork()
    late.clock = { now }
    send(late, windowsOf("B", profile: workProfile, seq: 1, at: 200, []))
    late.newTab()
    now = now.addingTimeInterval(SwitchPreviewRules.lifetime + 1)
    send(late, windowsOf("B", profile: workProfile, seq: 2, focused: 7, at: 400, [(7, ["Docs"], false)]))
    check(creates(sentLate()).isEmpty, "a click held longer than a switch's preview lasts is dropped, not run when the window finally shows")
}

do {
    // A click just after the held ones have waited too long, before their timer has dropped them, is held for the
    // placeholder too, and runs (#57).
    var now = Date(timeIntervalSince1970: 6_000_000)
    let (store, sent) = dockedToUnreportedWork()
    store.clock = { now }
    send(store, windowsOf("B", profile: workProfile, seq: 1, at: 200, []))
    store.newTab()
    now = now.addingTimeInterval(SwitchPreviewRules.lifetime + 0.5)
    store.newTab()
    send(store, windowsOf("B", profile: workProfile, seq: 2, focused: 7, at: 400, [(7, ["Docs"], false)]))
    check(creates(sent()).count == 1 && sentTo(creates(sent()).first) == ("B", 7), "the old click is dropped, the new one opens its tab")
}

do {
    // A switch's preview isn't ended by the store's own placeholder: it shows no window either (#44).
    let store = storeWithoutCopies()
    send(store, copySnapshot("A", profile: nil, seq: 1, window: 1, title: "Mail", focused: true, at: 100))
    send(store, copyWindows("B", profile: workProfile, seq: 1, [(7, "Docs")], lastFocused: 7, at: 50))
    store.dockedWindowProfile = "default"
    store.beginSwitchPreview(id: 1, profile: ProfileKey(rawValue: workProfile), guess: .window(instance: "B", windowId: 7), arrivesAt: Date())
    store.dockedWindowProfile = workProfile
    store.dockedWindowTitle = "Work — Elsewhere"
    store.dockedLikeWindowCount = 2
    store.confirmSwitchPreview(profile: ProfileKey(rawValue: workProfile))
    check(store.switchPreview != nil && store.shownWindow?.window.id == 7, "the preview's window stays while the store's own choice is its placeholder")
    send(store, copyWindows("B", profile: workProfile, seq: 2, [(7, "Docs"), (9, "Elsewhere")], lastFocused: 9, at: 300))
    check(store.switchPreview == nil && store.shownWindow?.window.id == 9, "and ends once Work's copy reports the window")
}

do {
    // A copy replaced while Side Tabs runs: the new copy counts as live before its first snapshot, so Side Tabs doesn't
    // count as off in its profile for a moment (SafariProfiles.evaluateOff, liveKeys).
    let store = storeWithoutCopies()
    send(store, windowsOf("B", profile: workProfile, seq: 1, focused: 7, at: 100, [(7, ["Docs"], false)]))
    let time = store.firstSnapshot(of: ProfileKey(rawValue: workProfile))
    check(time != nil, "the time a copy's first snapshot came is kept")
    send(store, message("heartbeat", from: "B2", in: workProfile))
    check(store.snapshots["B"] == nil && store.snapshots["B2"] == nil, "(the old copy's snapshot goes at the new copy's first message)")
    check(store.liveCopyProfiles["B2"] == ProfileKey(rawValue: workProfile), "the new copy is live, with its profile, before it sends a snapshot")
    check(store.firstSnapshot(of: ProfileKey(rawValue: workProfile)) == nil, "and the docked window waits for its first snapshot to settle")
}

// MARK: - Asking about the docked window (#82, #47)

/// The `snapshot` commands among `commands`, by whom they went to: a copy's instance, or "every copy".
func snapshotAsks(_ commands: [[String: Any]]) -> [String] {
    commands.filter { $0["action"] as? String == "snapshot" }.map { $0["instance"] as? String ?? "every copy" }
}

let homeProfile = "HHHHHHHH-0000-0000-0000-000000000000"

/// Three copies: the default profile's (A, window 1 on "Mail"), Work's (B, its windows as given) and Home's (C,
/// window 9 on "Recipes"), docked to a Work window titled `title`, as SafariProfiles would say it.
func threeCopies(_ title: String, work windows: [(id: Int, tabs: [String], incognito: Bool)], likeWindows: Int?, settled: Bool) -> (TabStore, sent: () -> [[String: Any]]) {
    let store = storeWithoutCopies()
    var commands: [[String: Any]] = []
    store.sendCommand = { command, _ in commands.append(command) }
    send(store, windowsOf("A", profile: nil, seq: 1, focused: 1, at: 300, [(1, ["Mail"], false)]))
    send(store, windowsOf("B", profile: workProfile, seq: 1, at: 200, windows))
    send(store, windowsOf("C", profile: homeProfile, seq: 1, at: 100, [(9, ["Recipes"], false)]))
    store.dockedWindowChanged()
    store.dockedWindowProfile = workProfile
    store.dockedLikeWindowCount = likeWindows
    store.dockedWindowSettled = settled
    store.dockedWindowTitle = title
    return (store, { commands })
}

do {
    // #47: 3 copies, a Work window its copy can't see (after an update, #41), on a page that retitles itself every
    // second. Asking never helps there, so nothing is asked, however long it goes on.
    let (store, commands) = threeCopies("Work — Inbox (1)", work: [(8, ["New"], false)], likeWindows: 2, settled: true)
    check(store.unseenDockedWindow?.instance == "B", "the docked window is one Work's copy can't see")
    for unread in 2...4 {
        wait(1)
        store.dockedWindowTitle = "Work — Inbox (\(unread))"
    }
    wait(1)
    check(snapshotAsks(commands()).isEmpty, "an unseen docked window retitled every second asks no copy for a snapshot")
}

do {
    // #47: a tab switch made in Safari (its tab bar, ⌘1–9): the window's title changes, and the copy's report of
    // the switch arrives 50 ms later, which makes the title fit.
    let (store, commands) = makeStore(active: 1)
    store.dockedWindowTitle = "Tab 1"
    store.dockedWindowTitle = "Tab 3"
    wait(0.05)
    activated(store, tab: 3, seq: 2, at: nowMilliseconds())
    wait(TabStore.dockedAskWait + 0.5)
    check(snapshotAsks(commands()).isEmpty, "a switch whose report arrives 50 ms after the title asks for no snapshot")
    // The same with the report 300 ms late, as it can be when Safari is busy.
    store.dockedWindowTitle = "Tab 4"
    wait(0.3)
    activated(store, tab: 4, seq: 3, at: nowMilliseconds())
    wait(TabStore.dockedAskWait + 0.5)
    check(snapshotAsks(commands()).isEmpty, "nor one whose report arrives 300 ms after it")
}

do {
    // #82: a page that changes its title every second (a timer), in a Work window its copy lists. The copy's own
    // snapshot of each change comes about 100 ms after Accessibility's title.
    let (store, commands) = threeCopies("Work — 0:00", work: [(7, ["0:00"], false)], likeWindows: 1, settled: true)
    for second in 1...3 {
        wait(0.9)
        store.dockedWindowTitle = "Work — 0:0\(second)"
        wait(0.1)
        send(store, windowsOf("B", profile: workProfile, seq: 1 + second, focused: 7, at: 400, [(7, ["0:0\(second)"], false)]))
    }
    wait(1)
    check(snapshotAsks(commands()).isEmpty, "a title changing every second asks for no snapshot when the copy keeps up")

    // Safari busy: the copy's snapshots come 2 s late. It lists every Work window, so it's only behind on a title.
    for second in 4...6 {
        store.dockedWindowTitle = "Work — 0:0\(second)"
        wait(1)
    }
    check(snapshotAsks(commands()).isEmpty, "nor when its reports lag, while it lists every window like the docked one")
}

do {
    // A title that never fits (Safari titles the window otherwise than its page), with nothing to tell the copy is
    // only behind (a Safari without profiles): its copy is asked, once more, and then not again every second.
    let (store, commands) = makeStore(active: 1)
    for second in 0...4 {
        store.dockedWindowTitle = "Countdown \(second)"
        wait(1)
    }
    check(snapshotAsks(commands()) == [instance, instance],
          "a title that never fits asks its copy twice, not every second (asked: \(snapshotAsks(commands())))")
    store.dockedWindowChanged()
    store.dockedWindowTitle = "Elsewhere"
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotAsks(commands()).count == 3, "another window docked is asked about afresh")
}

do {
    // #82: a window brought back with Reopen Last Closed Window, which Safari hasn't told Work's copy about. It
    // hasn't been open long enough to count as unseen. Its copy, and only its copy, is asked.
    let (store, commands) = threeCopies("Work — Docs", work: [(7, ["Docs"], false)], likeWindows: 1, settled: false)
    store.dockedWindowChanged()
    store.dockedLikeWindowCount = 2
    store.dockedWindowTitle = "Work — Recipes for later"
    check(snapshotAsks(commands()).isEmpty, "a window just restored isn't asked about at once")
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotAsks(commands()) == ["B"], "but soon after, its copy is asked, and only its copy (asked: \(snapshotAsks(commands())))")
    wait(TabStore.dockedAskWait)
    check(snapshotAsks(commands()) == ["B", "B"], "once more if the window still fits nothing")
    send(store, windowsOf("B", profile: workProfile, seq: 2, focused: 8, at: 500, [(7, ["Docs"], false), (8, ["Recipes for later"], false)]))
    check(store.currentWindow?.instance == "B" && store.currentWindow?.window.id == 8, "the copy's answer lists the restored window's tabs")
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotAsks(commands()).count == 2, "and nothing more is asked")

    // The count of Work windows can come after the title: a copy that seemed to list them all is asked once it doesn't.
    let (late, lateCommands) = threeCopies("Work — Docs", work: [(7, ["Docs"], false)], likeWindows: 1, settled: false)
    late.dockedWindowChanged()
    late.dockedWindowTitle = "Work — Restored"
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotAsks(lateCommands()).isEmpty, "while Work's copy lists every Work window Safari has, it's only behind on a title")
    late.dockedLikeWindowCount = 2
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotAsks(lateCommands()) == ["B"], "once Safari has one more, the copy is asked")
}

do {
    // A private window restored: the default profile's copy is the one asked.
    let (store, commands) = threeCopies("Work — Docs", work: [(7, ["Docs"], false)], likeWindows: 1, settled: false)
    store.dockedWindowChanged()
    store.dockedWindowProfile = nil
    store.dockedWindowIsPrivate = true
    store.dockedLikeWindowCount = 1
    store.dockedWindowTitle = "Secret, Private Browsing"
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotAsks(commands()) == ["A"], "a private window that fits nothing asks the default profile's copy")
}

do {
    // A docked window whose profile isn't known yet asks the copy of the window the sidebar shows; with no copy at
    // all (Side Tabs or Safari starting), every copy.
    let (store, commands) = makeStore(active: 1)
    store.dockedWindowTitle = "Somewhere"
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotAsks(commands()) == [instance], "without the docked window's profile, the shown window's copy is asked")

    let empty = storeWithoutCopies()
    var sent: [[String: Any]] = []
    empty.sendCommand = { command, _ in sent.append(command) }
    empty.dockedWindowTitle = "Somewhere"
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotAsks(sent) == ["every copy"], "with no copy known yet, every copy is asked")

    // The docked window's profile has no copy yet (it's starting): it sends a snapshot when it starts.
    let (waiting, waitingCommands) = threeCopies("Work — Docs", work: [(7, ["Docs"], false)], likeWindows: 2, settled: false)
    waiting.dockedWindowChanged()
    waiting.dockedWindowProfile = homeProfile.replacingOccurrences(of: "H", with: "J")
    waiting.dockedWindowTitle = "Starting — Page"
    wait(TabStore.dockedAskWait + 0.1)
    check(snapshotAsks(waitingCommands()).isEmpty, "a profile whose copy hasn't spoken yet asks no other copy")
}

// MARK: - An open bookmark's tab stays under its bookmark (#25)

/// A snapshot of windows given as (window id, its tabs as (id, page)). `active` are the tabs showing
/// in their windows. It starts after any link made before it, unless `startedAt` says otherwise.
/// `from` is the extension copy that sends it, and `profile` that copy's profile (nil: the default one).
func pagesSnapshot(
    seq: Int,
    from profile: String = instance,
    in profileID: String? = nil,
    focused: Int = 1,
    startedAt: Double? = nil,
    _ windows: [(id: Int, tabs: [(id: Int, url: String)])],
    active: Set<Int> = []
) -> [String: Any] {
    var object: [String: Any] = ["type": "snapshot", "instance": profile, "seq": seq, "focusedWindowId": focused, "lastFocusedWindowId": focused,
     "focusChangedAt": Double(seq), "startedAt": startedAt ?? nowMilliseconds() + 1,
     "windows": windows.map { window -> [String: Any] in
         ["id": window.id, "focused": window.id == focused, "incognito": false,
          "tabs": window.tabs.enumerated().map { position, tab -> [String: Any] in
              ["id": tab.id, "windowId": window.id, "index": position, "title": "Page \(tab.id)", "url": tab.url,
               "active": active.contains(tab.id), "pinned": false, "audible": false, "muted": false, "loading": false]
          }]
     }]
    if let profileID { object["profile"] = profileID }
    return object
}

/// The tabs listed under Tabs in the window the sidebar shows.
func listedIds(_ store: TabStore, bookmarksShown: Bool = true) -> [Int] {
    guard let selection = store.currentWindow else { return [] }
    return store.tabsListed(in: selection.window, instance: selection.instance, bookmarksShown: bookmarksShown).map(\.id)
}

func creates(_ commands: [[String: Any]]) -> [[String: Any]] {
    commands.filter { $0["action"] as? String == "create" }
}

func closes(_ commands: [[String: Any]]) -> [[Int]] {
    commands.filter { $0["action"] as? String == "close" }.compactMap { $0["tabIds"] as? [Int] }
}

/// Adds a bookmark for `url` to `list` (the default profile's Favorites, where #25's bookmarks went) and returns it.
func bookmark(_ store: TabStore, _ url: String, to list: BookmarkList = .favorites(.defaultProfile)) -> Bookmark {
    store.addBookmark(url: URL(string: url)!, to: list)
    return store.bookmarks(in: list).last!
}

/// Opens the bookmark as a click does, and answers the extension's `create` with tab `tabId`.
func openAndCreate(_ store: TabStore, _ bookmark: Bookmark, commands: () -> [[String: Any]], tabId: Int, from profile: String = instance, inNewTab: Bool = false) {
    let before = creates(commands()).count
    store.open(bookmark, inNewTab: inNewTab)
    guard creates(commands()).count == before + 1, let requestId = creates(commands()).last?["requestId"] as? String else {
        check(false, "opening the bookmark asks Safari for a new tab")
        return
    }
    send(store, ["type": "created", "instance": profile, "requestId": requestId, "tabId": tabId])
}

let news = "https://news.example/"
let elsewhere = "https://elsewhere.example/story"

do {
    // Open a bookmark, browse away in its tab, switch to it, and close it with the −.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    check(store.openTab(for: saved) == nil, "a bookmark starts out closed")
    openAndCreate(store, saved, commands: commands, tabId: 10)
    check(creates(commands()).last?["url"] as? String == news, "opening it opens its saved page")
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (2, "https://example.com/2"), (10, news)])], active: [10]))
    check(store.openTab(for: saved)?.id == 10, "the new tab is the bookmark's")
    check(listedIds(store) == [1, 2], "a bookmark's tab isn't in the Tabs list (nor its count)")
    check(listedIds(store, bookmarksShown: false) == [1, 2, 10], "unless bookmarks are hidden: then every tab is listed")
    check(store.openTab(for: saved)?.active == true, "the bookmark's row is highlighted while its tab is active")

    send(store, pagesSnapshot(seq: 3, [(1, [(1, "https://example.com/1"), (2, "https://example.com/2"), (10, elsewhere)])], active: [1]))
    check(store.openTab(for: saved)?.id == 10, "browsing to another site in the tab doesn't unlink it")
    check(listedIds(store) == [1, 2], "and it stays out of the Tabs list")
    check(store.openTab(for: saved)?.active == false, "the row isn't highlighted while another tab is active")

    let createsBefore = creates(commands()).count
    store.open(saved)
    check(activations(commands()).last == 10, "pressing the row switches to the bookmark's tab")
    check(creates(commands()).count == createsBefore, "and opens nothing new")

    check(store.closeBookmarkTab(saved.id), "the − closes the bookmark's tab")
    check(closes(commands()).last == [10], "it asks Safari to close that tab")
    check(store.openTab(for: saved) == nil, "and the bookmark is closed again at once")
    openAndCreate(store, saved, commands: commands, tabId: 11)
    check(creates(commands()).last?["url"] as? String == news, "the next click opens the saved page fresh")
}

do {
    // A quick second click while the first one's tab is opening.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    store.open(saved)
    store.open(saved)
    check(creates(commands()).count == 1, "a second click before Safari reports the new tab doesn't open another")
    let requestId = creates(commands()).last?["requestId"] as? String ?? ""
    send(store, ["type": "created", "instance": instance, "requestId": requestId, "tabId": 10])
    store.open(saved)
    check(creates(commands()).count == 1, "nor one after Safari reports it but before a snapshot has it")
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, news)])], active: [10]))
    store.open(saved)
    check(creates(commands()).count == 1 && activations(commands()).last == 10, "once a snapshot has it, a click switches to it")
}

do {
    // A middle click does what the − does, and nothing on a closed bookmark.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, elsewhere)])], active: [10]))
    check(store.closeBookmarkTab(saved.id), "a middle click on an open bookmark closes its tab")
    check(closes(commands()).last == [10] && store.openTab(for: saved) == nil, "and puts the bookmark back to closed")
    let sent = commands().count
    check(!store.closeBookmarkTab(saved.id), "a middle click on a closed bookmark does nothing")
    check(commands().count == sent, "and sends Safari nothing")
}

do {
    // Closed in Safari (⌘W, its tab bar): the tab is missing from the next snapshot.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, elsewhere)])], active: [10]))
    send(store, pagesSnapshot(seq: 3, [(1, [(1, "https://example.com/1")])], active: [1]))
    check(store.openTab(for: saved) == nil, "a bookmark's tab closed in Safari puts the bookmark back to closed")
    check(store.bookmarkTabs.owners.isEmpty, "and forgets the tab")
    openAndCreate(store, saved, commands: commands, tabId: 12)
    check(creates(commands()).last?["url"] as? String == news, "the next click opens the saved page")
}

do {
    // Closed with the sidebar's own commands.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, elsewhere)])], active: [10]))
    store.close([store.tab(for: TabKey(instance: instance, tabId: 10))!], instance: instance)
    check(store.openTab(for: saved) == nil, "closing a bookmark's tab from the sidebar puts the bookmark back to closed at once")
}

do {
    // Close Other Tabs and Close Tabs Below act on the Tabs list, which a bookmark's tab isn't in.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, elsewhere), (2, "https://example.com/2")])], active: [1]))
    let first = store.tab(for: TabKey(instance: instance, tabId: 1))!
    store.closeTabsBelow(first, instance: instance)
    check(closes(commands()).last == [2], "Close Tabs Below closes the tabs listed below, not a bookmark's tab between them")
    send(store, pagesSnapshot(seq: 3, [(1, [(1, "https://example.com/1"), (10, elsewhere), (3, "https://example.com/3")])], active: [3]))
    store.closeOtherTabs(than: store.tab(for: TabKey(instance: instance, tabId: 3))!, instance: instance)
    check(closes(commands()).last == [1], "Close Other Tabs leaves the bookmark's tab open too")
    check(store.openTab(for: saved)?.id == 10, "and the bookmark stays open")

    let (hidden, hiddenCommands) = makeStore()
    let other = bookmark(hidden, news)
    openAndCreate(hidden, other, commands: hiddenCommands, tabId: 10)
    send(hidden, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, elsewhere)])], active: [1]))
    hidden.closeOtherTabs(than: hidden.tab(for: TabKey(instance: instance, tabId: 1))!, instance: instance, bookmarksShown: false)
    check(closes(hiddenCommands()).last == [10], "with bookmarks hidden, every tab is listed, so Close Other Tabs closes it")
    check(hidden.openTab(for: other) == nil, "and its bookmark is closed")
}

do {
    // A snapshot that was started before the new tab opened can't have it. That isn't the tab closing.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 2, startedAt: nowMilliseconds() - 500, [(1, [(1, "https://example.com/1")])], active: [1]))
    check(store.bookmarkTabs.owners[TabKey(instance: instance, tabId: 10)] == saved.id, "a snapshot started before the bookmark's tab opened doesn't close the bookmark")
    send(store, pagesSnapshot(seq: 3, [(1, [(1, "https://example.com/1"), (10, news)])], active: [10]))
    check(store.openTab(for: saved)?.id == 10, "and the next snapshot shows the tab under its bookmark")
}

do {
    // Each window has its own tab for a bookmark.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    let windows: (Int?) -> [(id: Int, tabs: [(id: Int, url: String)])] = { second in
        [(1, [(1, "https://example.com/1"), (10, news)]), (2, [(2, "https://example.com/2")] + (second.map { [($0, news)] } ?? []))]
    }
    openAndCreate(store, saved, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 2, focused: 1, windows(nil), active: [10, 2]))
    check(store.openTab(for: saved)?.id == 10, "the bookmark is open in the window it was opened in")
    send(store, pagesSnapshot(seq: 3, focused: 2, windows(nil), active: [10, 2]))
    check(store.openTab(for: saved) == nil, "and closed in another window")
    check(listedIds(store) == [2], "where its tab in the first window isn't listed either")
    openAndCreate(store, saved, commands: commands, tabId: 20)
    check(creates(commands()).last?["windowId"] as? Int == 2, "a click there opens a tab in that window")
    send(store, pagesSnapshot(seq: 4, focused: 2, windows(20), active: [10, 20]))
    check(store.openTab(for: saved)?.id == 20, "which is the bookmark's tab in that window")
    check(store.closeBookmarkTab(saved.id) && closes(commands()).last == [20], "the − closes the tab of the window it's shown in")
    send(store, pagesSnapshot(seq: 5, focused: 1, windows(nil), active: [10, 2]))
    check(store.openTab(for: saved)?.id == 10, "and leaves the first window's tab with the bookmark")
}

do {
    // A bookmark's tab moved into a window where the bookmark already has one.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 2, focused: 2, [(1, [(1, "https://example.com/1"), (10, news)]), (2, [(2, "https://example.com/2")])], active: [10, 2]))
    openAndCreate(store, saved, commands: commands, tabId: 20)
    send(store, pagesSnapshot(seq: 3, focused: 1, [(1, [(1, "https://example.com/1"), (10, news)]), (2, [(2, "https://example.com/2"), (20, elsewhere)])], active: [10, 20]))
    send(store, pagesSnapshot(seq: 4, focused: 1, [(1, [(1, "https://example.com/1"), (10, news), (20, elsewhere)]), (2, [(2, "https://example.com/2")])], active: [20, 2]))
    check(store.openTab(for: saved)?.id == 20, "of two tabs of one bookmark in a window, the one showing stays the bookmark's")
    check(listedIds(store) == [1, 10], "and the other goes back under Tabs")
}

do {
    // An ordinary tab that happens to be on a bookmark's page.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (5, "https://news.example")])], active: [1]))
    check(store.openTab(for: saved) == nil, "an ordinary tab on a bookmark's page doesn't make the bookmark open")
    check(listedIds(store) == [1, 5], "and stays under Tabs")
    let createsBefore = creates(commands()).count
    store.open(saved)
    check(creates(commands()).count == createsBefore, "clicking the bookmark doesn't open a second copy")
    check(store.openTab(for: saved)?.id == 5 && activations(commands()).last == 5, "it switches to that tab, which becomes the bookmark's")
    check(listedIds(store) == [1], "and moves up out of Tabs")
}

do {
    // Open in New Tab on a bookmark that's open in this window gives an ordinary tab.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, elsewhere)])], active: [10]))
    openAndCreate(store, saved, commands: commands, tabId: 11, inNewTab: true)
    send(store, pagesSnapshot(seq: 3, [(1, [(1, "https://example.com/1"), (10, elsewhere), (11, news)])], active: [11]))
    check(store.openTab(for: saved)?.id == 10, "Open in New Tab on an open bookmark leaves its tab as it is")
    check(listedIds(store) == [1, 11], "and the new tab is an ordinary one")
}

do {
    // Dragging a tab onto Bookmarks, Replace with Current Page, and Remove Bookmark.
    let (store, _) = makeStore()
    store.addBookmark(from: store.tab(for: TabKey(instance: instance, tabId: 3))!, instance: instance, to: .favorites(.defaultProfile), at: 0)
    let dragged = store.bookmarks(in: .favorites(.defaultProfile))[0]
    check(dragged.url == "https://example.com/3", "a tab dragged onto Bookmarks makes a bookmark of its page")
    check(store.openTab(for: dragged)?.id == 3, "which owns the tab")
    check(listedIds(store) == [1, 2, 4], "so the tab moves up out of Tabs")

    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (2, "https://example.com/2"), (3, elsewhere), (4, "https://example.com/4")])], active: [3]))
    store.replaceBookmarkWithCurrentPage(dragged)
    check(store.bookmarks(in: .favorites(.defaultProfile))[0].url == elsewhere, "Replace with Current Page saves the tab's current page as the bookmark's")
    check(store.openTab(for: store.bookmarks(in: .favorites(.defaultProfile))[0])?.id == 3, "and the tab stays the bookmark's")

    store.removeBookmark(store.bookmarks(in: .favorites(.defaultProfile))[0])
    check(store.bookmarkTabs.owners.isEmpty, "removing the bookmark lets go of its tab")
    check(listedIds(store) == [1, 2, 3, 4], "which goes back under Tabs, still open")
}

do {
    // Reordering the Tabs list puts a tab among the listed ones, wherever bookmarks' tabs are.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, elsewhere), (2, "https://example.com/2"), (3, "https://example.com/3")])], active: [1]))
    let moves = { commands().filter { $0["action"] as? String == "move" }.compactMap { $0["index"] as? Int } }
    store.moveTab(store.tab(for: TabKey(instance: instance, tabId: 3))!, instance: instance, toListedSlot: 1)
    check(moves().last == 2, "a tab dropped between two listed tabs goes just before the second, past the bookmark's tab")
    check(listedIds(store) == [1, 3, 2], "and shows there")
    store.moveTab(store.tab(for: TabKey(instance: instance, tabId: 1))!, instance: instance, toListedSlot: 2)
    check(moves().last == 3, "one dropped at the end goes after the last listed tab")
    check(listedIds(store) == [3, 2, 1], "and shows there")
}

do {
    // Links survive Side Tabs restarting, even for a profile that reports later than another.
    storeCount += 1
    let url = stateFolder.appending(path: "state-\(storeCount).json")
    let store = TabStore(stateURL: url)
    var sent: [[String: Any]] = []
    store.sendCommand = { command, _ in sent.append(command) }
    let other = "other-profile"
    let work = "WORK-PROFILE"
    send(store, pagesSnapshot(seq: 1, [(1, [(1, "https://example.com/1")])], active: [1]))
    let saved = bookmark(store, news)
    let docs = bookmark(store, "https://docs.example/")
    let workSaved = bookmark(store, news, to: .favorites(ProfileKey(rawValue: work)))
    openAndCreate(store, saved, commands: { sent }, tabId: 10)
    openAndCreate(store, docs, commands: { sent }, tabId: 12)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, elsewhere), (12, "https://docs.example/")])], active: [10]))
    send(store, pagesSnapshot(seq: 3, from: other, in: work, focused: 5, [(5, [(50, "https://example.com/5")])], active: [50]))
    openAndCreate(store, workSaved, commands: { sent }, tabId: 51, from: other)
    send(store, pagesSnapshot(seq: 4, from: other, in: work, focused: 5, [(5, [(50, "https://example.com/5"), (51, elsewhere)])], active: [51]))
    check(store.bookmarkTabs.owners.count == 3, "three tabs belong to bookmarks before the restart")
    store.save()

    let reloaded = TabStore(stateURL: url)
    check(reloaded.bookmarkTabs.owners.count == 3, "the links are read back from state.json")
    // Safari kept running. Meanwhile the docs tab closed, and a tab went to the docs page.
    send(reloaded, pagesSnapshot(seq: 5, [(1, [(1, "https://example.com/1"), (10, elsewhere), (13, "https://docs.example/")])], active: [10]))
    check(reloaded.openTab(for: saved)?.id == 10, "a bookmark's tab is still its own after Side Tabs restarts, though it browsed away")
    check(reloaded.openTab(for: docs) == nil, "one that closed meanwhile is closed")
    check(listedIds(reloaded) == [1, 13], "and a tab on a bookmark's page that wasn't its tab stays under Tabs")
    check(reloaded.bookmarkTabs.owners[TabKey(instance: other, tabId: 51)] == workSaved.id, "a profile that hasn't reported yet keeps its links")
    send(reloaded, pagesSnapshot(seq: 6, from: other, in: work, focused: 5, [(5, [(50, "https://example.com/5"), (51, elsewhere)])], active: [51]))
    check(reloaded.openTab(for: workSaved)?.id == 51, "and has them when it does")
}

do {
    // Safari restarts: tab ids change, and only a restored tab still on the saved page goes back to its bookmark.
    let (store, commands) = makeStore()
    let saved = bookmark(store, news)
    let docs = bookmark(store, "https://docs.example/")
    openAndCreate(store, saved, commands: commands, tabId: 10)
    openAndCreate(store, docs, commands: commands, tabId: 11)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, news), (11, elsewhere)])], active: [1]))
    store.safariDidTerminate()
    send(store, pagesSnapshot(seq: 1, from: "restarted", focused: 7, [(7, [(30, "https://example.com/1"), (31, news), (32, elsewhere)])], active: [30]))
    check(store.openTab(for: saved)?.id == 31, "after Safari restarts, a restored tab still on the bookmark's page goes back to it")
    check(store.openTab(for: docs) == nil, "one that had browsed away comes back under Tabs")
    check(listedIds(store) == [30, 32], "so the Tabs list has it")
}

do {
    // Safari restarted while Side Tabs wasn't running.
    storeCount += 1
    let url = stateFolder.appending(path: "state-\(storeCount).json")
    let store = TabStore(stateURL: url)
    var sent: [[String: Any]] = []
    store.sendCommand = { command, _ in sent.append(command) }
    send(store, pagesSnapshot(seq: 1, [(1, [(1, "https://example.com/1")])], active: [1]))
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: { sent }, tabId: 10)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, news)])], active: [10]))
    store.save()

    let relaunched = TabStore(stateURL: url)
    send(relaunched, pagesSnapshot(seq: 1, from: "relaunched", focused: 3, [(3, [(40, "https://example.com/1"), (41, news)])], active: [41]))
    check(relaunched.openTab(for: saved)?.id == 41, "a tab Safari restored while Side Tabs wasn't running goes back to its bookmark")
    check(relaunched.bookmarkTabs.owners.count == 1, "and the old tab id is forgotten")
}

do {
    // A state.json saved before bookmarks' tabs were saved still loads.
    storeCount += 1
    let url = stateFolder.appending(path: "state-\(storeCount).json")
    try! FileManager.default.createDirectory(at: stateFolder, withIntermediateDirectories: true)
    let old = #"{"bookmarks":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Old","url":"https://old.example/"}],"names":[],"orphanNames":{}}"#
    try! old.write(to: url, atomically: true, encoding: .utf8)
    let store = TabStore(stateURL: url)
    check(store.bookmarks(in: .favorites(.defaultProfile)).map(\.title) == ["Old"], "an older state.json without bookmarks' tabs still loads its bookmarks")
}

// MARK: - A state.json this build can't read whole (#59)

// Before #59 one entry this build couldn't read made the whole file load as empty, and the next save, the quit's at the
// latest, wrote the empty lists over it. Now each key and entry is read on its own, and a file read with anything left
// out, or not at all, is copied aside before the first save over it. Every file here is made up, in a folder of its own.
do {
    let folder = stateFolder.appending(path: "saved-data-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let other = "11111111-2222-3333-4444-555555555555"
    let otherKey = ProfileKey(rawValue: other)
    let fav1 = UUID(), fav2 = UUID(), favOther = UUID(), pin1 = UUID(), pin2 = UUID(), pinOther = UUID(), folderID = UUID()
    let now = Date().timeIntervalSinceReferenceDate

    func item(_ id: UUID, _ name: String) -> [String: Any] {
        ["id": id.uuidString, "title": name, "url": "https://example.com/\(name)"]
    }
    func closed(_ name: String) -> [String: Any] {
        ["id": UUID().uuidString, "title": name, "url": "https://example.com/\(name)", "closedAt": now - 100]
    }
    /// A file as 1.4.1 writes it, every key filled in.
    func good() -> [String: Any] {
        [
            "bookmarks": [item(fav1, "f1"), item(fav2, "f2")],
            "favorites": ["default": [item(fav1, "f1"), item(fav2, "f2")], other: [item(favOther, "fo")]],
            "pinned": ["default": [item(pin1, "p1"), item(pin2, "p2")], other: [item(pinOther, "po")]],
            "pinnedTree": [
                "default": [["bookmark": item(pin1, "p1")],
                            ["folder": ["id": folderID.uuidString, "name": "F", "open": true, "children": [["bookmark": item(pin2, "p2")]]]]],
                other: [["bookmark": item(pinOther, "po")]],
            ],
            "names": [["instance": instance, "tabId": 1, "name": ["name": "Renamed", "url": "https://example.com/1"]]],
            "orphanNames": ["https://example.com/z": "Orphan"],
            "bookmarkTabs": [["instance": instance, "tabId": 1, "bookmark": pin1.uuidString]],
            "instances": [instance],
            "cleanup": [
                "lastViewed": [["instance": instance, "tabId": 1, "at": now - 60]],
                "closedTabs": [closed("c1")],
                "savedAt": now - 30,
            ],
        ]
    }
    var files = 0
    func place(_ data: Data, in where: URL = folder) -> URL {
        files += 1
        let url = `where`.appending(path: "state-\(files).json")
        try! data.write(to: url)
        return url
    }
    func place(_ object: [String: Any]) -> URL {
        place(try! JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]))
    }
    /// The copies set aside for the file at `url`.
    func asides(of url: URL) -> [URL] {
        let stem = String(url.lastPathComponent.dropLast(5))
        let all = (try? FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        return all.filter { $0.lastPathComponent.hasPrefix("\(stem) unreadable ") && $0.pathExtension == "json" }
    }
    func saved(_ url: URL) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
    }
    func count(_ object: [String: Any], _ key: String) -> Int {
        if let list = object[key] as? [Any] { return list.count }
        if let lists = object[key] as? [String: [Any]] { return lists.values.map(\.count).reduce(0, +) }
        return -1
    }
    func load(_ url: URL) -> TabStore {
        let store = TabStore(stateURL: url)
        store.sendCommand = { _, _ in }
        return store
    }
    func titles(_ store: TabStore, _ list: BookmarkList) -> [String] {
        store.bookmarks(in: list).map(\.title)
    }
    /// Every list in good() but cleanup's, as the store has them.
    func keepsLists(_ store: TabStore) -> Bool {
        let tree = store.pinnedTree(in: .pinned(.defaultProfile))
        return titles(store, .favorites(.defaultProfile)) == ["f1", "f2"] && titles(store, .favorites(otherKey)) == ["fo"]
            && tree.map(\.id) == [pin1, folderID] && tree.allFolders.first?.children.map(\.id) == [pin2]
            && titles(store, .pinned(otherKey)) == ["po"] && store.customNames.count == 1 && store.bookmarkTabs.owners.count == 1
    }
    let everyKey: Set<String> = ["cleanup", "bookmarks", "favorites", "pinned", "pinnedTree", "names", "orphanNames", "bookmarkTabs", "instances"]

    // A good file loads whole, is copied to state.json.bak, and is never copied aside.
    let goodURL = place(good())
    let goodBytes = try! Data(contentsOf: goodURL)
    let fromGood = load(goodURL)
    SavedFile.waitForBackups()
    check(keepsLists(fromGood) && fromGood.cleanup.closedTabs.count == 1 && fromGood.cleanup.lastViewed.count == 1, "a good file loads whole")
    check((try? Data(contentsOf: SavedFile.backupURL(of: goodURL))) == goodBytes, "a file read with nothing dropped is copied to state.json.bak at launch")
    check(SavedFile.backupURL(of: goodURL).lastPathComponent == "\(goodURL.lastPathComponent).bak", "named <file>.bak, one for the file")
    fromGood.save()
    check(asides(of: goodURL).isEmpty, "and is never copied aside")
    let goodSaved = saved(goodURL)
    check(Set(goodSaved.keys) == everyKey && count(goodSaved, "pinned") == 3 && count(goodSaved, "bookmarks") == 2,
          "every key is saved, the flat pinned list and bookmarks too")

    // One bad closed tab keeps every list, and the other closed tabs.
    var state = good()
    var cleanup = state["cleanup"] as! [String: Any]
    var noClosedAt = closed("c2")
    noClosedAt["closedAt"] = nil
    cleanup["closedTabs"] = [closed("c1"), noClosedAt]
    state["cleanup"] = cleanup
    let badTabURL = place(state)
    let badTabBytes = try! Data(contentsOf: badTabURL)
    let fromBadTab = load(badTabURL)
    check(keepsLists(fromBadTab), "one bad closed tab keeps every list")
    check(fromBadTab.cleanup.closedTabs.map(\.title) == ["c1"] && fromBadTab.cleanup.lastViewed.count == 1, "and the other closed tabs and the clocks")
    SavedFile.waitForBackups()
    check(asides(of: badTabURL).isEmpty && !FileManager.default.fileExists(atPath: SavedFile.backupURL(of: badTabURL).path(percentEncoded: false)),
          "nothing is copied before a save, and a file read with something dropped doesn't become state.json.bak")
    fromBadTab.save()
    check(asides(of: badTabURL).count == 1 && asides(of: badTabURL).first.flatMap { try? Data(contentsOf: $0) } == badTabBytes,
          "the first save copies the file aside as it was")
    check(asides(of: badTabURL).first?.lastPathComponent.range(of: #"^state-\d+ unreadable \d{4}-\d\d-\d\d at \d\d\.\d\d\.\d\d\.json$"#, options: .regularExpression) != nil,
          "named <name> unreadable <yyyy-MM-dd at HH.mm.ss>.json")
    let badTabSaved = saved(badTabURL)
    check(count(badTabSaved, "favorites") == 3 && count(badTabSaved, "pinned") == 3 && count(badTabSaved, "names") == 1,
          "then saves the lists it read")
    fromBadTab.save()
    check(asides(of: badTabURL).count == 1, "later saves don't copy it again")

    // A bad savedAt (a hand edit) loses only cleanup's clocks.
    state = good()
    cleanup = state["cleanup"] as! [String: Any]
    cleanup["savedAt"] = "2026-11-29"
    state["cleanup"] = cleanup
    let fromBadSavedAt = load(place(state))
    check(keepsLists(fromBadSavedAt) && fromBadSavedAt.cleanup.closedTabs.count == 1, "a bad savedAt keeps every list and the closed tabs")
    check(fromBadSavedAt.cleanup.lastViewed.isEmpty, "and loses only cleanup's clocks, which start over")

    // A node of a kind this build doesn't know loses only itself.
    state = good()
    var trees = state["pinnedTree"] as! [String: Any]
    trees["default"] = (trees["default"] as! [Any]) + [["separator": ["id": UUID().uuidString]]]
    state["pinnedTree"] = trees
    let unknownNodeURL = place(state)
    let fromUnknownNode = load(unknownNodeURL)
    check(keepsLists(fromUnknownNode), "an unknown node loses only itself")
    fromUnknownNode.save()
    check(asides(of: unknownNodeURL).count == 1, "and the file is copied aside before it's saved over")

    // A folder without `open` keeps what's inside it, closed; a bad child in a folder loses only itself.
    state = good()
    trees = state["pinnedTree"] as! [String: Any]
    trees["default"] = [["bookmark": item(pin1, "p1")],
                        ["folder": ["id": folderID.uuidString, "name": "F",
                                    "children": [["bookmark": item(pin2, "p2")], ["bookmark": ["id": "not an id"]]]]]]
    state["pinnedTree"] = trees
    let fromFolder = load(place(state))
    check(keepsLists(fromFolder) && fromFolder.folder(folderID)?.isOpen == false, "a folder without open keeps its children, closed")

    // Items inside a node this build can't read come back from the flat pinned list, at the end, and stay in both keys.
    func withDefaultTree(_ second: [String: Any]) -> [String: Any] {
        var state = good()
        var trees = state["pinnedTree"] as! [String: Any]
        trees["default"] = [["bookmark": item(pin1, "p1")], second]
        state["pinnedTree"] = trees
        return state
    }
    let containerURL = place(withDefaultTree(["group": ["id": UUID().uuidString, "children": [["bookmark": item(pin2, "p2")]]]]))
    let fromContainer = load(containerURL)
    check(fromContainer.pinnedTree(in: .pinned(.defaultProfile)).map(\.id) == [pin1, pin2] && titles(fromContainer, .pinned(otherKey)) == ["po"],
          "an unknown container node loses itself, not the items in it: they come back from the flat list, at the end")
    fromContainer.save()
    let containerSaved = saved(containerURL)
    check(count(containerSaved, "pinned") == 3 && (containerSaved["pinnedTree"] as? [String: [Any]])?["default"]?.count == 2,
          "and the next save keeps them, in both keys")
    let badName = load(place(withDefaultTree(["folder": ["id": folderID.uuidString, "name": 42, "open": true, "children": [["bookmark": item(pin2, "p2")]]]])))
    check(keepsLists(badName) && badName.folder(folderID)?.name == "" && badName.folder(folderID)?.isOpen == true,
          "a folder whose name can't be read keeps its place and its items, named \"\"")
    let badID = load(place(withDefaultTree(["folder": ["id": "not an id", "name": "F", "open": true, "children": [["bookmark": item(pin2, "p2")]]]])))
    let badIDTree = badID.pinnedTree(in: .pinned(.defaultProfile))
    check(badIDTree.count == 2 && badIDTree.allFolders.first?.name == "F" && badIDTree.allFolders.first?.children.map(\.id) == [pin2],
          "a folder whose id can't be read gets a new one, and keeps its items")
    let badChildren = load(place(withDefaultTree(["folder": ["id": folderID.uuidString, "name": "F", "open": true, "children": ["not": "a list"]]])))
    check(badChildren.pinnedTree(in: .pinned(.defaultProfile)).map(\.id) == [pin1, folderID, pin2] && badChildren.folder(folderID)?.children.isEmpty == true,
          "a folder whose children aren't a list keeps itself, and its items come back from the flat list")
    let emptyFolder = load(place(withDefaultTree(["folder": [:] as [String: Any]])))
    check(emptyFolder.pinnedTree(in: .pinned(.defaultProfile)).map(\.id) == [pin1, pin2] && emptyFolder.pinnedTree(in: .pinned(.defaultProfile)).allFolders.isEmpty,
          "a folder with no field that can be read isn't a folder: it's left out, and its items come back from the flat list")

    // An item that's already somewhere, in any profile's Pinned or Favorites, isn't added again from a flat list.
    state = good()
    var flat = state["pinned"] as! [String: Any]
    flat[other] = [item(pinOther, "po"), item(pin1, "p1")]
    state["pinned"] = flat
    let fromElsewhere = load(place(state))
    check(keepsLists(fromElsewhere) && fromElsewhere.bookmarkLists.all.count == 6,
          "an item in one profile's tree that another profile's flat list also has stays where the tree has it")
    state = good()
    var lost = state["favorites"] as! [String: Any]
    lost["default"] = [item(fav1, "f1"), ["id": fav2.uuidString]]
    state["favorites"] = lost
    state["bookmarks"] = [item(fav1, "f1"), item(fav2, "f2"), item(pin1, "p1")]
    let fromBookmarksElsewhere = load(place(state))
    check(keepsLists(fromBookmarksElsewhere) && fromBookmarksElsewhere.bookmarkLists.all.count == 6,
          "nor from bookmarks: a pinned item there isn't made a favorite too")

    state = good()
    var someFavorites = state["favorites"] as! [String: Any]
    someFavorites["default"] = [item(fav1, "f1"), ["id": fav2.uuidString, "url": "https://example.com/f2"]]
    state["favorites"] = someFavorites
    let fromBadFavorite = load(place(state))
    check(keepsLists(fromBadFavorite), "a favorite that can't be read comes back from bookmarks")

    // A newer key that can't be read falls back to its older twin.
    state = good()
    state["pinnedTree"] = "not a tree"
    let fromFlat = load(place(state))
    check(titles(fromFlat, .pinned(.defaultProfile)) == ["p1", "p2"] && fromFlat.pinnedTree(in: .pinned(.defaultProfile)).allFolders.isEmpty
          && titles(fromFlat, .pinned(otherKey)) == ["po"], "pinnedTree falls back to the flat pinned list: the items kept, the folders lost")
    state = good()
    trees = state["pinnedTree"] as! [String: Any]
    trees[other] = 5
    state["pinnedTree"] = trees
    let fromOneFlat = load(place(state))
    check(keepsLists(fromOneFlat), "one profile's unreadable tree falls back to that profile's flat list")
    state = good()
    state["favorites"] = 7
    let fromBookmarks = load(place(state))
    check(titles(fromBookmarks, .favorites(.defaultProfile)) == ["f1", "f2"] && titles(fromBookmarks, .favorites(otherKey)).isEmpty
          && fromBookmarks.pinnedTree(in: .pinned(.defaultProfile)).map(\.id) == [pin1, folderID],
          "favorites falls back to bookmarks, the default profile's favorites")
    state = good()
    var favorites = state["favorites"] as! [String: Any]
    favorites["default"] = "not a list"
    state["favorites"] = favorites
    let fromDefaultBookmarks = load(place(state))
    check(keepsLists(fromDefaultBookmarks), "so does the default profile's list alone")

    // Missing keys load as empty, and are saved: every key, every time.
    let olderURL = place(Data(#"{"bookmarks":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Old","url":"https://old.example/"}]}"#.utf8))
    let fromOlder = load(olderURL)
    check(titles(fromOlder, .favorites(.defaultProfile)) == ["Old"], "a file missing required keys loads what it has")
    fromOlder.save()
    check(asides(of: olderURL).isEmpty, "a missing key isn't something dropped")
    let olderSaved = saved(olderURL)
    check(Set(olderSaved.keys) == everyKey && count(olderSaved, "names") == 0 && (olderSaved["orphanNames"] as? [String: Any])?.isEmpty == true
          && count(olderSaved, "pinnedTree") == 0 && (olderSaved["cleanup"] as? [String: Any])?["closedTabs"] != nil,
          "and every key is saved, empty rather than left out")

    // An unparseable file is set aside and not lost: not by a snapshot's save, and not by the quit's.
    let text = String(data: goodBytes, encoding: .utf8)!
    for (label, broken) in [("a deleted comma", text.replacingCharacters(in: text.range(of: ",\n")!, with: "\n")),
                            ("a file cut in half", String(text.prefix(text.count / 2)))] {
        let url = place(Data(broken.utf8))
        let store = load(url)
        check(store.bookmarkLists.all.isEmpty, "\(label): nothing loads")
        SavedFile.waitForBackups()
        check(asides(of: url).isEmpty && !FileManager.default.fileExists(atPath: SavedFile.backupURL(of: url).path(percentEncoded: false)),
              "\(label): nothing is copied before a save, and no state.json.bak")
        send(store, snapshotObject(seq: 1, active: 1))
        wait(1.0)
        store.save()
        check(asides(of: url).count == 1 && asides(of: url).first.flatMap { try? Data(contentsOf: $0) } == Data(broken.utf8),
              "\(label): copied aside as it was before the first save, and only once, the quit's save too")
        check(Set(saved(url).keys) == everyKey, "\(label): then saved")
    }

    // The quit's save alone (no snapshot, no change) copies the file aside first too.
    let quitURL = place(Data("{ not json".utf8))
    load(quitURL).save()
    check(asides(of: quitURL).count == 1 && asides(of: quitURL).first.flatMap { try? Data(contentsOf: $0) } == Data("{ not json".utf8),
          "the quit's save copies an unparseable file aside before saving over it")
    // A file that is JSON but not an object is unreadable too.
    let listURL = place(Data("[1, 2]".utf8))
    load(listURL).save()
    check(asides(of: listURL).count == 1, "a file that isn't a JSON object is copied aside too")

    // If the copy fails, the file isn't saved for the rest of the run, the quit's save included.
    let locked = folder.appending(path: "locked")
    try! FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
    let lockedURL = place(Data("{ not json".utf8), in: locked)
    let lockedStore = load(lockedURL)
    try! FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path(percentEncoded: false))
    send(lockedStore, snapshotObject(seq: 1, active: 1))
    wait(1.0)
    lockedStore.save()
    try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path(percentEncoded: false))
    lockedStore.save()
    check((try? Data(contentsOf: lockedURL)) == Data("{ not json".utf8) && asides(of: lockedURL).isEmpty,
          "a file that couldn't be copied aside isn't saved over this run, even once copying would work")

    // A missing file makes no copy aside, and no backup.
    let missingURL = folder.appending(path: "missing.json")
    let fromMissing = load(missingURL)
    fromMissing.save()
    SavedFile.waitForBackups()
    check(asides(of: missingURL).isEmpty && !FileManager.default.fileExists(atPath: SavedFile.backupURL(of: missingURL).path(percentEncoded: false)),
          "a missing file makes no copy aside and no state.json.bak")
    check(Set(saved(missingURL).keys) == everyKey, "and the first save makes the file")

    // The read's report: key names and counts, for the log, and where something was dropped.
    struct CleanupOnly: Decodable {
        enum Key: String, CodingKey { case cleanup }
        init(from decoder: Decoder) throws {
            _ = try decoder.container(keyedBy: Key.self).lenient(TabCleanup.Saved.self, forKey: .cleanup, report: decoder.savedFileReport)
        }
    }
    struct PathKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init(_ string: String) { stringValue = string }
        init(_ int: Int) { stringValue = "Index \(int)"; intValue = int }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { self.init(intValue) }
    }
    let badTabReport = SavedFile.load(CleanupOnly.self, from: asides(of: badTabURL).first ?? badTabURL).report
    check(badTabReport.outcome == .read && badTabReport.lostAnything && badTabReport.droppedCount("cleanup.closedTabs") == 1,
          "the report names where the bad entry was: cleanup.closedTabs")
    check(SavedFileReport.label([PathKey("pinnedTree"), PathKey(other), PathKey(0), PathKey("folder"), PathKey("children")]) == "pinnedTree.folder.children"
          && SavedFileReport.label([PathKey("orphanNames"), PathKey("https://example.com/z")]) == "orphanNames"
          && SavedFileReport.label([PathKey("favorites"), PathKey("default")]) == "favorites",
          "the log names keys, never a profile's UUID or a page's address")
    try! Data("{ not json".utf8).write(to: folder.appending(path: "unreadable.json"))
    check(SavedFile.load(CleanupOnly.self, from: folder.appending(path: "nothing.json")).report.outcome == .noFile
          && SavedFile.load(CleanupOnly.self, from: folder.appending(path: "unreadable.json")).report.outcome == .unreadable,
          "no file and an unreadable one are told apart")

    try? FileManager.default.removeItem(at: folder)
}

// Hand-written coding (#59) has to name every property: one added later with a default is otherwise neither saved nor
// read, and nothing fails. Each type here is filled in completely, its properties counted, and round-tripped.
do {
    /// Whether every stored property of `value` is filled in: no nil, no empty list. A property added later with a
    /// default would be left out here, and fail this until the check fills it in.
    func filled(_ value: Any) -> Bool {
        Mirror(reflecting: value).children.allSatisfy { child in
            let inner = Mirror(reflecting: child.value)
            switch inner.displayStyle {
            case .optional?, .collection?, .dictionary?, .set?: return !inner.children.isEmpty
            default: return true
            }
        }
    }
    /// Whether `value` comes back the same through its own encoder and decoder. Compared as text, so every stored
    /// property counts, those Equatable doesn't cover too.
    func roundTrips<T: Codable>(_ value: T) -> Bool {
        guard let data = try? JSONEncoder().encode(value), let back = try? JSONDecoder().decode(T.self, from: data) else { return false }
        return String(describing: back) == String(describing: value)
    }
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let item = Bookmark(title: "t", url: "https://example.com/t", faviconURL: "https://example.com/i")
    let inner = PinnedFolder(name: "Inner", isOpen: false, children: [.bookmark(Bookmark(title: "u", url: "https://example.com/u", faviconURL: "x"))])
    let folder = PinnedFolder(name: "Outer", isOpen: true, children: [.folder(inner)])
    check(Mirror(reflecting: folder).children.count == 4 && filled(folder) && roundTrips(folder),
          "PinnedFolder: every property is saved and read (update its init(from:) and this check for a new one)")
    let closed = ClosedTab(title: "c", customName: "n", url: "https://example.com/c", faviconURL: "f", closedAt: now, profile: "p")
    check(filled(closed), "the closed tab below is filled in")
    let cleanupSaved = TabCleanup.Saved(lastViewed: [.init(instance: "i", tabId: 1, at: now)], closedTabs: [closed], savedAt: now)
    check(Mirror(reflecting: cleanupSaved).children.count == 3 && filled(cleanupSaved) && roundTrips(cleanupSaved),
          "TabCleanup.Saved: every property is saved and read (update its CodingKeys and init(from:) for a new one)")
    let state = TabStore.SavedState(
        cleanup: cleanupSaved, bookmarks: [item], favorites: ["default": [item]], pinned: ["default": [item]],
        pinnedTree: ["default": [.bookmark(item), .folder(folder)]],
        names: [TabStore.SavedName(instance: "i", tabId: 1, name: CustomName(name: "n", url: "u"))],
        orphanNames: ["u": "n"], bookmarkTabs: [BookmarkTabs.Saved(instance: "i", tabId: 1, bookmark: item.id)], instances: ["i"])
    check(Mirror(reflecting: state).children.count == 9 && filled(state) && roundTrips(state),
          "SavedState: every property is saved and read (update its CodingKeys, init(from:), encode(to:) and this check for a new one)")
}

// MARK: - Favorites and a Pinned list for each profile (#34, #38)

// Each Safari profile runs its own copy of the extension. Safari sends each copy's messages with the
// profile's UUID, except the default profile's, whose copy also reports private windows.
let defaultCopy = "copy-default"
let workCopy = "copy-work"
let workUUID = "8B1A3C55-1D2E-4F60-8A7B-9C0D1E2F3A4B"
let work = ProfileKey(rawValue: workUUID)

typealias PageTabs = [(id: Int, url: String)]

/// A snapshot from one copy of the extension. `profile` is the UUID Safari sends with it (none for the
/// default profile). Each window is (id, whether it's private, its tabs as (id, page)).
func spaceSnapshot(
    seq: Int,
    from copy: String,
    profile: String? = nil,
    focused: Int,
    lastFocused: Int? = nil,
    focusChangedAt: Double,
    _ windows: [(id: Int, incognito: Bool, tabs: PageTabs)],
    active: Set<Int>,
    audible: Set<Int> = [],
    muted: Set<Int> = []
) -> [String: Any] {
    var object: [String: Any] = [
        "type": "snapshot", "instance": copy, "seq": seq, "focusedWindowId": focused,
        "lastFocusedWindowId": lastFocused ?? focused, "focusChangedAt": focusChangedAt,
        "startedAt": nowMilliseconds() + 1,
        "windows": windows.map { window -> [String: Any] in
            ["id": window.id, "focused": window.id == focused, "incognito": window.incognito,
             "tabs": window.tabs.enumerated().map { position, tab -> [String: Any] in
                 ["id": tab.id, "windowId": window.id, "index": position, "title": "Page \(tab.id)", "url": tab.url,
                  "active": active.contains(tab.id), "pinned": false, "audible": audible.contains(tab.id), "muted": muted.contains(tab.id),
                  "loading": false]
             }]
        },
    ]
    if let profile { object["profile"] = profile }
    return object
}

/// Safari with two profiles. The default profile's copy has window 1 (tabs 1 and 2) and private
/// window 3 (tab 30); the Work profile's copy has window 5 (tabs 50 and 51).
final class Spaces {
    enum Window { case personal, privateBrowsing, work }

    let store: TabStore
    private(set) var commands: [[String: Any]] = []
    var personalTabs: PageTabs = [(1, "https://example.com/1"), (2, "https://example.com/2")]
    var privateTabs: PageTabs = [(30, "https://example.com/30")]
    var workTabs: PageTabs = [(50, "https://example.com/50"), (51, "https://example.com/51")]
    /// The tab showing in each window, by window id.
    var active: [Int: Int] = [1: 1, 3: 30, 5: 50]
    /// Tabs playing sound, and muted tabs, as Safari reports them (#89).
    var audible: Set<Int> = []
    var muted: Set<Int> = []
    private var seq = 0
    private var focusClock = 10.0
    private(set) var front = Window.personal

    /// A store that keeps its state at `stateURL`, which has heard from both copies with the default
    /// profile's window in front. With `other`, Safari has the tabs that one had.
    init(stateURL: URL? = nil, tabsOf other: Spaces? = nil) {
        storeCount += 1
        store = TabStore(stateURL: stateURL ?? stateFolder.appending(path: "state-\(storeCount).json"))
        if let other {
            personalTabs = other.personalTabs
            privateTabs = other.privateTabs
            workTabs = other.workTabs
            active = other.active
        }
        store.sendCommand = { [unowned self] command, _ in self.commands.append(command) }
        show(.personal)
    }

    /// Both copies report, with `window` in front: its copy changed focus last.
    func show(_ window: Window) {
        front = window
        seq += 1
        focusClock += 1
        let shown = Set(active.values)
        let defaultInFront = window != .work
        send(store, spaceSnapshot(
            seq: seq, from: defaultCopy, focused: defaultInFront ? (window == .personal ? 1 : 3) : -1, lastFocused: window == .privateBrowsing ? 3 : 1,
            focusChangedAt: defaultInFront ? focusClock : focusClock - 0.5,
            [(1, false, personalTabs), (3, true, privateTabs)], active: shown, audible: audible, muted: muted
        ))
        send(store, spaceSnapshot(
            seq: seq, from: workCopy, profile: workUUID, focused: defaultInFront ? -1 : 5, lastFocused: 5,
            focusChangedAt: defaultInFront ? focusClock - 0.5 : focusClock,
            [(5, false, workTabs)], active: shown, audible: audible, muted: muted
        ))
    }

    /// Opens the bookmark as a click does, answers the extension's `create` with tab `tabId`, and puts
    /// that tab in the window it was asked for, showing. Says which copy and window it was asked of.
    @discardableResult
    func openAndCreate(_ bookmark: Bookmark, tabId: Int, inNewTab: Bool = false, line: Int = #line) -> (copy: String, windowId: Int)? {
        let before = creates(commands).count
        store.open(bookmark, inNewTab: inNewTab)
        guard creates(commands).count == before + 1, let command = creates(commands).last,
              let requestId = command["requestId"] as? String, let copy = command["instance"] as? String,
              let windowId = command["windowId"] as? Int else {
            check(false, "opening the bookmark asks Safari for a new tab", line: line)
            return nil
        }
        send(store, ["type": "created", "instance": copy, "requestId": requestId, "tabId": tabId])
        switch windowId {
        case 1: personalTabs.append((tabId, bookmark.url))
        case 3: privateTabs.append((tabId, bookmark.url))
        case 5: workTabs.append((tabId, bookmark.url))
        default: check(false, "the tab opens in one of the windows", line: line)
        }
        active[windowId] = tabId
        show(front)
        return (copy, windowId)
    }

    func key(_ tabId: Int) -> TabKey {
        TabKey(instance: workTabs.contains { $0.id == tabId } ? workCopy : defaultCopy, tabId: tabId)
    }

    func tab(_ tabId: Int) -> BrowserTab {
        store.tab(for: key(tabId))!
    }
}

/// The favorites of `profile` (the default one unless given).
func favorites(_ store: TabStore, _ profile: ProfileKey = .defaultProfile) -> [Bookmark] {
    store.bookmarks(in: .favorites(profile))
}

/// The pinned items of `profile` (the default one unless given).
func pinned(_ store: TabStore, _ profile: ProfileKey = .defaultProfile) -> [Bookmark] {
    store.bookmarks(in: .pinned(profile))
}

do {
    // Each profile has its own Favorites and Pinned list, which follow the window in front (#38).
    let spaces = Spaces()
    let store = spaces.store
    check(store.currentWindowProfile == .defaultProfile, "a window of the copy that sends no profile is the default profile's")
    check(store.currentFavoritesList == .favorites(.defaultProfile) && store.currentPinnedList == .pinned(.defaultProfile),
          "and the sidebar shows the default profile's Favorites and Pinned list")
    store.addBookmarkForCurrentTab()
    check(pinned(store).map(\.url) == ["https://example.com/1"], "Add Bookmark pins the current tab in the profile's Pinned list")
    check(favorites(store).isEmpty, "not in Favorites")
    check(pinned(store).first.flatMap(store.openTab(for:))?.id == 1 && listedIds(store) == [2], "the pinned item owns the tab, which leaves Tabs")
    let home = bookmark(store, news)
    check(favorites(store).map(\.id) == [home.id], "a favorite added here is the default profile's")

    spaces.show(.work)
    check(store.currentWindowProfile == work, "a window of another copy is the profile whose UUID Safari sends with it")
    check(store.currentFavoritesList == .favorites(work) && store.currentPinnedList == .pinned(work),
          "switching to it swaps Favorites and Pinned together, at once")
    check(favorites(store, work).isEmpty && pinned(store, work).isEmpty, "another profile starts with neither")
    let current = store.currentWindow!
    check(!store.bookmarkIds(shownIn: current.window, instance: current.instance).contains(home.id),
          "the default profile's favorite doesn't show in Work's window")
    store.addBookmarkForCurrentTab()
    let office = bookmark(store, "https://work.example/", to: .favorites(work))
    check(pinned(store, work).map(\.url) == ["https://example.com/50"] && favorites(store, work).map(\.id) == [office.id],
          "Work gets lists of its own")
    check(pinned(store).count == 1 && favorites(store).map(\.id) == [home.id], "and the default profile's stay as they were")

    spaces.show(.personal)
    check(store.currentFavoritesList == .favorites(.defaultProfile) && listedIds(store) == [2],
          "back in the default profile's window, its own lists show again, its pinned tab still out of Tabs")
    store.dockedWindowTitle = "Work — Page 50"
    check(store.currentFavoritesList == .favorites(work) && store.currentPinnedList == .pinned(work),
          "both follow the window the sidebar is docked to, as soon as its title says which")
}

do {
    // A private window belongs to no profile: it shows Tabs only, and offers nothing to add to (#38).
    let spaces = Spaces()
    let store = spaces.store
    let home = bookmark(store, news)
    _ = bookmark(store, "https://docs.example/", to: .pinned(.defaultProfile))
    spaces.show(.privateBrowsing)
    check(store.currentWindowProfile == nil, "a private window belongs to no profile, though the default profile's copy reports it")
    check(store.currentFavoritesList == nil && store.currentPinnedList == nil, "so it has no Favorites and no Pinned list")
    let current = store.currentWindow!
    check(store.bookmarkIds(shownIn: current.window, instance: current.instance).isEmpty, "and shows no favorite or pinned item")
    let sent = spaces.commands.count
    store.addBookmarkForCurrentTab()
    check(store.bookmarkLists.all.count == 2 && spaces.commands.count == sent, "Add Bookmark does nothing there")
    check(listedIds(store) == [30], "its tab stays under Tabs")
    // What a click would do, if anything there offered one: nothing, since the window's profile (none) doesn't list
    // the favorite (#48), so it never opens with the wrong logins or owns a tab there.
    let createsBefore = creates(spaces.commands).count
    store.open(home)
    check(creates(spaces.commands).count == createsBefore && store.bookmarkTabs.owners.isEmpty && listedIds(store) == [30],
          "a favorite never opens or owns a tab in a private window")
}

do {
    // #25's rules hold for favorites and pinned items alike.
    for list in [BookmarkList.favorites(.defaultProfile), .pinned(.defaultProfile)] {
        let spaces = Spaces()
        let store = spaces.store
        let name = list == .favorites(.defaultProfile) ? "a favorite" : "a pinned item"
        let saved = bookmark(store, news, to: list)
        check(store.pressBookmark(saved, command: false) && creates(spaces.commands).isEmpty,
              "pressing \(name) that's closed waits for the button to go up, so a drag doesn't open it")
        spaces.openAndCreate(saved, tabId: 10)
        check(store.openTab(for: saved)?.id == 10, "\(name), opened, owns the new tab")
        check(listedIds(store) == [1, 2], "which isn't listed under Tabs")
        check(store.openTab(for: saved)?.active == true, "and is highlighted while that tab is active")

        spaces.active[1] = 1
        spaces.personalTabs[2].url = elsewhere
        spaces.show(.personal)
        check(store.openTab(for: saved)?.id == 10, "browsing elsewhere in its tab keeps it \(name)'s")
        check(!store.pressBookmark(saved, command: false) && activations(spaces.commands).last == 10,
              "pressing \(name) that's open switches to its tab on mouse-down")
        let createsBefore = creates(spaces.commands).count
        check(store.pressBookmark(saved, command: true) && creates(spaces.commands).count == createsBefore,
              "with ⌘ the press waits for the button to go up")
        spaces.openAndCreate(saved, tabId: 11, inNewTab: true)
        check(store.openTab(for: saved)?.id == 10 && listedIds(store) == [1, 2, 11], "and ⌘-click opens an ordinary new tab")

        check(store.closeBookmarkTab(saved.id) && closes(spaces.commands).last == [10],
              "the − (and a middle click, and Close Tab) closes \(name)'s tab")
        check(store.openTab(for: saved) == nil, "and puts it back to closed at once")
        let sent = spaces.commands.count
        check(!store.closeBookmarkTab(saved.id) && spaces.commands.count == sent, "a middle click on \(name) that's closed does nothing")
    }
}

do {
    // A favorite never owns a tab of another profile's window (#38).
    let spaces = Spaces()
    let store = spaces.store
    let home = bookmark(store, news)
    spaces.openAndCreate(home, tabId: 10)
    spaces.show(.work)
    check(store.openTab(for: home) == nil, "a default-profile favorite open in its own window is nothing in Work's")
    // Neither of these can be done from the sidebar, which shows Work's lists here; the store refuses them anyway.
    let createsBefore = creates(spaces.commands).count
    store.open(home)
    check(creates(spaces.commands).count == createsBefore && store.bookmarkTabs.owners == [spaces.key(10): home.id],
          "opening it from a Work window does nothing there: no tab opens with Work's logins, nor becomes its (#48)")
    spaces.workTabs.append((52, "https://other.example/"))
    spaces.show(.work)
    store.addBookmark(from: spaces.tab(50), instance: workCopy, to: .favorites(.defaultProfile))
    check(store.bookmarkTabs.owners.count == 1 && listedIds(store) == [50, 51, 52],
          "nor does making a default-profile favorite of a Work tab: the tab stays under Tabs")
    let office = bookmark(store, "https://work.example/", to: .favorites(work))
    let opened = spaces.openAndCreate(office, tabId: 53)
    check(opened?.copy == workCopy && opened?.windowId == 5 && store.openTab(for: office)?.id == 53,
          "a Work favorite opens in the Work window, through Work's copy, and owns its tab")
    check(store.bookmarkTabKeys == [spaces.key(10), spaces.key(53)], "cleanup keeps exactly the favorites' own tabs open")
}

do {
    // Dragging a tab onto Favorites or Pinned.
    let spaces = Spaces()
    let store = spaces.store
    store.addBookmark(from: spaces.tab(2), instance: defaultCopy, to: .pinned(.defaultProfile), at: 0)
    check(pinned(store).first?.url == "https://example.com/2", "a tab dropped on Pinned becomes a pinned item")
    check(pinned(store).first.flatMap(store.openTab(for:))?.id == 2 && listedIds(store) == [1], "that owns the tab")
    store.addBookmark(from: spaces.tab(1), instance: defaultCopy, to: .favorites(.defaultProfile), at: 0)
    check(favorites(store).first?.url == "https://example.com/1" && favorites(store).first.flatMap(store.openTab(for:))?.id == 1,
          "a tab dropped on Favorites becomes a favorite that owns the tab")
    check(listedIds(store).isEmpty, "so both left Tabs")
}

do {
    // Moving between Favorites and Pinned, and reordering, within the profile.
    let spaces = Spaces()
    let store = spaces.store
    let saved = bookmark(store, news)
    let docs = bookmark(store, "https://docs.example/")
    spaces.openAndCreate(saved, tabId: 10)

    store.moveBookmark(saved.id, to: .pinned(.defaultProfile), at: 0)
    check(favorites(store).map(\.id) == [docs.id] && pinned(store).map(\.id) == [saved.id],
          "Move to Pinned takes a favorite out of the profile's Favorites into its Pinned list")
    check(store.openTab(for: saved)?.id == 10 && listedIds(store) == [1, 2], "keeping its tab")
    store.moveBookmark(saved.id, to: .favorites(.defaultProfile), at: 1)
    check(favorites(store).map(\.id) == [docs.id, saved.id] && pinned(store).isEmpty,
          "Move to Favorites, or a drop there, puts it back where it's dropped")
    check(store.openTab(for: saved)?.id == 10, "still keeping its tab")

    store.moveBookmark(saved.id, to: .pinned(work), at: 0)
    store.moveBookmark(docs.id, to: .favorites(work), at: 0)
    check(favorites(store).map(\.id) == [docs.id, saved.id] && pinned(store, work).isEmpty && favorites(store, work).isEmpty,
          "a move to another profile's list is refused: lists stay within their profile")

    store.moveBookmark(saved.id, to: .favorites(.defaultProfile), at: 0)
    check(favorites(store).map(\.id) == [saved.id, docs.id], "favorites reorder by dragging")
    store.moveBookmark(docs.id, to: .pinned(.defaultProfile), at: 5)
    store.moveBookmark(saved.id, to: .pinned(.defaultProfile), at: 0)
    check(pinned(store).map(\.id) == [saved.id, docs.id], "a drop past the end of a list goes at its end")
    store.moveBookmark(saved.id, to: .pinned(.defaultProfile), at: 1)
    check(pinned(store).map(\.id) == [docs.id, saved.id], "and pinned items reorder too")
    let ids = store.bookmarkLists.all.map(\.id)
    check(Set(ids).count == ids.count && ids.count == 2, "a bookmark is in one list only, with its own id")
}

do {
    // Everything survives saving and loading, and `bookmarks` holds the default profile's favorites (#38).
    storeCount += 1
    let url = stateFolder.appending(path: "state-\(storeCount).json")
    let spaces = Spaces(stateURL: url)
    let store = spaces.store
    let home = bookmark(store, news)
    let here = bookmark(store, "https://docs.example/", to: .pinned(.defaultProfile))
    let there = bookmark(store, "https://work.example/", to: .pinned(work))
    let office = bookmark(store, "https://office.example/", to: .favorites(work))
    spaces.openAndCreate(here, tabId: 10)
    spaces.openAndCreate(home, tabId: 11)
    spaces.show(.work)
    spaces.openAndCreate(there, tabId: 52)
    spaces.openAndCreate(office, tabId: 53)
    store.beginRename(.bookmark(there.id))
    store.commitRename("Renamed")
    check(pinned(store, work).first?.title == "Renamed", "a pinned item can be renamed")
    store.save()

    let json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
    let urls = { (list: Any?) in (list as? [[String: Any]])?.compactMap { $0["url"] as? String } ?? [] }
    check(urls(json["bookmarks"]) == [news], "state.json keeps the default profile's favorites under bookmarks, for Side Tabs 1.2.5")
    let savedFavorites = json["favorites"] as? [String: Any] ?? [:]
    check(urls(savedFavorites["default"]) == [news] && urls(savedFavorites[workUUID]) == ["https://office.example/"] && savedFavorites.count == 2,
          "and every profile's favorites under favorites, by the profile's key")
    let savedPinned = json["pinned"] as? [String: Any] ?? [:]
    check(urls(savedPinned["default"]) == ["https://docs.example/"] && urls(savedPinned[workUUID]) == ["https://work.example/"],
          "and each profile's Pinned list under pinned")

    let reloaded = Spaces(stateURL: url, tabsOf: spaces)
    check(reloaded.store.bookmarkLists == store.bookmarkLists, "the lists load back as they were, with their ids, names and order")
    check(reloaded.store.bookmarkTabs.owners == store.bookmarkTabs.owners, "and so do their tabs")
    check(reloaded.store.currentFavoritesList == .favorites(.defaultProfile) && reloaded.store.openTab(for: here)?.id == 10
          && reloaded.store.openTab(for: home)?.id == 11, "the default profile's window shows its own lists, with their tabs")
    reloaded.show(.work)
    check(pinned(reloaded.store, work).map(\.title) == ["Renamed"] && favorites(reloaded.store, work).map(\.id) == [office.id],
          "and Work's window shows Work's")
    check(reloaded.store.openTab(for: there)?.id == 52 && reloaded.store.openTab(for: office)?.id == 53 && listedIds(reloaded.store) == [50, 51],
          "with their tabs still theirs")
}

do {
    // An old state.json, with `bookmarks` only: they're the default profile's favorites, and other profiles have none.
    storeCount += 1
    let url = stateFolder.appending(path: "state-\(storeCount).json")
    try! FileManager.default.createDirectory(at: stateFolder, withIntermediateDirectories: true)
    let old = #"{"bookmarks":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Old","url":"https://old.example/"},{"id":"7A9619FF-8B86-D011-B42D-00C04FC964FF","title":"Older","url":"https://older.example/"}],"names":[],"orphanNames":{},"bookmarkTabs":[{"instance":"copy-default","tabId":2,"bookmark":"6F9619FF-8B86-D011-B42D-00C04FC964FF"}],"instances":["copy-default"]}"#
    try! old.write(to: url, atomically: true, encoding: .utf8)
    let spaces = Spaces(stateURL: url)
    let store = spaces.store
    check(favorites(store).map(\.title) == ["Old", "Older"], "an old state.json's bookmarks load as the default profile's favorites, in order")
    check(store.bookmarkLists.pinned.isEmpty && store.bookmarkLists.favorites.keys.elementsEqual([.defaultProfile]),
          "no other profile has any favorites, and nobody has anything pinned")
    check(favorites(store).first.flatMap(store.openTab(for:))?.id == 2 && listedIds(store) == [1], "a bookmark's tab stays its own as a favorite")
    spaces.show(.work)
    check(store.currentWindow.map { store.bookmarkIds(shownIn: $0.window, instance: $0.instance).isEmpty } == true, "Work's window shows none of them")
    store.save()
    let json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
    let ids = { (list: Any?) in (list as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? [] }
    check(ids(json["bookmarks"]) == ["6F9619FF-8B86-D011-B42D-00C04FC964FF", "7A9619FF-8B86-D011-B42D-00C04FC964FF"],
          "saved again, they're still under bookmarks with their ids")
    check(ids((json["favorites"] as? [String: Any])?["default"]) == ids(json["bookmarks"]), "and under favorites as the default profile's")
}

do {
    // A state.json from when favorites were shared (#34): a favorite could own a tab in another profile's
    // window or a private one. It's the default profile's favorite now, and lets go of those tabs.
    storeCount += 1
    let url = stateFolder.appending(path: "state-\(storeCount).json")
    let id = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
    let shared = #"{"bookmarks":[{"id":"\#(id)","title":"Shared","url":"https://news.example/"}],"pinned":{},"names":[],"orphanNames":{},"bookmarkTabs":[{"instance":"copy-default","tabId":2,"bookmark":"\#(id)"},{"instance":"copy-default","tabId":30,"bookmark":"\#(id)"},{"instance":"copy-work","tabId":51,"bookmark":"\#(id)"}],"instances":["copy-default","copy-work"]}"#
    try! shared.write(to: url, atomically: true, encoding: .utf8)
    let spaces = Spaces(stateURL: url)
    let store = spaces.store
    check(favorites(store).map(\.id.uuidString) == [id], "a shared favorite becomes the default profile's")
    check(store.bookmarkTabs.owners == [spaces.key(2): UUID(uuidString: id)!], "it keeps its tab in the default profile's window only")
    spaces.show(.work)
    check(listedIds(store) == [50, 51], "its old tab in Work's window is back under Tabs")
    spaces.show(.privateBrowsing)
    check(listedIds(store) == [30], "and so is its tab in the private window")
}

do {
    // Use `favorites` when it's there: `bookmarks` only mirrors the default profile's.
    storeCount += 1
    let url = stateFolder.appending(path: "state-\(storeCount).json")
    let file = #"{"bookmarks":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Mirror","url":"https://a.example/"}],"favorites":{"\#(workUUID)":[{"id":"7A9619FF-8B86-D011-B42D-00C04FC964FF","title":"Work","url":"https://b.example/"}]},"names":[],"orphanNames":{}}"#
    try! file.write(to: url, atomically: true, encoding: .utf8)
    let store = TabStore(stateURL: url)
    check(favorites(store).isEmpty && favorites(store, work).map(\.title) == ["Work"], "with favorites in the file, bookmarks isn't read again")
}

do {
    // Ids stay unique across every list, even in a state.json edited by hand.
    storeCount += 1
    let url = stateFolder.appending(path: "state-\(storeCount).json")
    let id = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
    let edited = #"{"bookmarks":[],"favorites":{"default":[{"id":"\#(id)","title":"A","url":"https://a.example/"}],"\#(workUUID)":[{"id":"\#(id)","title":"C","url":"https://c.example/"}]},"pinned":{"default":[{"id":"\#(id)","title":"B","url":"https://b.example/"}]},"names":[],"orphanNames":{}}"#
    try! edited.write(to: url, atomically: true, encoding: .utf8)
    let store = TabStore(stateURL: url)
    let ids = store.bookmarkLists.all.map(\.id)
    check(ids.count == 3 && Set(ids).count == 3, "a repeated id gets a new one, so each bookmark keeps its own")
    check(favorites(store).first?.id.uuidString == id, "the default profile's favorite keeps the id it had")
}

do {
    // After Safari restarts, a favorite or pinned item only gets back a tab of its own profile.
    let spaces = Spaces()
    let store = spaces.store
    let pinnedItem = bookmark(store, news, to: .pinned(work))
    let favorite = bookmark(store, "https://work.example/", to: .favorites(work))
    spaces.show(.work)
    spaces.openAndCreate(pinnedItem, tabId: 52)
    spaces.openAndCreate(favorite, tabId: 53)
    store.safariDidTerminate()
    send(store, spaceSnapshot(seq: 1, from: "restarted-default", focused: 7, focusChangedAt: 100,
                              [(7, false, [(70, news), (71, "https://work.example/")]), (9, true, [(90, "https://work.example/")])], active: [70, 90]))
    check(store.bookmarkTabs.owners.isEmpty, "restored tabs of another profile, or a private window, on their pages don't become theirs")
    check(listedIds(store) == [70, 71], "and stay under Tabs")
    send(store, spaceSnapshot(seq: 1, from: "restarted-work", profile: workUUID, focused: 8, focusChangedAt: 101,
                              [(8, false, [(80, news), (81, "https://work.example/")])], active: [80]))
    check(store.bookmarkTabs.owners == [TabKey(instance: "restarted-work", tabId: 80): pinnedItem.id, TabKey(instance: "restarted-work", tabId: 81): favorite.id],
          "tabs of their own profile do")
}

// MARK: - Copies of the extension that go quiet or are replaced (#31)

/// A message other than a snapshot from a copy of the extension. `profile` is what the extension's handler
/// adds: the profile's UUID, absent for the default profile.
func message(_ type: String, from copy: String, in profile: String? = nil, _ fields: [String: Any] = [:]) -> [String: Any] {
    var object: [String: Any] = ["type": type, "instance": copy]
    if let profile { object["profile"] = profile }
    return object.merging(fields) { $1 }
}

/// Sends a message and returns the store's reply.
func reply(_ store: TabStore, _ object: [String: Any]) -> [String: Any] {
    let data = try! JSONSerialization.data(withJSONObject: object)
    return store.handleMessage(type: object["type"] as! String, payload: data, object: object)
}

/// How long a copy can be silent before it's quiet (40 s since #80).
let quiet = CopySilence.allowance

do {
    // A copy that sends nothing for the allowance (`quiet`) is quiet: its windows are hidden until it speaks again.
    let (store, _) = makeStore()
    var ahead: TimeInterval = 0
    store.uptime = { ProcessInfo.processInfo.systemUptime + ahead }
    check(store.liveInstances == [instance], "a copy that has sent a snapshot is live")
    check(store.hasLiveCopy(profile: nil), "so its profile, the default one, has a live copy")
    ahead = quiet - 1
    store.noteQuietCopies()
    check(store.currentWindow?.window.id == 1, "\(Int(quiet) - 1) s without a message isn't quiet yet")
    _ = reply(store, message("heartbeat", from: instance, ["seq": 1]))
    ahead = quiet - 1 + quiet - 5
    store.noteQuietCopies()
    check(store.currentWindow?.window.id == 1, "a heartbeat counts as a message: 25 s after it the copy isn't quiet")
    ahead = quiet - 1 + quiet + 1
    store.noteQuietCopies()
    check(store.liveInstances.isEmpty, "after \(Int(quiet)) s without any message the copy is quiet")
    check(store.currentWindow == nil, "and its window isn't shown")
    check(store.snapshots[instance] != nil, "but its snapshot is kept")
    check(!store.hasLiveCopy(profile: nil), "and its profile has no live copy")
    let answer = reply(store, message("heartbeat", from: instance, ["seq": 1]))
    check(store.currentWindow?.window.id == 1, "when it speaks again, its window is shown again")
    check(answer["needSnapshot"] as? Bool == true, "and it's asked for a new snapshot, though it had sent its last one")
    check(store.liveInstances == [instance] && store.hasLiveCopy(profile: nil), "and it's live")
    let next = reply(store, message("heartbeat", from: instance, ["seq": 1]))
    check(next["needSnapshot"] as? Bool == false, "after that, heartbeats are answered as before")
}

do {
    // One profile's copy goes quiet; another's goes on. Only the quiet one's windows are hidden, whatever the
    // docked window's title says.
    let (store, commands) = makeStore()
    var ahead: TimeInterval = 0
    store.uptime = { ProcessInfo.processInfo.systemUptime + ahead }
    let work = "WORK-PROFILE"
    send(store, pagesSnapshot(seq: 2, from: "work-copy", in: work, focused: 5, [(5, [(50, "https://example.com/5")])], active: [50]))
    check(store.currentWindow?.instance == "work-copy", "the window focused last, the work profile's, is shown")
    check(store.hasLiveCopy(profile: work) && store.hasLiveCopy(profile: nil), "both profiles have a live copy")
    store.dockedWindowTitle = "Work — Page 50"
    check(store.currentWindow?.window.id == 5, "the docked window's title picks the work window")
    ahead = 20
    _ = reply(store, message("heartbeat", from: instance, ["seq": 1]))
    ahead = quiet + 1
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "the copy that went silent is quiet, the other isn't")
    check(!store.hasLiveCopy(profile: work) && store.hasLiveCopy(profile: nil), "so only the default profile has a live copy")
    check(store.currentWindow?.instance == instance, "the quiet copy's window isn't shown, even though the docked window's title fits it")
    let before = commands().filter { $0["action"] as? String == "snapshot" }.count
    store.dockedWindowTitle = "Work — Page 51"
    store.dockedWindowTitle = "Work — Page 50"
    wait(TabStore.dockedAskWait + 0.1)
    check(commands().filter { $0["action"] as? String == "snapshot" }.count > before,
        "a docked window only a quiet copy reports counts as unknown, so Safari is asked for snapshots")
}

do {
    // Whether the extension lacks website access is told from the tabs of the copies that are live, not from
    // what a quiet copy last said.
    let (store, _) = makeStore()
    var ahead: TimeInterval = 0
    store.uptime = { ProcessInfo.processInfo.systemUptime + ahead }
    var bare = pagesSnapshot(seq: 1, from: "bare-copy", in: "BARE-PROFILE", [(9, [(90, "")])])
    bare["windows"] = [["id": 9, "focused": false, "incognito": false, "tabs": [["id": 90, "windowId": 9, "index": 0,
        "active": true, "pinned": false, "audible": false, "muted": false, "loading": false]]]]
    send(store, bare)
    check(!store.lacksWebsiteAccess, "while one copy's tabs show URLs, there's website access")
    ahead = 20
    _ = reply(store, message("heartbeat", from: "bare-copy", ["seq": 1]))
    ahead = quiet + 1
    store.noteQuietCopies()
    check(store.lacksWebsiteAccess, "once that copy is quiet, the live copy's tabs without URLs say there isn't")
}

do {
    // When the extension reloads or is reinstalled, a new copy of each profile starts. Its first message, of any
    // kind, replaces the old copy of its profile, which has stopped.
    let (store, _) = makeStore()
    _ = reply(store, message("hello", from: "new-copy", ["launchApp": true]))
    check(store.snapshots[instance] == nil, "a newer copy of the same profile replaces the old one, and the old one's snapshot goes")
    check(store.liveInstances == ["new-copy"], "only the newer copy is live")
    check(store.currentWindow == nil, "the old copy's window isn't shown")
    send(store, pagesSnapshot(seq: 1, from: "new-copy", focused: 7, [(7, [(70, "https://example.com/1")])], active: [70]))
    check(store.currentWindow?.instance == "new-copy" && store.currentWindow?.window.id == 7, "the new copy's window is")

    // Messages from the old copy that were still on their way are ignored.
    send(store, snapshotObject(seq: 9, active: 2))
    check(store.snapshots[instance] == nil, "a late snapshot from the replaced copy doesn't bring it back")
    let answer = reply(store, message("heartbeat", from: instance, ["seq": 9]))
    check(answer["needSnapshot"] == nil && !store.liveInstances.contains(instance), "nor does a late heartbeat")
    check(store.currentWindow?.instance == "new-copy", "the new copy's window stays shown")
}

do {
    // Copies are matched by profile: the UUID the extension's handler adds, or none for the default profile.
    let (store, _) = makeStore()
    send(store, pagesSnapshot(seq: 1, from: "work-copy", in: "WORK", focused: 5, [(5, [(50, "https://example.com/5")])]))
    send(store, pagesSnapshot(seq: 1, from: "home-copy", in: "HOME", focused: 6, [(6, [(60, "https://example.com/6")])]))
    check(Set(store.snapshots.keys) == [instance, "work-copy", "home-copy"], "copies of other profiles replace nothing")
    _ = reply(store, message("heartbeat", from: "work-copy-2", in: "WORK", ["seq": 0]))
    check(store.snapshots["work-copy"] == nil, "a newer copy with the same profile UUID replaces the old one")
    check(Set(store.snapshots.keys) == [instance, "home-copy"], "and only that one")
    check(store.liveInstances == [instance, "home-copy", "work-copy-2"], "the newer copy is live, though it hasn't sent a snapshot yet")
    check(store.hasLiveCopy(profile: "WORK") && store.hasLiveCopy(profile: "HOME") && !store.hasLiveCopy(profile: "OTHER"),
        "and each profile with a running copy has a live copy")
    _ = reply(store, message("heartbeat", from: "work-copy-2", ["seq": 0]))
    check(store.hasLiveCopy(profile: "WORK"), "a message without a profile from a copy known to have one doesn't make it the default profile's")
    _ = reply(store, message("hello", from: "default-copy-2"))
    check(store.liveInstances == ["home-copy", "work-copy-2", "default-copy-2"],
        "so a newer copy of the default profile replaces only the default profile's old copy")
}

do {
    // A replaced copy that keeps sending for the allowance is running after all (a second Safari, say). It's taken back,
    // and doesn't replace the newer copy in turn.
    let (store, _) = makeStore()
    var ahead: TimeInterval = 0
    store.uptime = { ProcessInfo.processInfo.systemUptime + ahead }
    _ = reply(store, message("heartbeat", from: "second-copy", ["seq": 0]))
    check(store.snapshots[instance] == nil, "the newer copy replaces it")
    ahead = 10
    _ = reply(store, message("heartbeat", from: instance, ["seq": 1]))
    check(!store.liveInstances.contains(instance), "its heartbeat soon after is taken for one that was on its way")
    ahead = quiet + 1
    let answer = reply(store, message("heartbeat", from: instance, ["seq": 1]))
    check(store.liveInstances == [instance, "second-copy"], "still sending \(Int(quiet)) s after it was replaced, it's taken back")
    check(answer["needSnapshot"] as? Bool == true, "and asked for a snapshot")
    send(store, snapshotObject(seq: 2, active: 1))
    check(store.snapshots[instance] != nil, "which is applied")
    _ = reply(store, message("heartbeat", from: "second-copy", ["seq": 0]))
    check(store.liveInstances == [instance, "second-copy"], "and neither copy replaces the other after that")
}

do {
    // Safari quits: every copy is gone. After it starts again, its copies are new.
    let (store, _) = makeStore()
    store.safariDidTerminate()
    check(store.liveInstances.isEmpty && !store.hasLiveCopy(profile: nil), "after Safari quits, no copy is live")
    send(store, pagesSnapshot(seq: 1, from: "after-restart", focused: 3, [(3, [(30, "https://example.com/1")])], active: [30]))
    check(store.liveInstances == ["after-restart"] && store.currentWindow?.window.id == 3, "the copy that starts with Safari is")
}

do {
    // A quiet copy keeps its bookmarks' tabs, cleanup's clocks and custom names, so a pause under load loses
    // nothing. Once a newer copy of its profile replaces it, they go through the paths for a copy that's gone:
    // the clocks are dropped, and the bookmark and the name go to the new copy's tab on the same page.
    let (store, commands) = makeStore()
    var ahead: TimeInterval = 0
    store.uptime = { ProcessInfo.processInfo.systemUptime + ahead }
    store.cleanup.setOn(true, tabs: store.snapshots)
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, news)])], active: [1]))
    store.beginRename(.tab(TabKey(instance: instance, tabId: 1)))
    store.commitRename("Mine")
    let old = { (tabId: Int) in TabKey(instance: instance, tabId: tabId) }
    check(store.bookmarkTabs.owners[old(10)] == saved.id, "the bookmark has its tab")
    check(store.cleanup.lastViewed[old(1)] != nil && store.cleanup.lastViewed[old(10)] != nil, "the tabs have clocks")
    check(store.hasCustomName(old(1)), "and a tab has a custom name")

    ahead = quiet + 1
    store.noteQuietCopies()
    check(store.currentWindow == nil, "the copy is quiet")
    check(store.bookmarkTabs.owners[old(10)] == saved.id, "a quiet copy's bookmark's tab stays the bookmark's")
    check(store.cleanup.lastViewed[old(1)] != nil && store.cleanup.lastViewed[old(10)] != nil, "its tabs keep their clocks")
    check(store.hasCustomName(old(1)), "and their custom names")

    // Another profile's copy starting meanwhile takes none of it.
    send(store, pagesSnapshot(seq: 1, from: "work-copy", in: "WORK", focused: 5, [(5, [(50, news), (51, "https://example.com/1")])], active: [50]))
    check(store.bookmarkTabs.owners[old(10)] == saved.id, "a new copy of another profile starting meanwhile leaves the bookmark's tab alone")
    check(store.bookmarkTabs.owners[TabKey(instance: "work-copy", tabId: 50)] == nil, "and its tab on the saved page doesn't take it")
    check(store.hasCustomName(old(1)) && !store.hasCustomName(TabKey(instance: "work-copy", tabId: 51)), "nor the custom name")
    check(store.cleanup.lastViewed[old(1)] != nil, "and the clocks stay")

    send(store, pagesSnapshot(seq: 3, [(1, [(1, "https://example.com/1"), (10, news)])], active: [10]))
    check(store.currentWindow?.instance == instance, "when the copy speaks again, its window is back")
    check(store.openTab(for: saved)?.id == 10, "with the bookmark's tab still its own")

    // Side Tabs is turned off in the profile, and later on again: a newer copy of the profile starts.
    ahead = 2 * quiet + 10
    store.noteQuietCopies()
    send(store, pagesSnapshot(seq: 1, from: "newer-copy", focused: 8, [(8, [(81, "https://example.com/1"), (82, news)])], active: [81]))
    check(store.snapshots[instance] == nil, "once a newer copy of its profile reports, the old copy is gone")
    check(store.bookmarkTabs.owners[old(10)] == nil, "its bookmark's tab is no longer the bookmark's")
    check(store.bookmarkTabs.owners[TabKey(instance: "newer-copy", tabId: 82)] == saved.id, "the new copy's tab on the saved page is")
    check(!store.cleanup.lastViewed.keys.contains { $0.instance == instance }, "the old copy's clocks are dropped")
    check(store.cleanup.lastViewed[TabKey(instance: "newer-copy", tabId: 81)] != nil, "and the new copy's tabs have clocks")
    let renamed = store.tab(for: TabKey(instance: "newer-copy", tabId: 81))
    check(renamed.map { store.displayTitle(for: $0, instance: "newer-copy") } == "Mine", "the custom name goes to the new copy's tab on that page")
}

// MARK: - Asking for a missing snapshot without relying on a reply (#37)

/// The `snapshot` commands sent to a copy, or to every copy.
func snapshotCommands(_ commands: [[String: Any]], to copy: String) -> Int {
    commands.filter { $0["action"] as? String == "snapshot" && $0["instance"] as? String == copy }.count
}

do {
    // Replies can be lost for minutes after the extension reloads, so when a heartbeat shows a snapshot is
    // missing, the app asks with a command as well as in the reply.
    let (store, commands) = makeStore()
    var answer = reply(store, message("heartbeat", from: instance, ["seq": 1]))
    check(snapshotCommands(commands(), to: instance) == 0 && answer["needSnapshot"] as? Bool == false,
        "a heartbeat naming the snapshot the app has asks for nothing")
    answer = reply(store, message("heartbeat", from: instance, ["seq": 3]))
    check(answer["needSnapshot"] as? Bool == true, "one naming a newer snapshot asks for it in the reply")
    check(snapshotCommands(commands(), to: instance) == 1, "and with a snapshot command to that copy")
    send(store, snapshotObject(seq: 3, active: 1))
    _ = reply(store, message("heartbeat", from: instance, ["seq": 3]))
    check(snapshotCommands(commands(), to: instance) == 1, "once the snapshot is there, no more commands")

    _ = reply(store, message("heartbeat", from: "work-copy", in: "WORK", ["seq": 0]))
    check(snapshotCommands(commands(), to: "work-copy") == 1, "a copy the app has no snapshot from is sent a snapshot command")

    // A copy that loses every reply never learns its snapshots were delivered, so its heartbeats say 0. The
    // app has its snapshot, so it doesn't make the copy build one on every heartbeat.
    _ = reply(store, message("heartbeat", from: instance, ["seq": 0]))
    check(snapshotCommands(commands(), to: instance) == 1, "a heartbeat saying 0 from a copy whose snapshot the app has sends no command")
}

do {
    // A copy back from being quiet is asked for a snapshot by command too.
    let (store, commands) = makeStore()
    var ahead: TimeInterval = 0
    store.uptime = { ProcessInfo.processInfo.systemUptime + ahead }
    ahead = quiet + 1
    store.noteQuietCopies()
    _ = reply(store, message("activated", from: instance, ["windowId": 1, "tabId": 2, "seq": 2]))
    check(snapshotCommands(commands(), to: instance) == 1, "a copy that speaks again after going quiet is sent a snapshot command")
}

// MARK: - Silence that doesn't count: sleep, the screen locked, Safari launching or in the background (#45)

/// The clocks a store reads, in the checks' hands. `wall` is the time of day, which runs on while the Mac
/// sleeps; `awake` is the Mac's awake time (ProcessInfo.systemUptime), which doesn't. `holds` is what
/// HoldWatcher would say is holding Safari's copies back.
final class Clocks {
    var wall: TimeInterval = 0
    var awake: TimeInterval = 0
    var holds: Set<CopySilence.Hold> = []
    let wallBase = Date()
    var awakeBase: TimeInterval = 0

    /// Time passes with the Mac awake.
    func pass(_ seconds: TimeInterval) {
        wall += seconds
        awake += seconds
    }

    /// The Mac sleeps: the time of day moves on, its awake time doesn't.
    func sleep(_ seconds: TimeInterval) {
        wall += seconds
    }
}

/// A store whose default-profile copy sent a snapshot just now, at awake time 0, on clocks the checks move.
func clockedStore() -> (TabStore, Clocks, sent: () -> [[String: Any]]) {
    let clocks = Clocks()
    storeCount += 1
    let store = TabStore(stateURL: stateFolder.appending(path: "state-\(storeCount).json"))
    // After the store has started listening, so its first `quiet` seconds are over at `awake` == `quiet`.
    clocks.awakeBase = ProcessInfo.processInfo.systemUptime
    store.clock = { clocks.wallBase.addingTimeInterval(clocks.wall) }
    store.uptime = { clocks.awakeBase + clocks.awake }
    store.currentHolds = { clocks.holds }
    var commands: [[String: Any]] = []
    store.sendCommand = { command, _ in commands.append(command) }
    send(store, snapshotObject(seq: 1, active: 1))
    return (store, clocks, { commands })
}

/// Sets what's holding the copies back, and tells the store, as HoldWatcher does on a notification.
func hold(_ store: TabStore, _ clocks: Clocks, _ holds: Set<CopySilence.Hold>) {
    clocks.holds = holds
    store.holdsMayHaveChanged()
}

/// The `snapshot` commands sent to every copy at once.
func broadcastSnapshots(_ commands: [[String: Any]]) -> Int {
    commands.filter { $0["action"] as? String == "snapshot" && $0["instance"] == nil }.count
}

/// The asks to stop heartbeating during a hold, and to start again when it ends (#80), sent to every copy.
func pauses(_ commands: [[String: Any]]) -> [[String: Any]] {
    commands.filter { $0["action"] as? String == "pauseHeartbeats" && $0["instance"] == nil }
}

func resumes(_ commands: [[String: Any]]) -> Int {
    commands.filter { $0["action"] as? String == "resumeHeartbeats" && $0["instance"] == nil }.count
}

func heartbeat(_ store: TabStore, from copy: String = instance, in profile: String? = nil) {
    _ = reply(store, message("heartbeat", from: copy, in: profile, ["seq": 1]))
}

do {
    // The maintainer's wake (#45): a copy's last heartbeat 3 s before the Mac slept for 110 s, and the first
    // check 2 s after it woke, before the copy's next heartbeat.
    let (store, clocks, commands) = clockedStore()
    clocks.pass(3)
    clocks.sleep(110)
    clocks.pass(2)
    store.noteQuietCopies()
    check(store.liveInstances == [instance] && store.currentWindow?.window.id == 1,
          "110 s asleep isn't silence: 2 s after waking, the copy is live and its window shown, even unheld")
    check(store.isConnected, "and the extension still counts as connected")

    // The same, with the notifications HoldWatcher passes on.
    hold(store, clocks, [.asleep])
    clocks.sleep(3600)
    // Dark wakes (Power Nap) run the awake clock while the Mac sleeps, and Safari not at all.
    clocks.pass(120)
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "nor are 120 s of awake time in dark wakes, while asleep")
    check(pauses(commands()).count == 1, "a check in a dark wake, the hold having lasted \(Int(CopySilence.pauseAfter)) s, asks the copies to stop heartbeating")
    let asked = broadcastSnapshots(commands())
    hold(store, clocks, [])
    check(broadcastSnapshots(commands()) == asked + 1, "waking asks every copy for a snapshot at once")
    check(resumes(commands()) == 1, "and to heartbeat again")
    clocks.pass(quiet - 1)
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "\(Int(quiet) - 1) s after waking, though silent for \(Int(quiet) + 124) s of awake time, the copy isn't quiet")
    // A copy that missed being told stays silent until its pause runs out, `pauseLength` after the last ask.
    clocks.pass(CopySilence.pauseLength)
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "nor within \(Int(quiet)) s of when a pause it missed the end of would run out")
    clocks.pass(2)
    store.noteQuietCopies()
    check(store.liveInstances.isEmpty, "but a copy that still hasn't spoken then is quiet: Side Tabs may really be off in its profile")
    check(broadcastSnapshots(commands()) == asked + 1, "and a check after waking doesn't ask again")
}

do {
    // After a wake, no profile counts as off until each copy has had its chance: its next heartbeat, with the
    // allowance #31 gives under load. Two profiles' copies, long after Side Tabs started.
    let (store, clocks, _) = clockedStore()
    let work = "WORK-PROFILE"
    send(store, pagesSnapshot(seq: 1, from: "work-copy", in: work, focused: 5, [(5, [(50, "https://example.com/5")])], active: [50]))
    for _ in 0..<20 {
        clocks.pass(5)
        heartbeat(store)
        heartbeat(store, from: "work-copy", in: work)
    }
    store.noteQuietCopies()
    check(store.copiesHaveHadTheirChance, "100 s after Side Tabs started, every copy has had its chance to speak")
    clocks.pass(4)
    hold(store, clocks, [.asleep, .displaysAsleep])
    clocks.sleep(7200)
    // (Less than `CopySilence.pauseAfter` of awake time in all, so the copies aren't asked to pause.)
    clocks.pass(20)
    hold(store, clocks, [.displaysAsleep])
    clocks.pass(5)
    store.noteQuietCopies()
    check(store.liveInstances == [instance, "work-copy"], "the Mac awake but its displays still asleep: still held")
    hold(store, clocks, [])
    clocks.pass(quiet - 1)
    store.noteQuietCopies()
    check(store.hasLiveCopy(profile: nil) && store.hasLiveCopy(profile: work),
          "\(Int(quiet) - 1) s after the displays woke, both profiles still have a live copy, so neither counts as off")
    check(store.copiesHaveHadTheirChance, "and the copies' chance isn't started over by a wake: profiles off before it stay off")
    heartbeat(store)
    clocks.pass(2)
    store.noteQuietCopies()
    check(store.hasLiveCopy(profile: nil) && !store.hasLiveCopy(profile: work),
          "the copy that spoke is live; the one silent for \(Int(quiet) + 1) s since waking is quiet, so its profile can count as off")
}

do {
    // The rest of the class: the screen locked, the screen saver, the session switched away and Safari hidden.
    // Safari's timers can be held back for minutes then, and the awake clock runs on.
    for held in [CopySilence.Hold.screenLocked, .screenSaver, .sessionInactive, .safariHidden] {
        let (store, clocks, commands) = clockedStore()
        clocks.pass(10)
        hold(store, clocks, [held])
        clocks.pass(600)
        store.noteQuietCopies()
        check(store.liveInstances == [instance], "10 min of \(held.rawValue) isn't silence")
        check(pauses(commands()).count == 1, "and the copies are asked to stop heartbeating meanwhile")
        let asked = broadcastSnapshots(commands())
        hold(store, clocks, [])
        check(broadcastSnapshots(commands()) == asked + 1, "when \(held.rawValue) ends, every copy is asked for a snapshot")
        check(resumes(commands()) == 1, "and to heartbeat again")
        clocks.pass(CopySilence.pauseLength + quiet - 1)
        store.noteQuietCopies()
        check(store.liveInstances == [instance], "a copy that missed that isn't quiet until its pause has run out and \(Int(quiet)) s more")
        clocks.pass(2)
        store.noteQuietCopies()
        check(store.liveInstances.isEmpty, "then a copy that hasn't spoken is")

        // A short hold: no pause is asked for, and silence counts from its end.
        let (short, shortClocks, shortCommands) = clockedStore()
        shortClocks.pass(10)
        hold(short, shortClocks, [held])
        shortClocks.pass(CopySilence.pauseAfter - 1)
        short.noteQuietCopies()
        hold(short, shortClocks, [])
        check(pauses(shortCommands()).isEmpty && resumes(shortCommands()) == 0,
              "\(Int(CopySilence.pauseAfter) - 1) s of \(held.rawValue): the copies aren't asked to stop heartbeating")
        shortClocks.pass(quiet - 1)
        short.noteQuietCopies()
        check(short.liveInstances == [instance], "\(Int(quiet) - 1) s after a short \(held.rawValue) ends, the copy isn't quiet")
        shortClocks.pass(2)
        short.noteQuietCopies()
        check(short.liveInstances.isEmpty, "but \(Int(quiet) + 1) s after, a copy that hasn't spoken is")
    }
}

do {
    // Holds overlap: the screen locks as the Mac sleeps, and stays locked after it wakes. Copies start over,
    // and are asked for snapshots, when the last hold ends, so the snapshot is current when the sidebar shows.
    let (store, clocks, commands) = clockedStore()
    hold(store, clocks, [.screenLocked])
    hold(store, clocks, [.screenLocked, .asleep])
    clocks.sleep(600)
    let asked = broadcastSnapshots(commands())
    hold(store, clocks, [.screenLocked])
    check(broadcastSnapshots(commands()) == asked, "woken, but still locked: no snapshot asked for yet")
    clocks.pass(300)
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "5 min at the lock screen isn't silence")
    hold(store, clocks, [])
    check(broadcastSnapshots(commands()) == asked + 1, "unlocking asks every copy for a snapshot")
    clocks.pass(quiet - 1)
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "and gives each copy \(Int(quiet)) s from then")

    // A hold that never ends wouldn't let a copy that stopped go quiet: HoldWatcher reads the holds afresh at
    // every check, and the store takes them as they are.
    clocks.holds = [.safariHidden]
    store.noteQuietCopies()
    clocks.pass(600)
    clocks.holds = []
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "a hold that ends without a notification is noticed at the next check")
    clocks.pass(quiet + 1)
    store.noteQuietCopies()
    check(store.liveInstances.isEmpty, "and \(Int(quiet) + 1) s later a copy that stopped is quiet")
}

do {
    // A copy that really stopped (Side Tabs turned off in its profile) still goes quiet after #31's time while
    // the Mac is awake, nothing holds the copies back, and Safari is in front.
    let (store, clocks, _) = clockedStore()
    store.safariIsFrontmost = true
    heartbeat(store)
    clocks.pass(quiet - 1)
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "\(Int(quiet) - 1) s of silence while awake: not quiet yet")
    clocks.pass(2)
    store.noteQuietCopies()
    check(store.liveInstances.isEmpty && store.currentWindow == nil, "\(Int(quiet) + 1) s: quiet, and its window hidden")
    store.safariIsFrontmost = false
    clocks.pass(5)
    store.safariIsFrontmost = true
    check(store.liveInstances.isEmpty, "it went quiet with Safari in front, so Safari coming to the front again doesn't bring it back")
}

do {
    // Side Tabs starting, and Safari launching: no copy has spoken yet, and a profile with no live copy may only
    // have one that's late, so none counts as off until they've had the allowance.
    let (store, clocks, _) = clockedStore()
    check(!store.copiesHaveHadTheirChance, "just after Side Tabs starts, the copies haven't had their chance to speak")
    clocks.pass(quiet - 1)
    store.noteQuietCopies()
    check(!store.copiesHaveHadTheirChance, "nor \(Int(quiet) - 1) s after")
    clocks.pass(1.5)
    store.noteQuietCopies()
    check(store.copiesHaveHadTheirChance, "\(Int(quiet)) s after, they have")

    store.safariDidTerminate()
    clocks.pass(60)
    store.safariDidLaunch()
    check(!store.copiesHaveHadTheirChance, "Safari launching starts it over: its copies are all new")
    clocks.pass(3)
    _ = reply(store, message("hello", from: "relaunched-copy", ["launchApp": true]))
    clocks.pass(quiet - 4)
    store.noteQuietCopies()
    check(!store.copiesHaveHadTheirChance && store.hasLiveCopy(profile: nil), "\(Int(quiet) - 1) s after the launch: still waiting, one copy has spoken")
    clocks.pass(1.5)
    store.noteQuietCopies()
    check(store.copiesHaveHadTheirChance, "\(Int(quiet)) s after the launch, every copy has had its chance")

    // A hold that begins before they've had it gives them a whole new chance when it ends.
    clocks.pass(10)
    store.safariDidLaunch()
    clocks.pass(10)
    hold(store, clocks, [.asleep])
    clocks.sleep(3600)
    clocks.pass(CopySilence.pauseAfter - 1)
    store.noteQuietCopies()
    check(!store.copiesHaveHadTheirChance, "a launch 10 s before the Mac slept: no chance had while asleep")
    hold(store, clocks, [])
    clocks.pass(quiet - 1)
    store.noteQuietCopies()
    check(!store.copiesHaveHadTheirChance, "nor within \(Int(quiet)) s of waking")
    clocks.pass(1.5)
    store.noteQuietCopies()
    check(store.copiesHaveHadTheirChance, "but \(Int(quiet)) s after waking, yes")
}

do {
    // Safari in the background, its windows covered, can hold its timers back. That can't be told from Side Tabs
    // being turned off, so the silence counts; but a copy that went quiet then gets one more chance when Safari
    // comes to the front, its windows shown meanwhile, and is asked for a snapshot.
    let (store, clocks, commands) = clockedStore()
    store.safariIsFrontmost = false
    clocks.pass(quiet + 1)
    store.noteQuietCopies()
    check(store.liveInstances.isEmpty, "\(Int(quiet) + 1) s of silence with Safari in the background: quiet")
    let asked = snapshotCommands(commands(), to: instance)
    store.safariIsFrontmost = true
    check(store.liveInstances == [instance] && store.currentWindow?.window.id == 1,
          "Safari coming to the front shows its window again at once")
    check(snapshotCommands(commands(), to: instance) == asked + 1, "and asks that copy for a snapshot")
    clocks.pass(quiet - 1)
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "it has \(Int(quiet)) s from then")
    heartbeat(store)
    clocks.pass(quiet - 1)
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "and once it speaks, it's live as usual")

    // A copy that stopped gets that chance once per silence, so it still goes quiet.
    store.safariIsFrontmost = false
    clocks.pass(quiet + 1)
    store.noteQuietCopies()
    store.safariIsFrontmost = true
    check(store.liveInstances == [instance], "silent again, quiet in the background, and back on Safari coming to the front")
    clocks.pass(quiet + 1)
    store.noteQuietCopies()
    check(store.liveInstances.isEmpty, "but still silent \(Int(quiet) + 1) s later, it's quiet")
    store.safariIsFrontmost = false
    clocks.pass(5)
    store.safariIsFrontmost = true
    check(store.liveInstances.isEmpty, "and Safari coming to the front again doesn't bring it back")
}

do {
    // Coming to the front often doesn't keep a stopped copy from going quiet: it gets one more chance per silence.
    let (store, clocks, _) = clockedStore()
    store.safariIsFrontmost = true
    heartbeat(store)
    var quietAt: TimeInterval?
    for _ in 0..<6 {
        clocks.pass(10)
        store.safariIsFrontmost = false
        clocks.pass(10)
        store.safariIsFrontmost = true
        store.noteQuietCopies()
        if quietAt == nil, store.liveInstances.isEmpty {
            quietAt = clocks.awake
        }
    }
    check(quietAt.map { $0 <= quiet + 20 } == true, "Safari in front every 20 s, a copy that stopped is still quiet within \(Int(quiet) + 20) s")
    check(store.liveInstances.isEmpty, "and stays quiet")
}

// MARK: - One timer for the copies, and no heartbeats asked for during a long hold (#80)

do {
    // The copies are looked at when the first live copy could go quiet, and only then: each message moves that
    // moment, and a copy that stops is quiet when the timer fires, the allowance after its last message.
    let (store, clocks, _) = clockedStore()
    let work = "WORK-PROFILE"
    let next = { (store.nextCopyCheck ?? -1) - clocks.awakeBase }
    check(abs(next() - quiet) < 0.5, "a copy heard from at 0: the copies are looked at \(Int(quiet)) s later (\(next()))")
    clocks.pass(quiet - 5)
    heartbeat(store)
    clocks.pass(6)
    store.noteQuietCopies()
    check(store.copiesHaveHadTheirChance && store.liveInstances == [instance], "every copy has had its chance, and the copy is live")
    check(abs(next() - (2 * quiet - 5)) < 0.01, "the next look is when the copy could go quiet: \(Int(quiet)) s after its last message (\(next()))")
    heartbeat(store)
    check(abs(next() - (2 * quiet + 1)) < 0.01, "a message moves it")
    clocks.pass(2)
    send(store, pagesSnapshot(seq: 1, from: "work-copy", in: work, focused: 5, [(5, [(50, "https://example.com/5")])], active: [50]))
    check(abs(next() - (2 * quiet + 1)) < 0.01, "another copy heard from later doesn't: the first copy could go quiet first")

    // Both stop. The timer fires when it's set for.
    clocks.awake = next()
    store.noteQuietCopies()
    check(store.liveInstances == ["work-copy"], "when the timer fires, the copy that stopped first is quiet, \(Int(quiet)) s after its last message")
    check(abs(next() - (2 * quiet + 3)) < 0.01, "and the next look is for the other copy")
    clocks.awake = next()
    store.noteQuietCopies()
    check(store.liveInstances.isEmpty, "which is quiet then too")
    check(store.nextCopyCheck == nil, "with no live copy, no hold and every copy having had its chance, there's nothing to look at: no timer")
    heartbeat(store)
    check(store.liveInstances == [instance] && abs(next() - (clocks.awake + quiet)) < 0.01, "a copy back from quiet shows its windows, and the timer is set again")
    store.safariDidTerminate()
    check(store.nextCopyCheck == nil, "Safari quitting leaves nothing to look at")
}

do {
    // A hold that lasts `pauseAfter` has the copies asked to stop heartbeating for `pauseLength`, and asked again
    // every `pauseRenewal` while it lasts, before the last ask runs out: through a night at the lock screen the
    // copies are looked at, and asked, once every 4 min.
    let (store, clocks, commands) = clockedStore()
    let next = { (store.nextCopyCheck ?? -1) - clocks.awakeBase }
    clocks.pass(quiet - 1)
    heartbeat(store)
    clocks.pass(2)
    store.noteQuietCopies()
    hold(store, clocks, [.screenLocked])
    let heldAt = clocks.awake
    check(abs(next() - (heldAt + CopySilence.pauseAfter)) < 0.01,
          "during a hold no copy can go quiet: the copies are next looked at \(Int(CopySilence.pauseAfter)) s into it")
    clocks.pass(CopySilence.pauseAfter - 1)
    store.noteQuietCopies()
    check(pauses(commands()).isEmpty, "a check before then asks for no pause")
    clocks.pass(1)
    clocks.wall += 7
    store.noteQuietCopies()
    let ask = pauses(commands())
    check(ask.count == 1, "\(Int(CopySilence.pauseAfter)) s into the hold, the copies are asked to stop heartbeating")
    let wall = (clocks.wallBase.timeIntervalSince1970 + clocks.wall) * 1000
    check(ask.first?["ms"] as? Int == 300_000 && abs(Double(ask.first?["until"] as? Int ?? 0) - wall - 300_000) < 2,
          "for 5 min, the most the extension allows, by the wall clock and from when it comes")
    check(CopySilence.pauseRenewal < CopySilence.pauseLength && abs(next() - (clocks.awake + CopySilence.pauseRenewal)) < 0.01,
          "and are asked again \(Int(CopySilence.pauseRenewal)) s later, before that runs out")
    heartbeat(store)
    check(abs(next() - (clocks.awake + CopySilence.pauseRenewal)) < 0.01, "a message during the hold doesn't change that")

    // Eight hours at the lock screen, the timer firing when it's set for.
    var looks = 0
    while clocks.awake < heldAt + 8 * 3600 {
        clocks.awake = next()
        store.noteQuietCopies()
        looks += 1
    }
    let asks = pauses(commands()).count
    check(asks == looks + 1 && asks <= Int(8 * 3600 / CopySilence.pauseRenewal) + 2,
          "8 hours of hold: \(asks) asks, one every \(Int(CopySilence.pauseRenewal / 60)) min, and no other looks (\(looks) looks)")
    check(store.liveInstances == [instance], "and nothing is quiet")
    clocks.pass(CopySilence.pauseRenewal * 10)
    store.noteQuietCopies()
    check(pauses(commands()).count == asks + 1, "a timer that comes late asks once")
}

do {
    // When a long hold ends the copies are told to start again. A copy heard from after that has had the word, or
    // its pause has run out: if it then stops, it's quiet `quiet` after its last message. A copy not heard from
    // since may have missed it and be silent until its pause runs out: only its silence after that counts.
    let (store, clocks, commands) = clockedStore()
    let work = "WORK-PROFILE"
    let next = { (store.nextCopyCheck ?? -1) - clocks.awakeBase }
    send(store, pagesSnapshot(seq: 1, from: "work-copy", in: work, focused: 5, [(5, [(50, "https://example.com/5")])], active: [50]))
    clocks.pass(quiet - 1)
    heartbeat(store)
    heartbeat(store, from: "work-copy", in: work)
    clocks.pass(2)
    store.noteQuietCopies()
    hold(store, clocks, [.screenLocked])
    clocks.pass(CopySilence.pauseAfter)
    store.noteQuietCopies()
    let lastAsk = clocks.awake
    check(pauses(commands()).count == 1, "the copies were asked to pause")
    clocks.pass(60)
    let snapshotsAsked = broadcastSnapshots(commands())
    hold(store, clocks, [])
    let ended = clocks.awake
    check(resumes(commands()) == 1 && broadcastSnapshots(commands()) == snapshotsAsked + 1,
          "when the hold ends, the copies are told to heartbeat again, and asked for snapshots")
    check(abs(next() - (lastAsk + CopySilence.pauseLength + quiet)) < 0.01,
          "neither copy has been heard from since: each may be silent until the pause runs out, and the allowance after")
    clocks.pass(1)
    heartbeat(store)
    check(abs(next() - (ended + 1 + quiet)) < 0.01, "a copy heard from after the hold counts as usual")
    clocks.awake = next()
    store.noteQuietCopies()
    check(store.liveInstances == ["work-copy"],
          "so if it then stops, it's quiet \(Int(quiet)) s after its last message, though the pause it was asked for lasts longer")
    check(abs(next() - (lastAsk + CopySilence.pauseLength + quiet)) < 0.01, "the copy not heard from since is looked at when its pause has run out")
    clocks.awake = next() - 1
    store.noteQuietCopies()
    check(store.liveInstances == ["work-copy"], "until then, silence it was asked for doesn't count")
    clocks.awake += 1.5
    store.noteQuietCopies()
    check(store.liveInstances.isEmpty, "after that, \(Int(quiet)) s of silence does")

    // The next short hold asks for nothing, and says nothing at its end.
    heartbeat(store)
    hold(store, clocks, [.safariHidden])
    clocks.pass(5)
    store.noteQuietCopies()
    hold(store, clocks, [])
    check(pauses(commands()).count == 1 && resumes(commands()) == 1, "a short hold asks the copies for nothing")
    check(abs(next() - (clocks.awake + quiet)) < 0.01, "and silence counts from its end")
}

do {
    // A copy that missed the word that the hold ended says in every message that its heartbeats are still
    // paused, and for how long. Its silence doesn't count until then, and it's told again to start, once.
    let (store, clocks, commands) = clockedStore()
    let next = { (store.nextCopyCheck ?? -1) - clocks.awakeBase }
    let toldThis = { commands().filter { $0["action"] as? String == "resumeHeartbeats" && $0["instance"] as? String == instance }.count }
    clocks.pass(quiet + 1)
    heartbeat(store)
    hold(store, clocks, [.screenLocked])
    clocks.pass(CopySilence.pauseAfter)
    store.noteQuietCopies()
    _ = reply(store, message("heartbeat", from: instance, ["seq": 1, "heartbeatsPausedFor": 290_000]))
    check(toldThis() == 0, "a copy saying it's paused during the hold isn't told anything")
    clocks.pass(60)
    hold(store, clocks, [])
    clocks.pass(1)
    _ = reply(store, message("activated", from: instance, ["windowId": 1, "tabId": 2, "seq": 2, "heartbeatsPausedFor": 200_000]))
    check(toldThis() == 1, "still paused after the hold ended: it's told to start heartbeating again")
    check(abs(next() - (clocks.awake + 200 + quiet)) < 0.01, "and its silence counts only from the end of the pause it says it's in")
    clocks.pass(2)
    _ = reply(store, message("log", from: instance, ["message": "x", "heartbeatsPausedFor": 198_000]))
    check(toldThis() == 1, "once per pause")
    clocks.awake = clocks.awake + 198 + quiet - 1
    store.noteQuietCopies()
    check(store.liveInstances == [instance], "silence it said it was asked for doesn't count")
    _ = reply(store, message("heartbeat", from: instance, ["seq": 2]))
    check(abs(next() - (clocks.awake + quiet)) < 0.01, "a message without it: the copy heartbeats again, and counts as usual")
    _ = reply(store, message("heartbeat", from: instance, ["seq": 2, "heartbeatsPausedFor": 24 * 3600 * 1000]))
    check(abs(next() - (clocks.awake + CopySilence.pauseLength + quiet)) < 0.01, "a pause is never taken for longer than \(Int(CopySilence.pauseLength)) s")
    check(toldThis() == 2, "and a new pause after the copy heartbeated again is told again")

    // Snapshots and changes are read without the rest of their fields (#81), but say so too.
    var paused = snapshotObject(seq: 5, active: 1)
    paused["heartbeatsPausedFor"] = 100_000
    send(store, paused)
    check(abs(next() - (clocks.awake + 100 + quiet)) < 0.01, "a snapshot sent while paused says so as well")
}

do {
    // With no copy known (Safari not running) there's nobody to ask, and no timer runs during a hold: its end
    // comes from HoldWatcher's notifications. A copy that turns up during it is asked when it's time.
    let (store, clocks, commands) = clockedStore()
    clocks.pass(quiet + 1)
    store.noteQuietCopies()
    store.safariDidTerminate()
    hold(store, clocks, [.screenLocked])
    check(store.nextCopyCheck == nil, "with no copy known, no timer runs during a hold")
    clocks.pass(CopySilence.pauseAfter * 4)
    store.noteQuietCopies()
    check(pauses(commands()).isEmpty && store.nextCopyCheck == nil, "and nothing is asked")
    send(store, pagesSnapshot(seq: 1, from: "late-copy", focused: 3, [(3, [(30, "https://example.com/1")])], active: [30]))
    check(store.nextCopyCheck.map { $0 <= clocks.awakeBase + clocks.awake } == true, "a copy turning up during a long hold has the copies looked at at once")
    store.noteQuietCopies()
    check(pauses(commands()).count == 1, "and asked to pause")
    hold(store, clocks, [])
    check(resumes(commands()) == 1, "and to start again when the hold ends")
}

// MARK: - What the sidebar shows while a switch's window comes back from the Dock (#44)

/// A copy's snapshot with several windows, none focused, `lastFocused` the one it had last.
func copyWindows(_ copy: String, profile: String?, seq: Int, _ windows: [(id: Int, page: String)], lastFocused: Int?, at: Double) -> [String: Any] {
    var object: [String: Any] = [
        "type": "snapshot", "instance": copy, "seq": seq, "focusedWindowId": -1, "focusChangedAt": at,
        "windows": windows.map { window in
            ["id": window.id, "focused": false, "incognito": false,
             "tabs": [["id": window.id * 100, "windowId": window.id, "index": 0, "title": window.page,
                       "url": "https://example.com/\(window.id)", "active": true, "pinned": false, "audible": false,
                       "muted": false, "loading": false] as [String: Any]]] as [String: Any]
        },
    ]
    if let lastFocused { object["lastFocusedWindowId"] = lastFocused }
    if let profile { object["profile"] = profile }
    return object
}

let switchedWork = ProfileKey(rawValue: workProfile)

do {
    // Personal's window is in front; Work's two windows are in the Dock, the one used last is 8.
    let store = storeWithoutCopies()
    send(store, copySnapshot("A", profile: nil, seq: 1, window: 1, title: "Mail", focused: true, at: 100))
    send(store, copyWindows("B", profile: workProfile, seq: 1, [(7, "Docs"), (8, "News")], lastFocused: 8, at: 50))
    store.dockedWindowProfile = "default"
    store.dockedWindowTitle = "Personal — Mail"
    check(store.shownWindow?.instance == "A" && store.shownProfile == .defaultProfile && store.switchPreview == nil,
          "until a switch, the sidebar shows the window in front")
    let before = store.displayedContent
    check(store.sidebarFade.isOver, "no fade before a switch")

    store.beginSwitchPreview(id: 1, profile: switchedWork, guess: .window(instance: "B", windowId: 8), arrivesAt: Date().addingTimeInterval(0.4))
    check(store.shownWindow?.instance == "B" && store.shownWindow?.window.id == 8, "at the switch, the sidebar is set to show the guessed window's tabs")
    check(store.shownProfile == switchedWork && store.currentFavoritesList == .favorites(switchedWork) && store.currentPinnedList == .pinned(switchedWork),
          "and its profile's Favorites and Pinned")
    check(store.currentWindow?.instance == "A", "while the window Safari has in front is still the one commands act on")
    // Fade out, then in: never both on screen.
    check(store.sidebarFade.phase == .out(SwitchPreviewRules.fadeOut) && store.sidebarFade.opacity == 0,
          "first the old contents fade out")
    check(store.displayedContent == before && store.activeTab?.instance == "A", "and only they are on screen meanwhile, the address bar too")
    wait(SwitchPreviewRules.fadeOut + 0.1)
    if case .in(let duration) = store.sidebarFade.phase {
        check(duration > 0.15 && duration < 0.4, "then the new contents fade in, until the window lands")
    } else {
        check(false, "the new contents fade in once the old are out")
    }
    check(store.displayedContent == .window(store.shownWindow!) && store.activeTab?.instance == "B",
          "the new contents alone are on screen, the address bar too")
    let fade = store.sidebarFade

    store.refineSwitchPreview(id: 1, guess: .placeholder)
    check(store.shownContent == .placeholder(switchedWork) && store.shownWindow == nil && store.activeTab == nil,
          "a placeholder shows the profile's lists and no window's tabs")
    store.refineSwitchPreview(id: 1, guess: .window(instance: "B", windowId: 8))
    check(store.sidebarFade == fade, "a better guess replaces the first with no second fade")

    // Safari reports a window of another profile than the switch's: the guess stays.
    store.confirmSwitchPreview(profile: .defaultProfile)
    check(store.switchPreview != nil, "a report of another profile doesn't end the guess")

    // Safari reports the switch's window: the docked window is Work's window 8.
    store.dockedWindowProfile = workProfile
    store.dockedWindowTitle = "Work — News"
    store.confirmSwitchPreview(profile: switchedWork)
    check(store.switchPreview == nil, "once Safari shows the switch's profile, and the sidebar's own choice is its window, the guess ends")
    check(store.shownWindow?.instance == "B" && store.shownWindow?.window.id == 8, "a right guess: the sidebar keeps what it showed")
    check(store.sidebarFade == fade, "with no second fade")
    wait(0.5)
    check(store.sidebarFade.isOver && store.sidebarFade.opacity == 1, "and once the window has landed, the fade is over, at full opacity")
}

do {
    // A wrong guess: Safari brings window 7 forward.
    let store = storeWithoutCopies()
    send(store, copySnapshot("A", profile: nil, seq: 1, window: 1, title: "Mail", focused: true, at: 100))
    send(store, copyWindows("B", profile: workProfile, seq: 1, [(7, "Docs"), (8, "News")], lastFocused: 8, at: 50))
    store.dockedWindowProfile = "default"
    store.beginSwitchPreview(id: 1, profile: switchedWork, guess: .window(instance: "B", windowId: 8), arrivesAt: Date())
    let fade = store.sidebarFade
    store.dockedWindowProfile = workProfile
    store.dockedWindowTitle = "Work — Docs"
    store.confirmSwitchPreview(profile: switchedWork)
    check(store.switchPreview == nil && store.shownWindow?.window.id == 7, "a wrong guess changes to the window Safari reported")
    check(store.sidebarFade == fade, "without a second fade")
}

do {
    // A new window: Work had none. Safari shows it in front before Work's copy reports it.
    let store = storeWithoutCopies()
    send(store, copySnapshot("A", profile: nil, seq: 1, window: 1, title: "Mail", focused: true, at: 100))
    send(store, copyWindows("B", profile: workProfile, seq: 1, [], lastFocused: nil, at: 50))
    store.dockedWindowProfile = "default"
    store.beginSwitchPreview(id: 1, profile: switchedWork, guess: .placeholder, arrivesAt: Date())
    store.dockedWindowProfile = workProfile
    store.dockedWindowTitle = "Work — Start Page"
    store.confirmSwitchPreview(profile: switchedWork)
    check(store.switchPreview != nil && store.shownContent == .placeholder(switchedWork),
          "while the sidebar's own choice is still another profile's window, the placeholder stays: never another window's tabs")
    send(store, copyWindows("B", profile: workProfile, seq: 2, [(9, "Start Page")], lastFocused: 9, at: 300))
    check(store.switchPreview == nil && store.shownWindow?.instance == "B" && store.shownWindow?.window.id == 9,
          "once Work's copy reports the new window, the sidebar shows it")
}

do {
    // A newer click supersedes an older switch's guess; the sidebar can go back to following Safari.
    let store = storeWithoutCopies()
    send(store, copySnapshot("A", profile: nil, seq: 1, window: 1, title: "Mail", focused: true, at: 100))
    send(store, copyWindows("B", profile: workProfile, seq: 1, [(7, "Docs")], lastFocused: 7, at: 50))
    store.dockedWindowProfile = "default"
    store.dockedLikeWindowCount = 1
    let before = store.displayedContent
    store.beginSwitchPreview(id: 1, profile: switchedWork, guess: .window(instance: "B", windowId: 7), arrivesAt: Date())
    store.beginSwitchPreview(id: 2, profile: .defaultProfile, guess: .window(instance: "A", windowId: 1), arrivesAt: Date())
    store.refineSwitchPreview(id: 1, guess: .placeholder)
    check(store.switchPreview?.id == 2 && store.shownWindow?.instance == "A", "a newer click's guess replaces the older one, whose news is ignored")
    check(store.displayedContent == before && store.sidebarFade.phase == .out(SwitchPreviewRules.fadeOut),
          "while what was there before is still fading out, it carries on")
    wait(SwitchPreviewRules.fadeOut + 0.1)
    check(store.displayedContent == .window(store.shownWindow!), "and the newest guess comes in once it's out")
    store.confirmSwitchPreview(profile: switchedWork)
    check(store.switchPreview?.id == 2, "and so is a report of the older switch's profile")
    store.endSwitchPreview(because: "the switch didn't work")
    check(store.switchPreview == nil && store.shownWindow?.instance == "A", "a switch that didn't work: the sidebar follows Safari again")

    wait(0.5)
    check(store.sidebarFade.isOver && store.sidebarFade.opacity == 1 && store.displayedContent == store.shownContent,
          "the switch that didn't work ends its fade at full opacity, showing the window Safari has")

    // A newer switch while the new contents fade in, then the preview ending mid-fade-out.
    store.beginSwitchPreview(id: 4, profile: switchedWork, guess: .window(instance: "B", windowId: 7), arrivesAt: Date().addingTimeInterval(0.5))
    wait(SwitchPreviewRules.fadeOut + 0.1)
    check(store.displayedContent == .window(store.shownWindow!) && store.shownWindow?.instance == "B", "fading in Work's window")
    store.beginSwitchPreview(id: 5, profile: .defaultProfile, guess: .window(instance: "A", windowId: 1), arrivesAt: Date().addingTimeInterval(0.4))
    check(store.sidebarFade.showsOldContents && store.displayedContent == .window(TabStore.WindowSelection(instance: "B", window: store.liveSnapshots["B"]!.windows[0])),
          "a newer switch mid-fade-in fades out what's on screen")
    store.endSwitchPreview(because: "the switch didn't work")
    wait(1.2)
    check(store.sidebarFade.isOver && store.sidebarFade.opacity == 1 && store.displayedContent == store.shownContent && store.fadingOutContent == nil,
          "and when the preview ends mid-fade-out, the fade still ends at full opacity, showing what Safari has, once")

    // #41: a target its copy can't see shows its profile's lists and the tab bar list.
    store.beginSwitchPreview(id: 3, profile: switchedWork, guess: .unseen, arrivesAt: Date())
    check(store.shownContent == .unseen(profile: switchedWork) && store.shownProfile == switchedWork, "a window its copy can't see: its profile's lists, and the tab bar list")
}

// MARK: - Commands during a switch act on the window the sidebar shows (#48)

/// Personal's window 1 (copy A) is in front; Work's windows 7 and 8 (copy B) are behind, 8 used last. Each window's
/// one tab, id window × 100, is on https://example.com/<window>.
func switchingStore() -> (TabStore, commands: () -> [[String: Any]]) {
    let store = storeWithoutCopies()
    var commands: [[String: Any]] = []
    store.sendCommand = { command, _ in commands.append(command) }
    send(store, copySnapshot("A", profile: nil, seq: 1, window: 1, title: "Mail", focused: true, at: 100))
    send(store, copyWindows("B", profile: workProfile, seq: 1, [(7, "Docs"), (8, "News")], lastFocused: 8, at: 50))
    store.dockedWindowProfile = "default"
    store.dockedWindowTitle = "Personal — Mail"
    return (store, { commands })
}

func sentTo(_ command: [String: Any]?) -> (instance: String?, window: Int?) {
    (command?["instance"] as? String, command?["windowId"] as? Int)
}

/// Safari reports Work's window `window` in front, as SafariProfiles tells the store.
func workInFront(_ store: TabStore, page: String, profileID: UUID? = nil) {
    store.dockedWindowProfile = workProfile
    store.dockedWindowTitle = "Work — \(page)"
    store.confirmSwitchPreview(profile: switchedWork, profileID: profileID)
}

let window8 = { (store: TabStore) in TabStore.WindowSelection(instance: "B", window: store.liveSnapshots["B"]!.windows[1]) }
let window7 = { (store: TabStore) in TabStore.WindowSelection(instance: "B", window: store.liveSnapshots["B"]!.windows[0]) }

do {
    // A click on Work's button fades the sidebar over to Work's window 8 while Personal's is still in front.
    let (store, commands) = switchingStore()
    let mail = bookmark(store, "https://mail.example/", to: .favorites(switchedWork))
    let workPage1 = bookmark(store, "https://example.com/1", to: .favorites(switchedWork))
    let docs = bookmark(store, "https://example.com/8", to: .pinned(switchedWork))
    let personal = bookmark(store, "https://example.com/1")
    store.beginSwitchPreview(id: 1, profile: switchedWork, profileID: UUID(), guess: .window(instance: "B", windowId: 8),
                             arrivesAt: Date().addingTimeInterval(0.4))
    check(store.currentWindow?.instance == "A" && store.shownWindow == window8(store), "Safari's front window is still Personal's")

    store.open(mail)
    check(sentTo(creates(commands()).last) == ("B", 8),
          "a favorite of the profile switched to opens in the window the sidebar shows, through its copy: never with the old profile's logins")
    store.open(workPage1)
    check(sentTo(creates(commands()).last) == ("B", 8) && store.bookmarkTabs.bookmark(owning: TabKey(instance: "A", tabId: 100)) == nil,
          "the old window's tab on the same page isn't taken over")
    let sent = commands().count
    store.open(docs)
    check(store.openTab(for: docs)?.id == 800 && store.bookmarkTabs.bookmark(owning: TabKey(instance: "B", tabId: 800)) == docs.id,
          "a tab on its page in the window shown becomes its tab, and its row shows it open")
    check(activations(commands()).last == 800 && sentTo(commands().last).instance == "B" && commands().count == sent + 1,
          "and the click switches to it there, through the extension: Safari's tab bar in front is the old window's")
    let creates8 = creates(commands()).count
    store.open(personal)
    check(creates(commands()).count == creates8, "a click on the old profile's list, still fading out, opens nothing in the new window")

    store.newTab()
    check(sentTo(creates(commands()).last) == ("B", 8), "Tabs' + opens a tab in the window shown")
    let pinnedBefore = store.bookmarks(in: .pinned(switchedWork)).count
    let personalPinned = store.bookmarks(in: .pinned(.defaultProfile)).count
    store.addBookmarkForCurrentTab()
    check(store.bookmarks(in: .pinned(switchedWork)).count == pinnedBefore + 1 && store.bookmarks(in: .pinned(.defaultProfile)).count == personalPinned
              && store.bookmarks(in: .pinned(switchedWork)).last?.url == "https://example.com/8",
          "Pinned's + pins the shown window's page in its profile's list, not the old window's in the old profile's")
    store.replaceBookmarkWithCurrentPage(mail)
    check(store.bookmarks(in: .favorites(switchedWork)).first?.url == "https://example.com/8",
          "Replace with Current Page takes the shown window's page")
    check(store.closeBookmarkTab(docs.id) && closes(commands()).last == [800], "the − closes the bookmark's tab in the window shown")
}

do {
    // The sidebar shows Work's lists and a placeholder: which window will come isn't known.
    let (store, commands) = switchingStore()
    var addressBarClicks = 0
    store.onOpenAddressBar = { addressBarClicks += 1 }
    let mail = bookmark(store, "https://mail.example/", to: .favorites(switchedWork))
    let work = UUID()
    store.beginSwitchPreview(id: 1, profile: switchedWork, profileID: work, guess: .placeholder, arrivesAt: Date())
    store.open(mail)
    store.newTab()
    store.openAddressBar()
    check(creates(commands()).isEmpty && addressBarClicks == 0,
          "with no window shown, clicks wait: nothing goes to the old window, and the address bar doesn't open over it")
    workInFront(store, page: "News", profileID: work)
    check(store.switchPreview == nil && store.shownWindow == window8(store), "Safari reports Work's window")
    check(creates(commands()).count == 2 && creates(commands()).allSatisfy { sentTo($0) == ("B", 8) } && addressBarClicks == 1,
          "and the clicks held for it act on it")

    store.beginSwitchPreview(id: 2, profile: .defaultProfile, profileID: UUID(), guess: .placeholder, arrivesAt: Date())
    store.newTab()
    store.endSwitchPreview(because: "the switch didn't work")
    check(creates(commands()).count == 2, "a click held for a switch that didn't work is dropped: its page is gone")
    store.beginSwitchPreview(id: 3, profile: switchedWork, profileID: work, guess: .placeholder, arrivesAt: Date())
    store.newTab()
    store.beginSwitchPreview(id: 4, profile: .defaultProfile, profileID: UUID(), guess: .placeholder, arrivesAt: Date())
    store.endSwitchPreview(because: "the switch didn't work")
    check(creates(commands()).count == 2, "and so is one held for a switch a newer one replaced")
}

// MARK: - The sidebar after a swipe (#72)

do {
    // The page swiped to is Work's window 8, and Safari brings that window forward.
    let (store, _) = switchingStore()
    let work = UUID()
    store.beginSwipePreview(id: 1, page: SwipePage(profileID: work, profile: switchedWork, guess: .window(instance: "B", windowId: 8), pageTitle: "News"))
    check(store.sidebarFade.isOver && store.displayedContent == .window(window8(store)) && store.activeTab?.instance == "B",
          "after a swipe the sidebar keeps showing the page swiped to, with no fade: it slid in")
    check(store.shownProfile == switchedWork && store.shownWindow == window8(store), "and commands act on its window")
    workInFront(store, page: "News", profileID: work)
    check(store.switchPreview == nil && store.sidebarFade.isOver && store.displayedContent == .window(window8(store)),
          "Safari's window is the one the page showed: nothing visible happens")
}

do {
    // Safari brings another of Work's windows forward than the one the page showed.
    let (store, _) = switchingStore()
    let work = UUID()
    store.beginSwipePreview(id: 1, page: SwipePage(profileID: work, profile: switchedWork, guess: .window(instance: "B", windowId: 8), pageTitle: "News"))
    workInFront(store, page: "Docs", profileID: work)
    check(store.switchPreview == nil && store.shownWindow == window7(store), "a different window arrives")
    check(store.sidebarFade.showsOldContents && store.displayedContent == .window(window8(store)), "the page swiped to fades out")
    wait(0.5)
    check(store.sidebarFade.isOver && store.displayedContent == .window(window7(store)), "and the window that came fades in, shortly")

    // The switch picked a window it can tell is another: the same short fade.
    store.beginSwipePreview(id: 2, page: SwipePage(profileID: UUID(), profile: .defaultProfile, guess: .window(instance: "A", windowId: 1), pageTitle: "Mail"))
    check(store.sidebarFade.isOver, "a swipe ends nothing visible at its start")
    store.refineSwitchPreview(id: 2, guess: .placeholder)
    check(store.sidebarFade.showsOldContents, "a change from the page swiped to fades")
    wait(0.5)

    // The switch didn't work: back to Safari's window, with the same short fade.
    store.beginSwipePreview(id: 3, page: SwipePage(profileID: UUID(), profile: .defaultProfile, guess: .window(instance: "A", windowId: 1), pageTitle: "Mail"))
    store.endSwitchPreview(because: "the switch didn't work")
    check(store.sidebarFade.showsOldContents && store.displayedContent == .window(TabStore.WindowSelection(instance: "A", window: store.liveSnapshots["A"]!.windows[0])),
          "a switch that didn't work fades from the page swiped to")
    wait(0.5)
    check(store.sidebarFade.isOver && store.displayedContent == .window(window7(store)), "back to the window Safari has")
}

do {
    // A swipe right after a click: the page slid in over the click's fade.
    let (store, _) = switchingStore()
    store.beginSwitchPreview(id: 1, profile: switchedWork, guess: .window(instance: "B", windowId: 8), arrivesAt: Date().addingTimeInterval(0.8))
    check(!store.sidebarFade.isOver, "the click fades")
    store.beginSwipePreview(id: 2, page: SwipePage(profileID: UUID(), profile: .defaultProfile, guess: .window(instance: "A", windowId: 1), pageTitle: "Mail"))
    check(store.sidebarFade.isOver && store.fadingOutContent == nil && store.sidebarFade.opacity == 1
              && store.displayedContent == .window(TabStore.WindowSelection(instance: "A", window: store.liveSnapshots["A"]!.windows[0])),
          "a swipe stops it at once and shows its page at full opacity")
    wait(1.4)
    check(store.sidebarFade.isOver && store.sidebarFade.opacity == 1, "and none of the click fade's timers bring it back")
}

do {
    // Side Tabs is off in the profile swiped to.
    let (store, commands) = switchingStore()
    let off = UUID()
    store.beginSwipePreview(id: 1, page: SwipePage(profileID: off, profile: switchedWork, guess: .turnOn, pageTitle: nil))
    check(store.shownContent == .turnOn(off) && store.shownWindow == nil, "the page swiped to is the row to turn Side Tabs on")
    store.newTab()
    check(creates(commands()).isEmpty, "nothing acts on the old window meanwhile")
    store.profileToTurnOn = off
    workInFront(store, page: "News", profileID: off)
    check(store.switchPreview == nil && store.shownContent == .turnOn(off) && store.sidebarFade.isOver,
          "Safari reports the window, Side Tabs is off there: the row stays, with no fade")

    store.profileToTurnOn = nil
    check(store.shownContent == .window(window8(store)), "without a switch, the row shows only while Side Tabs is off in the front window's profile")
    store.profileToTurnOn = off
    check(store.shownContent == .turnOn(off), "in place of another window's tabs")
}

do {
    // A profile whose copy Side Tabs hasn't learned yet.
    let (store, _) = switchingStore()
    let unknown = UUID()
    store.beginSwipePreview(id: 1, page: SwipePage(profileID: unknown, profile: nil, guess: .placeholder, pageTitle: nil))
    check(store.shownContent == .placeholder(nil) && store.shownProfile == nil && store.currentFavoritesList == nil,
          "its page has a placeholder for Tabs, and no other profile's lists")
    workInFront(store, page: "News", profileID: unknown)
    check(store.switchPreview == nil && store.shownWindow == window8(store), "Safari's report, once its copy is known, ends it")
}

// MARK: - Commands that don't reach the extension (#67)

// When Safari runs another copy's extension, SFSafariApplication.dispatchMessage fails every command. The
// sidebar changes at once for a close, a move, a mute or a click, so each change has to be undone.

/// A store whose commands can be made to fail, as dispatchMessage does: `failures()[n]()` is the n-th command's.
func makeFailingStore(active: Int = 1) -> (TabStore, sent: () -> [[String: Any]], failures: () -> [() -> Void]) {
    storeCount += 1
    let store = TabStore(stateURL: stateFolder.appending(path: "state-\(storeCount).json"))
    var commands: [[String: Any]] = []
    var failed: [() -> Void] = []
    store.sendCommand = { command, fail in
        commands.append(command)
        failed.append(fail)
    }
    send(store, snapshotObject(seq: 1, active: active))
    return (store, { commands }, { failed })
}

func tabIds(_ store: TabStore) -> [Int] {
    store.snapshots[instance]?.windows.first?.tabs.map(\.id) ?? []
}

func storeTab(_ store: TabStore, _ id: Int) -> BrowserTab {
    store.tab(for: TabKey(instance: instance, tabId: id))!
}

do {
    let (store, sent, failures) = makeFailingStore()
    store.close([storeTab(store, 3)], instance: instance)
    check(tabIds(store) == [1, 2, 4], "a closed tab's row goes at once")
    failures().last?()
    check(tabIds(store) == [1, 2, 3, 4], "and comes back if the close doesn't reach the extension")
    check(highlighted(store) == 1, "with the highlight where it was")

    store.close([storeTab(store, 1)], instance: instance)
    check(highlighted(store) == 2, "closing the active tab highlights the next at once")
    failures().last?()
    check(tabIds(store) == [1, 2, 3, 4] && highlighted(store) == 1, "and a failed close puts the tab and the highlight back")
    check(closes(sent()).count == 2, "a failed command isn't sent again")
}

do {
    let (store, _, failures) = makeFailingStore()
    store.moveTab(storeTab(store, 1), instance: instance, to: 3)
    check(tabIds(store) == [2, 3, 4, 1], "a moved tab moves at once")
    failures().last?()
    check(tabIds(store) == [1, 2, 3, 4], "and goes back if the move doesn't reach the extension")
    check(store.snapshots[instance]?.windows.first?.tabs.map(\.index) == [0, 1, 2, 3], "with its position as Safari reported it")

    store.setMuted(true, tab: storeTab(store, 2), instance: instance)
    check(storeTab(store, 2).muted, "a mute shows at once")
    failures().last?()
    check(!storeTab(store, 2).muted, "and goes if it doesn't reach the extension")
}

do {
    // A click the extension has to make (no way to press the tab bar here).
    let (store, sent, failures) = makeFailingStore()
    click(store, tab: 3)
    check(activations(sent()) == [3] && highlighted(store) == 3, "a click sends the switch and highlights the tab at once")
    failures().last?()
    check(highlighted(store) == 1, "if the switch doesn't reach the extension, the highlight goes back to Safari's tab")
    activated(store, tab: 2)
    check(highlighted(store) == 2, "and the click that didn't happen holds nothing back: Safari's next report moves the highlight")
    send(store, snapshotObject(seq: 2, active: 4, startedAt: nowMilliseconds() + 1))
    check(highlighted(store) == 4, "nor does it hold the window on its tab against a snapshot")
}

do {
    // The window goes back to the copy's last word: its snapshot, and the switches it reported since.
    let (store, _, failures) = makeFailingStore()
    activated(store, tab: 4, seq: 2)
    check(highlighted(store) == 4, "a report moves the highlight")
    store.close([storeTab(store, 2)], instance: instance)
    failures().last?()
    check(tabIds(store) == [1, 2, 3, 4] && highlighted(store) == 4, "a failed command puts the window back with the highlight its copy last reported")

    // A snapshot that came after the command was sent is the copy's last word.
    store.close([storeTab(store, 3)], instance: instance)
    send(store, snapshotObject(seq: 3, active: 1, tabs: [1, 2, 3, 4, 5]))
    store.close([storeTab(store, 5)], instance: instance)
    failures()[failures().count - 2]()
    check(tabIds(store) == [1, 2, 3, 4, 5], "a failure goes back to the newest report, not the one before the command")
}

withPresser { store, presses, _ in
    // A press on Safari's tab bar that worked isn't undone by another command failing.
    var failed: [() -> Void] = []
    store.sendCommand = { _, fail in failed.append(fail) }
    click(store, tab: 3)
    presses()[0].finish(.pressed(milliseconds: 4))
    store.setMuted(true, tab: storeTab(store, 2), instance: instance)
    failed.last?()
    check(!storeTab(store, 2).muted, "the failed mute goes")
    check(highlighted(store) == 3, "but the tab the click pressed stays highlighted")
}

do {
    // A command without anything to put back, and one for a window the copy hasn't reported.
    let (store, sent, failures) = makeFailingStore()
    store.reload(storeTab(store, 2), instance: instance)
    let before = store.snapshots[instance]?.windows
    failures().last?()
    check(store.snapshots[instance]?.windows == before, "a failed reload changes nothing")
    store.newTab()
    check(sent().last?["action"] as? String == "create", "+ asks for a new tab")
    failures().last?()
    check(store.snapshots[instance]?.windows == before, "and a failed one changes nothing either")
}

do {
    // A bookmark's tab, closed from its row.
    let (store, sent, failures) = makeFailingStore()
    let saved = bookmark(store, news)
    openAndCreate(store, saved, commands: sent, tabId: 10)
    send(store, pagesSnapshot(seq: 2, [(1, [(1, "https://example.com/1"), (10, news)])], active: [1]))
    check(store.openTab(for: saved)?.id == 10, "the bookmark has its tab")
    store.closeBookmarkTab(saved.id)
    check(store.openTab(for: saved) == nil, "its − closes it at once")
    failures().last?()
    check(store.openTab(for: saved)?.id == 10, "if the close doesn't reach the extension, the tab is the bookmark's again")
    check(listedIds(store) == [1], "and stays out of the Tabs list")

    // Opening one: a second click while the first open is on its way opens nothing more...
    let other = bookmark(store, "https://docs.example/")
    let createsBefore = creates(sent()).count
    store.open(other)
    store.open(other)
    check(creates(sent()).count == createsBefore + 1, "a second click on a bookmark that's opening opens nothing more")
    // ... but once the first didn't reach the extension, nothing is opening.
    failures().last?()
    store.open(other)
    check(creates(sent()).count == createsBefore + 2, "after a failed open, the next click opens it")
}

// MARK: - Which copy of the extension Safari runs (#67)

let appPath = "/Applications/Side Tabs.app"
let ownExtension = appPath + "/Contents/PlugIns/Side Tabs Extension.appex"
let leftoverApp = "/Users/someone/Library/Developer/Xcode/DerivedData/SideTabs-CLI/Build/Products/Release/Side Tabs.app"
let leftoverExtension = leftoverApp + "/Contents/PlugIns/Side Tabs Extension.appex"

do {
    // Where a message's handler is, against the running app's bundle.
    check(ExtensionCopyCheck.sender(extensionPath: ownExtension, appPath: appPath) == .own, "the extension inside the running app is its own")
    check(ExtensionCopyCheck.sender(extensionPath: leftoverExtension, appPath: appPath) == .other(leftoverApp),
          "one inside another copy of the app is that copy's")
    check(ExtensionCopyCheck.sender(extensionPath: nil, appPath: appPath) == .unknown
              && ExtensionCopyCheck.sender(extensionPath: "", appPath: appPath) == .unknown,
          "an extension that sends no path can't be told")
    check(ExtensionCopyCheck.sender(extensionPath: "/applications/side tabs.app/Contents/PlugIns/Side Tabs Extension.appex", appPath: appPath) == .own,
          "case doesn't count, as on the Mac's disk")
    check(ExtensionCopyCheck.sender(extensionPath: "/Applications/Other/../Side Tabs.app/Contents/PlugIns/Side Tabs Extension.appex", appPath: appPath + "/") == .own,
          "nor do .. or a slash at the end")
    check(ExtensionCopyCheck.sender(extensionPath: "/Applications/Side Tabs.app copy.app/Contents/PlugIns/Side Tabs Extension.appex", appPath: appPath)
              == .other("/Applications/Side Tabs.app copy.app"),
          "a copy whose path only starts like the app's is another copy")
    let loose = "/Users/someone/Library/Developer/Xcode/DerivedData/SideTabs-CLI/Build/Products/Release/Side Tabs Extension.appex"
    check(ExtensionCopyCheck.sender(extensionPath: loose, appPath: appPath) == .other(loose),
          "the extension Xcode leaves on its own beside the app is a copy of its own")
    check(ExtensionCopyCheck.bundle(ofExtension: "/Volumes/Side Tabs/Side Tabs.app/Contents/PlugIns/Side Tabs Extension.appex") == "/Volumes/Side Tabs/Side Tabs.app",
          "the copy on a mounted disk image is that app")

    let listing = """
         com.digitaln.sidetabs.extension(1.3.0)\t7D1C3191-109F-4D43-8086-5D586EB9B069\t2026-11-12 14:01:30 +0000\t/Applications/Side Tabs.app/Contents/PlugIns/Side Tabs Extension.appex
    +    com.digitaln.sidetabs.extension(9.0)\tA6F2E0B1-0000-4000-8000-000000000000\t2026-11-12 08:01:30 +0000\t\(leftoverExtension)
     (2 plug-ins)
    """
    check(ExtensionCopyCheck.paths(inPluginkitListing: listing) == [ownExtension, leftoverExtension], "pluginkit's listing gives each copy's path")
    check(ExtensionCopyCheck.paths(inPluginkitListing: "  (no matches)\n").isEmpty, "and none when it has none")
}

/// A store in an app at `appPath`, with its own awake clock, whose repairs the test finishes:
/// `repairs()` are the copies each was given, and `finish(found)` ends the one running.
func makeCopyStore(appPath: String = appPath) -> (TabStore, advance: (TimeInterval) -> Void, repairs: () -> [String?], finish: ([String]) -> Void) {
    storeCount += 1
    let store = TabStore(stateURL: stateFolder.appending(path: "state-\(storeCount).json"))
    store.sendCommand = { _, _ in }
    store.extensionCopies = ExtensionCopyCheck(appPath: appPath)
    var ahead: TimeInterval = 0
    store.uptime = { ProcessInfo.processInfo.systemUptime + ahead }
    var asked: [String?] = []
    var running: (([String]) -> Void)?
    store.repairExtensionRegistration = { reported, done in
        asked.append(reported)
        running = done
    }
    return (store, { ahead += $0 }, { asked }, { found in
        let done = running
        running = nil
        done?(found)
    })
}

func heartbeat(_ store: TabStore, from path: String?) {
    var object: [String: Any] = ["type": "heartbeat", "instance": instance, "seq": 0]
    if let path { object["extensionPath"] = path }
    send(store, object)
}

do {
    let (store, advance, repairs, finish) = makeCopyStore()
    heartbeat(store, from: ownExtension)
    check(repairs().isEmpty && store.otherExtensionCopy == nil, "messages from the app's own extension are fine")

    heartbeat(store, from: leftoverExtension)
    check(repairs() == [leftoverApp], "one from another copy's extension registers the app's own in its place, naming that copy")
    heartbeat(store, from: leftoverExtension)
    check(repairs().count == 1, "only one repair at a time")
    finish([leftoverApp])
    advance(2)
    heartbeat(store, from: leftoverExtension)
    check(store.otherExtensionCopy == nil, "a message from the other copy right after the repair shows nothing yet: Safari takes a moment to switch")
    check(repairs().count == 1, "nor repairs again")

    advance(ExtensionCopyCheck.switchTime)
    heartbeat(store, from: leftoverExtension)
    check(store.otherExtensionCopy == ExtensionCopyCheck.OtherCopy(path: leftoverApp),
          "once Safari had its time and still runs the other copy, the sidebar says where it is")
    check(repairs().count == 1, "and doesn't repair again straight away")
    advance(ExtensionCopyCheck.firstWait)
    heartbeat(store, from: leftoverExtension)
    check(repairs().count == 2, "a minute after the last repair, it tries again")
    finish([leftoverApp])
    check(store.extensionCopies.waitBeforeNextRepair == 2 * ExtensionCopyCheck.firstWait, "and waits twice as long before the next")
    check(store.otherExtensionCopy != nil, "the notice stays meanwhile")

    heartbeat(store, from: ownExtension)
    check(store.otherExtensionCopy == nil, "the notice goes once the app's own extension talks to it")
    check(store.extensionCopies.waitBeforeNextRepair == 0, "and the next problem is repaired at once")
    heartbeat(store, from: leftoverExtension)
    check(repairs().count == 3, "as when Safari picks up the other copy again")
}

do {
    // An extension too old to say where it is: only a command that finds no extension of the app's tells.
    let (store, advance, repairs, finish) = makeCopyStore()
    heartbeat(store, from: nil)
    check(repairs().isEmpty, "an extension without a path isn't a problem by itself (after an update Safari runs the old one from the same place for a while)")
    store.commandFoundNoExtension()
    check(repairs() == [nil], "a command that finds no extension of the app's registers its own, with no copy to name")
    finish(["/Volumes/Side Tabs/Side Tabs.app"])
    advance(ExtensionCopyCheck.switchTime + 1)
    heartbeat(store, from: nil)
    store.commandFoundNoExtension()
    check(store.otherExtensionCopy == ExtensionCopyCheck.OtherCopy(path: "/Volumes/Side Tabs/Side Tabs.app"),
          "if commands still fail while that extension talks, the notice names the copy the repair found")
}

do {
    // No copy talking at all: commands fail (the extension is off, say), and registering the app's own is harmless,
    // but nothing says another copy runs.
    let (store, advance, repairs, finish) = makeCopyStore()
    store.commandFoundNoExtension()
    check(repairs().count == 1, "a failed command with no extension talking still registers the app's own")
    finish([])
    advance(ExtensionCopyCheck.switchTime + 1)
    store.commandFoundNoExtension()
    check(store.otherExtensionCopy == nil, "but no notice: no other copy is talking")
    advance(ExtensionCopyCheck.firstWait)
    store.commandFoundNoExtension()
    check(repairs().count == 2, "it tries again after the wait")

    // The app's own extension talking, and a command failing anyway (Safari reloading it, say): no notice.
    heartbeat(store, from: ownExtension)
    finish([])
    advance(ExtensionCopyCheck.switchTime + 1)
    store.commandFoundNoExtension()
    check(store.otherExtensionCopy == nil, "a command failing while the app's own extension talks shows no notice")
}

do {
    // The app runs from where macOS made up a path for it (App Translocation): it can't put that extension in
    // Safari's hands, so it only says where the copy Safari runs is.
    let translocated = "/private/var/folders/xy/abc/T/AppTranslocation/0A1B2C3D/d/Side Tabs.app"
    let (store, _, repairs, _) = makeCopyStore(appPath: translocated)
    heartbeat(store, from: ownExtension)
    check(repairs().isEmpty, "a translocated app doesn't register its own extension")
    check(store.otherExtensionCopy == ExtensionCopyCheck.OtherCopy(path: appPath), "and the sidebar says where Safari's copy is right away")
}

do {
    var copies = ExtensionCopyCheck(appPath: appPath)
    var waits: [TimeInterval] = []
    var now: TimeInterval = 0
    for _ in 0..<8 {
        now += 3600
        _ = copies.heard(extensionPath: leftoverExtension, at: now)
        copies.repairStarted()
        copies.repairFinished(otherCopies: [], at: now)
        waits.append(copies.waitBeforeNextRepair)
    }
    check(waits == [60, 120, 240, 480, 960, 1800, 1800, 1800], "repairs that don't work wait 1, 2, 4, 8, 16 minutes, then half an hour")
}

// MARK: - Dragging a pinned item or favorite onto Tabs unpins it (#75)

func moves(_ commands: [[String: Any]]) -> [(tabId: Int, index: Int)] {
    commands.filter { $0["action"] as? String == "move" }.compactMap { command in
        guard let tabId = command["tabId"] as? Int, let index = command["index"] as? Int else { return nil }
        return (tabId, index)
    }
}

do {
    // A pinned item whose tab is open here, with a name the tab had before it was pinned.
    let (store, commands) = makeStore()
    store.beginRename(.tab(TabKey(instance: instance, tabId: 4)))
    store.commitRename("Mine")
    store.addBookmark(from: storeTab(store, 4), instance: instance, to: .pinned(.defaultProfile))
    let pin = pinned(store)[0]
    check(pin.title == "Mine" && listedIds(store) == [1, 2, 3], "pinning the tab takes it out of Tabs, under its name")
    store.unpin(pin.id, toListedSlot: 1)
    check(pinned(store).isEmpty, "dropped on Tabs, it's no longer pinned")
    check(store.openTab(for: pin) == nil && store.bookmarkTabs.owners.isEmpty, "and its tab belongs to no bookmark")
    check(moves(commands()).last.map { $0.tabId == 4 && $0.index == 1 } == true, "Safari moves the tab to the slot it was dropped on")
    check(tabIds(store) == [1, 4, 2, 3] && listedIds(store) == [1, 4, 2, 3], "and it's listed there at once")
    check(store.displayTitle(for: storeTab(store, 4), instance: instance) == "Tab 4", "with its page's own title, not the pinned name")
    check(creates(commands()).isEmpty, "nothing new opens")
}

do {
    // A pinned item with no tab here opens its page at the slot.
    let (store, commands) = makeStore()
    let pin = bookmark(store, news, to: .pinned(.defaultProfile))
    store.unpin(pin.id, toListedSlot: 2)
    check(pinned(store).isEmpty, "a closed pinned item dropped on Tabs is unpinned")
    let create = creates(commands()).last
    check(create?["url"] as? String == news && create?["index"] as? Int == 2 && create?["windowId"] as? Int == 1,
          "and its saved page opens as a new tab at that slot")
    check(create?["requestId"] == nil, "as an ordinary tab, not one of a bookmark's")

    let later = bookmark(store, elsewhere, to: .pinned(.defaultProfile))
    store.unpin(later.id, toListedSlot: 9)
    check(creates(commands()).last?["index"] as? Int == 4, "a slot past the last tab listed is just after it")
}

do {
    // A favorite's tile does the same, and the slot counts only the tabs listed under Tabs.
    let (store, commands) = makeStore()
    let favorite = bookmark(store, news)
    let pin = bookmark(store, elsewhere, to: .pinned(.defaultProfile))
    openAndCreate(store, favorite, commands: commands, tabId: 10)
    openAndCreate(store, pin, commands: commands, tabId: 11)
    send(store, pagesSnapshot(seq: 2, [(1, [(10, news), (1, "https://example.com/1"), (11, elsewhere), (2, "https://example.com/2")])], active: [1]))
    check(listedIds(store) == [1, 2], "both bookmarks' tabs are out of Tabs")
    store.unpin(favorite.id, toListedSlot: 1)
    check(favorites(store).isEmpty && pinned(store).map(\.id) == [pin.id], "dropped on Tabs, the favorite is removed, and only it")
    check(moves(commands()).last.map { $0.tabId == 10 && $0.index == 2 } == true,
          "its tab goes just before the tab listed in that slot, past the pinned item's tab")
    check(listedIds(store) == [1, 10, 2], "and is listed in the slot")
    let favoriteTab = storeTab(store, 10)
    check(store.displayTitle(for: favoriteTab, instance: instance) == "Page 10", "with its page's title")
}

do {
    // Its tabs in the profile's other windows stay open, back under Tabs there.
    let (store, commands) = makeStore()
    let pin = bookmark(store, news, to: .pinned(.defaultProfile))
    send(store, pagesSnapshot(seq: 2, focused: 2, [(1, [(1, "https://example.com/1")]), (2, [(2, "https://example.com/2")])], active: [1, 2]))
    openAndCreate(store, pin, commands: commands, tabId: 20)
    send(store, pagesSnapshot(seq: 3, focused: 1, [(1, [(1, "https://example.com/1")]), (2, [(2, "https://example.com/2"), (20, news)])], active: [1, 20]))
    openAndCreate(store, pin, commands: commands, tabId: 10)
    send(store, pagesSnapshot(seq: 4, focused: 1, [(1, [(1, "https://example.com/1"), (10, news)]), (2, [(2, "https://example.com/2"), (20, news)])], active: [10, 20]))
    check(store.bookmarkTabs.owners.count == 2, "the pinned item has a tab in each window")
    store.unpin(pin.id, toListedSlot: 0)
    check(store.bookmarkTabs.owners.isEmpty, "unpinned, neither tab is a bookmark's")
    let other = store.snapshots[instance]!.windows.first { $0.id == 2 }!
    check(store.tabsListed(in: other, instance: instance).map(\.id) == [2, 20], "the other window's tab is listed under Tabs there")
    check(closes(commands()).isEmpty, "and nothing closes")
}

do {
    // A page that doesn't open leaves the bookmark where it was.
    let (store, sent, failures) = makeFailingStore()
    let first = bookmark(store, news, to: .pinned(.defaultProfile))
    let second = bookmark(store, elsewhere, to: .pinned(.defaultProfile))
    store.unpin(first.id, toListedSlot: 0)
    check(pinned(store).map(\.id) == [second.id], "it leaves Pinned at once")
    check(creates(sent()).count == 1, "while its page opens")
    failures().last?()
    check(pinned(store).map(\.id) == [first.id, second.id], "if the page can't open, it comes back where it was")
}

do {
    // Only from a window of its own profile.
    let spaces = Spaces()
    let store = spaces.store
    let pin = bookmark(store, news, to: .pinned(.defaultProfile))
    spaces.show(.work)
    store.unpin(pin.id, toListedSlot: 0)
    check(pinned(store).map(\.id) == [pin.id] && creates(spaces.commands).isEmpty, "another profile's window can't unpin it")
}

// MARK: - Folders in Pinned (#76)

func item(_ name: String) -> Bookmark {
    Bookmark(title: name, url: "https://\(name).example/")
}

func folderNode(_ name: String, open: Bool = true, _ children: [PinnedNode] = []) -> PinnedNode {
    .folder(PinnedFolder(name: name, isOpen: open, children: children))
}

/// What a tree holds, as a string: items by title, folders as `name[…]`.
func describe(_ tree: [PinnedNode]) -> String {
    tree.map { node -> String in
        switch node {
        case .bookmark(let bookmark): bookmark.title
        case .folder(let folder): "\(folder.name)[\(describe(folder.children))]"
        }
    }.joined(separator: " ")
}

func describe(_ outline: PinnedOutline) -> String {
    outline.rows.map { row -> String in
        let indent = String(repeating: ".", count: row.depth)
        switch row.kind {
        case .bookmark(let bookmark): return indent + bookmark.title
        case .folder(let folder, let expanded, let openTabs): return indent + folder.name + (expanded ? "/" : "+") + (!expanded && !openTabs.isEmpty ? "\(openTabs.count)" : "")
        case .activeUnder(let bookmark, _): return indent + "*" + bookmark.title
        case .empty: return indent + "(empty)"
        }
    }.joined(separator: " ")
}

/// The tab `outline` gives each open item: only whether there is one matters there.
let outlineTab = BrowserTab(id: 1, windowId: 1, index: 0, title: nil, url: nil, active: false, pinned: false, audible: false, muted: false,
                            loading: false, favIconUrl: nil)

func outline(_ tree: [PinnedNode], active: UUID? = nil, open: Set<UUID> = [], hiding: UUID? = nil, collapsed: UUID? = nil) -> PinnedOutline {
    PinnedOutline(tree: tree, isExpanded: \.isOpen, openTab: { open.contains($0.id) ? outlineTab : nil }, active: active, hiding: hiding, drawnCollapsed: collapsed)
}

/// The id of the item or folder called `name`, at any depth.
func id(_ tree: [PinnedNode], _ name: String) -> UUID {
    func find(_ nodes: [PinnedNode]) -> UUID? {
        for node in nodes {
            switch node {
            case .bookmark(let bookmark) where bookmark.title == name: return bookmark.id
            case .folder(let folder) where folder.name == name: return folder.id
            case .folder(let folder): if let found = find(folder.children) { return found }
            case .bookmark: break
            }
        }
        return nil
    }
    guard let found = find(tree) else { fatalError("no \(name) in the tree") }
    return found
}

do {
    // The tree: flattening, places, inserting, moving, removing.
    let a = item("a"), b = item("b"), c = item("c"), d = item("d")
    var tree: [PinnedNode] = [.bookmark(a), folderNode("F", [.bookmark(b), folderNode("G", open: false, [.bookmark(c)])]), .bookmark(d)]
    let f = id(tree, "F"), g = id(tree, "G")
    check(tree.flattenedBookmarks.map(\.title) == ["a", "b", "c", "d"], "pinned items flatten depth-first, inside closed folders too")
    check(tree.place(of: c.id) == PinnedPlace(parent: g, index: 0) && tree.ancestors(of: c.id) == [f, g], "an item knows its folder and the folders above it")
    check(tree.allFolders.map(\.name) == ["F", "G"], "every folder, at any depth")

    check(tree.insert(.bookmark(item("e")), at: PinnedPlace(parent: g, index: 0)), "an item goes into a folder")
    check(describe(tree) == "a F[b G[e c]] d", "at the place given")
    check(!tree.insert(.bookmark(a), at: .end(of: nil)), "an id already in the tree isn't added again")
    check(!tree.insert(.bookmark(item("x")), at: .end(of: UUID())), "nor into a folder that isn't there")

    check(tree.move(id: d.id, to: .end(of: f)), "an item moves into a folder")
    check(describe(tree) == "a F[b G[e c] d]", "at its end")
    check(tree.move(id: a.id, to: PinnedPlace(parent: f, index: 1)), "and to a slot inside one")
    check(describe(tree) == "F[b a G[e c] d]", "its index counted with it taken out")
    check(!tree.move(id: f, to: .end(of: g)), "a folder can't go into a folder inside it")
    check(!tree.move(id: g, to: .end(of: g)), "nor into itself")
    check(describe(tree) == "F[b a G[e c] d]", "and a refused move changes nothing")
    check(tree.move(id: g, to: PinnedPlace(parent: nil, index: 0)), "a folder moves with everything inside it")
    check(describe(tree) == "G[e c] F[b a d]", "to the top level")

    tree.updateFolder(g) { $0.name = "Renamed"; $0.isOpen = true; $0.children = [] }
    check(tree.folder(g)?.name == "Renamed" && tree.folder(g)?.isOpen == true && tree.folder(g)?.children.count == 2,
          "a folder's name and whether it's open change, never what's inside")
    let removed = tree.remove(id: g)
    check(removed.map { [$0].flattenedBookmarks.map(\.title) } == ["e", "c"] && describe(tree) == "F[b a d]",
          "removing a folder takes everything inside it")
}

do {
    // What the sidebar draws: indented levels, a collapsed folder's active item and count, "Empty".
    let a = item("a"), b = item("b"), c = item("c"), d = item("d")
    let tree: [PinnedNode] = [
        .bookmark(a),
        folderNode("F", [.bookmark(b), folderNode("G", open: false, [.bookmark(c), folderNode("H", open: false, [.bookmark(d)])])]),
        folderNode("E"),
    ]
    check(describe(outline(tree)) == "a F/ .b .G+ E/ .(empty)", "folders nest, each level indented, an open empty one says Empty")
    check(describe(outline(tree, active: d.id, open: [c.id, d.id])) == "a F/ .b .G+2 ..*d E/ .(empty)",
          "a collapsed folder shows its item whose tab is active, at any depth inside it, and counts the open tabs inside")
    check(describe(outline(tree, active: b.id, open: [b.id])) == "a F/ .b .G+ E/ .(empty)", "the active item stays where it is in an open folder")
    let f = id(tree, "F")
    check(describe(outline(tree, active: d.id, open: [d.id], collapsed: f)) == "a F+1 E/ .(empty)",
          "a folder being dragged is drawn collapsed, one row tall, with nothing under it")
    check(describe(outline(tree, hiding: f)) == "a E/ .(empty)", "what's dragged is left out when working out where it lands")
    check(outline(tree, hiding: f).rows.last?.steps == [PinnedPlace(parent: nil, index: 1)], "and places are those of the tree without it")
}

/// A drag over Pinned as SidebarDrag runs it: what's dragged is left out of the rows, the room it takes up starts where
/// it was (nowhere for something from outside Pinned), and each move is worked out from where that room is drawn
/// after the move before. `move(top:)` takes the floating row's top, in points below the top of the rows.
struct PinnedDragRun {
    static let pitch: CGFloat = 31
    static let rowHeight: CGFloat = 30
    let rows: PinnedOutline
    var spacer: Int?
    /// Where the pointer holds the floating row, from its top (its middle unless said otherwise).
    var grab: CGFloat = 15
    private(set) var drop: PinnedDrop?
    /// Every drop it changed to, in order.
    private(set) var drops: [PinnedDrop] = []
    /// Moves after which working it out again from where it had got to gave something else: a flip-flop.
    private(set) var unsettled = 0

    init(_ tree: [PinnedNode], dragging dragged: UUID? = nil, active: UUID? = nil) {
        rows = outline(tree, active: active, hiding: dragged)
        spacer = dragged.flatMap { outline(tree, active: active, collapsed: dragged).index(of: $0) }
    }

    @discardableResult
    mutating func move(top: CGFloat, x: CGFloat = 200) -> PinnedDrop {
        let middle = top + Self.rowHeight / 2, pointer = top + grab
        let step = rows.dragStep(spacer: spacer, centerY: middle, pointerY: pointer, x: x, pitch: Self.pitch)
        let again = rows.dragStep(spacer: step.spacer, centerY: middle, pointerY: pointer, x: x, pitch: Self.pitch)
        if again.drop != step.drop || again.spacer != step.spacer { unsettled += 1 }
        spacer = step.spacer
        if step.drop != drop { drops.append(step.drop) }
        drop = step.drop
        return step.drop
    }

    /// Moves a point at a time from `from` to `to`.
    mutating func sweep(from: CGFloat, to: CGFloat, x: CGFloat = 200) {
        for top in stride(from: from, through: to, by: from < to ? 1 : -1) {
            move(top: top, x: x)
        }
    }

    var gap: Int? {
        if case .slot(let gap, _, _)? = drop { return gap }
        return nil
    }
}

func slotGap(_ drop: PinnedDrop?) -> Int? {
    if case .slot(let gap, _, _)? = drop { return gap }
    return nil
}

do {
    // Reordering plain rows works as before there were folders: the slot stays under the floating row, and moving it
    // past a row takes about half a row either way. RowPress starts a drag after 4 pt.
    let a = item("A"), b = item("B"), c = item("C")
    let tree: [PinnedNode] = [.bookmark(a), .bookmark(b), .bookmark(c)]
    func gap(dragging dragged: Bookmark, from start: CGFloat, by distance: CGFloat) -> Int? {
        var run = PinnedDragRun(tree, dragging: dragged.id)
        run.sweep(from: start, to: start + distance)
        return run.gap
    }
    let pitch = PinnedDragRun.pitch
    check([0, 2, 4, 8, 12, 15].allSatisfy { gap(dragging: a, from: 0, by: $0) == 0 }, "the first of three rows dragged down less than half a row stays in its slot")
    check([16, 20, 31].allSatisfy { gap(dragging: a, from: 0, by: $0) == 1 }, "past half a row it moves below the next row")
    check([4, 15].allSatisfy { gap(dragging: c, from: 2 * pitch, by: -$0) == 2 }, "the last row dragged up less than half a row stays in its slot")
    check([16, 20, 31].allSatisfy { gap(dragging: c, from: 2 * pitch, by: -$0) == 1 }, "past half a row it moves above the row before")

    var back = PinnedDragRun(tree, dragging: a.id)
    back.sweep(from: 0, to: 20)
    back.sweep(from: 20, to: 16)
    check(back.gap == 1, "coming back, it stays below the row it passed while it's still half over it")
    back.sweep(from: 16, to: 14)
    check(back.gap == 0, "and goes back above it within half a row")
    check(back.unsettled == 0 && back.drops.count == 3, "never flipping back and forth on the way")

    // A tab from Tabs (nothing dragged out of Pinned) gets its slot where the floating row is, not half a row lower.
    var tab = PinnedDragRun(tree)
    tab.move(top: pitch + 4)
    check(tab.gap == 1, "a tab dragged in over the second row opens a slot just above it, under the floating row")
    tab.sweep(from: pitch + 4, to: pitch + 15)
    check(tab.gap == 1, "while the floating row is less than half past that row's top, it keeps it")
    tab.sweep(from: pitch + 15, to: pitch + 20)
    check(tab.gap == 2 && tab.unsettled == 0, "past half a row it moves below that row")
}

do {
    // A folder can be dropped into from above and from below, moving a point at a time, with no flip-flop, and it
    // stays where it is while it's the target: the room the slot was in stays open.
    let a = item("a"), b = item("b"), c = item("c")
    let tree: [PinnedNode] = [.bookmark(a), .bookmark(b), folderNode("F", open: false, [.bookmark(item("x"))]), .bookmark(c)]
    let f = id(tree, "F")
    let pitch = PinnedDragRun.pitch
    var down = PinnedDragRun(tree, dragging: a.id) // others: b F c
    down.sweep(from: 0, to: 3 * pitch)
    check(down.drops.map { slotGap($0) ?? -1 } == [0, 1, -1, 2, 3] && down.drops[2] == .into(f),
          "from above: above b, above F, into F, below F, below c, in order")
    check(down.unsettled == 0, "with no flip-flop")
    var over = PinnedDragRun(tree, dragging: a.id)
    over.sweep(from: 0, to: 2 * pitch)
    check(over.drop == .into(f) && over.spacer == 1, "while it's over F, the room stays above F, so F doesn't move up under the pointer")

    var up = PinnedDragRun(tree, dragging: c.id) // others: a b F
    up.sweep(from: 3 * pitch, to: 0)
    check(up.drops.map { slotGap($0) ?? -1 } == [3, -1, 2, 1, 0] && up.drops[1] == .into(f),
          "from below: below F, into F, above F, above b, above a, in order")
    check(up.unsettled == 0, "with no flip-flop")

    // Stepping back and forth across each edge of the folder never flickers.
    var jitter = PinnedDragRun(tree, dragging: a.id)
    jitter.sweep(from: 0, to: 2 * pitch)
    for _ in 0..<5 {
        jitter.sweep(from: 2 * pitch, to: 2 * pitch + 12)
        jitter.sweep(from: 2 * pitch + 12, to: 2 * pitch)
        jitter.sweep(from: 2 * pitch, to: 2 * pitch - 12)
        jitter.sweep(from: 2 * pitch - 12, to: 2 * pitch)
    }
    check(jitter.unsettled == 0, "going back and forth over a folder's edges never flip-flops")

    // Whatever the room and wherever the floating row, working it out again gives the same answer.
    let rows = outline(tree, hiding: a.id)
    var settled = true
    for spacer in [nil] + (0...rows.rows.count).map(Optional.some) {
        for tenth in -10...50 {
            let middle = CGFloat(tenth) / 10 * pitch
            let first = rows.dragStep(spacer: spacer, centerY: middle, x: 200, pitch: pitch)
            let second = rows.dragStep(spacer: first.spacer, centerY: middle, x: 200, pitch: pitch)
            settled = settled && first.drop == second.drop && first.spacer == second.spacer
        }
    }
    check(settled, "every position settles in one step")
}

do {
    // The pointer over a folder's row targets the folder, wherever it holds the floating row (#76 hand test).
    let a = item("a"), b = item("b"), c = item("c")
    let tree: [PinnedNode] = [.bookmark(a), .bookmark(b), folderNode("F", open: false, [.bookmark(item("x"))]), .bookmark(c)]
    let f = id(tree, "F")
    let pitch = PinnedDragRun.pitch
    let rows = outline(tree) // a b F c, a tab coming in from Tabs
    func target(pointer: CGFloat, grab: CGFloat, room: Int? = nil) -> PinnedDrop {
        let top = pointer - grab
        return rows.dragStep(spacer: room, centerY: top + PinnedDragRun.rowHeight / 2, pointerY: pointer, x: 200, pitch: pitch).drop
    }
    check(target(pointer: 2 * pitch + 18, grab: 2) == .into(f), "held near its top, with its middle on the next row, the pointer on the folder targets it")
    check(target(pointer: 2 * pitch + 20, grab: 28) == .into(f), "held near its bottom, with its middle on the row before, too")
    check(target(pointer: 2 * pitch + 10, grab: 2, room: 3) == .into(f) && target(pointer: 3 * pitch + 10, grab: 28, room: 2) == .into(f),
          "and with the room open above or below the folder")
    check(target(pointer: 2 * pitch + 3, grab: 15) == .slot(gap: 2, depth: 0, place: PinnedPlace(parent: nil, index: 2)),
          "the top few points of the folder's row give the slot just above it")
    check(target(pointer: 2 * pitch + 27, grab: 15) == .slot(gap: 3, depth: 0, place: PinnedPlace(parent: nil, index: 3)),
          "the bottom few give the slot just below it")
    check(target(pointer: 2 * pitch + 7, grab: 15) == .into(f) && target(pointer: 2 * pitch + 23, grab: 15) == .into(f),
          "everything between is the folder")

    // A point at a time across the folder, from above and below, held at its top, middle and bottom: the folder is
    // reached every time, with no flip-flop.
    for grab in [CGFloat(2), 15, 28] {
        var down = PinnedDragRun(tree, dragging: a.id) // others: b F c
        down.grab = grab
        down.sweep(from: 0, to: 3 * pitch)
        check(down.drops.contains(.into(f)) && down.unsettled == 0, "from above, held \(Int(grab)) pt from its top: into F, settled at every step")
        check(Set(down.drops.map { slotGap($0) ?? -1 }).count == down.drops.count, "and nothing comes back once left (\(Int(grab)) pt)")
        var up = PinnedDragRun(tree, dragging: c.id) // others: a b F
        up.grab = grab
        up.sweep(from: 3 * pitch, to: 0)
        check(up.drops.contains(.into(f)) && up.unsettled == 0, "from below, held \(Int(grab)) pt from its top: into F, settled at every step")
        check(Set(up.drops.map { slotGap($0) ?? -1 }).count == up.drops.count, "and nothing comes back once left (\(Int(grab)) pt, up)")
        var tab = PinnedDragRun(tree)
        tab.grab = grab
        tab.sweep(from: -pitch, to: 4 * pitch)
        check(tab.drops.contains(.into(f)) && tab.unsettled == 0, "a tab from Tabs, held \(Int(grab)) pt from its top, reaches F too")
        var resting = PinnedDragRun(tree, dragging: a.id)
        resting.grab = grab
        resting.sweep(from: 0, to: 2 * pitch - grab + 15)
        let room = resting.spacer
        resting.move(top: 2 * pitch - grab + 15)
        check(resting.drop == .into(f) && resting.spacer == room, "while it's over F the room stays where it was (\(Int(grab)) pt)")
    }

    // The item of a collapsed folder whose tab is active, reached from below: when the folder springs open, the
    // room goes just inside it, above what it shows.
    let x = item("x"), y = item("y")
    let springTree: [PinnedNode] = [.bookmark(item("s")), folderNode("G", open: false, [.bookmark(x), .bookmark(y)]), .bookmark(item("t"))]
    let closed = outline(springTree, active: x.id) // s G+ .*x t
    let opened = PinnedOutline(tree: springTree, isExpanded: { _ in true }, openTab: { _ in nil }, active: x.id) // s G/ .x .y t
    check(describe(closed) == "s G+ .*x t" && PinnedOutline.spacer(3, from: closed, to: opened) == 2,
          "the room below a collapsed folder's active item goes just inside the folder when it springs open")
}

do {
    // Where a drop lands, with the rows drawn as they are: levels, collapsed folders' items, Empty.
    let pitch = PinnedDragRun.pitch
    func at(_ rows: PinnedOutline, room: Int? = nil, row: CGFloat, x: CGFloat = 200) -> PinnedDrop {
        rows.dragStep(spacer: room, centerY: row * pitch, x: x, pitch: pitch).drop
    }
    let a = item("a"), b = item("b"), c = item("c"), z = item("z")
    let tree: [PinnedNode] = [
        .bookmark(a),
        folderNode("F", [.bookmark(b), .bookmark(c)]),
        folderNode("G", open: false, [.bookmark(z)]),
        folderNode("E"),
    ]
    let f = id(tree, "F"), g = id(tree, "G"), e = id(tree, "E")
    let rows = outline(tree, active: z.id) // a F/ .b .c G+ .*z E/ .(empty)
    check(describe(rows) == "a F/ .b .c G+ .*z E/ .(empty)", "the rows the drops below are on")
    check(at(rows, row: 0.2) == .slot(gap: 0, depth: 0, place: PinnedPlace(parent: nil, index: 0))
          && at(rows, row: 0.7) == .slot(gap: 0, depth: 0, place: PinnedPlace(parent: nil, index: 0)),
          "arriving over an item opens the slot there, under the floating row")
    check(at(rows, row: 1.5) == .into(f), "the middle of a folder's row puts it in the folder")
    check(at(rows, row: 1.9) == .slot(gap: 2, depth: 1, place: PinnedPlace(parent: f, index: 0)),
          "the bottom edge of an open folder is the slot before its first item")
    check(at(rows, row: 1.1) == .slot(gap: 1, depth: 0, place: PinnedPlace(parent: nil, index: 1)), "its top edge the slot above it")
    check(at(rows, room: 4, row: 4.5) == .slot(gap: 4, depth: 1, place: PinnedPlace(parent: f, index: 2)),
          "at the bottom of an open folder, a pointer over its items puts it last in the folder")
    check(at(rows, room: 4, row: 4.5, x: 10) == .slot(gap: 4, depth: 0, place: PinnedPlace(parent: nil, index: 2)),
          "and one further left puts it after the folder: the pointer's horizontal position picks the level")
    check(at(rows, row: 4.9) == .into(g) && at(rows, row: 5.5) == .into(g),
          "the item shown under a collapsed folder isn't a slot of its own: the folder's row runs on over it")
    check(at(rows, row: 5.9) == .slot(gap: 6, depth: 0, place: PinnedPlace(parent: nil, index: 3)), "its bottom edge is after the collapsed folder")
    check(at(rows, row: 7.4) == .into(e), "dropping on Empty puts it in that folder")
    check(at(rows, row: 7.9) == .slot(gap: 8, depth: 1, place: PinnedPlace(parent: e, index: 0)),
          "below Empty, the pointer picks inside the empty folder")
    check(at(rows, row: 7.9, x: 10) == .slot(gap: 8, depth: 0, place: PinnedPlace(parent: nil, index: 4)), "or after it")
    check(at(rows, row: 20).place == PinnedPlace(parent: e, index: 0) && at(rows, row: -1) == .slot(gap: 0, depth: 0, place: PinnedPlace(parent: nil, index: 0)),
          "past the ends it's the first or last slot")
    check(at(outline([]), row: 2) == .slot(gap: 0, depth: 0, place: PinnedPlace(parent: nil, index: 0)), "an empty list has one slot")

    // Dragging F itself: it's left out, so it can't land in itself or anything inside it.
    let withoutF = outline(tree, active: z.id, hiding: f)
    let targets = stride(from: CGFloat(-1), through: 7, by: 0.1).flatMap { row in
        [nil, 0, 2, 4].flatMap { room in [CGFloat(0), 30, 200].map { at(withoutF, room: room, row: row, x: $0) } }
    }
    check(!targets.contains { $0.folder == f }, "a dragged folder is never a drop target for itself")

    // A folder springing open keeps the room after the same rows: below the folder's row, above what it shows.
    let h = folderNode("H", open: false, [.bookmark(item("p")), .bookmark(item("q"))])
    let springTree: [PinnedNode] = [.bookmark(item("s")), h, .bookmark(item("t"))]
    let closed = outline(springTree)
    let opened = PinnedOutline(tree: springTree, isExpanded: { _ in true }, openTab: { _ in nil }, active: nil)
    check(PinnedOutline.spacer(2, from: closed, to: opened) == 2, "the room below a folder that springs open goes just inside it")
    check(PinnedOutline.spacer(1, from: closed, to: opened) == 1, "the room above it stays above it")
    check(PinnedOutline.spacer(4, from: opened, to: closed) == 2, "and when it closes again, the room comes back up after it")
}

do {
    // Saving: the tree in its own key, the flat list beside it for 1.3.3, and loading both ways.
    let a = item("a"), b = item("b"), c = item("c")
    let tree: [PinnedNode] = [folderNode("F", open: false, [.bookmark(a), folderNode("G", [.bookmark(b)])]), .bookmark(c), folderNode("E")]
    var lists = BookmarkLists(favorites: [:], bookmarks: [], pinned: [:], pinnedTree: ["default": tree])
    check(lists.savedPinned["default"]?.map(\.title) == ["a", "b", "c"], "the flat pinned key holds every pinned item, depth-first")
    check(lists.savedPinnedTree["default"] == tree, "and the tree key the folders")
    let data = try! JSONEncoder().encode(lists.savedPinnedTree)
    let decoded = try! JSONDecoder().decode([String: [PinnedNode]].self, from: data)
    check(decoded == lists.savedPinnedTree, "a tree comes back from JSON as it was, open state and all")
    let flatOnly = BookmarkLists(favorites: [:], bookmarks: [], pinned: lists.savedPinned)
    check(describe(flatOnly.pinnedTree(of: .defaultProfile)) == "a b c", "a file without the tree loads every pinned item from the flat list, without folders")
    let foldersOnly = BookmarkLists(favorites: [:], bookmarks: [], pinned: [:], pinnedTree: ["default": [folderNode("Only")]])
    check(foldersOnly.pinnedTree(of: .defaultProfile).count == 1 && foldersOnly.savedPinned.isEmpty, "a list of only empty folders keeps them")

    // Ids stay unique across every list: a repeated one is given a new id.
    let twice = BookmarkLists(favorites: ["default": [a]], bookmarks: [], pinned: [:], pinnedTree: ["default": [.bookmark(a), folderNode("F", [.bookmark(b), .bookmark(b)])]])
    let ids = twice.all.map(\.id) + twice.pinnedTree(of: .defaultProfile).allFolders.map(\.id)
    check(Set(ids).count == ids.count && twice.all.count == 4, "an id that turns up twice is replaced, and nothing is lost")
    lists.insert(c, into: .favorites(.defaultProfile))
    check(lists.items(in: .favorites(.defaultProfile)).isEmpty, "an id in a folder can't be added to another list too")
    check(!lists.insert(.folder(PinnedFolder(id: a.id, name: "Clash", isOpen: true, children: [])), intoPinnedOf: .defaultProfile, at: .end(of: nil)),
          "nor used for a folder")
}

do {
    // In the store: New Folder, opening and closing, renaming, and saving it all.
    let file = stateFolder.appending(path: "folders-\(UUID().uuidString).json")
    let spaces = Spaces(stateURL: file)
    let store = spaces.store
    let list = BookmarkList.pinned(.defaultProfile)
    let first = bookmark(store, news, to: list)
    let second = bookmark(store, elsewhere, to: list)
    store.newFolder(in: list, .end)
    var tree = store.pinnedTree(in: list)
    guard case .folder(let made)? = tree.last else { fatalError("New Folder from the header makes a folder") }
    check(tree.count == 3 && made.name == "New Folder" && made.children.isEmpty, "from the header: an empty folder named New Folder, at the end")
    check(store.renaming == .folder(made.id), "it starts in rename")
    store.commitRename("Reading")
    check(store.folder(made.id)?.name == "Reading" && store.renaming == nil, "renaming it names it")
    store.beginRename(.folder(made.id))
    store.commitRename("   ")
    check(store.folder(made.id)?.name == "Reading", "an empty name keeps the old one")

    store.newFolder(in: list, .below(first.id))
    tree = store.pinnedTree(in: list)
    check(describe(tree) == "\(first.title) New Folder[] \(second.title) Reading[]", "from a pinned row: just below it, at its level")
    store.cancelRename()
    store.setFolderOpen(made.id, false)
    store.newFolder(in: list, .inside(made.id))
    tree = store.pinnedTree(in: list)
    check(describe(tree).hasSuffix("Reading[New Folder[]]"), "from a folder: a subfolder at the top inside it")
    check(store.folder(made.id)?.isOpen == true, "and the folder opens, so the new one is in view")
    store.cancelRename()
    store.toggleFolder(made.id)
    check(store.folder(made.id)?.isOpen == false, "a click closes an open folder")

    store.moveToPinned(first.id, list: list, in: .end(of: made.id))
    store.save()
    let reloaded = Spaces(stateURL: file, tabsOf: spaces).store
    check(reloaded.pinnedTree(in: list) == store.pinnedTree(in: list), "the folders, their names and whether each is open survive a restart")
    let saved = try! JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    let flat = (saved["pinned"] as? [String: [[String: Any]]])?["default"]?.compactMap { $0["url"] as? String }
    check(flat == [elsewhere, news], "state.json's flat pinned list still has every pinned item, in display order")
    check(saved["pinnedTree"] != nil, "beside the tree")

    // A file 1.3.3 wrote after this version: no tree key, so the flat list is read, without folders.
    var older = saved
    older["pinnedTree"] = nil
    let olderFile = stateFolder.appending(path: "older-\(UUID().uuidString).json")
    try! JSONSerialization.data(withJSONObject: older).write(to: olderFile)
    let fromOlder = Spaces(stateURL: olderFile, tabsOf: spaces).store
    check(fromOlder.pinnedTree(in: list).map(\.id) == [second.id, first.id], "a file without the tree loads from the flat pinned key")
}

do {
    // Drops into folders: tabs, favorites, pinned items and folders, never across profiles or into themselves.
    let spaces = Spaces()
    let store = spaces.store
    let list = BookmarkList.pinned(.defaultProfile)
    store.newFolder(in: list, .end)
    store.cancelRename()
    let folder = store.pinnedTree(in: list)[0].id
    store.newFolder(in: list, .inside(folder))
    store.cancelRename()
    let inner = store.folder(folder)!.children[0].id

    store.addBookmark(from: spaces.tab(2), instance: defaultCopy, to: list, in: .end(of: inner))
    let pinnedTab = store.folder(inner)!.children.flattenedBookmarks.first
    check(pinnedTab?.url == "https://example.com/2", "a tab dropped on a folder is pinned inside it")
    check(pinnedTab.flatMap(store.openTab(for:))?.id == 2 && listedIds(store) == [1], "and its tab leaves Tabs, as pinning it does")

    let favorite = bookmark(store, news)
    store.moveToPinned(favorite.id, list: list, in: PinnedPlace(parent: folder, index: 0))
    check(favorites(store).isEmpty && store.folder(folder)!.children.first?.id == favorite.id, "a favorite's tile dropped in a folder leaves Favorites")

    store.moveToPinned(folder, list: list, in: .end(of: inner))
    check(store.pinnedTree(in: list).map(\.id) == [folder] && store.bookmarkLists.pinnedPlace(of: inner)?.place.parent == folder,
          "a folder can't be dropped into a folder inside it")

    let loose = bookmark(store, elsewhere, to: list)
    store.moveToPinned(inner, list: list, in: PinnedPlace(parent: nil, index: 0))
    check(store.pinnedTree(in: list).map(\.id) == [inner, folder, loose.id], "a folder moves out to the top level, with what's inside")
    check(store.bookmarks(in: list).count == 3, "and every pinned item is still there")

    let workItem = bookmark(store, "https://work.example/", to: .pinned(work))
    store.moveToPinned(workItem.id, list: list, in: .end(of: folder))
    check(pinned(store, work).map(\.id) == [workItem.id], "lists never cross profiles")

    // Pinned's +, Add to Pinned and Move to Pinned add at the end of the top level; Move to Favorites works from inside.
    store.addBookmarkForCurrentTab()
    check(store.pinnedTree(in: list).last.flatMap { if case .bookmark(let added) = $0 { added.url } else { nil } } == "https://example.com/1",
          "Pinned's + adds at the end of the top level")
    store.moveBookmark(favorite.id, to: .favorites(.defaultProfile), at: 0)
    check(favorites(store).map(\.id) == [favorite.id] && store.folder(folder)?.children.isEmpty == true, "Move to Favorites works from inside a folder")
    // As the tile's menu does: an index past the end is the end, however many items the folders hold.
    store.moveBookmark(favorite.id, to: list, at: .max)
    check(store.pinnedTree(in: list).last?.id == favorite.id, "and Move to Pinned puts it at the end of the top level")
}

do {
    // Collapsed folders keep their items' tabs; Close Tabs; unpinning from inside a folder (#75 at any depth).
    let spaces = Spaces()
    let store = spaces.store
    let list = BookmarkList.pinned(.defaultProfile)
    store.newFolder(in: list, .end)
    store.cancelRename()
    let folder = store.pinnedTree(in: list)[0].id
    store.newFolder(in: list, .inside(folder))
    store.cancelRename()
    let inner = store.folder(folder)!.children[0].id
    let top = bookmark(store, news, to: list)
    store.moveToPinned(top.id, list: list, in: .end(of: folder))
    let deep = bookmark(store, elsewhere, to: list)
    store.moveToPinned(deep.id, list: list, in: .end(of: inner))
    spaces.openAndCreate(top, tabId: 10)
    spaces.openAndCreate(deep, tabId: 11)
    store.setFolderOpen(folder, false)
    spaces.show(.personal)
    check(store.openTab(for: deep)?.id == 11 && listedIds(store) == [1, 2], "items in a collapsed folder keep their tabs, out of Tabs")
    check(store.openTabs(inFolder: folder, inPage: TabStore.SidebarPageWindow(instance: defaultCopy, windowId: 1)).count == 2,
          "a folder knows how many tabs inside it are open in this window, at any depth")

    store.unpin(deep.id, toListedSlot: 2)
    check(store.folder(inner)?.children.isEmpty == true && store.openTab(for: deep) == nil, "an item deep in a folder unpins when dropped on Tabs")
    check(listedIds(store) == [1, 2, 11], "and its tab lands at the slot")

    store.closeTabs(inFolder: folder)
    check(closes(spaces.commands).last == [10], "Close Tabs closes the open tabs of the items inside")
}

do {
    // Delete Folder: asks when there's a pinned item inside, deletes empty ones at once, keeps tabs open.
    let spaces = Spaces()
    let store = spaces.store
    let list = BookmarkList.pinned(.defaultProfile)
    var asked = 0
    var answer = false
    store.confirmFolderDeletion = { reply in
        asked += 1
        reply(answer)
    }
    store.newFolder(in: list, .end)
    store.cancelRename()
    let emptyOuter = store.pinnedTree(in: list)[0].id
    store.newFolder(in: list, .inside(emptyOuter))
    store.cancelRename()
    store.deleteFolder(emptyOuter)
    check(asked == 0 && store.pinnedTree(in: list).isEmpty, "a folder holding only empty folders goes without asking")

    store.newFolder(in: list, .end)
    store.cancelRename()
    let folder = store.pinnedTree(in: list)[0].id
    let inside = bookmark(store, news, to: list)
    store.moveToPinned(inside.id, list: list, in: .end(of: folder))
    spaces.openAndCreate(inside, tabId: 10)
    store.deleteFolder(folder)
    check(asked == 1 && store.folder(folder) != nil, "with a pinned item inside it asks first, and No keeps it")
    answer = true
    store.deleteFolder(folder)
    check(asked == 2 && store.folder(folder) == nil && store.bookmarks(in: list).isEmpty, "Yes deletes it and everything in it")
    check(listedIds(store).contains(10) && closes(spaces.commands).isEmpty, "the open tabs of the items inside stay open, back under Tabs")
    check(TabStore.folderDeletionQuestion == "Deleting this folder will also delete all bookmarks inside. Are you sure?", "the question is word for word")
}

// MARK: - Speakers for pinned items, favorites and collapsed folders (#89)

func audioTab(_ id: Int, audible: Bool, muted: Bool) -> BrowserTab {
    BrowserTab(id: id, windowId: 1, index: id, title: nil, url: nil, active: false, pinned: false, audible: audible, muted: muted,
               loading: false, favIconUrl: nil)
}

func mutes(_ commands: [[String: Any]]) -> [(tabId: Int, muted: Bool)] {
    commands.filter { $0["action"] as? String == "mute" }.compactMap { command in
        guard let id = command["tabId"] as? Int, let muted = command["muted"] as? Bool else { return nil }
        return (id, muted)
    }
}

do {
    // The rules, as a tab row's speaker has them for one tab.
    let silent = TabAudio([audioTab(1, audible: false, muted: false)])
    check(!silent.shows && silent.click == nil, "a silent tab has no speaker, and nothing to click")
    let playing = TabAudio([audioTab(1, audible: true, muted: false)])
    check(playing.shows && !playing.isMuted && playing.symbol == "speaker.wave.2.fill" && playing.help == "Mute Tab",
          "a tab playing sound shows the tab row's speaker")
    check(playing.click?.tabIds == [1] && playing.click?.mute == true, "and a click mutes it")
    let muted = TabAudio([audioTab(1, audible: false, muted: true)])
    check(muted.shows && muted.isMuted && muted.symbol == "speaker.slash.fill" && muted.help == "Unmute Tab", "a muted tab shows muted")
    check(muted.click?.tabIds == [1] && muted.click?.mute == false, "and a click unmutes it")
    let mutedPlaying = TabAudio([audioTab(1, audible: true, muted: true)])
    check(mutedPlaying.isMuted && mutedPlaying.click?.mute == false, "a muted tab that makes sound counts as muted")

    // A collapsed folder's tabs.
    let mixed = TabAudio([audioTab(1, audible: true, muted: false), audioTab(2, audible: true, muted: true),
                          audioTab(3, audible: false, muted: false), audioTab(4, audible: true, muted: false)])
    check(mixed.shows && !mixed.isMuted && mixed.help == "Mute Tabs", "a folder with something playing shows the playing speaker")
    check(mixed.click?.tabIds == [1, 4] && mixed.click?.mute == true, "and a click mutes every tab that's playing, and nothing else")
    let allMuted = TabAudio([audioTab(1, audible: false, muted: true), audioTab(2, audible: true, muted: true),
                             audioTab(3, audible: false, muted: false)])
    check(allMuted.isMuted && allMuted.help == "Unmute Tabs", "a folder whose sound is all muted shows muted")
    check(allMuted.click?.tabIds == [1, 2] && allMuted.click?.mute == false, "and a click unmutes them all")
    check(!TabAudio([audioTab(3, audible: false, muted: false)]).shows && !TabAudio([]).shows, "a folder with nothing playing or muted has none")
    let oneToMute = TabAudio([audioTab(1, audible: true, muted: false), audioTab(2, audible: false, muted: true)])
    check(oneToMute.help == "Mute Tab", "its tooltip counts the tabs a click changes: one to mute here, beside a muted one")
    let oneToUnmute = TabAudio([audioTab(2, audible: true, muted: true)])
    check(oneToUnmute.help == "Unmute Tab", "and one to unmute")
}

do {
    // Mute Tabs and Unmute Tabs in a folder's menu: every open tab, silent or not, so one can be muted before it plays.
    let allSilent = TabAudio([audioTab(1, audible: false, muted: false), audioTab(2, audible: false, muted: false)])
    check(allSilent.menuClick?.tabIds == [1, 2] && allSilent.menuClick?.mute == true && allSilent.menuTitle == "Mute Tabs",
          "a folder whose open tabs are all silent offers Mute Tabs, for all of them")
    let someMuted = TabAudio([audioTab(1, audible: false, muted: true), audioTab(2, audible: true, muted: false),
                              audioTab(3, audible: false, muted: false)])
    check(someMuted.menuClick?.tabIds == [2, 3] && someMuted.menuClick?.mute == true && someMuted.menuTitle == "Mute Tabs",
          "with some muted, Mute Tabs mutes the rest, playing or not")
    let allMuted = TabAudio([audioTab(1, audible: false, muted: true), audioTab(2, audible: true, muted: true)])
    check(allMuted.menuClick?.tabIds == [1, 2] && allMuted.menuClick?.mute == false && allMuted.menuTitle == "Unmute Tabs",
          "with all muted, Unmute Tabs unmutes them all")
    let noneOpen = TabAudio([])
    check(noneOpen.menuClick == nil && noneOpen.menuTitle == nil, "with none open, there's no item")
    check(TabAudio([audioTab(1, audible: false, muted: false)]).menuTitle == "Mute Tabs", "it says Tabs for one, like Close Tabs")
}

do {
    // In the store: a pinned row's and a favorite's speaker and menu, and a collapsed folder's speaker at any depth.
    let spaces = Spaces()
    let store = spaces.store
    let list = BookmarkList.pinned(.defaultProfile)
    let page = TabStore.SidebarPageWindow(instance: defaultCopy, windowId: 1)
    store.newFolder(in: list, .end)
    store.cancelRename()
    let folder = store.pinnedTree(in: list)[0].id
    store.newFolder(in: list, .inside(folder))
    store.cancelRename()
    let inner = store.folder(folder)!.children[0].id
    let top = bookmark(store, news, to: list)
    store.moveToPinned(top.id, list: list, in: .end(of: folder))
    let deep = bookmark(store, elsewhere, to: list)
    store.moveToPinned(deep.id, list: list, in: .end(of: inner))
    let loose = bookmark(store, "https://loose.example/", to: list)
    let favorite = bookmark(store, "https://favorite.example/")
    spaces.openAndCreate(top, tabId: 10)
    spaces.openAndCreate(deep, tabId: 11)
    spaces.openAndCreate(loose, tabId: 12)
    spaces.openAndCreate(favorite, tabId: 13)
    store.setFolderOpen(folder, false)

    check(store.audio(of: loose, inPage: page)?.shows == false && !TabAudio(store.openTabs(inFolder: folder, inPage: page)).shows,
          "nothing playing: no speakers")
    check(store.audio(of: Bookmark(title: "Closed", url: "https://closed.example/"), inPage: page) == nil, "a closed item has no tab, so no speaker")

    spaces.audible = [11, 12, 13]
    spaces.show(.personal)
    check(store.audio(of: loose, inPage: page)?.shows == true && store.audio(of: favorite, inPage: page)?.shows == true,
          "a pinned item's and a favorite's tab playing sound shows their speaker")
    check(TabAudio(store.openTabs(inFolder: folder, inPage: page)).playing == [11], "and a collapsed folder's, for a tab two folders down")
    let rows = PinnedOutline(tree: store.pinnedTree(in: list), isExpanded: \.isOpen, openTab: { store.openTab(for: $0, inPage: page) }, active: nil).rows
    let folderTabs = rows.compactMap { row -> [BrowserTab]? in
        if case .folder(let shown, _, let tabs) = row.kind, shown.id == folder { tabs } else { nil }
    }.first
    check(folderTabs.map { Set($0.map(\.id)) } == [10, 11] && folderTabs.map { TabAudio($0).playing } == [11],
          "the rows' own pass gives the folder's row its tabs, so its speaker needs no lookup of its own")

    // A pinned row's speaker: muted at once, before Safari says so.
    check(store.toggleBookmarkTabMute(loose.id), "a click on the pinned row's speaker")
    check(store.openTab(for: loose)?.muted == true && store.audio(of: loose, inPage: page)?.isMuted == true, "shows it muted at once")
    check(mutes(spaces.commands).last.map { $0.tabId == 12 && $0.muted } == true, "and tells Safari")
    spaces.muted = [12]
    spaces.show(.personal)
    check(store.toggleBookmarkTabMute(loose.id) && store.openTab(for: loose)?.muted == false, "a second click unmutes it at once")
    check(mutes(spaces.commands).last.map { $0.tabId == 12 && !$0.muted } == true, "and tells Safari")
    spaces.muted = []
    spaces.show(.personal)

    // A favorite's badge.
    check(store.toggleBookmarkTabMute(favorite.id) && store.openTab(for: favorite)?.muted == true, "a click on a favorite's badge mutes its tab at once")
    check(mutes(spaces.commands).last.map { $0.tabId == 13 && $0.muted } == true, "and tells Safari")

    // The collapsed folder's speaker: mutes what plays, at any depth, then unmutes what's muted.
    spaces.audible = [10, 11]
    spaces.muted = [10]
    spaces.show(.personal)
    let before = mutes(spaces.commands).count
    check(store.toggleMute(inFolder: folder), "a click on the folder's speaker")
    check(store.openTab(for: deep)?.muted == true && store.openTab(for: top)?.muted == true, "mutes the tab playing, deep inside, at once")
    check(mutes(spaces.commands).dropFirst(before).map(\.tabId) == [11], "and only asks Safari to mute the one that was playing")
    check(TabAudio(store.openTabs(inFolder: folder, inPage: page)).isMuted, "the folder's speaker shows muted")
    spaces.muted = [10, 11]
    spaces.show(.personal)
    let again = mutes(spaces.commands).count
    check(store.toggleMute(inFolder: folder), "another click")
    check(store.openTab(for: deep)?.muted == false && store.openTab(for: top)?.muted == false, "unmutes them all at once")
    check(Set(mutes(spaces.commands).dropFirst(again).map(\.tabId)) == [10, 11] && mutes(spaces.commands).dropFirst(again).allSatisfy { !$0.muted },
          "and asks Safari to unmute each")
    check(store.toggleMute(inFolder: inner) && store.openTab(for: deep)?.muted == true, "a folder inside works on its own tabs")
    spaces.audible = []
    spaces.muted = []
    spaces.show(.personal)
    check(!store.toggleMute(inFolder: folder) && mutes(spaces.commands).count == again + 3, "with nothing playing or muted, a click changes nothing")

    // Reload Tab and Mute Tab in the menus, for an open tab.
    store.reloadBookmarkTab(loose.id)
    check(spaces.commands.last?["action"] as? String == "reload" && spaces.commands.last?["tabId"] as? Int == 12, "Reload Tab reloads the item's tab")
    check(store.toggleBookmarkTabMute(loose.id) && store.openTab(for: loose)?.muted == true, "Mute Tab mutes a silent tab, so it's muted when it plays")
    store.closeBookmarkTab(loose.id)
    let sent = spaces.commands.count
    check(!store.toggleBookmarkTabMute(loose.id), "a closed item has no tab to mute")
    store.reloadBookmarkTab(loose.id)
    check(spaces.commands.count == sent, "nor to reload")

    // Mute Tabs in the folder's menu, open or closed: silent tabs too, at any depth.
    spaces.audible = []
    spaces.muted = []
    spaces.show(.personal)
    store.setFolderOpen(folder, true)
    let fromMenu = mutes(spaces.commands).count
    check(store.toggleMuteFromMenu(inFolder: folder), "Mute Tabs in an open folder's menu, with every tab silent")
    check(store.openTab(for: top)?.muted == true && store.openTab(for: deep)?.muted == true, "mutes each open tab inside at once, two folders down too")
    check(Set(mutes(spaces.commands).dropFirst(fromMenu).map(\.tabId)) == [10, 11] && mutes(spaces.commands).dropFirst(fromMenu).allSatisfy(\.muted),
          "and asks Safari to mute each")
    spaces.muted = [11]
    spaces.show(.personal)
    store.setFolderOpen(folder, false)
    let some = mutes(spaces.commands).count
    check(store.toggleMuteFromMenu(inFolder: folder) && mutes(spaces.commands).dropFirst(some).map(\.tabId) == [10],
          "in a closed folder with one muted, it mutes only the other")
    spaces.muted = [10, 11]
    spaces.show(.personal)
    let all = mutes(spaces.commands).count
    check(store.toggleMuteFromMenu(inFolder: folder) && store.openTab(for: top)?.muted == false && store.openTab(for: deep)?.muted == false,
          "with all muted, Unmute Tabs unmutes them all at once")
    check(Set(mutes(spaces.commands).dropFirst(all).map(\.tabId)) == [10, 11] && mutes(spaces.commands).dropFirst(all).allSatisfy { !$0.muted },
          "and asks Safari to unmute each")
    spaces.muted = []
    spaces.show(.personal)
    store.closeBookmarkTab(top.id)
    store.closeBookmarkTab(deep.id)
    let none = spaces.commands.count
    check(!store.toggleMuteFromMenu(inFolder: folder) && spaces.commands.count == none, "with no tab open inside, it does nothing")
}

// MARK: - Closing Pinned's folders when Safari opens (#90)

do {
    // The launch-date rule.
    let launch = Date(timeIntervalSinceReferenceDate: 800_000_000)
    check(!SafariLaunchRule.isNewLaunch(launch, lastSeen: launch, sawItLaunch: false), "a Safari still running since the launch last seen isn't a new one")
    check(!SafariLaunchRule.isNewLaunch(launch, lastSeen: launch.addingTimeInterval(0.4), sawItLaunch: false),
          "nor when the saved date comes back a fraction of a second off")
    check(SafariLaunchRule.isNewLaunch(launch.addingTimeInterval(3_600), lastSeen: launch, sawItLaunch: false),
          "a Safari launched since then is, though Side Tabs only found it running (as after a Mac restart)")
    check(SafariLaunchRule.isNewLaunch(launch.addingTimeInterval(60), lastSeen: launch, sawItLaunch: true), "and one Side Tabs saw launch is")
    check(!SafariLaunchRule.isNewLaunch(launch, lastSeen: launch, sawItLaunch: true), "one launch seen both ways counts once")
    check(SafariLaunchRule.isNewLaunch(launch, lastSeen: nil, sawItLaunch: true), "with nothing saved, a launch seen happening counts")
    check(!SafariLaunchRule.isNewLaunch(launch, lastSeen: nil, sawItLaunch: false), "but a Safari found running can't be told apart, so it doesn't")
    check(SafariLaunchRule.isSameLaunch(launch, lastSeen: launch.addingTimeInterval(-0.4)) && !SafariLaunchRule.isSameLaunch(launch, lastSeen: nil),
          "the same launch is one within a second of the date saved; with none saved, nothing is")
}

do {
    // In the store: every folder, in every profile, at every depth, closes and is saved; the active item still shows.
    let file = stateFolder.appending(path: "launch-folders-\(UUID().uuidString).json")
    let spaces = Spaces(stateURL: file)
    let store = spaces.store
    let list = BookmarkList.pinned(.defaultProfile)
    let workList = BookmarkList.pinned(work)
    store.newFolder(in: list, .end)
    store.cancelRename()
    let outer = store.pinnedTree(in: list)[0].id
    store.newFolder(in: list, .inside(outer))
    store.cancelRename()
    let middle = store.folder(outer)!.children[0].id
    store.newFolder(in: list, .inside(middle))
    store.cancelRename()
    let innermost = store.folder(middle)!.children[0].id
    let deep = bookmark(store, news, to: list)
    store.moveToPinned(deep.id, list: list, in: .end(of: innermost))
    store.newFolder(in: workList, .end)
    store.cancelRename()
    let workFolder = store.pinnedTree(in: workList)[0].id
    store.newFolder(in: list, .end)
    store.cancelRename()
    let alreadyClosed = store.pinnedTree(in: list)[1].id
    store.setFolderOpen(alreadyClosed, false)
    spaces.openAndCreate(deep, tabId: 10)
    let folders = [outer, middle, innermost, workFolder]
    check(folders.allSatisfy { store.folder($0)?.isOpen == true }, "folders open in two profiles, three deep")

    // Off: a launch leaves them alone, but is remembered.
    var seen: Date?
    var isOn = false
    let memory = FoldersOnSafariLaunch.LaunchMemory(load: { seen }, save: { seen = $0 })
    let first = Date(timeIntervalSinceReferenceDate: 800_000_000)
    FoldersOnSafariLaunch(store: store, isOn: { isOn }, memory: memory).safariIsRunning(launchedAt: first, sawItLaunch: true)
    check(folders.allSatisfy { store.folder($0)?.isOpen == true } && seen == first, "with the setting off, a launch changes nothing, and its date is kept")

    // On: Side Tabs restarting while that Safari keeps running.
    isOn = true
    FoldersOnSafariLaunch(store: store, isOn: { isOn }, memory: memory).safariIsRunning(launchedAt: first, sawItLaunch: false)
    check(folders.allSatisfy { store.folder($0)?.isOpen == true }, "restarting Side Tabs while Safari keeps running leaves the folders as they were")

    // Safari quitting and opening again while Side Tabs runs.
    let watcher = FoldersOnSafariLaunch(store: store, isOn: { isOn }, memory: memory)
    let second = first.addingTimeInterval(3_600)
    watcher.safariIsRunning(launchedAt: second, sawItLaunch: true)
    check(folders.allSatisfy { store.folder($0)?.isOpen == false } && store.folder(alreadyClosed)?.isOpen == false,
          "reopening Safari closes every folder in every profile, at every depth")
    check(seen == second, "and its launch is remembered")
    let shown = outline(store.pinnedTree(in: list), active: store.openTab(for: deep)?.active == true ? deep.id : nil)
    check(describe(shown).contains("*\(deep.title)"), "a closed folder still shows its active item under it")
    let reloaded = Spaces(stateURL: file, tabsOf: spaces).store
    check(folders.allSatisfy { reloaded.folder($0)?.isOpen == false }, "and it's saved")

    // Opened again by hand, they stay open until the next launch: one seen both ways counts once.
    store.setFolderOpen(outer, true)
    watcher.safariIsRunning(launchedAt: second, sawItLaunch: false)
    check(store.folder(outer)?.isOpen == true, "the same launch never closes them twice")
    watcher.safariIsRunning(launchedAt: nil, sawItLaunch: false)
    check(store.folder(outer)?.isOpen == true && seen == second, "nor does a Safari found running with no launch date")

    // Side Tabs starting after Safari launched since it last ran, as after a Mac restart.
    let third = second.addingTimeInterval(86_400)
    FoldersOnSafariLaunch(store: store, isOn: { isOn }, memory: memory).safariIsRunning(launchedAt: third, sawItLaunch: false)
    check(store.folder(outer)?.isOpen == false && seen == third, "starting Side Tabs after Safari launched since closes them")
    check(store.closeEveryPinnedFolder() == 0, "with every folder closed there's nothing to close")

    // A launch seen happening with no date is one all the same, but no date is kept for it: a later start that reads
    // that Safari's real date saves it without closing anything.
    store.setFolderOpen(outer, true)
    watcher.safariIsRunning(launchedAt: nil, sawItLaunch: true)
    check(store.folder(outer)?.isOpen == false && seen == nil, "a launch seen happening with no date closes them, and the saved date is forgotten")
    store.setFolderOpen(outer, true)
    let realDate = third.addingTimeInterval(300)
    FoldersOnSafariLaunch(store: store, isOn: { isOn }, memory: memory).safariIsRunning(launchedAt: realDate, sawItLaunch: false)
    check(store.folder(outer)?.isOpen == true && seen == realDate, "then a start finding that Safari running saves its real date and leaves the folders")
    isOn = false
    store.setFolderOpen(outer, true)
    watcher.safariIsRunning(launchedAt: nil, sawItLaunch: true)
    check(store.folder(outer)?.isOpen == true && seen == nil, "with the setting off, a dateless launch closes nothing, and still forgets the date")
    isOn = true

    // Nothing saved yet, Safari found running (as after an update through Check for Updates): not a launch, but its
    // date is saved, so the next launch counts even if Side Tabs only finds Safari running then.
    seen = nil
    store.setFolderOpen(outer, true)
    let updated = third.addingTimeInterval(600)
    FoldersOnSafariLaunch(store: store, isOn: { isOn }, memory: memory).safariIsRunning(launchedAt: updated, sawItLaunch: false)
    check(store.folder(outer)?.isOpen == true && seen == updated, "with nothing saved, a Safari found running leaves the folders, and its date is saved")
    let nextLogin = updated.addingTimeInterval(86_400)
    FoldersOnSafariLaunch(store: store, isOn: { isOn }, memory: memory).safariIsRunning(launchedAt: nextLogin, sawItLaunch: false)
    check(store.folder(outer)?.isOpen == false && seen == nextLogin, "then a Safari found running with another launch date closes them")
}

// MARK: - A rename ends on a click outside its field (#76 hand test)

do {
    let spaces = Spaces()
    let store = spaces.store
    var editing: [Bool] = []
    store.onRenameStateChanged = { editing.append($0) }
    let field = CGRect(x: 30, y: 100, width: 150, height: 20)

    // A tab: what's typed is kept when the click lands anywhere but the field.
    let key = spaces.key(2)
    store.beginRename(.tab(key))
    store.renameFieldChanged(.tab(key), text: store.displayTitle(for: spaces.tab(2), instance: defaultCopy), frame: field)
    store.renameFieldChanged(.tab(key), text: "Reading list")
    check(!store.renameClick(at: CGPoint(x: 60, y: 110)) && store.renaming == .tab(key), "a click inside the field keeps renaming")
    check(store.renameClick(at: CGPoint(x: 60, y: 300)), "a click elsewhere in the sidebar ends it")
    check(store.renaming == nil && store.displayTitle(for: spaces.tab(2), instance: defaultCopy) == "Reading list", "keeping what's typed")
    check(editing == [true, false], "and gives focus back, as Return does")
    check(!store.renameClick(at: nil), "a click with nothing being renamed does nothing")

    // A new folder left as it is stays New Folder, whatever the click.
    store.newFolder(in: .pinned(.defaultProfile), .end)
    let folder = store.pinnedTree(in: .pinned(.defaultProfile)).last!.id
    store.renameFieldChanged(.folder(folder), text: "New Folder", frame: field)
    check(store.renameClick(at: nil) && store.renaming == nil, "a click in Safari's window or another app ends a folder's rename")
    check(store.folder(folder)?.name == "New Folder", "and an untouched new folder keeps its name")

    // A pinned item: a right-click elsewhere ends it the same way, typed name kept.
    let pin = bookmark(store, news, to: .pinned(.defaultProfile))
    store.beginRename(.bookmark(pin.id))
    store.renameFieldChanged(.bookmark(pin.id), text: "News", frame: field)
    store.renameClick(at: CGPoint(x: 5, y: 5))
    check(pinned(store).first { $0.id == pin.id }?.title == "News", "a pinned item's typed name is kept")

    // A field going away can't end a rename that began after it.
    store.beginRename(.folder(folder))
    store.commitRename("Stale", how: .lostFocus, of: .bookmark(pin.id))
    check(store.renaming == .folder(folder), "a field reporting late for an earlier rename is ignored")
    store.cancelRename(how: .escape, of: .folder(folder))
    check(store.renaming == nil && store.folder(folder)?.name == "New Folder", "Escape keeps the old name")
}

// MARK: - An empty Favorites list's drop area appears only near the top (#76 hand test)

do {
    // Pinned's header ends 60 pt down; the drag starts on a row further down.
    let header: CGFloat = 60
    var reveal = FavoritesReveal()
    check(!reveal.pointerMoved(toY: 140, headerBottom: header, hasFavorites: false, draggingFolder: false) && !reveal.isShown,
          "starting a drag with no favorites leaves their drop area hidden, so nothing shifts")
    for y in stride(from: CGFloat(140), through: 61, by: -1) {
        reveal.pointerMoved(toY: y, headerBottom: header, hasFavorites: false, draggingFolder: false)
    }
    check(!reveal.isShown, "nor while the pointer is still below Pinned's header")
    check(reveal.pointerMoved(toY: 59, headerBottom: header, hasFavorites: false, draggingFolder: false) && reveal.isShown,
          "reaching the header shows it")
    var changes = 0
    for y in [CGFloat(61), 59, 60, 58, 200, 400] where reveal.pointerMoved(toY: y, headerBottom: header, hasFavorites: false, draggingFolder: false) {
        changes += 1
    }
    check(reveal.isShown && changes == 0, "moving back down, or resting at the line, keeps it without another change")
    reveal.reset()
    check(!reveal.isShown, "the drag's end resets it")

    var folder = FavoritesReveal()
    for y in stride(from: CGFloat(140), through: -20, by: -1) {
        folder.pointerMoved(toY: y, headerBottom: header, hasFavorites: false, draggingFolder: true)
    }
    check(!folder.isShown, "a folder being dragged never shows it")
    var some = FavoritesReveal()
    some.pointerMoved(toY: 10, headerBottom: header, hasFavorites: true, draggingFolder: false)
    check(!some.isShown, "with favorites there's a grid already, and nothing changes")
}


// MARK: - Snapshots that change nothing, and changes in place of snapshots (#81)

/// Whether anything observed in the store changes while `action` runs: what the sidebar's views read, the menu bar
/// menu's `isConnected` (#83), and every other property that isn't `@ObservationIgnored`.
func sidebarChanges(_ store: TabStore, while action: () -> Void) -> Bool {
    final class Flag: @unchecked Sendable { var raised = false }
    let changed = Flag()
    withObservationTracking {
        _ = store.isConnected
        _ = store.bookmarkLists
        _ = store.renaming
        _ = store.safariIsFrontmost
        _ = store.dockedWindowTitle
        _ = store.dockedWindowProfile
        _ = store.dockedWindowIsPrivate
        _ = store.dockedLikeWindowCount
        _ = store.dockedWindowSettled
        _ = store.profileToTurnOn
        _ = store.switchPreview
        _ = store.sidebarFade
        _ = store.fadingOutContent
        _ = store.copiesHaveHadTheirChance
        _ = store.snapshots
        _ = store.liveSnapshots
        _ = store.liveInstances
        _ = store.currentWindow
        _ = store.shownContent
        _ = store.displayedContent
        _ = store.lacksWebsiteAccess
        _ = store.activeTab
        _ = store.bookmarkTabs
        _ = store.customNames
        _ = store.currentWindowProfile
        _ = store.otherExtensionCopy
    } onChange: {
        changed.raised = true
    }
    action()
    return changed.raised
}

func changesObject(seq: Int, base: Int, startedAt: Double? = nil, focus: [String: Any]? = nil, windowIds: [Int]? = nil,
                   windows: [[String: Any]]? = nil, tabs: [[String: Any]]? = nil) -> [String: Any] {
    var object: [String: Any] = ["type": "changes", "instance": instance, "seq": seq, "base": base]
    object["startedAt"] = startedAt
    object["focus"] = focus
    object["windowIds"] = windowIds
    object["windows"] = windows
    object["tabs"] = tabs
    return object
}

func snapshotCommands(_ sent: [[String: Any]]) -> Int {
    sent.filter { $0["action"] as? String == "snapshot" }.count
}

do {
    // A snapshot identical to the last one, with only a new number and time, changes nothing anything watches.
    let (store, _) = makeStore()
    let shown = store.displayedContent
    check(shown != nil && store.currentWindow != nil, "the store shows the window")
    check(store.isConnected, "and counts the extension as connected, so the messages below change nothing observed")
    check(!sidebarChanges(store) { send(store, snapshotObject(seq: 2, active: 1, startedAt: nowMilliseconds())) },
          "a snapshot that shows the same as the last one causes no observation change")
    check(!sidebarChanges(store) { send(store, snapshotObject(seq: 3, active: 1)) }, "nor one without a time")
    check(!sidebarChanges(store) { send(store, changesObject(seq: 4, base: 3, startedAt: nowMilliseconds())) },
          "nor changes that change nothing")
    check(!sidebarChanges(store) { activated(store, tab: 1, seq: 5, at: nowMilliseconds()) },
          "nor a report of a switch to the tab that's already highlighted")
    check(sidebarChanges(store) { send(store, snapshotObject(seq: 6, active: 2)) }, "a snapshot that shows another tab does change it")
    check(highlighted(store) == 2, "and shows it")
    check(sidebarChanges(store) { send(store, changesObject(seq: 7, base: 6, tabs: [tab(3, active: false).merging(["title": "Renamed"]) { $1 }])) },
          "and so do changes that rename a tab")

    // The bookkeeping still moves on: a report older than the identical snapshot is ignored, and the heartbeat
    // finds nothing missing.
    let (other, sent) = makeStore()
    send(other, snapshotObject(seq: 5, active: 1))
    activated(other, tab: 3, seq: 4)
    check(highlighted(other) == 1, "a report older than an identical snapshot is still ignored")
    let beat = reply(other, ["type": "heartbeat", "instance": instance, "seq": 5])
    check(beat["needSnapshot"] as? Bool == false && snapshotCommands(sent()) == 0, "and the heartbeat for it finds nothing missing")
}

do {
    // Changes are applied to the state they're counted from.
    let (store, sent) = makeStore()
    _ = reply(store, changesObject(seq: 2, base: 1, tabs: [tab(3).merging(["title": "Three"]) { $1 }]))
    check(store.tab(for: TabKey(instance: instance, tabId: 3))?.title == "Three", "changes rename the tab they carry")
    check(store.tab(for: TabKey(instance: instance, tabId: 2))?.title == "Tab 2", "and keep the others")
    let beat = reply(store, ["type": "heartbeat", "instance": instance, "seq": 2])
    check(beat["needSnapshot"] as? Bool == false && snapshotCommands(sent()) == 0, "the heartbeat counts changes as delivered")

    // A move: the window's new order, and each tab's index from it.
    _ = reply(store, changesObject(seq: 3, base: 2, windows: [["id": 1, "focused": true, "incognito": false, "tabIds": [4, 1, 2, 3]]]))
    let order = store.snapshots[instance]?.windows.first?.tabs.map(\.id)
    check(order == [4, 1, 2, 3], "a window's new order moves its tabs (\(order ?? []))")
    check(store.snapshots[instance]?.windows.first?.tabs.map(\.index) == [0, 1, 2, 3], "and numbers them in it")
    check(store.tab(for: TabKey(instance: instance, tabId: 3))?.title == "Three", "keeping what changed before")

    // A new window with a tab, then focus moving to it.
    _ = reply(store, changesObject(seq: 4, base: 3, focus: ["focusedWindowId": 2, "lastFocusedWindowId": 2, "focusChangedAt": 5.0],
                               windowIds: [1, 2],
                               windows: [["id": 1, "focused": false, "incognito": false], ["id": 2, "focused": true, "incognito": false, "tabIds": [9]]],
                               tabs: [tab(9, active: true, windowId: 2)]))
    check(store.snapshots[instance]?.windows.map(\.id) == [1, 2], "a new window is added in its place")
    check(store.currentWindow?.window.id == 2, "and focus moving to it shows it")
    check(store.window(instance: instance, id: 1)?.tabs.count == 4, "the other window keeps its tabs")

    // Focus leaving Safari: the window focused last stays.
    _ = reply(store, changesObject(seq: 5, base: 4, focus: ["focusedWindowId": -1, "lastFocusedWindowId": 2, "focusChangedAt": 6.0],
                               windows: [["id": 2, "focused": false, "incognito": false]]))
    check(store.snapshots[instance]?.focusedWindowId == -1 && store.currentWindow?.window.id == 2, "focus leaving Safari keeps the window focused last")

    // A window closed: left out of the windows.
    _ = reply(store, changesObject(seq: 6, base: 5, focus: ["focusedWindowId": 1, "lastFocusedWindowId": 1, "focusChangedAt": 7.0], windowIds: [1]))
    check(store.snapshots[instance]?.windows.map(\.id) == [1] && store.tab(for: TabKey(instance: instance, tabId: 9)) == nil,
          "a window left out of the list is gone, with its tabs")
    check(store.currentWindow?.window.id == 1, "and the sidebar shows the other")
}

do {
    // Changes counted from a state the app hasn't got: nothing changes, and the copy is asked for a full snapshot.
    let (store, sent) = makeStore()
    let before = store.snapshots[instance]
    var answer: [String: Any] = [:]
    let changed = sidebarChanges(store) {
        answer = reply(store, changesObject(seq: 5, base: 3, tabs: [tab(2).merging(["title": "Wrong"]) { $1 }]))
    }
    check(!changed && store.snapshots[instance]?.windows == before?.windows, "changes that don't follow from what the app has change nothing")
    check(answer["needSnapshot"] as? Bool == true, "the reply asks for a full snapshot")
    check(snapshotCommands(sent()) == 1 && sent().last?["instance"] as? String == instance, "and so does a command, to that copy")
    _ = reply(store, changesObject(seq: 6, base: 5))
    check(snapshotCommands(sent()) == 1, "a second gap right after doesn't send a second command")
    send(store, snapshotObject(seq: 7, active: 2))
    check(highlighted(store) == 2, "the full snapshot puts it right")
    _ = reply(store, changesObject(seq: 8, base: 7, tabs: [tab(4).merging(["title": "Four"]) { $1 }]))
    check(store.tab(for: TabKey(instance: instance, tabId: 4))?.title == "Four", "and changes follow from it")

    // Changes older than what the app has, overtaken by a full snapshot sent after them, are dropped without asking.
    let commands = snapshotCommands(sent())
    let late = reply(store, changesObject(seq: 6, base: 1, tabs: [tab(4).merging(["title": "Old"]) { $1 }]))
    check(late["needSnapshot"] == nil && snapshotCommands(sent()) == commands, "older changes are ignored without asking for anything")
    check(store.tab(for: TabKey(instance: instance, tabId: 4))?.title == "Four", "and change nothing")

    // Changes naming a tab neither they nor the state carry are a gap too.
    _ = reply(store, changesObject(seq: 9, base: 8, windows: [["id": 1, "focused": true, "incognito": false, "tabIds": [1, 2, 77]]]))
    check(store.snapshots[instance]?.windows.first?.tabs.count == 4, "changes listing a tab nobody sent change nothing")

    // A copy the app has never heard from (the app restarted) is asked too.
    let (fresh, freshSent) = makeStore()
    fresh.safariDidTerminate()
    let first = reply(fresh, changesObject(seq: 3, base: 2))
    check(first["needSnapshot"] as? Bool == true && snapshotCommands(freshSent()) == 1, "changes from a copy the app has nothing of ask for a snapshot")
}

do {
    // Changes are counted from the copy's own last state, not from what reports of switches have made of it since:
    // they stand for a full snapshot, and the rules between snapshots and reports hold for them.
    let (store, _) = makeStore(active: 2)
    activated(store, tab: 3, seq: 2)
    check(highlighted(store) == 3, "a report moves the highlight")
    _ = reply(store, changesObject(seq: 4, base: 1))
    check(highlighted(store) == 2, "changes taken after it that change nothing say Safari is on the tab of the state they're counted from")
    activated(store, tab: 3, seq: 3)
    check(highlighted(store) == 2, "and a report older than them, arriving late, is ignored")
    activated(store, tab: 4, seq: 5)
    _ = reply(store, changesObject(seq: 4, base: 1))
    check(highlighted(store) == 4, "older changes don't undo a newer report")

    // Changes started before a click, still showing the old tab, don't move its highlight back (#19, #20).
    let (clicked, _) = makeStore()
    let before = nowMilliseconds() - 50
    click(clicked, tab: 3)
    _ = reply(clicked, changesObject(seq: 2, base: 1, startedAt: before))
    check(highlighted(clicked) == 3, "changes started before a click don't move the highlight back")
    _ = reply(clicked, changesObject(seq: 3, base: 2, startedAt: nowMilliseconds(),
                                 tabs: [tab(1, active: false), tab(3, active: true)]))
    check(highlighted(clicked) == 3, "changes that show the clicked tab keep it")
}

do {
    // A message is read once: a snapshot's fields straight into Snapshot, its `object` only who sent it.
    let snapshot = snapshotObject(seq: 3, active: 2).merging(["extensionPath": "/Applications/Side Tabs.app/x", "profile": "P"]) { $1 }
    let message = ExtensionMessage(data: try! JSONSerialization.data(withJSONObject: snapshot))
    check(message?.snapshot?.seq == 3 && message?.snapshot?.windows.first?.tabs.count == 4, "a snapshot is decoded straight into its type")
    check(message?.object["windows"] == nil, "its object leaves the windows out")
    check(message?.object["instance"] as? String == instance && message?.object["profile"] as? String == "P"
          && message?.object["extensionPath"] as? String == "/Applications/Side Tabs.app/x" && message?.object["seq"] as? Int == 3,
          "and has who sent it")
    let changes = ExtensionMessage(data: try! JSONSerialization.data(withJSONObject: changesObject(seq: 4, base: 3)))
    check(changes?.changes?.base == 3 && changes?.object["seq"] as? Int == 4, "changes are decoded straight into theirs")
    let heartbeat = ExtensionMessage(data: Data(#"{"type":"heartbeat","instance":"x","seq":2}"#.utf8))
    check(heartbeat?.object["seq"] as? Int == 2 && heartbeat?.snapshot == nil, "any other message keeps all of its object")
    let bad = ExtensionMessage(data: Data(#"{"type":"snapshot","instance":"x"}"#.utf8))
    check(bad != nil && bad?.snapshot == nil && bad?.error != nil, "a snapshot that can't be read is still a message, with why")
}

do {
    // A page's data: icon comes by a short name. A favorite made from its tab keeps the icon itself.
    let (store, _) = makeStore()
    let name = TabStore.namedIconPrefix + "abc123"
    _ = reply(store, changesObject(seq: 2, base: 1, tabs: [tab(2).merging(["favIconUrl": name]) { $1 }]))
    _ = reply(store, ["type": "icon", "instance": instance, "url": name, "data": "QUJD"])
    check(store.savedIconURL(name) == "data:application/octet-stream;base64,QUJD", "the name of an icon that's here is kept as the icon")
    check(store.savedIconURL(TabStore.namedIconPrefix + "other") == TabStore.namedIconPrefix + "other", "one that isn't stays a name")
    check(store.savedIconURL("https://example.com/i.png") == "https://example.com/i.png", "any other icon URL stays as it is")
    let tabTwo = store.tab(for: TabKey(instance: instance, tabId: 2))!
    let window = store.window(instance: instance, id: 1)!
    let profile = store.profile(of: window, instance: instance)!
    store.addBookmark(from: tabTwo, instance: instance, to: .favorites(profile))
    check(store.bookmarks(in: .favorites(profile)).last?.faviconURL == "data:application/octet-stream;base64,QUJD",
          "a favorite made from the tab keeps the icon")
}

// MARK: - Connected, changed only when it changes (#83)

/// Whether reading `read` in a view would be updated by `change`.
func notifies(_ read: () -> Void, _ change: () -> Void) -> Bool {
    final class Flag: @unchecked Sendable { var on = false }
    let notified = Flag()
    withObservationTracking(read) { notified.on = true }
    change()
    return notified.on
}

do {
    let (store, clocks, _) = clockedStore()
    check(store.isConnected, "a message connects the extension")
    check(!notifies({ _ = store.isConnected }, { heartbeat(store) }),
          "a message while connected doesn't update what shows whether it's connected")
    check(!notifies({ _ = store.isConnected }, {
        clocks.pass(1)
        send(store, snapshotObject(seq: 2, active: 2))
    }), "nor does a snapshot")

    clocks.pass(30)
    store.checkConnection()
    check(store.isConnected, "31 s after the last message it's still connected")
    clocks.pass(TabStore.connectedFor - 31)
    store.checkConnection()
    check(store.isConnected, "and at 59 s after it")
    clocks.sleep(3600)
    store.checkConnection()
    check(store.isConnected, "an hour asleep isn't silence")
    clocks.pass(1)
    check(notifies({ _ = store.isConnected }, { store.checkConnection() }),
          "60 s of awake silence: the change shows")
    check(!store.isConnected, "and it no longer counts as connected")
    check(!notifies({ _ = store.isConnected }, { store.checkConnection() }), "looking again changes nothing")

    check(notifies({ _ = store.isConnected }, { heartbeat(store) }), "the next message shows it connected again")
    check(store.isConnected, "and it is")
    store.safariDidTerminate()
    check(!store.isConnected, "Safari quitting disconnects it at once")
    heartbeat(store)
    check(store.isConnected, "and a message from its next launch connects it again")
}

do {
    // A hold longer than `connectedFor`, with the copies asked to pause: the extension stays connected (#80).
    // Silence counts for the connection as for a copy going quiet: not during a hold, nor during the pause a copy
    // says it's in, nor, for copies not heard from since a hold, until the pause they may have missed runs out.
    let (store, clocks, commands) = clockedStore()
    clocks.pass(quiet + 1)
    heartbeat(store)
    hold(store, clocks, [.screenLocked])
    clocks.pass(CopySilence.pauseAfter)
    store.noteQuietCopies()
    check(pauses(commands()).count == 1, "the copies are asked to pause")
    clocks.pass(TabStore.connectedFor * 10)
    store.checkConnection()
    check(store.isConnected, "\(Int(TabStore.connectedFor * 10 + CopySilence.pauseAfter)) s at the lock screen with the copies paused: still connected")
    hold(store, clocks, [])
    check(store.isConnected, "the hold ending doesn't disconnect it")
    let lastAsk = clocks.awake - TabStore.connectedFor * 10
    let missedUntil = max(clocks.awake, lastAsk + CopySilence.pauseLength)
    clocks.awake = missedUntil + TabStore.connectedFor - 1
    store.checkConnection()
    check(store.isConnected, "nor does silence before a pause the copies may have missed has run out, and \(Int(TabStore.connectedFor)) s after")
    clocks.awake += 2
    store.checkConnection()
    check(!store.isConnected, "but silence after that does")

    // A copy saying it's still paused: not counted until its pause runs out. The hold isn't noticed by a
    // notification: the check reads the holds itself.
    heartbeat(store)
    _ = reply(store, message("heartbeat", from: instance, ["seq": 1, "heartbeatsPausedFor": 120_000]))
    clocks.pass(120 + TabStore.connectedFor - 1)
    store.checkConnection()
    check(store.isConnected, "a copy that says it's paused for 2 min is connected until \(Int(TabStore.connectedFor)) s after that")
    clocks.holds = [.displaysAsleep]
    clocks.pass(600)
    store.checkConnection()
    check(store.isConnected, "a hold the store hears of only at the check isn't silence either")
}

try? FileManager.default.removeItem(at: stateFolder)
try? FileManager.default.removeItem(at: stateFolder)

if failures == 0 {
    print("store checks passed")
} else {
    print("\(failures) store check(s) failed")
    exit(1)
}
