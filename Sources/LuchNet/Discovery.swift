// Bonjour discovery and publishing via the DNS-SD C API: it hands out the interface index per result,
// which is exactly what PROTOCOL.md §2 needs to keep the stream off a VPN default route.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import dnssd
import LuchProto

public struct Receiver: Sendable {
    public var id: String
    public var name: String
    public var model: String
    public var address: String
    public var interfaceName: String
    public var interfaceIndex: UInt32
    public var port: UInt16
    public var service: String
    /// The TLS port from the TXT "tls" (protocol v1, pairing), 0 for an older receiver.
    public var tlsPort: UInt16
    /// A sender's port for a request for its screen (PROTOCOL.md 4n), 0 when it takes none.
    public var askPort: UInt16
    /// Every address worth trying, in the order tried (orderAddresses), `address` first; empty: `address` alone.
    public var addresses: [ReceiverAddress]

    /// What a connection tries, in order (PROTOCOL.md 2): `addresses`, or `address` alone when there are none, or
    /// when `address` was set to another one after them (a person typed it, a QR code said it).
    public var tries: [ReceiverAddress] {
        let me = ReceiverAddress(address: address, interfaceIndex: interfaceIndex)
        guard addresses.first == me else { return [me] }
        return addresses
    }

    /// The same receiver at one of its addresses (the one a connection was made to).
    /// Its other addresses stay, after this one: a connection opened again from it races them still.
    public func at(_ a: ReceiverAddress) -> Receiver {
        var r = self
        if !addresses.isEmpty { r.addresses = [a] + tries.filter { $0 != a } }
        r.address = a.address
        r.interfaceIndex = a.interfaceIndex
        r.interfaceName = nameOfInterface(a.interfaceIndex)
        return r
    }

    public init(id: String, name: String, model: String, address: String, interfaceName: String,
                interfaceIndex: UInt32, port: UInt16, service: String, tlsPort: UInt16 = 0, askPort: UInt16 = 0,
                addresses: [ReceiverAddress] = []) {
        self.id = id
        self.name = name
        self.model = model
        self.address = address
        self.interfaceName = interfaceName
        self.interfaceIndex = interfaceIndex
        self.port = port
        self.service = service
        self.tlsPort = tlsPort
        self.askPort = askPort
        self.addresses = addresses
    }
}

private func txtMap(_ txt: UnsafeRawPointer?, length: UInt16) -> [String: String] {
    guard let txt, length > 0 else { return [:] }
    let bytes = UnsafeRawBufferPointer(start: txt, count: Int(length))
    var out: [String: String] = [:]
    var i = 0
    while i < bytes.count {
        let n = Int(bytes[i])
        i += 1
        guard i + n <= bytes.count else { break }
        let entry = String(decoding: bytes[i..<i + n], as: UTF8.self)
        i += n
        if let eq = entry.firstIndex(of: "=") {
            out[entry[..<eq].lowercased()] = String(entry[entry.index(after: eq)...])
        }
    }
    return out
}

/// `interfaceName` where a receiver's own property of that name is in the way.
private func nameOfInterface(_ index: UInt32) -> String { interfaceName(index) }

private func interfaceName(_ index: UInt32) -> String {
    if index == 0 || index == 0xFFFF_FFFF { return "" }
    var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
    guard if_indextoname(index, &buf) != nil else { return "" }
    return String(cString: buf)
}

/// One host's addresses being asked for (DNSServiceGetAddrInfo), for the service found on one interface.
final class AddressQuery {
    let service: String
    /// The interface the service was found on (DNS-SD's index).
    let ifIndex: UInt32
    /// The receiver as its TXT and port say, its address still to come.
    let base: Receiver
    let n: Int
    weak var discovery: Discovery?

    init(service: String, ifIndex: UInt32, base: Receiver, n: Int, discovery: Discovery) {
        self.service = service
        self.ifIndex = ifIndex
        self.base = base
        self.n = n
        self.discovery = discovery
    }
}

private let addrInfoCallback: DNSServiceGetAddrInfoReply = { _, flags, ifIndex, err, _, address, _, ctx in
    guard let ctx, err == kDNSServiceErr_NoError, let address else { return }
    let q = Unmanaged<AddressQuery>.fromOpaque(ctx).takeUnretainedValue()
    guard let a = HostAddress(sockaddr: address), !a.isUnspecified else { return }
    q.discovery?.handleAddress(q, address: a, ifIndex: ifIndex, added: flags & kDNSServiceFlagsAdd != 0)
}

