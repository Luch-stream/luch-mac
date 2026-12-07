import Foundation
import LuchLocal
import LuchNet
import Testing
@testable import LuchApp

/// The answers to luchctl and the browser go out through `JSONSerialization`: one that holds a typed JSONValue made
/// it throw an Objective-C exception and took the whole app down (0.6.2: `cast` with a transport to a TV without
/// Luch, "Invalid type in JSON write (__SwiftValue)").
@Suite struct TVAnswerJSONTests {
    @Test func a_tv_without_luchs_answer_is_plain_json() {
        let row = Receiver(id: "row-1", name: "Den TV", model: "", address: "192.0.2.5", interfaceName: "en0",
                           interfaceIndex: 1, port: 47800, service: "luch")
        let answer = Caster().tvCommand(["cmd": "cast", "items": ["/x.jpg"], "options": ["transport": "bogus"]],
                                        row: row, receivers: [row])
        let a = try! #require(answer)
        #expect(JSONSerialization.isValidJSONObject(a))
        #expect(a["error"] as? String != nil, "\(a)")
    }

    /// Whatever a handler answers, the socket writes a line: an answer it cannot write becomes an error, not a crash.
    @Test func an_answer_that_is_not_json_is_told_as_an_error() throws {
        struct Odd {}
        let line = LocalServer.line(for: ["ok": true, "odd": Odd()])
        let back = try JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any]
        #expect(back?["error"] as? String != nil, "\(String(describing: back))")
        #expect(line.last == 0x0a)
        let fine = LocalServer.line(for: ["ok": true])
        #expect((try JSONSerialization.jsonObject(with: fine.dropLast()) as? [String: Any])?["ok"] as? Bool == true)
    }
}
