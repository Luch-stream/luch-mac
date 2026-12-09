// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LuchReport

/// A report's files (PROTOCOL.md 6b): where each goes, its safe name, what each luch-files answer leads to, and the
/// whole send as a GlitchTip and a luch-files on loopback get it: the event first, then the PUTs, with their retries.
final class ReportFilesTests: XCTestCase {
    // MARK: - names and the plan (luch-parity spec/report_files.json's rows)

    func testNamesAreMadeSafe() {
        XCTAssertEqual(ReportFiles.safeName("Снимок экрана 1.png"), "--------------1.png")
        XCTAssertEqual(ReportFiles.safeName(".hidden.png"), "hidden.png")
        XCTAssertEqual(ReportFiles.safeName("a/b:c.png"), "a-b-c.png")
        XCTAssertEqual(ReportFiles.safeName("..."), "file")
        XCTAssertEqual(ReportFiles.safeName(""), "file")
        XCTAssertEqual(ReportFiles.safeName("👍.txt"), "-.txt", "one code point, one dash")
        let long = String(repeating: "x", count: 100) + ".mp4"
        XCTAssertEqual(ReportFiles.safeName(long), String(repeating: "x", count: 76) + ".mp4")
        XCTAssertEqual(ReportFiles.safeName(String(repeating: "a", count: 10) + "." + String(repeating: "b", count: 79)),
                       String(repeating: "b", count: 79), "the leading dot of the kept end goes too")
    }

    private func plan(_ files: [(String, Int)]) -> [[String]] {
        ReportFiles.plan(sizes: files).map { [$0.where.rawValue, $0.name] }
    }

    func testTheInlineBudgetIsTakenInOrder() {
        XCTAssertEqual(plan([("voice.m4a", 204_800)]), [["inline", "voice.m4a"]])
        XCTAssertEqual(plan([("a.txt", 286_720)]), [["inline", "a.txt"]])
        XCTAssertEqual(plan([("a.txt", 286_721)]), [["upload", "a.txt"]])
        XCTAssertEqual(plan([("voice.m4a", 204_800), ("logs.zip", 102_400), ("note.txt", 10_240)]),
                       [["inline", "voice.m4a"], ["upload", "logs.zip"], ["inline", "note.txt"]])
    }

    func testLuchFilesLimitsLeaveFilesOut() {
        XCTAssertEqual(plan([("big.mp4", 209_715_201), ("ok.mp4", 209_715_200)]),
                       [["left_out", "big.mp4"], ["upload", "ok.mp4"]])
        let mb150 = 157_286_400
        XCTAssertEqual(plan([("a.mp4", mb150), ("b.mp4", mb150), ("c.mp4", mb150), ("d.mp4", 104_857_600)]),
                       [["upload", "a.mp4"], ["upload", "b.mp4"], ["left_out", "c.mp4"], ["upload", "d.mp4"]])
        let thirteen = (0..<13).map { ("v\($0).mp4", 1_048_576) }
        XCTAssertEqual(plan(thirteen).map { $0[0] }, Array(repeating: "upload", count: 12) + ["left_out"])
    }

    func testTheSameNameIsNumbered() {
        XCTAssertEqual(plan([("shot.png", 1_048_576), ("shot.png", 1_048_576), ("shot.png", 10)]),
                       [["upload", "shot.png"], ["upload", "shot-2.png"], ["inline", "shot-3.png"]])
        XCTAssertEqual(plan([("README", 1_048_576), ("README", 1_048_576)]).map { $0[1] }, ["README", "README-2"])
    }

    /// A name whose extension leaves no room for -2 (Android crashed on it): another name still, within 80, no dot first.
    func testAnOddExtensionStillGetsANameOfItsOwn() {
        let odd = "a." + String(repeating: "x", count: 78)
        let names = plan([(odd, 10), (odd, 10), (odd, 10)]).map { $0[1] }
        XCTAssertEqual(names[0], odd)
        XCTAssertEqual(Set(names).count, 3, "\(names)")
        for n in names {
            XCTAssertLessThanOrEqual(n.count, 80, n)
            XCTAssertFalse(n.hasPrefix("."), n)
            XCTAssertEqual(ReportFiles.safeName(n), n, "a safe name as it is")
        }
        let dots = "." + String(repeating: "y", count: 79)
        var taken: Set<String> = []
        let first = ReportFiles.unique(ReportFiles.safeName("b" + dots), &taken)
        let second = ReportFiles.unique(first, &taken)
        XCTAssertNotEqual(second, first)
        XCTAssertLessThanOrEqual(second.count, 80)
        XCTAssertFalse(second.hasPrefix("."))
        var t2: Set<String> = ["." + String(repeating: "z", count: 2)]
        XCTAssertFalse(ReportFiles.unique(".zz", &t2).isEmpty)
    }

