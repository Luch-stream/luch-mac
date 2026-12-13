// What the developers' GlitchTip (a Sentry-compatible server) is spoken to with: the DSN baked into the build
// (Info.plist LuchReportDSN, LUCH_REPORT_DSN overrides it) and the envelope events go in. Send in "Report a Problem…"
// (LuchReport's ReportSender) and the automatic crash and error reports (AutoReports) both use it.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum Sentry {
    /// Where a DSN says events go.
    public struct DSN: Equatable, Sendable {
        public let key: String
        /// `<scheme>://<host>/<path>/api/<project>/envelope/`.
        public let url: URL

        /// `https://<public_key>@<host>[:port][/path]/<project_id>`.
        public init?(_ dsn: String) {
            guard let c = URLComponents(string: dsn.trimmingCharacters(in: .whitespaces)),
                  c.scheme == "https" || c.scheme == "http", let key = c.user, !key.isEmpty,
                  let host = c.host, !host.isEmpty else { return nil }
            var path = c.path.split(separator: "/").map(String.init)
            guard let project = path.popLast(), !project.isEmpty, project.allSatisfy(\.isASCII),
                  project.allSatisfy(\.isNumber) else { return nil }
            var out = URLComponents()
            out.scheme = c.scheme
            out.host = host
            out.port = c.port
            out.path = "/" + (path + ["api", project, "envelope", ""]).joined(separator: "/")
            guard let url = out.url else { return nil }
            self.key = key
            self.url = url
        }
    }

    /// The DSN to send to: `LUCH_REPORT_DSN` in the environment when set, else the app's Info.plist `LuchReportDSN`;
    /// nil: this build sends nothing anywhere.
    public static func configured(info: [String: Any]? = Bundle.main.infoDictionary,
                                  env: [String: String] = ProcessInfo.processInfo.environment) -> DSN? {
        let d = env["LUCH_REPORT_DSN"] ?? info?["LuchReportDSN"] as? String ?? ""
        return d.trimmingCharacters(in: .whitespaces).isEmpty ? nil : DSN(d)
    }

    /// The events' `environment`: Info.plist `LuchReportEnvironment` (Tools/make-app.sh writes `production` when the
    /// build was given REPORT_DSN, `dev` when it fell back to the built-in address); anything else, as `swift run` and
    /// the tests, is `dev`. GlitchTip tells a release's reports from a developer's by it.
    public static func deployment(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
        let e = (info?["LuchReportEnvironment"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        return e.isEmpty ? "dev" : e
    }

    /// A Sentry envelope: the header line, then each item's header (with its payload's `length`) and payload.
    public static func envelope(header: [String: Any], items: [([String: Any], Data)]) -> Data {
        var out = line(header)
        for (h, payload) in items {
            var h = h
            h["length"] = payload.count
            out += line(h) + payload + Data("\n".utf8)
        }
        return out
    }

    static func line(_ v: [String: Any]) -> Data {
        json(v) + Data("\n".utf8)
    }

    /// Sorted keys, slashes as they are: the same bytes every time.
    public static func json(_ v: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// `2026-01-02T03:04:05Z`.
    public static func utc(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    /// The `X-Sentry-Auth` header: the DSN's key and who sends.
    public static func auth(_ dsn: DSN, client: String) -> String {
        "Sentry sentry_version=7, sentry_key=\(dsn.key), sentry_client=\(client)"
    }

    /// A new event id: 32 hex digits.
    public static func newID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}
