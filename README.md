# DemoRig

<p align="center">
  <img src="assets/demorig-social-poster.png" alt="DemoRig v2.0 — 120Hz native macOS screencasting & presentation suite with ink annotations, infinite whiteboard, multi-camera PiP, HiDPI virtual display, keystroke HUD, and 2K Retina recording" width="100%" />
</p>

An all-in-one, ultra-snappy, zero-idle-CPU native screencasting and presentation suite for **macOS 27**.

Built with **Swift 6**, **AppKit + Core Animation (`CALayer`)** for locked 120Hz ProMotion responsiveness with 0% idle CPU, and **SwiftUI Liquid Glass** for the opt-in floating toolbar and sidebar Settings window. Zero third-party dependencies; core screen drawing requires zero privacy permissions (optional Keystrokes, Camera, Microphone, and Screen Recording features request only the exact macOS permissions they need).

## Capabilities

- **120Hz Live Screen Annotation** — Smooth freehand **Pen** (`P`) with O(1) incremental quadratic midpoint curves, 7 high-contrast colors, and 3 stroke widths (Fine / Medium / Bold); subtle 4-tier vector-glow **Sharpie** (`S`) with Persistent or Auto-Fade GPU mode; **Flood Fill** (`F`); bounding-box-culled object **Eraser** (`E`); **Select & Move** (`⇧S`); and color-matched tool cursors.
- **Infinite Whiteboard & Blackboard** — Instantly switch (`W`) between **Transparent** overlay, **Whiteboard (Light)**, **Blackboard (Dark)**, or **System**-matched theme with Dot, Grid & Ruled patterns (`B`), customizable Light/Dark palettes, scene capture (`⇧X`), automatic `.wb` backups in `~/Movies/DemoRig/whiteboards`, and crisp resolution-independent **Vector PDF** export.
- **Zero-Blur Focus Spotlight** — Continuous cursor-following, borderless circular spotlight (`⇧F`) that dims everything outside using a 5-layer GPU cutout with zero per-frame rasterization. Resize live via scroll wheel or `[` `]`; hold `Fn` or press `Tab` for pass-through.
- **Multi-Camera PiP Overlays** — Explicitly select one or more webcams or iPhone (Continuity Camera) feeds with tabbed per-camera configuration, Z-index layering (lowest index on top), custom shapes/corners, optional formatted captions (bold, italic, underline, font size), hover-fade, `⌥`-double-click fullscreen, and `⇧⌥`-click macOS PiP edge tucking.
- **2K Retina Screen & Audio Recording** — Native hardware-encoded `.mp4` / `.mov` capture (`⌘⇧R`) supporting **HEVC (H.265 Main10)** and **H.264** at **30 / 60 fps**, system + microphone audio with optional **Voice Isolation**, and fading recording-excluded start/stop status pills. Saved to `~/Movies/DemoRig/screen recordings`.
- **2× Retina HiDPI Virtual Display & Window Tiling** — On-demand 16:9 virtual display (`720p`, `900p`, `1080p`, `1440p` HiDPI presets up to 5K backing) with optional mirroring, automatic Menu Bar & Dock hiding tied to virtual screen activation (with crash-safe restoration), and `1/3 · 2/5 · 1/2 · 3/5` split-window tiling shortcuts on either side.
- **Keystroke HUD & Everyday Utilities** — Independently toggleable (`⌘⇧K`) KeyCastr-style Liquid Glass keystroke pills & stacks that automatically pause in password/Secure Input fields (`IsSecureEventInputEnabled()`), plus a **Utilities** tab/menu featuring **Keyboard Cleaning Mode** to temporarily ignore keystrokes while wiping your keyboard.
- **Menu-Bar First & Zero Dock Clutter** — Lives unobtrusively in the macOS menu bar (`LSUIElement`), keeping the Dock icon hidden until the Settings window is opened. The floating Liquid Glass toolbar stays hidden on activation until toggled via the menu bar or `T`.
- **Per-Display Controls** — Exclude any monitor completely or lock a Sidecar iPad / tablet display to Apple Pencil / stylus-only input.
- **Centralized Permissions & Built-In Auto-Updater** — Track and reset all four optional macOS TCC permissions (`Accessibility`, `ScreenCapture`, `Camera`, `Microphone`) in **Settings → Permissions** with a guided always-on-top wizard, and install new releases directly via the built-in GitHub Releases updater with incremental 64 KiB `CryptoKit` SHA-256 verification against `SHA256SUMS.txt`.

