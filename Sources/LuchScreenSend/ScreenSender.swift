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
    /// The phone sends its sound (false: the picture alone).
    public var pcmAudio: Bool
    /// The sound formats this sender can send (48 kHz stereo, 5 ms frames). Which one goes is the receiver's
    /// choice: the first of its `hw.audio` that is here (PROTOCOL.md 5).
    public var audioCodecs: [String]

    public init(receiver: Receiver, id: String, name: String, app: String, width: Int, height: Int, fps: Int,
                pcmAudio: Bool = true, audioCodecs: [String] = ["audio/pcm"]) {
        self.receiver = receiver
        self.id = id
        self.name = name
        self.app = app
        self.width = width
        self.height = height
        self.fps = fps
        self.pcmAudio = pcmAudio
        self.audioCodecs = audioCodecs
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
    /// The sound format the receiver chose, once its media ports are open (before the first frame is wanted).
    public var onAudioCodec: (@Sendable (String) -> Void)?
    /// A later start (the size changed) was taken: the TV's new ports are open and an IDR is wanted.
    public var onResized: (@Sendable (_ width: Int, _ height: Int) -> Void)?

    private let setup: ScreenSendSetup
    private let connector: Connector
    private let timing: Timing
    private let chooseVideo: @Sendable ([String: Any]) -> String

    private let lock = NSLock()
    private var current: ScreenSendState = .connecting
    private var over = false
    private var stopping = false
    private var channel: AsyncControlChannel?
    private var video: UdpSender?
    private var audio: UdpSender?
    private var keyframeWanted = false
    private var task: Task<Void, Never>?
    /// The OpusHead, sent before the first sound frame on each port and before every IDR (PROTOCOL.md 4, Audio).
    private var audioHead: [UInt8]?
    /// Whether the OpusHead went to the current sound port: the first Opus frame on new ports (after `ready`, and
    /// after each later start) goes after it, never before.
    private var headSent = false
    /// What the session agreed at its first start: a later one sends the same with a new size.
    private var agreed: (codec: String, audio: String?, fps: Int)?
    /// The size of the last `start` sent, and of one sent but not answered yet.
    private var size: (width: Int, height: Int)
    private var resizing: (width: Int, height: Int)?

    /// `chooseVideo`: the codec to send, as a MIME type, from the TV's welcome (what this device can encode is the
    /// caller's business: CodecChoice in the iOS app).
    public init(_ setup: ScreenSendSetup, connector: Connector = .shared, timing: Timing = Timing(),
                chooseVideo: @escaping @Sendable ([String: Any]) -> String) {
        self.setup = setup
        self.connector = connector
        self.timing = timing
        self.chooseVideo = chooseVideo
        size = (setup.width, setup.height)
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

    /// The picture's size changed (the phone turned): a new `start` on the same connection with the new size
    /// (PROTOCOL.md 4, "A later start in the same session"). Until the TV's `ready` nothing is sent (its old ports
    /// would get a picture of the wrong size); then `onResized` and an IDR. False before the first start was taken.
    @discardableResult
    public func resize(width: Int, height: Int, fps: Int? = nil) -> Bool {
        let (ctl, start) = lock.withLock { () -> (AsyncControlChannel?, Message?) in
            guard let ctl = channel, let a = agreed, !over, !stopping else { return (nil, nil) }
            if let fps { agreed?.fps = fps }
            guard resizing.map({ $0 != (width, height) }) ?? (size != (width, height)) else { return (nil, nil) }
            resizing = (width, height)
            video = nil
            audio = nil
            return (ctl, .start(Self.start(codec: a.codec, audio: a.audio, width: width, height: height,
                                           fps: fps ?? a.fps)))
        }
        guard let ctl, let start else { return false }
        Task { _ = await ctl.send(start) }
        return true
    }

    static func start(codec: String, audio: String?, width: Int, height: Int, fps: Int) -> StartPayload {
        StartPayload(
            audio: audio.map { StartAudioPayload(codec: $0, rate: 48_000, channels: 2, frame_ms: 5) },
            mode: "mirror",
            video: StartVideoPayload(codec: codec, width: width, height: height, fps: fps))
    }

    /// The OpusHead to send before the first sound frame and every IDR (nil for PCM, which has none).
    public func setAudioHead(_ head: [UInt8]?) {
        lock.withLock { audioHead = head }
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
        let (tx, atx, head) = lock.withLock { () -> (UdpSender?, UdpSender?, [UInt8]?) in
            guard let tx = video else { return (nil, nil, nil) }
            // The OpusHead again with every IDR: a receiver that joined late or lost it starts there. The first one
            // on these ports goes under the lock, so no sound frame can pass it.
            let first = keyframe && sendHeadIfNeeded(ptsUS: ptsUS)
            return (tx, keyframe && !first ? audio : nil, audioHead)
        }
        guard let tx else { return }
        if let atx, let head { atx.send(frame: head, flags: .config, ptsUS: ptsUS, hostLat: 0) }
        tx.send(frame: frame, flags: keyframe ? .idr : [], ptsUS: ptsUS, hostLat: 0)
    }

    public func sendAudio(_ frame: [UInt8], ptsUS: UInt32) {
        let tx = lock.withLock { () -> UdpSender? in
            // Opus: the OpusHead first (PROTOCOL.md 4), before the first frame on these ports.
            sendHeadIfNeeded(ptsUS: ptsUS)
            return audio
        }
        guard let tx else { return }
        tx.send(frame: frame, flags: [], ptsUS: ptsUS, hostLat: 0)
    }

    /// Under `lock`: the OpusHead to ports that have not had it yet (nil head: PCM, which has none).
    /// Returns whether it went now.
    @discardableResult
    private func sendHeadIfNeeded(ptsUS: UInt32) -> Bool {
        guard !headSent, let atx = audio, let head = audioHead else { return false }
        atx.send(frame: head, flags: .config, ptsUS: ptsUS, hostLat: 0)
        headSent = true
        return true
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
        let audioCodec = setup.pcmAudio ? Self.chooseAudio(welcome, from: setup.audioCodecs) : nil
        let sound = audioCodec != nil
        let start = Self.start(codec: codec, audio: audioCodec, width: setup.width, height: setup.height,
                               fps: setup.fps)
        let ready: ReadyPayload
        switch await startWhenAllowed(ctl, .start(start)) {
        case let .ready(r): ready = r
        case let .ended(words): return words
        }

        let opened: Media
        switch await open(ready, r, ctl, sound: sound) {
        case let .success(m): opened = m
        case let .failure(why): return why.words
        }
        // The sound's format is settled before its first frame can go: the encoder (Opus) is made on this call.
        if let audioCodec, opened.audio != nil { onAudioCodec?(audioCodec) }
        lock.withLock {
            video = opened.video
            audio = opened.audio
            headSent = false
            agreed = (codec, opened.audio != nil ? audioCodec : nil, setup.fps)
            keyframeWanted = true
        }
        set(.streaming(codec: codec, sealed: opened.sealed))
        return await follow(ctl, receiver: r)
    }

    private struct Media {
        var video: UdpSender
        var audio: UdpSender?
        var sealed: Bool
    }

    private struct Words: Error { var words: String }

    /// The media ports `ready` gave, with its key.
    private func open(_ ready: ReadyPayload, _ r: Receiver, _ ctl: AsyncControlChannel,
                      sound: Bool) async -> Result<Media, Words> {
        let seal: MediaSeal?
        do {
            seal = try MediaSeal.key(ready: ready).flatMap { MediaSeal(key: $0) }
        } catch {
            return .failure(Words(words: "«\(r.name)»: \(error.localizedDescription)"))
        }
        let videoPort = UInt16(truncatingIfNeeded: ready.video_port ?? 0)
        let audioPort = UInt16(truncatingIfNeeded: ready.audio_port ?? 0)
        let local = ctl.localAddress
        // As the Mac sends: CS5 picture, CS6 sound, on the interface the TV was found on.
        guard videoPort > 0, let vtx = UdpSender.open(kind: .video, ip: r.address, port: videoPort,
                                                       interfaceIndex: r.interfaceIndex, dscp: 40, seal: seal,
                                                       from: local) else {
            return .failure(Words(words: Self.tr("«\(r.name)» не дал порт для изображения",
                                                 uk: "«\(r.name)» не дав порт для зображення")))
        }
        let atx = sound && audioPort > 0
            ? UdpSender.open(kind: .audio, ip: r.address, port: audioPort, interfaceIndex: r.interfaceIndex,
                             dscp: 48, seal: seal, from: local)
            : nil
        return .success(Media(video: vtx, audio: atx, sealed: seal != nil))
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
    private func follow(_ ctl: AsyncControlChannel, receiver r: Receiver) async -> String? {
        let tv = setup.receiver.name
        while true {
            guard let m = await ctl.waitFor(["keyframe", "stop", "bye", "error", "ready"], timeout: 5) else {
                if isStopping { return nil }
                if await ctl.isClosed {
                    return Self.tr("Связь с «\(tv)» потеряна", uk: "Зв’язок із «\(tv)» втрачено")
                }
                continue
            }
            switch m {
            case .keyframe:
                lock.withLock { keyframeWanted = true }
            case let .ready(ready):
                // The answer to a later start: new ports (and over TLS a new key), the picture at its new size.
                guard let wanted = lock.withLock({ resizing }) else { continue }
                let sound = lock.withLock { agreed?.audio != nil }
                switch await open(ready, r, ctl, sound: sound) {
                case let .failure(why): return why.words
                case let .success(m):
                    let current = lock.withLock { () -> (Int, Int)? in
                        // Another turn while this one was answered: its own start is on the way, wait for that.
                        guard let now = resizing, now == wanted else { return nil }
                        resizing = nil
                        size = wanted
                        video = m.video
                        audio = m.audio
                        headSent = false
                        keyframeWanted = true
                        return wanted
                    }
                    if let current { onResized?(current.0, current.1) }
                }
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

    /// The sound format (PROTOCOL.md 5): the first of the receiver's `hw.audio` this sender can send; with no list
    /// (an older receiver, which plays Opus only) `audio/opus`; nil when there is none of them here.
    static func chooseAudio(_ welcome: [String: Any], from codecs: [String]) -> String? {
        guard let hw = (welcome["hw"] as? [String: Any])?["audio"] as? [String] else {
            return codecs.contains("audio/opus") ? "audio/opus" : nil
        }
        return hw.first { codecs.contains($0) }
    }
}
