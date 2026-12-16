# Sync through a plain folder, one file per Mac

Sync keeps each profile's Favorites and Pinned in ordinary files in a folder the user picks (Documents/Side Tabs by
default), and whatever syncs that folder, usually iCloud Drive, carries them between Macs. Side Tabs never talks to
a server. Each Mac writes only its own file, holding every profile's lists as it last combined them and what was
deleted when, and reads the others' to combine them item by item. We chose this because Side Tabs has no server to
run and is signed without the paid Apple Developer Program membership that CloudKit needs.

## Considered Options

- **CloudKit.** Apple hosts it, and it would tell Side Tabs about changes from other Macs and about clashing edits, so
  the plumbing would be easier. It needs the paid membership and a provisioning profile, and it only works for people
  signed in to iCloud. Combining two Macs' edits to the same lists is the same work either way, so if the
  membership comes back, the combining carries over and only where the lists are stored changes.
- **One shared file.** When two Macs save while one is offline, iCloud keeps one version and sets the other aside
  or drops it, and Side Tabs would have to find and combine the copy. With a file per Mac, no two Macs ever write the
  same file.
- **Last save wins.** Simpler, but a Mac that was offline for a week could replace a week of the other Mac's changes
  with one edit, without a word.
- **A backup copy with Restore.** Simpler again, but you'd restore by hand every time you switch Macs.

## Consequences

- macOS asks once for access to Documents, so setup has a step for it. Declining it turns Sync off.
- Picking another folder moves the lists. A Mac still pointed at the old folder notices its own file is gone and asks
  where the folder went, rather than filling the old folder again and drifting apart.
- Deleted items have to be remembered, or a Mac that hasn't heard of a deletion would put the item back.
