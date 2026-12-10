// ScreenCaptureKit capture: 1920x1080@60 NV12 video-range buffers straight into VideoToolbox, system
// audio in float PCM for the Opus pipe, cursor drawn in.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreMedia
import CoreVideo
import Foundation
import LuchProto
import ScreenCaptureKit

/// ScreenCaptureKit hands these out as one immutable snapshot per call and the session keeps it;
/// Swift 6 cannot see that for an imported class, so the conformance is unchecked and documented.
extension SCShareableContent: @retroactive @unchecked Sendable {}

public enum FitMode: String, CaseIterable {
    /// Crop the source to the target aspect: one GPU transform, no black bars, fewer pixels.
    case crop
    /// Fit the source into the target with black bars.
    case letterbox
    /// Stretch the source to the target (what a naive 16:9 request does).
    case stretch
}

/// `@unchecked Sendable`: its mutable state is touched only from its own serial queues and the
/// ScreenCaptureKit callbacks that feed them; `start`/`stop` are called once per session.
public final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    public var onAudio: ((CMSampleBuffer) -> Void)?
    public var onStop: ((String) -> Void)?

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "luch.capture", qos: .userInteractive)
    // Audio must not wait behind a 1080p60 encode: its own queue keeps 5 ms frames evenly spaced.
    private let audioQueue = DispatchQueue(label: "luch.capture.audio", qos: .userInteractive)
    private var frames = 0
    private var audioBuffers = 0

    /// What the frame shows, for the receiver's input (PROTOCOL.md 4i): a part of the desktop in global points
    /// (fitted with bars or not), or a window, which may move.
    public enum Shown {
        case area(CGRect, letterboxed: Bool)
        case window(CGWindowID)
    }

    public private(set) var shown: Shown?
    /// The display captured (nil for a window): whether it sleeps says screen_off (CaptureShows).
    public private(set) var displayID: CGDirectDisplayID?

    /// Runs `work` on the queue frames are delivered on: what feeds the encoder from elsewhere (a nudge) goes in line
    /// with them, never at the same time.
    public func perform(_ work: @escaping () -> Void) {
        queue.async(execute: work)
    }

    /// `windowID`: that window alone, fitted into the frame with bars. `displayID`: that display (a virtual screen),
    /// waited for as it comes up: the first time for a TV, macOS asks whether to extend the desktop onto it or mirror
    /// this one, and shows it only once that is answered. Else `displayIndex`.
    /// `tvScreen`: `displayID` is the TV's own virtual screen, not one of this Mac's, which is what a failure says.
    public func start(displayIndex: Int?, displayID: CGDirectDisplayID? = nil, tvScreen: Bool = false,
                      windowID: CGWindowID? = nil,
                      width: Int, height: Int, fps: Int, audio: Bool, fit: FitMode = .crop,
                      color: StreamColor = .sdr) async throws {
        var content = try await Self.shareableContent()
        if let windowID {
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw CaptureError.noWindow
            }
            log("capture: window \(windowID) (\(window.owningApplication?.applicationName ?? "?")) -> \(width)x\(height)@\(fps)")
            let config = Self.configuration(width: width, height: height, fps: fps, audio: audio, color: color)
            config.scalesToFit = true
            config.preservesAspectRatio = true
            try await begin(SCContentFilter(desktopIndependentWindow: window), config, audio: audio)
            shown = .window(windowID)
            return
        }
        if let id = displayID {
            if !content.displays.contains(where: { $0.displayID == id }) {
                log("capture: waiting for screen \(id) (macOS may ask: Extend or Mirror)")
            }
            for _ in 0..<600 where !content.displays.contains(where: { $0.displayID == id }) {
                try await Task.sleep(nanoseconds: 100_000_000)
                content = try await Self.shareableContent()
            }
        }
        // ScreenCaptureKit lists no screen at all: this Mac is locked, asleep, or its lid closed with none attached.
        guard !content.displays.isEmpty else { throw CaptureError.noDisplays }
        let displays = content.displays
        let display: SCDisplay
        if let id = displayID {
            // Not there after the minute. The TV's virtual screen: macOS's Extend/Mirror question was not answered,
            // or Mirror was chosen (no screen of its own then). One of this Mac's: it was unplugged.
            guard let d = displays.first(where: { $0.displayID == id }) else {
                throw tvScreen ? CaptureError.tvScreenNotUp : CaptureError.displayGone
            }
            display = d
        } else if let index = displayIndex {
            guard index >= 0 && index < displays.count else { throw CaptureError.badDisplay(index, displays.count) }
            display = displays[index]
        } else {
            let mainID = CGMainDisplayID()
            display = displays.first(where: { $0.displayID == mainID }) ?? displays[0]
        }
        log("capture: display \(display.displayID) \(display.width)x\(display.height) -> \(width)x\(height)@\(fps) audio=\(audio)")

        let config = Self.configuration(width: width, height: height, fps: fps, audio: audio, color: color)
        let bounds = CGDisplayBounds(display.displayID)
        self.displayID = display.displayID
        shown = .area(bounds, letterboxed: fit == .letterbox)
        switch fit {
        case .crop:
            // Crop to the target aspect at the source, then scale: a single uniform transform and
            // no wasted letterbox pixels in the encoder.
            let targetAspect = Double(width) / Double(height)
            if let screen = Self.screen(for: display.displayID) {
                let frame = screen.frame
                let sourceAspect = frame.width / frame.height
                var rect = CGRect(origin: .zero, size: frame.size)
                if sourceAspect > targetAspect + 0.001 {
                    let w = frame.height * targetAspect
                    rect = CGRect(x: (frame.width - w) / 2, y: 0, width: w, height: frame.height)
                } else if sourceAspect < targetAspect - 0.001 {
                    let h = frame.width / targetAspect
                    rect = CGRect(x: 0, y: (frame.height - h) / 2, width: frame.width, height: h)
                }
                config.sourceRect = rect
                config.scalesToFit = false
                shown = .area(rect.offsetBy(dx: bounds.minX, dy: bounds.minY), letterboxed: false)
                log(String(format: "capture: crop %.0fx%.0f at (%.0f,%.0f) -> %dx%d",
                           rect.width, rect.height, rect.origin.x, rect.origin.y, width, height))
            }
        case .letterbox:
            if #available(macOS 14.0, *) { config.scalesToFit = true }
        case .stretch:
            config.scalesToFit = false
        }

        try await begin(SCContentFilter(display: display, excludingWindows: []), config, audio: audio)
    }

    /// The transfers this screen can be captured in for an HDR picture (StreamColor.choose's `screen`): ["pq"] for
    /// one of this Mac's screens that shows more than SDR white (an XDR or HDR display) on macOS 15+ with Apple
    /// silicon, where ScreenCaptureKit captures HDR (macOS 26: Apple's HDR10 preset); [] otherwise (a TV's virtual screen, an SDR display, Intel).
    public static func hdrTransfers(displayID: CGDirectDisplayID?) -> [String] {
        #if arch(arm64)
        guard #available(macOS 15.0, *) else { return [] }
        let id = displayID ?? CGMainDisplayID()
        // The HDR10 capture is Apple's own recording preset (macOS 26): its matrix and colour space are known to be
        // taken. Before it, SDR.
        guard #available(macOS 26.0, *), let screen = screen(for: id),
              showsHDR(potential: Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue),
                       reference: Double(screen.maximumReferenceExtendedDynamicRangeColorComponentValue)) else {
            return []
        }
        return ["pq"]
        #else
        return []
        #endif
    }

    /// A screen that really shows HDR: an XDR or HDR display, whose EDR headroom is 4 or more (an XDR panel says 16),
    /// or one rendering in reference mode. An SDR panel also has some headroom when its brightness is below its
    /// maximum, which is no HDR.
    public static func showsHDR(potential: Double, reference: Double) -> Bool {
        reference > 1 || potential >= 4
    }

    /// `color`: SDR is the system's own SDR rendering of the screen (an XDR screen's HDR brought down to SDR white
    /// by macOS) in sRGB, converted with BT.709; HDR is ScreenCaptureKit's HDR capture for any HDR display, 10-bit
    /// 4:2:0 in BT.2100 PQ (or HLG) with the BT.2020 matrix, what HEVC Main10 takes as it is.
    public static func configuration(width: Int, height: Int, fps: Int, audio: Bool,
                              color: StreamColor = .sdr) -> SCStreamConfiguration {
        let config: SCStreamConfiguration
        if color.transfer == "pq", #available(macOS 26.0, *) {
            // Apple's HDR10 recording preset: 10-bit 4:2:0, BT.2100 PQ, the BT.2020 matrix, SDR white kept at its level.
            config = SCStreamConfiguration(preset: .captureHDRRecordingPreservedSDRHDR10)
        } else {
            config = SCStreamConfiguration()
            if color.isHDR, #available(macOS 15.0, *) {
                config.captureDynamicRange = .hdrCanonicalDisplay
            }
            config.pixelFormat = color.pixelFormat
            config.colorSpaceName = color.captureColorSpace
            config.colorMatrix = color.captureMatrix
        }
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        // 3, not 2: the last frame is kept while mirroring (Engine: given again to a new encoder on a still screen, and
        // as a nudge), which would leave one surface to the capture.
        config.queueDepth = 3
        config.showsCursor = true
        config.capturesAudio = audio
        if audio {
            config.sampleRate = 48_000
            config.channelCount = 2
            // Do not feed our own playback back into the stream (the receiver may echo).
            if #available(macOS 13.0, *) { config.excludesCurrentProcessAudio = true }
        }
        return config
    }

    private func begin(_ filter: SCContentFilter, _ config: SCStreamConfiguration, audio: Bool) async throws {
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if audio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }
        do {
            try await stream.startCapture()
        } catch {
            throw CaptureError.said(error)
        }
        self.stream = stream
        log("capture: started")
    }

    public func stop() async {
        guard let stream else { return }
        self.stream = nil
        do {
            try await stream.stopCapture()
            log("capture: stopped after \(frames) frames, \(audioBuffers) audio buffers")
        } catch {
            log("capture: stop: \(error.localizedDescription)")
        }
    }

    private static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
    }

    private static func shareableContent() async throws -> SCShareableContent {
        try await withCheckedThrowingContinuation { cont in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
                if let error {
                    cont.resume(throwing: CaptureError.said(error))
                } else if let content {
                    cont.resume(returning: content)
                } else {
                    cont.resume(throwing: CaptureError.noContent)
                }
            }
        }
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard sampleBuffer.isValid, isComplete(sampleBuffer),
                  let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            frames += 1
            noteDelivery(sampleBuffer)
            onFrame?(buffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        case .audio:
            guard sampleBuffer.isValid else { return }
            audioBuffers += 1
            onAudio?(sampleBuffer)
        default:
            break
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let error = CaptureError.said(error)
        log("capture: stream stopped: \(error.localizedDescription)")
        onStop?(error.localizedDescription)
    }

    private var delays: [Double] = []
    private static let tick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e6
    }()

    /// How long after a frame was on the screen it reaches us (its displayTime against now): what capture costs
    /// before anything of ours runs, which host_ms does not see. The median every 2 s or so.
    private func noteDelivery(_ sampleBuffer: CMSampleBuffer) {
        guard let raw = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let value = raw.first?[.displayTime] else {
            if delays.isEmpty, frames == 5 {
                let keys = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[AnyHashable: Any]])?
                    .first.map { $0.map { "\($0.key)=\(type(of: $0.value))" } } ?? []
                log("capture: no displayTime; attachments: \(keys)")
            }
            return
        }
        let shown = (value as? NSNumber)?.uint64Value ?? (value as? UInt64) ?? 0
        guard shown > 0 else { return }
        let now = mach_absolute_time()
        guard now > shown else { return }
        delays.append(Double(now - shown) * Self.tick)
        if delays.count >= 120 {
            let sorted = delays.sorted()
            log(String(format: "capture: a frame reaches us %.1f ms after it was on the screen (median, p90 %.1f)",
                       sorted[sorted.count / 2], sorted[sorted.count * 9 / 10]))
            delays.removeAll(keepingCapacity: true)
        }
    }

    /// ScreenCaptureKit also delivers "idle" frames (nothing changed): those have no new picture.
    private func isComplete(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let raw = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = raw.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw) else {
            return true
        }
        return status == .complete
    }
}

