// VideoToolbox encoder for H.264 and HEVC, plus the AVCC -> Annex-B conversion the receiver needs:
// parameter sets live in the format description, so they must be stamped in front of every IRAP.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import CoreVideo
import Foundation
import LuchProto
import VideoToolbox

public enum VideoCodec: String, CaseIterable {
    case h264 = "video/avc"
    case hevc = "video/hevc"

    public var cmType: CMVideoCodecType {
        switch self {
        case .h264: return CMVideoCodecType(kCMVideoCodecType_H264)
        case .hevc: return CMVideoCodecType(kCMVideoCodecType_HEVC)
        }
    }

    public var label: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }

    /// HEVC NAL unit type lives in the top 6 bits of the first header byte; H.264 in the low 5.
    public func nalType(_ nal: Data) -> UInt8? {
        guard let first = nal.first else { return nil }
        switch self {
        case .h264: return first & 0x1f
        case .hevc: return (first >> 1) & 0x3f
        }
    }

    public func isIRAP(_ nal: Data) -> Bool {
        guard let type = nalType(nal) else { return false }
        switch self {
        case .h264: return type == 5
        // BLA_W_LP 16 ... CRA 21; IDR_W_RADL 19 and IDR_N_LP 20 are what VideoToolbox emits.
        case .hevc: return (16...21).contains(type)
        }
    }
}

public enum VideoProfile: String {
    case baseline, main, high
}

/// Which encoder VideoToolbox is asked for; a session tries its list in order until one opens.
public enum EncoderMode: String, CaseIterable, Sendable {
    /// The real-time encoder Apple made for video calls: low-latency rate control, hardware only. Measured on an M5
    /// Pro it takes longer per frame than the plain hardware encoder (HEVC 1080p 5.5 ms against 2.9, 4K 15.3 against
    /// 8.6: EncoderLatencyTests), so it is not the default; it may still give steadier frame sizes.
    case lowLatency = "low-latency"
    /// The hardware encoder with the usual rate control.
    case hardware
    /// Whatever VideoToolbox picks, software included.
    case any
    /// Apple's software encoder: the last rung of a show's ladder, when no hardware encoder will go on.
    case software

    /// The default order: the hardware encoder, else anything.
    public static let standard: [EncoderMode] = [.hardware, .any]

