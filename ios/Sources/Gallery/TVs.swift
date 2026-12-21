// The TVs this phone can show its photos and videos on: found by Bonjour the way the Mac finds them (LuchNet's
// Discovery, with the interface each one is on), one chosen and remembered, and one cast channel to it (TLS and the
// pairing code when it offers them, PROTOCOL.md 3a). Mirroring the screen uses the same choice.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchCast
import LuchNet
import LuchProto
import LuchScreenSend
import Observation
import UIKit

@MainActor
@Observable
final class TVs {
    /// Where pairing with a TV stands, for the code sheet.
    struct Pairing: Equatable, Identifiable {
        var id: String
        var name: String
        /// "allow" (the TV asks its person first), "code" (type the code it shows), "failed".
        var step: String
        var reason: String?
        /// The broadcast extension's pairing (its own certificate, PROTOCOL.md 3a): the code goes to it over the
        /// loopback line, not to this app's Connector.
        var viaBroadcast = false
        /// The in-app ScreenCaptureKit sender (iOS 27): the code goes to its ScreenSender.
        var viaMirror = false
    }

    private(set) var list: [Receiver] = []
    private(set) var chosenID: String? = UserDefaults.standard.string(forKey: "gallery.tv")
    private(set) var session: CastSession?
    private(set) var connecting = false
    /// The TV asking for its code now; the code sheet is up while it is set. Set to nil (the sheet closed) while that
    /// pairing still goes on, the TV is told at once and takes its code down.
    var pairing: Pairing? {
        didSet {
            guard let old = oldValue,
                  pairing?.id != old.id || pairing?.viaBroadcast != old.viaBroadcast
                    || pairing?.viaMirror != old.viaMirror
            else { return }
            if old.viaMirror {
                // The mirror sender times out or ends on its own; the card closing does not cancel its pairing.
            } else if !old.viaBroadcast {
                Task { await Connector.shared.cancelPairing(old.id) }
            } else if !settlingBroadcast, ["allow", "code"].contains(old.step) {
                // The person closed the card while the TV still asks: the extension gives up and ends the broadcast.
                configServer.send(.cancelPairing)
            }
        }
    }
    /// The extension itself moved its pairing on (paired, failed): closing the card then gives nothing up.
    private var settlingBroadcast = false
    /// The last thing that went wrong, in words, for a banner.
    var problem: String?
    /// What the broadcast extension last said it is doing, or how the broadcast ended; empty before any.
    private(set) var broadcastStatus = ""
    /// The extension ended with words (not stopped on the phone): `broadcastStatus` is an error.
    private(set) var broadcastFailed = false
    /// The iOS 27 in-app screen sender; only its protocol is visible to the rest of this target.
    private var mirror: (any Mirroring)?
    private(set) var mirroring = false

    /// Every message of the open session, on the main actor.
    var onMessage: ((Message) -> Void)?

    /// The phone's browser receiver: its page, its question, its browsers among the TVs.
    let web = WebBrowsers()
    private let discovery = Discovery()
    private let configServer = ConfigServer()
    private var poll: Task<Void, Never>?

    var chosen: Receiver? { list.first { $0.id == chosenID } }

    init() {
        configServer.onPairing = { [weak self] id, name, step, reason in
            log("broadcast: pairing \(step) name=\(name) reason=\(reason ?? "-")")
            self?.broadcastPairing(id: id, name: name, step: step, reason: reason)
        }
        configServer.onStatus = { [weak self] text in
            log("broadcast: status \(text)")
            self?.broadcastStatus = text
            self?.broadcastFailed = false
        }
        configServer.onEnded = { [weak self] words in
            log("broadcast: ended \(words ?? "stopped")")
            self?.broadcastStatus = words ?? tr("Трансляция остановлена", uk: "Трансляцію зупинено")
            self?.broadcastFailed = words != nil
        }
        configServer.forgetAll = Self.forgetBroadcastPins
        configServer.onForgetSent = { Self.forgetBroadcastPins = false }
        Connector.shared.onPairChanged = { [weak self] id, state in
            let step = state["step"] as? String ?? ""
            let name = state["name"] as? String ?? id
            let reason = state["reason"] as? String
            Task { @MainActor in self?.pairingChanged(id: id, name: name, step: step, reason: reason) }
        }
        web.onChange = { [weak self] in self?.refresh() }
        web.onNewReceiver = { [weak self] r in self?.choose(r) }
    }

