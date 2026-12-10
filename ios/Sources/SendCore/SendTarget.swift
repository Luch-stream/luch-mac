// A receiver the phone can mirror to, as the app's lists hold it. The conversation with it is LuchScreenSend's
// ScreenSender (TLS, pairing, Allow on the TV, sealed media), in the broadcast extension.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

struct SendTarget: Identifiable, Equatable {
    let id: String
    let name: String
    let host: String
    let port: UInt16
    let model: String
    /// The TXT "tls" port; 0 when unknown or an older receiver.
    var tlsPort: UInt16 = 0
    /// The interface the receiver was found on; 0: the default route.
    var interfaceIndex: UInt32 = 0
}
