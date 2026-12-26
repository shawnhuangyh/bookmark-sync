# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Bookmark Sync is a macOS menu bar app plus a Chrome MV3 extension. Together they keep Chrome and Safari bookmarks identical. The app and its native-messaging host are built by `BookmarkSync.xcodeproj`. The sync engine is a local Swift package in `SyncCore/` (Swift tools 6.0, Swift 5 language mode, macOS 14+). The app's only third-party dependency is Sparkle, for updates; `SyncCore` and the host have none. There is no linter config.

## Commands

```sh
open BookmarkSync.xcodeproj   # shared scheme "BookmarkSync": ⌘R runs the app, ⌘U runs the SyncCore tests
xcodebuild -project BookmarkSync.xcodeproj -scheme BookmarkSync -derivedDataPath .build/xcode build   # Debug build
xcodebuild -project BookmarkSync.xcodeproj -scheme BookmarkSync -derivedDataPath .build/xcode test    # tests via Xcode
swift test --package-path SyncCore                                            # same tests without Xcode
swift test --package-path SyncCore --filter SyncTests.testFuzzConvergence     # one test
FUZZ_SEEDS=1500 swift test --package-path SyncCore --filter testFuzzConvergence   # long fuzz run (default 150 seeds; FUZZ_FROM=n starts at seed n, to split a run over processes)
python3 -m unittest discover -s scripts                                       # tests of the release script
swift run --package-path SyncCore bookmark-sync-plan [ChromeProfile]  # read-only preview of a first sync against the real browsers (reads Chrome's file via `ChromeFile`)
```

- `BOOKMARKSYNC_HOME=/some/folder` reroots every path in `Paths` (Safari plist, Chrome folder, app support) to a sandbox. Use it for anything that writes. It also turns off `ICloudUploader`. Under a sandbox only, `BOOKMARKSYNC_FIRST_SYNC=merge|keepSafari|keepChrome` skips the first-sync prompt. Both variables are already in the scheme's Run environment, turned off. `-paused YES` as a launch argument starts paused without saving it: the debug build shares its defaults with an installed copy.
- On every launch the app does two things:
  - It copies the bundled extension to `~/Library/Application Support/BookmarkSync/Extension`, which is where Chrome loads it from. If that changes any file, it leaves the marker `extension-changed` and, once the extension connects, sends it `reload`, which makes Chrome read the files again. So after editing `Extension/`, rebuild and relaunch the app. An extension older than 1.0.2 ignores `reload` and needs it done once in `chrome://extensions`. With Developer mode off, Chrome disables the extension on a reload.
  - It rewrites Chrome's native-host manifest to point at *its own* bundled host.
- Quit any installed copy before ⌘R. `Wire.listen` unlinks and takes over `sync.sock`, so two running copies fight over the Chrome connection.

## Xcode project

