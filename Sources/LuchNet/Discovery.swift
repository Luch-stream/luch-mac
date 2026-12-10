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

    public init(id: String, name: String, model: String, address: String, interfaceName: String,
                interfaceIndex: UInt32, port: UInt16, service: String, tlsPort: UInt16 = 0) {
        self.id = id
        self.name = name
        self.model = model
        self.address = address
        self.interfaceName = interfaceName
        self.interfaceIndex = interfaceIndex
        self.port = port
        self.service = service
        self.tlsPort = tlsPort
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

private func interfaceName(_ index: UInt32) -> String {
    if index == 0 || index == 0xFFFF_FFFF { return "" }
    var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
    guard if_indextoname(index, &buf) != nil else { return "" }
    return String(cString: buf)
}

/// IPv4 address of a `.local.` host target, resolved through the system resolver (mDNS included).
private func resolveIPv4(_ host: String) -> String? {
    var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                         ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return nil }
    defer { freeaddrinfo(res) }
    var addr = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    var cur: UnsafeMutablePointer<addrinfo>? = first
    // A device publishes on every interface it has, its link-local one too: a 169.254 address is not reachable from
    // the LAN, so it is only the last resort.
    var linkLocal: String?
    while let ai = cur {
        if ai.pointee.ai_family == AF_INET,
           getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &addr, socklen_t(addr.count), nil, 0, NI_NUMERICHOST) == 0 {
            let candidate = String(cString: addr)
            if !candidate.hasPrefix("169.254.") { return candidate }
            linkLocal = linkLocal ?? candidate
        }
        cur = ai.pointee.ai_next
    }
    return linkLocal
}

private let browseCallback: DNSServiceBrowseReply = { _, flags, ifIndex, err, name, _, _, ctx in
    guard let ctx else { return }
    let discovery = Unmanaged<Discovery>.fromOpaque(ctx).takeUnretainedValue()
    discovery.handleBrowse(flags: flags, ifIndex: ifIndex, error: err, name: name)
}

private let resolveCallback: DNSServiceResolveReply = { ref, _, ifIndex, err, fullname, host, port, txtLen, txt, ctx in
    guard let ctx else { return }
    let discovery = Unmanaged<Discovery>.fromOpaque(ctx).takeUnretainedValue()
    discovery.handleResolve(ifIndex: ifIndex, error: err, fullname: fullname, host: host,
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
    public private(set) var receivers: [String: Receiver] = [:] // service instance name -> receiver
    public var published = false

    private var browserRef: DNSServiceRef?
    private var registerRef: DNSServiceRef?
    /// The resolves still waiting for their answer, by a number of their own; only touched on `queue`.
    private var resolveRefs: [Int: DNSServiceRef] = [:]
    private var resolveCount = 0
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

    public init(announceOn: UInt32 = 0) {
        self.announceOn = announceOn
        queue.setSpecific(key: Self.onQueue, value: true)
    }

    private static let onQueue = DispatchSpecificKey<Bool>()

    /// Every reference goes with it, on `queue`, where their results come: none comes for a Discovery that is gone.
    deinit {
        let free = { [self] in
            for ref in [browserRef, registerRef].compactMap({ $0 }) + Array(resolveRefs.values) {
                DNSServiceRefDeallocate(ref)
            }
        }
        if DispatchQueue.getSpecific(key: Self.onQueue) == true { free() } else { queue.sync(execute: free) }
    }

    public func start() {
        guard !started else { return }
        started = true
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let err = DNSServiceBrowse(&browserRef, 0, 0, Proto.receiverType, nil, browseCallback, ctx)
        guard err == kDNSServiceErr_NoError, let ref = browserRef else {
            log("bonjour: browse \(Proto.receiverType) failed: \(err)")
            return
        }
        log("bonjour: browsing \(Proto.receiverType)")
        process(ref)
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
                DNSServiceRegister(&ref, 0, announceOn, name, Proto.senderType, nil, nil,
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
            lock.lock()
            let removed = receivers.removeValue(forKey: service)
            lock.unlock()
            if let removed {
                log("bonjour: gone: \(removed.name) (\(removed.address))")
                onUpdate?()
            }
        }
    }

    private func resolve(_ service: String, ifIndex: UInt32) {
        var ref: DNSServiceRef?
        let type = Proto.receiverType
        let err = DNSServiceResolve(&ref, 0, ifIndex, service, type, "local.", resolveCallback,
                                    Unmanaged.passUnretained(self).toOpaque())
        guard err == kDNSServiceErr_NoError, let ref else {
            log("bonjour: resolve \(service) failed: \(err)")
            return
        }
        // Browse results come in on `queue`, so this is on it too.
        resolveCount += 1
        let n = resolveCount
        resolveRefs[n] = ref
        process(ref)
        queue.asyncAfter(deadline: .now() + Self.resolveSeconds) { [weak self] in self?.endResolve(n) }
    }

    fileprivate func handleResolve(ifIndex: UInt32, error: DNSServiceErrorType, fullname: UnsafePointer<CChar>?,
                                   host: UnsafePointer<CChar>?, port: UInt16, txtLen: UInt16, txt: UnsafeRawPointer?) {
        guard error == kDNSServiceErr_NoError, let fullname, let host else { return }
        let txt = txtMap(txt, length: txtLen)
        if let v = txt["v"], v != "0" {
            log("bonjour: ignoring \(String(cString: fullname)): protocol v\(v)")
            return
        }
        let serviceName = txt["service"] ?? String(cString: fullname).components(separatedBy: "._luch").first ?? ""
        let hostTarget = String(cString: host)
        let portHost = UInt16(bigEndian: port)
        // getaddrinfo can hit the network (mDNS): keep it off the DNS-SD callback thread.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            guard let address = resolveIPv4(hostTarget) else {
                log("bonjour: no IPv4 for \(hostTarget)")
                return
            }
            // The index must follow the address: a loopback service can be resolved on en0 (Bonjour publishes on
            // every interface), and a VPN's interface, or an address of another subnet, must not carry the stream
            // (section 2). Then the LAN that holds the address is used, as luchd does.
            var index = ifIndex
            let all = netInterfaces()
            if let ip = parseIPv4(address),
               !all.contains(where: { $0.index == ifIndex && (scannable($0) || $0.isLoopback) && $0.holds(ip) }),
               let lan = interfaceFor(ip, in: all) {
                index = lan.index
            }
            let receiver = Receiver(id: txt["id"] ?? serviceName, name: txt["name"] ?? serviceName,
                                    model: txt["model"] ?? "", address: address,
                                    interfaceName: interfaceName(index), interfaceIndex: index,
                                    port: portHost, service: serviceName, tlsPort: UInt16(txt["tls"] ?? "") ?? 0)
            self.lock.lock()
            self.receivers[receiver.service] = receiver
            self.lock.unlock()
            log("bonjour: found \(receiver.name) id=\(receiver.id) \(receiver.address):\(receiver.port) via \(receiver.interfaceName)(\(receiver.interfaceIndex))")
            self.onUpdate?()
        }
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