    func start() {
        // The browser receiver runs beside the TVs: a TV's own browser needs no app.
        web.start()
        if let fake = GalleryDebug.fakeTV {
            // Screenshots and tests on the simulator: one receiver on loopback, nothing announced or looked for; the
            // broadcast extension mirrors to it (its debug build on the simulator lets loopback through).
            list = [fake]
            chosenID = fake.id
            configServer.target = chosen.map { BroadcastLink.Target($0, divisor: CodecSettings.streamDivisor) }
            startConfigServer()
            return
        }
        guard poll == nil else { return }
        startConfigServer()
        discovery.onUpdate = nil
        discovery.start()
        // Discovery calls back on its own threads; the list is read here a few times a second instead.
        poll = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func startConfigServer() {
        if !configServer.start() {
            broadcastStatus = tr("Повтор экрана недоступен: порт \(BroadcastLink.port) занят другим приложением",
                                 uk: "Дублювання екрана недоступне: порт \(BroadcastLink.port) зайнятий іншим застосунком")
            broadcastFailed = true
        }
    }

    /// Settings → Forget TVs: the broadcast extension forgets its pins the next time it starts (it runs only while
    /// it broadcasts). Kept until it was told.
    static var forgetBroadcastPins: Bool {
        get { UserDefaults.standard.bool(forKey: "broadcast.forgetPins") }
        set { UserDefaults.standard.set(newValue, forKey: "broadcast.forgetPins") }
    }

    /// Forgets every TV this app paired with, and has the broadcast extension forget its own at its next start.
    func forgetPairings() {
        for p in Connector.shared.paired() {
            if let id = p["id"] as? String { try? Connector.shared.forget(id) }
        }
        Self.forgetBroadcastPins = true
        configServer.forgetAll = true
    }

    private func refresh() {
        web.refresh()
        // This device's addresses of both families (a receiver is found at an IPv6 one too).
        let mine = Set(netInterfaces().map { HostAddress(ipv4: $0.addr).bytes } + netInterfaces6().map(\.addr))
        // This device announces itself as a receiver too: it is not a TV to show things on.
        let found = discovery.all().filter { r in HostAddress(r.address).map { !mine.contains($0.bytes) } ?? true }
        // A browser is a receiver on loopback, so it is added after the LAN receivers are filtered.
        var all = found
        for r in web.receivers where !all.contains(where: { $0.id == r.id }) { all.append(r) }
        if all.map(\.id) != list.map(\.id) || all.map(\.address) != list.map(\.address) { list = all }
        // A browser that went away is no longer a target.
        if let id = chosenID, id.hasPrefix("web-"), !all.contains(where: { $0.id == id }) {
            chosenID = nil
            let old = session
            session = nil
            Task { await old?.close() }
        }
        // The broadcast extension mirrors to the chosen TV, also the one remembered from the last launch (only
        // choosing it again set this before, so a broadcast after a restart found no TV).
        configServer.target = chosen.map { BroadcastLink.Target($0, divisor: CodecSettings.streamDivisor) }
        keepBrowserAwake()
    }

    /// The silent audio that keeps this app (and the page's server) running in the background, only while a browser
    /// that is a receiver now is the chosen one: the broadcast goes to it through this app. App Review may question
    /// a silent audio session; it is never on otherwise.
    private func keepBrowserAwake() {
        let id = chosenID ?? ""
        BackgroundKeeper.shared.browser(id.hasPrefix("web-") && web.receivers.contains { $0.id == id })
    }

    /// Settings → stream divisor: the next extension connection gets the new value in its target.
    func refreshBroadcastTarget() {
        configServer.target = chosen.map { BroadcastLink.Target($0, divisor: CodecSettings.streamDivisor) }
    }

    func choose(_ r: Receiver) {
        guard r.id != chosenID else { return }
        if mirroring {
            mirror?.stop()
            mirror = nil
            mirroring = false
            if pairing?.viaMirror == true { pairing = nil }
        }
        chosenID = r.id
        // A browser's id lasts only while its page is open; the remembered TV stays a real TV.
        if !r.id.hasPrefix("web-") { UserDefaults.standard.set(r.id, forKey: "gallery.tv") }
        // The broadcast extension mirrors to the same TV.
        configServer.target = BroadcastLink.Target(r, divisor: CodecSettings.streamDivisor)
        keepBrowserAwake()
        let old = session
        session = nil
        Task { await old?.close() }
    }

    /// The cast channel to the chosen TV, opened now when there is none (or the old one closed).
    func connect() async throws -> CastSession {
        if let session, !session.isOver, await session.isOpen { return session }
        guard let r = chosen else { throw CastError.bad(tr("Выберите телевизор", uk: "Виберіть телевізор")) }
        connecting = true
        defer { connecting = false }
        do {
            let s = try await CastSession.open(r, id: Self.senderID, name: UIDevice.current.name, app: Self.app)
            s.onMessage = { [weak self] m in Task { @MainActor in self?.onMessage?(m) } }
            session = s
            problem = nil
            return s
        } catch let ConnectError.pairingNeeded(id, name, allowFirst) {
            pairing = Pairing(id: id, name: name, step: allowFirst ? "allow" : "code")
            throw ConnectError.pairingNeeded(id: id, name: name, allowFirst: allowFirst)
        }
    }

    /// The code typed for the TV that asked; the next `connect` gets in.
    func pair(code: String) async {
        guard let p = pairing else { return }
        if p.viaMirror {
            guard let mirror = mirror else { return }
            if let why = await mirror.enterCode(code) {
                pairing?.step = "failed"
                pairing?.reason = why
            }
            return
        }
        if p.viaBroadcast {
            // The extension checks it with the TV and says how it went (paired closes the card). No extension on the
            // line: the broadcast is over, and the code would go nowhere.
            if !configServer.send(.code(code)) {
                pairing?.step = "failed"
                pairing?.reason = tr("Трансляция уже закончилась: код никуда не ушёл. Начните повтор экрана снова.",
                                     uk: "Трансляція вже закінчилася: код нікуди не надіслано. Почніть дублювання екрана знову.")
            }
            return
        }
        do {
            try await Connector.shared.pair(p.id, code: code)
            pairing = nil
        } catch {
            pairing?.step = "failed"
            pairing?.reason = error.localizedDescription
        }
    }

    /// iOS 27: ScreenCaptureKit takes the screen in this app. The picker comes first, then the stream and the
    /// same ScreenSender the broadcast extension uses on iOS 18–26.
    func startScreenMirror() {
        #if targetEnvironment(simulator)
        broadcastStatus = tr("Повтор экрана недоступен в симуляторе: нужен iPhone с iOS 27",
                             uk: "Дублювання екрана недоступне в симуляторі: потрібен iPhone з iOS 27")
        broadcastFailed = true
        #else
        guard let r = chosen, !mirroring else { return }
        if #available(iOS 27.0, *) {
            let mirror = ScreenMirror(receiver: r, id: Self.senderID, name: UIDevice.current.name, app: Self.app)
            mirror.onState = { [weak self] state in
                Task { @MainActor in self?.mirrorChanged(state, receiver: r) }
            }
            mirror.onStatus = { [weak self] text in
                Task { @MainActor in
                    self?.broadcastStatus = text
                    self?.broadcastFailed = false
                }
            }
            self.mirror = mirror
            mirroring = true
            broadcastFailed = false
            mirror.start()
        }
        #endif
    }