## Keyboard Shortcuts

All shortcuts are customizable in **Settings → Shortcuts**.

| Action | Default Shortcut |
| :--- | :--- |
| Activate / Deactivate DemoRig Tools (Global) | `⌃⌥⌘A` |
| Toggle Annotation Overlay (Global) | `⌘⇧A` |
| Show Keystrokes HUD (Global) | `⌘⇧K` |
| Show / Hide Camera Overlay (Global) | `⌘⇧V` |
| Cycle Camera Corner (Global) | `⌥⌘C` |
| Start / Stop Recording (Global) | `⌘⇧R` |
| Pen Tool | `P` |
| Sharpie Tool | `S` |
| Flood Fill Tool | `F` |
| Eraser Tool (Pen & Sharpie) | `E` |
| Selection Tool | `⇧S` |
| Toggle Focus Spotlight | `⇧F` |
| Select Pen Color (1–7) / Sharpie Color (1–4) | `1` – `7` |
| Increase / Decrease Pen Width | `+` / `-` |
| Resize Focus Circle | Scroll or `[` / `]` |
| Toggle Whiteboard / Blackboard | `W` |
| Cycle Board Background Pattern | `B` |
| Capture Whiteboard Scene | `⇧X` |
| Toggle Floating Toolbar | `T` |
| Clear Canvas | `C` or `⌫` (Delete) |
| Undo / Redo | `⌘Z` / `⌘⇧Z` |
| Pass-Through Mode | `Tab` (or hold `Fn`) |
| Fullscreen / Tuck Camera Overlay | `⌥`-double-click / `⇧⌥`-click |
| Settings… | `⌘,` |
| Quit DemoRig | `⌘Q` |
| Hide Overlay | `Esc` |

## Requirements

- **macOS 27.0+** (Apple Silicon `arm64`)
- **Xcode 27+** (Swift 6)

## Installing from GitHub Releases

### Quick Install (Terminal)

Run one of the commands below in **Terminal** to download the latest release, verify its SHA-256 checksum, install **DemoRig.app** into `/Applications`, automatically quit and remove any legacy `ScreenScribble.app` (`≤ v2.0.2`) and its stale `com.screenscribble.app` permissions, clear macOS quarantine attributes so Gatekeeper allows first launch, and open the app (see [scripts/install.sh](scripts/install.sh)):

Using `curl` (built into macOS):

```bash
curl -fsSL https://raw.githubusercontent.com/pyjamacafe/DemoRig/main/scripts/install.sh | bash
```

Or using `wget`:

```bash
wget -qO- https://raw.githubusercontent.com/pyjamacafe/DemoRig/main/scripts/install.sh | bash
```

Or install directly inline with `curl` + `ditto` (clears Gatekeeper quarantine, fixes executable permissions, and resets stale ad-hoc TCC entries):

```bash
(
  set -euo pipefail
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  URL="$(curl -fsSL https://api.github.com/repos/pyjamacafe/DemoRig/releases/latest \
    | grep -Eio 'https://github\.com/pyjamacafe/DemoRig/releases/download/[^"]*-macos[^"]*\.zip' | head -n 1)"
  test -n "$URL"
  curl -fL "$URL" -o "$TMP/app.zip"
  ditto -xk "$TMP/app.zip" "$TMP"
  pkill -TERM -x ScreenScribble 2>/dev/null || true
  rm -rf "/Applications/DemoRig.app" "/Applications/ScreenScribble.app"
  mv "$TMP/DemoRig.app" "/Applications/DemoRig.app" 2>/dev/null || ditto "$TMP/DemoRig.app" "/Applications/DemoRig.app"
  xattr -dr com.apple.quarantine "/Applications/DemoRig.app"
  chmod -R a+rX "/Applications/DemoRig.app"
  for svc in Accessibility ScreenCapture Camera Microphone; do
    tccutil reset "$svc" com.demorig.app 2>/dev/null || true
    tccutil reset "$svc" com.screenscribble.app 2>/dev/null || true
  done
  echo "Installed DemoRig to /Applications/DemoRig.app"
)
```

