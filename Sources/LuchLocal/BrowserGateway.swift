// The browser's way (`via: browser`, luch-linux browser-extension/README.md, "The host's messages"): links the browser
// fetches itself, so its proxy or VPN extension, its cookies and its certificates apply. Luch.app relays such a link as
// any other (FileServer), but asks this gateway on the loopback instead of the origin; each of its requests becomes a
// `fetch` to the extension over the native port, and the extension's `head`, `body` and `end` its answer. The gateway
// lives in luchctl, the process the browser started, and goes with it.
//
// A request is `GET /<secret>/<the link, percent-encoded>` with the TV's Range; the answer carries the origin's status
// and headers, where the link ended up after redirects (`X-Luch-URL`), and closes the connection at its end.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

public final class BrowserGateway {
    /// How much the extension may send ahead: it starts with two of these and gets one more for each passed on.
    public static let window = 4 * 1024 * 1024
    /// How long the browser has to answer a request with its head. `nonisolated(unsafe)`: only a test changes it,
    /// before any request.
    nonisolated(unsafe) public static var headTimeout: TimeInterval = 30

    /// Sends one message to the extension (a native messaging frame).
    private let send: ([String: Any]) -> Void
    private let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    public private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var fetches: [Int: Fetch] = [:]
    private var nextID = 1
    private var closed = false

    public init(send: @escaping ([String: Any]) -> Void) {
        self.send = send
    }

    /// What Luch.app is given as the cast's `through`: the gateway's address and secret, ending in "/".
    public var prefix: String { "http://127.0.0.1:\(port)/\(secret)/" }

