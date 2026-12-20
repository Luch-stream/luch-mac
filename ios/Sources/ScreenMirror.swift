#if !targetEnvironment(simulator)
// iOS 27's screen sender: ScreenCaptureKit replaces the ReplayKit broadcast extension, which the system no longer
// supports there. The system content-sharing picker gives the display to capture; the frames go through the same
// encoder and LuchScreenSend conversation as the extension's, so the TV sees the same stream.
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
    private let pcm = PcmFramer()
    private var sender: ScreenSender?
    private var encoder: ScreenEncoder?
    private var stream: SCStream?
    private var width = 0
    private var height = 0
    private var reportedEnd = false
    private var watchingPicker = false
    private var lastFrameSeconds = 0.0

    init(receiver: Receiver, id: String, name: String, app: String) {
        self.receiver = receiver
        senderID = id
        senderName = name
        self.app = app
    }

    func start() {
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

        let setup = ScreenSendSetup(
            receiver: receiver, id: senderID, name: senderName, app: app,
            width: outWidth, height: outHeight, fps: 30)
        let sender = ScreenSender(setup) { welcome in
            CodecChoice.video(from: welcome) == .avc ? "video/avc" : "video/hevc"
        }
        sender.onState = { [weak self] state in self?.stateChanged(state) }
        pcm.onFrame = { [weak sender] frame, pts in sender?.sendAudio(frame, ptsUS: pts) }
        lock.withLock {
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
        let (size, sender) = lock.withLock { ((width, height), self.sender) }
        let agreed: ScreenEncoder.Codec = codec == "video/avc" ? .avc : .hevc
        queue.async { [weak self] in
            guard let self else { return }
            guard let encoder = ScreenEncoder(width: size.0, height: size.1, fps: 30, bitrate: 6_000_000,
                                              codec: agreed),
                  encoder.codec == agreed
            else {
                let name = codec == "video/avc" ? "H.264" : "HEVC"
                self.reportEnded(tr("Не удалось запустить кодирование \(name) на этом устройстве",
                                    uk: "Не вдалося запустити кодування \(name) на цьому пристрої"))
                return
            }
            encoder.onFrame = { [weak self] frame, pts, keyframe in
                self?.sender?.sendVideo(frame, ptsUS: pts, keyframe: keyframe)
            }
            encoder.onFirstFrame = { [weak self] size in
                self?.onStatus?(tr("первый кадр \(size) байт", uk: "перший кадр \(size) байт"))
            }
            self.lock.withLock { self.encoder = encoder }
            _ = sender
        }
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
        lock.unlock()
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
            // ScreenCaptureKit captures at the display rate; the encoder is set for 30 fps.
            guard seconds.isFinite, seconds - lastFrameSeconds >= 1.0 / 30.0 - 0.004 else { return }
            lastFrameSeconds = seconds
            let encoder = lock.withLock { self.encoder }
            guard let encoder else { return }
            encoder.encode(buffer, ptsUS: Self.microseconds(seconds),
                           keyframe: lock.withLock { sender }?.takeKeyframeRequest() ?? false)
        case .audio:
            guard sampleBuffer.isValid else { return }
            pcm.push(sampleBuffer)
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

    private static func microseconds(_ seconds: Double) -> UInt32 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt32(min(Double(UInt32.max), seconds * 1_000_000))
    }
}
#endif
