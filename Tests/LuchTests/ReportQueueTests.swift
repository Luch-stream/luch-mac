// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LuchReport

/// Reports kept to go later (ReportQueue): kept whole, delivered by a later flush, tried again after a growing
/// pause, given up on a refusal or after a week, at most ten. The sends are fakes: nothing leaves this Mac.
final class ReportQueueTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() {
        dirs.forEach { try? FileManager.default.removeItem(at: $0) }
        super.tearDown()
    }

    private func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("luch-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        return d
    }

    private func made(attach: [URL] = []) throws -> ProblemReport.Result {
        let zip = try temp().appendingPathComponent("Luch-report-2026-01-02-0304.zip")
        try Data("PK\u{3}\u{4} logs".utf8).write(to: zip)
        let facts = ProblemReport.Facts(what: "HEVC stutters", texts: [("about.txt", "Luch 0.7.6"), ("luch-mac.log", "x")],
                                        app: "Luch for macOS 0.7.6", version: "0.7.6", os: "macOS 99.0", model: "Mac0,0",
                                        receivers: ["Acme Box"], codec: "HEVC")
        var r = ProblemReport.Result(file: zip, description: "", issueURL: "", notes: [], facts: facts)
        r.attachments = attach
        return r
    }

    private func sent(_ r: ProblemReport.Result) -> ReportSender.Sent {
        ReportSender.Sent(number: ReportSender.number(r.reportID), eventID: "e", reportID: r.reportID, notSent: [])
    }

    func testAKeptReportGoesWholeWithItsFilesOnALaterFlush() throws {
        let q = try temp()
        let shot = try temp().appendingPathComponent("screen.png")
        try Data("png".utf8).write(to: shot)
        let r = try made(attach: [shot])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try ReportQueue.keep(r, in: q, now: now)
        try FileManager.default.removeItem(at: r.file)   // the outbox's copy goes once kept
        try FileManager.default.removeItem(at: shot)     // and the person's own file may go too
        XCTAssertEqual(ReportQueue.waiting(q), 1)

        var tried = 0
        XCTAssertTrue(ReportQueue.flush(q, now: now.addingTimeInterval(30)) { _ in tried += 1; return .success(sent(r)) }
            .isEmpty, "not before its pause")
        XCTAssertEqual(tried, 0)

        var got: ProblemReport.Result?
        var zip = Data(), png = Data()
        let out = ReportQueue.flush(q, now: now.addingTimeInterval(61)) { k in
            got = k
            zip = (try? Data(contentsOf: k.file)) ?? Data()
            png = k.attachments.first.flatMap { try? Data(contentsOf: $0) } ?? Data()
            return .success(sent(k))
        }
        let k = try XCTUnwrap(got)
        XCTAssertEqual(k.reportID, r.reportID, "the same report, under the same number")
        XCTAssertEqual(k.facts.what, "HEVC stutters")
        XCTAssertEqual(k.facts.texts.map(\.0), ["about.txt", "luch-mac.log"])
        XCTAssertEqual(k.facts.receivers, ["Acme Box"])
        XCTAssertEqual(zip, Data("PK\u{3}\u{4} logs".utf8))
        XCTAssertEqual(k.file.lastPathComponent, r.file.lastPathComponent)
        XCTAssertEqual(k.attachments.map(\.lastPathComponent), ["screen.png"])
        XCTAssertEqual(png, Data("png".utf8))
        guard case let .delivered(s)? = out.first else { return XCTFail("delivered") }
        XCTAssertEqual(s.number, ReportSender.number(r.reportID))
        XCTAssertEqual(ReportQueue.waiting(q), 0, "gone once delivered")
    }

    func testNoNetworkWaitsLongerEachTimeUpToSixHours() throws {
        XCTAssertEqual((0...10).map { ReportQueue.pause(after: $0) },
                       [60, 120, 240, 480, 960, 1920, 3840, 7680, 15360, 21600, 21600])
        let q = try temp()
        let r = try made()
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        try ReportQueue.keep(r, in: q, now: t)
        var tries = 0
        let offline: (ProblemReport.Result) -> Result<ReportSender.Sent, ReportError> = { _ in
            tries += 1
            return .failure(ReportError("cannot reach the developers' server", later: true))
        }
        t += 60
        XCTAssertTrue(ReportQueue.flush(q, now: t, send: offline).isEmpty)
        XCTAssertEqual(tries, 1)
        XCTAssertTrue(ReportQueue.flush(q, now: t + 119, send: offline).isEmpty)
        XCTAssertEqual(tries, 1, "the next try waits 120 s")
        _ = ReportQueue.flush(q, now: t + 120, send: offline)
        XCTAssertEqual(tries, 2)
        XCTAssertEqual(ReportQueue.waiting(q), 1, "still kept")
    }

    func testARefusalOrAWeekGivesItUp() throws {
        let q = try temp()
        let r = try made()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        try ReportQueue.keep(r, in: q, now: t)
        let out = ReportQueue.flush(q, now: t + 60) { _ in .failure(ReportError("the server answered HTTP 400")) }
        guard case let .gaveUp(number, why)? = out.first else { return XCTFail("given up") }
        XCTAssertEqual(number, ReportSender.number(r.reportID))
        XCTAssertEqual(why, "the server answered HTTP 400")
        XCTAssertEqual(ReportQueue.waiting(q), 0)

        try ReportQueue.keep(r, in: q, now: t)
        var tried = false
        let late = ReportQueue.flush(q, now: t + ReportQueue.giveUp + 1) { _ in tried = true; return .success(sent(r)) }
        XCTAssertFalse(tried, "not sent after a week")
        guard case .gaveUp? = late.first else { return XCTFail("given up after a week") }
        XCTAssertEqual(ReportQueue.waiting(q), 0)
    }

    func testAtMostTenWaitTheOldestGoingFirst() throws {
        let q = try temp()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        var ids: [String] = []
        for i in 0..<12 {
            let r = try made()
            ids.append(r.reportID)
            try ReportQueue.keep(r, in: q, now: t + Double(i))
        }
        XCTAssertEqual(ReportQueue.waiting(q), ReportQueue.max)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: q.path))
        XCTAssertEqual(left, Set(ids.suffix(10)), "the two oldest went")
    }

    func testAFileBeyondTheCapIsNotKeptAndIsSaid() throws {
        let q = try temp()
        let big = try temp().appendingPathComponent("recording.mov")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let h = try FileHandle(forWritingTo: big)
        try h.truncate(atOffset: UInt64(ReportQueue.maxBytes + 1))
        try h.close()
        let r = try made(attach: [big])
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        try ReportQueue.keep(r, in: q, now: t)
        let out = ReportQueue.flush(q, now: t + 60) { k in
            XCTAssertTrue(k.attachments.isEmpty)
            return .success(sent(k))
        }
        guard case let .delivered(s)? = out.first else { return XCTFail("delivered") }
        XCTAssertEqual(s.notSent, ["recording.mov: too big to keep for later"])
    }
}
