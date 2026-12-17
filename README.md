# Tailgate

**Fast, secure Mac screen sharing over [Tailscale](https://tailscale.com). Share individual windows, apps or a whole desktop from one Mac to another Mac, iPhone or iPad on your tailnet.**

![Tailgate opening a remote Safari window, launching an app, and switching to the other Mac's desktop as a Space](docs/demo.webp)

Tailgate is a remote desktop app for macOS and iOS that streams windows from a host Mac (say, a headless Mac mini) to your Mac, iPhone or iPad. Each one becomes a real, resizable window you can click, type and scroll in, as if the app were running on your own machine.

- **One window at a time.** Every remote window is a native window here, with its own Dock icon.
- **Launch apps.** Open any app on the host, running or not.
- **The whole desktop.** View the host's screen in a window, or full screen as a Space you swipe to.
- **Fast and sharp.** Hardware HEVC at up to 60 fps and full Retina resolution. Lost packets are resent, not whole frames.
- **Works headless.** Shared windows live on an invisible virtual display, so the host needs no monitor.
- **Clipboard and sound.** Text and images sync both ways; app audio is optional.
- **Private.** No accounts and no servers. Everything stays on your tailnet, and only your own devices can connect.

## Install

**[Download Tailgate.dmg](https://github.com/zmh/tailgate/releases/latest/download/Tailgate.dmg)** and drag Tailgate to Applications on **both** Macs. Older versions are on the [Releases](https://github.com/zmh/tailgate/releases) page.

You need two Macs on macOS 14 or later, with Tailscale signed in to the same account on both.

### On the Mac you want to share

1. Open Tailgate and turn on **Share This Mac's Windows** in its menu bar icon.
2. Grant **Screen Recording** and **Accessibility** when asked, then quit and reopen Tailgate.
3. For a headless Mac, turn on **Open at login** in Tailgate's settings and automatic login in System Settings.

### On the Mac you're using

Open Tailgate and pick a Mac from the title bar.

- **Windows:** click a window to open it here.
- **Applications:** click an app to launch it on the host.
- **Displays:** click a screen to control all of it. Hover and click the Space button to open it full screen as a Space.

Keyboard shortcuts go to the other Mac, including ⌘Q and ⌘W. For system shortcuts such as ⌘Space, give Tailgate **Accessibility** permission on this Mac too. ⌘Tab, screenshots and Force Quit stay local.

### On iPhone and iPad

There is no App Store version yet; build the app from `iOS/` (see below). Connect Tailscale on the device, open Tailgate, and add your Mac by its Tailscale name or 100.x address.

- Tap to click, two-finger tap to right-click, drag to scroll, pinch to zoom.
- The keyboard button shows a keyboard with ⌘ ⌥ ⌃ ⇧, esc, tab and arrows. Hardware keyboards and trackpads work as on a Mac.
- **Fit to Screen** resizes the window on the Mac to the shape of your device.

## Tips

- Run `tailscale ping <host>` and check it says **via direct**. A DERP relay adds tens of milliseconds.
- On a poor connection, choose Settings → Streaming → Quality → *Efficient*.
- If several users are logged in on the host, Tailgate shares the session it runs in. Only the console session gets the virtual display.

## Security

Tailgate has no encryption or accounts of its own. It relies on Tailscale for both and refuses to work outside it.

- The host accepts connections only from Tailscale addresses, and only from devices owned by **the same Tailscale user**. Tagged devices are refused.
- From the host Mac itself, only the user who is sharing can connect, not other accounts on that Mac.
- Viewers connect only to Tailscale addresses, and take video and sound only from the host they connected to.
- The clipboard is shared only while a window is open. Copies that password managers mark as private are left out.
- A device that is let in can see and control the host's windows and launch its apps. Treat access to your Tailscale account accordingly.
- Logs stay on each Mac in `~/Library/Logs/Tailgate/`. They include window titles.

Please report security problems privately through the repository's **Security** tab.

## Build from source

```sh
git clone https://github.com/zmh/tailgate.git && cd tailgate
scripts/build-app.sh        # → build/Tailgate.app
open build/Tailgate.app
```

This needs Xcode 16 or later. The script signs with your Apple Development identity if you have one, which keeps macOS permissions across rebuilds. `ARCHS="arm64 x86_64"` makes a universal build.

For iPhone and iPad (Xcode 26 or later), open `iOS/Tailgate.xcodeproj`, choose your team and run. To keep your team out of the project file, put it in `iOS/Local.xcconfig`, which is not checked in:

```
DEVELOPMENT_TEAM = ABCDE12345
TAILGATE_BUNDLE_ID = com.example.tailgate
```

### Command line

The app binary is also a CLI, which is handy over ssh:

```sh
T=/Applications/Tailgate.app/Contents/MacOS/Tailgate
$T serve                    # host without the UI
$T peers                    # Macs on your tailnet that run Tailgate
$T ls <host>                # windows and displays a host can share
$T launch <host> <bundle-id>
$T help                     # all commands and environment variables
```

### Releases

Pushing a tag like `v0.2.0` runs [`release.yml`](.github/workflows/release.yml). It builds a universal app, signs and notarizes it, and publishes a GitHub Release. The release includes `Tailgate.dmg` under a fixed name, which is what the download link above fetches. A tagged build fails rather than publish anything unsigned.

It needs these repository secrets:

| Secret | What it is |
|---|---|
| `MACOS_CERTIFICATE_P12` | Base64 of your **Developer ID Application** certificate and key, exported as `.p12` |
| `MACOS_CERTIFICATE_PASSWORD` | The password you set when exporting it |
| `MACOS_SIGNING_IDENTITY` | e.g. `Developer ID Application: Your Name (TEAMID)` |
| `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID`, `NOTARY_KEY` | An App Store Connect API key (`NOTARY_KEY` is the contents of the `.p8`) |

## How it works

```
Host                                                          Viewer
window ─ ScreenCaptureKit ─ VideoToolbox HEVC ─ UDP ─▶ reassemble ─ display layer
app audio ─ ScreenCaptureKit ─ PCM ──────────── UDP ─▶ jitter buffer ─ audio engine
CGEvent ◀─ Accessibility ◀───────────────────── TCP ◀─ input, resize, clipboard
```

- **Capture.** One ScreenCaptureKit stream per window. Idle windows send nothing.
- **Loss.** The viewer asks for just the missing packets again, and for a new keyframe only if they don't arrive in a quarter of a second.
- **The virtual display.** Made with the private `CGVirtualDisplay` API. Shared windows move there and are sized to the viewer; their original positions are saved, so they are restored even after a crash.

The code is in `Sources/`: `TailgateCore` (protocol and networking), `TailgateHost`, `TailgateViewer`, `TailgateMedia` (decoding, shared with iOS), `TailgateTile` (Dock icons) and `Tailgate` (the app and CLI). The iOS app is in `iOS/`.

## Limitations

- Video is 4:2:0, so fine colored text can look slightly soft.
- Keys are sent as raw key codes, so both Macs should use the same keyboard layout.
- Windows an app opens by itself don't appear here automatically; open them from the Windows list.
- On iPhone and iPad, emoji and accented letters are pasted through the Mac's clipboard.
- Tailgate uses private macOS APIs, so it can't be distributed through the Mac App Store.

## Acknowledgements

Tailgate is an independent project, not affiliated with or endorsed by Tailscale. "Tailscale" is a trademark of Tailscale Inc.

## License

[MIT](LICENSE)