    // MARK: - answers

    private func steps(_ replies: [(Int, String?, String?, Bool)]) -> (done: Bool, pauses: [Int], stopRest: Bool) {
        var pauses: [Int] = []
        for (retries, r) in replies.enumerated() {
            switch ReportFiles.next(retries: retries, status: r.0, error: r.1, retryAfter: r.2, sameSHA: r.3) {
            case .done: return (true, pauses, false)
            case let .again(s): pauses.append(s)
            case let .failed(stop): return (false, pauses, stop)
            }
        }
        return (false, pauses, false)
    }

    func testRetriesAndTheirPauses() {
        XCTAssertTrue(steps([(201, nil, nil, false)]) == (true, [], false))
        XCTAssertTrue(steps([(0, nil, nil, false), (201, nil, nil, false)]) == (true, [2], false))
        XCTAssertTrue(steps([(400, "incomplete", nil, false), (400, "incomplete", nil, false), (201, nil, nil, false)])
            == (true, [2, 4], false))
        XCTAssertTrue(steps([(429, "rate_limited", "7", false), (201, nil, nil, false)]) == (true, [7], false))
        XCTAssertTrue(steps([(503, "busy", "600", false), (201, nil, nil, false)]) == (true, [60], false))
        XCTAssertTrue(steps(Array(repeating: (503, "busy", nil, false), count: 5)) == (false, [2, 4, 8, 16], false))
        XCTAssertTrue(steps([(403, "event_unknown", nil, false), (403, "event_unknown", nil, false), (201, nil, nil, false)])
            == (true, [5, 10], false))
        XCTAssertTrue(steps(Array(repeating: (403, "event_unknown", nil, false), count: 5)) == (false, [5, 10, 20, 40], true))
    }

    func testAnswersThatEndAFile() {
        XCTAssertTrue(steps([(409, "exists", nil, true)]) == (true, [], false))
        XCTAssertTrue(steps([(409, "exists", nil, false)]) == (false, [], false))
        XCTAssertTrue(steps([(403, "event_expired", nil, false)]) == (false, [], true))
        XCTAssertTrue(steps([(415, "type_not_allowed", nil, false)]) == (false, [], false))
        XCTAssertTrue(steps([(413, "file_too_large", nil, false)]) == (false, [], false))
        XCTAssertTrue(steps([(413, "too_many_files", nil, false)]) == (false, [], true))
        XCTAssertTrue(steps([(413, "event_too_large", nil, false)]) == (false, [], true))
        XCTAssertTrue(steps([(507, "storage_full", nil, false)]) == (false, [], true))
        XCTAssertTrue(steps([(400, "bad_name", nil, false)]) == (false, [], false))
    }

    func testLuchFilesIsNextToTheDSNsHost() throws {
        let a = try XCTUnwrap(ReportSender.DSN("https://k@glitch.example.org/glitchtip/3"))
        XCTAssertEqual(ReportFiles.base(a).absoluteString, "https://glitch.example.org/luch-files/")
        let b = try XCTUnwrap(ReportSender.DSN("http://k@127.0.0.1:8000/3"))
        XCTAssertEqual(ReportFiles.base(b).absoluteString, "http://127.0.0.1:8000/luch-files/")
    }

    // MARK: - the send, against GlitchTip and luch-files on loopback

    private func facts() -> ProblemReport.Facts {
        ProblemReport.Facts(what: "HEVC stutters", texts: [("about.txt", "Luch problem report\n")],
                            app: "Luch for macOS 0.1 (1)", version: "0.1", os: "macOS 99.0", model: "Mac0,0",
                            receivers: ["Acme Box"], codec: "HEVC")
    }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let dir = try tempDir()
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    /// A report whose zip is small (inline) and whose attached files are given.
    private func report(attached: [URL], reportID: String = "0123456789abcdef0123456789abcdef") throws
        -> ProblemReport.Result {
        var r = ProblemReport.Result(file: try file("Luch-report-2026-01-02-0304.zip", Data("PK\u{3}\u{4} zip".utf8)),
                                     description: "", issueURL: "", notes: [], facts: facts())
        r.reportID = reportID
        r.attachments = attached
        return r
    }

