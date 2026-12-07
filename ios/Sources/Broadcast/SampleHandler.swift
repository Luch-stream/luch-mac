// The broadcast extension: ReplayKit hands it the screen, the encoder turns it into frames and LuchScreenSend's
// ScreenSender takes them to the TV the way the Mac does (TLS and pairing, Allow on the TV, sealed media). It asks the
// app where to send through a loopback socket (AppLine), so no App Group and no extra entitlement is needed; the same
// line carries the pairing code typed in the app. Whatever ends the broadcast ends it with the reason in words: the
// system shows them.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import LuchNet
import LuchScreenSend
import ReplayKit
import VideoToolbox

final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {
    /// ReplayKit's queue, the sender's task and the app's line all reach these: under `lock`.
    private let lock = NSLock()
    private var line: AppLine?
    private var sender: ScreenSender?
    private var encoder: ScreenEncoder?
    /// The TV asked about this phone: the app shows its code card until this is settled.
    private var pairingShown = false
    /// ReplayKit ended it (broadcastFinished): nothing more to finish.
    private var finishing = false
    private var frameTick = 0
    private let pcm = PcmFramer()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // The size comes from the first frame: hardcoding it would letterbox or crop on any other device. Only the
        // destination is known up front.
        guard let line = AppLine.connect() else {
            finish("Откройте Luch, выберите телевизор и начните трансляцию оттуда")
            return
        }
        line.onMessage = { [weak self] m in self?.fromApp(m) }
        line.listen()
        lock.withLock { self.line = line }
        report("старт: \(line.target.name) \(line.target.host)")
    }

    /// Built on the first frame, when the real capture size is known; the encoder follows once the TV agreed on the
    /// codec (`streaming`).
    private func startSending(width: Int, height: Int) {
        guard let target = lock.withLock({ line?.target }) else { return }
        // A broadcast extension lives under a tight memory cap, so the picture is modest: 1280 wide at 30 fps keeps
        // the encoder well inside it and the phone cool.
        let scale = min(1.0, 1280.0 / Double(width))
        let outWidth = max(2, Int((Double(width) * scale) / 2) * 2)
        let outHeight = max(2, Int((Double(height) * scale) / 2) * 2)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let setup = ScreenSendSetup(
            receiver: target.receiver, id: senderIdentity().id, name: Self.deviceName,
            app: "luch-ios/\(version)", width: outWidth, height: outHeight, fps: 30)
        let sender = ScreenSender(setup) { welcome in
            CodecChoice.video(from: welcome) == .avc ? "video/avc" : "video/hevc"
        }
        sender.onState = { [weak self] state in self?.changed(state, width: outWidth, height: outHeight) }
        pcm.onFrame = { [weak sender] frame, pts in sender?.sendAudio(frame, ptsUS: pts) }
        lock.withLock { self.sender = sender }
        report("подключаюсь к «\(target.name)»")
        sender.start()
    }

    private func changed(_ state: ScreenSendState, width: Int, height: Int) {
        let (line, sender) = lock.withLock { (self.line, self.sender) }
        let tv = line?.target.name ?? "телевизор"
        switch state {
        case .connecting:
            break
        case let .pairing(step):
            lock.withLock { pairingShown = true }
            line?.send(.pairing(step: step, name: tv, reason: nil))
            report(step == "allow" ? "разрешите подключение на «\(tv)»" : "введите в Luch код с экрана «\(tv)»")
        case .waitingForAllow:
            report("нажмите «Разрешить» на «\(tv)»")
        case let .streaming(codec, sealed):
            if lock.withLock({ pairingShown }) { line?.send(.pairing(step: "paired", name: tv, reason: nil)) }
            let agreed: ScreenEncoder.Codec = codec == "video/avc" ? .avc : .hevc
            guard let encoder = ScreenEncoder(width: width, height: height, fps: 30, bitrate: 6_000_000, codec: agreed),
                  encoder.codec == agreed else {
                Task { await sender?.stop() }
                finish("Не удалось запустить кодирование \(codec == "video/avc" ? "H.264" : "HEVC") на этом устройстве")
                return
            }
            encoder.onFrame = { [weak sender] frame, pts, keyframe in
                sender?.sendVideo(frame, ptsUS: pts, keyframe: keyframe)
            }
            encoder.onFirstFrame = { [weak self] size in self?.report("первый кадр \(size) байт") }
            lock.withLock { self.encoder = encoder }
            report("показываю на «\(tv)»: \(width)×\(height) \(codec == "video/avc" ? "H.264" : "HEVC")"
                + (sealed ? ", зашифровано" : ", без шифрования (старый Luch на телевизоре)"))
        case let .ended(words):
            let (shown, done) = lock.withLock { (pairingShown, finishing) }
            if shown { line?.send(.pairing(step: "failed", name: tv, reason: words ?? "Трансляция остановлена")) }
            line?.send(.ended(words))
            if !done { finish(words ?? "Трансляция остановлена") }
        }
    }

    /// The app's word: the code typed there, or the code card closed.
    private func fromApp(_ m: BroadcastLink.Message) {
        guard let sender = lock.withLock({ self.sender }) else { return }
        switch m {
        case let .code(code):
            Task { [weak self] in
                guard let why = await sender.enterCode(code) else { return }
                // Still asking (a code of the wrong form): the card says why and stays. A refused code ends the
                // session, which says so itself.
                if case .pairing = sender.state, let self {
                    let tv = self.lock.withLock { self.line?.target.name } ?? ""
                    self.lock.withLock { self.line }?.send(.pairing(step: "code", name: tv, reason: why))
                }
            }
        case .cancelPairing:
            Task { await sender.stop() }
        default:
            break
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        let (started, sender, encoder) = lock.withLock { (line != nil, self.sender, self.encoder) }
        guard started else { return }
        if sampleBufferType == .audioApp || sampleBufferType == .audioMic {
            if encoder != nil { pcm.push(sampleBuffer) }
            return
        }
        // Only every other frame is encoded: the extension is memory- and CPU-capped.
        frameTick += 1
        guard sampleBufferType == .video, frameTick % 2 == 0 else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard let sender else {
            startSending(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
            return
        }
        // Nothing goes before the TV took the start: until then frames are dropped.
        guard let encoder else { return }
        encoder.encode(pixelBuffer, ptsUS: Self.microseconds(sampleBuffer), keyframe: sender.takeKeyframeRequest())
    }

    override func broadcastFinished() {
        report("остановлено")
        let (sender, encoder, line) = lock.withLock { () -> (ScreenSender?, ScreenEncoder?, AppLine?) in
            finishing = true
            defer {
                self.encoder = nil
                self.sender = nil
            }
            return (self.sender, self.encoder, self.line)
        }
        encoder?.invalidate()
        // The process may end as soon as this returns: the TV is told now, a second at most.
        if let sender {
            let told = DispatchSemaphore(value: 0)
            Task {
                await sender.stop()
                told.signal()
            }
            _ = told.wait(timeout: .now() + 1)
        }
        lock.withLock { self.line = nil }
        line?.close()
    }

    /// ReplayKit hands out buffers whose timestamp can be invalid; converting `NaN` to UInt32 traps, and a trap in a
    /// broadcast extension kills the whole broadcast.
    private static func microseconds(_ sampleBuffer: CMSampleBuffer) -> UInt32 {
        let seconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt32(min(Double(UInt32.max), seconds * 1_000_000))
    }

    /// "iPhone" or "iPad", as UIDevice's name is since iOS 16 without an entitlement; from the model, which any
    /// thread may read (UIDevice is the main actor's).
    private static var deviceName: String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var machine = [UInt8](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.machine", &machine, &size, nil, 0)
        let model = String(decoding: machine.prefix { $0 != 0 }, as: UTF8.self)
        return model.hasPrefix("iPad") ? "iPad" : "iPhone"
    }

    /// A line for the app's send card.
    private func report(_ text: String) {
        lock.withLock { line }?.send(.status(text))
    }

    /// Ends the broadcast with the reason: the system shows it.
    private func finish(_ reason: String) {
        let error = NSError(
            domain: "dev.luch.broadcast", code: 1,
            userInfo: [NSLocalizedDescriptionKey: reason])
        finishBroadcastWithError(error)
    }
}
