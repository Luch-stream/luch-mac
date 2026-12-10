# Install and update

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

The README has the short way: download the DMG, drag Luch to Applications, open it. This page has the rest.

## Install

1. **Download** `Luch-macOS-…-arm64.dmg` (or the `.zip`) from the [latest release](https://github.com/Luch-stream/luch-mac/releases/latest)
   (a Mac with Apple silicon, macOS 14 or newer). Open the DMG; Safari unpacks a zip into Downloads.
2. **Drag Luch to Applications.** Opened from Downloads instead, it offers to move itself there.
3. **Click the ray** <img src="images/ray.png" width="23" alt="the ray"> **in the menu bar, pick your TV**, then
   **Mirror Screen**. Open Luch on the TV first, on the same Wi-Fi: that is when it shows up in the list.

<img src="images/welcome.png" width="304" alt="Luch is in the menu bar: click the ray, then pick your TV">
<img src="images/menu.png" width="308" alt="The menu: Update to 0.5.1…, Living Room TV, Find Receivers, Settings">

The first time, Luch says where it is and offers **Start Luch when I log in** (ticked).

### Before 0.7.0: the first open, "Luch Not Opened"

> Since 0.7.0 the releases are signed with a Developer ID and notarized by Apple: the DMG and the update open with a double-click, and none of this is asked. What follows is for a release before 0.7.0.

Those releases were signed ad hoc and not notarized by Apple, so macOS stops the first open of a downloaded Luch.
Once, then never again:

- **macOS 15, 26 and 27**: the first double-click says **"Luch" Not Opened**: click **Done** (not Move to Trash).
  Open **System Settings › Privacy & Security**, scroll down to **"Luch" was blocked to protect your Mac** and click
  **Open Anyway**, type your password (or use Touch ID), and click **Open Anyway** once more in the window that
  follows. The button is there for about an hour after the blocked open.
- **macOS 14**: Control-click (or right-click) Luch in Applications, choose **Open**, then **Open** in the window
  that asks. The way through System Settings above works too.

<img src="images/gatekeeper-not-opened.png" width="260" alt="&quot;Luch&quot; Not Opened. Apple could not verify &quot;Luch&quot; is free of malware">
<img src="images/gatekeeper-open-anyway.png" width="740" alt="System Settings, Privacy &amp; Security: &quot;Luch&quot; was blocked to protect your Mac. Open Anyway">

(Both from macOS 27; macOS 15 and 26 show the same words.) Apple's page about it:
[Open a Mac app from an unknown developer](https://support.apple.com/guide/mac-help/mh40616/mac). From a terminal,
`xattr -dr com.apple.quarantine /Applications/Luch.app` does the same. A notarized release (0.7.0 and later) opens with a
double-click.

### What macOS asks, and when

Nothing is asked at launch but the local network; everything else the first time it is used, after a sentence of
Luch's own that says what it is for and what to click.

| macOS asks for | When | What for |
|---|---|---|
| Local Network (macOS 15 and later) | the first launch, after Luch says where it is | finding TVs and talking to them |
| Screen Recording | the first **Mirror Screen**: Open System Settings, turn on Luch, **Quit & Reopen**, then Mirror Screen again | this Mac's screen and sound |
| Accessibility | **Allow TV to Control This Mac**, or the TV remote's first play/pause key | the TV's keyboard, mouse and media keys |
| Microphone | **Calibrate with Microphone**, or finding a TV by its sound | timing several TVs, hearing a TV's address |
| Camera, Bluetooth, Location | finding a TV by its QR code, over Bluetooth, connecting directly | only while asked to |
| Notifications | an update, or a TV that ran into a problem | one notice each |

Before 0.7.0, when the releases were not yet signed with a Developer ID, macOS tied Screen Recording and Accessibility to each build: after
an update it asked for them once more (the update said so).

### Updates

Luch looks for a new version at launch and once a day, says so once in a notification and then at the top of its menu:
**Update to 0.5.1…**. One click: it downloads the release, checks it against the SHA-256 published with it and checks
its signature, puts it in place of itself and starts again, in a few seconds. Never while something is shown: until
mirroring, a cast or a group ends, the menu says it installs when the TV is done. The check asks GitHub
(`api.github.com/repos/Luch-stream/luch-mac/releases/latest`) and sends nothing about this Mac: no cookies, no
identifiers. **Settings › Check for Updates Automatically** turns the checks off; **Check for Updates…** in the menu
asks now.

<img src="images/update.png" width="260" alt="Update Luch to 0.5.1? Update, Later, What's New">

Now that the app is signed with a Developer ID (0.7.0 on), an update is taken only if it is signed with the same team's Developer
ID; an ad hoc release before it takes any intact signature, so there the published SHA-256 is what vouches for the zip.
In a terminal, `luchctl update` says what is known, `luchctl update check` asks now, `luchctl update install`
installs (once nothing is shown) and `luchctl update auto on|off` is the setting.

`luchctl` itself: Luch links it into Homebrew's `bin` at every launch; on a Mac without Homebrew, **Settings ›
Advanced › Install the luchctl Command…** puts it in `/usr/local/bin` with an administrator's password. The browser
extension's host (`luchctl browser install`) is set up at every launch for the browsers there are. The extension
(Chrome, Edge, Brave, other Chromium browsers and Firefox) puts a *To TV* button on every web video; Luch must be
installed here too.

