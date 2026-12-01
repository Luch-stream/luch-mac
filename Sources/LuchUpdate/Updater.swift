// Updating Luch by itself, with no server of its own: GitHub's `releases/latest` for the newest version, the release's
// zip and its SHA-256 from the release's assets. A check sends nothing of this Mac (no cookies, no identifiers, a
// User-Agent of "Luch"). Getting an update ready downloads, checks and unpacks it beside the app; installing swaps
// it in. When to install (never while something is shown) and the relaunch are the app's.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// What the person chose and what was last seen, in `update.json` (Home.support), so a test instance keeps its own.
public struct UpdateSettings: Codable, Equatable, Sendable {
    /// "Check for Updates Automatically": at launch and once a day.
    public var automatic = true
    public var lastCheck: Date?
    /// The version the person was last told about by a notification: told once per version.
    public var notified: String?
    /// Set just before an update is swapped in: the version it replaced, and whether Start at Login was on (the
    /// new app tells macOS again if it let go of it).
    public var updatedFrom: String?
    public var loginItem: Bool?

    public init() {}

    public static func load(_ file: URL) -> UpdateSettings {
        guard let data = try? Data(contentsOf: file) else { return UpdateSettings() }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return (try? d.decode(UpdateSettings.self, from: data)) ?? UpdateSettings()
    }

    public func save(_ file: URL) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(self).write(to: file, options: .atomic)
    }

    /// A check is due at launch and then a day after the last one.
    public func due(now: Date, every: TimeInterval = 24 * 3600) -> Bool {
        automatic && (lastCheck.map { now.timeIntervalSince($0) >= every || $0 > now } ?? true)
    }
}

/// `@unchecked Sendable`: `state` is read and written under `lock`; `onChange` is set once, before the first check.
public final class Updater: @unchecked Sendable {
    public static let gitHub = URL(string: "https://api.github.com/repos/Luch-stream/luch-mac/releases/latest")!

    public enum State: Equatable, Sendable {
        case idle
        case checking
        /// The newest there is, or no release at all yet (nil).
        case upToDate(AppVersion?)
        case available(Release)
        case downloading(Release, Double)
        /// Downloaded, checked and unpacked beside the app: `app`, waiting to be swapped in.
        case ready(Release, app: URL)
        case failed(String)
    }

    public struct Config: Sendable {
        public var feed: URL
        public var current: AppVersion
        /// The bundle id the update must have.
        public var bundleID: String
        /// Who signed the running app.
        public var signer: Signer
        /// Where the app is replaced: the running bundle, or the original of a translocated one.
        public var target: URL
        public var arch = ReleaseFeed.arch

        public init(feed: URL, current: AppVersion, bundleID: String, signer: Signer, target: URL) {
            self.feed = feed
            self.current = current
            self.bundleID = bundleID
            self.signer = signer
            self.target = target
        }
    }

    public let config: Config
    private let session: URLSession
    private let lock = NSLock()
    private var _state: State = .idle
    /// Every change of `state`, on the updater's queue.
    public var onChange: ((State) -> Void)?
    private let q = DispatchQueue(label: "luch.update")

    public init(_ config: Config) {
        self.config = config
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 15 * 60
        c.httpAdditionalHeaders = ["User-Agent": "Luch"]
        session = URLSession(configuration: c)
    }

