// Receivers on the local network, for the Send half: browse _luch._tcp, resolve each service to an
// address, and hand the UI a list it can mirror to.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import Network

@MainActor
final class ReceiverBrowser: NSObject, NetServiceDelegate {
    private var browser: NWBrowser?
    private var services: [String: NetService] = [:]
    private var resolved: [String: SendTarget] = [:]
    private var listeners: [UUID: AsyncStream<[SendTarget]>.Continuation] = [:]

    func updates() -> AsyncStream<[SendTarget]> {
        AsyncStream { continuation in
            let id = UUID()
            listeners[id] = continuation
            continuation.yield(sorted())
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.listeners[id] = nil }
            }
        }
    }

    func start() {
        guard browser == nil else { return }
        let parameters = NWParameters.tcp
        // Apple's peer-to-peer Wi-Fi too: a Mac or an iPad running Luch is found with no router in common
        // (PROTOCOL.md 2), reached at its link-local IPv6 address on awdl0.
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_luch._tcp.", domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { result -> (String, String, String)? in
                guard case let .service(name: name, type: type, domain: domain, interface: _) = result.endpoint
                else { return nil }
                return (name, type, domain)
            }
            Task { @MainActor in self?.resolving(names) }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    private func resolving(_ entries: [(String, String, String)]) {
        for (name, type, domain) in entries where services[name] == nil {
            let service = NetService(domain: domain, type: type, name: name)
            service.delegate = self
            service.includesPeerToPeer = true
            service.resolve(withTimeout: 5)
            services[name] = service
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        // Every address of both families, with the interface each is on (a link-local IPv6 one's zone), and the
        // first PROTOCOL.md 2 tries (orderAddresses, this device's own networks known): what this list shows. The
        // broadcast itself goes to the gallery's receiver (Discovery), which keeps every address and races them.
        let found: [(address: String, interface: String)] = (sender.addresses ?? []).compactMap { data in
            data.withUnsafeBytes { raw -> (address: String, interface: String)? in
                guard let base = raw.baseAddress,
                      let a = HostAddress(sockaddr: base.assumingMemoryBound(to: sockaddr.self)) else { return nil }
                return (a.description, a.zone)
            }
        }
        let host = orderAddresses(found, own: ownAddresses()).first
        guard let host, sender.port > 0 else { return }
        let target = SendTarget(
            id: sender.name, name: sender.name, host: host, port: UInt16(sender.port), model: "Luch")
        Task { @MainActor in self.adopt(target) }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        Task { @MainActor in self.services[sender.name] = nil }
    }

    private func adopt(_ target: SendTarget) {
        resolved[target.id] = target
        broadcast()
    }

    private func sorted() -> [SendTarget] {
        resolved.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func broadcast() {
        let list = sorted()
        for continuation in listeners.values { continuation.yield(list) }
    }

    func stop() {
        browser?.cancel()
        browser = nil
        for service in services.values { service.stop() }
        services.removeAll()
        resolved.removeAll()
        broadcast()
    }
}
