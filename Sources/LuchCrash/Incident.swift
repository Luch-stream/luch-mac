// One thing that went wrong, as an automatic report tells it: a crash (from macOS's own .ips report or from the
// record CrashCatcher left), an exception the app survived, or a failure that ended a session or a feature. It
// becomes one Sentry event: no logs, no names, no addresses; the frames, the images they are in and where it ran.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public struct Frame: Equatable {
    /// The image's file name ("LuchApp", "libsystem_kernel.dylib"); empty when not known.
    public var image: String
    /// The instruction's address in the process; 0 when not known.
    public var address: UInt64
    /// From the image's start, when the image is known.
    public var offset: UInt64?
    public var symbol: String?
    /// The source file's name (never its folder) and line, when the report has them.
    public var file: String?
    public var line: Int?
    /// In the app's own code.
    public var inApp: Bool

    public init(image: String, address: UInt64, offset: UInt64? = nil, symbol: String? = nil, file: String? = nil,
                line: Int? = nil, inApp: Bool = false) {
        self.image = image
        self.address = address
        self.offset = offset
        self.symbol = symbol
        self.file = file.map { ($0 as NSString).lastPathComponent }
        self.line = line
        self.inApp = inApp
    }

    /// How the frame is told apart: its function, else where in its image.
    public var key: String {
        if let symbol, !symbol.isEmpty { return symbol }
        if let offset { return "\(image.isEmpty ? "?" : image)+0x\(String(offset, radix: 16))" }
        return "0x" + String(address, radix: 16)
    }
}

public struct Image: Equatable {
    public var name: String
    /// Upper case with dashes, as macOS writes it.
    public var uuid: String
    public var base: UInt64
    public var size: UInt64
    public var main: Bool

    public init(name: String, uuid: String, base: UInt64, size: UInt64, main: Bool) {
        self.name = (name as NSString).lastPathComponent
        self.uuid = uuid.uppercased()
        self.base = base
        self.size = size
        self.main = main
    }
}

/// Where the report is made: what the event's tags and contexts tell, never who.
public struct Environment: Equatable {
    public var os: String
    public var osVersion: String
    public var osBuild: String
    public var arch: String
    public var model: String

    public init(os: String, osVersion: String, osBuild: String, arch: String, model: String) {
        self.os = os
        self.osVersion = osVersion
        self.osBuild = osBuild
        self.arch = arch
        self.model = model
    }

    /// This process's.
    public static var current: Environment {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
        #if os(macOS)
        let os = "macOS"
        let model = sysctl("hw.model")
        #else
        let os = "iOS"
        let model = sysctl("hw.machine")
        #endif
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        return Environment(os: os, osVersion: version, osBuild: sysctl("kern.osversion"), arch: arch, model: model)
    }

    static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf)
    }
}

public struct Incident {
    public enum Kind: String {
        /// The app died.
        case crash
        /// An Objective-C exception AppKit caught and the app went on after.
        case exception
        /// A failure that ended a session or a feature (Failures in LuchProto).
        case error
    }

    public var kind: Kind
    /// Where: "app" for a crash, else the failure's component ("session", "encoder", "receive").
    public var component: String
    /// What: "EXC_BAD_ACCESS", "NSRangeException", or the component for a failure.
    public var type: String
    public var message: String
    /// The crashing thread's (or the exception's) frames, the innermost first.
    public var frames: [Frame] = []
    public var images: [Image] = []
    /// "signal", "mach", "nsexception" or "log": how it was caught.
    public var mechanism: String
    public var signal: (number: Int, name: String)?
    /// "main", or the queue it ran on.
    public var thread: String?
    public var time: Date
    /// The app's version and build that failed (a crash's, which may be older than the one reporting it).
    public var version: String
    public var build: String
    /// The process that crashed, to match macOS's report to the app's own record of the same crash.
    public var pid: Int32?
    /// Where the crash was read from: "ips" (macOS's report) or "record" (the app's own); nil for the others.
    public var source: String?
    /// The crash's own system, when it is not this one's (macOS updated since).
    public var environment: Environment?

    public init(kind: Kind, component: String, type: String, message: String, mechanism: String, time: Date,
                version: String, build: String) {
        self.kind = kind
        self.component = component
        self.type = type
        self.message = message
        self.mechanism = mechanism
        self.time = time
        self.version = version
        self.build = build
    }

    /// The frames that tell it apart: a crash's first are the system's way of dying (pthread_kill, abort), the same
    /// for every crash, so they go when there is more.
    var tellingFrames: [Frame] {
        let telling = frames.filter { !Incident.dying.contains($0.symbol ?? "") && !Incident.dyingImages.contains($0.image) }
        return telling.isEmpty ? frames : telling
    }

