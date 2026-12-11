// The broadcast extension: ReplayKit hands it the screen, the encoder turns it into frames and LuchScreenSend's
// ScreenSender takes them to the TV the way the Mac does (TLS and pairing, Allow on the TV, sealed media). It asks the
// app where to send through a loopback socket (AppLine), so no App Group and no extra entitlement is needed; the same
// line carries the pairing code typed in the app. The line does not prove it is the app (BroadcastLink): the target
// must be a TV on the local network. Whatever ends the broadcast ends it with the reason in words: the system shows
// them.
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
    /// Finished already (finish, or ReplayKit's broadcastFinished): finishBroadcastWithError is not called again.
    private var finishing = false
    /// The app was told the broadcast ended.
    private var toldApp = false
    private var frameTick = 0
    private let pcm = PcmFramer()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // The size comes from the first frame: hardcoding it would letterbox or crop on any other device. Only the
        // destination is known up front. Three seconds at most: ReplayKit waits on this.
        let line: AppLine
        switch AppLine.connect(within: 3) {
        case let .connected(l):
            line = l
        case .noApp, .garbled:
            finish(tr("Откройте Luch, выберите телевизор и начните трансляцию оттуда",
                      uk: "Відкрийте Luch, виберіть телевізор і почніть трансляцію звідти"))
            return
        }
        guard BroadcastLink.isLocal(line.target.host, loopback: Self.loopbackAllowed) else {
            line.close()
            let (name, host) = (line.target.name, line.target.host)
            finish(tr("Адрес «\(name)» (\(host)) не из домашней сети: экран туда не отправляется",
                      uk: "Адреса «\(name)» (\(host)) не з домашньої мережі: екран туди не надсилається"))
            return
        }
        // Settings → Forget TVs in the app: this extension's own pins, before it connects anywhere.
        for id in line.forget { ScreenSender.forget(id) }
        line.onMessage = { [weak self] m in self?.fromApp(m) }
        line.listen()
        lock.withLock { self.line = line }
        if !line.forget.isEmpty { report(tr("сопряжения трансляции забыты", uk: "сполучення трансляції забуто")) }
        report("старт: \(line.target.name) \(line.target.host)")
    }

    /// A test receiver on this Mac (GalleryDebug.fakeTV) is on loopback: let through on the simulator's debug build
    /// only.
    private static var loopbackAllowed: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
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
        report(tr("подключаюсь к «\(target.name)»", uk: "підключаюся до «\(target.name)»"))
        sender.start()
    }

    private func changed(_ state: ScreenSendState, width: Int, height: Int) {
        let (line, sender) = lock.withLock { (self.line, self.sender) }
        let tv = line?.target.name ?? tr("телевизор", uk: "телевізор")
        switch state {
        case .connecting:
            break
        case let .pairing(step):
            lock.withLock { pairingShown = true }
            line?.send(.pairing(step: step, name: tv, reason: nil))
            report(step == "allow"
                ? tr("разрешите подключение на «\(tv)»", uk: "дозвольте підключення на «\(tv)»")
                : tr("введите в Luch код с экрана «\(tv)»", uk: "введіть у Luch код з екрана «\(tv)»"))
        case .waitingForAllow:
            // The card in the app says so too: the person is looking at the phone, not at the status line.
            lock.withLock { pairingShown = true }
            line?.send(.pairing(step: "allow", name: tv, reason: nil))
            report(tr("нажмите «Разрешить» на «\(tv)»", uk: "натисніть «Дозволити» на «\(tv)»"))
        case let .streaming(codec, sealed):
            let shown = lock.withLock { () -> Bool in
                defer { pairingShown = false }
                return pairingShown
            }
            if shown { line?.send(.pairing(step: "paired", name: tv, reason: nil)) }
            let agreed: ScreenEncoder.Codec = codec == "video/avc" ? .avc : .hevc
            guard let encoder = ScreenEncoder(width: width, height: height, fps: 30, bitrate: 6_000_000, codec: agreed),
                  encoder.codec == agreed else {
                let name = codec == "video/avc" ? "H.264" : "HEVC"
                let words = tr("Не удалось запустить кодирование \(name) на этом устройстве",
                               uk: "Не вдалося запустити кодування \(name) на цьому пристрої")
                tellAppEnded(words)
                finish(words)
                Task { await sender?.stop() }
                return
            }
            encoder.onFrame = { [weak sender] frame, pts, keyframe in
                sender?.sendVideo(frame, ptsUS: pts, keyframe: keyframe)
            }
            encoder.onFirstFrame = { [weak self] size in self?.report(tr("первый кадр \(size) байт", uk: "перший кадр \(size) байт")) }
            lock.withLock { self.encoder = encoder }
            let picture = "«\(tv)»: \(width)×\(height) \(codec == "video/avc" ? "H.264" : "HEVC")"
            report(tr("показываю на \(picture)", uk: "показую на \(picture)")
                + (sealed ? ", зашифровано"
                    : tr(", без шифрования (старый Luch на телевизоре)", uk: ", без шифрування (старий Luch на телевізорі)")))
        case let .ended(words):
            tellAppEnded(words)
            finish(words ?? tr("Трансляция остановлена", uk: "Трансляцію зупинено"))
        }
    }

    /// The app's card hears how it ended, once: the first reason is the one shown (a stop after an error is no news).
    private func tellAppEnded(_ words: String?) {
        let (line, shown, first) = lock.withLock { () -> (AppLine?, Bool, Bool) in
            defer { toldApp = true }
            return (self.line, pairingShown, !toldApp)
        }
        guard first, let line else { return }
        if shown {
            line.send(.pairing(step: "failed", name: line.target.name,
                               reason: words ?? tr("Трансляция остановлена", uk: "Трансляцію зупинено")))
        }
        line.send(.ended(words))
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
        // The app's sound only: the TV plays one PCM stream, and the microphone's buffers (when it is on in the
        // picker) would interleave with it in one framer, at another rate and channel count.
        if sampleBufferType == .audioApp {
            if encoder != nil { pcm.push(sampleBuffer) }
            return
        }
        guard sampleBufferType == .video else { return }
        // Only every other frame is encoded: the extension is memory- and CPU-capped.
        frameTick += 1
        guard frameTick % 2 == 0 else { return }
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
        report(tr("остановлено", uk: "зупинено"))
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
        tellAppEnded(nil)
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

    /// Ends the broadcast with the reason: the system shows it. Once: a second call (the encoder failed, then the
    /// sender's stop ended it again) or one after ReplayKit ended it does nothing.
    private func finish(_ reason: String) {
        let first = lock.withLock { () -> Bool in
            defer { finishing = true }
            return !finishing
        }
        guard first else { return }
        let error = NSError(
            domain: "dev.luch.broadcast", code: 1,
            userInfo: [NSLocalizedDescriptionKey: reason])
        finishBroadcastWithError(error)
    }
}
