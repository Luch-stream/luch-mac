// A phone's screen on a TV: the conversation the iOS broadcast extension has with a receiver, the Mac's own
// (PROTOCOL.md 3, 3a, 4). TLS with this phone's certificate and the receiver's pinned once paired, through LuchNet's
// Connector, as the Mac and the gallery connect; the plain port only for an older receiver that offers no TLS. A
// receiver not paired yet shows a code: the person types it in the app, which hands it here (`enterCode`). A receiver
// that asks its person first answers `not_allowed` until they press Allow and says nothing when they do: the start
// goes again until it is taken. Every frame is sealed with the session's key when `ready` gives one. Whatever ends
// the broadcast ends it with words for the person (`ended`), which the extension shows as the system's alert.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchNet
import LuchProto
import OSLog

/// Where a broadcast stands.
public enum ScreenSendState: Sendable, Equatable {
    case connecting
    /// The TV asks about this phone: "allow" (press Allow on the TV first) or "code" (type the code it shows in the
    /// app).
    case pairing(step: String)
    /// An older receiver on the plain port asks its person: Allow on the TV.
    case waitingForAllow
    /// The TV took the start: frames go now, in `codec`; `sealed` over TLS.
    case streaming(codec: String, sealed: Bool)
    /// Over: why, in words for the person; nil when it was stopped here.
    case ended(String?)
}

/// What the broadcast is and who sends it.
public struct ScreenSendSetup: Sendable {
    public var receiver: Receiver
    /// This sender in the hello: its own id (the extension's, not the app's: the TV pairs each with its own key).
    public var id: String
    public var name: String
    public var app: String
    public var width: Int
    public var height: Int
    public var fps: Int
    /// The phone sends its sound as PCM when the TV plays it.
    public var pcmAudio: Bool
    /// Audio codecs this sender can encode, best first. The receiver's welcome picks the shared one.
    public var audioCodecs: [String]
    /// Prefer PCM (quality) when both sides have it; false prefers Opus (speed).
    public var preferQualityAudio: Bool
    /// Native PCM rate of this sender; Opus is always 48 kHz.
    public var audioRate: Int
    public var audioFrameMs: Double

    public init(receiver: Receiver, id: String, name: String, app: String, width: Int, height: Int, fps: Int,
                pcmAudio: Bool = true, audioCodecs: [String] = ["audio/pcm"],
                preferQualityAudio: Bool = true, audioRate: Int = 48_000, audioFrameMs: Double = 5) {
        self.receiver = receiver
        self.id = id
        self.name = name
        self.app = app
        self.width = width
        self.height = height
        self.fps = fps
        self.pcmAudio = pcmAudio
        self.audioCodecs = audioCodecs
        self.preferQualityAudio = preferQualityAudio
        self.audioRate = audioRate
        self.audioFrameMs = audioFrameMs
    }
}

/// `@unchecked Sendable`: the encoder's and ReplayKit's threads send media, the app's line hands in the code, the
/// session runs in its own task; everything they share is under `lock`.
public final class ScreenSender: @unchecked Sendable {
    public struct Timing: Sendable {
        /// Between two starts while the TV asks its person (the Mac's Engine: 1.5 s).
        public var allowRetry: TimeInterval = 1.5
        /// How long the TV's person has to press Allow (the TV itself asks for 60 s).
        public var allowFor: TimeInterval = 60
        /// How long Allow and the code may take together (the Connector's pairing gives up after 130 s).
        public var pairFor: TimeInterval = 130
        /// Connecting and the welcome.
        public var connect: TimeInterval = 5
        /// The TV's answer to one start (ready, or not_allowed while its person decides).
        public var answer: TimeInterval = 5
        public init() {}
    }

    /// Every change, on the session's task or the caller of `stop`.
    public var onState: (@Sendable (ScreenSendState) -> Void)?
    /// The audio codec chosen with the receiver, once it is known.
    public var onAudioCodec: (@Sendable (String) -> Void)?

    private let setup: ScreenSendSetup
    private let connector: Connector
    private let timing: Timing
    private let chooseVideo: @Sendable ([String: Any]) -> String

