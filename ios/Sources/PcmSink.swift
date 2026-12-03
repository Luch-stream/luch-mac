// Raw PCM on iOS, from a sender that sends it (the Mac): no decoder, a lost frame made up from the last period heard
// (PcmCodec), played through the same playout as Opus (PlayoutSink).
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchReceive

final class PcmSink: PlayoutSink, @unchecked Sendable {
    init(input: AudioInput) { super.init(input: input, opus: false) }
}
