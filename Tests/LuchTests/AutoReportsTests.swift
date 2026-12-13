// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LuchCrash
import LuchProto

/// Automatic crash and error reports: what leaves the person's Mac (scrubbing, the event, the envelope), how often
/// (signature, rate limit) and where a crash is read from (the app's own record, macOS's .ips), with a GlitchTip on
/// loopback; and the crash handlers themselves, in a probe process that crashes on purpose.
final class AutoReportsTests: XCTestCase {
    let env = Environment(os: "macOS", osVersion: "99.1", osBuild: "99A123", arch: "arm64", model: "Mac99,1")

    // MARK: - scrubbing

    func testScrubbingTakesOutHomesAddressesAndNames() {
        let t = Scrub.text("""
            cannot open /Users/anna.k/Library/Luch/x.json and /Volumes/Anna Disk/y; \
            /Users/Shared/z stays; to 10.20.30.40:7171 and [fe80::1c2b:3aff:fe4d:9e01%en0]:7172, \
            mac 3c:22:fb:01:02:03, mail anna@example.org, host Annas-MacBook-Pro.local, \
            url http://tv.home.arpa:8080/x, “Holiday Photos.key” not found, Anna's TV went away; anna's tv too; the TV said no
            """, names: ["Anna's TV", "TV"])
        XCTAssertFalse(t.contains("anna.k"), t)
        XCTAssertTrue(t.contains("/Users/<user>/Library/Luch/x.json"), t)
        XCTAssertTrue(t.contains("/Volumes/<disk>"), t)
        XCTAssertTrue(t.contains("/Users/Shared/z"), t)
        XCTAssertTrue(t.contains("to <ip>:7171"), t)
        XCTAssertTrue(t.contains("[<ip>]:7172"), t)
        XCTAssertTrue(t.contains("mac <mac>"), t)
        XCTAssertTrue(t.contains("mail <email>"), t)
        XCTAssertTrue(t.contains("host <host>.local"), t)
        XCTAssertTrue(t.contains("url http://<host>:8080/x"), t)
        XCTAssertTrue(t.contains("“<…>” not found"), t)
        XCTAssertTrue(t.contains("<name> went away; <name> too"), t)
        XCTAssertTrue(t.contains("the TV said no"), "a name under 3 letters is not hidden: " + t)
    }

    func testScrubbingKeepsWhatIsNotPersonal() {
        let s = "encoder: encode failed: -12902 at 07:26:56 in Engine.swift:695, std::__1::basic_string, 0x0"
        XCTAssertEqual(Scrub.text(s), s)
    }

    // MARK: - signature and event

    func crash() -> Incident {
        var i = Incident(kind: .crash, component: "app", type: "EXC_BAD_ACCESS", message: "KERN_INVALID_ADDRESS at 0x8",
                         mechanism: "mach", time: Date(timeIntervalSince1970: 1_767_323_045), version: "0.9", build: "42")
        i.signal = (11, "SIGSEGV")
        i.thread = "main"
        i.frames = [Frame(image: "libsystem_kernel.dylib", address: 0x1_8000_0010, offset: 0x10, symbol: "__pthread_kill"),
                    Frame(image: "LuchApp", address: 0x1_0000_1234, offset: 0x1234, symbol: "Engine.reportStats()",
                          file: "/Users/someone/src/Engine.swift", line: 695, inApp: true),
                    Frame(image: "LuchApp", address: 0x1_0000_2000, offset: 0x2000, inApp: true),
                    Frame(image: "libdispatch.dylib", address: 0x1_8100_0100, offset: 0x100, symbol: "_dispatch_client_callout"),
                    Frame(image: "libdispatch.dylib", address: 0x1_8100_0200, offset: 0x200, symbol: "_dispatch_lane_drain")]
        i.images = [Image(name: "LuchApp", uuid: "11111111-2222-3333-4444-555555555555", base: 0x1_0000_0000, size: 0x10_0000, main: true),
                    Image(name: "/usr/lib/system/libdispatch.dylib", uuid: "22222222-3333-4444-5555-666666666666",
                          base: 0x1_8100_0000, size: 0x4_8000, main: false),
                    Image(name: "libobjc.A.dylib", uuid: "33333333-4444-5555-6666-777777777777", base: 0x1_9000_0000,
                          size: 0x1000, main: false)]
        return i
    }

