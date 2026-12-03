// Opus on iOS: the sender that has no PCM — an Android or Linux one — sends Opus packets, decoded straight into the
// playout (PlayoutSink). No transcode: one decode, play.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchReceive

final class OpusSink: PlayoutSink, @unchecked Sendable {
    init(input: AudioInput) { super.init(input: input, opus: true) }
}
