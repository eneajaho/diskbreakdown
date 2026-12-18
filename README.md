# DiskBreakdown

> See where your Mac's disk space went, and get it back safely.

**Website:** [diskbreakdown.com](https://diskbreakdown.com) · **Download:** [DiskBreakdown.dmg](https://diskbreakdown.com/download)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/readme-dark.png">
  <img alt="DiskBreakdown's overview with a treemap of the whole disk, and the confirmation sheet that lists every item before it moves to the Trash" src="docs/readme-light.png">
</picture>

## Why DiskBreakdown

"System Data: 300 GB" doesn't help you decide what to delete. On a developer's Mac most of that space sits in caches, build folders, simulators and copies of `node_modules`. Most of it is safe to remove, but some of it is not. DiskBreakdown measures each location, says what it is, what happens if you remove it and how safe that is, and moves what you pick to the Trash. Nothing is deleted for good until you empty the Trash yourself.

It's a native SwiftUI app with no third-party code. It makes no network requests.

## Get it

- **Download:** get the notarized DMG from [diskbreakdown.com](https://diskbreakdown.com) or the [Releases](../../releases) page. Open it, drag DiskBreakdown to Applications and open it.
- **Build it yourself:** see [Build from source](#build-from-source).

DiskBreakdown needs macOS 15 or later.

## What it finds

- **Overview:** how full the disk is, a treemap of what fills it (developer data, caches, your files, apps and macOS), free space over time, and a "Start here" suggestion.
- **About 45 known locations** in six groups:
  - Xcode and simulators
  - package caches: npm, Yarn, pnpm, Bun, pip/uv/Poetry, Cargo, Go, Gradle, Maven, CocoaPods, SwiftPM, Homebrew, Dart, Deno
  - app caches and logs, including the macOS wallpaper cache
  - tools, browsers and AI: JetBrains, VS Code/Cursor, Playwright/Puppeteer/Cypress, Electron, Ollama, Hugging Face, LM Studio, Android images, coding-agent worktrees
  - your files: Downloads, iPhone backups, Trash
  - other apps: Slack/Discord, Mail, Docker

  Each one shows the tool's own cleanup command to copy, where it has one.
- **What deleting really frees.** APFS clones and hard links mean a folder's size on disk isn't always what you get back. For example, pnpm `node_modules` share files with pnpm's store, and .NET `bin` folders share files with the NuGet cache. DiskBreakdown asks APFS for each file's private size and shows both numbers.
- **Project build folders** across your code folders and coding-agent worktrees: about 70 rules (`node_modules`, `.venv`, `Pods`, `bin/obj`, `target`, `build`, `dist`, `.gradle`, `.dart_tool`, `.terraform`, Unity `Library`…). A summary shows the totals by kind and by last change (the newest change anywhere inside, as in the list).
- **Coding-agent worktrees** show their branch, uncommitted files, and whether they're merged or pushed. Worktrees that would lose work, or that git hasn't checked, are flagged and never preselected. Each one is checked with git again when the confirmation list opens (its checkbox is locked while git runs, so the list holds exactly what was ticked) and right before it moves, and stays if it gained work in between. A folder that is a repository of its own also counts its other branches, tags and stash: any commit that is on no remote.
- **Large files**, with charts by age and kind, and a **folder browser** with size bars.
- **Duplicates:** files with identical contents. One copy of each group always stays. Files inside packages (apps, libraries, Keynote or Scrivener documents, virtual machines, and any folder marked as a package) are never compared, and neither is the build output of projects (`bin` and `obj` beside a `.csproj`, `target` beside `Cargo.toml`, `dist` or `build` beside `package.json`, DerivedData and the other folders Project build folders finds, by the same rules, so a `build` folder of photos with no project beside it is still searched). Only files whose ticked copies free real space are listed, the most space first: at least 1 MB and at least a tenth of one copy. The rest wait in a closed "Not worth removing" section at the bottom, nothing ticked: copies that are APFS clones of each other (they share their space) and copies that all sit inside code repositories. A copy inside a code repository is never ticked, and when a file has copies both inside and outside one, the repository's copy is the one kept.
- **App uninstaller:** removes an app and what it left in `~/Library`, matched only by its exact bundle identifier or exact name. If another app has the same identifier, or the app stays installed because DiskBreakdown can't move it, nothing is ticked: an app that stays keeps its data.
- **Quick Clean** (⇧⌘K, the toolbar or the menu bar): reviews every "safe to remove" location in one sheet. **Put back** returns the last clean-up from the Trash, only while the very items it moved are still there.
- **You see every item before it moves.** Each "Move to Trash" opens a list of everything it would move, with its full path, size and what removing it frees. Anything that needs a second look is flagged at the top.
- **Removal log:** everything DiskBreakdown moved, skipped, couldn't move or put back, with the reason, in `~/Library/Logs/DiskBreakdown/removals.log`. Open it with Window → Removal Log (⌥⌘L). Paths in your home folder are written as `~`. File, project and app names stay, so read it through before you paste it anywhere public. Only you can read the file.
- **Menu bar item:** free space at a glance, plus an alert when less than 10% is free (at most once a day).

It's fast. Folders are measured with `getattrlistbulk` on a few threads, and a cache follows the FSEvents journal so that repeat scans only re-measure what changed. A repeat scan of a full developer Mac takes a few seconds.

## How DiskBreakdown keeps you safe

- **DiskBreakdown doesn't delete anything itself.** It moves items to the Trash, so you can put them back until you empty it. The one exception is `xcrun simctl delete unavailable` (see below), which removes simulators Xcode no longer uses.
- **Every removal goes through `SafetyGuard`:**
  - The item must sit strictly inside an allowed location, never be the location itself.
  - Paths are compared after resolving symbolic links.
  - Protected trees are refused as a whole: home, Desktop, Documents, Downloads, Library, iCloud Drive and other cloud folders (and their File Provider storage), Keychains, Mail, Messages, Photos libraries, credentials (`.ssh`, `.aws`, `.kube`, `.docker`…), Docker's and other container tools' virtual disks, installed tools, JetBrains Local History, anything inside `.git`, and iPhone backup contents.
  - A folder that contains a protected one is refused too.
  - Nothing inside a package (an app, a library, a virtual machine, a Keynote document) moves on its own; Large files and Duplicates don't look inside them. A folder marked as a package in Finder counts too. A folder only named like one is an ordinary folder: `.bundle` (Bundler's settings) and `foo.dist` (a build output) everywhere, and `linear.app` without the `Contents` folder every Mac app has when moving and when searching for project folders (Large files and Duplicates still skip every folder whose name ends in `.app`).
  - Names are compared the way the Mac's disk compares them (Unicode case folding), so another spelling of a protected name is still refused.
  - A cleanup location that is a link counts only when it leads to an ordinary folder in your home folder or on another disk, never onto, into or above your personal folders or system folders.
  - Anything reached through a link is never preselected, and the confirmation list shows where it really is.
  - The confirmation list moves exactly what it shows, even if a scan finishes while it is open.
- **No location offers a folder another one owns.** "Other app caches" never lists `~/Library/Caches/pypoetry` as a whole (Poetry's virtualenvs live there), only Poetry's cache, under Python package caches.
- **Your choices stick.** Once you change the ticks of a location (even "Select none"), a new scan keeps them.
- **Each location has a safety level:**
  - *Safe* (caches, build data): preselected, except caches of apps that are open, which are also skipped right before the move.
  - *Review first* (your files, archives, backups): start unselected.
  - *Clean up elsewhere* (the Trash, Docker): only measured.
- **Project build folders count only when** their project file sits next to them. Anything git tracks is never listed (also when the folder on disk is spelled with other capitals or another Unicode form than in git), and generic names (`build`, `dist`, `bin`) are "safe" only when git ignores them. Nothing inside an app or another package is listed. A folder with a repository anywhere inside is never listed or moved; only the package checkouts SwiftPM and Xcode manage themselves (`.build/checkouts`, `SourcePackages/checkouts`) don't count. A folder written to in the last 10 minutes, anywhere inside, isn't preselected. Everything is checked again right before it moves, and a folder written to since the search stays.
- **The only commands DiskBreakdown runs:**
  - `/usr/bin/xcode-select -p`, once, to learn whether Xcode or the Command Line Tools are installed. Without them `git` and `xcrun` would only open Apple's installer, so DiskBreakdown never runs them then.
  - `xcrun simctl delete unavailable`, only when you press its button and confirm, with a fixed environment, no input and a one-minute timeout. It deletes the simulators it removes for good: they don't go to the Trash.
  - Read-only `git` calls with fixed arguments, without a shell, with a timeout and a cap on their output. Hooks, fsmonitor, submodule recursion, external diff tools and every filter driver are turned off (when a filter driver's name isn't plain ASCII, `git status` isn't run at all), and git never contacts a remote (not even the lazy fetch of a partial clone), so a repository's own config can't make DiskBreakdown run a program.

DiskBreakdown isn't sandboxed, because it has to measure folders across your home folder. Some folders (Mail, backups) also need **Full Disk Access**, and the app explains how to grant it.

## Build from source

You need Xcode 26 or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
git clone https://github.com/eneajaho/diskbreakdown.git
cd diskbreakdown
xcodegen generate
open DiskBreakdown.xcodeproj
```

Run the `DiskBreakdown` scheme. Builds are signed "to run locally", so you don't need an Apple developer account. macOS may ask for Full Disk Access again after a rebuild, because the signature changes each time.

To sign with your own team, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and fill in your team ID and a bundle ID prefix. Git ignores that file.

### Tests

```bash
xcodebuild test -project DiskBreakdown.xcodeproj -scheme DiskBreakdown -destination 'platform=macOS'
```

The tests don't need the app to launch: they compile the engine and model sources directly and work on temporary folders. They cover the safety rules, the folder measurements (hard links, clones, the cache), project folder detection, git checks, duplicates and the uninstaller.

### Screenshots

Debug builds can render the main screens from sample data, without reading any of your folders:

```bash
path/to/DiskBreakdown.app/Contents/MacOS/DiskBreakdown --export-snapshots ~/Desktop/diskbreakdown-shots            # views
path/to/DiskBreakdown.app/Contents/MacOS/DiskBreakdown --export-snapshots ~/Desktop/diskbreakdown-shots --window   # the real window
```

`bash scripts/readme-image.sh` rebuilds the image at the top of this README.

### Make a release

`scripts/release.sh` archives DiskBreakdown, signs it with Developer ID, builds a DMG, has Apple notarize it and staples the ticket. The one-time setup is described at the top of the script.

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md). If DiskBreakdown offered to remove something it shouldn't have, please report it as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE) © 2026 Enea Jahollari
