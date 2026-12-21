// VideoToolbox on the phone: ReplayKit gives pixel buffers, the wire wants Annex-B with the
// parameter sets in front of every IRAP, exactly like the Mac sender writes it.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import CoreVideo
import Foundation
import LuchProto
import VideoToolbox

/// The capture thread owns it and VideoToolbox calls back on its own queue; nothing else touches it.
final class ScreenEncoder: @unchecked Sendable {
    /// The codec agreed with the receiver; a session that will not start falls back to the other.
    enum Codec { case hevc, avc }

    /// (annex-b frame, pts in microseconds, isKeyframe)
    var onFrame: (([UInt8], UInt32, Bool) -> Void)?
    var onKeyframeRequest: (() -> Void)?
    /// Called once, with the first frame's size, so the app can show that media really flows.
    var onFirstFrame: ((Int) -> Void)?
    /// An encode call was refused (a changed capture size, a codec failure): the extension says so and rebuilds.
    var onEncodeError: ((OSStatus) -> Void)?
    private var reportedFirstFrame = false

    private var session: VTCompressionSession?
    private var parameterSets: [UInt8] = []
    private let width: Int
    private let height: Int
    /// What it really encodes: the agreed codec, or the other one when that would not start here.
    private(set) var codec: Codec

    init?(width: Int, height: Int, fps: Int, bitrate: Int, codec: Codec = .hevc) {
        self.width = width
        self.height = height
        self.codec = codec
        if let session = Self.make(width: width, height: height, codec: codec) {
            self.session = session
            configure(
                session, codec: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                fps: fps, bitrate: bitrate)
            return
        }
        // The agreed codec will not start here: try the other family rather than send nothing.
        let other: Codec = codec == .hevc ? .avc : .hevc
        guard let session = Self.make(width: width, height: height, codec: other) else { return nil }
        self.session = session
        self.codec = other
        configure(
            session, codec: other == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            fps: fps, bitrate: bitrate)
    }

    private static func make(width: Int, height: Int, codec: Codec) -> VTCompressionSession? {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session)
        guard status == noErr else { return nil }
        return session
    }

    private func configure(
        _ session: VTCompressionSession, codec: CMVideoCodecType, fps: Int, bitrate: Int
    ) {
        // The profile has to match the codec: an HEVC profile on an H.264 session makes the encoder
        // reject every frame, which looks like a receiver that never gets a picture.
        let profile: CFString = codec == kCMVideoCodecType_HEVC
            ? kVTProfileLevel_HEVC_Main_AutoLevel as CFString
            : kVTProfileLevel_H264_Main_AutoLevel as CFString
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fps as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    /// `keyframe`: the receiver lost a frame and asked for a fresh IDR (its `keyframe` message).
    func encode(_ pixelBuffer: CVPixelBuffer, ptsUS: UInt32, keyframe: Bool = false) {
        guard let session else { return }
        let pts = CMTime(value: CMTimeValue(ptsUS), timescale: 1_000_000)
        var flags: VTEncodeInfoFlags = []
        let properties = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: properties, infoFlagsOut: &flags
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            guard status == noErr, let sampleBuffer else {
                if status != noErr { self.onEncodeError?(status) }
                return
            }
            self.handle(sampleBuffer)
        }
        if status != noErr { onEncodeError?(status) }
    }

    /// The rate frames now come at (the extension's auto divisor stepped): the rate control follows.
    func setFrameRate(_ fps: Int) {
        guard let session else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
    }

    func invalidate() {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
    }

    private func handle(_ sampleBuffer: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
        var keyframe = true
        if let attachments, CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
            let value = CFDictionaryGetValue(
                dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque())
            keyframe = value == nil
        }
        if keyframe || parameterSets.isEmpty {
            parameterSets = Self.parameterSets(from: format)
        }
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(
            dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
            dataPointerOut: &pointer)
        guard let pointer, length > 0 else { return }
        var out = parameterSets
        var offset = 0
        let bytes = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
        while offset + 4 <= length {
            let size =
                Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8
                | Int(bytes[offset + 3])
            offset += 4
            guard size > 0, offset + size <= length else { break }
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(contentsOf: UnsafeBufferPointer(start: bytes + offset, count: size))
            offset += size
        }
        let seconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let ptsUS = seconds.isFinite && seconds > 0
            ? UInt32(min(Double(UInt32.max), seconds * 1_000_000)) : 0
        if !reportedFirstFrame {
            reportedFirstFrame = true
            onFirstFrame?(out.count)
        }
        onFrame?(out, ptsUS, keyframe)
    }

    private static func parameterSets(from format: CMFormatDescription) -> [UInt8] {
        var out: [UInt8] = []
        let count = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC
            ? hevcParameterSetCount(format) : h264ParameterSetCount(format)
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            var headerLength: Int32 = 0
            let status: OSStatus
            if CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC {
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: &headerLength)
            } else {
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: &headerLength)
            }
            guard status == noErr, let pointer else { continue }
            out.append(contentsOf: [0, 0, 0, 1])
            let ps = [UInt8](UnsafeBufferPointer(start: pointer, count: size))
            // VideoToolbox's H.264 SPS has no VUI: the receiver is told there is no reordering (LuchProto's H264).
            out.append(contentsOf: H264.lowDelaySPS(ps) ?? ps)
        }
        return out
    }

    private static func h264ParameterSetCount(_ format: CMFormatDescription) -> Int {
        var count = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        return count
    }

    private static func hevcParameterSetCount(_ format: CMFormatDescription) -> Int {
        var count = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        return count
    }
}
