// The broadcast extension: ReplayKit hands it the screen, the encoder turns it into frames and LuchScreenSend's
// ScreenSender takes them to the TV the way the Mac does (TLS and pairing, Allow on the TV, sealed media). It asks the
// app where to send through a loopback socket (AppLine), so no App Group and no extra entitlement is needed; the same
// line carries the pairing code typed in the app. The line does not prove it is the app (BroadcastLink): the target
// must be a TV on the local network. Whatever ends the broadcast ends it with the reason in words: the system shows
// them.
//
// Turning: this sender alone turns (ScreenShape). ReplayKit's buffer is always the screen's natural (portrait) one;
// held on its side, the frame is turned upright on the GPU (VTPixelRotationSession into a small pool), the encoder is
// made again at the landscape size and the TV is told with a new `start` on the same connection; the new size begins
// with an IDR. Nothing turns on the receiver.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import dnssd
import Foundation
import LuchNet
import LuchProto
import LuchScreenSend
import ReplayKit
import VideoToolbox

/// A ReplayKit audio sample kept across the hop from its callback to the audio queue. The copy is only read on that
/// serial queue.
private final class AudioSampleBuffer: @unchecked Sendable {
    let buffer: CMSampleBuffer

    init(_ buffer: CMSampleBuffer) {
        self.buffer = buffer
    }
}