    func testTheSignatureIsKindMessageAndTheFirstTellingFrames() {
        XCTAssertEqual(crash().signature(),
                       "crash|EXC_BAD_ACCESS: KERN_INVALID_ADDRESS at 0x…|Engine.reportStats()\nLuchApp+0x2000\n_dispatch_client_callout")
        var other = crash()
        other.message = "KERN_INVALID_ADDRESS at 0x7f00dead"
        XCTAssertEqual(other.signature(), crash().signature(), "the same crash at another address")
        other.frames.remove(at: 1)
        XCTAssertNotEqual(other.signature(), crash().signature())

        let a = Incident(kind: .error, component: "session", type: "session",
                         message: "stopped: Anna's TV went away after 1234567 ms (to 10.0.0.7:7171)", mechanism: "log",
                         time: Date(), version: "0.9", build: "42")
        var b = a
        b.message = "stopped: Anna's TV went away after 98765432 ms (to 10.0.0.9:7172)"
        XCTAssertEqual(a.signature(names: ["Anna's TV"]), "error|stopped: <name> went away after N ms (to <ip>:N)|")
        XCTAssertEqual(a.signature(names: ["Anna's TV"]), b.signature(names: ["Anna's TV"]))
    }

    func testACrashIsAFatalNativeEventWithFramesAndNothingPersonal() throws {
        let e = crash().event(id: "0123456789abcdef0123456789abcdef", environment: env, names: [])
        XCTAssertEqual(e["level"] as? String, "fatal")
        XCTAssertEqual(e["platform"] as? String, "native")
        XCTAssertEqual(e["release"] as? String, "luch-mac@0.9")
        XCTAssertEqual(e["environment"] as? String, "dev", "the tests' bundle says no environment: dev")
        XCTAssertEqual(crash().event(id: "0123456789abcdef0123456789abcdef", environment: env,
                                     deployment: "production")["environment"] as? String, "production")
        XCTAssertEqual(e["dist"] as? String, "42")
        XCTAssertEqual(e["logger"] as? String, "luch.crash")
        XCTAssertEqual(e["timestamp"] as? Double, 1_767_323_045)
        XCTAssertEqual(e["fingerprint"] as? [String], [crash().signature()])
        XCTAssertEqual(e["tags"] as? [String: String], ["os": "macOS 99.1", "arch": "arm64", "model": "Mac99,1",
                                                        "kind": "crash", "component": "app", "mechanism": "mach",
                                                        "thread": "main"])
        let contexts = e["contexts"] as? [String: [String: String]]
        XCTAssertEqual(contexts?["os"], ["name": "macOS", "version": "99.1", "build": "99A123"])
        XCTAssertEqual(contexts?["device"], ["model": "Mac99,1", "arch": "arm64"])
        XCTAssertEqual(contexts?["app"], ["app_version": "0.9", "app_build": "42"])
        for key in ["user", "server_name", "extra", "breadcrumbs", "request"] { XCTAssertNil(e[key], key) }

        let values = try XCTUnwrap((e["exception"] as? [String: Any])?["values"] as? [[String: Any]])
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values[0]["type"] as? String, "EXC_BAD_ACCESS")
        XCTAssertEqual(values[0]["value"] as? String, "KERN_INVALID_ADDRESS at 0x8")
        let mech = try XCTUnwrap(values[0]["mechanism"] as? [String: Any])
        XCTAssertEqual(mech["type"] as? String, "mach")
        XCTAssertEqual(mech["handled"] as? Bool, false)
        XCTAssertEqual((mech["meta"] as? [String: [String: Any]])?["signal"]?["name"] as? String, "SIGSEGV")
        let frames = try XCTUnwrap((values[0]["stacktrace"] as? [String: Any])?["frames"] as? [[String: Any]])
        XCTAssertEqual(frames.count, 5)
        XCTAssertEqual(frames.last?["function"] as? String, "__pthread_kill", "the crashing frame last")
        XCTAssertEqual(frames[3]["function"] as? String, "Engine.reportStats()")
        XCTAssertEqual(frames[3]["filename"] as? String, "Engine.swift", "a file's name, never its folder")
        XCTAssertEqual(frames[3]["lineno"] as? Int, 695)
        XCTAssertEqual(frames[3]["in_app"] as? Bool, true)
        XCTAssertEqual(frames[3]["package"] as? String, "LuchApp")
        XCTAssertEqual(frames[3]["instruction_addr"] as? String, "0x100001234")
        XCTAssertEqual(frames[2]["function"] as? String, "LuchApp+0x2000")

