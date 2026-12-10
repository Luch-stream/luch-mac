# In step, sound modes, the latency lab

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

Several receivers can play one capture in step (PROTOCOL.md 4k), as luchd's groups: "Play on Several TVs…" in the
menu (This Screen on All TVs, Music in Every Room, or Screen Here, Sound There; every TV ticked, the timing under
More options), or the Linux luchctl's words. While it plays, the menu says how far behind the screen the TVs are,
lists them with Remove, has Add for the others and Calibrate with Microphone; one that joins starts at the next
keyframe at the group's delay, and the last one out ends the group. One capture and one encode; every member gets the streams of its role on its own
sockets, with the playout delay D in each packet, chosen from what the members report by the same policy as luchd's
(the same test vectors, `SyncTests`). The receivers' clock requests are answered on the media sockets.

```sh
luchctl group watch "Living room TV" Kitchen Den --source audio   # this Mac's sound on three speakers, one delay
luchctl group interactive "Living room TV" Kitchen=audio          # the picture as fast as alone, the sound waits
luchctl group add Den                      # one more while it plays (role: the group's default), or Den=audio
luchctl group remove Kitchen               # one out, the others play on
luchctl offset Kitchen 40                  # its own correction (positive = later), kept per output route
luchctl stats                              # also D and each member's need, route and correction
luchctl audio "Living room TV" sync        # auto | on | off | sync: the sound of the next session
luchctl audio format pcm "Living room TV"  # auto | opus | pcm | default: its sound's format; no receiver: the default
luchctl latency on                         # the lab's page opens here, the TV draws its pattern (luch-linux's docs/latency-lab.md)
luchctl latency analyze clip.mov           # runs luch-latency (from luch-linux: cargo install --path luch-latency; brew install ffmpeg)
```

The TV's menu has its sound mode and Sound Format, Add to / Remove from Several TVs and, in a group, a Timing slider for its
correction; the latency lab is under Settings ▸ Advanced.

### This Mac in step

Left alone, this Mac's own speakers would play the sound at once and run ahead of every TV by D. **This Mac Plays in
Step** (in the group's menu and the Play on Several TVs dialog; on unless turned off; `luchctl group mac on|off`)
makes them one more member: a Core Audio process tap on the default output's first stream takes the sound of every
other app there and mutes it while it is read (`CATapDescription`, `muteBehavior` muted when tapped), and a private
aggregate device of that tap and the same output plays it back through a delay line, so that what was captured at t
reaches the air at t + D + this Mac's own correction, as every receiver's does at pts + D + its own. Luch's own process
is left out of the tap (the delayed sound, the calibration's sweeps and Receive on This Mac play as they are); nothing
is installed, no virtual device appears, and the moment the reading stops (the group ends, the toggle goes off, the
app quits or crashes) macOS plays the sound directly again.

- Where it plays: from the time Core Audio stamps a cycle's output, plus the device's and its stream's latency (15.6 ms
  on a MacBook Pro's speakers), to the air. Its need (that latency and the cycle, about 42 ms on the same speakers)
  joins the receivers' when D is chosen, so slow headphones raise D for everyone; a need beyond 500 ms (AirPlay) is not
  waited for, and the Mac then plays late of the others.
- Its correction (`luchctl offset mac <ms>`, the Timing slider under the toggle) is kept per output device, as a
  receiver's is per route; Calibrate with Microphone times it with the TVs (it answers the probe as a receiver does) and
  sets it with theirs.
- What was measured on a MacBook Pro (M5 Pro, its own speakers and microphone): a sweep an app plays reached the air
  15.7 ms after it was scheduled without this, and D + 0.7 ms with it (150.7 ms at D = 150; 190.7 ms with a +40 ms
  correction; 300.7 ms in a group whose slowest receiver needed 300 ms); the original was gone (no second arrival
  above the noise). The calibration found this Mac heard 0.0 ms after it said it played. ScreenCaptureKit hears the
  tapped apps as before, at the same level, so what the TVs get does not change; the tap stamps the same sound 0.7 ms
  after ScreenCaptureKit does.
- It needs macOS 14.2 or newer and the System Audio Recording permission (System Settings › Privacy & Security ›
  Screen & System Audio Recording; `NSAudioCaptureUsageDescription`). On an older macOS, or when the tap cannot be
  made, the Mac plays at once as before and the group's menu says why; a tap that hands over only silence while the
  capture hears sound (no permission) is let go after a few seconds, with the same note.
- Only the sound waits: the picture on this Mac's own screen is the source and cannot be delayed.
- An app that plays to another output than the default one is not touched. Command-line tools (`afplay`, `say`) are
  not applications to ScreenCaptureKit and never reach the TVs; the tap has them, so in a group this Mac plays them in
  step and the TVs do not.

```sh
luchctl group mac              # how this Mac plays: in step on which output, how late, its need and correction
luchctl group mac off          # at once again (kept: the next group too); on: in step again
luchctl offset mac 12          # this Mac's own correction for the output it plays to now
```