    public var state: State {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    private func set(_ s: State) {
        lock.lock()
        _state = s
        lock.unlock()
        onChange?(s)
    }

    private func get(_ url: URL, accept: String? = nil) throws -> (Data, Int) {
        var req = URLRequest(url: url)
        if let accept { req.setValue(accept, forHTTPHeaderField: "Accept") }
        let done = DispatchSemaphore(value: 0)
        var out: (Data?, URLResponse?, Error?)
        session.dataTask(with: req) { d, r, e in
            out = (d, r, e)
            done.signal()
        }.resume()
        done.wait()
        if let e = out.2 { throw UpdateError(e.localizedDescription) }
        return (out.0 ?? Data(), (out.1 as? HTTPURLResponse)?.statusCode ?? 200)
    }

    // MARK: - check

    /// Asks the feed for the newest release; the answer is also the new state. Blocks: call off the main thread.
    @discardableResult
    public func check() -> State {
        q.sync {
            // A download under way or an update ready is not undone by a check.
            switch state {
            case .downloading, .ready: return state
            default: break
            }
            set(.checking)
            let result: State
            do {
                let (data, status) = try get(config.feed, accept: "application/vnd.github+json")
                if status == 404 {
                    result = .upToDate(nil) // no release published yet
                } else if status != 200 {
                    throw UpdateError(status == 403 || status == 429 ? "GitHub asks to wait (too many checks)"
                                      : "the release feed answered \(status)")
                } else {
                    let r = try ReleaseFeed.parse(data, arch: config.arch)
                    result = r.version > config.current ? .available(r) : .upToDate(r.version)
                }
            } catch {
                result = .failed(error.localizedDescription)
            }
            set(result)
            return result
        }
    }

    // MARK: - getting it ready

    /// Downloads `r`, checks its SHA-256, unpacks it beside the target and checks the app in it: its id, its version
    /// and its signature. The result is also the new state. Blocks: call off the main thread.
    @discardableResult
    public func prepare(_ r: Release) -> State {
        q.sync {
            if case let .ready(had, _) = state, had == r { return state }
            set(.downloading(r, 0))
            var staging: URL?
            do {
                let zip = try download(r)
                defer { try? FileManager.default.removeItem(at: zip) }
                try verifyDigest(zip, r)
                let dir = try Install.staging(beside: config.target)
                staging = dir
                try Install.unzip(zip, into: dir)
                let app = try Install.app(in: dir)
                try verifyApp(app, r)
                Install.dequarantine(app)
                let s = State.ready(r, app: app)
                set(s)
                return s
            } catch {
                if let staging { try? FileManager.default.removeItem(at: staging) }
                let s = State.failed(error.localizedDescription)
                set(s)
                return s
            }
        }
    }

    private func download(_ r: Release) throws -> URL {
        let done = DispatchSemaphore(value: 0)
        var out: (URL?, URLResponse?, Error?)
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("luch-update-\(UUID().uuidString).zip")
        let task = session.downloadTask(with: r.zip) { file, resp, err in
            if let file { try? FileManager.default.moveItem(at: file, to: dest) }
            out = (file == nil ? nil : dest, resp, err)
            done.signal()
        }
        // Told in whole percents, not at every packet.
        var told = 0
        let watch = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            let percent = Int(min(1, max(0, p.fractionCompleted)) * 100)
            guard percent > told else { return }
            told = percent
            self?.set(.downloading(r, Double(percent) / 100))
        }
        task.resume()
        done.wait()
        watch.invalidate()
        if let e = out.2 { throw UpdateError("the download failed: \(e.localizedDescription)") }
        let status = (out.1 as? HTTPURLResponse)?.statusCode ?? 200
        guard status == 200, let file = out.0, FileManager.default.fileExists(atPath: file.path) else {
            throw UpdateError("the download failed (\(status))")
        }
        return file
    }

    private func verifyDigest(_ zip: URL, _ r: Release) throws {
        var expected: [String] = []
        if let sums = r.checksum {
            let (data, status) = try get(sums)
            guard status == 200, let hex = ReleaseFeed.sha256(in: String(decoding: data, as: UTF8.self), for: r.zipName)
            else { throw UpdateError("the release's SHA-256 cannot be read") }
            expected.append(hex)
        }
        if let d = r.digest { expected.append(d) }
        guard !expected.isEmpty else { throw UpdateError("the release publishes no SHA-256") }
        let got = try Digest.sha256(of: zip)
        guard expected.allSatisfy({ $0 == got }) else {
            throw UpdateError("the download is not what the release published (its SHA-256 differs)")
        }
    }

    private func verifyApp(_ app: URL, _ r: Release) throws {
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        guard info["CFBundleIdentifier"] as? String == config.bundleID else {
            throw UpdateError("the download is not Luch (\(info["CFBundleIdentifier"] as? String ?? "no id"))")
        }
        guard let v = (info["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init), v == r.version else {
            throw UpdateError("the download is version \(info["CFBundleShortVersionString"] as? String ?? "?"), not \(r.version)")
        }
        try CodeSignature.check(app)
        if let why = CodeSignature.refusal(new: try CodeSignature.signer(of: app), running: config.signer) {
            throw UpdateError(why)
        }
    }

    // MARK: - installing

    /// Swaps the ready app in for the target. Returns the folder that now holds the old app, to remove once this
    /// process has quit. The caller relaunches.
    public func install() throws -> URL {
        try q.sync {
            guard case let .ready(_, app) = state else { throw UpdateError("no update is ready") }
            let staging = app.deletingLastPathComponent()
            do {
                try Install.swap(app, into: config.target)
            } catch {
                try? FileManager.default.removeItem(at: staging)
                set(.failed(error.localizedDescription))
                throw error
            }
            set(.idle)
            return staging
        }
    }

    /// Drops a ready update (removes what was unpacked).
    public func discard() {
        q.sync {
            if case let .ready(_, app) = state { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
            set(.idle)
        }
    }
}
