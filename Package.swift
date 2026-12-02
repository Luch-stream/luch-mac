// swift-tools-version:6.0
import PackageDescription

// Every target is in the Swift 6 language mode, the default this tools version gives a package. The receiver's modules
// (LuchReceive, LuchAudio, LuchViewer, also built into the iOS app) say so explicitly: they were written for Swift 6
// and keep its data-race checking.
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
        // The iOS gallery sends photos and videos with these: the control channel and pairing, the file server, and
        // what to show when.
        .library(name: "LuchNet", targets: ["LuchNet"]),
        .library(name: "LuchCast", targets: ["LuchCast"]),
        .library(name: "LuchGallery", targets: ["LuchGallery"]),
        .library(name: "LuchAudio", targets: ["LuchAudio"]),
        // Automatic crash and error reports (AutoReports.swift); it builds for iOS too.
        .library(name: "LuchCrash", targets: ["LuchCrash"]),
        // Loaded into the system perl, not linked into anything (NowPlaying.swift says why).
        .library(name: "LuchNowPlaying", type: .dynamic, targets: ["LuchNowPlaying"]),
    ],
    targets: [
        .systemLibrary(name: "COpus", path: "Sources/COpus", pkgConfig: "opus", providers: [.brew(["opus"])]),
        .target(name: "LuchProto", path: "Sources/LuchProto"),
        .target(name: "LuchNet", dependencies: ["LuchProto"], path: "Sources/LuchNet"),
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay",
                linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("Foundation")]),
        .target(name: "LuchMedia", dependencies: ["LuchProto", "COpus", "CVirtualDisplay"], path: "Sources/LuchMedia"),
        .target(name: "LuchEngine", dependencies: ["LuchProto", "LuchNet", "LuchMedia"], path: "Sources/LuchEngine"),
        .target(name: "LuchNowPlaying", path: "Sources/LuchNowPlaying", linkerSettings: [.linkedFramework("AppKit")]),
        .target(name: "LuchLocal", dependencies: ["LuchProto"], path: "Sources/LuchLocal"),
        // Finding receivers past mDNS and waking them (PROTOCOL.md 1, luchd's find/ and wake.rs).
        .target(name: "LuchFind", dependencies: ["LuchProto", "LuchNet"], path: "Sources/LuchFind"),
        // The engine only names this Mac for the hello: the iOS app gives its own name and builds this without it.
        .target(name: "LuchCast",
                dependencies: ["LuchProto", "LuchNet", .target(name: "LuchEngine", condition: .when(platforms: [.macOS]))],
                path: "Sources/LuchCast"),
        // A phone's photos and videos on a TV (the iOS gallery): what goes when, in which format, and following the TV.
        .target(name: "LuchGallery", dependencies: ["LuchProto"], path: "Sources/LuchGallery"),
        .target(name: "LuchTV", dependencies: ["LuchProto", "LuchNet", "LuchCast"], path: "Sources/LuchTV"),
        .target(name: "LuchWeb", dependencies: ["LuchProto", "LuchNet", "LuchTV"], path: "Sources/LuchWeb"),
        // Crashes and failures to the developers' GlitchTip on their own: the signal handler is C (luch_crash.c).
        .target(name: "CLuchCrash", path: "Sources/CLuchCrash"),
        .target(name: "LuchCrash", dependencies: ["LuchProto", "CLuchCrash"], path: "Sources/LuchCrash"),
        // Crashes on purpose for CrashCatcherTests, which run it and read what it left.
        .executableTarget(name: "LuchCrashProbe", dependencies: ["LuchCrash"], path: "Tests/LuchCrashProbe"),
        // "Report a Problem…": logs of this Mac and its receivers in one zip (ProblemReport.swift).
        .target(name: "LuchReport", dependencies: ["LuchProto", "LuchNet", "LuchCrash"], path: "Sources/LuchReport"),
        // Updating the app by itself from the GitHub release: check, download, SHA-256 and signature, swap (Updater.swift).
        .target(name: "LuchUpdate", path: "Sources/LuchUpdate"),
        .target(name: "LuchPresent", dependencies: ["LuchProto"], path: "Sources/LuchPresent",
                linkerSettings: [.linkedFramework("PDFKit"), .linkedFramework("AppKit")]),
        // The Mac (and the iOS app) as a receiver: announce, control channel, VideoToolbox decode.
        .target(name: "LuchReceive", dependencies: ["LuchProto"], path: "Sources/LuchReceive", swiftSettings: receiver),
        // Opus playback for the receiver: in-band FEC, packet-loss concealment, AVAudioEngine.
        .target(name: "LuchAudio", dependencies: ["LuchProto", "LuchReceive", "COpus"], path: "Sources/LuchAudio",
                swiftSettings: receiver),
        // The receiver's window on the Mac, for LuchViewer.app and "Receive on This Mac" in Luch.app.
        .target(name: "LuchReceiveUI", dependencies: ["LuchProto", "LuchReceive", "LuchAudio"],
                path: "Sources/LuchReceiveUI", swiftSettings: receiver),
        .executableTarget(name: "luch", dependencies: ["LuchProto", "LuchNet", "LuchMedia", "LuchEngine"],
                          path: "Sources/luch"),
        .executableTarget(name: "LuchApp",
                          dependencies: ["LuchProto", "LuchNet", "LuchMedia", "LuchEngine", "LuchLocal", "LuchCast",
                                         "LuchPresent", "LuchFind", "LuchTV", "LuchWeb", "LuchReport", "LuchReceiveUI",
                                         "LuchCrash", "LuchUpdate"],
                          path: "Sources/LuchApp"),
        .executableTarget(name: "luchctl", dependencies: ["LuchLocal"], path: "Sources/luchctl"),
        // The receiver alone, as its own app (Tools/make-viewer.sh).
        .executableTarget(name: "LuchViewer", dependencies: ["LuchProto", "LuchReceiveUI"],
                          path: "Sources/LuchViewer", swiftSettings: receiver),
        .testTarget(name: "LuchTests",
                    dependencies: ["LuchProto", "LuchNet", "LuchMedia", "LuchEngine", "LuchCast", "LuchLocal",
                                   "LuchPresent", "LuchFind", "LuchTV", "LuchWeb", "LuchReport", "LuchReceive",
                                   "LuchCrash", "LuchCrashProbe", "LuchUpdate", "LuchApp", "LuchGallery"],
                    path: "Tests/LuchTests"),
    ]
)
