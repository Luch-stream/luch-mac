#if !targetEnvironment(simulator)
// iOS 27's screen sender: ScreenCaptureKit replaces the ReplayKit broadcast extension, which the system no longer
// supports there. The system content-sharing picker gives the display to capture; the frames go through the same
// encoder and LuchScreenSend conversation as the extension's, so the TV sees the same stream. It turns as the
// extension does (ScreenShape): upright to the TV, a new size with a new `start` and an IDR.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import LuchNet
import LuchProto
import LuchScreenSend
import ScreenCaptureKit
import UIKit

@available(iOS 27.0, *)
final class ScreenMirror: NSObject, Mirroring, SCStreamOutput, SCStreamDelegate,
    SCContentSharingPickerObserver, @unchecked Sendable
{
    var onState: ((ScreenSendState) -> Void)?
    var onStatus: ((String) -> Void)?

    private let receiver: Receiver
    private let senderID: String
    private let senderName: String
    private let app: String
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "luch.mirror.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "luch.mirror.audio", qos: .userInteractive)
    /// The audio queue's only.
    private let pcm = PcmFramer()
    private var sender: ScreenSender?
    private var encoder: ScreenEncoder?
    private var encoderShape: ScreenShape?
    private var codec: ScreenEncoder.Codec?
    private var stream: SCStream?
    private var width = 0
    private var height = 0
    private var reportedEnd = false
    private var watchingPicker = false
    private var audioCodec: String?
    private var opusEncoder: OpusEncoder?
    private var clockBase: Double?
    /// How the phone stands, from UIDevice, for frames that carry no orientation of their own.
    private var deviceTurn: ScreenShape.Turn = .none
    private var orientationObserver: NSObjectProtocol?
    // The video queue's only.
    private var shapes = ShapeTracker()
    private var pacer = FramePacer(setting: CodecSettings.streamDivisor)
    private let rotator = FrameRotator()

    init(receiver: Receiver, id: String, name: String, app: String) {
        self.receiver = receiver
        senderID = id
        senderName = name
        self.app = app
    }

    func start() {
        Task { @MainActor [weak self] in
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            let observer = NotificationCenter.default.addObserver(
                forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { self?.deviceOrientationChanged(UIDevice.current.orientation) }
            }
            self?.lock.withLock { self?.orientationObserver = observer }
            self?.deviceOrientationChanged(UIDevice.current.orientation)
        }
        let picker = SCContentSharingPicker.shared
        var config = SCContentSharingPickerConfiguration()
        config.showsMicrophoneControl = false
        config.showsCameraControl = false
        picker.defaultConfiguration = config
        picker.add(self)
        watchingPicker = true
        picker.isActive = true
        picker.present()
        onStatus?(tr("Выберите экран для повтора", uk: "Виберіть екран для дублювання"))
    }

    /// Held on its side the natural buffer shows the screen sideways: landscape left (the top to the left) is turned
    /// counterclockwise, landscape right clockwise. Face up or down keeps the last.
    @MainActor private func deviceOrientationChanged(_ orientation: UIDeviceOrientation) {
        let turn: ScreenShape.Turn
        switch orientation {
        case .landscapeLeft: turn = .counterclockwise
        case .landscapeRight: turn = .clockwise
        case .portrait, .portraitUpsideDown: turn = .none
        default: return
        }
        lock.withLock { deviceTurn = turn }
    }

    func enterCode(_ code: String) async -> String? {
        let sender = lock.withLock { self.sender }
        return await sender?.enterCode(code)
    }

    func stop() {
        let sender = lock.withLock { self.sender }
        let stream = lock.withLock { self.stream }
        if sender == nil && stream == nil {
            reportEnded(nil)
            return
        }
        Task {
            if let stream { try? await stream.stopCapture() }
            if let sender { await sender.stop() }
        }
    }

    // MARK: - the content-sharing picker

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                              for stream: SCStream?) {
        lock.lock()
        let already = sender != nil || self.stream != nil
        lock.unlock()
        guard !already else { return }
        Task { await startCapture(filter) }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        reportEnded(nil)
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        reportEnded(error.localizedDescription)
    }

    private func startCapture(_ filter: SCContentFilter) async {
        let size = filter.contentRect.size
        let scale = Double(filter.pointPixelScale)
        let sourceWidth = max(2, Int((Double(size.width) * scale).rounded()))
        let sourceHeight = max(2, Int((Double(size.height) * scale).rounded()))
        let factor = min(1.0, 1280.0 / Double(sourceWidth))
        let outWidth = max(2, (Int(Double(sourceWidth) * factor) / 2) * 2)
        let outHeight = max(2, (Int(Double(sourceHeight) * factor) / 2) * 2)

        // The first start says how the phone stands now; a turn later sends a new one.
        let shape = ScreenShape.shape(lock.withLock { deviceTurn })
        let wire = ScreenShape.wireSize(naturalWidth: outWidth, naturalHeight: outHeight, shape: shape)
        let setup = ScreenSendSetup(
            receiver: receiver, id: senderID, name: senderName, app: app,
            width: wire.width, height: wire.height, fps: pacer.fps, audioCodecs: ["audio/opus", "audio/pcm"])
        let sender = ScreenSender(setup) { welcome in
            CodecChoice.video(from: welcome) == .avc ? "video/avc" : "video/hevc"
        }
        sender.onState = { [weak self] state in self?.stateChanged(state) }
        sender.onAudioCodec = { [weak self, weak sender] codec in
            let encoder = codec == "audio/opus" ? OpusEncoder() : nil
            sender?.setAudioHead(encoder?.head)
            self?.lock.withLock {
                self?.audioCodec = encoder == nil && codec == "audio/opus" ? nil : codec
                self?.opusEncoder = encoder
            }
        }
        pcm.onFrame = { [weak self, weak sender] frame, floats, pts in
            guard let self, let sender else { return }
            let (codec, opus) = self.lock.withLock { (self.audioCodec, self.opusEncoder) }
            switch codec {
            case "audio/pcm": sender.sendAudio(frame, ptsUS: pts)
            case "audio/opus": if let packet = opus?.encode(floats) { sender.sendAudio(packet, ptsUS: pts) }
            default: break
            }
        }
        lock.withLock {
            encoderShape = shape
            self.sender = sender
            width = outWidth
            height = outHeight
        }
        sender.start()

        let config = SCStreamConfiguration()
        config.width = outWidth
        config.height = outHeight
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            try await stream.startCapture()
            lock.withLock { self.stream = stream }
        } catch {
            reportEnded(error.localizedDescription)
        }
    }

    // MARK: - the sender

    private func stateChanged(_ state: ScreenSendState) {
        switch state {
        case let .streaming(codec, _):
            onState?(state)
            startEncoder(codec: codec)
        case let .ended(words):
            reportEnded(words)
        default:
            onState?(state)
        }
    }

    private func startEncoder(codec: String) {
        let agreed: ScreenEncoder.Codec = codec == "video/avc" ? .avc : .hevc
        queue.async { [weak self] in
            guard let self else { return }
            let (natural, shape, sender) = self.lock.withLock {
                ((self.width, self.height), self.encoderShape ?? .portrait, self.sender)
            }
            guard let sender else { return }
            let wire = ScreenShape.wireSize(naturalWidth: natural.0, naturalHeight: natural.1, shape: shape)
            guard let encoder = self.makeEncoder(wire, codec: agreed, sender: sender) else {
                let name = codec == "video/avc" ? "H.264" : "HEVC"
                self.reportEnded(tr("Не удалось запустить кодирование \(name) на этом устройстве",
                                    uk: "Не вдалося запустити кодування \(name) на цьому пристрої"))
                return
            }
            self.lock.withLock {
                self.encoder = encoder
                self.codec = agreed
            }
        }
    }

    /// The video queue's: an encoder at `size`, its frames straight to `sender` (no lock on the way).
    private func makeEncoder(_ size: (width: Int, height: Int), codec: ScreenEncoder.Codec,
                             sender: ScreenSender) -> ScreenEncoder? {
        guard let encoder = ScreenEncoder(width: size.width, height: size.height, fps: pacer.fps, bitrate: 6_000_000,
                                          codec: codec),
              encoder.codec == codec else { return nil }
        encoder.onFrame = { [weak sender] frame, pts, keyframe in
            sender?.sendVideo(frame, ptsUS: pts, keyframe: keyframe)
        }
        encoder.onFirstFrame = { [weak self] size in
            self?.onStatus?(tr("первый кадр \(size) байт", uk: "перший кадр \(size) байт"))
        }
        return encoder
    }

    /// The session's microseconds, picture and sound on one clock from a second before the first sample.
    private func clockUS(_ seconds: Double) -> Int64 {
        let base = lock.withLock { () -> Double in
            if let b = clockBase { return b }
            clockBase = seconds - 1
            return seconds - 1
        }
        return Int64(((seconds - base) * 1_000_000).rounded())
    }

    /// The video queue's: the frame upright, the encoder made again when the phone turned.
    private func video(_ buffer: CVPixelBuffer, _ sampleBuffer: CMSampleBuffer, seconds: Double) {
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        // A buffer that comes on its side already is upright; a portrait one is turned as the phone stands.
        let turn: ScreenShape.Turn = w > h ? .none
            : FrameRotator.exifOrientation(of: sampleBuffer).map(ScreenShape.turn(exif:)) ?? lock.withLock { deviceTurn }
        let shape: ScreenShape = w > h ? .landscape : ScreenShape.shape(turn)
        _ = shapes.see(shape)
        guard shapes.shape == shape else { return }
        let ptsUS = clockUS(seconds)
        guard pacer.take(ptsUS: ptsUS) else { return }
        let (current, sender, codec, natural, oldShape) = lock.withLock {
            (self.encoder, self.sender, self.codec, (self.width, self.height), self.encoderShape)
        }
        guard var encoder = current, let sender, let codec else { return }
        if oldShape != shape {
            let wire = ScreenShape.wireSize(naturalWidth: natural.0, naturalHeight: natural.1, shape: shape)
            guard let fresh = makeEncoder(wire, codec: codec, sender: sender) else { return }
            lock.withLock {
                self.encoder = fresh
                self.encoderShape = shape
            }
            encoder.invalidate()
            encoder = fresh
            sender.resize(width: wire.width, height: wire.height, fps: pacer.fps)
            if turn == .none { rotator.release() }
        }
        guard let upright = rotator.rotate(buffer, turn) else { return }
        encoder.encode(upright, ptsUS: UInt32(truncatingIfNeeded: ptsUS), keyframe: sender.takeKeyframeRequest())
    }

    private func reportEnded(_ words: String?) {
        lock.lock()
        if reportedEnd {
            lock.unlock()
            return
        }
        reportedEnd = true
        let sender = self.sender
        let stream = self.stream
        self.stream = nil
        let watching = watchingPicker
        watchingPicker = false
        let observer = orientationObserver
        orientationObserver = nil
        lock.unlock()
        if let observer {
            Task { @MainActor in
                NotificationCenter.default.removeObserver(observer)
                UIDevice.current.endGeneratingDeviceOrientationNotifications()
            }
        }
        if watching {
            let picker = SCContentSharingPicker.shared
            picker.remove(self)
            picker.isActive = false
        }
        onState?(.ended(words))
        Task {
            if let stream { try? await stream.stopCapture() }
            if let sender { await sender.stop() }
        }
    }

    // MARK: - SCStream

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard sampleBuffer.isValid, isComplete(sampleBuffer),
                  let buffer = CMSampleBufferGetImageBuffer(sampleBuffer)
            else { return }
            let seconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
            guard seconds.isFinite, seconds > 0 else { return }
            // ScreenCaptureKit captures at the display rate (120 on ProMotion); the pacer keeps the stream's.
            video(buffer, sampleBuffer, seconds: seconds)
        case .audio:
            guard sampleBuffer.isValid else { return }
            pcm.push(sampleBuffer, clock: clockUS)
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        reportEnded(error.localizedDescription)
    }

    private func isComplete(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let raw = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
            let statusRaw = raw.first?[.status] as? Int,
            let status = SCFrameStatus(rawValue: statusRaw)
        else { return true }
        return status == .complete
    }
}
#endif
