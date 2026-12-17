# Tailgate

**Use apps on another Mac as if they were running on yours, one window at a time, over [Tailscale](https://tailscale.com).**

Tailgate streams individual windows from a host Mac (for example a headless Mac mini) to your laptop with low latency. Each remote window becomes a real, resizable macOS window you can click, type and scroll in. You can also launch apps on the host, or view and control its whole screen. There is an iPhone and iPad app too.

- **Per-window sharing.** Every remote window is its own native window, with its own place in ⌘` and Mission Control.
- **Low latency.** Hardware HEVC encoding. Frames go straight over UDP and are shown the moment they decode; lost packets are sent again rather than a whole new frame.
- **Resize to fit.** Resize the window on your Mac and the real window on the host resizes to match. Apps re-lay themselves out instead of being scaled.
- **Headless-friendly.** Shared windows move to an invisible virtual display on the host, so they render without a monitor and never get covered.
- **In your Dock.** Each remote app you open gets its own Dock icon (its real icon with a small Tailgate badge). Click it or ⌘-Tab to it to bring its windows forward. Right-click for **New Window**, and quit it to close those windows. Choose **Keep in Dock** to launch that app on the host with one click.
- **Launch apps.** Browse the host's Applications and open an app, or a new window of one, straight onto your Mac.
- **Whole screen.** View the host's full display, in a window or full screen as a Space of its own (rest the pointer on the top edge for a bar with Exit Full Screen). By default it follows your window size so text stays normal size, or you can pick a fixed resolution.
- **Keyboard, mouse, trackpad.** Includes ⌘-shortcuts, right-click and momentum scrolling. Your pointer takes the host's cursor shape.
- **iPhone and iPad.** The same windows, apps and screens from an iPhone or iPad: tap to click, drag to scroll, pinch to zoom, with an on-screen keyboard that has the Mac's modifier keys, or a hardware keyboard and trackpad.
- **Clipboard and sound.** Text and images sync both ways. Per-window app audio can be turned on.
- **Private by design.** Nothing leaves your tailnet. Only Macs signed in to your own Tailscale account can connect, and there are no accounts or servers.

## Requirements

- Two Macs on macOS 14 Sonoma or later, Apple silicon or Intel.
- Tailscale on both, signed in to the same account. The Mac App Store version, the standalone app and the open-source `tailscaled` all work.
- Optional: an iPhone or iPad on iOS 26 or later with the Tailscale app, signed in to the same account.
- On the host:
  - a logged-in user session (turn on automatic login for a headless Mac);
  - the **Screen Recording** and **Accessibility** permissions.

## Install

**[Download Tailgate.dmg](https://github.com/zmh/tailgate/releases/latest/download/Tailgate.dmg)** (always the newest release), open it, and drag Tailgate to Applications on **both** Macs. The app is signed and notarized. Older versions and checksums are on the [Releases](https://github.com/zmh/tailgate/releases) page.

### Set up the host

1. Open Tailgate. In the menu bar icon, turn on **Share This Mac's Windows**.
2. Grant **Screen Recording** and **Accessibility** when macOS asks, then quit and reopen Tailgate. You can do this over Screen Sharing.
3. Optional: in Settings → General, turn on **Open at login**. For a headless Mac, also turn on automatic login in System Settings → Users & Groups.

> **Several users logged in:** Tailgate works in whichever user's session it runs in, including a background session (fast user switching, or a Screen Sharing session for a different user than the one at the console). In a background session, input is delivered into that session rather than to the console user. The one thing that needs the console session is the virtual display. Without it, windows are shared at the screen's own resolution and resized in place rather than on the virtual display.

### Use it from your Mac

Open Tailgate. Click the Mac’s name in the title bar to pick a Mac on your tailnet (⌘1–⌘9 switch between them), then:

- **Windows:** click a window to open it here. Use **+** next to an app's name for a new window of that app.
- **Applications:** click an app to launch it, or to open a new window if it's already running. Right-click for more options.
- **Displays:** view and control the whole screen. Use the **Resolution** menu in the window's toolbar to switch between *Match Window Size* and fixed scaled sizes.
- **As a Space:** hover a display and click the Space button (or right-click ▸ *Open as a Space*, or *View ▸ Show Remote Desktop as a Space*). The other Mac's desktop gets a full-screen Space of its own, so the usual trackpad swipe or ⌃←/⌃→ moves between your desktops and it. This Mac's menu bar and Dock stay out of the way; ⌃⌘F leaves the Space.

Inside a shared window:
- Keyboard shortcuts go to the other Mac, including ⌘Q, ⌘W and ⌘Space. System shortcuts such as ⌘Space need **Accessibility** permission for Tailgate on *this* Mac, because macOS otherwise handles them first.
  - In a single window, ⌘Tab, ⌘`, ⌘H, ⌘M and ⌃⌘F act on the window here. ⌘Space opens the host's display view so you can see its Spotlight.
  - In a whole-display view, those go to the other Mac too.
  - As a Space, ⌃-arrows (switch Spaces, Mission Control) and ⌃⌘F stay on this Mac.
  - Screenshots (⇧⌘3/4/5) and Force Quit (⌥⌘Esc) always stay on this Mac.
- **Stream Info** (toolbar button) shows resolution, frame rate, bitrate, round-trip time and packet loss.

## Latency tips

- Run `tailscale ping <host>` and check it says **via direct**. A `via DERP(...)` relay adds tens of milliseconds.
  - To get a direct connection, put both Macs on the same network, or allow UDP 41641 through the host's firewall or router.
  - See Tailscale's [firewall guide](https://tailscale.com/kb/1082/firewall-ports).
- Wired Ethernet on the host helps.
- On a lossy network, choose Settings → Streaming → Quality → *Efficient*. Tailgate also lowers the bitrate automatically when it sees loss.

## Security model

Tailgate has no encryption or accounts of its own. It relies on Tailscale for both, and refuses to work outside it.

**The host**

- Listens on TCP 7420 (control) and UDP 7421 (media), and drops any connection that doesn't come from a Tailscale address (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`).
- Checks each connection with Tailscale's `whois`. Only devices owned by **the same Tailscale user** as the host are accepted; tagged devices are refused.
  - The check uses the `tailscale` CLI, or the `tailscaled` LocalAPI socket when no CLI is installed.
- Accepts a connection from the host Mac itself (loopback or its own Tailscale address) only from a process of the user who is sharing, not from another account logged in on that Mac.
- Sends a viewer's video and sound only to the device that was let in.

**The viewer (Mac, iPhone, iPad)**

- Connects only to Tailscale addresses, and lists only your own Macs.
- Accepts video and sound only from the host it connected to.
- Opens a window only when you asked for it.

**Both**

- A device that is let in can see and control the host's windows and launch its apps. That is what Tailgate is for; treat access to your Tailscale account accordingly.
- The clipboard is shared only while a window is open, and copies marked as private by password managers are left out.
- Traffic is encrypted end to end by Tailscale (WireGuard). Tailgate adds no accounts, relays or telemetry.
- Logs stay local in `~/Library/Logs/Tailgate/`. They include window titles.

Found a problem? Please report it privately through the repository's **Security** tab rather than a public issue.

### Use it from your iPhone or iPad

Build the app from `iOS/` (see [Build from source](#build-from-source)); there is no App Store version. Make sure Tailscale is connected on the device, then open Tailgate and add your Mac by its Tailscale name (for example `mac-mini`) or its 100.x address. iOS gives apps no way to list the devices on a tailnet, so Macs are added by name; the Macs button in the top-left corner switches between them.

- **Windows**, **Applications** and **Search** work as on the Mac. Touch and hold a window for more options; on iPad, *Open in New Window* gives it a window of its own.
- **Touch:** tap to click, tap with two fingers to right-click, drag to scroll, touch and hold then drag to drag. Pinch to zoom in, and move around with two fingers.
- **Trackpad or mouse:** works as on a Mac, with the Mac's own pointer.
- **Keyboard:** the keyboard button shows the on-screen keyboard with a row for esc, tab, ⌘ ⌥ ⌃ ⇧ and the arrow keys. Tap a modifier, then a key. A hardware keyboard sends its keys straight to the Mac, apart from the few shortcuts iOS keeps for itself (such as ⌘Tab and ⌘Space; the **More** menu sends those).
- **Fit to Screen** (More menu, or Settings) resizes the window on the Mac to the shape of your device, so apps lay themselves out for it. It is on by default on iPad and off on iPhone.
- **Clipboard:** what you copy on the Mac is ready to paste on the device. To paste from the device into the Mac, choose **Paste** in the More menu (iOS asks before an app may read the clipboard).

## Build from source

Requires Xcode 16 or later.

```sh
git clone https://github.com/zmh/tailgate.git && cd tailgate
scripts/build-app.sh                 # → build/Tailgate.app (signs with your Apple Development identity if present)
open build/Tailgate.app
```

Signing with a stable identity, rather than ad-hoc, keeps macOS permissions across rebuilds. Other useful commands:

```sh
ARCHS="arm64 x86_64" scripts/build-app.sh       # universal build
scripts/deploy.sh user@host                     # rsync the app to another Mac over ssh and launch it
swift scripts/make-icon.swift .                 # regenerate Resources/AppIcon.icns
```

### iPhone and iPad app

Requires Xcode 26 or later.

```sh
open iOS/Tailgate.xcodeproj          # choose your team under Signing & Capabilities, pick your device, Run
```

To keep signing out of the project file, put your team in `iOS/Local.xcconfig` instead (it is not checked in):

```
DEVELOPMENT_TEAM = ABCDE12345
TAILGATE_BUNDLE_ID = com.example.tailgate
```

The project is generated from `iOS/project.yml`; after changing that file, run `xcodegen` in `iOS/`. The app shares its networking and video code with the Mac app (`Sources/TailgateCore`, `Sources/TailgateMedia`).

### Command line

The app binary doubles as a CLI, which is handy over ssh:

```sh
T=/Applications/Tailgate.app/Contents/MacOS/Tailgate
$T serve                    # host without the UI (logs to stderr)
$T peers                    # Macs on your tailnet and whether they run Tailgate
$T ls <host>                # windows and displays a host can share
$T apps <host>              # apps installed on a host
$T launch <host> <bundle-id>
$T bench <host> <window-id|d<display-id>> [seconds]   # fps, bitrate, time-to-first-frame
$T help                     # environment variables
```

| Environment variable | Effect |
|---|---|
| `TAILGATE_STAGE=0` | Don't use the virtual display; resize windows in place |
| `TAILGATE_STAGE_SIZE=WxH` | Default virtual display size in points (2560x1600) |
| `TAILGATE_BITRATE_MBPS=N` | Starting video bitrate |
| `TAILGATE_CODEC=h264` | Use H.264 instead of HEVC |
| `TAILGATE_MAX_PIXELS=N` | Cap encoded pixels per frame (default 14,800,000; Settings → Streaming → Large screens) |
| `TAILGATE_ALLOW_ANY_TAILNET_USER=1` | Host: accept every device on your tailnet, not just your own. Viewer: list them |
| `TAILGATE_ALLOW_LAN=1` | Turn off every connection check, on host or viewer (testing only; never leave it set) |
| `TAILGATE_DEBUG=1` | Verbose logging |

## Releases (maintainers)

Pushing a tag like `v0.2.0` runs [`.github/workflows/release.yml`](.github/workflows/release.yml). It builds a universal app, signs it with Developer ID, notarizes and staples it, checks that Gatekeeper accepts it, and publishes a GitHub Release with:

- `Tailgate.dmg`, the same file under a fixed name, which is what the download link above fetches;
- `Tailgate-0.2.0.dmg` and `Tailgate-0.2.0.zip`;
- `SHA256SUMS.txt`.

```sh
git tag v0.2.0 && git push origin v0.2.0
```

A tag with a suffix (`v0.3.0-beta.1`) is published as a prerelease and doesn't become "latest". A tagged build fails rather than publish anything unsigned. Running the workflow by hand (Actions → Release → Run workflow) builds the same files as a downloadable artifact without publishing, and works without secrets (ad-hoc signed).

Repository secrets (Settings → Secrets and variables → Actions):

| Secret | What it is |
|---|---|
| `MACOS_CERTIFICATE_P12` | Base64 of your **Developer ID Application** certificate and private key, exported as `.p12` |
| `MACOS_CERTIFICATE_PASSWORD` | Password you set when exporting the `.p12` |
| `MACOS_SIGNING_IDENTITY` | e.g. `Developer ID Application: Your Name (TEAMID)` |
| `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID`, `NOTARY_KEY` | App Store Connect API key for notarization (`NOTARY_KEY` = contents of the `.p8`), **or**… |
| `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD` | …an Apple ID with an app-specific password |

The iPhone and iPad app is not part of this; it ships through TestFlight and the App Store.

## How it works

```
Host                                                                 Viewer
window ─ ScreenCaptureKit ─ VideoToolbox HEVC (real-time) ─ UDP ─▶ reassemble ─ AVSampleBufferDisplayLayer
app audio ─ ScreenCaptureKit ─ 48 kHz PCM ──────────────── UDP ─▶ jitter buffer ─ AVAudioEngine
CGEvent ◀─ Accessibility (move / resize / raise) ◀──────── TCP ◀─ input, resize, clipboard, cursor, window list
```

- **Capture.** One ScreenCaptureKit stream per window. Frames arrive only when the window changes, so idle windows cost almost nothing.
- **Encode.** If the encoder is busy, the frame is dropped rather than queued. The bitrate adapts to loss.
- **Loss.** The host keeps the last second or so of video packets. When some go missing the viewer asks for just those again and holds the picture for a few milliseconds; only if they don't arrive within a quarter of a second does it ask for a whole new keyframe.
- **The Stage.** A virtual display created with the private `CGVirtualDisplay` API.
  - Shared windows move there with Accessibility and are sized to the viewer.
  - Original window positions are saved to disk, so windows are restored even after a crash.
- **Transport.** UDP datagrams are sized to fit Tailscale's 1280-byte MTU.

```
Sources/CVirtualDisplay   private CGVirtualDisplay / _AXUIElementGetWindow declarations
Sources/TailgateCore      protocol, TCP framing, UDP packetizer + reassembler, Tailscale, clipboard
Sources/TailgateHost      Stage, window mover, catalogs, capture, encoder, input injection, server
Sources/TailgateViewer    connection, decoding/display, input capture, audio, SwiftUI browser
Sources/TailgateTile      tiny helper that stands in for a remote app in the Dock
Sources/Tailgate          app entry, menu bar extra, Settings, CLI
```

## Limitations

- Video is 4:2:0, so fine colored text can look slightly soft.
- Keyboard input sends raw key codes, so both Macs should use the same keyboard layout.
- Windows that an app opens by itself while you're viewing don't open automatically on your Mac; open them from the Windows list.
- On iPhone and iPad, text from the on-screen keyboard is typed as U.S.-layout keys; anything else (emoji, accented letters) is pasted through the Mac's clipboard. An iPhone or iPad can view a Mac but not share its own screen.
- Audio is uncompressed PCM, about 1.5 Mbps per window with sound on.
- Tailgate uses private macOS APIs (`CGVirtualDisplay`, `_AXUIElementGetWindow`), so it can't be distributed through the Mac App Store.

## Acknowledgements

Inspired by [Beam](https://beam.win). Tailgate is an independent project, not affiliated with or endorsed by Beam or Tailscale. "Tailscale" is a trademark of Tailscale Inc.

## License

[MIT](LICENSE) © 2026 ZMH LLC
