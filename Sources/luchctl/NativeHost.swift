// `luchctl` started by a browser for the Luch extension (Chrome passes the extension's origin, Firefox the manifest
// path and the extension's id): native messaging over stdin/stdout, a 4-byte native-endian length and JSON, the
// same requests and answers as luch-linux's luchctl/src/native.rs, here passed to Luch.app's local socket. A cast
// `via: browser` goes to Luch.app as one relayed through this process's BrowserGateway, whose fetches the extension
// makes (browser-extension/README.md, "The host's messages").
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchLocal

struct HostError: Error {
    let text: String
}

enum NativeHost {
    /// The ids Chromium browsers give the extension: a copy loaded unpacked has the one the `key` in its manifest.json
    /// fixes; one from the Chrome Web Store has the store's. The same list as luch-linux's luchctl/src/native.rs
    /// CHROME_IDS and luch-win's browser.rs (luch-linux browser-extension/store/README.md, "Extension ids").
    static let chromeIDs = ["enoggfebgncdlpimolmheljkneecempd", "ekjbcgaelnobmdedabnbedpflgphhdfk"]
    static let firefoxID = "luch@toxblh.github.io"

    /// The version of the Luch.app this luchctl is in (Contents/MacOS/luchctl next to Contents/Info.plist).
    static var appVersion: String {
        let exe = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let plist = exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        return (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String) ?? "dev"
    }

    static func startedByBrowser(_ args: [String]) -> Bool {
        (args.first?.hasPrefix("chrome-extension://") ?? false) || (args.count > 1 && args[1] == firefoxID)
    }

    static func readFrame(_ h: FileHandle) -> [String: Any]? {
        let len = h.readData(ofLength: 4)
        guard len.count == 4 else { return nil }
        let n = len.withUnsafeBytes { $0.load(as: UInt32.self) }
        guard n <= 1024 * 1024 else { return nil }
        let body = h.readData(ofLength: Int(n))
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    static func frame(_ obj: [String: Any]) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        var n = UInt32(body.count)
        var out = Data(bytes: &n, count: 4)
        out.append(body)
        return out
    }

    private static let out = FileHandle.standardOutput
    private static let lock = NSLock()

    static func write(_ obj: [String: Any]) {
        lock.lock()
        out.write(frame(obj))
        lock.unlock()
    }

    static func local(_ req: [String: Any], timeout: TimeInterval = 30) -> [String: Any] {
        do {
            return try LocalClient.request(req, timeout: timeout)
        } catch {
            return ["error": LocalClient.failure(error)]
        }
    }