    var specification: CFDictionary? {
        switch self {
        case .lowLatency:
            return [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
                    kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        case .hardware:
            return [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        case .any:
            return nil
        case .software:
            return [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: false] as CFDictionary
        }
    }
}

public final class VideoEncoder {
    /// Called with one Annex-B access unit: (data, isIRAP, pts).
    public var onPacket: ((Data, Bool, CMTime) -> Void)?
    /// Called once when the session breaks (EncoderHealth), with why; nothing goes in or out after it. Unset, a broken
    /// session is fed on.
    public var onBroken: ((String) -> Void)?

    public let codec: VideoCodec
    /// The colour written into the stream (VUI): SDR BT.709 unless HDR was chosen (StreamColor.choose).
    public let color: StreamColor
    /// The encoder that opened (the first of the modes asked for that did).
    public private(set) var mode: EncoderMode = .any
    private let width: Int
    private let height: Int
    private var session: VTCompressionSession?
    private var paramSets: [Data] = []
    private var nalLengthSize: Int32 = 4
    private var packets = 0
    /// Whether the session encodes in software (asked for, or what `.any` opened).
    private var software = false
    /// When each frame given to the session and not yet out went in, oldest first (under `healthLock`; it gives them
    /// back in order: no reordering).
    private var inFlight: [TimeInterval] = []
    /// Whether frames given to it less than `within` ago have not come out yet: a slow encoder (in software, on a
    /// busy Mac) still holds pictures captured earlier, and anything sent meanwhile stamped "now" would put them back
    /// in time. One held longer is taken for stuck, not slow.
    public func holdsFrames(within: TimeInterval) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return healthLock.withLock { inFlight.first.map { now - $0 < within } ?? false }
    }
    private var health = EncoderHealth()
    private let healthLock = NSLock()
    /// After how many frames out the test switch breaks this encoder (EncoderFault).
    private var breaksAfter: Int?

    /// The encoder's name in logs and `sender_stats`, FFmpeg's way: hevc_videotoolbox, h264_videotoolbox_sw.
    public static func name(_ codec: VideoCodec, _ mode: EncoderMode) -> String {
        (codec == .hevc ? "hevc_videotoolbox" : "h264_videotoolbox") + (mode == .software ? "_sw" : "")
    }

    public var name: String { Self.name(codec, mode) }

    /// Whether a frame came out yet: a failure before that is a refusal at the start, after it a break mid-show.
    public var started: Bool { healthLock.withLock { packets > 0 } }

    /// Why this session broke, once it did and someone steps down from it (onBroken); nil while it is fed.
    public var broken: String? { healthLock.withLock { health.broken } }

    /// Is there a hardware (or any) encoder for this codec at this size on this machine?
    public static func supports(_ codec: VideoCodec, width: Int, height: Int) -> Bool {
        var encoderID: CFString?
        var properties: CFDictionary?
        let status = VTCopySupportedPropertyDictionaryForEncoder(
            width: Int32(width), height: Int32(height), codecType: codec.cmType,
            encoderSpecification: nil, encoderIDOut: &encoderID, supportedPropertiesOut: &properties)
        return status == noErr
    }

    /// Is one of VideoToolbox's encoders for this codec type a hardware one? Apple silicon (M5 included) has none
    /// for AV1: it decodes AV1 in hardware but `VTCompressionSessionCreate` finds no AV1 encoder at all.
    public static func hasHardwareEncoder(_ type: CMVideoCodecType) -> Bool {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let encoders = list as? [[String: Any]] else { return false }
        return encoders.contains { entry in
            (entry[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == type
                && (entry[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool ?? false)
        }
    }

    /// Hardware decode for this codec on this machine (AV1 on M4 is decode-only, VP9 is software).
    public static func hardwareDecodeSupported(_ codec: VideoCodec) -> Bool {
        VTIsHardwareDecodeSupported(codec.cmType)
    }

    /// Does this Mac encode `codec` in 10 bits in hardware (HEVC Main10 on Apple silicon)? A session is opened and
    /// prepared with the profile to find out.
    public static func supportsTenBit(_ codec: VideoCodec) -> Bool {
        guard codec == .hevc else { return false }
        return tenBitHEVC
    }

    private static let tenBitHEVC: Bool = {
        let spec = EncoderMode.hardware.specification
        guard let session = open(codec: .hevc, width: 1920, height: 1080, attrs: [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange] as CFDictionary,
            spec: spec) else { return false }
        defer { VTCompressionSessionInvalidate(session) }
        return VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                    value: kVTProfileLevel_HEVC_Main10_AutoLevel) == noErr
            && VTCompressionSessionPrepareToEncodeFrames(session) == noErr
    }()

    public init?(codec: VideoCodec, width: Int, height: Int, fps: Int, kbps: Int, profile: VideoProfile? = nil,
                 modes: [EncoderMode] = EncoderMode.standard, color: StreamColor = .sdr,
                 fault: EncoderFault? = nil) {
        self.codec = codec
        self.width = width
        self.height = height
        // 10 bits only in HEVC (Main10); H.264 stays 8-bit BT.709 whatever was asked.
        self.color = codec == .hevc || !color.isHDR ? color : .sdr

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: self.color.pixelFormat,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]

        for m in modes {
            if let fault, fault.refuses(codec, Self.name(codec, m)) {
                log("encoder: \(codec.label) \(m.rawValue) refused by LUCH_ENCODER, trying the next")
                continue
            }
            guard let made = Self.open(codec: codec, width: width, height: height, attrs: attrs as CFDictionary,
                                       spec: m.specification) else {
                log("encoder: \(codec.label) \(m.rawValue) did not open, trying the next")
                continue
            }
            session = made
            mode = m
            if configure(fps: fps, kbps: kbps, profile: profile) { break }
            VTCompressionSessionInvalidate(made)
            session = nil
            log("encoder: \(codec.label) \(m.rawValue) would not prepare, trying the next")
        }
        guard let opened = session else { return nil }
        // What opened, not what was asked: `.any` opens the software encoder on a Mac without one in hardware.
        software = mode == .software || !Self.usesHardware(opened)
        health = EncoderHealth(software: software)
        breaksAfter = fault?.breaks(codec, name)
        log("encoder: \(codec.label) \(mode.rawValue) encoder \(encoderID ?? "?")")
    }

    /// Whether the session encodes in hardware (false when it cannot say).
    private static func usesHardware(_ session: VTCompressionSession) -> Bool {
        var value: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &value) {
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: kCFAllocatorDefault, valueOut: UnsafeMutableRawPointer($0))
        }
        return status == noErr && (value as? Bool) == true
    }

