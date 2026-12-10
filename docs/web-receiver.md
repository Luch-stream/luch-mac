# TVs without Luch and the web receiver

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

Chromecasts and Google TVs (mDNS `_googlecast._tcp`, Google Cast on port 8009), DLNA/UPnP renderers (SSDP, on
nearly every smart TV), Miracast sinks on the network (MS-MICE, `_display._tcp`) and AirPlay screens
(`_airplay._tcp`) are listed next to the Luch receivers, one row per TV (a TV with Luch keeps its Luch row), each with
the icon of the way it is reached; `luchctl list` shows it (luch, cast, dlna, miracast, airplay). `cast`, `media`,
`volume` and `stop-cast` work for the TVs that play files as in luch-linux's docs/other-tvs.md. The file server
answers what they ask for: DLNA's content features, CORS for a Chromecast's page, SubRip as WebVTT.

**Mirror Screen** (and `luchctl mirror <tv>`) works on them too, in luchd's order: Luch, then Cast Streaming (the way
Chrome mirrors a tab: ~130-250 ms at a 100 ms delay, Settings ▸ Cast Mirroring Delay or `LUCH_CAST_DELAY_MS`), then
Miracast over MS-MICE, then AirPlay, which macOS mirrors itself. A way picked under "Other ways…" goes first.
[other-tvs.md](other-tvs.md) says how each works, why AirPlay is the system's, and what is left to try on real
TVs.

Any browser with WebCodecs (a TV's will do) can watch this screen: open `https://<this Mac>:47801/` (Web Receiver in
the menu has the address; the certificate is this Mac's own, so the browser asks once). A new browser shows a 4-digit
code and the Mac asks whether to let it in, showing the same code; an allowed one keeps a cookie and is not asked
again. `luchctl web` lists the allowed browsers and the one waiting, `luchctl web allow|deny <code>` answers it,
`luchctl web forget <n>` forgets one.

