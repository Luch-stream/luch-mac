// ReplayKit's system broadcast button for iOS 18–26. `RPBroadcastActivityViewController` lists only Broadcast
// Setup UI extensions, while this view lists the Broadcast Upload Extension of this app (when preferredExtension
// names it), so the upload extension alone is enough.
// SPDX-License-Identifier: GPL-3.0-or-later
import ReplayKit
import SwiftUI

struct SystemBroadcastPicker: UIViewRepresentable {
    let preferredExtension: String

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 56, height: 56))
        picker.preferredExtension = preferredExtension
        picker.showsMicrophoneButton = false
        picker.backgroundColor = .clear
        return picker
    }

    func updateUIView(_ picker: RPSystemBroadcastPickerView, context: Context) {
        picker.preferredExtension = preferredExtension
        picker.showsMicrophoneButton = false
    }
}