    private let lock = NSLock()
    private var diagAudioFrames = 0
    private let audioLog = Logger(subsystem: "dev.luch.sender", category: "audio")
    private var current: ScreenSendState = .connecting
    private var over = false
    private var stopping = false
    private var channel: AsyncControlChannel?
    private var video: UdpSender?
    private var audio: UdpSender?
    private var keyframeWanted = false
    private var task: Task<Void, Never>?

    /// `chooseVideo`: the codec to send, as a MIME type, from the TV's welcome (what this device can encode is the
    /// caller's business: CodecChoice in the iOS app).
    public init(_ setup: ScreenSendSetup, connector: Connector = .shared, timing: Timing = Timing(),
                chooseVideo: @escaping @Sendable ([String: Any]) -> String) {
        self.setup = setup
        self.connector = connector
        self.timing = timing
        self.chooseVideo = chooseVideo
    }

    public var state: ScreenSendState {
        lock.withLock { current }
    }

    /// Connects, pairs or waits for Allow as the TV asks, and starts the picture; `onState` says how it goes.
    public func start() {
        lock.withLock {
            guard task == nil else { return }
            task = Task { [self] in
                let words = await session()
                finish(words)
            }
        }
    }

    /// The code the TV shows, as typed in the app. Nil when the TV took it (the broadcast then goes on by itself),
    /// else why not, in words.
    public func enterCode(_ code: String) async -> String? {
        do {
            try await connector.pair(setup.receiver.id, code: code)
            return nil
        } catch {
            return Self.words(pairing: error.localizedDescription, tv: setup.receiver.name)
        }
    }

    /// The sender's own screen while it shows it (PROTOCOL.md 4, Turning): its picture's size the way it stands and
    /// its rotation from the screen's natural orientation. The receiver turns its picture and fits it.
    public func sendDisplay(current: String, rotation: Int) {
        guard let channel = lock.withLock({ channel }) else { return }
        let payload = DisplayPayload(current: current, rotation: ((rotation % 360) + 360) % 360)
        Task { _ = await channel.send(.display(payload)) }
    }

