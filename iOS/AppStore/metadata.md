# App Store Connect text for Tailgate (iPhone and iPad)

## App record

| Field | Value |
| --- | --- |
| Platform | iOS |
| Name | Tailgate: Mac Window Sharing |
| Primary language | English (U.S.) |
| Bundle ID | com.zmhllc.tailgate |
| SKU | tailgate |
| Primary category | Utilities |
| Secondary category | Productivity |
| Age rating | 4+ (answer No to every content question) |
| Price | Free |

"Tailgate" alone is likely taken as a store name; the name on the Home Screen stays "Tailgate".

## Subtitle (30 characters)

Your Mac's windows, anywhere

## Promotional text (170 characters)

Open one window from your Mac, not the whole screen. Tailgate streams it to your iPhone or iPad over Tailscale, sharp and quick, and resizes it to fit.

## Description

Tailgate puts the windows of your Mac on your iPhone and iPad.

Pick a window, an app or the whole screen of a Mac on your Tailscale network and use it as if it were here. Tailgate streams it with hardware video, so text is sharp and typing keeps up.

ONE WINDOW AT A TIME
Open just the window you need. With Fit to Screen, the window on your Mac reshapes itself to your device, so the app lays itself out for the screen in your hands rather than shrinking to fit.

OPEN ANY APP
Browse the Mac's applications and launch one, or open a new window of an app that is already running.

MADE FOR TOUCH
Tap to click and tap with two fingers to right-click. Drag to scroll, touch and hold to drag, and pinch to zoom in on small text.

MADE FOR IPAD
Use a trackpad or mouse with the Mac's own pointer, a hardware keyboard with its shortcuts, and several Mac windows side by side in windows of their own.

A KEYBOARD THAT SPEAKS MAC
The on-screen keyboard adds Escape, Tab, Command, Option, Control, Shift and the arrow keys.

PRIVATE BY DESIGN
Tailgate has no account and no servers. Video and input travel only between your devices, inside your own Tailscale network, and nothing is collected.

WHAT YOU NEED
- A Mac running the free Tailgate app for Mac, with sharing turned on.
- Tailscale on the Mac and on this device, signed in to the same account.

Tailgate is an independent project and is not affiliated with Tailscale Inc.

## Keywords (100 characters)

remote desktop,screen sharing,mac,tailscale,vnc,remote control,mac mini,headless,window,tailnet

## URLs

- Support URL: the GitHub repository (not created yet)
- Marketing URL: optional; the blog post once it is published
- Privacy Policy URL: needed before outside testers or the App Store; the text below can be the page

## Privacy policy text

Tailgate does not collect, store or share any personal data. The app connects only to the Macs you add, over your own Tailscale network. The names of those Macs and your settings are saved on your device and never leave it. There are no accounts, analytics, ads or third-party services.

## App Privacy answers

Data collection: "No, we do not collect data from this app."

## Export compliance

The app uses no encryption of its own (Tailscale encrypts the connection outside the app). `ITSAppUsesNonExemptEncryption` is set to false in the app, so App Store Connect does not ask.

## TestFlight

### Beta app description

Tailgate opens the windows, apps and screen of your Mac on your iPhone or iPad over Tailscale. This is the first test build of the iPhone and iPad app.

### What to test

1. On the Mac, open Tailgate and turn on Share This Mac's Windows. Connect Tailscale on the Mac and on this device.
2. Add the Mac by its Tailscale name or 100.x address.
3. Open a window: tap, scroll, pinch to zoom, type with the on-screen keyboard and its modifier row.
4. Open the whole screen, and launch an app from Applications.
5. On iPad: try a trackpad or mouse, a hardware keyboard, and Open in New Window.

Known gaps: sound, Paste from the More menu, and coming back from the background have had little testing. Sheets and alerts inside a single-window view may not take taps; use the whole-screen view for those.

### Feedback email

Your address (asked for by App Store Connect; not stored in this repository).

### Beta App Review notes (only for outside testers)

The app is a viewer for a companion Mac app and needs a Mac on the tester's own Tailscale network. Without one, the app shows its welcome screen and the Add a Mac sheet. No sign-in is involved.