    func stopScreenMirror() {
        mirror?.stop()
    }

    private func mirrorChanged(_ state: ScreenSendState, receiver: Receiver) {
        switch state {
        case .connecting:
            broadcastStatus = tr("Подключаюсь к «\(receiver.name)»", uk: "Підключаюся до «\(receiver.name)»")
            broadcastFailed = false
        case let .pairing(step):
            pairing = Pairing(id: receiver.id, name: receiver.name, step: step, viaMirror: true)
            broadcastStatus = step == "allow"
                ? tr("Разрешите подключение на «\(receiver.name)»",
                     uk: "Дозвольте підключення на «\(receiver.name)»")
                : tr("Введите код с экрана «\(receiver.name)»",
                     uk: "Введіть код з екрана «\(receiver.name)»")
        case .waitingForAllow:
            pairing = Pairing(id: receiver.id, name: receiver.name, step: "allow", viaMirror: true)
            broadcastStatus = tr("Нажмите «Разрешить» на «\(receiver.name)»",
                                 uk: "Натисніть «Дозволити» на «\(receiver.name)»")
        case let .streaming(codec, sealed):
            if pairing?.viaMirror == true { pairing = nil }
            let name = codec == "video/avc" ? "H.264" : "HEVC"
            broadcastStatus = tr("Показываю на «\(receiver.name)»: \(name)",
                                 uk: "Показую на «\(receiver.name)»: \(name)")
                + (sealed ? tr(", зашифровано", uk: ", зашифровано")
                    : tr(", без шифрования", uk: ", без шифрування"))
            broadcastFailed = false
        case let .ended(words):
            if pairing?.viaMirror == true { pairing = nil }
            broadcastStatus = words ?? tr("Трансляция остановлена", uk: "Трансляцію зупинено")
            broadcastFailed = words != nil
            mirror = nil
            mirroring = false
        }
    }

