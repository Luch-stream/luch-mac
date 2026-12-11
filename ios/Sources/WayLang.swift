// The language of the ways' words (LuchWays) in this app: the one the app's own words are in.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchScreenSend
import LuchWays

extension Lang {
    static var app: Lang { ScreenSender.prefersUkrainian ? .uk : .ru }
}