    /// One request from the extension; the answer's `ok` value, or the reason it failed.
    static func handle(_ req: [String: Any]) -> Result<Any, HostError> {
        let receiver = req["receiver"] as? String
        func pass(_ r: [String: Any], _ value: (([String: Any]) -> Any)) -> Result<Any, HostError> {
            if let e = r["error"] as? String { return .failure(HostError(text: e)) }
            return .success(value(r))
        }
        switch req["op"] as? String ?? "" {
        case "version":
            return .success("\(appVersion) (macos)")
        case "receivers":
            return pass(local(["cmd": "receivers"])) { r in
                (r["receivers"] as? [[String: Any]] ?? []).map {
                    ["id": $0["id"] ?? "", "name": $0["name"] ?? "", "model": $0["model"] ?? "",
                     "connected": false, "mirroring": $0["mirroring"] ?? false, "media": NSNull(),
                     // What its media plays (DASH or not), once known; null until this Mac has talked to it.
                     "media_types": $0["media_types"] ?? NSNull(),
                     // The TV's volume and battery as Luch.app knows them now ({} when nothing is): PROTOCOL.md 4e.
                     "levels": $0["levels"] ?? [String: Any]()]
                }
            }
        case "levels":
            // The popup opened: what is known now, and every TV asked again; their answers follow as "levels" events.
            return pass(local(["cmd": "levels", "refresh": true], timeout: 3)) { r in
                let tvs = Self.levelsList(r)
                followLevels(from: tvs)
                return tvs
            }
        case "cast":
            // The page may only cast links, never this Mac's files.
            let items = (req["items"] as? [String] ?? []).filter { $0.hasPrefix("http://") || $0.hasPrefix("https://") }
            guard !items.isEmpty else { return .failure(HostError(text: "nothing to cast")) }
            watchLock.lock()
            watched.insert(receiver ?? "")
            watchLock.unlock()
            var options = req["options"] as? [String: Any] ?? [:]
            if options["via"] as? String == "browser" {
                // Luch.app relays it, asking the browser through us instead of the origin.
                guard let g = try? gateway() else { return .failure(HostError(text: "cannot pass links on from the browser")) }
                options["via"] = "sender"
                options["through"] = g.prefix
            }
            // `host`: the TV's ask for another episode comes back to this host (BrowserNav.swift).
            return pass(local(["cmd": "cast", "id": receiver ?? "", "items": items, "options": options,
                               "host": BrowserNav.hostID], timeout: LocalClient.castTimeout)) {
                $0["kind"] ?? "media"
            }
        case "cmd":
            guard let cmd = req["cmd"] as? [String: Any] else { return .failure(HostError(text: "no cmd")) }
            return pass(local(["cmd": "media_cmd", "id": receiver ?? "", "media": cmd])) { _ in true }
        case "state":
            return pass(local(["cmd": "media_state", "id": receiver ?? ""])) { $0["state"] ?? [:] }
        case "stop":
            return pass(local(["cmd": "stop_cast", "id": receiver ?? ""])) { _ in true }
        case "nav":
            // Previous and next episode: media_nav, or the browser's nav_failed (BrowserNav.swift).
            guard let q = BrowserNav.local(req) else { return .failure(HostError(text: "bad nav")) }
            return pass(local(q)) { _ in true }
        case let op:
            return .failure(HostError(text: "unknown op \(op)"))
        }
    }

    /// `[{"id","levels"}]` from Luch.app's answer to `levels`.
    static func levelsList(_ r: [String: Any]) -> [[String: Any]] {
        (r["levels"] as? [[String: Any]] ?? []).compactMap { tv in
            guard let id = tv["id"] as? String, let levels = tv["levels"] as? [String: Any] else { return nil }
            return ["id": id, "levels": levels]
        }
    }

    /// For a while after the popup asked (the TVs are given 1.5 s each), Luch.app is read again a few times a second
    /// and every change goes to the extension as `{"event":"levels","tvs":[{"id","levels"}]}`.
    static func followLevels(from first: [[String: Any]], for seconds: Double = 2.5) {
        Thread.detachNewThread {
            var last = text(first)
            let until = Date().addingTimeInterval(seconds)
            while Date() < until {
                Thread.sleep(forTimeInterval: 0.25)
                let tvs = levelsList(local(["cmd": "levels"], timeout: 2))
                let now = text(tvs)
                if now != last {
                    last = now
                    write(["event": "levels", "tvs": tvs])
                }
            }
        }
    }

