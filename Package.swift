// swift-tools-version:6.0
import PackageDescription

// The sender's modules are written in the Swift 5 language mode; the receiver's (LuchReceive, LuchAudio,
// LuchViewer, also built into the iOS app) were written for Swift 6 and keep its data-race checking.
let sender: [SwiftSetting] = [.swiftLanguageMode(.v5)]
let receiver: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "Luch",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .executable(name: "luch", targets: ["luch"]),
        .executable(name: "LuchApp", targets: ["LuchApp"]),
        .executable(name: "luchctl", targets: ["luchctl"]),
        .executable(name: "LuchViewer", targets: ["LuchViewer"]),
        .library(name: "LuchEngine", targets: ["LuchEngine"]),
        // The iOS app (ios/project.yml) links these two.
        .library(name: "LuchProto", targets: ["LuchProto"]),
        .library(name: "LuchReceive", targets: ["LuchReceive"]),
        .library(name: "LuchAudio", targets: ["LuchAudio"]),
        // Automatic crash and error reports (AutoReports.swift); it builds for iOS too.
        .library(name: "LuchCrash", targets: ["LuchCrash"]),
        // Loaded into the system perl, not linked into anything (NowPlaying.swift says why).
        .library(name: "LuchNowPlaying", type: .dynamic, targets: ["LuchNowPlaying"]),
    ],
    targets: [
        .systemLibrary(name: "COpus", path: "Sources/COpus", pkgConfig: "opus", providers: [.brew(["opus"])]),
        .target(name: "LuchProto", path: "Sources/LuchProto", swiftSettings: sender),
        .target(name: "LuchNet", dependencies: ["LuchProto"], path: "Sources/LuchNet", swiftSettings: sender),
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay",
                linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("Foundation")]),
        .target(name: "LuchMedia", dependencies: ["LuchProto", "COpus", "CVirtualDisplay"], path: "Sources/LuchMedia",
                swiftSettings: sender),
        .target(name: "LuchEngine", dependencies: ["LuchProto", "LuchNet", "LuchMedia"], path: "Sources/LuchEngine",
                swiftSettings: sender),
        .target(name: "LuchNowPlaying", path: "Sources/LuchNowPlaying", linkerSettings: [.linkedFramework("AppKit")]),
        .target(name: "LuchLocal", dependencies: ["LuchProto"], path: "Sources/LuchLocal", swiftSettings: sender),
        // Finding receivers past mDNS and waking them (PROTOCOL.md 1, luchd's find/ and wake.rs).
        .target(name: "LuchFind", dependencies: ["LuchProto", "LuchNet"], path: "Sources/LuchFind",
                swiftSettings: sender),
        .target(name: "LuchCast", dependencies: ["LuchProto", "LuchNet", "LuchEngine"], path: "Sources/LuchCast",
                swiftSettings: sender),
        .target(name: "LuchTV", dependencies: ["LuchProto", "LuchNet", "LuchCast"], path: "Sources/LuchTV",
                swiftSettings: sender),
        .target(name: "LuchWeb", dependencies: ["LuchProto", "LuchNet", "LuchTV"], path: "Sources/LuchWeb",
                swiftSettings: sender),
        // Crashes and failures to the developers' GlitchTip on their own: the signal handler is C (luch_crash.c).
        .target(name: "CLuchCrash", path: "Sources/CLuchCrash"),
        .target(name: "LuchCrash", dependencies: ["LuchProto", "CLuchCrash"], path: "Sources/LuchCrash",
                swiftSettings: sender),
        // Crashes on purpose for CrashCatcherTests, which run it and read what it left.
        .executableTarget(name: "LuchCrashProbe", dependencies: ["LuchCrash"], path: "Tests/LuchCrashProbe",
                          swiftSettings: sender),
        // "Report a Problem…": logs of this Mac and its receivers in one zip (ProblemReport.swift).
        .target(name: "LuchReport", dependencies: ["LuchProto", "LuchNet", "LuchCrash"], path: "Sources/LuchReport",
                swiftSettings: sender),
        // Updating the app by itself from the GitHub release: check, download, SHA-256 and signature, swap (Updater.swift).
        .target(name: "LuchUpdate", path: "Sources/LuchUpdate", swiftSettings: sender),
        .target(name: "LuchPresent", dependencies: ["LuchProto"], path: "Sources/LuchPresent",
                swiftSettings: sender, linkerSettings: [.linkedFramework("PDFKit"), .linkedFramework("AppKit")]),
        // The Mac (and the iOS app) as a receiver: announce, control channel, VideoToolbox decode.
        .target(name: "LuchReceive", dependencies: ["LuchProto"], path: "Sources/LuchReceive", swiftSettings: receiver),
        // Opus playback for the receiver: in-band FEC, packet-loss concealment, AVAudioEngine.
        .target(name: "LuchAudio", dependencies: ["LuchProto", "LuchReceive", "COpus"], path: "Sources/LuchAudio",
                swiftSettings: receiver),
        // The receiver's window on the Mac, for LuchViewer.app and "Receive on This Mac" in Luch.app.
        .target(name: "LuchReceiveUI", dependencies: ["LuchProto", "LuchReceive", "LuchAudio"],
                path: "Sources/LuchReceiveUI", swiftSettings: receiver),
        .executableTarget(name: "luch", dependencies: ["LuchProto", "LuchNet", "LuchMedia", "LuchEngine"],
                          path: "Sources/luch", swiftSettings: sender),
        .executableTarget(name: "LuchApp",
                          dependencies: ["LuchProto", "LuchNet", "LuchMedia", "LuchEngine", "LuchLocal", "LuchCast",
                                         "LuchPresent", "LuchFind", "LuchTV", "LuchWeb", "LuchReport", "LuchReceiveUI",
                                         "LuchCrash", "LuchUpdate"],
                          path: "Sources/LuchApp", swiftSettings: sender),
        .executableTarget(name: "luchctl", dependencies: ["LuchLocal"], path: "Sources/luchctl", swiftSettings: sender),
        // The receiver alone, as its own app (Tools/make-viewer.sh).
        .executableTarget(name: "LuchViewer", dependencies: ["LuchProto", "LuchReceiveUI"],
                          path: "Sources/LuchViewer", swiftSettings: receiver),
        .testTarget(name: "LuchTests",
                    dependencies: ["LuchProto", "LuchNet", "LuchMedia", "LuchEngine", "LuchCast", "LuchLocal",
                                   "LuchPresent", "LuchFind", "LuchTV", "LuchWeb", "LuchReport", "LuchReceive",
                                   "LuchCrash", "LuchCrashProbe", "LuchUpdate"],
                    path: "Tests/LuchTests", swiftSettings: sender),
    ]
)