private let browseCallback: DNSServiceBrowseReply = { _, flags, ifIndex, err, name, _, _, ctx in
    guard let ctx else { return }
    let discovery = Unmanaged<Discovery>.fromOpaque(ctx).takeUnretainedValue()
    discovery.handleBrowse(flags: flags, ifIndex: ifIndex, error: err, name: name)
}

private let resolveCallback: DNSServiceResolveReply = { ref, _, ifIndex, err, fullname, host, port, txtLen, txt, ctx in
    guard let ctx else { return }
    let discovery = Unmanaged<Discovery>.fromOpaque(ctx).takeUnretainedValue()
    discovery.handleResolve(ref: ref, ifIndex: ifIndex, error: err, fullname: fullname, host: host,
                            port: port, txtLen: txtLen, txt: txt)
    // One answer is all a resolve is for: it is let go once this callback is done with what the reference holds.
    if let ref, err == kDNSServiceErr_NoError { discovery.endResolveSoon(ref) }
}

private let registerCallback: DNSServiceRegisterReply = { _, _, err, name, _, _, ctx in
    guard let ctx else { return }
    let discovery = Unmanaged<Discovery>.fromOpaque(ctx).takeUnretainedValue()
    if err != kDNSServiceErr_NoError {
        log("bonjour: publish \(name.map { String(cString: $0) } ?? "?"): error \(err)")
    } else {
        discovery.published = true
    }
}

public final class Discovery {
    public var onUpdate: (() -> Void)?
    public private(set) var receivers: [String: Receiver] = [:] // service instance name (as browsed) -> receiver
    public var published = false

    private var browserRef: DNSServiceRef?
    /// The browse of Apple's peer-to-peer Wi-Fi alone, while it is on. On `queue` (but in `start`).
    private var p2pRef: DNSServiceRef?
    /// Whether the peer-to-peer browse is wanted. On `queue`.
    private var p2pWanted = true
    private var registerRef: DNSServiceRef?
    /// The resolves still waiting for their answer, by a number of their own; only touched on `queue`.
    private var resolveRefs: [Int: DNSServiceRef] = [:]
    private var resolveCount = 0
    /// The service each resolve is for, by its number, as browsing named it (the key of `receivers`). On `queue`.
    private var resolveNames: [Int: String] = [:]
    /// The service and interface each resolve is for, by its number. On `queue`.
    private var resolveAt: [Int: (service: String, ifIndex: UInt32)] = [:]
    private let lock = NSLock()
    private var started = false
    /// Every reference's results come in on this queue, as DNS-SD hands them over: no thread sits blocked in
    /// DNSServiceProcessResult per reference. (Each browse "add" used to start a resolve that was never let go, with a
    /// thread of the shared pool blocked on it for good: after a day of TVs coming and going the pool was used up, and
    /// the app no longer answered Apple events, nor took its windows down.)
    private let queue = DispatchQueue(label: "luch.bonjour")
    /// How long a resolve may wait for its answer before it is given up.
    static let resolveSeconds: TimeInterval = 10

    /// Where the announcement goes: every interface (0), or this Mac alone (a test's kDNSServiceInterfaceIndexLocalOnly).
    private let announceOn: UInt32
    /// Who is browsed for: receivers, or the senders (`Proto.senderType`) whose screen can be asked for (4n).
    private let type: String

    public init(announceOn: UInt32 = 0, type: String = Proto.receiverType) {
        self.announceOn = announceOn
        self.type = type
        queue.setSpecific(key: Self.onQueue, value: true)
    }

    private static let onQueue = DispatchSpecificKey<Bool>()

    /// Every reference goes with it, on `queue`, where their results come: none comes for a Discovery that is gone.
    deinit {
        let free = { [self] in
            for ref in [browserRef, p2pRef, registerRef].compactMap({ $0 }) + Array(resolveRefs.values) {
                DNSServiceRefDeallocate(ref)
            }
        }
        if DispatchQueue.getSpecific(key: Self.onQueue) == true { free() } else { queue.sync(execute: free) }
    }

    /// Every interface, Apple's peer-to-peer Wi-Fi (AWDL) too: a receiver with no router in common is found over it
    /// (PROTOCOL.md 2), and only its link-local IPv6 address there is used (orderAddresses).
    private let p2p = DNSServiceFlags(kDNSServiceFlagsIncludeP2P)