    func disconnect() {
        let old = session
        session = nil
        Task { await old?.close() }
    }

    /// The broadcast extension's pairing with the TV, as it reports it over the loopback line.
    private func broadcastPairing(id: String, name: String, step: String, reason: String?) {
        settlingBroadcast = true
        defer { settlingBroadcast = false }
        switch step {
        case "allow", "code":
            pairing = Pairing(id: id, name: name, step: step, reason: reason, viaBroadcast: true)
        case "paired":
            if pairing?.viaBroadcast == true { pairing = nil }
        case "failed":
            if pairing?.viaBroadcast == true {
                pairing = Pairing(id: id, name: name, step: step, reason: reason, viaBroadcast: true)
            }
        default:
            break
        }
    }

    private func pairingChanged(id: String, name: String, step: String, reason: String?) {
        switch step {
        case "paired":
            if pairing?.id == id { pairing = nil }
        case "allow", "code":
            pairing = Pairing(id: id, name: name, step: step)
        case "failed":
            if pairing?.id == id { pairing = Pairing(id: id, name: name, step: step, reason: reason) }
        default:
            break
        }
    }

    /// This phone's id in every hello: made once, kept with the app.
    static let senderID: String = {
        let key = "sender.id"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    static let app: String = {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return "luch-ios/\(v)"
    }()
}

/// Debug-only: `-luchFakeTV 127.0.0.1:47999` (or `127.0.0.1:47999:47998` with a TLS port, to pair) puts one receiver on loopback in the list (a test receiver on this Mac,
/// for the simulator), and the app then neither announces itself nor looks for others.
enum GalleryDebug {
    static let fakeTV: Receiver? = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-luchFakeTV"), i + 1 < args.count else { return nil }
        // host:port, or host:port:tls for a test receiver that pairs (its TLS port).
        let parts = args[i + 1].split(separator: ":")
        guard parts.count == 2 || parts.count == 3, let port = UInt16(parts[1]) else { return nil }
        let tls = parts.count == 3 ? UInt16(parts[2]) ?? 0 : 0
        return Receiver(id: "fake-tv", name: "Living room TV", model: "Luch", address: String(parts[0]),
                        interfaceName: "lo0", interfaceIndex: 0, port: port, service: "Living room TV", tlsPort: tls)
        #else
        return nil
        #endif
    }()

    /// `-luchTab gallery|tvs|receive|settings`: the tab to open, for screenshots.
    static let tab: String? = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-luchTab"), i + 1 < args.count else { return nil }
        return args[i + 1]
        #else
        return nil
        #endif
    }()

    /// `-luchShow N`: show the Nth item of Recents at launch and open the controller, for screenshots.
    static let show: Int? = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-luchShow"), i + 1 < args.count else { return nil }
        return Int(args[i + 1])
        #else
        return nil
        #endif
    }()
}