    static let dying: Set<String> = ["__pthread_kill", "pthread_kill", "abort", "__abort_with_payload",
                                     "abort_with_payload_wrapper_internal", "abort_with_reason", "__assert_rtn",
                                     "__exceptionPreprocess", "objc_exception_throw", "_objc_terminate()",
                                     "std::__terminate(void (*)())", "std::terminate()", "__cxa_rethrow",
                                     "_objc_fatalv(unsigned long long, unsigned long long, char const*, char*)",
                                     "_objc_fatal(char const*, ...)", "__cxa_throw"]
    static let dyingImages: Set<String> = ["libsystem_kernel.dylib", "libsystem_pthread.dylib", "libsystem_c.dylib",
                                           "libc++abi.dylib", "libsystem_platform.dylib"]

    /// What it is told apart by, as the Android receiver's reports: kind | message, the same however its numbers
    /// vary | the first three telling frames. Names and addresses are already out of the message.
    public func signature(names: [String] = []) -> String {
        let frames = tellingFrames.prefix(3).map { Scrub.text($0.key, names: names) }.joined(separator: "\n")
        let what = component == type ? message : "\(type): \(message)"
        return "\(kind.rawValue)|\(Scrub.normalized(Scrub.text(what, names: names)))|\(frames)"
    }

    /// The Sentry event: level fatal for a crash, error for the others; nothing of the person's. `app` names the
    /// release: `luch-mac@0.1`.
    public func event(id: String, environment here: Environment, names: [String] = [],
                      app: String = "luch-mac", deployment: String = Sentry.deployment()) -> [String: Any] {
        let env = environment ?? here
        let message = Scrub.text(self.message, names: names)
        let type = Scrub.text(self.type, names: names)
        var mech: [String: Any] = ["type": mechanism, "handled": kind != .crash]
        if let signal { mech["meta"] = ["signal": ["number": signal.number, "name": signal.name]] }
        var exception: [String: Any] = ["type": type, "value": message, "mechanism": mech]
        let frames = self.frames.prefix(Incident.maxFrames)
        if !frames.isEmpty {
            // Sentry's order: the outermost first, the crashing frame last.
            exception["stacktrace"] = ["frames": frames.reversed().map { f -> [String: Any] in
                var d: [String: Any] = ["in_app": f.inApp]
                d["function"] = Scrub.text(f.symbol ?? f.key, names: names)
                if !f.image.isEmpty { d["package"] = f.image }
                if f.address != 0 { d["instruction_addr"] = Incident.hex(f.address) }
                if let file = f.file { d["filename"] = Scrub.text(file, names: names) }
                if let line = f.line { d["lineno"] = line }
                return d
            }]
        }
        var tags: [String: String] = ["os": "\(env.os) \(env.osVersion)", "arch": env.arch, "kind": kind.rawValue,
                                      "component": component, "mechanism": mechanism]
        if !env.model.isEmpty { tags["model"] = env.model }
        if let thread { tags["thread"] = Incident.tag(Scrub.text(thread, names: names)) }
        if let source { tags["source"] = source }
        var e: [String: Any] = [
            "event_id": id,
            "timestamp": time.timeIntervalSince1970,
            "level": kind == .crash ? "fatal" : "error",
            "platform": "native",
            "logger": kind == .error ? "luch.error" : "luch.crash",
            "release": "\(app)@\(version)",
            "environment": deployment,
            "message": Incident.tag(component == type ? "\(component): \(message)" : "\(type): \(message)", 500),
            "exception": ["values": [exception]],
            "fingerprint": [String(signature(names: names).prefix(1000))],
            "tags": tags,
            "contexts": ["os": ["name": env.os, "version": env.osVersion, "build": env.osBuild],
                         "device": ["model": env.model, "arch": env.arch],
                         "app": ["app_version": version, "app_build": build]],
        ]
        if !build.isEmpty { e["dist"] = build }
        let used = Set(frames.map(\.image))
        let images = self.images.filter { $0.main || used.contains($0.name) }
        if !images.isEmpty {
            e["debug_meta"] = ["images": images.map { i -> [String: Any] in
                ["type": "macho", "debug_id": i.uuid.lowercased(), "image_addr": Incident.hex(i.base),
                 "image_size": i.size, "code_file": i.name, "arch": env.arch]
            }]
        }
        return e
    }

    static let maxFrames = 64

    static func hex(_ v: UInt64) -> String { "0x" + String(v, radix: 16) }

    /// One line, at most `max` characters.
    static func tag(_ s: String, _ max: Int = 200) -> String {
        String(s.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(max))
    }
}
