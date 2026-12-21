// Turning a phone's screen upright before the encoder (ScreenShape): the broadcast extension and the iOS 27 in-app
// mirror both send the screen the way it stands, never asking the receiver to turn it.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import CoreVideo
import Foundation
import LuchScreenSend
import ReplayKit
import VideoToolbox

/// Stands a natural (portrait) buffer upright on its side: VTPixelRotationSession on the GPU, into a pool of at most
/// three buffers (the extension lives under a 50 MB cap). One queue only (ReplayKit's, or the in-app mirror's video queue).
final class FrameRotator {
    private var session: VTPixelRotationSession?
    private var pool: CVPixelBufferPool?
    private var poolKey: (width: Int, height: Int, format: OSType)?
    private var turn: ScreenShape.Turn = .none

    func rotate(_ source: CVPixelBuffer, _ turn: ScreenShape.Turn) -> CVPixelBuffer? {
        guard turn != .none else { return source }
        if session == nil {
            var made: VTPixelRotationSession?
            guard VTPixelRotationSessionCreate(kCFAllocatorDefault, &made) == noErr,
                  let made else { return nil }
            session = made
            self.turn = .none
        }
        guard let session else { return nil }
        if turn != self.turn {
            let angle = turn == .clockwise ? kVTRotation_CW90 : kVTRotation_CCW90
            guard VTSessionSetProperty(session, key: kVTPixelRotationPropertyKey_Rotation, value: angle) == noErr
            else { return nil }
            self.turn = turn
        }
        let width = CVPixelBufferGetHeight(source)
        let height = CVPixelBufferGetWidth(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        if poolKey.map({ $0 != (width, height, format) }) ?? true {
            pool = nil
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            let poolAttributes: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 2]
            var made: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary,
                                          attributes as CFDictionary, &made) == kCVReturnSuccess else { return nil }
            pool = made
            poolKey = (width, height, format)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        // Three at most: past that the encoder is behind, and the frame is dropped rather than memory taken.
        let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: 3] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, aux, &out)
                == kCVReturnSuccess, let out else { return nil }
        guard VTPixelRotationSessionRotateImage(session, source, out) == noErr
        else { return nil }
        return out
    }

    /// Upright again: the pool's memory goes back.
    func release() {
        if let pool { CVPixelBufferPoolFlush(pool, .excessBuffers) }
        pool = nil
        poolKey = nil
        if let session { VTPixelRotationSessionInvalidate(session) }
        session = nil
    }

    /// The EXIF orientation ReplayKit attached (RPVideoSampleOrientationKey), on the buffer or its sample.
    static func exifOrientation(of sampleBuffer: CMSampleBuffer) -> UInt32? {
        if let value = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString,
                                       attachmentModeOut: nil), let raw = parseOrientation(value) {
            return raw
        }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) else {
            return nil
        }
        for case let dict as NSDictionary in attachments as NSArray {
            guard let value = dict[RPVideoSampleOrientationKey] else { continue }
            if let raw = parseOrientation(value) { return raw }
        }
        return nil
    }

    private static func parseOrientation(_ value: Any) -> UInt32? {
        if let number = value as? NSNumber { return number.uint32Value }
        if let string = value as? String { return UInt32(string) }
        return nil
    }
}
