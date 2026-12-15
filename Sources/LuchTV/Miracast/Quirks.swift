// What real sinks need beyond the spec, in one table. Each rule says which sinks it is for (by what they say of
// themselves: their RTSP User-Agent, their name, their M3 answer), what it changes, and where it was learned
// (luch-linux docs/miracast.md lists the sources). The same table as luchd/src/tv/wfd/quirks.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum WFDQuirks {
    /// What a sink said of itself before the choice of the session's format.
    public struct Sink {
        /// The User-Agent (or Server) header of its RTSP messages.
        public var agent = ""
        /// The name it was found by (mDNS instance).
        public var name = ""
        /// Its M3 answer.
        public var caps = WFD.Params()

        public init(agent: String = "", name: String = "", caps: WFD.Params = WFD.Params()) {
            self.agent = agent
            self.name = name
            self.caps = caps
        }

        func says(_ needle: String) -> Bool {
            agent.lowercased().contains(needle.lowercased()) || name.lowercased().contains(needle.lowercased())
        }
    }

    /// How a session with a sink goes.
    public struct Quirks: Equatable, Sendable {
        /// M16 keep-alives every 20 s; a sink that answers one with an error gets no more.
        public var keepalive = true
        /// `wfd_sec_low_latency_mode: on` after PLAY, once the sink has sent a `wfd_sec_*` parameter itself.
        public var secLowLatency = false
        /// The low latency mode asked for at once, without waiting for a `wfd_sec_*` of the sink's own: a Samsung
        /// (its agent says SEC-) that sends none still takes it (a UE50TU7002: 1 s -> 250 ms).
        public var secUnasked = false
        /// Ask a Samsung in Multi View for the full screen (`wfd_sec_view_mode: full`).
        public var secFullView = false
        /// `microsoft_latency_management_capability: low` in M4.
        public var msLowLatency = false
        /// H.264 Constrained Baseline even where the sink names High too.
        public var baselineOnly = false
        /// How far PTS run ahead of the PCR (ms).
        public var leadMs = 100
        /// The least TS rate, padded with null packets (kbit/s).
        public var floorKbps = 4_000
    }

    /// One line of the table: which sinks, and what changes.
    struct Rule: Sendable {
        let name: String
        let when: @Sendable (Sink) -> Bool
        let then: @Sendable (inout Quirks) -> Void
    }

    /// The table. Later rules win where two touch the same knob.
    static let rules: [Rule] = [
        // Samsung TVs (Tizen) list `wfd_sec_*` parameters and react to them: low latency mode shrinks their sound
        // buffer (sway-miracast); in Multi View they show us in a corner until asked for the full screen. The low
        // latency mode only goes out after the TV sent one of its own: an unknown parameter makes other sinks refuse
        // a whole request.
        Rule(name: "samsung-sec",
             when: { $0.says("SEC-") || $0.says("samsung") || $0.caps.names.contains { $0.hasPrefix("wfd_sec_") } },
             then: { $0.secLowLatency = true; $0.secFullView = true }),
        // A Samsung by its RTSP agent is asked for low latency at once: some send no `wfd_sec_*` of their own, and
        // without the mode they keep a second of buffer.
        Rule(name: "samsung-agent", when: { $0.agent.contains("SEC-") }, then: { $0.secUnasked = true }),
        // Constrained Baseline is the only H.264 profile Samsung's TVs take (sway-miracast's history).
        Rule(name: "samsung-cbp", when: { $0.says("SEC-") || $0.says("samsung") }, then: { $0.baselineOnly = true }),
        // Sinks with Microsoft's extensions take a lower latency when asked (MS-WFDPE 2.4).
        Rule(name: "microsoft-latency", when: { $0.caps.has("microsoft_latency_management_capability") },
             then: { $0.msLowLatency = true }),
        // The Microsoft Wireless Display Adapter ends the session on an M16 GET_PARAMETER (fluxcast); it watches the
        // TCP connection instead.
        Rule(name: "microsoft-adapter", when: { $0.says("microsoft") },
             then: { $0.keepalive = false; $0.msLowLatency = true }),
    ]

    /// The quirks of a sink, and the names of the rules that made them. `LUCH_WFD_LEAD_MS` and `LUCH_WFD_FLOOR_KBPS`
    /// set those two knobs for a measurement in the latency lab.
    public static func of(_ s: Sink, env: [String: String] = ProcessInfo.processInfo.environment)
        -> (Quirks, [String]) {
        var q = Quirks()
        var used: [String] = []
        for r in rules where r.when(s) {
            r.then(&q)
            used.append(r.name)
        }
        if let ms = env["LUCH_WFD_LEAD_MS"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), ms >= 0 {
            q.leadMs = min(ms, 1000)
        }
        if let k = env["LUCH_WFD_FLOOR_KBPS"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), k >= 0 {
            q.floorKbps = min(k, 50_000)
        }
        return (q, used)
    }
}