- **Targets:** `BookmarkSync` (app) and `bookmark-sync-host` (command-line tool). Both link the `SyncCore` library product.
- **Name:** what people see is "Bookmark Sync", with a space: `PRODUCT_NAME` (so `Bookmark Sync.app` and its executable), the extension's `name` and all UI text. Identifiers have none: the project, target, scheme, module (`PRODUCT_MODULE_NAME`), bundle IDs and the `Application Support/BookmarkSync` folder. Don't rename those: permissions, settings, history and the loaded extension hang on them.
- **Bundle layout:** `installChromeSupport` finds the host and extension through `Bundle.main`, so the app bundle must contain both. The app target depends on the host and copies it into `Contents/MacOS` (the "Embed Native Messaging Host" Copy Files phase, signed on copy). `Extension/` is a folder reference in Copy Bundle Resources, which keeps it a subfolder of `Resources`.
- **Synchronized folders:** `BookmarkSync/` and `bookmark-sync-host/` sync with the project, so new Swift files there need no `project.pbxproj` edits.
- **The `SyncCore` folder reference:** `SyncCore/` is in the project as a local-package *folder reference* (`lastKnownFileType = wrapper`), not as an `XCLocalSwiftPackageReference` dependency. As a dependency, Xcode doesn't load `SyncCoreTests`, and ⌘U finds no tests. Don't "modernize" it.
- **App icon:** `BookmarkSync/AppIcon.icon`, an Icon Composer document: two SVG layers that the system renders as Liquid Glass, with its own dark background. Xcode also makes the `.icns` for macOS 14 and 15 from it, so there is no asset catalog. Open it in Icon Composer, or render it with `ictool` (inside Icon Composer.app). `StatusMenu.glyph` draws the same two bookmarks for the menu bar. The extension's `icon<size>.png` files are the same icon, rendered with `ictool BookmarkSync/AppIcon.icon --export-image --output-file Extension/icon128.png --platform macOS --rendition Default --width 128 --height 128 --scale 1` (and 16, 32, 48): render them again when it changes. Keep `Extension/` flat, because `installChromeSupport` copies files, not folders.
- **Info.plist:** it is generated from build settings (`INFOPLIST_KEY_LSUIElement`, …) and merged with `BookmarkSync/Info.plist`, which holds only Sparkle's keys: Xcode has no build settings for those. The file is excluded from the target's members, or it would be copied as a resource too.
- **Sparkle:** a remote package, pinned by the `Package.resolved` inside the project. Installed copies take only updates that match their `SUPublicEDKey` and look only at `SUFeedURL` or `BetaFeedURL`, so don't change any of them lightly.
- **Releases:** `.github/workflows/release.yml` publishes a beta for each push to `main` and a release for a tag `v<version>` on the `release` branch. README.md says what each consists of. `scripts/release.py` has its decisions and checks, and tests beside it. CI sets the build number to the number of commits (`CURRENT_PROJECT_VERSION` in the project stays 1), because Sparkle compares it, not the version, and every published build needs a higher one than the last. So never rewrite pushed history. The runner uses the Xcode that GitHub makes the default, which can be older than the local one. When trying `generate_appcast`, use a throwaway key in a copy of the app, and give runs side by side their own `CFFIXED_USER_HOME`, because it unpacks into a shared cache.
- **Bundle IDs:** `moe.shawn.BookmarkSync` (app) and `moe.shawn.BookmarkSync.host` (tool). The tool embeds its generated Info.plist (`CREATE_INFOPLIST_SECTION_IN_BINARY`), so its signature carries that ID. Chrome's native-messaging host name `moe.shawn.bookmarksync` is a separate identifier, not a bundle ID: Chrome allows only lowercase letters, digits, `_` and `.` in it.
- **Signing:**
  - Automatic, team `JE9SRTHZY7` (set on both targets; the project-level `S2VJDHJ8HG` is unused), Apple Development, hardened runtime.
  - **No App Sandbox:** the app writes Safari's plist and Chrome's `NativeMessagingHosts`.
  - Full Disk Access belongs to the bundle ID plus the signing certificate (TCC stores the designated requirement, which names the leaf certificate). Changing the team or certificate revokes it, and tccd logs `Failed to match existing code requirement`. Re-grant it after such a change.
- **Version:** the app's is `MARKETING_VERSION` (project level, Debug and Release), the extension's is `version` in `Extension/manifest.json`. The first two parts are always the same in both, and go up together only for a major update (the last part then starts at 0 again). The last part is each side's own: a fix raises it only where the fix is, so 1.0.3 and 1.0.1 belong together.
- **Swift version:** the targets use `SWIFT_VERSION = 5.0` to match the package's `.swiftLanguageMode(.v5)`.

## Architecture

```
Chrome ⇄ Extension/background.js ⇄ (native messaging stdio) ⇄ bookmark-sync-host ⇄ (unix socket sync.sock) ⇄ Bookmark Sync.app ⇄ Bookmarks.plist ⇄ Safari
```

**All decisions are made in Swift.** `background.js` is a thin adapter. It handles one request at a time, across reconnections too. It answers `getTree` (a snapshot) and `apply` (runs ops) and sends a debounced `changed` event. `bookmark-sync-host` is a dumb frame pipe. Both legs use Chrome's native-messaging framing (4-byte little-endian length + JSON, `Wire`), so the host forwards frames unchanged. When the host reaches the app it sends `hello?`, so the extension re-announces its `instance` ID. The app accepts one Chrome connection at a time. A host that is hung up on at once (another profile is connected) waits longer before each new try, up to 16 s.

