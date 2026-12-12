<div align="center">

# Extractly

**Extract ZIP files exactly where you want, directly from Finder.**

A lightweight, native macOS menu-bar utility. Right-click a ZIP, choose **Extractly: Extract To…**, pick any folder — including an external drive — and Extractly extracts it there. No extracting first and moving files afterwards.

![macOS 26.2+](https://img.shields.io/badge/macOS-26.2%2B-blue)
![Swift](https://img.shields.io/badge/Swift-SwiftUI%20%2B%20AppKit-orange)
![Release](https://img.shields.io/badge/release-v1.0.0-green)
![License: MIT](https://img.shields.io/badge/license-MIT-lightgrey)

[Download v1.0.0](https://github.com/guruparan27-deque/Extractly/releases/tag/v1.0.0) · [Build from source](#building-from-source) · [How it works](#how-it-works)

</div>

---

## Screenshots and demo

### Menu Bar and Settings

| Menu-bar popover | Settings |
| :---: | :---: |
| <img src="Extractly/ExtractlyUITests/Screenshots/menu_bar.png" alt="Extractly menu-bar popover showing Ready status, Settings and Quit options" width="420"> | <img src="Extractly/ExtractlyUITests/Screenshots/settings.png" alt="Extractly Settings window showing available preferences" width="420"> |

### Extraction Workflow

| Finder right-click menu | Choose a destination |
| :---: | :---: |
| <img src="Extractly/ExtractlyUITests/Screenshots/extractly_extract.png" alt="Finder context menu showing Extractly Extract To option" width="280"> | <img src="Extractly/ExtractlyUITests/Screenshots/folder_choose.png" alt="Native folder picker for choosing the extraction destination" width="480"> |
| **Extraction progress** | **Extracted folder in Finder** |
| <img src="Extractly/ExtractlyUITests/Screenshots/progress.png" alt="Extractly extraction progress window with progress bar and Cancel button" width="420"> | <img src="Extractly/ExtractlyUITests/Screenshots/successful_extraction.png" alt="Finder showing the successfully extracted folder" width="420"> |

### Demo Video

[Watch Extractly in action](YOUR_VIDEO_LINK)

---

## The problem

Double-clicking a ZIP in Finder extracts it **next to the archive** — usually in Downloads. If you actually want the files somewhere else, such as a project folder or a USB drive, you have to:

1. Extract the archive.
2. Find the extracted folder.
3. Move it to where you wanted it in the first place.
4. Often delete the leftover copy in Downloads.

That is several extra steps for something you do all the time, and moving large extracted folders across drives takes time twice.

## The solution

Extractly adds one item to Finder's right-click menu for ZIP files: **Extractly: Extract To…**

You choose the destination first, and Extractly extracts the archive straight into it. The result is a single new folder named after the ZIP, in the place you picked. Extractly runs quietly in the menu bar and stays out of the way until you need it.

---

## Features

**Finder workflow**
- **Extract To… in Finder** — a right-click menu item for ZIP files, provided through macOS Services.
- **Any destination** — a native macOS folder picker (with **New Folder**), starting next to the ZIP. External drives work like any other folder.
- **Menu-bar app** — no Dock icon; a small popover shows the status, **Settings…** and **Quit Extractly**.

**Safe extraction**
- **Never overwrites** — each extraction creates a new folder named after the ZIP; if that name is taken, Extractly uses `Name 2`, `Name 3`, … like Finder.
- **All or nothing** — files are extracted into a hidden temporary folder first and only renamed to the visible folder once everything succeeded. A visible output folder always means a complete extraction.
- **Cleanup after cancellation or failure** — the temporary folder is removed, and Extractly verifies that it is really gone. If it can't be removed, you are told exactly where it is.
- **Recovery from interruptions** — temporary folders left behind by a crash or forced quit are cleaned up the next time you extract into the same folder (only folders that are provably abandoned; see [How it works](#how-it-works)).
- **ZIP checks before extracting** — password-protected archives, split (multi-part) archives, damaged archives and unsupported ZIP64 layouts are detected up front and rejected with a clear message, so nothing is half-extracted.
- **Path safety** — entries that try to write outside the destination (“zip-slip”) and links pointing outside it are blocked.
- **Keeps download information** — the ZIP's quarantine (“downloaded from the internet”) information is copied onto the extracted files, as Archive Utility does, so Gatekeeper still checks apps and scripts from downloaded archives.

**While extracting**
- **Progress window** with a progress bar and a **Cancel** button that genuinely stops the extraction.
- **Clear results** — a success, cancelled or error state with plain-English messages.
- **Optional** — show the extracted folder in Finder, and post a macOS notification when an extraction finishes.
- **Safe quitting** — quitting, logging out, restarting or shutting down during an extraction asks first. *Keep Extracting* cancels the quit; *Quit and Cancel* cancels the extraction, waits until the cleanup is verified, and then lets macOS continue.

**Convenience**
- **Launch at Login** using Apple's modern ServiceManagement API (see [Launch at Login](#launch-at-login)).
- **Native look** — SwiftUI and AppKit, following the system light/dark appearance.

---

## How it works

```
Finder ──(macOS Services: "Extractly: Extract To…")──▶ ServiceProvider
                                                         │
                                     native folder picker (NSOpenPanel)
                                                         │
                                  ExtractionService (background thread)
                                  1. ZipPreflight: check the ZIP
                                  2. unzip into  <destination>/.Extractly-<UUID>.partial
                                  3. copy the ZIP's quarantine information
                                  4. rename to   <destination>/<ZIP name>   (or "<ZIP name> 2", …)
                                                         │
                                  progress window · notification · Finder
```

**Finder integration.** Extractly registers a macOS **Service** in its `Info.plist` (`NSServices`) for files of type `public.zip-archive`. When you choose **Extractly: Extract To…**, Finder sends the selected file to the running app (launching it if needed), where `ServiceProvider` receives it, shows the folder picker and starts the extraction. No Finder extension or helper app is involved.

**Extraction.** `ExtractionService` runs on a background thread so the app stays responsive:

1. **Pre-flight check** (`ZipPreflight`) — reads the archive's table of contents without extracting anything. It rejects encrypted entries, split archives and malformed or unsupported ZIP64 records, and confirms that every listed entry can be read. This matters because ZIPFoundation 0.9.21 silently stops at the first encrypted entry.
2. **Extract into a hidden temporary folder** inside the destination, named `.Extractly-<UUID>.partial`, using [ZIPFoundation](https://github.com/weichsel/ZIPFoundation). The folder is locked while the extraction runs.
3. **Copy quarantine information** from the ZIP to the extracted items (best effort; it never fails an extraction or removes existing protection).
4. **Rename** the finished folder to its final name. Because this is a rename on the same disk, it is instant.

If anything fails or you press **Cancel**, the temporary folder is deleted and the deletion is verified.

**Abandoned temporary folders** (for example after a crash) are only removed when *all* of these are true: the name is exactly `.Extractly-<UUID>.partial`, it is a real folder (not a link), it is on a local drive, it is more than a minute old, no extraction is using it, and its lock can be taken. Anything uncertain is left alone.

**Sandboxing.** Extractly runs in the **App Sandbox** and only has access to files you choose (`com.apple.security.files.user-selected.read-write`). It has no network access entitlement and makes no network requests.

---

## Requirements

- **macOS 26.2 or later** (the project's deployment target).
- Apple silicon or Intel Mac (as listed in the v1.0.0 release notes).
- To build from source: **Xcode 26.2 or later** (the macOS 26.2 SDK).

---

## Installation

### Option 1 — Download the release

1. Download **`Extractly-macOS-v1.0.0.zip`** from the [v1.0.0 release](https://github.com/guruparan27-deque/Extractly/releases/tag/v1.0.0).
2. Extract it and move **`Extractly.app`** to your **Applications** folder.
3. Open Extractly. Its icon appears in the menu bar.

> **Note:** The release build is **not notarized** by Apple, so macOS will warn the first time you open it. If macOS blocks it, open **System Settings → Privacy & Security** and choose **Open Anyway** for Extractly. Only do this for a copy downloaded from the official release page above.

### Option 2 — Build from source

See [Building from source](#building-from-source).

### If “Extract To…” doesn't appear in Finder

- Make sure Extractly has been opened at least once.
- macOS may place the item under **Quick Actions** or **Services** in the right-click menu, depending on how many services you have installed.
- Check **System Settings → Keyboard → Keyboard Shortcuts → Services → Files and Folders** and make sure **Extractly: Extract To…** is enabled.
- Refresh the list of services:

  ```bash
  /System/Library/CoreServices/pbs -update
  ```

---

## Usage

1. **Find a ZIP file** in Finder.
2. **Right-click** (or Control-click) it.
3. Choose **Extractly: Extract To…**
4. In the folder picker, **choose a destination** — any folder or drive — and click **Extract Here**. You can create a folder with **New Folder**.
5. Watch the progress window. Click **Cancel** at any time; no partial files are left behind.
6. When it finishes, the progress window shows the result, and — depending on your settings — the new folder is shown in Finder and a notification is posted.

The output is a new folder named after the ZIP (for example `Photos.zip` → `Photos`, or `Photos 2` if `Photos` already exists).

**Menu bar.** Click the Extractly icon to see whether it is *Ready* or extracting, open **Settings…**, or **Quit Extractly**.

**Settings**

| Setting | Default | What it does |
| --- | --- | --- |
| Launch at login | On (installed copies) | Starts Extractly when you log in |
| Show extracted folder in Finder | On | Reveals the new folder after a successful extraction |
| Show notifications | On | Posts a notification when an extraction succeeds or fails (macOS asks for permission once) |

---

## Launch at Login

Extractly uses Apple's **ServiceManagement** framework (`SMAppService.mainApp`). macOS itself starts Extractly at login; there is no helper app or background agent.

- **Default:** the first time a copy of Extractly runs from `/Applications` or `~/Applications`, it turns Launch at Login on **once**. Builds run from elsewhere (for example from Xcode) are skipped.
- **Your choice wins:** after that, Extractly never changes the setting itself. If you turn it off — in Extractly or in System Settings — it stays off.
- **Turning it on or off:** use the **Launch at login** switch in Extractly's **Settings**. Extractly also appears in **System Settings → General → Login Items & Extensions**, where you can manage it.
- **Approval:** if macOS requires your approval, Settings shows a note and an **Open Login Items…** button that takes you to the right place in System Settings.

The switch always reflects macOS's actual status, re-read when the Settings window opens or Extractly becomes active (no background polling).

---

## Building from source

### Prerequisites

- macOS 26.2 or later
- Xcode 26.2 or later
- An internet connection for the first build (Swift Package Manager downloads ZIPFoundation)

### Steps

```bash
# 1. Clone the repository
git clone https://github.com/guruparan27-deque/Extractly.git
cd Extractly

# 2. Resolve the Swift package (ZIPFoundation 0.9.21, pinned in Package.resolved)
xcodebuild -resolvePackageDependencies -project Extractly.xcodeproj -scheme Extractly

# 3. Open the project in Xcode
open Extractly.xcodeproj
```

In Xcode, select the **Extractly** scheme and press **⌘R** to build and run. The app appears in the menu bar (there is no Dock icon or main window).

Signing is set to **Automatic** with no development team, so Xcode signs local builds to run on your own Mac. To distribute a build to others, sign it with your own Developer ID and notarize it.

### Command-line Release build

```bash
xcodebuild -project Extractly.xcodeproj -scheme Extractly -configuration Release \
  -destination 'generic/platform=macOS' build
```

With `generic/platform=macOS` the result is a universal app (Apple silicon and Intel). Without a `-destination`, `xcodebuild` builds only for your Mac's architecture. The built app is placed in Xcode's DerivedData folder.

### Tips when running from Xcode

- Finder sends **Extract To…** to whichever copy of Extractly registered the service first. If the menu item does nothing, make sure only **one** copy of Extractly is running (check Activity Monitor), then run `pbs -update` as shown above.
- Launch at Login is intentionally not enabled automatically for builds run from Xcode.

---

## Testing

The unit tests use the Swift Testing framework and run inside the sandboxed app, with small fixture archives in `ExtractlyTests/Fixtures/`.

```bash
xcodebuild test -project Extractly.xcodeproj -scheme Extractly \
  -destination 'platform=macOS' -only-testing:ExtractlyTests
```

| Test suite | What it covers |
| --- | --- |
| `EncryptedZipTests` | Password-protected (including AES) archives, malformed archives, and ZIP64 layouts |
| `QuarantineTests` | Copying quarantine information, folders, app bundles, links |
| `LaunchAtLoginTests` | Login-item states, first-launch default, respecting user choices |
| `TerminationCoordinatorTests` | Quit, logout, restart and shutdown during extraction; cleanup-failure handling |

At the v1.0.0 commit, the suite ran **63 test cases (54 test functions) with 0 failures**. The test runs briefly show a small Extractly window.

The `ExtractlyUITests` target contains only Xcode's template UI tests.

---

## Project architecture

```
Extractly/
├── ExtractlyApp.swift              App entry point: menu-bar item, Settings window, Quit command, app delegate
├── ServiceProvider.swift           Finder Services handler, folder picker, starts and reports extractions
├── ExtractionService.swift         Extraction engine: temporary folder, rename, cleanup, user-facing errors
├── ZipPreflight.swift              Read-only check of the ZIP's table of contents before extraction
├── QuarantineMetadata.swift        Copies the ZIP's quarantine information to extracted items
├── TerminationCoordinator.swift    Safe quitting / logout / restart / shutdown during an extraction
├── ExtractionProgressWindow.swift  Floating progress and result window (SwiftUI in an AppKit panel)
├── ExtractionStatus.swift          Shared, observable extraction state
├── MenuBarView.swift               Menu-bar popover
├── SettingsView.swift              Settings window and stored preferences
├── LaunchAtLogin.swift             Launch at Login via SMAppService
├── Notifications.swift             Optional completion notifications
├── Brand.swift                     Icon and shared layout constants
├── Info.plist                      NSServices declaration, menu-bar-only (LSUIElement)
└── Assets.xcassets                 App icon and accent colour
ExtractlyTests/                     Unit tests and ZIP fixtures
ExtractlyUITests/                   Xcode template UI tests and README screenshots
```

---

## Technology stack

| Technology | Used for |
| --- | --- |
| **Swift** | The entire application (Swift 5 language mode) |
| **SwiftUI** | App structure (`MenuBarExtra`, `Settings`), the popover, Settings and progress views |
| **AppKit** | Finder Services, the folder picker, the floating progress panel, alerts, quit handling |
| **[ZIPFoundation](https://github.com/weichsel/ZIPFoundation) 0.9.21** | Reading and extracting ZIP archives — the only third-party dependency |
| **ServiceManagement** | Launch at Login (`SMAppService`) |
| **UserNotifications** | Optional completion notifications |
| **Unified logging (`os`)** | Diagnostics, with file names and paths kept private |
| **Swift Package Manager** | Dependency management (through Xcode) |

---

## Project status

**Extractly v1.0.0 is released and functional.** All features described above are implemented in the current code.

**Known limitations**
- Password-protected ZIPs are detected but **not supported** (nothing is extracted).
- Split (multi-part) ZIPs are not supported.
- Some ZIP64 layouts are not supported.
- One extraction at a time; if several ZIPs are selected, only the first is extracted.
- Requires macOS 26.2 or later.
- The release build is not notarized.

**Possible future ideas** (not currently planned or implemented): support for password-protected archives, extracting several ZIPs at once, Developer ID signing and notarization.

---

## Development

- Open `Extractly.xcodeproj` in Xcode 26.2 or later; dependencies are resolved automatically.
- The app is sandboxed; it can only read and write files the user selects, so test with the Finder workflow or the unit tests rather than hard-coded paths.
- To follow what the app is doing:

  ```bash
  /usr/bin/log show --last 10m --predicate 'subsystem == "com.extractly.Extractly"' --style compact
  ```

  File names and paths are logged as private, so they are hidden unless the app is running under a debugger.

- Contributions are welcome: open an [issue](https://github.com/guruparan27-deque/Extractly/issues) or a pull request, and please run the unit tests first.

---

## Acknowledgements

- **[ZIPFoundation](https://github.com/weichsel/ZIPFoundation)** by Thomas Zoechling — the ZIP library behind Extractly (MIT License).
- **SF Symbols** by Apple — the `archivebox` symbol used for the menu-bar icon.

---

## License

Extractly is released under the **MIT License**. See [LICENSE](LICENSE).

Copyright © 2026 Extractly Contributors.

---

## Links

- **Repository:** https://github.com/guruparan27-deque/Extractly
- **Releases:** https://github.com/guruparan27-deque/Extractly/releases
- **Issues:** https://github.com/guruparan27-deque/Extractly/issues
- **Silicon Valley Buildathon / Devpost:** [TODO: add the submission link]
- **Contact:** [TODO: add a maintainer contact]
