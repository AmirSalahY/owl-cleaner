<div align="center">

<img src="app/icon.png" alt="" width="96">

# Owl Cleaner

**See what fills your Mac's disk. Remove only what you choose.**

A free, open-source Mac cleaner that runs entirely on your Mac.
It finds caches, build files, duplicates and leftovers, says what is safe to remove and why,
and never deletes anything on its own.

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-1a1a19?style=for-the-badge)
![Apple Silicon and Intel](https://img.shields.io/badge/Apple_Silicon_%26_Intel-1a1a19?style=for-the-badge)
[![MIT license](https://img.shields.io/badge/License-MIT-0ca30c?style=for-the-badge)](LICENSE)
![Zero dependencies](https://img.shields.io/badge/dependencies-zero-0ca30c?style=for-the-badge)

<img src="docs/screens/overview.jpg" alt="Overview: free space, a bar showing what is safe to clean, and a list of suggestions" width="900">

</div>

> All screenshots show made-up sample data.

## Contents

- [Install](#install)
- [Features](#features)
- [What it scans](#what-it-scans)
- [Safety](#safety)
- [Privacy and security](#privacy-and-security)
- [FAQ](#faq)
- [For developers](#for-developers)
- [License](#license)

## Install

There is no ready-made download yet, so you build the app yourself. You need macOS 13 or later
and **Xcode**.

```sh
git clone https://github.com/AmirSalahY/owl-cleaner.git
cd owl-cleaner
./build-app.sh
```

Open `dist/Owl.Cleaner.dmg` and drag Owl Cleaner to Applications. The app includes everything it
needs to run.

**Full Disk Access (optional).** macOS hides a few places, such as Safari's cache and device
backups, from every app. To include them, turn on Owl Cleaner in System Settings → Privacy &
Security → Full Disk Access, then scan again. Everything else works without it.

## Features

### Cleaning

- **Suggestions.** A short list of what to clean first, with the reason for each.
- **Safe to Clean.** Everything that rebuilds itself, already selected. Clean it in one step.
- **Items held back.** Caches of open apps and recently used projects stay unselected, and the
  list says why.
- **All Items.** Search, sort and filter everything found. Select a row to see why it can go and
  how it comes back.
- **Big & Yours.** Large things that belong to you, such as device backups and virtual machines.
  Shown with their size, never deleted.
- **Duplicate and big files.** Duplicates are matched by content, and the newest copy is marked to
  keep. Files of 50 MB or more are listed by size.
- **Growth.** See which categories grew since your last scan.
- **Never Suggest.** Hide anything you don't want to be asked about again.
- **Undo.** Put items back from the Trash with one click in History.

| Safe to Clean | Confirm before anything moves |
| --- | --- |
| ![List of items that are safe to clean](docs/screens/safe-to-clean.jpg) | ![Confirmation listing every item](docs/screens/confirm.jpg) |
| **All Items** | **Big & Yours** |
| ![Every item found, with size, age and path](docs/screens/all-items.jpg) | ![Large files that are only reported](docs/screens/big-and-yours.jpg) |

### Security check

- **Mac protections.** System Integrity Protection, FileVault, Gatekeeper, the firewall and
  waiting macOS updates.
- **Startup items.** Everything that starts by itself, who signed it, and what deserves a look.
- **Apps.** Unsigned or modified apps, Intel-only apps and waiting Homebrew updates.
- **Project packages (off by default).** Checks your projects' lockfiles against the
  [OSV.dev](https://osv.dev) list of known vulnerabilities.

This is a checkup, not an antivirus. It reports what it finds and never changes a protection.

![Security screen](docs/screens/security.jpg)

### Quick Clean and Slim Apps

- **Quick Clean.** Flush DNS, release local Time Machine snapshots, clear crash reports, restart
  Finder and Dock, and rebuild Spotlight, the font cache or the "Open With" menu.
- **Slim Apps.** Many apps carry code for both Intel and Apple Silicon. Slim Apps removes the half
  your Mac never runs. It works on a copy, and replaces the app only if the developer's signature
  is still valid. Apps that shouldn't be changed are listed with the reason.

| Quick Clean | Slim Apps |
| --- | --- |
| ![Quick Clean actions](docs/screens/quick-clean.jpg) | ![Apps that can be slimmed](docs/screens/slim-apps.jpg) |

### Mac tools

- **Memory.** What uses your RAM, and a button to free inactive memory.
- **Battery.** Health, cycles and a charge limit from 80% to 95%. Limiting depends on your Mac's
  model and firmware; the app tells you if yours doesn't support it.
- **Status.** Live processor, memory, disk, network and battery readings.
- **Performance.** Remove login items and turn launch agents on or off.
- **Uninstaller.** Remove an app together with the files it leaves behind.
- **History.** Every change Owl Cleaner made, kept on your Mac.

| Memory | Battery |
| --- | --- |
| ![Memory screen](docs/screens/memory.jpg) | ![Battery screen](docs/screens/battery.jpg) |
| **Status** | **Performance** |
| ![Status screen](docs/screens/status.jpg) | ![Performance screen](docs/screens/performance.jpg) |
| **Uninstaller** | **History** |
| ![Uninstaller screen](docs/screens/uninstaller.jpg) | ![History screen](docs/screens/history.jpg) |

### In the menu bar

- **Menu bar panel.** Memory, disk and battery at a glance, with Quick Scan and the charge limit.
- **Clipboard history.** Press <kbd>⌘</kbd><kbd>⇧</kbd><kbd>V</kbd> to search, preview, pin and
  paste earlier copies. It is stored encrypted and skips copies that password managers mark as
  private. You can export it with a passphrase.
- **Break reminders.** A full-screen pause on a timer you set. Off by default.
- **Alerts.** Low disk, memory or battery, and an optional reminder to scan.
- **Shortcuts.** Read the battery level and charge limit from Apple's Shortcuts app.

| Menu bar panel | Clipboard history |
| --- | --- |
| <img src="docs/screens/menu-bar.jpg" alt="Menu bar panel" width="300"> | ![Clipboard history with a preview](docs/screens/clipboard.jpg) |

<details>
<summary>Break reminder screenshot</summary>

![Full-screen break with a countdown](docs/screens/break.jpg)

</details>

## What it scans

| For everyone | For developers |
| --- | --- |
| Trash | Xcode & iOS |
| Biggest files | Android & JVM (Gradle, NDK, emulators) |
| Duplicate files | Flutter & Dart |
| Personal & media (old downloads, screenshots) | JavaScript & Node |
| Leftovers from removed apps | Python |
| Updater leftovers | Go, Rust and other languages |
| Browser caches | Game engines |
| App caches and data | Docker & virtual machines |
| Device backups (reported only) | Code editors |
| User and system caches, logs | AI & ML model caches |
| Installers and disk images | Project build files (`node_modules`, `build`, `Pods`, `target`…) |
| Universal apps (in Slim Apps) | App binaries (`.apk`, `.aab`, `.ipa`) |

## Safety

Every item gets one of three labels:

| Label | Meaning | Selected for you? |
| --- | --- | --- |
| **Safe to clean** | A cache or build file that comes back by itself | Yes, unless its app is open or it's in use |
| **Review first** | Can be downloaded or rebuilt, or might be a file you want | No |
| **Big & Yours** | Your own data, or files macOS manages | Can't be deleted here |

Before anything goes, a confirmation lists every item. You choose between moving to the Trash and
deleting permanently. Each path is checked again just before it is removed.

## Privacy and security

- **It stays on your Mac.** No account, no tracking, no uploads.
- **One optional online check.** If you turn on the project package check, package names and
  versions go to OSV.dev. Your code, project names and file paths don't.
- **Closed to other apps and websites.** The scanner listens only on `127.0.0.1`. Every request
  needs a private token, and the `Host` and `Origin` headers are checked.
- **Limited reach.** Only items found by the scan can be deleted, only inside your home folder,
  `/Library/Caches` and `/Library/Logs`. Folders such as Documents and Keychains are protected.

## FAQ

<details>
<summary><b>macOS says the app can't be opened</b></summary>

An app you build without an Apple Developer certificate isn't recognized by macOS on another Mac.
If you trust the copy, open System Settings → Privacy & Security and choose **Open Anyway**.

</details>

<details>
<summary><b>Will it ever delete something by itself?</b></summary>

No. Scanning only reads. Reminders only remind.

</details>

<details>
<summary><b>I cleaned items, but my free space didn't change</b></summary>

Items in the Trash still use space. Empty the Trash to get it back.

</details>

<details>
<summary><b>Some sizes look too small</b></summary>

Owl Cleaner probably can't see everything. Turn on Full Disk Access, then quit and reopen the app.

</details>

<details>
<summary><b>Does it work on Intel Macs?</b></summary>

The default build contains code for both Intel and Apple Silicon.

</details>

## For developers

The app is Swift and AppKit. The scanner is a local Node.js server that uses only built-in modules,
so there is no `npm install`. The app starts the server and talks to it over a local API.

### Run the scanner without the app

```sh
./run.sh     # API on 127.0.0.1:4545, token "dev". Stops anything already using that port.

curl -s -X POST -H "x-native-token: dev" http://127.0.0.1:4545/api/scan/start
curl -s -H "x-native-token: dev" http://127.0.0.1:4545/api/state | jq .totals
```

Set `OWL_DRY_RUN=1` to go through the whole delete process without removing anything.

### Test

```sh
npm test
```

The tests use a throwaway home folder, so your files aren't touched.

### Build options

| Command or variable | Result |
| --- | --- |
| `./build-app.sh` | Universal app and DMG in `dist/` |
| `./build-app.sh --arch arm64` | Apple Silicon only |
| `./build-app.sh --arch x64` | Intel only |
| `./build-app.sh --arch all` | All three DMGs |
| `SIGN_ID="Developer ID Application: …"` | Sign with your certificate |
| `NOTARY_PROFILE=<profile>` | With `SIGN_ID`, also notarize |

The build downloads the official Node.js runtime when it needs one and keeps it in `.node-cache/`.
The version number lives in `VERSION`.

### Project layout

```
app/            Swift app: windows, menu bar, clipboard, breaks, battery helper
server.js       Local API: scanning, deleting, status
lib/            Scanner, safety rules, suggestions, security check, Slim Apps, undo
test/           Tests, using Node's built-in runner
landing/        Website
docs/screens/   README screenshots
DESIGN.md       Colors, spacing and component rules
build-app.sh    Builds the app and DMG
```

To add something to scan, start with `lib/categories.js`. The rules for what counts as safe are in
`lib/policy.js`.

## License

Released under the [MIT license](LICENSE), without warranty. Check what you're about to delete.
