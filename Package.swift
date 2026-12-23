// swift-tools-version:6.0
import Foundation
import PackageDescription

// Every target is in the Swift 6 language mode, the default this tools version gives a package. The receiver's modules
// (LuchReceive, LuchAudio, LuchViewer, also built into the iOS app) say so explicitly: they were written for Swift 6
// and keep its data-race checking.
let receiver: [SwiftSetting] = [.swiftLanguageMode(.v6)]

// The sound code the tests run for minutes of simulated sound (the playout, the calibration) is optimised in a debug
// build too, its assert()s kept (-assert-config Debug), as luch-linux's Cargo.toml does for luch-recv: unoptimised,
// PlayoutTests took over 5 minutes and CalibrationTests 4, optimised under one.
let dspTesting: [SwiftSetting] = [.unsafeFlags(["-O", "-assert-config", "Debug"], .when(configuration: .debug))]

// The FFmpeg Tools/build-ffmpeg.sh makes (static, LGPL, macOS's own encoders): with it the converter (CLuchConv's
// conv.c, luch-linux's) converts a file a TV cannot play (PROTOCOL.md 4b); without it, stub.c, and files go as they are.
let ffmpeg = Context.packageDirectory + "/.ffmpeg"
let hasFFmpeg = FileManager.default.fileExists(atPath: ffmpeg + "/lib/libavformat.a")
let convC: Target = .target(
    name: "CLuchConv", path: "Sources/CLuchConv", exclude: [hasFFmpeg ? "stub.c" : "conv.c"],
    cSettings: hasFFmpeg ? [.unsafeFlags(["-I" + ffmpeg + "/include"])] : [],
    linkerSettings: hasFFmpeg
        ? [.unsafeFlags(["-L" + ffmpeg + "/lib"]),
           .linkedLibrary("avformat"), .linkedLibrary("avcodec"), .linkedLibrary("swscale"),
           .linkedLibrary("swresample"), .linkedLibrary("avutil"), .linkedLibrary("z"),
           .linkedFramework("VideoToolbox"), .linkedFramework("AudioToolbox"), .linkedFramework("CoreMedia"),
           .linkedFramework("CoreVideo"), .linkedFramework("CoreFoundation"), .linkedFramework("CoreServices")]
        : [])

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
        // The phone's browser receiver: a TV's browser opens Luch's page and watches this screen.
        .library(name: "LuchWeb", targets: ["LuchWeb"]),
        // The iOS broadcast extension's conversation with the TV: TLS and pairing, Allow on the TV, sealed media.
        .library(name: "LuchScreenSend", targets: ["LuchScreenSend"]),
        .library(name: "LuchAudio", targets: ["LuchAudio"]),
        // The receivers' sound between network and device, for the Mac and the iOS app alike.
        .library(name: "LuchPlayout", targets: ["LuchPlayout"]),
        // The ways to a TV, their words and icons (luch-linux assets/transports): the Mac menu and the iOS app.
        .library(name: "LuchWays", targets: ["LuchWays"]),
        // Automatic crash and error reports (AutoReports.swift); it builds for iOS too.
        .library(name: "LuchCrash", targets: ["LuchCrash"]),
        // Loaded into the system perl, not linked into anything (NowPlaying.swift says why).
        .library(name: "LuchNowPlaying", type: .dynamic, targets: ["LuchNowPlaying"]),
    ],
    targets: [
        .systemLibrary(name: "COpus", path: "Sources/COpus", pkgConfig: "opus", providers: [.brew(["opus"])]),
        .target(name: "LuchProto", path: "Sources/LuchProto"),
        .target(name: "LuchWays", path: "Sources/LuchWays"),
        .target(name: "LuchNet", dependencies: ["LuchProto"], path: "Sources/LuchNet"),
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay",
                linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("Foundation")]),
        .target(name: "LuchMedia", dependencies: ["LuchProto", "COpus", "CVirtualDisplay"], path: "Sources/LuchMedia"),
        // Optimised in debug too: the calibration's tests measure hundreds of simulated rooms (dspTesting).
        .target(name: "LuchEngine", dependencies: ["LuchProto", "LuchNet", "LuchMedia"], path: "Sources/LuchEngine",
                swiftSettings: dspTesting),
        .target(name: "LuchNowPlaying", path: "Sources/LuchNowPlaying", linkerSettings: [.linkedFramework("AppKit")]),
        .target(name: "LuchLocal", dependencies: ["LuchProto"], path: "Sources/LuchLocal"),
        // Finding receivers past mDNS and waking them (PROTOCOL.md 1, luchd's find/ and wake.rs).
        .target(name: "CLuchTry", path: "Sources/CLuchTry"),
        .target(name: "LuchFind", dependencies: ["LuchProto", "LuchNet", "CLuchTry"], path: "Sources/LuchFind"),
        .target(name: "LuchCast", dependencies: ["LuchProto", "LuchNet"], path: "Sources/LuchCast"),
        // Converting what a TV cannot play, for Luch.app (FFmpeg: not in the iOS app, which links LuchCast).
        convC,
        .target(name: "LuchConvert", dependencies: ["LuchProto", "LuchCast", "CLuchConv"], path: "Sources/LuchConvert"),
        // A phone's photos and videos on a TV (the iOS gallery): what goes when, in which format, and following the TV.
        .target(name: "LuchGallery", dependencies: ["LuchProto"], path: "Sources/LuchGallery"),
        // A phone's screen on a TV (the iOS broadcast extension): the Mac's connection (TLS, pairing, sealed media)
        // with ReplayKit's frames behind it, and the line between the extension and the app.
        .target(name: "LuchScreenSend", dependencies: ["LuchProto", "LuchNet"], path: "Sources/LuchScreenSend"),
        .target(name: "LuchTV", dependencies: ["LuchProto", "LuchNet", "LuchCast"], path: "Sources/LuchTV"),
        .target(name: "LuchWeb", dependencies: ["LuchProto", "LuchNet", "LuchTV"], path: "Sources/LuchWeb"),
        // Crashes and failures to the developers' GlitchTip on their own: the signal handler is C (luch_crash.c).
        .target(name: "CLuchCrash", path: "Sources/CLuchCrash"),
        .target(name: "LuchCrash", dependencies: ["LuchProto", "CLuchCrash"], path: "Sources/LuchCrash"),
        // Crashes on purpose for CrashCatcherTests, which run it and read what it left.
        .executableTarget(name: "LuchCrashProbe", dependencies: ["LuchCrash"], path: "Tests/LuchCrashProbe"),
        // A receiver with no window that records what it plays, for the sound check on real hardware
        // (RecordedToneTests reads its WAV).
        .executableTarget(name: "LuchSoundCheck", dependencies: ["LuchProto", "LuchReceive", "LuchAudio"],
                          path: "Tests/LuchSoundCheck", swiftSettings: [.swiftLanguageMode(.v5)]),
        // "Report a Problem…": logs of this Mac and its receivers in one zip (ProblemReport.swift).
        .target(name: "LuchReport", dependencies: ["LuchProto", "LuchNet", "LuchCrash"], path: "Sources/LuchReport"),
        // Updating the app by itself from the GitHub release: check, download, SHA-256 and signature, swap (Updater.swift).
        .target(name: "LuchUpdate", path: "Sources/LuchUpdate"),
        .target(name: "LuchPresent", dependencies: ["LuchProto"], path: "Sources/LuchPresent",
                linkerSettings: [.linkedFramework("PDFKit"), .linkedFramework("AppKit")]),
        // The Mac (and the iOS app) as a receiver: announce, control channel, VideoToolbox decode.
        .target(name: "LuchReceive", dependencies: ["LuchProto"], path: "Sources/LuchReceive", swiftSettings: receiver),
        // The receiver's playout: lock-free ring, target from arrival, clock drift, concealment, fades (Playout.swift).
        .target(name: "CLuchAtomics", path: "Sources/CLuchAtomics"),
        // Optimised in debug too: its tests play minutes of sound through simulated networks (dspTesting).
        .target(name: "LuchPlayout", dependencies: ["CLuchAtomics"], path: "Sources/LuchPlayout",
                swiftSettings: receiver + dspTesting),
        // Sound for the Mac receiver: Opus or PCM through LuchPlayout into an AVAudioSourceNode.
        .target(name: "LuchAudio", dependencies: ["LuchProto", "LuchReceive", "LuchPlayout", "COpus"],
                path: "Sources/LuchAudio", swiftSettings: receiver),
        // The receiver's window on the Mac, for LuchViewer.app and "Receive on This Mac" in Luch.app.
        .target(name: "LuchReceiveUI", dependencies: ["LuchProto", "LuchReceive", "LuchAudio"],
                path: "Sources/LuchReceiveUI", swiftSettings: receiver),
        .executableTarget(name: "luch", dependencies: ["LuchProto", "LuchNet", "LuchMedia", "LuchEngine"],
                          path: "Sources/luch"),
        .executableTarget(name: "LuchApp",
                          dependencies: ["LuchProto", "LuchNet", "LuchMedia", "LuchEngine", "LuchLocal", "LuchCast",
                                         "LuchPresent", "LuchFind", "LuchTV", "LuchWeb", "LuchReport", "LuchReceiveUI",
                                         "LuchCrash", "LuchUpdate", "LuchWays", "LuchConvert"],
                          path: "Sources/LuchApp"),
        .executableTarget(name: "luchctl", dependencies: ["LuchLocal"], path: "Sources/luchctl"),
        // The receiver alone, as its own app (Tools/make-viewer.sh).
        .executableTarget(name: "LuchViewer", dependencies: ["LuchProto", "LuchReceiveUI"],
                          path: "Sources/LuchViewer", swiftSettings: receiver),
        .testTarget(name: "LuchTests",
                    dependencies: ["LuchProto", "LuchNet", "LuchMedia", "LuchEngine", "LuchCast", "LuchLocal",
                                   "LuchPresent", "LuchFind", "LuchTV", "LuchWeb", "LuchReport", "LuchReceive",
                                   "LuchCrash", "LuchCrashProbe", "LuchUpdate", "LuchApp", "LuchPlayout", "LuchAudio",
                                   "COpus", "LuchWays", "LuchGallery", "LuchReceiveUI", "LuchScreenSend",
                                   "LuchConvert"],
                    path: "Tests/LuchTests",
                    // Small films for the converter's tests (ConverterTests), luch-linux's luchd/tests/media.
                    exclude: ["media"]),
    ]
)
