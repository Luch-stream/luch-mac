// The app's and the broadcast extension's words are written in place, Russian beside Ukrainian: tr("…", uk: "…").
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchScreenSend

/// The Russian words, or the Ukrainian ones on a phone that has Ukrainian before Russian among its languages
/// (ScreenSender.prefersUkrainian, the one rule for the app, the extension and ScreenSender's own words).
func tr(_ ru: String, uk: String) -> String {
    ScreenSender.tr(ru, uk: uk)
}
