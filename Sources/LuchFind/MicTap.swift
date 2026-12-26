// The microphone's tap, which AVFoundation refuses with an Objective-C exception (an abort, not a Swift error) when
// the format asked does not match the device's, or there is no usable input: LUCH-BR, a Mac mini, the sound rung.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import CLuchTry
import Foundation

/// Runs `body`, an Objective-C exception it throws coming back as a Swift error.
public func catchingObjC(_ body: () -> Void) throws {
    if let error = luch_try(body) { throw error }
}

enum MicTap {
    /// The format to tap the input node with: the device's own, checked to be one (rate and channels).
    static func format(of input: AVAudioInputNode) throws -> AVAudioFormat {
        let device = input.inputFormat(forBus: 0)
        let out = input.outputFormat(forBus: 0)
        guard device.sampleRate > 0, device.channelCount > 0, out.sampleRate > 0, out.channelCount > 0 else {
            throw FindError("no microphone")
        }
        // The node's output side at the device's rate is what a tap may take; when they differ (the device changed
        // under the engine) the tap would be refused, so the device's own rate and channels it is.
        if out.sampleRate == device.sampleRate, out.channelCount == device.channelCount { return out }
        guard let f = AVAudioFormat(standardFormatWithSampleRate: device.sampleRate, channels: device.channelCount)
        else { throw FindError("no usable microphone: \(device)") }
        return f
    }

    /// Installs the tap; a refusal is a FindError, not an abort.
    static func install(_ input: AVAudioInputNode, bufferSize: AVAudioFrameCount, format: AVAudioFormat,
                        block: @escaping AVAudioNodeTapBlock) throws {
        do {
            try catchingObjC { input.installTap(onBus: 0, bufferSize: bufferSize, format: format, block: block) }
        } catch {
            throw FindError("no usable microphone: \(error.localizedDescription)")
        }
    }
}
