# Bookmark Sync

A macOS menu bar app that keeps Chrome and Safari bookmarks identical. Adds, edits, moves, reorders and deletions in one browser are repeated in the other. Chrome Sync and iCloud carry them to your other devices.

```
Chrome <-> extension <-> bookmark-sync-host <-> Bookmark Sync.app <-> Bookmarks.plist <-> Safari
  ^ Chrome Sync                                                                  iCloud ^
```

## Set up

1. Download the app from [Releases](https://github.com/shawnhuangyh/bookmark-sync/releases/latest), move `Bookmark Sync.app` to Applications, and open it.
2. The window walks you through the rest. First, allow **Full Disk Access** (Safari's bookmarks are protected) and reopen the app.
3. In Chrome, open `chrome://extensions`, turn on **Developer mode**, and drag in the folder that **Show Extension Folder** reveals. Leave Developer mode on: without it, Chrome turns the extension off when it is updated.
4. Choose how to start: merge, or make one browser match the other. Each choice shows what it would change.

## The app

- **The window** shows how Safari and Chrome stand, anything that needs a decision, and the latest changes. If Chrome is open but its extension isn't connected, it lists what to check. Open it from the menu bar, or by opening the app again. The app is in the Dock only while the window is open.
- **History**, in the window's sidebar, lists the latest 100 syncs. Each opens as a diff, Safari on the left and Chrome on the right: what was added, edited, moved or deleted in each browser, and what failed. Search finds syncs by bookmark title or URL. **Undo Sync** in the toolbar takes a whole sync back in both browsers, and Restore or Undo on a row (point at it, or right-click) does so for one bookmark or folder. What was changed again since then stays as it is, and so does what a first sync added. An undo is a sync like any other, so it can be undone too. Syncs are kept in `History/` next to the backups.
- **The menu bar icon** has the state of the sync and of each browser, the last three changes, and what you can do right now: Sync Now and Pause, or Open Chrome, Try Again or Resume when that is what's needed.
- **A notification** says so when syncing has stopped until you do something, such as decide about missing bookmarks, or when an error lasts for 10 minutes. Click it to open the window.
- **Updates** are downloaded in the background with [Sparkle](https://sparkle-project.org) and installed when the app quits. The menu offers one that is ready. Settings can turn this off, or switch to betas. The Chrome extension comes with the app and reloads itself when an update changes it.

## What maps to what

| Chrome | Safari |
| --- | --- |
| Bookmarks Bar | Favorites |
| Other Bookmarks | Top level of Bookmarks |
| Mobile Bookmarks | "Mobile Bookmarks" folder |
| "Bookmarks Menu" folder | Bookmarks Menu |

Reading List, tab groups and managed bookmarks are left alone.

## Behaviour

- This Mac is the bridge: changes cross over while it is awake with the app and Chrome running. Anything missed is caught up later.
- One Mac is enough, as iCloud and Chrome Sync carry the changes to the others. With the app on two Macs that share both accounts, each copies a new bookmark before the other's copy arrives, and one browser ends up with it twice. The app keeps such second copies in step and doesn't copy them on. The window says how many there are. To clear up, quit the app on one Mac, then delete the copies.
- A bookmark that is in a folder twice, exactly the same, is copied to the other browser once.
- If both browsers change the same bookmark differently, Safari wins. An edit beats a deletion, and so does moving a bookmark to another folder.
- If more than 10 bookmarks and over 20% would be deleted at once, or one browser suddenly has none left, the app asks first.
- Edits made in Chrome sync together once there have been none for a minute, or after 10 minutes if they don't stop. Settings has other waits, from none to 5 minutes. Sync Now doesn't wait. If you quit Chrome before then, they sync when it next opens.
- Changes from Chrome reach iCloud only while Safari runs. If it's closed, the app opens it in the background for the upload, then posts a notification saying what was synced.
- Both browsers are backed up before every write, in `~/Library/Application Support/BookmarkSync/Backups`. Safari's backups are copies of `Bookmarks.plist`. Chrome's are bookmark HTML files: to restore one, import it in Chrome (Bookmarks and Lists → Import Bookmarks and Settings → Bookmarks HTML File).
- If you edit bookmarks in Chrome while a sync is writing, the app notices, leaves Chrome alone and syncs again once you stop, so your edit isn't overwritten.

## How Safari is written

Safari has no bookmarks API, so `SafariStore` edits `Bookmarks.plist` under Safari's own lock and records each edit in `Sync.Changes`, the journal iCloud uploads from. The format is undocumented and was checked against Safari 27.3. If the file doesn't look as expected, the app stops instead of writing. Safari's sync agent only uploads when Safari asks it to, and it refuses requests from other apps. So when edits are waiting and Safari is closed, the app opens Safari hidden, waits for the upload, and quits it again.

## Develop

Open `BookmarkSync.xcodeproj`. It builds the app and the native host. The sync engine is the local Swift package in `SyncCore/`.

- ⌘R runs the app with the host and extension bundled in. Quit any installed copy first: both would claim the same connection to Chrome.
- ⌘U, or `swift test --package-path SyncCore`, runs unit and fuzz tests (`FUZZ_SEEDS=1500` for a long run).
- `python3 -m unittest discover -s scripts` tests the release script.
- `swift run --package-path SyncCore bookmark-sync-plan` previews a first sync, read-only.
- The app icon is `BookmarkSync/AppIcon.icon`. Edit it with Icon Composer, which comes with Xcode.
- `BOOKMARKSYNC_HOME=/some/folder` runs everything against a sandbox instead of your real bookmarks. The scheme has it ready, off by default, under Edit Scheme → Run → Environment Variables.

## Release

The app updates itself with [Sparkle](https://sparkle-project.org), from the releases of this repository. Installed copies find an update within a day. GitHub Actions builds, signs, notarizes and publishes both channels (`.github/workflows/release.yml`).

| | Release | Beta |
| --- | --- | --- |
| Published by | A tag `v<version>` on the `release` branch | A push to `main`, unless it changes only Markdown files |
| On GitHub | A release per version | One prerelease, tagged `beta`, whose files are replaced |
| Who gets it | Everyone | Those who turn on Receive Beta Updates |

To publish a release, raise `MARKETING_VERSION` in the project, commit, and move `release` up to `main`:

```sh
git tag v1.0.1
git push origin main main:release v1.0.1
```

- Each has two files: the app in a `.zip`, signed with Developer ID and notarized, and the `appcast.xml` that Sparkle's `generate_appcast` makes for it. The name of the `.zip` has no spaces, because GitHub would replace them and break the link in `appcast.xml`.
- Sparkle compares build numbers, not versions, so every published build needs a higher one than the last. It is the number of commits. A fix made on `release` has to be merged back into `main`.
- The release notes are the `feat:` and `fix:` commits since the last release.
- A release stays a draft until it is complete. If a run fails, run it again.
