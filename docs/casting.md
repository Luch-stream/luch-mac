# Casting

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

Besides mirroring, the Mac can hand a receiver things to play or show by itself, in their own quality
(luch-android PROTOCOL.md 4b-4g), exactly as the Linux sender does:

```sh
luchctl cast film.mkv film.en.srt          # the TV plays the file itself; a 4K file in 4K whatever this screen is
luchctl cast ~/Pictures/*.jpg              # photos, left/right on the remote
luchctl cast report.pdf                    # a PDF page by page; text too (cupsfilter), office files with LibreOffice
luchctl cast https://youtu.be/<id>         # opens in the TV's own YouTube app
luchctl cast https://example.com/v.m3u8    # the TV fetches the link; --relay passes it through this Mac
luchctl media pause                        # play | pause | toggle | seek 1:30 | skip -10 | rate 1.5 | audio a2 | sub s0
luchctl volume 3 | page next | sleep | stop-cast
luchctl browser install                    # lets the Luch browser extension reach the app (Luch.app does it at each launch)
```

Luch.app serves cast files on TCP port 47810 to that receiver only (a random token per file); macOS asks to let the
app accept incoming connections the first time. While mirroring, the TV remote's media keys (play/pause, next,
previous) are passed on as the Mac's own media keys, so Music, Spotify or a browser's video obey them; macOS asks
for Accessibility access for that once.

What plays comes from MediaRemote, the source of Control Center's player. Since macOS 15.4 it answers only Apple's
own processes and returns nothing to other apps, so a small library (`libLuchNowPlaying.dylib`, in the app's
Frameworks) is loaded into the system `/usr/bin/perl`, which is one of them, and reports changes as JSON lines; the
open mediaremote-adapter does the same. If Apple closes that too, the TV simply shows no title.

**From Finder.** Select photos, videos, music, a PDF or an office file, then right-click → *Quick Actions* (or
*Services*) → **Show on TV with Luch**; a PDF or a presentation also has **Present on TV with Luch**, which opens the
presenter view. Several photos are one slideshow. With one TV it goes there at once; with several, a short menu
under the pointer asks which. Files dropped on the menu bar icon do the same (a presentation dropped there can be
shown or presented). These are the app's Services (`NSServices` in Info.plist, written by `Tools/make-app.sh`); macOS
lists them once Luch.app has run from its place, and `/System/Library/CoreServices/pbs -update` makes it look again.
If they are not in the menu, turn them on in System Settings → Keyboard → Keyboard Shortcuts → Services → Files and
Folders.
