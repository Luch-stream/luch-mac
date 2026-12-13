// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LuchCrash
@testable import LuchReport

/// What Send does and says, from luch-parity's spec/report_send.json (Tests/Fixtures/report_send.json, copied
/// unchanged): the DSN a build without one falls back to, the environment its events carry, and the words.
final class ReportSendSpecTests: XCTestCase {
    private func spec() throws -> [String: Any] {
        let data = try Data(contentsOf: fixture("report_send.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func dsn() throws -> [String: Any] {
        try XCTUnwrap(spec()["dsn"] as? [String: Any])
    }

    func testTheFallbackDSNParsesToTheSpecsServer() throws {
        let d = try dsn()
        let fallback = try XCTUnwrap(d["fallback"] as? String)
        let parsed = try XCTUnwrap(Sentry.DSN(fallback))
        XCTAssertEqual(parsed.key, d["key"] as? String)
        let host = try XCTUnwrap(d["host"] as? String), project = try XCTUnwrap(d["project"] as? String)
        XCTAssertEqual(parsed.url.absoluteString, "https://\(host)/api/\(project)/envelope/")
    }

    /// make-app.sh writes the fallback into a build made without REPORT_DSN: the same address as the spec's.
    func testMakeAppFallsBackToTheSpecsDSN() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Tools/make-app.sh")
        let text = try String(contentsOf: script, encoding: .utf8)
        let fallback = try XCTUnwrap(dsn()["fallback"] as? String)
        XCTAssertTrue(text.contains("FALLBACK_DSN=\"\(fallback)\""), "make-app.sh's FALLBACK_DSN is not the spec's")
    }

    func testABuildWithoutItsEnvironmentIsDev() throws {
        let env = try XCTUnwrap(dsn()["environment"] as? [String: String])
        XCTAssertEqual(env["given_at_build"], "production")
        XCTAssertEqual(env["fallback"], "dev")
        XCTAssertEqual(Sentry.deployment(info: ["LuchReportEnvironment": "production"]), "production")
        XCTAssertEqual(Sentry.deployment(info: ["LuchReportEnvironment": "dev"]), "dev")
        XCTAssertEqual(Sentry.deployment(info: [:]), "dev", "swift run, the tests: not a release")
        XCTAssertEqual(Sentry.deployment(info: nil), "dev")
        XCTAssertEqual(Sentry.deployment(info: ["LuchReportEnvironment": " "]), "dev")
    }

    func testAProblemReportsEventCarriesTheEnvironment() {
        let f = ProblemReport.Facts(what: "it froze", texts: [], app: "Luch", version: "0.7.6", os: "macOS 26.1",
                                    model: "Mac99,1", receivers: [], codec: "")
        let e = ReportSender.event(f, id: "0123456789abcdef0123456789abcdef", now: Date(), environment: "production")
        XCTAssertEqual(e["environment"] as? String, "production")
        let d = ReportSender.event(f, id: "0123456789abcdef0123456789abcdef", now: Date())
        XCTAssertEqual(d["environment"] as? String, Sentry.deployment())
    }

    func testTheWordsAreTheSpecs() throws {
        let strings = try XCTUnwrap(spec()["strings"] as? [String: [String: String]])
        func en(_ k: String) throws -> String { try XCTUnwrap(strings[k]?["en"], k) }
        XCTAssertEqual(ReportWords.send, try en("send"))
        XCTAssertEqual(ReportWords.thanks, try en("thanks"))
        XCTAssertEqual(ReportWords.number("LUCH-0123ABCD"),
                       try en("thanks_number").replacingOccurrences(of: "{number}", with: "LUCH-0123ABCD"))
        XCTAssertEqual(ReportWords.thanksLater, try en("thanks_later"))
        XCTAssertEqual(ReportWords.close, try en("close"))
        XCTAssertEqual(ReportWords.cannotSend, try en("cannot_send"))
        XCTAssertEqual(try XCTUnwrap(spec()["buttons"] as? [String]), ["send"])
    }
}