    /// A GlitchTip (POST) and a luch-files (PUT) on one port: the envelope is taken, each PUT answered from `puts`.
    private final class Fake: @unchecked Sendable {
        let lock = NSLock()
        var got: [TestRequest] = []
        var puts: [TestResponse]
        /// luch-files' pre-check answers (OPTIONS ...?size=N); none left: 204.
        var options: [TestResponse] = []
        var event = TestResponse(status: 200, body: Data(#"{"id":"x"}"#.utf8))
        /// Runs as a PUT comes in, before it is answered.
        var onPut: (() -> Void)?
        lazy var server = TestHTTPServer { [weak self] r in
            // A PUT held past its test's end finds no fake.
            guard let self else { return TestResponse(status: 500) }
            if r.method == "PUT" { onPut?() }
            lock.lock()
            defer { lock.unlock() }
            got.append(r)
            if r.method == "POST" { return event }
            if r.method == "OPTIONS" {
                return options.isEmpty ? TestResponse(status: 204) : options.removeFirst()
            }
            return puts.isEmpty ? TestResponse(status: 201, body: Data("{}".utf8)) : puts.removeFirst()
        }

        init(_ puts: [TestResponse]) { self.puts = puts }

        var requests: [TestRequest] {
            lock.lock()
            defer { lock.unlock() }
            return got
        }
    }

    private func refusal(_ status: Int, _ error: String, _ extra: [String: Any] = [:],
                         headers: [(String, String)] = []) -> TestResponse {
        var body = extra
        body["error"] = error
        return TestResponse(status: status, headers: headers, body: try! JSONSerialization.data(withJSONObject: body))
    }

    /// Runs the send with pauses taken at once and noted.
    private func send(_ r: ProblemReport.Result, _ fake: Fake) throws
        -> (Result<ReportSender.Sent, ReportError>, [Double], [Double]) {
        let dsn = try XCTUnwrap(ReportSender.DSN("http://pubkey@127.0.0.1:\(fake.server.port)/3"))
        let lock = NSLock()
        var pauses: [Double] = []
        var steps: [Double] = []
        let upload = ReportSender.Upload(r, to: dsn) { s, then in
            lock.lock()
            pauses.append(s)
            lock.unlock()
            then()
        }
        let done = expectation(description: "sent")
        var out: Result<ReportSender.Sent, ReportError>?
        upload.start(progress: { p in lock.lock(); steps.append(p); lock.unlock() }) { result in
            out = result
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        return (try XCTUnwrap(out), pauses, steps)
    }

    private func event(_ req: TestRequest) throws -> [String: Any] {
        let lines = req.body.split(separator: 0x0A, omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 4, "header, item header, event, the last newline")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[2])) as? [String: Any])
    }

