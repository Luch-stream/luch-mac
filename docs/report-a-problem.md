# Report a problem

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

"Report a Problem…" in the menu asks what happened and has one button, **Send**: pressing Report and then Send is
the consent, nothing else is asked. Send collects everything at once: this Mac's log (the app keeps it in
`~/Library/Logs/Luch/luch.log`, two files of 1 MB, where Console.app shows it too), the logs of the paired receivers
on now that can hand theirs over (`{"t":"logs"}`; one not paired is not asked, as that would ask on its TV),
`about.txt` (versions, this Mac, each receiver's welcome, the last session's plan and stats, what you wrote) and the
receivers' crash reports, and sends them with no account to the developers' GlitchTip as one event (what happened,
`about.txt` and the last 64 KB of each log) with its files (PROTOCOL.md 6b: the zip and what you attached with
**Attach Files…**; the small ones inside the event, the others uploaded to luch-files next to GlitchTip once the
event is in; a file that did not go is named). No number is shown before it is in; then "Thanks for the feedback!"
with the report's number (`LUCH-` and 8 hex digits, its `report` tag in GlitchTip) and Close. "Hide addresses and
names" (on by default) turns IPv4 addresses into 192.0.2.N, IPv6 into 2001:db8::N, MACs into 02:00:00:00:00:NN and
the names of this Mac, its user and the receivers into Computer, User, Receiver 1…. When the server cannot be
reached the form says why, with Try Again and Save the File (the zip into Downloads, for a chat or an issue); the
Mac keeps no queue of reports to send later. The wording is luch-parity's spec/report_send.json
(`Tests/Fixtures/report_send.json`).

When a paired TV starts a report and tells this Mac (6d), a notification "The TV … is reporting a problem — describe
it here" opens the same form, and what it sends carries the TV's report id, so both are under the TV's number.
`luchctl report [--keep-names] [--send] [--attach FILE] [--join <report id>] [what happened…]` makes the zip in
Downloads and, with `--send`, sends it the same way.

Where reports go is a DSN in Info.plist (`LuchReportDSN`), written by `Tools/make-app.sh`: `REPORT_DSN` when given
(CI's secret, `Tools/release.sh`), its events tagged environment `production` (Info.plist `LuchReportEnvironment`);
a build given none (a local or dev build) gets the developers' address built into make-app.sh and is tagged `dev`,
so that its reports are told apart. `REPORT_ENVIRONMENT` overrides the tag. `LUCH_REPORT_DSN` in the app's
environment overrides the address; empty, the build sends nothing: the form then says "This build can't send
reports" and makes the zip in Downloads instead. The tests never read a real address: `swift test`'s bundle has no
`LuchReportDSN`, and the senders are tested against servers on loopback.

### Crash reports, automatically

In a build with a report address, **Settings › Send Crash Reports Automatically** (on until you turn it off;
`luchctl reports auto [on|off]`) sends, with no account and nothing to press, one event to the same GlitchTip for:

- a crash of the app: macOS's own report of it (`~/Library/Logs/DiagnosticReports/LuchApp-….ips`, with the frames
  symbolized) on the next launch, or when there is none the app's own record: signal handlers (SIGSEGV, SIGBUS,
  SIGILL, SIGABRT, SIGFPE, SIGTRAP, which a failed Swift check raises) and the uncaught Objective-C exception
  handler write the signal, the crashing thread's return addresses and the images they are in to a file opened at
  launch (`~/Library/Application Support/Luch/crashes`), then let the crash go on to macOS as before;
- an exception AppKit caught and went on after;
- a failure that ended a session or a feature: a session that would not start or stopped by itself, the screen
  switch, the encoder, this Mac's sound encoding, the display mirroring, Receive on This Mac (its start, its sound,
  its announcement, what it told the menu), the web receiver, a group, a presentation, the local server, Start at
  Login. Not what the person or the TV decided: a cancel, a refusal, a wrong code, a busy TV, Stop.

What an event holds: the kind (crash, exception, error) and the part of the app, what failed in words, the frames
(function, image, offset, source file name and line when macOS has them) and the images' UUIDs, the app's version
and build, the macOS version, the architecture and the Mac's model identifier (`Mac15,3`). What it never holds:
logs, the person's or the computer's name, receivers' and senders' names (they are often people's names), user
names in paths (`/Users/<user>`), disk names, IP and MAC addresses, host names, e-mail addresses, file names in
messages, and none of the identifiers of macOS's report (incident, crash reporter key, device ids) nor its other
threads. The same failure (its kind, message with the numbers taken out, and first three frames) goes at most once
an hour, and at most 30 events a day in all; a crash not sent for lack of a network is tried on the next launch.
Sending runs on a queue of its own with a 15 s timeout, so a failure never waits for it. A test instance
(`LUCH_HOME`) sends nothing unless `LUCH_REPORT_DSN` is set for it.
