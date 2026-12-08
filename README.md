# ScreenScribble

A minimal, ultra-snappy, low-CPU native screen annotation app for **macOS 27**.

Built with **Swift 6**, **AppKit + Core Animation (`CALayer`)** for locked 120Hz ProMotion responsiveness with 0% idle CPU, and **SwiftUI Liquid Glass** for the opt-in floating toolbar and top-tabbed Settings window. Zero third-party dependencies; core screen drawing requires zero privacy permissions (optional Keystrokes, Camera, Microphone, and Screen Recording features request only the exact macOS permissions they need).

## Features

- **Pen** (`1` / `P`) — Smooth freehand ink with O(1) incremental quadratic midpoint curves, 7 high-contrast colors, and 3 stroke widths (Fine / Medium / Bold).
- **Sharpie** (`2` / `S`) — Smooth glowing marker strokes using the same quadratic curve engine as Pen, layered with soft shadow glow and a hot bright core. Switchable between **Persistent** (stays on screen and selectively erasable) and **Auto-Fade Timeout** (pure GPU fade).
- **Eraser** (`3` / `E`) — Fast bounding-box-culled object eraser that selectively removes Pen and Sharpie strokes on contact.
- **Focus Spotlight** (`4` / `F`) — Continuous cursor-following, borderless soft circular highlight that dims everything outside, powered by a 5-layer GPU cutout with zero per-frame rasterization. Adjustable in Settings (`40–500 pt`) or live via scroll wheel / `[` `]`.
- **Board Mode** (`5` / `W`) — Instantly switch between **Transparent** screen overlay, **Whiteboard (Light)**, and **Blackboard (Dark)** backdrops.
- **Clear & Undo/Redo** (`C`, `⌘Z` / `⌘⇧Z`) — Instant one-click wipe with Undo support.
- **Menu Bar First & Opt-In Toolbar** — Lives unobtrusively in the macOS menu bar (`LSUIElement`), dynamically updating its menu bar icon to match the active tool (and reverting to `scribble` when hidden). The floating Liquid Glass toolbar stays hidden on activation until toggled via the menu bar or `T`, with crisp hover feedback on every tool.
- **Per-Display Scribble Selection** — All displays are enabled by default; uncheck any display in the Menu Bar (`Displays`) or **Settings → General** to completely exclude it so excluded monitors behave 100% normally with no overlay.
- **Show Keystrokes (KeyCastr-Style HUD)** — Independently toggleable (`⌘⇧K` or Menu Bar) Liquid Glass keystroke overlay displaying all keystrokes while automatically suppressing password/Secure Input fields (`IsSecureEventInputEnabled()`). Configurable in **Settings → Keystrokes** (Single Pill vs. Stack, Vertical vs. Horizontal, 1–10 retained keystrokes, 0.5–5.0s duration, screen position).
- **Retained Drawings by Default** — Hiding the overlay (`Esc` or global hotkey `⌘⇧A`) preserves your strokes until cleared, with an optional **Auto-Clear on Hide** switch.
- **Built-In GitHub Releases Updater** — Checks GitHub Releases automatically on launch (or manually from the menu bar / Settings), streams downloads with incremental 64 KiB SHA-256 verification via `CryptoKit` against `SHA256SUMS.txt`, extracts with `ditto`, clears `com.apple.quarantine` and restores executable permissions, swaps the app bundle atomically (with cross-volume `ditto` fallback and admin-privilege elevation when needed), resets stale ad-hoc TCC entries as the logged-in user, and relaunches.

## Keyboard Shortcuts

| Action | Shortcut |
| :--- | :--- |
| Toggle Overlay (Global, customizable in Settings) | `⌘⇧A` |
| Show Keystrokes (Global, customizable in Settings) | `⌘⇧K` |
| Pen Tool | `P` (configurable) |
| Sharpie Tool | `S` (configurable) |
| Eraser Tool (Pen & Sharpie) | `E` (configurable) |
| Toggle Focus Spotlight | `F` (configurable) |
| Select Pen Color (1–7) / Sharpie Color (1–4) | `1` – `7` |
| Increase / Decrease Pen Width | `+` / `-` |
| Resize Focus Circle | Scroll or `[` / `]` |
| Toggle Whiteboard / Board Backdrop | `W` (configurable) |
| Toggle Floating Toolbar | `T` (configurable) |
| Clear Canvas | `C` (configurable) or `⌫` (Delete) |
| Undo / Redo | `⌘Z` / `⌘⇧Z` |
| Toggle Pass-Through Mode | `Tab` (configurable) |
| Hold `Fn` to Pass-Through / Draw (configurable in Menu Bar & Settings) | Hold `Fn` |
| Settings… | `⌘,` (configurable) |
| Quit | `⌘Q` (configurable) |
| Hide Overlay | `Esc` |

## Requirements

- **macOS 27.0+** (Apple Silicon or Intel)
- **Xcode 27+** (Swift 6)

## Installing from GitHub Releases

### Quick Install (Terminal)

Run one of the commands below in **Terminal** to download the latest release, verify its SHA-256 checksum, install **ScreenScribble.app** into `/Applications`, clear macOS quarantine attributes so Gatekeeper allows first launch, and open the app (see [scripts/install.sh](scripts/install.sh)):

Using `curl` (built into macOS):