    func testTheEventGoesFirstWithSmallFilesInItThenTheOthersArePut() throws {
        let note = try file("note.txt", Data("a note".utf8))
        let video = Data((0..<300_000).map { UInt8($0 % 251) })
        let phone = try file("phone video.mp4", video)
        let fake = Fake([])
        let (result, pauses, steps) = try send(try report(attached: [note, phone]), fake)
        let sent = try result.get()
        XCTAssertEqual(pauses, [])
        XCTAssertEqual(sent.notSent, [])
        XCTAssertEqual(sent.number, "LUCH-01234567", "the report's number, not the event's")
        XCTAssertEqual(steps.last, 1)

        let reqs = fake.requests
        XCTAssertEqual(reqs.map(\.method), ["POST", "PUT"])
        let e = try event(reqs[0])
        let eventID = try XCTUnwrap(e["event_id"] as? String)
        XCTAssertNotEqual(eventID, "0123456789abcdef0123456789abcdef", "each send its own event id")
        XCTAssertEqual(sent.eventID, eventID)
        let tags = e["tags"] as? [String: String] ?? [:]
        XCTAssertEqual(tags["report"], "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(tags["uploads"], "1")
        let extra = e["extra"] as? [String: Any] ?? [:]
        XCTAssertEqual(extra["file:note.txt"] as? String, Data("a note".utf8).base64EncodedString())
        XCTAssertEqual(extra["file:Luch-report-2026-01-02-0304.zip"] as? String,
                       Data("PK\u{3}\u{4} zip".utf8).base64EncodedString(), "the logs' zip first, inline")
        let listed = (extra["attachments"] as? [[String: Any]] ?? []).map { $0["name"] as? String ?? "" }
        XCTAssertEqual(listed, ["Luch-report-2026-01-02-0304.zip", "note.txt"])
        let att = (extra["attachments"] as? [[String: Any]])?.last ?? [:]
        XCTAssertEqual(att["key"] as? String, "file:note.txt")
        XCTAssertEqual(att["bytes"] as? Int, 6)
        XCTAssertEqual(att["mime"] as? String, "text/plain")
        let uploads = extra["uploads"] as? [[String: Any]] ?? []
        XCTAssertEqual(uploads.count, 1)
        let url = "http://127.0.0.1:\(fake.server.port)/luch-files/\(eventID)/phone-video.mp4"
        XCTAssertEqual(uploads.first?["name"] as? String, "phone-video.mp4")
        XCTAssertEqual(uploads.first?["url"] as? String, url)
        XCTAssertEqual(uploads.first?["bytes"] as? Int, video.count)
        XCTAssertEqual(uploads.first?["mime"] as? String, "video/mp4")
        XCTAssertNil(extra["file:phone-video.mp4"])

        XCTAssertEqual(reqs[1].path, "/luch-files/\(eventID)/phone-video.mp4")
        XCTAssertEqual(reqs[1].headers["content-length"], "\(video.count)")
        XCTAssertEqual(reqs[1].body, video)
    }

    private func big(_ name: String) throws -> URL {
        try file(name, Data(repeating: 7, count: 300_000))
    }

    func testANetworkErrorIncompleteAndRateLimitsAreRetried() throws {
        let fake = Fake([TestResponse(status: -1), refusal(400, "incomplete"),
                         refusal(429, "rate_limited", headers: [("Retry-After", "7")]),
                         refusal(503, "busy", headers: [("Retry-After", "600")]),
                         TestResponse(status: 201, body: Data("{}".utf8))])
        let (result, pauses, _) = try send(try report(attached: [try big("a.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent, [])
        XCTAssertEqual(pauses, [2, 4, 7, 60])
        XCTAssertEqual(fake.requests.map(\.method), ["POST", "PUT", "PUT", "PUT", "PUT", "PUT"])
    }

    func testAnEventNotYetInLuchFilesIsWaitedFor() throws {
        let fake = Fake([refusal(403, "event_unknown"), TestResponse(status: 201, body: Data("{}".utf8))])
        let (result, pauses, _) = try send(try report(attached: [try big("a.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent, [])
        XCTAssertEqual(pauses, [5])
    }

    func testAFileAlreadyThereWithItsOwnHashIsDone() throws {
        let a = try big("a.mp4")
        let sha = ReportFiles.sha256(of: a)
        XCTAssertEqual(sha?.count, 64)
        let fake = Fake([refusal(409, "exists", ["sha256": sha ?? ""]), refusal(409, "exists", ["sha256": "00"])])
        let (result, _, _) = try send(try report(attached: [a, try big("b.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent.map { $0.components(separatedBy: ":").first ?? "" }, ["b.mp4"])
    }

    func testTooLargeOrRefusedTypeLeavesOnlyThatFileOut() throws {
        let fake = Fake([refusal(413, "file_too_large"), refusal(415, "type_not_allowed"),
                         TestResponse(status: 201, body: Data("{}".utf8))])
        let (result, pauses, _) = try send(try report(attached: [try big("a.mp4"), try big("b.bin"), try big("c.mp4")]),
                                           fake)
        let sent = try result.get()
        XCTAssertEqual(pauses, [])
        XCTAssertEqual(sent.notSent.map { $0.components(separatedBy: ":").first ?? "" }, ["a.mp4", "b.bin"])
        XCTAssertEqual(fake.requests.filter { $0.method == "PUT" }.map(\.path).map { ($0 as NSString).lastPathComponent },
                       ["a.mp4", "b.bin", "c.mp4"])
    }

    func testAFullServiceLeavesTheRestOut() throws {
        let fake = Fake([refusal(507, "storage_full")])
        let (result, _, _) = try send(try report(attached: [try big("a.mp4"), try big("b.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent.map { $0.components(separatedBy: ":").first ?? "" }, ["a.mp4", "b.mp4"])
        XCTAssertEqual(fake.requests.filter { $0.method == "PUT" }.count, 1, "nothing after storage_full")
    }

    func testFilesBeyondTheLimitsAreSaidAndNeverPut() throws {
        // A sparse file over 200 MiB: its size counts, its bytes are never read.
        let huge = try tempDir().appendingPathComponent("huge.mp4")
        FileManager.default.createFile(atPath: huge.path, contents: nil)
        let h = try FileHandle(forWritingTo: huge)
        try h.truncate(atOffset: 209_715_201)
        try h.close()
        let fake = Fake([])
        let (result, _, _) = try send(try report(attached: [huge]), fake)
        XCTAssertEqual(try result.get().notSent.map { $0.components(separatedBy: ":").first ?? "" }, ["huge.mp4"])
        XCTAssertEqual(fake.requests.map(\.method), ["POST"])
        let e = try event(fake.requests[0])
        XCTAssertNil((e["tags"] as? [String: String])?["uploads"], "no uploads: no tag")
    }

    /// Stop while a file goes: the PUT under way ends, the send ends at once, the event still counts.
    func testStopEndsAnUploadUnderWay() throws {
        let hold = DispatchSemaphore(value: 0)
        let fake = Fake([])
        let inPut = DispatchSemaphore(value: 0)
        fake.onPut = {
            inPut.signal()
            _ = hold.wait(timeout: .now() + 20)
        }
        defer { hold.signal() }
        let dsn = try XCTUnwrap(ReportSender.DSN("http://k@127.0.0.1:\(fake.server.port)/3"))
        let upload = ReportSender.Upload(try report(attached: [try big("a.mp4"), try big("b.mp4")]), to: dsn)
        let done = expectation(description: "ended")
        var out: Result<ReportSender.Sent, ReportError>?
        upload.start(progress: { _ in }) { r in
            out = r
            done.fulfill()
        }
        XCTAssertEqual(inPut.wait(timeout: .now() + 10), .success)
        let stopped = Date()
        upload.cancel()
        wait(for: [done], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(stopped), 3)
        XCTAssertEqual(try XCTUnwrap(out).get().notSent, ["a.mp4: stopped", "b.mp4: stopped"])
    }

    /// Stop during a retry's pause: the pause ends there, nothing more is sent.
    func testStopEndsARetrysPause() throws {
        let fake = Fake([refusal(503, "busy", headers: [("Retry-After", "60")])])
        let dsn = try XCTUnwrap(ReportSender.DSN("http://k@127.0.0.1:\(fake.server.port)/3"))
        let paused = DispatchSemaphore(value: 0)
        // The pause never ends by itself: only Stop ends it.
        let upload = ReportSender.Upload(try report(attached: [try big("a.mp4")]), to: dsn) { _, _ in paused.signal() }
        let done = expectation(description: "ended")
        var out: Result<ReportSender.Sent, ReportError>?
        upload.start(progress: { _ in }) { r in
            out = r
            done.fulfill()
        }
        XCTAssertEqual(paused.wait(timeout: .now() + 10), .success)
        upload.cancel()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try XCTUnwrap(out).get().notSent, ["a.mp4: stopped"])
        XCTAssertEqual(fake.requests.filter { $0.method == "PUT" }.count, 1)
    }

    // MARK: - luch-files' pre-check (OPTIONS ...?size=N) before a file over 1 MiB

    private func huge(_ name: String) throws -> URL {
        try file(name, Data(repeating: 9, count: ReportFiles.checkOver + 1))
    }

    func testABigFileIsAskedAboutFirstAndItsRefusalIsItsAnswer() throws {
        let fake = Fake([])
        fake.options = [refusal(403, "event_unknown"), TestResponse(status: 204)]
        let (result, pauses, _) = try send(try report(attached: [try huge("a.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent, [])
        XCTAssertEqual(pauses, [5])
        let reqs = fake.requests
        XCTAssertEqual(reqs.map(\.method), ["POST", "OPTIONS", "OPTIONS", "PUT"])
        guard reqs.count == 4 else { return }
        XCTAssertTrue(reqs[1].path.hasSuffix("/a.mp4?size=\(ReportFiles.checkOver + 1)"), reqs[1].path)
        XCTAssertEqual(reqs[1].body, Data(), "no body")
        XCTAssertEqual(reqs[3].body.count, ReportFiles.checkOver + 1)
    }

    func testABigFileAlreadyThereIsNotSentAgain() throws {
        let a = try huge("a.mp4")
        let fake = Fake([])
        fake.options = [refusal(409, "exists", ["sha256": ReportFiles.sha256(of: a) ?? ""])]
        let (result, _, _) = try send(try report(attached: [a]), fake)
        XCTAssertEqual(try result.get().notSent, [])
        XCTAssertEqual(fake.requests.map(\.method), ["POST", "OPTIONS"])
    }

    func testAnOlderServiceWithoutThePreCheckGetsThePut() throws {
        let fake = Fake([])
        fake.options = [TestResponse(status: 405)]
        let (result, _, _) = try send(try report(attached: [try huge("a.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent, [])
        XCTAssertEqual(fake.requests.map(\.method), ["POST", "OPTIONS", "PUT"])
    }

    func testAProxysTwoHundredToThePreCheckIsNoDoneFile() throws {
        let fake = Fake([])
        fake.options = [TestResponse(status: 200, body: Data("{}".utf8))]
        let (result, _, _) = try send(try report(attached: [try huge("a.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent, [])
        XCTAssertEqual(fake.requests.map(\.method), ["POST", "OPTIONS", "PUT"])
    }

    func testAServiceWithoutThePreCheckIsNotAskedAgainInThisReport() throws {
        let fake = Fake([])
        fake.options = [TestResponse(status: 501)]
        let (result, _, _) = try send(try report(attached: [try huge("a.mp4"), try huge("b.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent, [])
        XCTAssertEqual(fake.requests.map(\.method), ["POST", "OPTIONS", "PUT", "PUT"])
    }

    func testAPutsBusyGoesStraightToThePutAgain() throws {
        let fake = Fake([refusal(503, "busy", headers: [("Retry-After", "1")]), TestResponse(status: 201)])
        let (result, pauses, _) = try send(try report(attached: [try huge("a.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent, [])
        XCTAssertEqual(pauses, [1])
        XCTAssertEqual(fake.requests.map(\.method), ["POST", "OPTIONS", "PUT", "PUT"])
    }

    func testAPutCutShortAsksAgain() throws {
        let fake = Fake([refusal(400, "incomplete"), TestResponse(status: 201)])
        let (result, pauses, _) = try send(try report(attached: [try huge("a.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent, [])
        XCTAssertEqual(pauses, [2])
        XCTAssertEqual(fake.requests.map(\.method), ["POST", "OPTIONS", "PUT", "OPTIONS", "PUT"])
    }

    func testASmallFileIsNeverAskedEvenOnARetry() throws {
        let fake = Fake([refusal(400, "incomplete"), refusal(503, "busy"), TestResponse(status: 201)])
        let (result, _, _) = try send(try report(attached: [try big("a.mp4")]), fake)
        XCTAssertEqual(try result.get().notSent, [])
        XCTAssertEqual(fake.requests.map(\.method), ["POST", "PUT", "PUT", "PUT"])
    }

    func testASmallUploadIsNotAskedAbout() throws {
        let fake = Fake([])
        _ = try send(try report(attached: [try big("a.mp4")]), fake)
        XCTAssertEqual(fake.requests.map(\.method), ["POST", "PUT"])
    }

    func testARefusedEventPutsNothing() throws {
        let fake = Fake([])
        fake.event = TestResponse(status: 429, headers: [("Retry-After", "30")], body: Data("{}".utf8))
        let (result, _, _) = try send(try report(attached: [try big("a.mp4")]), fake)
        guard case let .failure(e) = result else { return XCTFail("a refused event is not sent") }
        XCTAssertEqual(e.localizedDescription, "the developers' server takes no more reports now, try again in 30 s")
        XCTAssertEqual(fake.requests.map(\.method), ["POST"])
    }
}
