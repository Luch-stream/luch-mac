// The broadcast extension: ReplayKit hands it the screen, the encoder turns it into frames and LuchScreenSend's
// ScreenSender takes them to the TV the way the Mac does (TLS and pairing, Allow on the TV, sealed media). It asks the
// app where to send through a loopback socket (AppLine), so no App Group and no extra entitlement is needed; the same
// line carries the pairing code typed in the app. The line does not prove it is the app (BroadcastLink): the target
// must be a TV on the local network. Whatever ends the broadcast ends it with the reason in words: the system shows
// them.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import dnssd
import Foundation
import ImageIO
import LuchNet
import LuchProto
import LuchScreenSend
import ReplayKit
import UIKit
import OSLog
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
    private var outputWidth = 0
    private var outputHeight = 0
    private var encoderWidth = 0
    private var encoderHeight = 0
    private var lastOrientation: CGImagePropertyOrientation?
    /// The TV asked about this phone: the app shows its code card until this is settled.
    private var pairingShown = false
    /// Finished already (finish, or ReplayKit's broadcastFinished): finishBroadcastWithError is not called again.
    private var finishing = false
    /// The app was told the broadcast ended.
    private var toldApp = false
    private var frameTick = 0
    private var targetDivisor = 1
    private var autoDivisor = 1
    private var displayFPS = 60
    private var audioCodec: String?
    private var opusEncoder: OpusEncoder?
    /// Audio is re-sampled, encoded and sent here, off ReplayKit's callback: a callback that takes longer than the
    /// audio buffer's duration makes ReplayKit drop buffers, and the sender's media clock then falls behind real time.
    private let audioQueue = DispatchQueue(label: "dev.luch.broadcast.audio", qos: .userInteractive)
    private let audioSeenLock = NSLock()
    private var audioSeen = 0
    private var audioHandled = 0
    private var audioLogAt: UInt64 = 0
    private var audioLogSeen = 0
    private var audioLogHandled = 0
    private var diagPcmSends = 0
    private var diagOpusSends = 0
    private let pcm = PcmFramer(sampleRate: 44_100, frameMs: 10, name: "pcm")
    private let opusPcm = PcmFramer(sampleRate: 48_000, frameMs: 5, resample: true, name: "opus")
    private let audioLog = Logger(subsystem: "dev.luch.broadcast", category: "audio")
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
        lock.withLock {
            self.line = line
            self.targetDivisor = Self.normalizedDivisor(line.target.divisor)
            self.autoDivisor = 1
            self.displayFPS = max(1, UIScreen.main.maximumFramesPerSecond)
        }
        let identity = senderIdentity()
        sourceAdvertiser.start(name: Self.deviceName, id: identity.id)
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
        lock.withLock {
            outputWidth = outWidth
            outputHeight = outHeight
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let fps = lock.withLock { displayFPS }
        let setup = ScreenSendSetup(
            receiver: target.receiver, id: senderIdentity().id, name: Self.deviceName,
            app: "luch-ios/\(version)", width: outWidth, height: outHeight, fps: fps,
            audioCodecs: ["audio/opus", "audio/pcm"], preferQualityAudio: true,
            audioRate: 44_100, audioFrameMs: 10)
        let sender = ScreenSender(setup) { welcome in
            CodecChoice.video(from: welcome) == .avc ? "video/avc" : "video/hevc"
        }
        sender.onState = { [weak self] state in self?.changed(state, width: outWidth, height: outHeight) }
        sender.onAudioCodec = { [weak self, weak sender] codec in
            guard let self else { return }
            if codec == "audio/opus" {
                let encoder = OpusEncoder()
                audioLog.error("send codec=\(codec, privacy: .public) encoder=\(encoder == nil ? "nil" : "ok", privacy: .public) head=\(encoder?.head.count ?? 0, privacy: .public)")
                if let head = encoder?.head { sender?.sendAudioConfig(head, ptsUS: 0) }
                self.lock.withLock {
                    self.audioCodec = codec
                    self.opusEncoder = encoder
                }
            } else {
                self.lock.withLock {
                    self.audioCodec = codec
                    self.opusEncoder = nil
                }
                audioLog.error("send codec=\(codec, privacy: .public) encoder=pcm")
            }
        }
        opusPcm.onFloatFrame = { [weak self, weak sender] samples, pts in
            guard let self else { return }
            let (codec, encoder) = self.lock.withLock { (self.audioCodec, self.opusEncoder) }
            guard codec == "audio/opus", let encoder, let packet = encoder.encode(samples) else { return }
            diagOpusSends += 1
            if diagOpusSends <= 3 || diagOpusSends % 200 == 0 {
                audioLog.error("send opus n=\(self.diagOpusSends, privacy: .public) bytes=\(packet.count, privacy: .public) pts=\(pts, privacy: .public)")
            }
            sender?.sendAudio(packet, ptsUS: pts)
        }
        pcm.onFrame = { [weak self, weak sender] frame, pts in
            guard let self else { return }
            let codec = self.lock.withLock { self.audioCodec }
            guard codec == "audio/pcm" else { return }
            diagPcmSends += 1
            if diagPcmSends <= 3 || diagPcmSends % 200 == 0 {
                audioLog.error("send pcm n=\(self.diagPcmSends, privacy: .public) bytes=\(frame.count, privacy: .public) pts=\(pts, privacy: .public)")
            }
            sender?.sendAudio(frame, ptsUS: pts)
        }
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
            let size = lock.withLock {
                (outputWidth > 0 ? outputWidth : width, outputHeight > 0 ? outputHeight : height)
            }
            guard let encoder = makeEncoder(width: size.0, height: size.1, codec: agreed, sender: sender) else {
                let name = codec == "video/avc" ? "H.264" : "HEVC"
                let words = tr("Не удалось запустить кодирование \(name) на этом устройстве",
                               uk: "Не вдалося запустити кодування \(name) на цьому пристрої")
                tellAppEnded(words)
                finish(words)
                Task { await sender.stop() }
                return
            }
            lock.withLock {
                self.encoder = encoder
                self.encoderWidth = size.0
                self.encoderHeight = size.1
            }
            let orientation = lock.withLock { lastOrientation } ?? .up
            let fps = streamFPS()
            let display = Self.displayInfo(width: size.0, height: size.1, orientation: orientation, fps: fps)
            sender.sendDisplay(current: display.current, rotation: display.rotation)
            let picture = "«\(tv)»: \(width)×\(height) \(codec == "video/avc" ? "H.264" : "HEVC")"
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
        let fps = streamFPS()
        guard let encoder = ScreenEncoder(width: width, height: height, fps: fps, bitrate: 6_000_000, codec: codec),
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
        // The app's sound only: the TV plays one PCM stream, and the microphone's buffers (when it is on in the
        // picker) would interleave with it in one framer, at another rate and channel count.
        if sampleBufferType == .audioApp {
            guard lock.withLock({ self.encoder != nil }) else { return }
            audioSeenLock.withLock { audioSeen += 1 }
            guard let sample = Self.copyAudio(sampleBuffer) else { return }
            audioQueue.async { [weak self] in self?.handleAudio(sample) }
            return
        }
        guard sampleBufferType == .video else { return }
        // ReplayKit may put the orientation attachment only on some frames; read every video sample before
        // dropping the odd ones for the encoder.
        if let sampleOrientation = Self.orientation(of: sampleBuffer) {
            updateOrientation(sampleOrientation)
        }
        // The settings' stream divisor: 1 keeps every frame, 2 every second, 4 every fourth.
        let divisor = lock.withLock { targetDivisor }
        frameTick += 1
        if divisor == 0, frameTick % 60 == 0 { updateAutoDivisor() }
        guard frameTick % effectiveDivisor() == 0 else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let outWidth = CVPixelBufferGetWidth(pixelBuffer)
        let outHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard let sender else {
            startSending(width: outWidth, height: outHeight)
            return
        }
        // Nothing goes before the TV took the start: until then frames are dropped.
        let (encoder, encoderWidth, encoderHeight) = lock.withLock {
            (self.encoder, self.encoderWidth, self.encoderHeight)
        }
        lock.withLock {
            self.outputWidth = outWidth
            self.outputHeight = outHeight
        }
        guard var encoder else { return }
        let keyframe = sender.takeKeyframeRequest()
        if encoderWidth != outWidth || encoderHeight != outHeight {
            guard let replacement = makeEncoder(
                width: outWidth, height: outHeight, codec: encoder.codec, sender: sender) else {
                report(tr("не удалось пересоздать кодировщик", uk: "не вдалося перестворити кодувальник"))
                return
            }
            lock.withLock {
                self.encoder = replacement
                self.encoderWidth = outWidth
                self.encoderHeight = outHeight
            }
            encoder.invalidate()
            encoder = replacement
        }
        encoder.encode(pixelBuffer, ptsUS: Self.microseconds(sampleBuffer), keyframe: keyframe)
    }

    private func updateOrientation(_ orientation: CGImagePropertyOrientation) {
        let changed = lock.withLock { () -> Bool in
            guard lastOrientation != orientation else { return false }
            lastOrientation = orientation
            return true
        }
        guard changed else { return }
        let (sender, width, height) = lock.withLock {
            (self.sender, self.outputWidth, self.outputHeight)
        }
        guard let sender, width > 0, height > 0 else { return }
        let fps = streamFPS()
        let display = Self.displayInfo(width: width, height: height, orientation: orientation, fps: fps)
        sender.sendDisplay(current: display.current, rotation: display.rotation)
    }

    /// ReplayKit's sample buffer is only valid during the callback. The copy shares its immutable PCM data; the audio
    /// queue is serial, so the framers and encoders are still touched from one thread only.
    private static func copyAudio(_ sampleBuffer: CMSampleBuffer) -> AudioSampleBuffer? {
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopy(
            allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer, sampleBufferOut: &copy
        ) == noErr, let copy else { return nil }
        return AudioSampleBuffer(copy)
    }

    /// The audio part off ReplayKit's queue: resample, frame, Opus-encode and send. `audioSeen` counts what ReplayKit
    /// handed over, `audioHandled` what got here; the two rates over the same interval show whether ReplayKit dropped
    /// buffers or the audio queue is slower than real time.
    private func handleAudio(_ sample: AudioSampleBuffer) {
        let codec = lock.withLock { self.audioCodec }
        if codec == "audio/opus" {
            opusPcm.push(sample.buffer)
        } else if codec == "audio/pcm" {
            pcm.push(sample.buffer)
        }
        audioHandled += 1
        if audioHandled <= 5 {
            audioLog.error("audio buffer n=\(self.audioHandled, privacy: .public) codec=\(codec ?? "nil", privacy: .public)")
        }
        guard audioHandled % 200 == 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let seen = audioSeenLock.withLock { audioSeen }
        if audioLogAt != 0 {
            let seconds = Double(now - audioLogAt) / 1e9
            if seconds > 0 {
                audioLog.error("audio seen=\(seen, privacy: .public) handled=\(self.audioHandled, privacy: .public) seenPerSec=\(Double(seen - self.audioLogSeen) / seconds, privacy: .public) handledPerSec=\(Double(self.audioHandled - self.audioLogHandled) / seconds, privacy: .public)")
            }
        }
        audioLogAt = now
        audioLogSeen = seen
        audioLogHandled = audioHandled
    }

    private static func orientation(of sampleBuffer: CMSampleBuffer) -> CGImagePropertyOrientation? {
        if let value = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString,
                                       attachmentModeOut: nil) {
            if let orientation = parseOrientation(value) { return orientation }
        }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) else {
            return nil
        }
        for case let dict as NSDictionary in attachments as NSArray {
            guard let value = dict[RPVideoSampleOrientationKey] else { continue }
            if let orientation = parseOrientation(value) { return orientation }
        }
        return nil
    }

    private static func parseOrientation(_ value: Any) -> CGImagePropertyOrientation? {
        if let number = value as? NSNumber {
            return CGImagePropertyOrientation(rawValue: number.uint32Value)
        }
        if let string = value as? String, let raw = UInt32(string) {
            return CGImagePropertyOrientation(rawValue: raw)
        }
        return nil
    }

    /// Degrees clockwise to turn the picture upright for display on a receiver.
    private static func displayRotation(_ orientation: CGImagePropertyOrientation) -> Int {
        switch orientation {
        case .right: return 90
        case .left: return 270
        case .down: return 180
        default: return 0
        }
    }

    private static func displayInfo(
        width: Int, height: Int, orientation: CGImagePropertyOrientation, fps: Int
    ) -> (current: String, rotation: Int) {
        let rotation = displayRotation(orientation)
        let swapped = rotation == 90 || rotation == 270
        let w = swapped ? height : width
        let h = swapped ? width : height
        return ("\(w)x\(h)@\(fps)", rotation)
    }

    private static func normalizedDivisor(_ value: Int) -> Int {
        value == 0 ? 0 : (value == 4 ? 4 : (value == 2 ? 2 : 1))
    }

    private func streamFPS() -> Int {
        let base = lock.withLock { displayFPS }
        let divisor = effectiveDivisor()
        return max(1, base / divisor)
    }

    private func effectiveDivisor() -> Int {
        let target = lock.withLock { targetDivisor }
        if target == 0 { return max(1, lock.withLock { autoDivisor }) }
        return max(1, target)
    }

    /// In auto mode: the display rate, then /2 and /4 when the extension's footprint gets close to the 50 MB
    /// broadcast-extension limit.
    private func updateAutoDivisor() {
        let footprint = Self.memoryFootprint()
        guard footprint > 0 else { return }
        let current = lock.withLock { autoDivisor }
        var next = current
        if footprint > 48 * 1024 * 1024 {
            next = 4
        } else if footprint > 40 * 1024 * 1024 {
            next = min(4, current * 2)
        }
        if next != current {
            lock.withLock { autoDivisor = next }
        }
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
                self.encoderWidth = 0
                self.encoderHeight = 0
                self.lastOrientation = nil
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
/// (PROTOCOL.md 1a, the `_luchsrc` service the Mac publishes). No ask port: this source only announces itself.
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