`ChromeLink` writes on a serial queue, never under its lock: a stuck Chrome blocks the write, and only dropping the connection ends it. That is what a request without a reply for 60 s does.

**Chrome is written only through the extension**, never by editing its `Bookmarks` file. Chrome holds bookmarks in memory and overwrites that file, Chrome Sync ignores edits it didn't make (its `sync_metadata` would re-merge and bring deletions back), and newer Chrome also keeps an encrypted copy. AppleScript can't reorder or move, and it deletes folders with their contents.

**`sync.sock` is guarded** because the app holds Full Disk Access. `HostCheck` accepts only a peer (via `LOCAL_PEERTOKEN`) that meets the designated requirement of the host bundled in the app. Anything else is sent `reconnect` and closed. The usual case is a host still running from an older copy whose binary was replaced on disk: the extension drops that port, and the reconnect alarm (every 30 s) has Chrome start the current host.

**Identifiers that live in two places:** the extension ID is pinned by `key` in `Extension/manifest.json` and repeated as `Paths.extensionID`. The native-messaging host name `moe.shawn.bookmarksync` appears in both `background.js` and `Paths.hostName`. If you change one copy, change the other.

### SyncCore (`SyncCore/Sources/SyncCore`, the only tested code)

- **Model.swift**: browser trees are flattened into `FlatTree`, keyed by each browser's own IDs. The two shared roots are `root:bar` (Chrome Bookmarks Bar ↔ Safari Favorites/`BookmarksBar`) and `root:other` (Chrome Other Bookmarks ↔ Safari top level). Browser-owned folders become `permanent` nodes inside `root:other`: Chrome's Mobile Bookmarks and Safari's Bookmarks Menu. Their contents sync, but the folder itself is never moved, renamed or deleted on its own side. They are in the tree even when empty, so a same-named folder in the other browser pairs with them instead of making a second one; `merge` leaves an unpaired empty one alone. Every two-element array is indexed by `Side.rawValue` (safari = 0, chrome = 1).
- **Baseline** (persisted as `baseline.json`) is the common ancestor for a three-way merge. It is keyed by *pair* UUIDs. Each `Entry.sides[s]` holds what *that* browser last stored (id/title/url). Changes are always measured against a side's own past values, because the two browsers normalise values differently and a cross-side comparison would ping-pong forever. A `nil` side means that browser refused the item, not that it was deleted. A baseline counts only if its `chromeInstance` matches the connected extension; a different Chrome profile needs a new first sync.
- **Merge.swift** (`Merger.merge`) runs in stages:
  1. `match` binds browser IDs to pairs. It tries, in order: baseline IDs; a content re-match for IDs a browser reissued (e.g. after a Chrome Sync re-download), where an item that still looks as recorded also takes over the pair of one that was changed next to it; identical items in the same folder; and, on first sync only, the same URL anywhere. Except on a first sync, two more steps follow, both for the sake of a second Mac running the app on the same accounts (each Mac's writes reach the other as edits by a user):
     - `findTwins`: an unmatched item that looks exactly like one next to it (`plan.twins`) shares that one's pair ID instead of getting its own. It isn't copied to the other browser, but follows its original: edited, moved and deleted with it. It is never deleted just for being a copy, or both Macs would delete, each the other's. Folders are copies by name alone, and what is in a copy counts as being in the original and stays put. It's a new item if the look it shares is only what the original had before an edit on the same side.
     - `uncross`: look-alikes are paired in tree order, and identical bookmarks that changed places swap pairs instead of moving, or two Macs would move them past each other forever.
  2. It decides each pair's parent and whether it survives. An edit beats a deletion, and so does moving a bookmark to another folder (but not moving a folder, which would survive empty). A one-sided move wins, and true conflicts go to `MergeOptions.prefer` (Safari by default). A folder deleted on one side survives if a surviving item is inside it. `breakCycles` handles opposite moves.
  3. `resolve` sets title/url per side, and `mergeOrder` sets sibling order.
  4. `generateOps` emits ops per side in a fixed order: bookmark deletes first, then a top-down pass of create/move/update (a longest-increasing-subsequence keeps moves to a minimum), then empty-folder deletes, deepest first.
  `Merger.nextBaseline` builds the next baseline from the actual `OpResult`s. Whatever failed is recorded so that the next run, which is an ordinary one without the user's first-sync or restore choice, reaches the same result:
  - After a failed update or move, what the failing browser still has becomes the ancestor, so the other one's version counts as the change. This goes for the failed part only (title, URL or folder): what did reach both browsers is recorded as it is now. With the old entry, it would look like an edit or a move that beats a deletion made before the retry, and the item would come back.
  - A failed delete keeps its old entry, but with the IDs the browsers have now, as an item matched by content has a new one. With no old entry (first sync), a replaced item gets one on both sides, so it reads as deleted rather than new.
  - A failed create gets no entry: the item is still in one browser only, so it is new there. Its old entry would read as deleted from the other.
  - A failed reorder records the order the failing browser had. With the merged order, or that of the old baseline once the user goes back to it, the browser that missed it would look like the one just reordered.
  - Second copies are recorded in `copies`, with their look after the run: one that couldn't follow its original no longer looks like it. If a deletion leaves only a copy, that becomes the item in the entry. `uncopied` lists what a failed create left in one browser only, which must not be taken for a copy of something next to it.
  - `permanent: true` (such as an invalid URL) isn't retried: a refused create records that side as `nil`, and a refused update records each side as it is.
- **Speed:** a library can hold thousands of items in one folder, so the matching, ordering and record steps must stay near-linear. `match` buckets look-alikes by key and takes the first one in browser order. `mergeOrder` and `SyncRecord` thread items into place instead of calling `firstIndex`/`insert`. `URLKey` memoises `normalizedURL`, and the Safari journal is indexed by bookmark. When rewriting one of these, compare old and new plans and records on random trees with many look-alikes: the fuzz test alone rarely has two equal candidates in one folder.
- **History.swift**: `SyncRecord(plan:safari:chrome:results:)` describes one run for the app's History. It has one `Row` per pair that got an op, with each side's before/after values, verbs, error, and `movedFrom`. `count` leaves out what failed. Rows are grouped by folder in merged-tree order, and deleted items go back where they were. `folders` holds each folder's path per side. It reads `MergePlan.pairOf`, as `nextBaseline` does.
- **Op semantics** must match in three implementations: `SafariStore.Document.apply`, `background.js` `apply()`, and `FakeChrome` in `SyncCore/Tests/SyncCoreTests/Support.swift`. The rules:
  - `ref` is a browser ID, a root, or `new:<pair>` for an item created earlier in the same run.
  - `after: nil` means "first".
  - If a create was refused, a later op placed after it goes after whatever that create would have followed.
  - A delete only removes empty folders; never use `removeTree`.

  `ChromeLink.apply` splits ops into batches (≤200 ops, ≤800 KB) because Chrome drops messages over 1 MB. `first: true` resets the extension's `new:` ref map. After a batch that isn't confirmed it sends no more: later batches carry no stamp, and another profile may have connected.

  **Chrome's stamp** stands in for Safari's fingerprint. Every bookmark event in the extension bumps a counter, and the stamp is `<worker epoch>:<count>`.
  - `getTree` returns the stamp taken *before* it reads the tree.
  - The first `apply` batch sends that stamp back as `expect`. If Chrome changed in between, the extension replies `stale` and applies nothing, and the app sends no further batches.
  - The cycle then records those ops as failed (Safari's half stays applied), and syncs again after 1 s, or once the edits in Chrome have settled.
  - An extension too old to send a stamp just isn't checked.
- **Undo.swift**: `MergeOptions.undo` takes earlier runs (`SyncRecord`), or some of their rows, back in both browsers. `merge` does it as its last step before `generateOps`, on top of whatever is new, so backups, stamps and retries need nothing of their own. After a failure, the next, ordinary run must finish it.
  - `Undo.outcome(on:)` decides everything, from what the browsers have now and the record. The app calls it with the baseline to know which rows can still be taken back.
  - It never overwrites newer work: a title, URL or folder is only taken back if it is still what the run made it, and an added item only deleted if it is unchanged. What a first sync added, or a run put back (`Row.again`), isn't deleted, as it was one browser's own.
  - A deleted item comes back under its old pair ID, in its old folder. If that is gone, it is made again, unless there is one of the same name. If something that looks the same is there already, nothing is added.
  - `Row.was` is the old folder and neighbours. Records from before 2026-12-26 have none, so what comes back goes to the end of its folder.
  - `MergePlan.undone` keeps these deletions out of the mass-deletion guard: the user has confirmed them.
- **SafariStore.swift**: Safari has no API, so this edits `Bookmarks.plist` directly:
  - It takes Safari's cooperative lock (a `Library/Safari/lock` directory), also when its owner is gone or hasn't said who it is for 10 minutes, and checks a SHA-256 fingerprint from the snapshot. A mismatch throws `changedUnderneath`, and `SyncController` retries up to 4 times.
  - It refuses to write while CloudKit migration is incomplete (`CloudKitMigrationState != 3`).
  - It doesn't save when every op failed: a new mtime would trigger another sync.
  - It backs up the file, re-parses its own output before saving, and replaces the file atomically.
  - Every edit is journaled in `Sync.Changes`, copying how Safari's `BookmarkChangeTracker` coalesces entries (Add/Modify/Delete, `IsMove`, Delete dropped when there is no `ServerID`). Without the journal, edits never reach iCloud and can be reverted.
  - Reading List, `ShouldOmitFromUI` items and proxies are hidden from the tree and kept at the top of the root.
  - The format is undocumented (checked against Safari 27.3). When something unexpected turns up, throw `SafariError.unreadable` rather than guess.
- **ChromeFile.swift**: reads a profile's bookmarks from disk, for the read-only `bookmark-sync-plan` only. It prefers `AccountBookmarks` (what Chrome Sync covers when signed in without full sync, and what the extension picks via `syncing`) over `Bookmarks`.
- **BookmarkHTML.swift**: Netscape bookmark file output, the format Chrome exports and both browsers import. Chrome backups use it.

### The app (`BookmarkSync/`)

`SyncController` is a `@MainActor` state machine. The app is plain AppKit (`@main enum BookmarkSyncApp` + `AppDelegate`), not a SwiftUI `App`.
- **Two surfaces, one job each:** the menu bar menu (`StatusMenu`) is for a glance and quick actions. Whatever has to be read or decided (setup, first sync, missing bookmarks, history, settings) is in the main window only. Don't put choices back in the menu: give the state an `action` in `StatusLook`, which adds a menu item that opens the window.
- **`BrowserLook`** is how one browser stands (count, note, symbol), for its card in the window and its line in the menu.
- **`StatusLook`** turns `Status` into the icon, colour, title and detail that both surfaces show. `SetupStep` is what's left before the first sync. It is `nil` once there is a baseline, so a later lost permission or a new Chrome profile doesn't look like setup.
- **Main window** (`MainWindow`): AppKit hosting SwiftUI (`NavigationSplitView`, toolbar bridged with `sceneBridgingOptions`). `Navigator.page` is the sidebar selection: Overview (`OverviewView`), Settings (`SettingsView`) or one sync (`DiffView`).
  - It opens at launch, except at login once set up (`openedAtLogin`), and when the app is opened again.
  - While it is open the app switches to `.regular` activation, so it appears in the Dock and ⌘-Tab, and `AppDelegate`'s main menu gives it ⌘W and the editing shortcuts. On close it goes back to `.accessory` and the window is released, so nothing redraws with each sync.
  - Overview's Recent Changes shows single bookmarks (`RecentChanges`), the sidebar whole syncs.
- **Liquid Glass:** go through `Glass.swift` (`glass(in:)`, `glassButton`, `GlassGroup`, `topBar`), which falls back to materials before macOS 26. Inside a glass panel use `.bordered` buttons, not glass on glass. In `Bridge`, a browser that can be reached flows into the status sign (gap below the `GlassGroup` spacing) and one that can't comes apart from it. The sign's colour is a fill, because a glass tint goes grey in an inactive window.
- **Menu:** rebuilt on open, and live while open, only when visible state changed (`signature`, so add to it whatever the menu starts to show). From the top: the state and both browsers, what helps in this state (`addActions`: Open Chrome, Try Again, Resume… in place of a Sync Now that would do nothing), the last three syncs, the app. It has one width, `MenuHeader.width`: titles are cut to fit, or they would stretch it. Only the recent changes have images, as macOS 27 hides those of commands.
- **Updates** (`Updates.swift`): Sparkle downloads an update in the background and installs it when the app quits. `waiting` is its version, offered in the menu and Settings. Debug builds never update, as they would replace themselves with the latest release. There are two feeds in `BookmarkSync/Info.plist`, each listing only its newest version: `SUFeedURL` is the `appcast.xml` of the latest GitHub release, and `BetaFeedURL` that of the prerelease `beta`. They are separate because a fix to a release has a higher build number than a beta with newer code.
- **Missing extension** (`extensionMissing`): Chrome has a window on screen, but its extension hasn't connected for 90 s. `StatusLook` then has an `action`, and Overview lists what to check (`Reconnect`). It isn't set while Chrome has no window, as its profile may not be loaded then.
- **Notifications** (`Notifier.swift`): it owns the notification centre's delegate, also for `ICloudUploader`. It posts once when a state with an `action` has lasted 10 s, or a `.problem` 10 minutes, and takes the notification back when the state ends. `.syncing` and `.starting` don't count as an end, because every retry passes through them. So a new state that waits for the user needs only an `action`.
- **Second copies** (`copies`, from `plan.duplicates`) are explained in Overview. While there are any, `takeBreak` makes the app wait 30 s to 5 min after 8 runs with changes within 15 min (`rest`): two Macs that always sync at the same time can answer each other forever, and one that waits for the other settles it.
- **Deletions:** choices that delete bookmarks confirm in an `NSAlert` whose default button is Cancel (`confirm(…, deletes: true)`).
- **History:** every cycle that applies ops saves a `SyncRecord` through `HistoryStore`: one JSON file per run in `History/` (0600), newest 100 kept, loaded in the background at launch. It is the only list of what happened. New fields must be optional, as older files stay. `DiffView` offers the undo, for the whole run in the toolbar and for a row on hover and in its context menu; undos asked for during a run add up in `requested`. `SyncRecord.headline` is its one-line form, in the menu, the sidebar and Overview.
- **Triggers:** an mtime poll of the Safari plist every 2 s, plus the extension's `changed`/`hello` messages. All of them go through the debounced `syncSoon`, whose task only waits: the run gets a task of its own, so a later call can't cancel it. Runs are serialized with the `running`/`again` flags, and a choice made during a run waits in `requested`. `retrySoon` is for retries (failed ops back off from 30 s to 1 h, errors from 15 s) and never puts off a sync that is due sooner.
- **Edits in Chrome wait** (`chromeEdited`, status `collecting`) until there have been none for `quiet` seconds (a setting, 60 by default; 0 doesn't wait), at most 10 minutes, so tidying up by hand is one sync and opens Safari once. `cycle` enforces it, after `uploader.check` and before reading Chrome, because syncs for other reasons must wait too: each upload rewrites Safari's plist, which triggers one. Whatever the user asks for goes through `syncNow`, which doesn't wait, not even for edits made after it (`asked`): the run would return early and lose the user's choice. `changed` messages during an `apply` and for 3 s after it are the app's own writes coming back (`echoUntil`) and don't start a wait.
- **A cycle:**
  1. Snapshot Safari and fetch Chrome's tree (with its stamp).
  2. With no valid baseline, show the three first-sync previews and stop.
  3. Mass-deletion guard: if more than `max(10, total/5)` bookmarks would be deleted, or the other browser has none left, ask first, listing them (`needsApproval`). The user can approve or restore. `approved` holds how many deletions per side need no further question: the number approved, then those that failed and are being retried.
  4. Back up Chrome, apply to Safari (backing it up first), then apply to Chrome with the stamp. Just before Chrome, save the baseline as if Chrome did nothing, so quitting half-way leaves a failed run to retry rather than deletions to copy.
  5. Save the baseline.

  Parsing, merging, writing and building the record run in `offMain` (a detached task), so the menu stays responsive with big libraries. Anything called from there must be `nonisolated`, and `SafariStore` is `Sendable` for that reason.
- **Backups:** they go to `Backups/`. Safari's are copies of `Bookmarks.plist`. Chrome's are bookmark HTML files (`BookmarkHTML`), restored by importing them in Chrome. The first-ever backup of each kind (`<Browser> original.*`, any extension) is kept, plus the 50 latest. A backup identical to the latest is skipped, so a sync that keeps failing can't push out the older ones. Their order is by file date, as the local time in the names can go back.
- **`ICloudUploader`:** Safari's sync agent (`SafariBookmarksSyncAgent`) uploads the journal only when Safari asks it to. It rejects XPC requests from other apps ("Missing entitlement"), so private-API nudging doesn't work. Each cycle passes `Snapshot.pendingUploads` (the journal size; `nil` when iCloud is off) to the uploader:
  - It reports a `State` (off, up to date, uploading, waiting), shown on Safari's card.
  - If edits are waiting and Safari is closed, it opens Safari hidden. Once the journal is empty it quits Safari again, unless the user has switched to it since (`used`).
  - Failed attempts back off: 10 minutes, doubling up to 6 hours. Safari quitting by itself counts as one.
  - While syncing is paused it doesn't open Safari, but still sees an upload through.
  - When the journal empties, it posts a notification listing the edits this app wrote (`wrote(_:_:title:)`).

### Tests

`Support.swift` provides the following:
- `FakeChrome` mimics `chrome.bookmarks`: numeric IDs, normalised URLs, `bad:` URLs refused, only empty folders deletable. `failAfter` makes it drop out part-way.
- `Fixture.make` writes a realistic binary Safari plist to a temp dir.
- `World` runs full sync rounds. Each round also builds a `SyncRecord` into `World.record`, and checks that the record covers every changed pair, so the fuzz test exercises it too.
- `outline()` gives a comparable view of a tree.

`TwoMacsTests` simulates two Macs with the app and the two clouds between them. Its fuzz test makes one edit at a time in even seeds and several at once in odd ones. It lets 1 in 100 seeds go on changing the same few things forever (it is about 1 in 500 of the odd ones), but nothing may multiply. `World.same` compares exactly, or only what is in which folder once there are second copies. `randomEdits(alike:)` decides whether it may make look-alikes in one folder.

`UndoTests` covers taking runs back. Its fuzz test asserts that both browsers are exactly as before, that undoing the undo does it again, and that an ordinary run finishes an undo in which Chrome dropped out.

`RetryTests` covers what the run after a failed or interrupted one must do. `ChromeFileTests` covers the on-disk Chrome reader and the HTML backup format. The extension isn't covered by `swift test`. `testFuzzBookmarksMenu` does the same around Safari's permanent menu folder, where the two sides can't always be identical. To check a change to `background.js`, load it in Node with a stubbed `chrome` object (`vm.runInNewContext`) and drive `onMessage`.

`testFuzzConvergence` makes random concurrent edits on both sides, with Chrome disconnecting part-way. After each round it asserts both browsers match and that a second sync is a no-op. After an interrupted run it asserts that the retry changes only Chrome, since Safari already holds the merged result: matching alone doesn't show whose change won. Odd seeds include refused URLs. `testFuzzSafariEditsBeforeTheRetry` edits Safari between an interrupted run and its retry, and asserts that Chrome becomes exactly Safari. Safari's IDs are random, so a seed doesn't replay the same edits: work from the trees in the failure message. If you change merge or op behaviour, run it with a high `FUZZ_SEEDS`.