    /// Ends the broadcast here: the TV is told (its code taken down while it waits for one), nothing more is sent.
    public func stop() async {
        let (ctl, pairing, running) = lock.withLock { () -> (AsyncControlChannel?, Bool, Task<Void, Never>?) in
            stopping = true
            if case .pairing = current { return (channel, true, task) }
            return (channel, false, task)
        }
        if pairing {
            let id = setup.receiver.id
            await connector.cancelPairing(id)
            // The pairing task sees it within a moment; wait for it, so a new broadcast does not find it pending.
            let until = Date().addingTimeInterval(2)
            while Date() < until, ["allow", "code"].contains(connector.pairing(id)["step"] as? String ?? "") {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        if let ctl {
            await ctl.send(.stop(StopPayload()))
            await ctl.bye()
            await ctl.closeChannel("stopped")
        }
        if let running {
            await running.value
        } else {
            finish(nil)
        }
    }

    // MARK: - media, from the encoder's and ReplayKit's threads

    public func sendVideo(_ frame: [UInt8], ptsUS: UInt32, keyframe: Bool) {
        guard let tx = lock.withLock({ video }) else { return }
        tx.send(frame: frame, flags: keyframe ? .idr : [], ptsUS: ptsUS, hostLat: 0)
    }

    public func sendAudio(_ frame: [UInt8], ptsUS: UInt32) {
        guard let tx = lock.withLock({ audio }) else { return }
        tx.send(frame: frame, flags: [], ptsUS: ptsUS, hostLat: 0)
        diagAudioFrames += 1
        if diagAudioFrames <= 3 || diagAudioFrames % 200 == 0 {
            audioLog.error("send n=\(self.diagAudioFrames, privacy: .public) bytes=\(frame.count, privacy: .public) pts=\(ptsUS, privacy: .public)")
        }
    }

    /// The OpusHead (or any codec header) before the audio frames.
    public func sendAudioConfig(_ head: [UInt8], ptsUS: UInt32) {
        guard let tx = lock.withLock({ audio }) else { return }
        audioLog.error("head bytes=\(head.count, privacy: .public)")
        tx.send(frame: head, flags: .config, ptsUS: ptsUS, hostLat: 0)
    }

    /// Whether the TV asked for a fresh IDR since the last call (it lost a frame).
    public func takeKeyframeRequest() -> Bool {
        lock.withLock {
            defer { keyframeWanted = false }
            return keyframeWanted
        }
    }

    // MARK: - the session

    private var isStopping: Bool { lock.withLock { stopping } }

    /// The whole broadcast; returns why it ended, nil when stopped here.
    private func session() async -> String? {
        var r = setup.receiver
        set(.connecting)
        let hello = HelloPayload(app: setup.app, id: setup.id, name: setup.name, v: Int(Proto.version),
                                 want: ["mirror"])
        let pairUntil = Date().addingTimeInterval(timing.pairFor)
        var connection: Connection?
        while connection == nil {
            if isStopping { return nil }
            do {
                connection = try await connector.open(r, hello: hello, timeout: timing.connect)
            } catch let ConnectError.pairingNeeded(_, _, allowFirst) {
                set(.pairing(step: allowFirst ? "allow" : "code"))
                // Paired: connect again, now let in. Anything else ends it.
                if case let .ended(words) = await pairing(until: pairUntil) { return words }
            } catch let ConnectError.refused(why) {
                return Self.words(refused: why, tv: r.name)
            } catch {
                return Self.tr("Не удалось подключиться к «\(r.name)»: \(error.localizedDescription)",
                               uk: "Не вдалося підключитися до «\(r.name)»: \(error.localizedDescription)")
            }
        }
        guard let connection else { return nil }
        // The media goes where the control connection was made (of all its addresses, the first that answered).
        r = connection.receiver
        let ctl = connection.channel
        lock.withLock { channel = ctl }
        if isStopping { return nil }

        let welcome = Self.dictionary(connection.welcome)
        let codec = chooseVideo(welcome)
        let audioCodec = setup.pcmAudio
            ? Self.chooseAudio(welcome, from: setup.audioCodecs, preferQuality: setup.preferQualityAudio) : nil
        let sound = audioCodec != nil
        let opus = audioCodec == "audio/opus"
        let audioRate = opus ? 48_000 : setup.audioRate
        let audioFrameMs: Double = opus ? 5 : setup.audioFrameMs
        audioLog.error("codec=\(audioCodec ?? "none", privacy: .public) rate=\(audioRate, privacy: .public) frame=\(audioFrameMs, privacy: .public) sound=\(sound, privacy: .public)")
        let start = StartPayload(
            audio: audioCodec.map { StartAudioPayload(codec: $0, rate: audioRate, channels: 2, frame_ms: audioFrameMs) },
            mode: "mirror",
            video: StartVideoPayload(codec: codec, width: setup.width, height: setup.height, fps: setup.fps))
        let ready: ReadyPayload
        switch await startWhenAllowed(ctl, .start(start)) {
        case let .ready(r): ready = r
        case let .ended(words): return words
        }

        let seal: MediaSeal?
        do {
            seal = try MediaSeal.key(ready: ready).flatMap { MediaSeal(key: $0) }
        } catch {
            return "«\(r.name)»: \(error.localizedDescription)"
        }
        let videoPort = UInt16(truncatingIfNeeded: ready.video_port ?? 0)
        let audioPort = UInt16(truncatingIfNeeded: ready.audio_port ?? 0)
        // As the Mac sends: CS5 picture, CS6 sound, on the interface the TV was found on.
        guard videoPort > 0, let vtx = UdpSender.open(kind: .video, ip: r.address, port: videoPort,
                                                       interfaceIndex: r.interfaceIndex, dscp: 40, seal: seal,
                                                       from: ctl.localAddress) else {
            return Self.tr("«\(r.name)» не дал порт для изображения", uk: "«\(r.name)» не дав порт для зображення")
        }
        let atx = sound && audioPort > 0
            ? UdpSender.open(kind: .audio, ip: r.address, port: audioPort, interfaceIndex: r.interfaceIndex,
                             dscp: 48, seal: seal, from: ctl.localAddress)
            : nil
        lock.withLock {
            video = vtx
            audio = atx
            keyframeWanted = true
        }
        audioLog.error("audioPort=\(audioPort, privacy: .public) atx=\(atx != nil, privacy: .public)")
        if let audioCodec, atx != nil { onAudioCodec?(audioCodec) }
        set(.streaming(codec: codec, sealed: seal != nil))
        return await follow(ctl)
    }

    private enum PairOutcome { case paired, ended(String?) }

    /// While the TV asks about this phone: its Allow, then the code typed in the app (`enterCode`).
    private func pairing(until: Date) async -> PairOutcome {
        let r = setup.receiver
        var shown = ""
        while true {
            if isStopping { return .ended(nil) }
            let state = connector.pairing(r.id)
            let step = state["step"] as? String ?? ""
            switch step {
            case "paired":
                return .paired
            case "failed":
                return .ended(Self.words(pairing: state["reason"] as? String ?? "", tv: r.name))
            case "allow", "code":
                if step != shown {
                    shown = step
                    set(.pairing(step: step))
                }
            default:
                break
            }
            if Date() > until {
                await connector.cancelPairing(r.id)
                return .ended(Self.tr("«\(r.name)» ждал код слишком долго. Начните трансляцию снова.",
                                      uk: "«\(r.name)» надто довго чекав на код. Почніть трансляцію знову."))
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private enum StartOutcome { case ready(ReadyPayload), ended(String?) }

    /// Sends `start` until the TV takes it, as the Mac's Engine does: not_allowed for the start means its person has
    /// not pressed Allow yet (and nothing is said when they do); not_allowed for nothing, or "refused", is Deny.
    private func startWhenAllowed(_ ctl: AsyncControlChannel, _ start: Message) async -> StartOutcome {
        let tv = setup.receiver.name
        let until = Date().addingTimeInterval(timing.allowFor)
        var told = false
        while true {
            await ctl.send(start)
            guard let answer = await ctl.waitFor(["ready", "error"], timeout: timing.answer) else {
                if isStopping { return .ended(nil) }
                let closed = await ctl.isClosed
                return .ended(closed
                    ? Self.tr("«\(tv)» закрыл соединение", uk: "«\(tv)» закрив з’єднання")
                    : Self.tr("«\(tv)» не ответил на запрос показа", uk: "«\(tv)» не відповів на запит показу"))
            }
            if case let .ready(ready) = answer { return .ready(ready) }
            guard case let .error(e) = answer else {
                return .ended(Self.tr("«\(tv)» ответил непонятно", uk: "«\(tv)» відповів незрозуміло"))
            }
            let detail = e.detail ?? e.code ?? "refused"
            guard e.code == "not_allowed" else {
                return .ended(Self.tr("«\(tv)» не начал показ: \(detail)", uk: "«\(tv)» не почав показ: \(detail)"))
            }
            if e.for == nil || detail.contains("refused") {
                return .ended(Self.tr("На «\(tv)» отказали в подключении (\(detail))",
                                      uk: "На «\(tv)» відмовили в підключенні (\(detail))"))
            }
            if !told {
                told = true
                set(.waitingForAllow)
            }
            if Date() > until {
                return .ended(Self.tr("На «\(tv)» никто не нажал «Разрешить». Начните трансляцию снова.",
                                      uk: "На «\(tv)» ніхто не натиснув «Дозволити». Почніть трансляцію знову."))
            }
            try? await Task.sleep(for: .seconds(timing.allowRetry))
            if isStopping { return .ended(nil) }
        }
    }

    /// The TV's word while the picture plays: keyframe requests, and whatever ends it.
    private func follow(_ ctl: AsyncControlChannel) async -> String? {
        let tv = setup.receiver.name
        while true {
            guard let m = await ctl.waitFor(["keyframe", "stop", "bye", "error"], timeout: 5) else {
                if isStopping { return nil }
                if await ctl.isClosed {
                    return Self.tr("Связь с «\(tv)» потеряна", uk: "Зв’язок із «\(tv)» втрачено")
                }
                continue
            }
            switch m {
            case .keyframe:
                lock.withLock { keyframeWanted = true }
            case .stop:
                return isStopping ? nil : Self.tr("Трансляцию остановили на «\(tv)»", uk: "Трансляцію зупинили на «\(tv)»")
            case .bye:
                return isStopping ? nil : Self.tr("«\(tv)» закрыл соединение", uk: "«\(tv)» закрив з’єднання")
            case let .error(e) where e.for == nil || e.for == "start":
                return "«\(tv)»: \(e.detail ?? e.code ?? Self.tr("ошибка", uk: "помилка"))"
            default:
                // An error about something else (a request this sender did not make): not the picture's business.
                continue
            }
        }
    }

    private func finish(_ words: String?) {
        let (ctl, first) = lock.withLock { () -> (AsyncControlChannel?, Bool) in
            guard !over else { return (nil, false) }
            over = true
            video = nil
            audio = nil
            let c = channel
            channel = nil
            return (c, true)
        }
        guard first else { return }
        if let ctl {
            Task {
                await ctl.bye()
                await ctl.closeChannel("broadcast over")
            }
        }
        set(.ended(words))
    }

    private func set(_ next: ScreenSendState) {
        let changed = lock.withLock { () -> Bool in
            if case .ended = current { return false }
            current = next
            return true
        }
        if changed { onState?(next) }
    }

    // MARK: - words and the welcome

    /// Ukrainian for a phone that has it before Russian among its languages; the app's and the extension's words are
    /// in Russian for every other phone.
    public static let prefersUkrainian: Bool = readsUkrainian(Locale.preferredLanguages)

    static func readsUkrainian(_ preferred: [String]) -> Bool {
        language(preferred) == "uk"
    }

    /// The Russian words, or the Ukrainian ones (`prefersUkrainian`).
    public static func tr(_ ru: String, uk: String) -> String {
        prefersUkrainian ? uk : ru
    }

    /// The Connector's refusal (another certificate than the paired one, a receiver that let this phone in unpaired,
    /// a paired one that now offers no TLS), in the phone's words: its own `luchctl forget` hint means nothing here.
    static func words(refused why: String, tv: String, language: String = phoneLanguage) -> String {
        func say(_ ru: String, _ uk: String, _ en: String) -> String {
            language == "uk" ? uk : language == "ru" ? ru : en
        }
        let forgetRU: String = "Если Луч на телевизоре переустановили или сбросили, в приложении Луч откройте "
            + "«Настройки» → «Забыть телевизоры» и начните трансляцию снова: «\(tv)» покажет новый код."
        let forgetUK: String = "Якщо Luch на телевізорі перевстановили або скинули, у застосунку Luch відкрийте "
            + "«Налаштування» → «Забути телевізори» і почніть трансляцію знову: «\(tv)» покаже новий код."
        let forgetEN: String = "If Luch on the TV was reinstalled or reset, open Settings → Forget TVs in the Luch "
            + "app and start the broadcast again: \(tv) will show a new code."
        let forget = say(forgetRU, forgetUK, forgetEN)
        if why.contains(pinMismatch) {
            return say("«\(tv)» показал не тот ключ, с которым это устройство сопрягалось: подключение отменено. ",
                       "«\(tv)» показав не той ключ, з яким цей пристрій сполучався: підключення скасовано. ",
                       "\(tv) showed another key than the one this device paired with: not connected. ") + forget
        }
        if why.contains("offers no encryption") {
            let ru: String = "«\(tv)» был сопряжён, а теперь не предлагает шифрования: подключение отменено "
                + "(это может быть другое устройство под его именем или старый Луч). "
            let uk: String = "«\(tv)» був сполучений, а тепер не пропонує шифрування: підключення скасовано "
                + "(це може бути інший пристрій під його іменем або старий Luch). "
            let en: String = "\(tv) was paired but now offers no encryption: not connected (another device under "
                + "its name, or an older Luch). "
            return say(ru, uk, en) + forget
        }
        if why.contains("without pairing") {
            return say("«\(tv)» пустил это устройство без сопряжения: ему нельзя доверять, ничего не отправлено.",
                       "«\(tv)» впустив цей пристрій без сполучення: йому не можна довіряти, нічого не надіслано.",
                       "\(tv) let this device in without pairing: not trusted, nothing sent.")
        }
        return say("«\(tv)» не принят: \(why)", "«\(tv)» не прийнято: \(why)", "\(tv) refused: \(why)")
    }

    /// Ukrainian or Russian, whichever comes first among the languages, as `tr` chooses between them; English when
    /// neither is there.
    static func language(_ preferred: [String]) -> String {
        guard let own = preferred.first(where: { $0.hasPrefix("uk") || $0.hasPrefix("ru") }) else { return "en" }
        return own.hasPrefix("uk") ? "uk" : "ru"
    }

    /// The refusal's language.
    static var phoneLanguage: String {
        language(Locale.preferredLanguages)
    }

    /// Settings → Forget TVs in the app, carried over the line (BroadcastLink `forget`): the extension's pin of one
    /// receiver, or of all (nil); the next broadcast to it pairs again with a new code. Returns how many it forgot.
    @discardableResult
    public static func forget(_ id: String?, connector: Connector = .shared) -> Int {
        let ids = id.map { [$0] } ?? connector.paired().compactMap { $0["id"] as? String }
        return ids.filter { (try? connector.forget($0)) != nil }.count
    }

    /// A pairing that did not end paired (Pairing.explain's words, in English, turned into the person's).
    static func words(pairing reason: String, tv: String) -> String {
        if reason.contains("wrong code") || reason.contains("code check") || reason.contains("digits") {
            return Self.tr("Неверный код. Начните трансляцию снова: «\(tv)» покажет новый код.",
                           uk: "Неправильний код. Почніть трансляцію знову: «\(tv)» покаже новий код.")
        }
        if reason.contains("refused the connection") {
            return Self.tr("На «\(tv)» отказали в подключении", uk: "На «\(tv)» відмовили в підключенні")
        }
        if reason.contains("ignores this computer") || reason.contains("refused too often") {
            let ru: String = "«\(tv)» временно не принимает это устройство после отказов. Его можно разблокировать "
                + "в настройках Луча на телевизоре. (\(reason))"
            let uk: String = "«\(tv)» тимчасово не приймає цей пристрій після відмов. Його можна розблокувати "
                + "в налаштуваннях Luch на телевізорі. (\(reason))"
            return Self.tr(ru, uk: uk)
        }
        if reason.contains("in time") || reason.contains("timeout") {
            return Self.tr("На «\(tv)» никто не ответил вовремя. Начните трансляцию снова.",
                           uk: "На «\(tv)» ніхто не відповів вчасно. Почніть трансляцію знову.")
        }
        if reason.contains("closed on") {
            return Self.tr("Запрос закрыли на «\(tv)»", uk: "Запит закрили на «\(tv)»")
        }
        return Self.tr("Сопряжение с «\(tv)» не получилось: \(reason)",
                       uk: "Не вдалося сполучитися з «\(tv)»: \(reason)")
    }

    /// The welcome as plain JSON, for the codec choice.
    static func dictionary(_ welcome: Message) -> [String: Any] {
        guard let line = ControlLine.encode(welcome),
              let object = try? JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any] else { return [:] }
        return object
    }

    /// The TV plays PCM sound: in its decoders, or in `hw.audio`.
    static func playsPCM(_ welcome: [String: Any]) -> Bool {
        let decoders = welcome["decoders"] as? [String] ?? []
        let hw = (welcome["hw"] as? [String: Any])?["audio"] as? [String] ?? []
        return decoders.contains("audio/pcm") || hw.contains("audio/pcm")
    }

    /// The shared codec: quality (PCM) when the channel is known wide, otherwise speed (Opus), with fallbacks.
    static func chooseAudio(_ welcome: [String: Any], from codecs: [String], preferQuality: Bool) -> String? {
        let decoders = welcome["decoders"] as? [String] ?? []
        let hw = (welcome["hw"] as? [String: Any])?["audio"] as? [String] ?? []
        let receiver = Set(decoders + hw)
        let pcm = codecs.contains("audio/pcm") && receiver.contains("audio/pcm")
        let opus = codecs.contains("audio/opus") && receiver.contains("audio/opus")
        if preferQuality, pcm { return "audio/pcm" }
        if opus { return "audio/opus" }
        if pcm { return "audio/pcm" }
        return nil
    }
}