    public func start() {
        guard !started else { return }
        started = true
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        // The LAN's interfaces; Apple's peer-to-peer Wi-Fi in a browse of its own, which can be stopped.
        let err = DNSServiceBrowse(&browserRef, 0, 0, type, nil, browseCallback, ctx)
        guard err == kDNSServiceErr_NoError, let ref = browserRef else {
            log("bonjour: browse \(type) failed: \(err)")
            return
        }
        log("bonjour: browsing \(type)")
        process(ref)
        queue.async { [self] in if p2pWanted { startPeerToPeer() } }
    }

    /// Browsing Apple's peer-to-peer Wi-Fi keeps AWDL awake, and the radio then leaves the LAN's channel now and
    /// then, a stall a stream to a TV on the LAN feels. The app stops it while it shows on a LAN receiver and
    /// starts it again after; a receiver found there alone goes with it.
    public func browsePeerToPeer(_ on: Bool) {
        queue.async { [self] in
            p2pWanted = on
            guard started else { return }
            if on { startPeerToPeer() } else { stopPeerToPeer() }
        }
    }

    /// On `queue`.
    private func startPeerToPeer() {
        guard p2pRef == nil else { return }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let err = DNSServiceBrowse(&p2pRef, 0, UInt32(kDNSServiceInterfaceIndexP2P), type, nil,
                                   browseCallback, ctx)
        guard err == kDNSServiceErr_NoError, let ref = p2pRef else {
            log("bonjour: peer-to-peer browse failed: \(err)")
            p2pRef = nil
            return
        }
        process(ref)
        log("bonjour: browsing peer-to-peer Wi-Fi too")
    }

    /// On `queue`.
    private func stopPeerToPeer() {
        guard let ref = p2pRef else { return }
        DNSServiceRefDeallocate(ref)
        p2pRef = nil
        log("bonjour: peer-to-peer Wi-Fi browse stopped")
        // What was found there alone is let go: no remove will come for it.
        let p2pIndex = { (k: UInt32) in isPeerToPeer(interfaceName(k)) }
        for (n, q) in queries where p2pIndex(q.ifIndex) { endResolve(n) }
        for (n, at) in resolveAt where p2pIndex(at.ifIndex) { endResolve(n) }
        for service in Array(found.keys) {
            found[service] = found[service]?.filter { !p2pIndex($0.key) }
            if found[service]?.isEmpty == true { found[service] = nil }
            update(service)
        }
    }

    /// The port a sender's TXT says for a request for its screen, 0 when it says none, or one for reports alone (1a).
    static func askPort(_ txt: [String: String]) -> UInt16 {
        if let takes = txt["asks"], !takes.split(separator: ",").contains("screen") { return 0 }
        return UInt16(txt["ask"] ?? "") ?? 0
    }

    /// The TXT entries of this sender's announcement (PROTOCOL.md 1a).
    /// `screen`: the ask port takes a TV's request for the screen too (4n), so no `asks` (absent: both); else
    /// `asks=report` (6d only): a TV does not list this Mac for its screen.
    public static func senderTXT(name: String, id: String, ask: UInt16?, screen: Bool = false) -> [String] {
        ["v=\(Proto.version)", "id=\(id)", "name=\(name)"]
            + (ask.map { ["ask=\($0)"] + (screen ? [] : ["asks=report"]) } ?? [])
    }

    /// `ask`: the ask port (PROTOCOL.md 4n, AskPort), said as `ask=<port>` (and `asks=report` without `screen`).
    public func publish(name: String, id: String, ask: UInt16? = nil) {
        queue.async { [self] in
            let entries = Self.senderTXT(name: name, id: id, ask: ask)
            let txt = Self.txtRecord(entries)
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            var ref: DNSServiceRef?
            let err = txt.withUnsafeBufferPointer { buf in
                DNSServiceRegister(&ref, announceOn == 0 ? p2p : 0, announceOn, name, Proto.senderType, nil, nil,
                                   UInt16(9).bigEndian, UInt16(buf.count), buf.baseAddress,
                                   registerCallback, ctx)
            }
            guard err == kDNSServiceErr_NoError, let ref else {
                log("bonjour: register \(Proto.senderType) failed: \(err)")
                return
            }
            if let old = registerRef { DNSServiceRefDeallocate(old) }
            registerRef = ref
            announced = (name, id)
            announcedTXT = entries
            process(ref)
            log("bonjour: published \(Proto.senderType) as \"\(name)\"")
        }
    }

