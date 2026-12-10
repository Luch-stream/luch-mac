// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import XCTest
@testable import LuchUpdate

/// Updating by itself: the versions, GitHub's answer, the SHA-256 and the signature, and a whole update from a fake
/// release on loopback into a folder of its own.
final class UpdateTests: XCTestCase {
    func testVersions() {
        XCTAssertEqual(AppVersion("v0.5.0"), AppVersion("0.5"))
        XCTAssertLessThan(AppVersion("0.5")!, AppVersion("v0.5.1")!)
        XCTAssertLessThan(AppVersion("0.9.9")!, AppVersion("0.10")!)
        XCTAssertLessThan(AppVersion("1.2.3")!, AppVersion("2")!)
        XCTAssertEqual(AppVersion("1.0.0-beta.2"), AppVersion("1"))
        XCTAssertEqual(AppVersion("0.5")?.description, "0.5.0")
        XCTAssertEqual(AppVersion("v1.2.3.4")?.description, "1.2.3.4")
        for bad in ["", "v", "x1", "1..2", "1.a", "-1", "1.2.3.4.5", "١.٢"] { XCTAssertNil(AppVersion(bad), bad) }
    }

    private func feed(tag: String = "v0.5.1", draft: Bool = false, assets: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "tag_name": tag, "draft": draft, "prerelease": false, "html_url": "https://example.com/r/\(tag)",
            "body": "What changed", "assets": assets,
        ])
    }

    private func asset(_ name: String, _ url: String = "https://example.com/dl", digest: String? = nil) -> [String: Any] {
        var a: [String: Any] = ["name": name, "browser_download_url": url + "/" + name, "size": 1234]
        if let digest { a["digest"] = digest }
        return a
    }

    func testFeedPicksThisMacsZipAndItsChecksum() throws {
        let r = try ReleaseFeed.parse(feed(assets: [
            asset("Luch-macOS-v0.5.1-x86_64.zip"), asset("Luch-macOS-v0.5.1-arm64.zip"),
            asset("Luch-macOS-v0.5.1-arm64.zip.sha256"), asset("LuchViewer.zip"),
        ]), arch: "arm64")
        XCTAssertEqual(r.version, AppVersion("0.5.1"))
        XCTAssertEqual(r.zipName, "Luch-macOS-v0.5.1-arm64.zip")
        XCTAssertEqual(r.checksum?.lastPathComponent, "Luch-macOS-v0.5.1-arm64.zip.sha256")
        XCTAssertEqual(r.size, 1234)
        XCTAssertEqual(r.page?.absoluteString, "https://example.com/r/v0.5.1")
        XCTAssertNil(r.digest)
    }

    func testFeedTakesGitHubsDigestAndRefusesWhatCannotBeChecked() throws {
        let hex = String(repeating: "ab", count: 32)
        let r = try ReleaseFeed.parse(feed(assets: [asset("Luch-macOS-v0.5.1-arm64.zip", digest: "sha256:" + hex.uppercased())]),
                                      arch: "arm64")
        XCTAssertEqual(r.digest, hex)
        XCTAssertNil(r.checksum)
        // No SHA-256 at all, no zip for this Mac, a draft: nothing to offer.
        XCTAssertThrowsError(try ReleaseFeed.parse(feed(assets: [asset("Luch-macOS-v0.5.1-arm64.zip")]), arch: "arm64"))
        XCTAssertThrowsError(try ReleaseFeed.parse(feed(assets: [asset("Luch-macOS-v0.5.1-x86_64.zip"),
                                                                 asset("Luch-macOS-v0.5.1-x86_64.zip.sha256")]), arch: "arm64"))
        XCTAssertThrowsError(try ReleaseFeed.parse(feed(draft: true, assets: [asset("Luch-macOS-v0.5.1-arm64.zip", digest: "sha256:" + hex)]),
                                                   arch: "arm64"))
        XCTAssertThrowsError(try ReleaseFeed.parse(Data("not json".utf8)))
    }

    func testChecksumFiles() {
        let hex = String(repeating: "0f", count: 32)
        XCTAssertEqual(ReleaseFeed.sha256(in: "\(hex)  Luch.zip\n", for: "Luch.zip"), hex)
        XCTAssertEqual(ReleaseFeed.sha256(in: "\(hex.uppercased()) *dist/Luch.zip", for: "Luch.zip"), hex)
        XCTAssertEqual(ReleaseFeed.sha256(in: "\(hex)\n", for: "Luch.zip"), hex)
        XCTAssertNil(ReleaseFeed.sha256(in: "\(hex)  Other.zip\n", for: "Luch.zip"))
        XCTAssertNil(ReleaseFeed.sha256(in: "abc  Luch.zip", for: "Luch.zip"))
    }

    func testDigestOfAFile() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("luch-digest-\(UUID().uuidString)")
        try Data("abc".utf8).write(to: f)
        defer { try? FileManager.default.removeItem(at: f) }
        XCTAssertEqual(try Digest.sha256(of: f), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testCheckedAtLaunchThenDaily() {
        var s = UpdateSettings()
        let now = Date()
        XCTAssertTrue(s.due(now: now))
        s.lastCheck = now.addingTimeInterval(-3600)
        XCTAssertFalse(s.due(now: now))
        s.lastCheck = now.addingTimeInterval(-25 * 3600)
        XCTAssertTrue(s.due(now: now))
        s.lastCheck = now.addingTimeInterval(3600) // the clock went back
        XCTAssertTrue(s.due(now: now))
        s.automatic = false
        XCTAssertFalse(s.due(now: now))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("luch-update-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        s.notified = "0.5.1"
        s.save(file)
        XCTAssertEqual(UpdateSettings.load(file).notified, "0.5.1")
        XCTAssertEqual(UpdateSettings.load(file).automatic, false)
    }

    func testOnlyTheSameDeveloperReplacesADeveloperIDApp() {
        let adHoc = Signer(team: nil, developerID: false, adHoc: true)
        let mine = Signer(team: "AAAAAAAAAA", developerID: true, adHoc: false)
        let theirs = Signer(team: "BBBBBBBBBB", developerID: true, adHoc: false)
        let dev = Signer(team: "AAAAAAAAAA", developerID: false, adHoc: false)
        // Ad hoc (the releases until notarized) and a developer's own build take any intact signature…
        XCTAssertNil(CodeSignature.refusal(new: adHoc, running: adHoc))
        XCTAssertNil(CodeSignature.refusal(new: mine, running: adHoc))
        XCTAssertNil(CodeSignature.refusal(new: adHoc, running: dev))
        // …a Developer ID app only its own team's Developer ID.
        XCTAssertNil(CodeSignature.refusal(new: mine, running: mine))
        XCTAssertNotNil(CodeSignature.refusal(new: theirs, running: mine))
        XCTAssertNotNil(CodeSignature.refusal(new: adHoc, running: mine))
        XCTAssertNotNil(CodeSignature.refusal(new: dev, running: mine))
    }

    func testPathsAndQuarantine() throws {
        XCTAssertTrue(Install.inApplications(URL(fileURLWithPath: "/Applications/Luch.app")))
        XCTAssertTrue(Install.inApplications(URL(fileURLWithPath: "/Users/x/Applications/Luch.app"),
                                             home: URL(fileURLWithPath: "/Users/x")))
        XCTAssertFalse(Install.inApplications(URL(fileURLWithPath: "/Users/x/Downloads/Luch.app"),
                                              home: URL(fileURLWithPath: "/Users/x")))
        XCTAssertFalse(Install.inApplications(URL(fileURLWithPath: "/Applications-test/Luch.app")))
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try fakeApp(in: dir, version: "0.5.0")
        XCTAssertFalse(Install.translocated(app))
        XCTAssertEqual(Install.original(app), app)
        let inner = app.appendingPathComponent("Contents/Info.plist")
        for f in [app, inner] {
            XCTAssertEqual(setxattr(f.path, "com.apple.quarantine", "0081;00000000;Safari;", 21, 0, XATTR_NOFOLLOW), 0)
        }
        XCTAssertTrue(Install.quarantined(app))
        Install.dequarantine(app)
        XCTAssertFalse(Install.quarantined(app))
        XCTAssertFalse(Install.quarantined(inner))
    }

    func testSignatureOfAnAdHocApp() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try fakeApp(in: dir, version: "0.5.1")
        try CodeSignature.check(app)
        let s = try CodeSignature.signer(of: app)
        XCTAssertTrue(s.adHoc)
        XCTAssertFalse(s.developerID)
        XCTAssertNil(s.team)
        // A file changed after signing breaks it.
        try Data("x".utf8).write(to: app.appendingPathComponent("Contents/Resources/extra.txt"))
        XCTAssertThrowsError(try CodeSignature.check(app))
    }

    /// A real Developer ID signature (opt-in: LUCH_TEST_SIGN_ID="Developer ID Application: Name (TEAMID)", an identity
    /// in this Mac's keychain): the first Developer ID release replaces an ad-hoc one, and after that only the same
    /// team's Developer ID replaces it.
    func testADeveloperIDBuildReplacesAnAdHocOneAndThenOnlyItsTeam() throws {
        guard let identity = ProcessInfo.processInfo.environment["LUCH_TEST_SIGN_ID"], identity.contains("Developer ID"),
              let open = identity.lastIndex(of: "("), let close = identity.lastIndex(of: ")") else {
            throw XCTSkip("no Developer ID identity given (LUCH_TEST_SIGN_ID)")
        }
        let team = String(identity[identity.index(after: open)..<close])
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let running = try fakeApp(in: dir.appendingPathComponent("running"), version: "0.5.2")
        let new = try fakeApp(in: dir.appendingPathComponent("new"), version: "0.5.3")
        try run("/usr/bin/codesign", ["--force", "--options", "runtime", "--timestamp", "--sign", identity, new.path])
        try CodeSignature.check(new)
        let signed = try CodeSignature.signer(of: new)
        XCTAssertTrue(signed.developerID)
        XCTAssertFalse(signed.adHoc)
        XCTAssertEqual(signed.team, team)
        let adHoc = try CodeSignature.signer(of: running)
        XCTAssertTrue(adHoc.adHoc)
        XCTAssertNil(CodeSignature.refusal(new: signed, running: adHoc), "0.5.2 (ad hoc) takes the first Developer ID release")
        XCTAssertNil(CodeSignature.refusal(new: signed, running: signed), "and then its team's")
        XCTAssertNotNil(CodeSignature.refusal(new: adHoc, running: signed), "but no ad-hoc build after that")
        let other = Signer(team: team == "AAAAAAAAAA" ? "BBBBBBBBBB" : "AAAAAAAAAA", developerID: true, adHoc: false)
        XCTAssertNotNil(CodeSignature.refusal(new: other, running: signed), "nor another team's")
    }

    // MARK: - a whole update from a fake release

    func testUpdateFromAFakeReleaseSwapsTheAppInPlace() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = try fakeApp(in: dir.appendingPathComponent("Applications"), version: "0.5.0")
        let release = try fakeRelease(in: dir.appendingPathComponent("release"), version: "0.5.1")
        let server = serve(release)
        let u = Updater(config(server, target: target))
        var seen: [String] = []
        let seenLock = NSLock()
        u.onChange = { s in
            seenLock.lock()
            if case .downloading = s { seen.append("downloading") }
            seenLock.unlock()
        }
        guard case let .available(r) = u.check() else { return XCTFail("\(u.state)") }
        XCTAssertEqual(r.version, AppVersion("0.5.1"))
        guard case let .ready(_, app) = u.prepare(r) else { return XCTFail("\(u.state)") }
        XCTAssertFalse(Install.quarantined(app))
        XCTAssertEqual(app.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path,
                       target.deletingLastPathComponent().resolvingSymlinksInPath().path)
        XCTAssertEqual(version(of: target), "0.5.0") // nothing replaced until asked
        let old = try u.install()
        XCTAssertEqual(version(of: target), "0.5.1")
        XCTAssertEqual(version(of: old.appendingPathComponent("Luch.app")), "0.5.0")
        XCTAssertEqual(u.state, .idle)
        seenLock.lock()
        XCTAssertFalse(seen.isEmpty)
        seenLock.unlock()
        // The same version again is not an update.
        let now = Updater(config(server, target: target, current: "0.5.1"))
        XCTAssertEqual(now.check(), .upToDate(AppVersion("0.5.1")))
    }

    func testAZipThatIsNotWhatWasPublishedIsRefused() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = try fakeApp(in: dir.appendingPathComponent("Applications"), version: "0.5.0")
        var release = try fakeRelease(in: dir.appendingPathComponent("release"), version: "0.5.1")
        release.sha256 = String(repeating: "0", count: 64)
        let u = Updater(config(serve(release), target: target))
        guard case let .available(r) = u.check() else { return XCTFail("\(u.state)") }
        guard case let .failed(why) = u.prepare(r) else { return XCTFail("\(u.state)") }
        XCTAssertTrue(why.contains("SHA-256"), why)
        XCTAssertEqual(version(of: target), "0.5.0")
        XCTAssertEqual(try leftovers(beside: target), [])
    }

    func testAnAppOfAnotherVersionOrIdIsRefused() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = try fakeApp(in: dir.appendingPathComponent("Applications"), version: "0.5.0")
        // The tag says 0.5.2, the app in the zip is 0.5.1: an update that would be offered again and again.
        let mislabeled = try fakeRelease(in: dir.appendingPathComponent("r1"), version: "0.5.1", tag: "v0.5.2")
        var u = Updater(config(serve(mislabeled), target: target))
        guard case let .available(r) = u.check() else { return XCTFail("\(u.state)") }
        guard case let .failed(why) = u.prepare(r) else { return XCTFail("\(u.state)") }
        XCTAssertTrue(why.contains("version"), why)
        let other = try fakeRelease(in: dir.appendingPathComponent("r2"), version: "0.5.1", id: "dev.example.other")
        u = Updater(config(serve(other), target: target))
        guard case let .available(r2) = u.check() else { return XCTFail("\(u.state)") }
        guard case let .failed(why2) = u.prepare(r2) else { return XCTFail("\(u.state)") }
        XCTAssertTrue(why2.contains("not Luch"), why2)
        XCTAssertEqual(try leftovers(beside: target), [])
    }

    func testNoReleaseYetIsUpToDate() {
        let server = TestHTTPServer { _ in TestResponse(status: 404, body: Data("{\"message\":\"Not Found\"}".utf8)) }
        let u = Updater(Updater.Config(feed: URL(string: "http://127.0.0.1:\(server.port)/latest")!,
                                       current: AppVersion("0.5")!, bundleID: "dev.luch.mac",
                                       signer: Signer(team: nil, developerID: false, adHoc: true),
                                       target: URL(fileURLWithPath: "/nonexistent/Luch.app")))
        XCTAssertEqual(u.check(), .upToDate(nil))
        withExtendedLifetime(server) {}
    }

    // MARK: - fakes

    private var servers: [TestHTTPServer] = []

    private struct FakeRelease {
        var tag: String
        var zip: Data
        var sha256: String
    }

    private func serve(_ r: FakeRelease) -> TestHTTPServer {
        var port: UInt16 = 0
        let name = "Luch-macOS-\(r.tag)-\(ReleaseFeed.arch).zip"
        let server = TestHTTPServer { req in
            let base = "http://127.0.0.1:\(port)"
            switch req.path {
            case "/latest":
                let json: [String: Any] = ["tag_name": r.tag, "draft": false, "prerelease": false, "html_url": base + "/page",
                                           "assets": [["name": name, "browser_download_url": base + "/dl/" + name, "size": r.zip.count],
                                                      ["name": name + ".sha256", "browser_download_url": base + "/dl/" + name + ".sha256"]]]
                return TestResponse(status: 200, headers: [("Content-Type", "application/json")],
                                    body: try! JSONSerialization.data(withJSONObject: json))
            case "/dl/" + name: return TestResponse(status: 200, body: r.zip)
            case "/dl/" + name + ".sha256": return TestResponse(status: 200, body: Data("\(r.sha256)  \(name)\n".utf8))
            default: return TestResponse(status: 404)
            }
        }
        port = server.port
        servers.append(server)
        return server
    }

    private func config(_ s: TestHTTPServer, target: URL, current: String = "0.5.0") -> Updater.Config {
        Updater.Config(feed: URL(string: "http://127.0.0.1:\(s.port)/latest")!, current: AppVersion(current)!,
                       bundleID: "dev.luch.mac", signer: Signer(team: nil, developerID: false, adHoc: true), target: target)
    }

    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("luch-update-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.resolvingSymlinksInPath()
    }

    /// A bundle as Tools/make-app.sh makes it, signed ad hoc: an executable, a resource, an Info.plist.
    private func fakeApp(in dir: URL, version: String, id: String = "dev.luch.mac") throws -> URL {
        let app = dir.appendingPathComponent("Luch.app")
        let fm = FileManager.default
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/LuchApp").path)
        try Data(version.utf8).write(to: app.appendingPathComponent("Contents/Resources/version.txt"))
        let info: NSDictionary = ["CFBundleExecutable": "LuchApp", "CFBundleIdentifier": id, "CFBundleName": "Luch",
                                  "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version]
        info.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true)
        try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        return app
    }

    private func fakeRelease(in dir: URL, version: String, tag: String? = nil, id: String = "dev.luch.mac") throws -> FakeRelease {
        let app = try fakeApp(in: dir, version: version, id: id)
        let zip = dir.appendingPathComponent("release.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path])
        return FakeRelease(tag: tag ?? "v" + version, zip: try Data(contentsOf: zip), sha256: try Digest.sha256(of: zip))
    }

    private func version(of app: URL) -> String? {
        (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }

    private func leftovers(beside app: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: app.deletingLastPathComponent().path).filter { $0 != "Luch.app" }
    }

    private func run(_ exe: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 { throw UpdateError("\(exe) failed") }
    }
}