```bash
curl -fsSL https://raw.githubusercontent.com/pyjamacafe/ScreenScribble/main/scripts/install.sh | bash
```

Or using `wget`:

```bash
wget -qO- https://raw.githubusercontent.com/pyjamacafe/ScreenScribble/main/scripts/install.sh | bash
```

Or install directly inline with `curl` + `ditto` (clears Gatekeeper quarantine, fixes executable permissions, and resets stale ad-hoc TCC entries):

```bash
(
  set -euo pipefail
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  URL="$(curl -fsSL https://api.github.com/repos/pyjamacafe/ScreenScribble/releases/latest \
    | grep -Eio 'https://github\.com/pyjamacafe/ScreenScribble/releases/download/[^"]*-macos[^"]*\.zip' | head -n 1)"
  test -n "$URL"
  curl -fL "$URL" -o "$TMP/app.zip"
  ditto -xk "$TMP/app.zip" "$TMP"
  rm -rf "/Applications/ScreenScribble.app"
  mv "$TMP/ScreenScribble.app" "/Applications/ScreenScribble.app" 2>/dev/null || ditto "$TMP/ScreenScribble.app" "/Applications/ScreenScribble.app"
  xattr -dr com.apple.quarantine "/Applications/ScreenScribble.app"
  chmod -R a+rX "/Applications/ScreenScribble.app"
  for svc in Accessibility ScreenCapture Camera Microphone; do tccutil reset "$svc" com.screenscribble.app || true; done
  echo "Installed ScreenScribble to /Applications/ScreenScribble.app"
)
```

> Future updates can be installed directly from the menu bar via the built-in updater.

### Manual Install

1. Download the latest `.dmg` (or `.zip`) from [Releases](https://github.com/pyjamacafe/ScreenScribble/releases).
2. Drag **ScreenScribble.app** into `/Applications`.
3. Because prebuilt releases are ad-hoc signed (not Apple-notarized), clear the macOS quarantine attribute so Gatekeeper doesn't block first launch:

```bash
xattr -dr com.apple.quarantine "/Applications/ScreenScribble.app"
```

4. Launch **ScreenScribble** from `/Applications` (or run `open /Applications/ScreenScribble.app`).

### Privacy Permissions (Optional)

Core screen annotations require **zero** privacy permissions. Optional features use four targeted macOS permissions, all tracked and resettable in **Settings → Permissions**:

- **Accessibility** — Required only for **Show Keystrokes** (`⌘⇧K`) across all apps.
- **Screen Recording (`ScreenCapture`)** — Required only for built-in **Screen Recording**.
- **Camera** — Required only for picture-in-picture camera overlays.
- **Microphone** — Required only when recording microphone audio.

Because prebuilt releases are ad-hoc signed (`CODE_SIGN_IDENTITY = "-"`), each build produces a new code-directory hash (CDHash). After an update, ScreenScribble automatically resets only those four services (never `tccutil reset All`) and guides you through re-granting them one by one. If you need to reset them manually in **Terminal**:

```bash
for svc in Accessibility ScreenCapture Camera Microphone; do tccutil reset "$svc" com.screenscribble.app || true; done
```

## Building & Running

Open `ScreenScribble.xcodeproj` in Xcode and press `⌘R`, or build and test from the command line:

```bash
# Run unit tests
xcodebuild -project ScreenScribble.xcodeproj -scheme ScreenScribble -destination 'platform=macOS' test

# Build Release app
xcodebuild -project ScreenScribble.xcodeproj -scheme ScreenScribble -configuration Release -destination 'platform=macOS' build
```

## Releases (GitHub Actions on macOS 27)

ScreenScribble includes automated **macOS 27 (`xcode-27`)** CI and Release workflows:

- **CI (`.github/workflows/ci.yml`):** Runs unit tests and verifies Release builds on every push and pull request.
- **Release (`.github/workflows/release.yml`):** Automatically runs tests, builds the macOS 27 `arm64` `.app`, packages `.dmg`, `.zip`, and SHA-256 checksums, tags `v<version>`, and publishes a GitHub Release whenever the version is bumped on `main` (or when a `v*.*.*` tag is pushed).

To publish a new release:

```bash
./scripts/bump-version.sh 1.1.0
git add VERSION ScreenScribble.xcodeproj/project.pbxproj
git commit -m "Bump version to v1.1.0"
git push origin main
```

Pre-release SemVer versions (such as `1.1.0-beta.1`) are automatically marked as pre-releases on GitHub.

## Architecture Highlights

- **Zero-Rasterization Focus Spotlight (`FocusSpotlightLayer`):** Surrounds a single pre-rendered `2R × 2R` borderless feathered cutout tile with 4 solid `CALayer` strips; cursor movement only updates 5 GPU layer frames.
- **Tight-Framed Immutable Pen & Sharpie Strokes (`StrokeModel` + `AnnotationCanvasView`):** Both Pen and Sharpie share the exact same O(1) incremental quadratic midpoint curve builder and live in tight-bounded `CAShapeLayer` hierarchies (with pure GPU fade when Sharpie is in Timeout mode).
- **Zero-Permission Global Hotkey (`HotkeyManager`):** Uses Carbon `RegisterEventHotKey` so `⌘⇧A` works system-wide with 0% idle CPU and no Accessibility prompt.

## License

MIT License — see [LICENSE](LICENSE) for details.