> **Upgrading from ScreenScribble (`≤ v2.0.2`)?** Run the Quick Install command above **once**. Because the app's bundle ID changed from `com.screenscribble.app` to `com.demorig.app`, older `ScreenScribble.app` builds fail-closed instead of overwriting themselves with `DemoRig.app`. Once `DemoRig.app` (`v2.0.3+`) is installed, all future updates work directly from the menu bar or **Settings → About** via the built-in updater.

### Manual Install

1. Download the latest `.dmg` (or `.zip`) from [Releases](https://github.com/pyjamacafe/DemoRig/releases).
2. Drag **DemoRig.app** into `/Applications`.
3. Because prebuilt releases are ad-hoc signed (not Apple-notarized), clear the macOS quarantine attribute so Gatekeeper doesn't block first launch:

```bash
xattr -dr com.apple.quarantine "/Applications/DemoRig.app"
```

4. Launch **DemoRig** from `/Applications` (or run `open /Applications/DemoRig.app`).

### Privacy Permissions (Optional)

Core screen annotations require **zero** privacy permissions. Optional features use four targeted macOS permissions, all tracked and resettable in **Settings → Permissions**:

- **Accessibility** — Required only for **Show Keystrokes** (`⌘⇧K`) and **Keyboard Cleaning Mode**.
- **Screen Recording (`ScreenCapture`)** — Required only for built-in **Screen Recording**.
- **Camera** — Required only for picture-in-picture camera overlays.
- **Microphone** — Required only when recording microphone audio.

Because prebuilt releases are ad-hoc signed (`CODE_SIGN_IDENTITY = "-"`), each build produces a new code-directory hash (CDHash). After an update, DemoRig automatically resets only those four services (never `tccutil reset All`) and guides you through re-granting them one by one. If you need to reset them manually in **Terminal**:

```bash
for svc in Accessibility ScreenCapture Camera Microphone; do tccutil reset "$svc" com.demorig.app || true; done
```

## Building & Running

Open `DemoRig.xcodeproj` in Xcode and press `⌘R`, or build and test from the command line:

```bash
# Run unit tests
xcodebuild -project DemoRig.xcodeproj -scheme DemoRig -destination 'platform=macOS,arch=arm64' test

# Build Release app
xcodebuild -project DemoRig.xcodeproj -scheme DemoRig -configuration Release -destination 'platform=macOS,arch=arm64' build
```

## Releases (GitHub Actions on macOS 27)

DemoRig includes automated **macOS 27 (`xcode-27`)** CI and Release workflows:

- **CI (`.github/workflows/ci.yml`):** Runs unit tests and verifies Release builds on every push and pull request.
- **Release (`.github/workflows/release.yml`):** Automatically runs tests, builds the macOS 27 `arm64` `.app`, packages `.dmg`, `.zip`, and SHA-256 checksums, tags `v<version>`, and publishes a GitHub Release whenever the version is bumped on `main` (or when a `v*.*.*` tag is pushed).

To publish a new release:

```bash
./scripts/bump-version.sh 2.1.0
git add VERSION DemoRig.xcodeproj/project.pbxproj
git commit -m "Bump version to v2.1.0"
git push github main
```

Pre-release SemVer versions (such as `2.1.0-beta.1`) are automatically marked as pre-releases on GitHub.

## Architecture Highlights

- **Zero-Rasterization Focus Spotlight (`FocusSpotlightLayer`):** Surrounds a single pre-rendered `2R × 2R` borderless feathered cutout tile with 4 solid `CALayer` strips; cursor movement only updates 5 GPU layer frames.
- **Shared 4-Tier Vector Sharpie (`SharpieTierSpec` + `SharpieStrokeLayer`):** Committed strokes, live 120Hz chunked drawing, and exported vector PDFs all share one exact tier table with zero Gaussian blur overhead.
- **Zero-Permission Global Hotkeys (`HotkeyManager`):** Uses Carbon `RegisterEventHotKey` so global shortcuts work system-wide with 0% idle CPU and no Accessibility prompt.
- **Isolated Diagnostics & Backups:** Diagnostic logs write to `~/DemoRig-diagnostics.log` (when Debug Mode is enabled), whiteboards auto-save to `~/Movies/DemoRig/whiteboards`, and recordings save to `~/Movies/DemoRig/screen recordings`.

## License

MIT License — see [LICENSE](LICENSE) for details.