    public func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HostFailure("cannot open a socket") }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = 0
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0 && listen(fd, 32) == 0
        guard ok else { Darwin.close(fd); throw HostFailure("cannot listen on the loopback") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &len) } }
        port = UInt16(bigEndian: a.sin_port)
        listenFD = fd
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    /// The extension went (its port closed): every fetch fails at once, and nothing more is served.
    public func close() {
        lock.lock()
        closed = true
        let all = fetches.values
        fetches.removeAll()
        lock.unlock()
        for f in all { f.push(.fail("the browser went away")) }
        if listenFD >= 0 { Darwin.close(listenFD) }
        listenFD = -1
    }

    /// One message of the extension's about a fetch: `head`, `body`, `end` or `fail`.
    public func take(_ m: [String: Any]) {
        guard let id = (m["id"] as? NSNumber)?.intValue else { return }
        lock.lock()
        let f = fetches[id]
        lock.unlock()
        guard let f else { return }
        switch m["t"] as? String ?? "" {
        case "head":
            f.push(.head(status: (m["status"] as? NSNumber)?.intValue ?? 502, url: m["url"] as? String,
                         headers: m["headers"] as? [String: Any] ?? [:]))
        case "body": f.push(.body(m["data"] as? String ?? ""))
        case "end": f.push(.end)
        case "fail": f.push(.fail(m["why"] as? String ?? "the browser could not fetch it"))
        default: break
        }
    }

    public var pending: Int {
        lock.lock()
        defer { lock.unlock() }
        return fetches.count
    }

    // MARK: - serving

    enum Event {
        case head(status: Int, url: String?, headers: [String: Any])
        case body(String)
        case end
        case fail(String)
    }

    /// One fetch's events, as the extension sends them.
    final class Fetch {
        private var events: [Event] = []
        private let cond = NSCondition()

        func push(_ e: Event) {
            cond.lock()
            events.append(e)
            cond.signal()
            cond.unlock()
        }

        /// The next event, or nil after `timeout`.
        func next(timeout: TimeInterval) -> Event? {
            cond.lock()
            defer { cond.unlock() }
            let end = Date().addingTimeInterval(timeout)
            while events.isEmpty { if !cond.wait(until: end) { return nil } }
            return events.removeFirst()
        }
    }

    private func acceptLoop() {
        while listenFD >= 0 {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { if listenFD < 0 { return }; continue }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { [weak self] in
                self?.serve(fd)
                Darwin.close(fd)
            }
        }
    }

    struct Request {
        var method = ""
        var path = ""
        var range: String?
        var referer: String?
    }

    static func readRequest(_ fd: Int32) -> Request? {
        var buf = Data()
        while buf.range(of: Data("\r\n\r\n".utf8)) == nil {
            if buf.count > 16 * 1024 { return nil }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buf.append(contentsOf: chunk[0..<n])
        }
        let head = String(decoding: buf[..<buf.range(of: Data("\r\n\r\n".utf8))!.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        var r = Request()
        r.method = first.first.map(String.init) ?? ""
        r.path = first.count > 1 ? String(first[1]) : ""
        for l in lines {
            guard let colon = l.firstIndex(of: ":") else { continue }
            let k = l[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if k == "range" { r.range = v }
            if k == "referer" { r.referer = v }
        }
        return r
    }

    @discardableResult
    static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> Bool in
            var off = 0
            while off < p.count {
                let n = Darwin.send(fd, p.baseAddress!.advanced(by: off), p.count - off, 0)
                if n <= 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
    }

    static func respond(_ fd: Int32, _ code: Int, _ reason: String) {
        write(fd, Data("HTTP/1.1 \(code) \(reason)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
    }

    /// The headers of the browser's answer that go on, as the relay passes them to the TV.
    static let passed = ["content-type", "content-length", "content-range", "accept-ranges", "last-modified", "etag"]

    private func serve(_ fd: Int32) {
        guard let req = BrowserGateway.readRequest(fd) else { return }
        let mine = "/\(secret)/"
        guard req.path.hasPrefix(mine),
              let url = String(req.path.dropFirst(mine.count)).removingPercentEncoding,
              url.hasPrefix("http://") || url.hasPrefix("https://") else {
            return BrowserGateway.respond(fd, 404, "Not Found")
        }
        guard req.method == "GET" || req.method == "HEAD" else { return BrowserGateway.respond(fd, 405, "Method Not Allowed") }
        let f = Fetch()
        lock.lock()
        if closed {
            lock.unlock()
            return BrowserGateway.respond(fd, 502, "Bad Gateway")
        }
        let id = nextID
        nextID += 1
        fetches[id] = f
        lock.unlock()
        defer {
            lock.lock()
            fetches[id] = nil
            lock.unlock()
        }
        var ask: [String: Any] = ["t": "fetch", "id": id, "url": url, "method": req.method]
        if let r = req.range { ask["range"] = r }
        if let r = req.referer, r.hasPrefix("http") { ask["referer"] = r }
        send(ask)
        let cancel = { self.send(["t": "cancel", "id": id]) }
        guard let first = f.next(timeout: BrowserGateway.headTimeout) else {
            cancel()
            return BrowserGateway.respond(fd, 504, "Gateway Timeout")
        }
        guard case .head(let status, let final, let headers) = first else {
            return BrowserGateway.respond(fd, 502, "Bad Gateway")
        }
        var head = "HTTP/1.1 \(status) \(status < 400 ? "OK" : "Error")\r\n"
        for k in BrowserGateway.passed {
            if let v = headers[k] as? String, !v.contains("\r"), !v.contains("\n") { head += "\(k): \(v)\r\n" }
        }
        if let final, !final.contains("\r"), !final.contains("\n") { head += "X-Luch-URL: \(final)\r\n" }
        head += "Connection: close\r\n\r\n"
        guard BrowserGateway.write(fd, Data(head.utf8)) else { return cancel() }
        var passed = 0
        while true {
            guard let e = f.next(timeout: 120) else { return cancel() }
            switch e {
            case .body(let b64):
                guard let bytes = Data(base64Encoded: b64) else { return cancel() }
                guard BrowserGateway.write(fd, bytes) else { return cancel() } // the TV let go
                let before = passed / BrowserGateway.window
                passed += bytes.count
                for _ in before..<(passed / BrowserGateway.window) { send(["t": "more", "id": id]) }
            case .end, .fail, .head:
                // At the end the connection closes; after a failure, short of its length, which the relay sees.
                return
            }
        }
    }
}

public struct HostFailure: Error, LocalizedError {
    public let text: String
    public init(_ text: String) { self.text = text }
    public var errorDescription: String? { text }
}