    private static func open(codec: VideoCodec, width: Int, height: Int, attrs: CFDictionary,
                             spec: CFDictionary?) -> VTCompressionSession? {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width), height: Int32(height),
            codecType: codec.cmType,
            encoderSpecification: spec,
            imageBufferAttributes: attrs,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created)
        if status != noErr { log("encoder: VTCompressionSessionCreate(\(codec.label)) failed: \(status)") }
        return status == noErr ? created : nil
    }

    /// The name VideoToolbox gives the encoder in use (com.apple.videotoolbox.videoencoder....).
    public var encoderID: String? {
        guard let session else { return nil }
        var value: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &value) {
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_EncoderID,
                                  allocator: kCFAllocatorDefault, valueOut: UnsafeMutableRawPointer($0))
        }
        return status == noErr ? value as? String : nil
    }

    /// The low-latency settings; false when the session will not prepare with them.
    private func configure(fps: Int, kbps: Int, profile: VideoProfile?) -> Bool {
        guard let session else { return false }
        // Sunshine-style low-latency settings, as close as VideoToolbox exposes them.
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 600 as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 600 as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        set(kVTCompressionPropertyKey_AverageBitRate, (kbps * 1000) as CFNumber)
        // [bytes per second, seconds]; VideoToolbox has no one-frame VBV, this is the closest control.
        let second: [NSNumber] = [NSNumber(value: kbps * 125), 1]
        // Tried (Try.framecap): three frames' bytes in three frames' time as well, as luch-kms holds its encoder.
        let three = 3.0 / Double(max(1, fps))
        let short: [NSNumber] = [NSNumber(value: Int(Double(kbps * 125) * three)), NSNumber(value: three)]
        set(kVTCompressionPropertyKey_DataRateLimits, (Try.framecap.on ? second + short : second) as CFArray)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        // The colour said in the stream's VUI, never left to the receiver's guess (PROTOCOL.md 4, start.video.color).
        set(kVTCompressionPropertyKey_ColorPrimaries, color.vtPrimaries)
        set(kVTCompressionPropertyKey_TransferFunction, color.vtTransfer)
        set(kVTCompressionPropertyKey_YCbCrMatrix, color.vtMatrix)

        switch codec {
        case .h264:
            set(kVTCompressionPropertyKey_AllowOpenGOP, kCFBooleanFalse)
            let level: CFString
            switch profile ?? .high {
            // Constrained Baseline: what Miracast sinks ask for, and Baseline as VideoToolbox encodes it anyway.
            case .baseline: level = kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel
            case .main: level = kVTProfileLevel_H264_Main_AutoLevel
            case .high: level = kVTProfileLevel_H264_High_AutoLevel
            }
            set(kVTCompressionPropertyKey_ProfileLevel, level)
            log("encoder: H.264 \(profile?.rawValue ?? "high") \(width)x\(height)@\(fps) \(kbps) kbps")
        case .hevc:
            let tenBit = color.bits == 10
            set(kVTCompressionPropertyKey_ProfileLevel,
                tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
            if color.isHDR {
                // HDR10's mastering display SEI, the same display the start's hdr_meta says.
                set(kVTCompressionPropertyKey_HDRMetadataInsertionMode, kVTHDRMetadataInsertionMode_Auto)
                if let mdcv = color.masteringDisplay {
                    set(kVTCompressionPropertyKey_MasteringDisplayColorVolume, mdcv as CFData)
                }
            }
            log("encoder: HEVC \(tenBit ? "main10" : "main") \(width)x\(height)@\(fps) \(kbps) kbps, \(color)")
        }

        let prepared = VTCompressionSessionPrepareToEncodeFrames(session)
        if prepared != noErr {
            log("encoder: prepare failed: \(prepared)")
            return false
        }
        return true
    }


    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    private func set(_ key: CFString, _ value: CFTypeRef?) {
        guard let session, let value else { return }
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr {
            log("encoder: set \(key) failed: \(status)")
        }
    }

    public func encode(_ buffer: CVPixelBuffer, pts: CMTime, forceIDR: Bool) {
        guard let session else { return }
        let (fed, faulty) = healthLock.withLock { () -> (String?, Bool) in
            guard health.broken == nil else { return (nil, true) }
            return (health.fed(at: ProcessInfo.processInfo.systemUptime), breaksAfter.map { packets >= $0 } ?? false)
        }
        if let fed {
            broke(fed)
            // Fed on when nobody steps down: this frame too (it may carry the keyframe asked for).
            if onBroken != nil { return }
        }
        if faulty {
            // The test switch: as if the session had been invalidated under it (a GPU reset).
            return failed(kVTInvalidSessionErr)
        }
        var props: [CFString: Any] = [:]
        if forceIDR {
            props[kVTEncodeFrameOptionKey_ForceKeyFrame] = true
        }
        var flagsOut = VTEncodeInfoFlags()
        healthLock.withLock { inFlight.append(ProcessInfo.processInfo.systemUptime) }
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props.isEmpty ? nil : (props as CFDictionary), infoFlagsOut: &flagsOut
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            // Out once it is handed on (emit): until then a repeat would still go ahead of it.
            defer { self.healthLock.withLock { if !self.inFlight.isEmpty { self.inFlight.removeFirst() } } }
            guard status == noErr else { return self.failed(status) }
            self.healthLock.withLock { self.health.answered() }
            if let sampleBuffer { self.emit(sampleBuffer) }
        }
        if status != noErr {
            // Refused: no callback comes for it.
            healthLock.withLock { if !inFlight.isEmpty { inFlight.removeLast() } }
            failed(status)
        }
    }

    /// Broken for `why` found outside it (FirstFrame): the show steps down from it as from one that broke by itself.
    public func giveUp(_ why: String) {
        guard let why = healthLock.withLock({ health.breakNow(why) }) else { return }
        broke(why)
    }

    /// A frame failed: said, and the end of this session when it shows it broke.
    private func failed(_ status: OSStatus) {
        guard let why = healthLock.withLock({ health.failed(status) }) else {
            if healthLock.withLock({ health.broken == nil }) { log("encoder: \(name) encode failed: \(status)") }
            return
        }
        broke(why)
    }

    private func broke(_ why: String) {
        // Nobody steps down from it (a TV's mirror, a group): every next frame is tried, as before the ladder, never
        // a picture frozen for good with the show still on.
        guard let onBroken else {
            log("encoder: \(name) encode failed: \(why)")
            healthLock.withLock { health = EncoderHealth(software: software) }
            return
        }
        logFailure("encoder", "\(name) broke: \(why)")
        onBroken(why)
    }

    private func emit(_ sampleBuffer: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        if paramSets.isEmpty {
            extractParameterSets(format)
        }
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return }
        var avcc = Data(count: length)
        let copyStatus = avcc.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            log("encoder: block copy failed: \(copyStatus)")
            return
        }

        // VideoToolbox does not always attach kCMSampleAttachmentKey_NotSync, so take the truth from the
        // bitstream itself: an access unit that contains an IRAP NAL is a key frame.
        var nals = Self.nalUnits(avcc, nalLengthSize: nalLengthSize)
        // An SPS in the access unit itself gets the same low-delay VUI as the ones from the format description.
        if codec == .h264 {
            nals = nals.map { nal in H264.lowDelaySPS([UInt8](nal)).map { Data($0) } ?? nal }
        }
        let isIRAP = nals.contains { codec.isIRAP($0) }
        // HDR10: each key frame says its mastering display (the start's hdr_meta) in a prefix SEI of our own: the
        // hardware encoder writes none for a live source, whatever it is told.
        if isIRAP, let sei = Self.masteringSEI(color) {
            nals.insert(sei, at: nals.firstIndex { codec.isIRAP($0) } ?? 0)
        }
        let annexB = Self.annexB(nals: nals, paramSets: paramSets, isIDR: isIRAP)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        healthLock.withLock { packets += 1 }
        if isIRAP {
            log("encoder: \(codec.label) key frame #\(packets) \(annexB.count) bytes, parameter sets \(paramSets.count)")
        }
        onPacket?(annexB, isIRAP, pts)
    }

    private func extractParameterSets(_ format: CMFormatDescription) {
        var count = 0
        let first: OSStatus
        switch codec {
        case .h264:
            first = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLengthSize)
        case .hevc:
            first = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLengthSize)
        }
        guard first == noErr, count > 0 else {
            log("encoder: no \(codec.label) parameter sets (\(first))")
            return
        }
        for i in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status: OSStatus
            switch codec {
            case .h264:
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: i, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            case .hevc:
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: i, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            }
            if status == noErr, let pointer, size > 0 {
                var ps = [UInt8](UnsafeBufferPointer(start: pointer, count: size))
                // VideoToolbox's SPS has no VUI: a decoder may then hold pictures back for reordering that never
                // comes. It is told there is none (luch-proto's h264.rs does the same for luchd).
                if codec == .h264, let low = H264.lowDelaySPS(ps) {
                    log("encoder: H.264 SPS told: no reordering, \(H264.readSPS(low)?.restriction?.buffering ?? 0) "
                        + "pictures buffered")
                    ps = low
                }
                paramSets.append(Data(ps))
            }
        }
        log("encoder: \(codec.label) parameter sets: \(paramSets.map { $0.count }) bytes, NAL length size \(nalLengthSize)")
    }

    /// HEVC's prefix SEI NAL (type 39) with one mastering_display_colour_volume message (payload 137, ISO/IEC
    /// 23008-2 D.2.28), emulation prevention bytes put in; nil but for HDR10.
    public static func masteringSEI(_ color: StreamColor) -> Data? {
        guard let mdcv = color.masteringDisplay else { return nil }
        let rbsp = [UInt8(137), UInt8(mdcv.count)] + [UInt8](mdcv) + [0x80]
        var out: [UInt8] = [0x4E, 0x01]   // nal_unit_type 39, layer 0, temporal id 1
        var zeros = 0
        for b in rbsp {
            if zeros >= 2, b <= 3 { out.append(3); zeros = 0 }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return Data(out)
    }

    /// Splits a length-prefixed (AVCC) buffer into raw NAL units.
    public static func nalUnits(_ avcc: Data, nalLengthSize: Int32) -> [Data] {
        let prefix = max(1, Int(nalLengthSize))
        let bytes = [UInt8](avcc)
        var out: [Data] = []
        var i = 0
        while i + prefix <= bytes.count {
            var length = 0
            for k in 0..<prefix {
                length = (length << 8) | Int(bytes[i + k])
            }
            i += prefix
            guard length > 0, i + length <= bytes.count else { break }
            out.append(Data(bytes[i..<(i + length)]))
            i += length
        }
        return out
    }

    /// Writes Annex-B start codes and prepends the parameter sets before an IRAP (the receiver
    /// configures its decoder without csd-0, so VPS/SPS/PPS or SPS/PPS must travel in-band).
    public static func annexB(nals: [Data], paramSets: [Data], isIDR: Bool) -> Data {
        let startCode: [UInt8] = [0, 0, 0, 1]
        var out = Data(capacity: 64 + nals.reduce(0) { $0 + $1.count + 4 })
        if isIDR {
            for ps in paramSets {
                out.append(contentsOf: startCode)
                out.append(ps)
            }
        }
        for nal in nals where !nal.isEmpty {
            out.append(contentsOf: startCode)
            out.append(nal)
        }
        return out
    }

    public static func annexB(_ avcc: Data, nalLengthSize: Int32, paramSets: [Data], isIDR: Bool) -> Data {
        annexB(nals: nalUnits(avcc, nalLengthSize: nalLengthSize), paramSets: paramSets, isIDR: isIDR)
    }

    public var parameterSetCount: Int { paramSets.count }
}