public enum CaptureError: Error, LocalizedError, Equatable {
    case noDisplays
    /// The TV's own (virtual) screen never appeared to capture.
    case tvScreenNotUp
    /// The screen of this Mac's that was chosen is not connected.
    case displayGone
    case noContent
    case badDisplay(Int, Int)
    case noWindow
    /// macOS refused the capture: Screen Recording is off for Luch, was turned off during the show, or its periodic
    /// question (macOS 15 and later) was not answered with Allow. ScreenCaptureKit's userDeclined.
    case notAllowed
    /// The person ended the capture from macOS's own screen-sharing item in the menu bar. ScreenCaptureKit's
    /// userStopped.
    case stoppedInMenuBar

    /// ScreenCaptureKit's refusals as the kinds above, with words that do not depend on the system's language;
    /// anything else as it is.
    public static func said(_ error: Error) -> Error {
        let e = error as NSError
        guard e.domain == SCStreamErrorDomain else { return error }
        switch e.code {
        case SCStreamError.Code.userDeclined.rawValue: return CaptureError.notAllowed
        case SCStreamError.Code.userStopped.rawValue: return CaptureError.stoppedInMenuBar
        default: return error
        }
    }

    public var errorDescription: String? {
        switch self {
        case .noDisplays: return "no displays to capture"
        case .displayGone: return "the chosen screen is not connected to this Mac"
        case .tvScreenNotUp: return "the TV's screen did not come up: answer macOS's Extend/Mirror question with Extend"
        case .noWindow: return "the window is gone (closed or minimized)"
        case .noContent: return "ScreenCaptureKit returned no content (screen recording permission?)"
        case let .badDisplay(index, count): return "display \(index) does not exist (\(count) available)"
        case .notAllowed: return "macOS does not allow Luch to record the screen"
        case .stoppedInMenuBar: return "the screen sharing was stopped from macOS's menu bar"
        }
    }
}
