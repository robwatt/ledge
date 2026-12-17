# Ledge

**Ledge** is a native macOS window-grouping utility inspired by [Stardock Groupy](https://www.stardock.com/products/groupy/). It lets you combine windows from any macOS applications—browsers, terminals, editors, Finder, Notes, and more—under a shared floating **Liquid Glass** tab shelf perched directly along the top edge of your grouped windows.

Because macOS isolates window ownership inside the WindowServer, Ledge uses a synchronized non-activating overlay architecture built with **Swift 6**, **AppKit**, **SwiftUI**, and the **macOS Accessibility API (`AXUIElement`)**—delivering a smooth, native tabbed-window workflow **without disabling System Integrity Protection (SIP)** and **without requiring Screen Recording permission**.

- **Repository:** [https://github.com/robwatt/ledge](https://github.com/robwatt/ledge)

---

## Screenshots

### Floating Liquid Glass Tab Shelf

Windows from different apps (Chrome, App Store, and Finder) grouped under a single floating Liquid Glass tab shelf:

<p align="center">
  <img src="docs/screenshots/grouped-tabs.png" alt="Ledge floating Liquid Glass tab shelf grouping Chrome, App Store, and Finder windows" width="542" />
</p>

### Menu Bar Popover & Settings

<table>
  <tr>
    <th align="center">Menu Bar Popover</th>
    <th align="center">Settings</th>
  </tr>
  <tr>
    <td align="center" valign="top">
      <img src="docs/screenshots/taskbar-ui.png" alt="Ledge menu bar popover showing active groups and open windows" width="340" />
    </td>
    <td align="center" valign="top">
      <img src="docs/screenshots/settings-ui.png" alt="Ledge Settings window with drag-to-group, tab shelf, shortcuts, excluded apps, and saved groups options" width="440" />
    </td>
  </tr>
</table>

---

## Features

- **Cross-App Window Grouping** — Group standard windows from the same app or completely different apps under a single floating tab bar.
- **Floating Liquid Glass Tab Shelf** — Uses macOS Liquid Glass styling (`GlassEffectContainer` & `.glassEffect`) in a borderless, non-activating `NSPanel` that stays z-ordered directly above its grouped window without stealing focus or floating over unrelated apps.
- **Drag-to-Group** — Drag any window's title bar onto another window's title bar (or existing Ledge tab shelf). By default, **Automatic Hover + Option Key** mode arms after a short hover dwell—or snaps immediately while holding `⌥ Option`.
- **Direct Shelf Window Dragging & Menu-Bar Clamping** — Drag the empty space on the tab shelf (or the `≡` grip button) to move the entire group directly. When a grouped window is moved or tiled flush against the macOS menu bar, Ledge automatically nudges it downward on settle so the tab shelf never obscures traffic lights or title bars.
- **Tab Management** — Click to switch tabs, drag horizontally to reorder, drag vertically off the shelf to detach into a standalone window, use `+` to add another open window, or use `⋯` to save or ungroup.
- **Synchronized Geometry & Minimize/Restore** — Moving, resizing, or minimizing the active tab synchronizes sibling windows smoothly while avoiding Accessibility feedback loops.
- **Global Keyboard Shortcuts** — Switch tabs, group the top two windows, detach, or ungroup from anywhere using Carbon hotkeys (no Input Monitoring permission required).
- **Per-App Exclusions** — Exclude apps you never want Ledge to track or group; excluding an app immediately detaches any of its currently grouped windows.
- **Saved Group Profiles** — Save any active tab group as a named workspace profile and relaunch + re-group its apps in one click from the menu bar or Settings.
- **Menu Bar App** — Runs unobtrusively from the macOS menu bar (`LSUIElement`) with no Dock icon clutter.

---

## Requirements

- **macOS 26 (Tahoe)** or later (required for native SwiftUI Liquid Glass APIs)
- **Xcode 26** or later (Swift 6)
- **Window Control Permission** (`System Settings → Privacy & Security → System & App Protection Override` on macOS 27.3+, or `Accessibility` on earlier macOS versions)
  - *Screen Recording permission is **not** required.*
  - *Disabling System Integrity Protection (SIP) is **not** required.*

---

## Download & Install

Prebuilt releases are published on the [GitHub Releases](https://github.com/robwatt/ledge/releases/latest) page:

1. Download the latest `Ledge-<version>.dmg` (or `Ledge-<version>.zip`) from [Releases](https://github.com/robwatt/ledge/releases/latest).
2. Open the `.dmg` and drag **Ledge.app** into your **Applications** folder.
3. Launch **Ledge** from Applications and grant window control permission:
   - **macOS 27.3+:** Click **Open System Settings** in the Ledge menu bar popover to open **System Settings → Privacy & Security → System & App Protection Override**, click **`+`**, select **Ledge** (under *Recently Requested* or *Applications*), and choose **Override System Protections** (or **Choose Apps** to allow specific apps only).
   - **macOS 26 – 27.2:** Click **Grant Permission** and enable **Ledge** in **System Settings → Privacy & Security → Accessibility** (or **Device Control and Data Access**).

> **Upgrading Ad-Hoc Signed Releases on macOS 27.3+:** Because releases are ad-hoc signed, replacing `Ledge.app` with a newer version changes its code signature hash and resets TCC trust. If Ledge asks for permission again after an update, select the older **Ledge** entry in **System Settings → Privacy & Security → System & App Protection Override**, click **`−`** to remove it, then click **`+`** to re-add the new version.

> **First-Launch Gatekeeper Note:** Releases are currently ad-hoc signed rather than Apple-notarized. If macOS warns that Ledge cannot be verified on first launch, either open **System Settings → Privacy & Security** and click **Open Anyway**, or run:
> ```bash
> xattr -dr com.apple.quarantine /Applications/Ledge.app
> ```

---

## Building from Source

### 1. Clone the Repository

```bash
git clone https://github.com/robwatt/ledge.git
cd ledge
```

### 2. Open in Xcode

```bash
open Ledge.xcodeproj
```

### 3. Configure Signing & Build

1. Select the **Ledge** project in the Xcode Navigator and choose the **Ledge** target.
2. Under **Signing & Capabilities**, select your Apple Development **Team** (and adjust the Bundle Identifier if desired; default is `com.raw.Ledge`).
3. Ensure the **Ledge** scheme is selected with **My Mac** as the run destination.
4. Press `⌘R` to build and run.

> **Note:** App Sandbox is intentionally disabled (`ENABLE_APP_SANDBOX = NO`) because macOS sandboxing prevents cross-application `AXUIElement` control.

### 4. Grant Accessibility Permission

On first launch, Ledge appears in the macOS menu bar (look for the tabbed-window icon).

1. Click the **Ledge** icon in the menu bar.
2. Click **Grant Permission** (or **Setup Guide** → **Open System Settings**).
3. In **System Settings → Privacy & Security → Accessibility**, toggle **Ledge** on.
4. Ledge detects the permission automatically and immediately populates the **Open Windows** list.

> **Development Tip:** When rebuilding frequently from Xcode, macOS may occasionally treat a freshly signed debug binary as untrusted even though Ledge still appears checked in Accessibility. If open windows stop updating after a rebuild, toggle **Ledge** off and back on in **System Settings → Privacy & Security → Accessibility**.

### 5. Running Unit Tests

1. In Xcode, switch the active scheme to **LedgeTests** (or press `⌘U` with the `LedgeTests` scheme selected).
2. Build the `Ledge` scheme first if you have made code changes, since `LedgeTests` uses `Ledge.app` as its test host.

### 6. Packaging a Release

To build an ad-hoc signed Release bundle and package it into `.dmg`, `.zip`, and `.sha256` assets under `dist/`:

```bash
./scripts/package-release.sh          # uses MARKETING_VERSION from Ledge.xcodeproj (e.g. 1.0.0)
# or specify a version explicitly:
./scripts/package-release.sh 1.0.0
```

Then tag the release and upload the generated files in `dist/` to [GitHub Releases](https://github.com/robwatt/ledge/releases/new) (or via the GitHub CLI):

```bash
git tag -a v1.0.0 -m "Ledge v1.0.0"
git push origin v1.0.0
gh release create v1.0.0 dist/Ledge-1.0.0.dmg dist/Ledge-1.0.0.zip dist/Ledge-1.0.0.sha256 \
  --title "Ledge v1.0.0" \
  --generate-notes
```

---

## How to Use Ledge

### Grouping Windows

You can group windows in three ways:

1. **Drag-to-Group (Default)**
   - Drag any window by its title bar over another window's title bar (or over an existing Ledge tab shelf).
   - Hover briefly (~0.35s) until the Liquid Glass drop-zone preview banner appears—or hold **`⌥ Option`** while dragging to arm it immediately—then release to group.
2. **Menu Bar Popover**
   - Click the **Ledge** menu bar icon.
   - Click **Group Top 2** to immediately group the two frontmost windows, or check any two or more windows in **Open Windows** and click **Group Selected**.
3. **Keyboard Shortcut**
   - Press **`⌃⌥G`** to group the two frontmost ungrouped windows.

### Using the Floating Tab Shelf

| Action | How |
| :--- | :--- |
| **Switch active tab** | Click any tab chip on the shelf, or press `⌃⌥→` / `⌃⌥←` |
| **Reorder tabs** | Drag a tab chip left or right along the shelf |
| **Detach a tab (tear off)** | Drag a tab chip vertically off the shelf until **Release to Detach** appears, or click its detach icon |
| **Move the entire group** | Drag the empty space to the right of the tabs, drag the `≡` grip button, or drag the active window's native title bar |
| **Add another window** | Click **`+`** on the right side of the shelf and pick an open window |
| **Save group as profile** | Click **`⋯`** → **Save Group as Profile** (or click the bookmark icon in the menu bar popover) |
| **Close a tab's window** | Click the **`×`** button on a hovered/active tab chip |
| **Ungroup all windows** | Click **`⋯`** → **Ungroup All Windows**, or press `⌃⌥U` |

### Default Global Keyboard Shortcuts

Global shortcuts can be enabled or disabled in **Settings → Shortcuts**.

| Shortcut | Action |
| :--- | :--- |
| `⌃⌥→` | Next Tab in Group |
| `⌃⌥←` | Previous Tab in Group |
| `⌃⌥G` | Group Frontmost Windows |
| `⌃⌥D` | Detach Active Tab |
| `⌃⌥U` | Ungroup Active Group |

### Settings

Open **Settings…** from the Ledge menu bar popover (`⌘,` when focused):

- **General** — Configure Drag-to-Group mode (*Automatic Hover + Option Key*, *Hold Option Key Only*, or *Disabled*), hover dwell delay, tab shelf height, and synchronized group minimize/restore.
- **Shortcuts** — Toggle global keyboard shortcuts and view all bindings.
- **Excluded Apps** — Exclude running apps or add custom bundle identifiers so Ledge ignores them.
- **Saved Groups** — Launch or delete saved workspace group profiles.

---

## Project Architecture

```text
Ledge/
├── App/
│   ├── AppCoordinator.swift          # Central orchestrator connecting permissions, catalog, events, drag, hotkeys & profiles
│   ├── LedgeSettings.swift           # UserDefaults-backed preferences, exclusions & JSON-persisted profiles
│   └── PermissionsManager.swift      # AXIsProcessTrusted checks, prompts & async polling
├── Accessibility/
│   ├── AXWindow.swift                # Typed AXUIElement wrapper, CGWindowID bridge & multi-monitor frame setter
│   ├── AXObserverManager.swift       # Per-PID AXObserver + NSWorkspace events bridged into AsyncStream
│   ├── CoordinateConverter.swift     # Pure multi-monitor AX (top-left) ↔ AppKit (bottom-left) math & menu-bar clamping
│   ├── DragMonitor.swift             # Global/local NSEvent mouse & modifier monitor -> AsyncStream
│   ├── HotKeyManager.swift           # Carbon RegisterEventHotKey manager -> AsyncStream
│   └── WindowCatalog.swift           # Standard window discovery + WindowServer z-order correlation
├── Grouping/
│   ├── TabGroup.swift                # Observable group & tab models
│   ├── GroupCoordinator.swift        # Group lifecycle, deferred sync, directional minimize sync & shelf drag
│   ├── DragToGroupEngine.swift       # Pure move-vs-resize classifier & dwell/Option drop-zone state machine
│   ├── GeometrySyncGuard.swift       # Time-bounded suppression against echoing AX notifications
│   └── SavedGroupProfile.swift       # Serializable workspace group profile model
├── Overlay/
│   ├── TabBarPanel.swift             # Borderless, non-activating NSPanel (normal level, relative z-ordering)
│   ├── TabBarPanelController.swift   # Manages panel lifecycle & relative WindowServer ordering
│   ├── TabBarView.swift              # Liquid Glass tab shelf UI, drag-reorder, tear-off & group drag handle
│   └── DropZoneOverlayPanel.swift    # Click-through Liquid Glass Drag-to-Group preview banner
├── UI/
│   ├── MenuBarView.swift             # Menu bar popover: active groups, saved profiles & open windows
│   ├── OnboardingView.swift          # Accessibility setup guide
│   └── SettingsView.swift            # 4-tab Settings window (General, Shortcuts, Excluded Apps, Saved Groups)
└── LedgeApp.swift                    # App entry point, LedgeAppDelegate & SwiftUI scenes
```

---

## Known Limitations

- **Native Full-Screen Spaces:** macOS isolates native full-screen windows into dedicated Spaces; if a grouped window enters native full-screen, Ledge automatically detaches it from its group.
- **Non-Standard & Protected Windows:** System sheets, popovers, panels, and apps with restricted Accessibility trees are intentionally filtered out.
- **Overlay Model:** Because macOS does not allow injecting views into another process's native title bar under SIP, Ledge floats its tab shelf directly above the window edge and synchronizes geometry via `AXUIElement`.