    /// What `publish` announced: the TXT changes (`setAsk`) keep its name and id. On `queue`, as `registerRef`.
    private var announced: (name: String, id: String)?
    /// The TXT announced now. On `queue`.
    private var announcedTXT: [String] = []

    /// The TXT announced now, once what was asked before this is done (a test reads it).
    var currentTXT: [String] {
        dispatchPrecondition(condition: .notOnQueue(queue))
        return queue.sync { announcedTXT }
    }

    static func txtRecord(_ entries: [String]) -> [UInt8] {
        var txt: [UInt8] = []
        for entry in entries {
            let bytes = Array(entry.utf8.prefix(255))
            txt.append(UInt8(bytes.count))
            txt.append(contentsOf: bytes)
        }
        return txt
    }

    /// The announcement's TXT says this ask port now, or none (nil): the ask port opened late, failed or reopened.
    /// `screen`: it takes a TV's request for the screen too.
    public func setAsk(_ ask: UInt16?, screen: Bool = false) {
        queue.async { [self] in
            guard let ref = registerRef, let p = announced else { return }
            let entries = Self.senderTXT(name: p.name, id: p.id, ask: ask, screen: screen)
            let txt = Self.txtRecord(entries)
            let err = txt.withUnsafeBufferPointer {
                DNSServiceUpdateRecord(ref, nil, 0, UInt16($0.count), $0.baseAddress, 0)
            }
            if err == kDNSServiceErr_NoError { announcedTXT = entries }
            log(err == kDNSServiceErr_NoError ? "bonjour: ask port \(ask.map(String.init) ?? "none") announced"
                : "bonjour: the TXT did not change: \(err)")
        }
    }

    /// The reference's results are handled on `queue` for as long as it lives.
    private func process(_ ref: DNSServiceRef) {
        let err = DNSServiceSetDispatchQueue(ref, queue)
        if err != kDNSServiceErr_NoError { log("bonjour: cannot take results: \(err)") }
    }

    /// A resolve is over (answered, or given up after `resolveSeconds`): its reference goes. On `queue`; a second
    /// call does nothing.
    private func endResolve(_ n: Int) {
        queries[n] = nil
        resolveNames[n] = nil
        resolveAt[n] = nil
        guard let ref = resolveRefs.removeValue(forKey: n) else { return }
        DNSServiceRefDeallocate(ref)
    }

    /// The resolve `ref` answered: it goes once its callback is done with what the reference holds.
    fileprivate func endResolveSoon(_ ref: DNSServiceRef) {
        queue.async { [weak self] in
            guard let self, let n = self.resolveRefs.first(where: { $0.value == ref })?.key else { return }
            self.endResolve(n)
        }
    }

    fileprivate func handleBrowse(flags: DNSServiceFlags, ifIndex: UInt32, error: DNSServiceErrorType,
                                  name: UnsafePointer<CChar>?) {
        guard error == kDNSServiceErr_NoError, let name else { return }
        let service = String(cString: name)
        log("bonjour: browse event flags=\(flags) \(service) if=\(ifIndex)")
        if flags & kDNSServiceFlagsAdd != 0 {
            resolve(service, ifIndex: ifIndex)
        } else {
            // Gone from this interface: still there on another (the LAN and AWDL both carry it), it stays.
            for (n, q) in queries where q.service == service && q.ifIndex == ifIndex { endResolve(n) }
            // A resolve still waiting goes too: its late answer would list it again.
            for (n, at) in resolveAt where at.service == service && at.ifIndex == ifIndex { endResolve(n) }
            found[service]?.removeValue(forKey: ifIndex)
            if found[service]?.isEmpty == true { found[service] = nil }
            update(service)
        }
    }

    private func resolve(_ service: String, ifIndex: UInt32) {
        var ref: DNSServiceRef?
        let err = DNSServiceResolve(&ref, p2p, ifIndex, service, type, "local.", resolveCallback,
                                    Unmanaged.passUnretained(self).toOpaque())
        guard err == kDNSServiceErr_NoError, let ref else {
            log("bonjour: resolve \(service) failed: \(err)")
            return
        }
        // Browse results come in on `queue`, so this is on it too.
        resolveCount += 1
        let n = resolveCount
        resolveRefs[n] = ref
        resolveNames[n] = service
        resolveAt[n] = (service, ifIndex)
        process(ref)
        queue.asyncAfter(deadline: .now() + Self.resolveSeconds) { [weak self] in self?.endResolve(n) }
    }