        let images = try XCTUnwrap((e["debug_meta"] as? [String: Any])?["images"] as? [[String: Any]])
        XCTAssertEqual(images.map { $0["code_file"] as? String }, ["LuchApp", "libdispatch.dylib"],
                       "the main image and the ones with frames, by name only")
        XCTAssertEqual(images[0]["debug_id"] as? String, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(images[0]["image_addr"] as? String, "0x100000000")

        let json = String(decoding: Sentry.json(e), as: UTF8.self)
        XCTAssertFalse(json.contains("someone"), json)
        XCTAssertFalse(json.contains("/usr/lib"), json)
    }

    func testAnErrorIsAnErrorEventWithItsComponentAndHiddenNames() {
        let i = Incident(kind: .error, component: "receive", type: "receive",
                         message: "Anna's iPhone at 192.168.1.30: could not open the media sockets", mechanism: "log",
                         time: Date(timeIntervalSince1970: 5), version: "0.9", build: "")
        let e = i.event(id: "0123456789abcdef0123456789abcdef", environment: env, names: ["Anna's iPhone"])
        XCTAssertEqual(e["level"] as? String, "error")
        XCTAssertEqual(e["logger"] as? String, "luch.error")
        XCTAssertEqual(e["message"] as? String, "receive: <name> at <ip>: could not open the media sockets")
        XCTAssertEqual((e["tags"] as? [String: String])?["component"], "receive")
        XCTAssertEqual((e["tags"] as? [String: String])?["kind"], "error")
        XCTAssertNil(e["dist"])
        XCTAssertNil(e["debug_meta"])
        let json = String(decoding: Sentry.json(e), as: UTF8.self)
        XCTAssertFalse(json.contains("Anna"), json)
        XCTAssertFalse(json.contains("192.168"), json)
    }

    // MARK: - rate limit