final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {
    /// ReplayKit's queue, the sender's task and the app's line all reach these: under `lock`.
    private let lock = NSLock()
    private var line: AppLine?
    private var sender: ScreenSender?
    private var encoder: ScreenEncoder?
    /// The shape the encoder was made for, and its size (the one the TV was told).
    private var encoderShape: ScreenShape?
    /// The capture's natural size, from the first frame.
    private var natural: (width: Int, height: Int)?
    /// The TV asked about this phone: the app shows its code card until this is settled.
    private var pairingShown = false
    /// Finished already (finish, or ReplayKit's broadcastFinished): finishBroadcastWithError is not called again.
    private var finishing = false
    /// The app was told the broadcast ended.
    private var toldApp = false
    private var audioCodec: String?
    private var opusEncoder: OpusEncoder?
    /// Audio buffers handed to the audio queue and not done yet: past `audioBacklogMax` new ones are dropped (the
    /// framer's clock starts again after the gap) rather than queued without end.
    private var audioBacklog = 0
    private static let audioBacklogMax = 8
    /// The session's clock: the capture's first time, so pts count from the start and never stick at UInt32's top.
    private var clockBase: Double?
    /// The rate frames are encoded at now (the pacer's, read by the sender's task when it makes the encoder).
    private var streamFPS = FramePacer.baseFPS

    // ReplayKit's video queue only.
    private var shapes = ShapeTracker()
    private var pacer = FramePacer(setting: 1)
    private var lastMemoryLookUS: Int64 = 0
    private let rotator = FrameRotator()

    /// Audio is framed, encoded and sent here, off ReplayKit's callback: a callback that takes longer than the
    /// audio buffer's duration makes ReplayKit drop buffers.
    private let audioQueue = DispatchQueue(label: "dev.luch.broadcast.audio", qos: .userInteractive)
    /// The audio queue's only.
    private let pcm = PcmFramer()
    private let sourceAdvertiser = BroadcastSourceAdvertiser()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // The size comes from the first frame: hardcoding it would letterbox or crop on any other device. Only the
        // destination is known up front. Three seconds at most: ReplayKit waits on this.
        let line: AppLine
        switch AppLine.connect(within: 3) {
        case let .connected(l):
            line = l
        case .noApp, .garbled:
            finish(tr("Откройте Луч, выберите телевизор и начните трансляцию оттуда",
                      uk: "Відкрийте Luch, виберіть телевізор і почніть трансляцію звідти"))
            return
        }
        // The phone's own web receiver is a loopback receiver: the TV only opens the page the phone serves.
        let ownWeb = line.target.id.hasPrefix("web-") && line.target.host == "127.0.0.1"
        guard BroadcastLink.isLocal(line.target.host, loopback: Self.loopbackAllowed || ownWeb) else {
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
        pacer = FramePacer(setting: line.target.divisor)
        let fps = pacer.fps
        lock.withLock {
            self.line = line
            self.streamFPS = fps
        }
        sourceAdvertiser.start(name: Self.deviceName, id: senderIdentity().id)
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
    private func startSending(naturalWidth: Int, naturalHeight: Int, shape: ScreenShape) {
        guard let target = lock.withLock({ line?.target }) else { return }
        // A broadcast extension lives under a tight memory cap: the picture is capped to 1280 on its shorter side.
        let size = ScreenShape.wireSize(naturalWidth: naturalWidth, naturalHeight: naturalHeight, shape: shape)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        // Both formats at 48 kHz in 5 ms frames; which one goes is the TV's choice (its hw.audio order).
        let setup = ScreenSendSetup(
            receiver: target.receiver, id: senderIdentity().id, name: Self.deviceName,
            app: "luch-ios/\(version)", width: size.width, height: size.height, fps: pacer.fps,
            audioCodecs: ["audio/opus", "audio/pcm"])
        let sender = ScreenSender(setup) { welcome in
            CodecChoice.video(from: welcome) == .avc ? "video/avc" : "video/hevc"
        }
        sender.onState = { [weak self] state in self?.changed(state) }
        sender.onAudioCodec = { [weak self, weak sender] codec in
            guard let self else { return }
            let encoder = codec == "audio/opus" ? OpusEncoder() : nil
            // The OpusHead goes before the first sound frame and again before every IDR, on the sender's own.
            sender?.setAudioHead(encoder?.head)
            self.lock.withLock {
                self.audioCodec = encoder == nil && codec == "audio/opus" ? nil : codec
                self.opusEncoder = encoder
            }
        }
        sender.onResized = { [weak self] width, height in
            self?.report(tr("повернуто: \(width)×\(height)", uk: "повернуто: \(width)×\(height)"))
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
            self.sender = sender
            self.natural = (naturalWidth, naturalHeight)
            self.encoderShape = shape
        }
        report(tr("подключаюсь к «\(target.name)»", uk: "підключаюся до «\(target.name)»"))
        sender.start()
    }

    private func changed(_ state: ScreenSendState) {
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
                : tr("введите в Луче код с экрана «\(tv)»", uk: "введіть у Luch код з екрана «\(tv)»"))
        case .waitingForAllow:
            // The card in the app says so too: the person is looking at the phone, not at the status line.
            lock.withLock { pairingShown = true }
            line?.send(.pairing(step: "allow", name: tv, reason: nil))
            report(tr("нажмите «Разрешить» на «\(tv)»", uk: "натисніть «Дозволити» на «\(tv)»"))
        case let .streaming(codec, sealed):
            guard let sender else { return }
            let shown = lock.withLock { () -> Bool in
                defer { pairingShown = false }
                return pairingShown
            }
            if shown { line?.send(.pairing(step: "paired", name: tv, reason: nil)) }
            let agreed: ScreenEncoder.Codec = codec == "video/avc" ? .avc : .hevc
            // The size the TV was told in the start (capped, the shape the phone stood in then).
            guard let (natural, shape) = lock.withLock({ () -> ((width: Int, height: Int), ScreenShape)? in
                guard let n = self.natural, let s = self.encoderShape else { return nil }
                return (n, s)
            }) else { return }
            let size = ScreenShape.wireSize(naturalWidth: natural.width, naturalHeight: natural.height, shape: shape)
            guard let encoder = makeEncoder(width: size.width, height: size.height, codec: agreed, sender: sender)
            else {
                let name = codec == "video/avc" ? "H.264" : "HEVC"
                let words = tr("Не удалось запустить кодирование \(name) на этом устройстве",
                               uk: "Не вдалося запустити кодування \(name) на цьому пристрої")
                tellAppEnded(words)
                finish(words)
                Task { await sender.stop() }
                return
            }
            lock.withLock { self.encoder = encoder }
            let picture = "«\(tv)»: \(size.width)×\(size.height) \(codec == "video/avc" ? "H.264" : "HEVC")"
            report(tr("показываю на \(picture)", uk: "показую на \(picture)")
                + (sealed ? ", зашифровано"
                    : tr(", без шифрования (старый Луч на телевизоре)", uk: ", без шифрування (старий Luch на телевізорі)")))
        case let .ended(words):
            tellAppEnded(words)
            finish(words ?? tr("Трансляция остановлена", uk: "Трансляцію зупинено"))
        }
    }

    private func makeEncoder(
        width: Int, height: Int, codec: ScreenEncoder.Codec, sender: ScreenSender
    ) -> ScreenEncoder? {
        let fps = lock.withLock { streamFPS }
        guard let encoder = ScreenEncoder(width: width, height: height, fps: fps, bitrate: 6_000_000,
                                          codec: codec),
              encoder.codec == codec else { return nil }
        encoder.onFrame = { [weak sender] frame, pts, keyframe in
            sender?.sendVideo(frame, ptsUS: pts, keyframe: keyframe)
        }
        encoder.onFirstFrame = { [weak self] size in
            self?.report(tr("первый кадр \(size) байт", uk: "перший кадр \(size) байт"))
        }
        encoder.onEncodeError = { [weak self] status in
            self?.report(tr("ошибка кодирования \(status)", uk: "помилка кодування \(status)"))
        }
        return encoder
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
        let (started, sender) = lock.withLock { (line != nil, self.sender) }
        guard started else { return }
        // The app's sound only: the TV plays one stream, and the microphone's buffers (when it is on in the picker)
        // would interleave with it in one framer, at another rate and channel count.
        if sampleBufferType == .audioApp {
            let take = lock.withLock { () -> Bool in
                guard encoder != nil, audioCodec != nil, audioBacklog < Self.audioBacklogMax else { return false }
                audioBacklog += 1
                return true
            }
            guard take else { return }
            guard let sample = Self.copyAudio(sampleBuffer) else {
                lock.withLock { audioBacklog -= 1 }
                return
            }
            audioQueue.async { [weak self] in
                guard let self else { return }
                self.pcm.push(sample.buffer, clock: self.clockUS)
                self.lock.withLock { self.audioBacklog -= 1 }
            }
            return
        }
        guard sampleBufferType == .video else { return }
        let seconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard seconds.isFinite, seconds > 0, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // ReplayKit may put the orientation on some frames only: every frame is read, the last one's stands.
        let turn = FrameRotator.exifOrientation(of: sampleBuffer).map(ScreenShape.turn(exif:)) ?? lastTurn
        lastTurn = turn
        let shape = ScreenShape.shape(turn)
        _ = shapes.see(shape)
        // A frame between two shapes (the phone on its way round) is not sent.
        guard shapes.shape == shape else { return }
        let ptsUS = clockUS(seconds)
        guard pacer.take(ptsUS: ptsUS) else { return }
        watchMemory(ptsUS)

        guard let sender else {
            startSending(naturalWidth: CVPixelBufferGetWidth(pixelBuffer),
                         naturalHeight: CVPixelBufferGetHeight(pixelBuffer), shape: shape)
            return
        }
        // Nothing goes before the TV took the start: until then frames are dropped.
        guard var encoder = lock.withLock({ self.encoder }) else { return }
        if lock.withLock({ encoderShape }) != shape, let natural = lock.withLock({ self.natural }) {
            // The phone turned: the encoder is made again at the new size (its first frame is an IDR) and the TV is
            // told with a new start; until it answers the sender holds the frames back.
            let size = ScreenShape.wireSize(naturalWidth: natural.width, naturalHeight: natural.height, shape: shape)
            guard let fresh = makeEncoder(width: size.width, height: size.height, codec: encoder.codec, sender: sender)
            else {
                report(tr("не удалось пересоздать кодировщик", uk: "не вдалося перестворити кодувальник"))
                return
            }
            lock.withLock {
                self.encoder = fresh
                self.encoderShape = shape
            }
            encoder.invalidate()
            encoder = fresh
            sender.resize(width: size.width, height: size.height, fps: pacer.fps)
            if shape == .portrait { rotator.release() }
        }
        guard let upright = rotator.rotate(pixelBuffer, turn) else { return }
        encoder.encode(upright, ptsUS: UInt32(truncatingIfNeeded: ptsUS), keyframe: sender.takeKeyframeRequest())
    }

    /// ReplayKit's queue only.
    private var lastTurn: ScreenShape.Turn = .none

    /// The capture's seconds as the session's microseconds: picture and sound on one clock, from a second before
    /// the first sample (a sound buffer may come a little before the first frame).
    private func clockUS(_ seconds: Double) -> Int64 {
        let base = lock.withLock { () -> Double in
            if let b = clockBase { return b }
            clockBase = seconds - 1
            return seconds - 1
        }
        return Int64(((seconds - base) * 1_000_000).rounded())
    }

    /// Auto: a look at the footprint once a second; the encoder's rate control follows a new rate.
    private func watchMemory(_ nowUS: Int64) {
        guard pacer.setting == 0, nowUS - lastMemoryLookUS >= 1_000_000 else { return }
        lastMemoryLookUS = nowUS
        guard pacer.memory(Self.memoryFootprint(), nowUS: nowUS) != nil else { return }
        let fps = pacer.fps
        let encoder = lock.withLock { () -> ScreenEncoder? in
            streamFPS = fps
            return self.encoder
        }
        encoder?.setFrameRate(fps)
    }

    /// ReplayKit's sample buffer is only valid during the callback. The copy shares its immutable PCM data.
    private static func copyAudio(_ sampleBuffer: CMSampleBuffer) -> AudioSampleBuffer? {
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopy(
            allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer, sampleBufferOut: &copy
        ) == noErr, let copy else { return nil }
        return AudioSampleBuffer(copy)
    }

    private static func memoryFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    override func broadcastFinished() {
        report(tr("остановлено", uk: "зупинено"))
        sourceAdvertiser.stop()
        let (sender, encoder, line) = lock.withLock { () -> (ScreenSender?, ScreenEncoder?, AppLine?) in
            finishing = true
            defer {
                self.encoder = nil
                self.sender = nil
                self.encoderShape = nil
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
        sourceAdvertiser.stop()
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

private let broadcastSourceRegisterCallback: DNSServiceRegisterReply = { _, _, err, _, _, _, _ in
    if err != kDNSServiceErr_NoError { NSLog("Luch source register error %d", err) }
}

/// Publishes this phone as an active source in the receivers' "senders nearby" list while it is broadcasting
/// (PROTOCOL.md 1a, the `_luchsrc` service the Mac publishes). No ask port: this source only announces itself. Its
/// port is 9, as the Mac's: DNSServiceRegister takes port 0 for a placeholder that is never found by browsing.
final class BroadcastSourceAdvertiser: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.luch.broadcast.source")
    private let lock = NSLock()
    private var ref: DNSServiceRef?
    private var running = false
    private var generation = 0

    func start(name: String, id: String) {
        let entries = ["v=\(Proto.version)", "id=\(id)", "name=\(name)"]
        let txt = Self.txtRecord(entries)
        let generation = lock.withLock { () -> Int in
            running = true
            self.generation += 1
            return self.generation
        }
        queue.async { [weak self] in
            guard let self else { return }
            let active = self.lock.withLock { self.running && self.generation == generation }
            guard active else { return }
            var ref: DNSServiceRef?
            let err = txt.withUnsafeBufferPointer { buf in
                DNSServiceRegister(
                    &ref, 0, 0, name, Proto.senderType, nil, nil, UInt16(9).bigEndian,
                    UInt16(buf.count), buf.baseAddress, broadcastSourceRegisterCallback, nil)
            }
            guard err == kDNSServiceErr_NoError, let ref else {
                return
            }
            let queueError = DNSServiceSetDispatchQueue(ref, self.queue)
            guard queueError == kDNSServiceErr_NoError else {
                DNSServiceRefDeallocate(ref)
                return
            }
            let stillActive = self.lock.withLock {
                if self.running && self.generation == generation {
                    self.ref = ref
                    return true
                }
                return false
            }
            if !stillActive {
                DNSServiceRefDeallocate(ref)
            }
        }
    }

    func stop() {
        lock.withLock {
            running = false
            generation += 1
        }
        queue.async { [weak self] in
            guard let self else { return }
            let ref = self.lock.withLock { () -> DNSServiceRef? in
                let ref = self.ref
                self.ref = nil
                return ref
            }
            if let ref { DNSServiceRefDeallocate(ref) }
        }
    }

    private static func txtRecord(_ entries: [String]) -> [UInt8] {
        var txt: [UInt8] = []
        for entry in entries {
            let bytes = Array(entry.utf8.prefix(255))
            txt.append(UInt8(bytes.count))
            txt.append(contentsOf: bytes)
        }
        return txt
    }
}
