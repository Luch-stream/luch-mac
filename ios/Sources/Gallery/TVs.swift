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
    }

    private(set) var list: [Receiver] = []
    private(set) var chosenID: String? = UserDefaults.standard.string(forKey: "gallery.tv")
    private(set) var session: CastSession?
    private(set) var connecting = false
    /// The TV asking for its code now; the code sheet is up while it is set. Set to nil (the sheet closed) while that
    /// pairing still goes on, the TV is told at once and takes its code down.
    var pairing: Pairing? {
        didSet {
            guard let old = oldValue, pairing?.id != old.id || pairing?.viaBroadcast != old.viaBroadcast else { return }
            if !old.viaBroadcast {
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

    /// Every message of the open session, on the main actor.
    var onMessage: ((Message) -> Void)?

    private let discovery = Discovery()
    private let configServer = ConfigServer()
    private var poll: Task<Void, Never>?

    var chosen: Receiver? { list.first { $0.id == chosenID } }

    init() {
        configServer.onPairing = { [weak self] id, name, step, reason in
            self?.broadcastPairing(id: id, name: name, step: step, reason: reason)
        }
        configServer.onStatus = { [weak self] text in
            self?.broadcastStatus = text
            self?.broadcastFailed = false
        }
        configServer.onEnded = { [weak self] words in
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
    }

    func start() {
        if let fake = GalleryDebug.fakeTV {
            // Screenshots and tests on the simulator: one receiver on loopback, nothing announced or looked for; the
            // broadcast extension mirrors to it (its debug build on the simulator lets loopback through).
            list = [fake]
            chosenID = chosenID ?? fake.id
            configServer.target = chosen.map(BroadcastLink.Target.init)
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
        // This device's addresses of both families (a receiver is found at an IPv6 one too).
        let mine = Set(netInterfaces().map { HostAddress(ipv4: $0.addr).bytes } + netInterfaces6().map(\.addr))
        // This device announces itself as a receiver too: it is not a TV to show things on.
        let found = discovery.all().filter { r in HostAddress(r.address).map { !mine.contains($0.bytes) } ?? true }
        if found.map(\.id) != list.map(\.id) || found.map(\.address) != list.map(\.address) { list = found }
        // The broadcast extension mirrors to the chosen TV, also the one remembered from the last launch (only
        // choosing it again set this before, so a broadcast after a restart found no TV).
        configServer.target = chosen.map(BroadcastLink.Target.init)
    }

    func choose(_ r: Receiver) {
        guard r.id != chosenID else { return }
        chosenID = r.id
        UserDefaults.standard.set(r.id, forKey: "gallery.tv")
        // The broadcast extension mirrors to the same TV.
        configServer.target = BroadcastLink.Target(r)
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