    func testOneEventASignatureAnHourAndThirtyADay() throws {
        var r = RateLimit()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(r.allow("a", now: t0))
        XCTAssertFalse(r.allow("a", now: t0.addingTimeInterval(3599)))
        XCTAssertTrue(r.allow("a", now: t0.addingTimeInterval(3600)))
        for n in 0..<28 { XCTAssertTrue(r.allow("s\(n)", now: t0.addingTimeInterval(3700)), "\(n)") }
        XCTAssertFalse(r.allow("one more", now: t0.addingTimeInterval(3800)), "30 in a day")
        XCTAssertFalse(r.allow("one more", now: t0.addingTimeInterval(86_399)))
        XCTAssertTrue(r.allow("one more", now: t0.addingTimeInterval(86_400 + 3600)), "a day later")

        let file = try tempDir().appendingPathComponent("state.json")
        r.ipsChecked = 12.5
        r.save(file)
        XCTAssertEqual(RateLimit.load(file), r)
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("one more"),
                       "the file keeps hashes, not messages")
    }

    // MARK: - reading crashes

    func testTheAppsRecordReadsBack() throws {
        let text = CrashRecord.header(version: "0.9", build: "42", pid: 4242, launched: Date(timeIntervalSince1970: 100))
            + """
            signal 11 SIGSEGV
            code 2
            address 0x8
            time 160
            thread main
            frame 0x100001234 0
            frame 0x181000100 7
            frame 0x199999999 -1
            image 0 11111111-2222-3333-4444-555555555555 0x100000000 0x100000 main LuchApp
            image 7 22222222-3333-4444-5555-666666666666 0x181000000 0x48000 - libdispatch.dylib
            end

            """
        let i = try XCTUnwrap(CrashRecord.parse(text))
        XCTAssertEqual(i.kind, .crash)
        XCTAssertEqual(i.type, "SIGSEGV")
        XCTAssertEqual(i.message, "bad memory access at 0x8")
        XCTAssertEqual(i.mechanism, "signal")
        XCTAssertEqual(i.signal?.number, 11)
        XCTAssertEqual(i.pid, 4242)
        XCTAssertEqual(i.version, "0.9")
        XCTAssertEqual(i.build, "42")
        XCTAssertEqual(i.time, Date(timeIntervalSince1970: 160))
        XCTAssertEqual(i.thread, "main")
        XCTAssertEqual(i.source, "record")
        XCTAssertEqual(i.frames, [Frame(image: "LuchApp", address: 0x1_0000_1234, offset: 0x1234, inApp: true),
                                  Frame(image: "libdispatch.dylib", address: 0x1_8100_0100, offset: 0x100),
                                  Frame(image: "", address: 0x1_9999_9999)])
        XCTAssertEqual(i.images.map(\.name), ["LuchApp", "libdispatch.dylib"])
        XCTAssertNil(CrashRecord.parse(""), "an empty record: that launch did not crash")
        XCTAssertNil(CrashRecord.parse(CrashRecord.header(version: "1", build: "1", pid: 1, launched: Date())))
    }

    func testAnUncaughtExceptionsRecordTellsTheException() throws {
        let text = CrashRecord.exceptionLines(name: "NSRangeException", reason: "index 3\nbeyond bounds",
                                              frames: [Frame(image: "CoreFoundation", address: 0x19de6e8b4, offset: 0xf18b4,
                                                             symbol: "__exceptionPreprocess"),
                                                       Frame(image: "LuchApp", address: 0x1_0000_2584, offset: 0x2584,
                                                             symbol: "AppDelegate.tick()")])
            + CrashRecord.header(version: "0.9", build: "42", pid: 7, launched: Date())
            + "signal 6 SIGABRT\nframe 0x19dd01650 75\nimage 0 11111111-2222-3333-4444-555555555555 0x100000000 0x100000 main LuchApp\nend\n"
        let i = try XCTUnwrap(CrashRecord.parse(text))
        XCTAssertEqual(i.type, "NSRangeException")
        XCTAssertEqual(i.message, "index 3 beyond bounds")
        XCTAssertEqual(i.mechanism, "nsexception")
        XCTAssertEqual(i.signal?.name, "SIGABRT")
        XCTAssertEqual(i.frames.map(\.key), ["__exceptionPreprocess", "AppDelegate.tick()"], "where it was thrown")
        XCTAssertEqual(i.frames.map(\.inApp), [false, true])
        XCTAssertEqual(i.signature(), "crash|NSRangeException: index 3 beyond bounds|AppDelegate.tick()")
    }

    func ips() throws -> Data { try Data(contentsOf: fixture("crash-synthetic.ips")) }

    /// A pid no process has now. A scan leaves the record of a pid still running alone (that launch has not
    /// crashed), so a fixed pid fails wherever a process happens to have it, as on a CI machine.
    func deadPID() -> Int32 {
        var pid: Int32 = 99_000
        while kill(pid, 0) == 0 || errno != ESRCH { pid -= 1 }
        return pid
    }

    /// The fixture with its body changed by `f`.
    func ips(_ f: (inout [String: Any]) -> Void) throws -> Data {
        let d = try ips()
        let nl = d.firstIndex(of: 0x0A)!
        var body = try XCTUnwrap(try JSONSerialization.jsonObject(with: d[d.index(after: nl)...]) as? [String: Any])
        f(&body)
        return d[...nl] + (try JSONSerialization.data(withJSONObject: body))
    }

    func testMacOSsReportGivesTheSymbolizedCrash() throws {
        let i = try XCTUnwrap(IPS.parse(try ips()))
        XCTAssertEqual(i.kind, .crash)
        XCTAssertEqual(i.type, "EXC_BREAKPOINT")
        XCTAssertEqual(i.signal?.name, "SIGTRAP")
        XCTAssertEqual(i.signal?.number, 5)
        XCTAssertEqual(i.message, "Swift runtime failure: arithmetic overflow")
        XCTAssertEqual(i.mechanism, "mach")
        XCTAssertEqual(i.pid, 4242)
        XCTAssertEqual(i.version, "0.9")
        XCTAssertEqual(i.build, "42")
        XCTAssertEqual(i.thread, "luch.stats")
        XCTAssertEqual(i.source, "ips")
        XCTAssertEqual(i.environment, Environment(os: "macOS", osVersion: "99.1", osBuild: "99A123", arch: "arm64",
                                                  model: "Mac99,1"))
        XCTAssertEqual(i.frames.count, 5)
        XCTAssertEqual(i.frames[1], Frame(image: "LuchApp", address: 0x1_0000_0000 + 281_456, offset: 281_456,
                                          symbol: "Engine.reportStats()", file: "Engine.swift", line: 695, inApp: true))
        XCTAssertEqual(i.frames[3].image, "libdispatch.dylib")
        XCTAssertFalse(i.frames[3].inApp)
        XCTAssertEqual(i.images.map(\.main), [true, false, false])
        XCTAssertEqual(i.time.timeIntervalSince1970, 1_767_323_045.123, accuracy: 0.01)

        let json = String(decoding: Sentry.json(i.event(id: "0123456789abcdef0123456789abcdef", environment: env)),
                          as: UTF8.self)
        for secret in ["0000000000AA", "0000000000BB", "0000000000CC", "someone", "/Applications", "incident"] {
            XCTAssertFalse(json.contains(secret), secret)
        }
        XCTAssertTrue(json.contains("\"model\":\"Mac99,1\""), "the crash's own Mac")
    }

    func testAnExceptionsReportTellsItsReasonAndWhereItWasThrown() throws {
        let i = try XCTUnwrap(IPS.parse(try ips { body in
            body["exception"] = ["type": "EXC_CRASH", "signal": "SIGABRT"]
            body["asi"] = ["CoreFoundation": ["*** Terminating app due to uncaught exception 'NSRangeException', reason: 'index 3'"]]
            body["lastExceptionBacktrace"] = [["imageOffset": 999_000, "symbol": "__exceptionPreprocess", "imageIndex": 1],
                                              ["imageOffset": 4096, "symbol": "AppDelegate.tick()", "imageIndex": 0]]
        }))
        XCTAssertEqual(i.type, "EXC_CRASH")
        XCTAssertEqual(i.message, "*** Terminating app due to uncaught exception 'NSRangeException', reason: 'index 3'")
        XCTAssertEqual(i.frames.map(\.key), ["__exceptionPreprocess", "AppDelegate.tick()"])
    }

    func testOtherReportsAreNotCrashes() throws {
        var d = try ips()
        let s = String(decoding: d, as: UTF8.self).replacingOccurrences(of: "\"bug_type\":\"309\"", with: "\"bug_type\":\"298\"")
        d = Data(s.utf8)
        XCTAssertNil(IPS.parse(d), "a hang")
        XCTAssertNil(IPS.parse(Data("not a report".utf8)))
        XCTAssertEqual(IPS.header(try ips())?.bundleID, "dev.luch.mac")
    }

    // MARK: - sending

    final class Server {
        let lock = NSLock()
        var got: [TestRequest] = []
        var status = 200
        var http: TestHTTPServer!

        init() {
            // weak: a reporter of a test already over may still post here after the test let its Server go.
            http = TestHTTPServer { [weak self] r in
                guard let self else { return TestResponse(status: 503) }
                lock.lock()
                defer { lock.unlock() }
                got.append(r)
                return TestResponse(status: status, body: Data(#"{"id":"x"}"#.utf8))
            }
        }

        var requests: [TestRequest] {
            lock.lock()
            defer { lock.unlock() }
            return got
        }

        /// The events posted, each envelope's one item.
        func events() throws -> [[String: Any]] {
            try requests.map { r in
                let lines = r.body.split(separator: 0x0A, omittingEmptySubsequences: false)
                XCTAssertEqual(lines.count, 4, "header, item header, event, the last newline")
                let item = try JSONSerialization.jsonObject(with: lines[1]) as? [String: Any]
                XCTAssertEqual(item?["type"] as? String, "event")
                XCTAssertEqual(item?["length"] as? Int, lines[2].count)
                return try XCTUnwrap(try JSONSerialization.jsonObject(with: lines[2]) as? [String: Any])
            }
        }
    }

    func reporter(_ server: Server, dir: URL, ips: URL? = nil, on: @escaping () -> Bool = { true },
                  checked: Double? = 0) throws -> AutoReports {
        if let checked {
            var state = RateLimit()
            state.ipsChecked = checked
            state.save(dir.appendingPathComponent("state.json"))
        }
        var c = AutoReports.Config(dsn: try XCTUnwrap(Sentry.DSN("http://pubkey@127.0.0.1:\(server.http.port)/5")),
                                   version: "9.8", build: "76", directory: dir, diagnosticReports: ips,
                                   processName: "LuchApp", bundleID: "dev.luch.mac", enabled: on, environment: env)
        c.timeout = 3
        return AutoReports(c)
    }

    func testAFailureGoesAsOneEnvelopeOnceAnHour() throws {
        let server = Server()
        let r = try reporter(server, dir: try tempDir())
        r.hide(names: ["Living Room"])
        Failures.listen { r.error($0, $1) }
        defer { Failures.listen(nil) }
        logFailure("session", "stopped: Living Room went away")
        logFailure("session", "stopped: Living Room went away")
        r.error("encoder", "encode failed: -12902")
        r.sync {}
        let got = server.requests
        XCTAssertEqual(got.count, 2, "the second of the same is not sent")
        XCTAssertEqual(got[0].method, "POST")
        XCTAssertEqual(got[0].path, "/api/5/envelope/")
        XCTAssertEqual(got[0].headers["x-sentry-auth"], "Sentry sentry_version=7, sentry_key=pubkey, sentry_client=luch-mac/9.8")
        XCTAssertEqual(got[0].headers["content-type"], "application/x-sentry-envelope")
        let header = try JSONSerialization.jsonObject(with: got[0].body.split(separator: 0x0A)[0]) as? [String: Any]
        let events = try server.events()
        XCTAssertEqual(header?["event_id"] as? String, events[0]["event_id"] as? String)
        XCTAssertEqual((header?["event_id"] as? String)?.count, 32)
        XCTAssertEqual(events[0]["message"] as? String, "session: stopped: <name> went away")
        XCTAssertEqual(events[1]["message"] as? String, "encoder: encode failed: -12902")
        XCTAssertEqual(events[0]["release"] as? String, "luch-mac@9.8")
    }

    func testAnExceptionAppKitCaughtGoesAsAnError() throws {
        let server = Server()
        let r = try reporter(server, dir: try tempDir())
        r.exception(NSException(name: .invalidArgumentException, reason: "-[NSNull length]: unrecognized selector",
                                userInfo: nil))
        r.sync {}
        let e = try XCTUnwrap(try server.events().first)
        XCTAssertEqual(e["level"] as? String, "error")
        XCTAssertEqual(e["message"] as? String, "NSInvalidArgumentException: -[NSNull length]: unrecognized selector")
        XCTAssertEqual((e["tags"] as? [String: String])?["kind"], "exception")
        let value = ((e["exception"] as? [String: Any])?["values"] as? [[String: Any]])?.first
        XCTAssertEqual((value?["mechanism"] as? [String: Any])?["handled"] as? Bool, true)
    }

    func testOffSendsNothing() throws {
        let server = Server()
        let r = try reporter(server, dir: try tempDir(), on: { false })
        r.error("session", "start failed: x")
        r.sync {}
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testReportingNeverWaitsForTheNetwork() throws {
        let slow = TestHTTPServer { _ in
            Thread.sleep(forTimeInterval: 2)
            return TestResponse(status: 200)
        }
        let dir = try tempDir()
        var c = AutoReports.Config(dsn: try XCTUnwrap(Sentry.DSN("http://k@127.0.0.1:\(slow.port)/5")), version: "1",
                                   build: "1", directory: dir, diagnosticReports: nil, processName: "LuchApp",
                                   bundleID: nil, enabled: { true }, environment: env)
        c.timeout = 1
        let r = AutoReports(c)
        let t = Date()
        for n in 0..<3 { r.error("encoder", "encode failed: \(n)") }
        // Three requests the server answers in 2 s each: waiting for even one would take 2 s; a loaded machine may be
        // slow to queue them, so the bound is well above that, well below one request.
        XCTAssertLessThan(Date().timeIntervalSince(t), 1.0, "the failing thread goes on at once")
        r.sync {}
    }

    /// A launch after a crash: macOS's report is sent and the app's own record of the same crash with it.
    func testACrashGoesOnceFromMacOSsReportAndItsRecordWithIt() throws {
        let server = Server()
        let dir = try tempDir()
        let diag = try tempDir()
        let pid = deadPID()
        try ips { $0["pid"] = pid }.write(to: diag.appendingPathComponent("LuchApp-2026-01-02-030405.ips"))
        try ips().write(to: diag.appendingPathComponent("xctest-2026-01-02-030405.ips")) // another app's
        try Data("{}".utf8).write(to: diag.appendingPathComponent("LuchApp.cpu_resource.diag"))
        let record = dir.appendingPathComponent("\(pid)-100.crash")
        try (CrashRecord.header(version: "0.9", build: "42", pid: pid, launched: Date()) + "signal 5 SIGTRAP\nend\n")
            .write(to: record, atomically: true, encoding: .utf8)
        let other = dir.appendingPathComponent("999999-100.crash")
        try Data().write(to: other) // a launch that did not crash

        let r = try reporter(server, dir: dir, ips: diag)
        let done = expectation(description: "scanned")
        r.scan { done.fulfill() }
        wait(for: [done], timeout: 10)
        let events = try server.events()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual((events.first?["tags"] as? [String: String])?["source"], "ips")
        XCTAssertEqual(events.first?["release"] as? String, "luch-mac@0.9", "the crashed version's")
        XCTAssertEqual(events.first?["level"] as? String, "fatal")
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path), "the record went with macOS's report")
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path), "an empty record is dropped")
        XCTAssertGreaterThan(RateLimit.load(dir.appendingPathComponent("state.json"))?.ipsChecked ?? 0, 0)

        let again = expectation(description: "scanned again")
        r.scan(final: true) { again.fulfill() }
        wait(for: [again], timeout: 10)
        XCTAssertEqual(server.requests.count, 1, "a report already read is not sent again")
    }

    func testARecordWithoutMacOSsReportWaitsThenGoesAlone() throws {
        let server = Server()
        let dir = try tempDir()
        let pid = deadPID()
        let record = dir.appendingPathComponent("\(pid)-100.crash")
        try (CrashRecord.header(version: "0.9", build: "42", pid: pid, launched: Date())
            + "signal 11 SIGSEGV\naddress 0x8\nframe 0x100001234 0\nimage 0 11111111-2222-3333-4444-555555555555 0x100000000 0x100000 main LuchApp\nend\n")
            .write(to: record, atomically: true, encoding: .utf8)
        let r = try reporter(server, dir: dir, ips: try tempDir())
        let first = expectation(description: "first")
        r.scan { first.fulfill() }
        wait(for: [first], timeout: 10)
        XCTAssertTrue(server.requests.isEmpty, "macOS may still be writing its report")
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))

        server.status = 503
        let down = expectation(description: "server down")
        r.scan(final: true) { down.fulfill() }
        wait(for: [down], timeout: 10)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path), "kept for the next launch")

        server.status = 200
        let r2 = try reporter(server, dir: dir, ips: try tempDir(), checked: nil)
        // A new launch: its rate limit is the file's, so the same crash waits its hour; a later one goes.
        let blocked = expectation(description: "blocked")
        r2.scan(final: true) { blocked.fulfill() }
        wait(for: [blocked], timeout: 10)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path), "a crash already sent this hour is dropped")
    }

    func testARecordSentAloneTellsTheSignalAndItsFrames() throws {
        let server = Server()
        let dir = try tempDir()
        let pid = deadPID()
        try (CrashRecord.header(version: "0.9", build: "42", pid: pid, launched: Date())
            + "signal 11 SIGSEGV\naddress 0x8\nthread main\nframe 0x100001234 0\nimage 0 11111111-2222-3333-4444-555555555555 0x100000000 0x100000 main LuchApp\nend\n")
            .write(to: dir.appendingPathComponent("\(pid)-100.crash"), atomically: true, encoding: .utf8)
        let r = try reporter(server, dir: dir, ips: nil)
        let done = expectation(description: "sent")
        r.scan(final: true) { done.fulfill() }
        wait(for: [done], timeout: 10)
        let e = try XCTUnwrap(try server.events().first)
        XCTAssertEqual((e["tags"] as? [String: String])?["source"], "record")
        let value = try XCTUnwrap(((e["exception"] as? [String: Any])?["values"] as? [[String: Any]])?.first)
        XCTAssertEqual(value["type"] as? String, "SIGSEGV")
        let frames = (value["stacktrace"] as? [String: Any])?["frames"] as? [[String: Any]]
        XCTAssertEqual(frames?.first?["function"] as? String, "LuchApp+0x1234")
        XCTAssertEqual(((e["debug_meta"] as? [String: Any])?["images"] as? [[String: Any]])?.first?["debug_id"] as? String,
                       "11111111-2222-3333-4444-555555555555")
    }

    func testTurnedOffACrashIsForgottenNotSent() throws {
        let server = Server()
        let dir = try tempDir()
        let diag = try tempDir()
        try ips().write(to: diag.appendingPathComponent("LuchApp-2026-01-02-030405.ips"))
        let pid = deadPID()
        let record = dir.appendingPathComponent("\(pid)-100.crash")
        try "luch-crash 1\npid \(pid)\nsignal 6 SIGABRT\nend\n".write(to: record, atomically: true, encoding: .utf8)
        let r = try reporter(server, dir: dir, ips: diag, on: { false })
        let done = expectation(description: "scanned")
        r.scan(final: true) { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
        XCTAssertGreaterThan(RateLimit.load(dir.appendingPathComponent("state.json"))?.ipsChecked ?? 0, 1,
                             "turned on later, it does not send what came before")
    }

    func testTheFirstLaunchSendsNoOlderCrashes() throws {
        let server = Server()
        let dir = try tempDir()
        let diag = try tempDir()
        let file = diag.appendingPathComponent("LuchApp-2026-01-02-030405.ips")
        try ips().write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: file.path)
        let r = try reporter(server, dir: dir, ips: diag, checked: nil)
        let done = expectation(description: "scanned")
        r.scan(final: true) { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertTrue(server.requests.isEmpty)
    }

    /// LUCH-M: a crash of a build run from the checkout (no bundle, so no bundle id; or no version) came in as the
    /// app's. Only a report of this app's bundle, with a version, is the app's.
    func testAReportWithoutTheBundleIdOrAVersionIsNotTheApps() throws {
        let server = Server()
        let dir = try tempDir()
        let diag = try tempDir()
        func header(_ f: (inout [String: Any]) -> Void) throws -> Data {
            let d = try ips()
            let nl = d.firstIndex(of: 0x0A)!
            var head = try XCTUnwrap(try JSONSerialization.jsonObject(with: d[..<nl]) as? [String: Any])
            f(&head)
            return (try JSONSerialization.data(withJSONObject: head)) + d[nl...]
        }
        try header { $0["bundleID"] = nil }.write(to: diag.appendingPathComponent("LuchApp-2026-01-02-030401.ips"))
        try header { $0["bundleID"] = "" }.write(to: diag.appendingPathComponent("LuchApp-2026-01-02-030402.ips"))
        try header { $0["app_version"] = "" }.write(to: diag.appendingPathComponent("LuchApp-2026-01-02-030403.ips"))
        try header { $0["app_version"] = nil }.write(to: diag.appendingPathComponent("LuchApp-2026-01-02-030404.ips"))
        try header { $0["bundleID"] = "dev.someone.else" }
            .write(to: diag.appendingPathComponent("LuchApp-2026-01-02-030405.ips"))
        let r = try reporter(server, dir: dir, ips: diag)
        let done = expectation(description: "scanned")
        r.scan(final: true) { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertTrue(server.requests.isEmpty, "\(server.requests.count) sent")

        // The same report with both is the app's.
        try ips().write(to: diag.appendingPathComponent("LuchApp-2026-01-02-030406.ips"))
        let again = expectation(description: "scanned again")
        r.scan(final: true) { again.fulfill() }
        wait(for: [again], timeout: 10)
        XCTAssertEqual(server.requests.count, 1)
    }

    // MARK: - the handlers, in a process that crashes

    func probe(_ mode: String) throws -> Incident {
        let exe = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("LuchCrashProbe")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: exe.path), "no probe at \(exe.path)")
        let record = try tempDir().appendingPathComponent("probe.crash")
        let p = Process()
        p.executableURL = exe
        p.arguments = [record.path, mode]
        p.standardError = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 70, "\(mode): the catcher wrote and ended it")
        return try XCTUnwrap(CrashRecord.parse(try String(contentsOf: record, encoding: .utf8)), mode)
    }

    func testABadAccessIsCaughtWithItsFrames() throws {
        let i = try probe("segv")
        XCTAssertEqual(i.type, "SIGSEGV")
        XCTAssertEqual(i.signal?.number, 11)
        XCTAssertEqual(i.message, "bad memory access at 0x8")
        XCTAssertEqual(i.version, "9.8")
        XCTAssertEqual(i.thread, "main")
        XCTAssertEqual(i.frames.first?.image, "LuchCrashProbe", "the faulting instruction is the probe's")
        XCTAssertEqual(i.frames.first?.inApp, true)
        XCTAssertGreaterThanOrEqual(i.frames.filter(\.inApp).count, 2, "and its callers")
        let main = try XCTUnwrap(i.images.first(where: \.main))
        XCTAssertEqual(main.name, "LuchCrashProbe")
        XCTAssertEqual(main.uuid.count, 36)
    }

    func testASwiftTrapIsCaught() throws {
        let i = try probe("trap")
        XCTAssertEqual(i.signal?.name, "SIGTRAP")
        XCTAssertTrue(i.frames.contains { $0.image == "libswiftCore.dylib" || $0.inApp })
        let overflow = try probe("overflow")
        XCTAssertEqual(overflow.signal?.name, "SIGTRAP")
        XCTAssertEqual(overflow.frames.first?.inApp, true, "the overflow check is in the probe's own code")
    }

    func testAnAbortIsCaught() throws {
        let i = try probe("abort")
        XCTAssertEqual(i.type, "SIGABRT")
        XCTAssertTrue(i.frames.contains(where: \.inApp))
    }

    func testAnUncaughtExceptionIsCaughtWithWhereItWasThrown() throws {
        let i = try probe("exception")
        XCTAssertEqual(i.type, "NSRangeException")
        XCTAssertEqual(i.mechanism, "nsexception")
        XCTAssertEqual(i.signal?.name, "SIGABRT")
        XCTAssertTrue(i.frames.contains { $0.inApp && ($0.symbol ?? "").contains("crashHere") },
                      i.frames.map(\.key).joined(separator: "\n"))
        let e = i.event(id: "0123456789abcdef0123456789abcdef", environment: env)
        XCTAssertFalse(String(decoding: Sentry.json(e), as: UTF8.self).contains("someone"), "the reason is scrubbed")
    }
}