    private static func text(_ v: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: v, options: .sortedKeys)) ?? Data(), as: UTF8.self)
    }

    /// Guarded by `watchLock`.
    nonisolated(unsafe) private static var browserGateway: BrowserGateway?

    /// The gateway for casts through the browser, started with the first of them.
    static func gateway() throws -> BrowserGateway {
        watchLock.lock()
        defer { watchLock.unlock() }
        if let g = browserGateway { return g }
        let g = BrowserGateway(send: write)
        try g.start()
        browserGateway = g
        return g
    }

    /// Receivers something was cast to: their state is followed (the local socket answers, it does not call back).
    /// Guarded by `watchLock`.
    nonisolated(unsafe) private static var watched: Set<String> = []
    private static let watchLock = NSLock()

    static func run() -> Never {
        // State changes, and the TV's asks for another episode, once a second, as events.
        Thread.detachNewThread {
            var last: [String: String] = [:]
            var goes = BrowserNav.GoFollower()
            while true {
                Thread.sleep(forTimeInterval: 1)
                watchLock.lock()
                let ids = watched
                watchLock.unlock()
                for id in ids {
                    let r = local(goes.state(id), timeout: 3)
                    let state = r["state"] as? [String: Any] ?? [:]
                    var key = state
                    key.removeValue(forKey: "pos") // moves on by itself: not news
                    let text = String(decoding: (try? JSONSerialization.data(withJSONObject: key, options: .sortedKeys)) ?? Data(), as: UTF8.self)
                    if text != last[id] {
                        let wasPlaying = last[id].map { $0 != "{}" } ?? false
                        last[id] = text
                        if !state.isEmpty {
                            write(["event": "state", "receiver": id, "state": state])
                        } else if wasPlaying {
                            write(["event": "state", "receiver": id, "state": ["state": "stopped"]])
                        }
                    }
                    // The TV asked for the previous or next episode (in the same answer, to this host only): the
                    // extension switches.
                    if let go = goes.event(id, r) { write(go) }
                }
            }
        }
        let input = FileHandle.standardInput
        while let req = readFrame(input) {
            if req["t"] != nil {
                // The extension's answer to one of the gateway's fetches: in order, right here.
                watchLock.lock()
                let g = browserGateway
                watchLock.unlock()
                g?.take(req)
                continue
            }
            DispatchQueue.global().async {
                let id = req["id"] ?? NSNull()
                switch handle(req) {
                case .success(let v): write(["id": id, "ok": v])
                case .failure(let e): write(["id": id, "error": e.text])
                }
            }
        }
        // The extension let go of us: what the browser passed on stops, and the TV hears so from Luch.app's relay.
        watchLock.lock()
        browserGateway?.close()
        watchLock.unlock()
        exit(0)
    }

    // MARK: - installing

    static func manifest(path: String, firefox: Bool) -> [String: Any] {
        var m: [String: Any] = ["name": "dev.luch.host", "description": "Luch: cast a video from a web page to a TV",
                                "path": path, "type": "stdio"]
        if firefox {
            m["allowed_extensions"] = [firefoxID]
        } else {
            m["allowed_origins"] = chromeIDs.map { "chrome-extension://\($0)/" }
        }
        return m
    }

    /// Where each browser on macOS looks for host manifests (under ~/Library/Application Support).
    static let dirs: [(String, Bool)] = [
        ("Google/Chrome/NativeMessagingHosts", false),
        ("Chromium/NativeMessagingHosts", false),
        ("BraveSoftware/Brave-Browser/NativeMessagingHosts", false),
        ("Microsoft Edge/NativeMessagingHosts", false),
        ("Yandex/YandexBrowser/NativeMessagingHosts", false),
        ("Arc/User Data/NativeMessagingHosts", false),
        ("Mozilla/NativeMessagingHosts", true),
    ]

    /// Writes the manifest for every browser whose data folder exists; returns the files. `onlyChanged`: a file
    /// already as it would be is left alone and not returned.
    static func install(exe: String, support: URL, onlyChanged: Bool = false) throws -> [String] {
        var done: [String] = []
        for (dir, firefox) in dirs {
            let target = support.appendingPathComponent(dir, isDirectory: true)
            guard FileManager.default.fileExists(atPath: target.deletingLastPathComponent().path) else { continue }
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let file = target.appendingPathComponent("dev.luch.host.json")
            let data = try JSONSerialization.data(withJSONObject: manifest(path: exe, firefox: firefox),
                                                  options: [.prettyPrinted, .sortedKeys])
            if onlyChanged, (try? Data(contentsOf: file)) == data { continue }
            try data.write(to: file)
            done.append(file.path)
        }
        return done
    }
}
