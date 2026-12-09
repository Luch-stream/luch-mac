// Chromecasts and Google TVs announce `_googlecast._tcp` over mDNS. The TXT record names the device: `id` (stable),
// `fn` (its name), `md` (its model) and `ca`, a bit set of what it can do (1: video out). The same as
// luchd/src/tv/mdns.rs, through the DNS-SD C API as LuchNet's Discovery does for Luch receivers. `ServiceBrowser`
// follows any such type: Miracast sinks (`_display._tcp`) and AirPlay receivers (`_airplay._tcp`) come the same way.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import dnssd
import LuchProto

public enum CastDNS {
    public static let type = "_googlecast._tcp"
    /// `ca` bit: the device shows video (speakers and speaker groups do not).
    static let videoOut = 1

    /// A Chromecast from its resolved address, port and TXT; nil for one without an id. One without a screen (a
    /// speaker, or a speaker group: model "Google Cast Group") takes this Mac's sound only.
    public static func device(address: String, port: UInt16, txt: [String: String], instance: String = "") -> Device? {
        guard let id = txt["id"], !id.isEmpty else { return nil }
        let ca = txt["ca"].flatMap { Int($0) } ?? videoOut
        var d = Device(id: "cast:\(id)", kind: .cast, name: txt["fn"] ?? "Chromecast", model: txt["md"] ?? "",
                       address: address, port: port, control: .cast)
        d.screen = ca & videoOut != 0
        return d
    }

    public static func txtMap(_ txt: UnsafeRawPointer?, length: UInt16) -> [String: String] {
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
            if let eq = entry.firstIndex(of: "=") { out[entry[..<eq].lowercased()] = String(entry[entry.index(after: eq)...]) }
        }
        return out
    }

    /// The IPv4 address of a `.local.` host, through the system resolver (mDNS included).
    public static func ipv4(_ host: String) -> String? {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let ai = res else { return nil }
        defer { freeaddrinfo(res) }
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        return String(cString: buf)
    }
}

private let browseReply: DNSServiceBrowseReply = { _, flags, ifIndex, err, name, _, _, ctx in
    guard let ctx, err == kDNSServiceErr_NoError, let name else { return }
    Unmanaged<ServiceBrowser>.fromOpaque(ctx).takeUnretainedValue().browsed(flags: flags, ifIndex: ifIndex, name: String(cString: name))
}

/// What a resolve answers about: the instance as browsed (the key for its removal), where it was heard, and who asked.
private final class Resolving {
    let browser: ServiceBrowser
    let instance: String
    let ifIndex: UInt32
    var done = false
    init(_ browser: ServiceBrowser, _ instance: String, _ ifIndex: UInt32) {
        self.browser = browser
        self.instance = instance
        self.ifIndex = ifIndex
    }
}

private let resolveReply: DNSServiceResolveReply = { _, _, _, err, _, host, port, txtLen, txt, ctx in
    guard let ctx, err == kDNSServiceErr_NoError, let host else { return }
    let r = Unmanaged<Resolving>.fromOpaque(ctx).takeUnretainedValue()
    r.done = true
    r.browser.resolved(instance: r.instance, ifIndex: r.ifIndex, host: String(cString: host),
                       port: UInt16(bigEndian: port), txt: CastDNS.txtMap(txt, length: txtLen))
}

/// Follows one DNS-SD service type on the LAN for as long as the app runs, each instance made a `Device` by `make`
/// (nil leaves it out: a speaker, this Mac itself).
public final class ServiceBrowser {
    public typealias Make = (_ address: String, _ port: UInt16, _ txt: [String: String], _ instance: String) -> Device?
    public let type: String
    let make: Make
    var onFound: ((_ instance: String, Device) -> Void)?
    var onGone: ((_ instance: String) -> Void)?
    private var browser: DNSServiceRef?

    public init(type: String, make: @escaping Make) {
        self.type = type
        self.make = make
    }

    func start() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard DNSServiceBrowse(&browser, 0, 0, type, nil, browseReply, ctx) == kDNSServiceErr_NoError, let ref = browser else {
            log("tv: cannot browse \(type)")
            return
        }
        process(ref)
    }

    private func process(_ ref: DNSServiceRef) {
        Thread.detachNewThread {
            while DNSServiceProcessResult(ref) == kDNSServiceErr_NoError {}
        }
    }

    fileprivate func browsed(flags: DNSServiceFlags, ifIndex: UInt32, name: String) {
        // A VPN's tunnel is not the room the TV is in.
        var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        if if_indextoname(ifIndex, &buf) != nil, String(cString: buf).hasPrefix("utun") { return }
        guard flags & kDNSServiceFlagsAdd != 0 else {
            onGone?(name)
            return
        }
        var ref: DNSServiceRef?
        let r = Resolving(self, name, ifIndex)
        let ctx = Unmanaged.passRetained(r).toOpaque()
        guard DNSServiceResolve(&ref, 0, ifIndex, name, type, "local.", resolveReply, ctx) == kDNSServiceErr_NoError,
              let ref else {
            Unmanaged<Resolving>.fromOpaque(ctx).release()
            return
        }
        // One answer is enough; the resolve is given up after a while either way.
        Thread.detachNewThread {
            let fd = DNSServiceRefSockFD(ref)
            let until = Date().addingTimeInterval(10)
            while !r.done, Date() < until {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let n = poll(&p, 1, 1000)
                if n < 0 { break }
                if n > 0, DNSServiceProcessResult(ref) != kDNSServiceErr_NoError { break }
            }
            DNSServiceRefDeallocate(ref)
            Unmanaged<Resolving>.fromOpaque(ctx).release()
        }
    }

    fileprivate func resolved(instance: String, ifIndex: UInt32, host: String, port: UInt16, txt: [String: String]) {
        // getaddrinfo can wait on the network: not on the DNS-SD thread.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, let address = CastDNS.ipv4(host),
                  var d = self.make(address, port, txt, instance) else { return }
            d.interface = ifIndex
            self.onFound?(instance, d)
        }
    }
}