    fileprivate func handleResolve(ref: DNSServiceRef?, ifIndex: UInt32, error: DNSServiceErrorType,
                                   fullname: UnsafePointer<CChar>?, host: UnsafePointer<CChar>?, port: UInt16,
                                   txtLen: UInt16, txt: UnsafeRawPointer?) {
        guard error == kDNSServiceErr_NoError, let fullname, let host,
              let browsed = resolveRefs.first(where: { $0.value == ref }).flatMap({ resolveNames[$0.key] }) else { return }
        let txt = txtMap(txt, length: txtLen)
        if let v = txt["v"], v != "0" {
            log("bonjour: ignoring \(String(cString: fullname)): protocol v\(v)")
            return
        }
        let serviceName = txt["service"] ?? String(cString: fullname).components(separatedBy: "._luch").first ?? ""
        let hostTarget = String(cString: host)
        let base = Receiver(id: txt["id"] ?? serviceName, name: txt["name"] ?? serviceName, model: txt["model"] ?? "",
                            address: "", interfaceName: "", interfaceIndex: 0, port: UInt16(bigEndian: port),
                            service: serviceName, tlsPort: UInt16(txt["tls"] ?? "") ?? 0,
                            askPort: Self.askPort(txt))
        // Every address of the host, both families, as they come (PROTOCOL.md 2): the receiver is listed at the best
        // so far and moves to a better one when it comes (IPv4 after a link-local IPv6 one, say).
        // A resolve that answers again (before it is let go) asks for the addresses anew: the earlier ask goes.
        for (n, q) in queries where q.service == browsed && q.ifIndex == ifIndex { endResolve(n) }
        resolveCount += 1
        let q = AddressQuery(service: browsed, ifIndex: ifIndex, base: base, n: resolveCount, discovery: self)
        // A service this Mac announced to itself alone (a test) has its host on every interface.
        let on = ifIndex == UInt32(kDNSServiceInterfaceIndexLocalOnly) ? 0 : ifIndex
        var ref: DNSServiceRef?
        let err = DNSServiceGetAddrInfo(&ref, p2p, on, DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6),
                                        hostTarget, addrInfoCallback, Unmanaged.passUnretained(q).toOpaque())
        guard err == kDNSServiceErr_NoError, let ref else {
            log("bonjour: addresses of \(hostTarget) not asked: \(err)")
            return
        }
        queries[q.n] = q
        resolveRefs[q.n] = ref
        process(ref)
        let n = q.n
        queue.asyncAfter(deadline: .now() + Self.resolveSeconds) { [weak self] in self?.endResolve(n) }
    }

    /// What each service's resolve on each interface gave: the receiver as its TXT says, and its addresses with the
    /// interface each came on. On `queue`.
    private var found: [String: [UInt32: (base: Receiver, addresses: [(address: HostAddress, ifIndex: UInt32)])]] = [:]
    /// The address queries still open, by their number (as `resolveRefs`). On `queue`.
    private var queries: [Int: AddressQuery] = [:]

    /// An address of a resolved host came (or went). On `queue`.
    fileprivate func handleAddress(_ q: AddressQuery, address: HostAddress, ifIndex: UInt32, added: Bool) {
        guard queries[q.n] === q else { return }
        // A link-local IPv6 address means nothing without its interface: the one it came on.
        let index = ifIndex == UInt32(kDNSServiceInterfaceIndexLocalOnly) ? 0 : ifIndex
        let a = address.isV6 && address.isLinkLocal && address.zone.isEmpty && index != 0
            ? address.zoned(interfaceName(index)) : address
        var entry = found[q.service]?[q.ifIndex] ?? (q.base, [])
        entry.base = q.base
        entry.addresses.removeAll { $0.address == a }
        if added { entry.addresses.append((a, index)) }
        found[q.service, default: [:]][q.ifIndex] = entry
        update(q.service)
    }

    /// The service's receiver anew from every address it has on every interface: listed at the best, the others kept
    /// to try after it in order (orderAddresses), dropped when it has none usable. On `queue`.
    private func update(_ service: String) {
        let entries = found[service] ?? [:]
        // The interfaces in the order of their index: the same list picks the same address every time.
        let all = entries.keys.sorted().flatMap { k in entries[k]!.addresses.map { (k, $0) } }
        let candidates = all.map { (address: $0.1.address.description, interface: interfaceName($0.1.ifIndex)) }
        var receiver: Receiver?
        // Every address worth trying, in order (PROTOCOL.md 2): the first is listed, the rest are tried after it.
        let ordered = orderAddresses(candidates, own: ownAddresses()).compactMap { text -> (ReceiverAddress, UInt32)? in
            guard let a = HostAddress(text) else { return nil }
            // Where it came from: a link-local one by its zone's interface, another by the address alone.
            // Never an entry orderAddresses left out (one found on a VPN's interface): its TXT is not taken.
            guard let at = candidates.indices.first(where: { i in
                let on = candidates[i].interface
                guard isPeerToPeer(on) || !notALan.contains(where: { on.hasPrefix($0) }) else { return false }
                return HostAddress(candidates[i].address).map {
                    $0.sameHost(a) && (a.zone.isEmpty || candidates[i].interface == a.zone || candidates[i].interface.isEmpty)
                } ?? false
            }) else { return nil }
            let (k, hit) = all[at]
            return (ReceiverAddress(address: text, interfaceIndex: Self.index(for: a, foundOn: hit.ifIndex)), k)
        }
        if let (first, k) = ordered.first {
            var r = entries[k]!.base
            r.address = first.address
            r.interfaceIndex = first.interfaceIndex
            r.interfaceName = interfaceName(first.interfaceIndex)
            r.addresses = ordered.map(\.0)
            receiver = r
        }
        lock.lock()
        let before = receivers[service]
        receivers[service] = receiver
        lock.unlock()
        if let r = receiver {
            guard before?.address != r.address || before?.interfaceIndex != r.interfaceIndex || before?.port != r.port
                || before?.tlsPort != r.tlsPort || before?.askPort != r.askPort || before?.name != r.name || before?.addresses != r.addresses else { return }
            let more = r.addresses.dropFirst().map(\.address)
            log("bonjour: found \(r.name) id=\(r.id) \(hostPort(r.address, r.port)) via \(r.interfaceName)(\(r.interfaceIndex))"
                + (more.isEmpty ? "" : ", then \(more.joined(separator: ", "))"))
            onUpdate?()
        } else if let gone = before {
            log("bonjour: gone: \(gone.name) (\(gone.address))")
            onUpdate?()
        }
    }

    /// The interface the stream goes out of (section 2): a link-local IPv6 address's zone; the interface the address
    /// came on when it is a LAN that holds it; else the LAN that holds the address, as luchd does (a loopback service
    /// can be resolved on en0, Bonjour publishing on every interface; a VPN's interface must never carry the stream).
    static func index(for a: HostAddress, foundOn ifIndex: UInt32) -> UInt32 {
        if a.isV6 {
            if a.scopeID != 0 { return a.scopeID }
            let name = interfaceName(ifIndex)
            if ifIndex != 0, !name.isEmpty, !notALan.contains(where: { name.hasPrefix($0) }) { return ifIndex }
            return interfaceIndex(for: a)
        }
        guard let ip = a.ipv4 else { return ifIndex }
        let all = netInterfaces()
        if all.contains(where: { $0.index == ifIndex && (scannable($0) || $0.isLoopback) && $0.holds(ip) }) { return ifIndex }
        return interfaceFor(ip, in: all)?.index ?? ifIndex
    }

    public func all() -> [Receiver] {
        lock.lock()
        defer { lock.unlock() }
        return receivers.values.sorted { $0.name < $1.name }
    }

    /// Waits until a receiver matching `match` appears (nil = any), or the timeout expires.
    public func wait(matching match: String?, timeout: TimeInterval) -> Receiver? {
        start()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let list = all()
            if let match {
                if let hit = list.first(where: { $0.name.localizedCaseInsensitiveContains(match) || $0.id == match || $0.address == match }) {
                    return hit
                }
            } else if list.count == 1 {
                return list[0]
            } else if list.count > 1 {
                return nil // ambiguous without a name
            }
            usleep(100_000)
        }
        return nil
    }
}
