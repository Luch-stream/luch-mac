// Project-wide architecture rules, checked by `bylaws lint`.
// SPDX-License-Identifier: GPL-3.0-or-later

// One layer per module, named exactly as the module: in source-only mode bylaws maps an import to
// its layer by module name, so a layer called "Devices" would never match `import LuchTV`.
//
// Not listed on purpose: `COpus`, `CVirtualDisplay`, `CLuchCrash` and `LuchNowPlaying` are
// C/Objective-C shims with no Swift imports to police; tests may import any module.
let sources = Codebase(
  including: ["Sources/**"],
  excluding: ["**/*.docc/**"]
)

let appLayers = Layering(
  Layer("LuchProto", files: ["Sources/LuchProto/**"]),
  Layer("LuchNet", files: ["Sources/LuchNet/**"], mayImport: ["LuchProto"]),
  Layer("LuchMedia", files: ["Sources/LuchMedia/**"], mayImport: ["LuchProto"]),
  Layer(
    "LuchEngine",
    files: ["Sources/LuchEngine/**"],
    mayImport: ["LuchProto", "LuchNet", "LuchMedia"]
  ),
  Layer(
    "LuchCast",
    files: ["Sources/LuchCast/**"],
    mayImport: ["LuchProto", "LuchNet", "LuchEngine"]
  ),
  Layer("LuchFind", files: ["Sources/LuchFind/**"], mayImport: ["LuchProto", "LuchNet"]),
  Layer(
    "LuchTV",
    files: ["Sources/LuchTV/**"],
    mayImport: ["LuchProto", "LuchNet", "LuchCast"]
  ),
  Layer("LuchWeb", files: ["Sources/LuchWeb/**"], mayImport: ["LuchProto", "LuchNet", "LuchTV"]),
  Layer("LuchPresent", files: ["Sources/LuchPresent/**"], mayImport: ["LuchProto"]),
  Layer("LuchLocal", files: ["Sources/LuchLocal/**"], mayImport: ["LuchProto"]),
  Layer("LuchCrash", files: ["Sources/LuchCrash/**"], mayImport: ["LuchProto"]),
  // Updating the app from its GitHub release: nothing of Luch's below it.
  Layer("LuchUpdate", files: ["Sources/LuchUpdate/**"]),
  Layer(
    "LuchReport",
    files: ["Sources/LuchReport/**"],
    mayImport: ["LuchProto", "LuchNet", "LuchCrash"]
  ),
  // The receiver side: its own small stack, below the apps.
  Layer("LuchReceive", files: ["Sources/LuchReceive/**"], mayImport: ["LuchProto"]),
  Layer(
    "LuchAudio",
    files: ["Sources/LuchAudio/**"],
    mayImport: ["LuchProto", "LuchReceive"]
  ),
  Layer(
    "LuchReceiveUI",
    files: ["Sources/LuchReceiveUI/**"],
    mayImport: ["LuchProto", "LuchReceive", "LuchAudio"]
  ),
  Layer("luch", files: ["Sources/luch/**"], mayImport: ["LuchProto", "LuchNet", "LuchMedia", "LuchEngine"]),
  Layer("luchctl", files: ["Sources/luchctl/**"], mayImport: ["LuchProto", "LuchLocal"]),
  Layer("LuchCrashProbe", files: ["Tests/LuchCrashProbe/**"], mayImport: ["LuchProto", "LuchCrash"]),
  Layer("LuchViewer", files: ["Sources/LuchViewer/**"], mayImport: ["LuchProto", "LuchReceive", "LuchAudio", "LuchReceiveUI"]),
  Layer(
    "LuchApp",
    files: ["Sources/LuchApp/**"],
    mayImport: [
      "LuchProto", "LuchNet", "LuchMedia", "LuchEngine", "LuchCast",
      "LuchFind", "LuchTV", "LuchWeb", "LuchPresent", "LuchLocal",
      "LuchCrash", "LuchReport", "LuchReceive", "LuchAudio", "LuchReceiveUI", "LuchUpdate",
    ]
  )
)

Rule("layer-boundaries", "Layers import only downwards") {
  try await sources.checkLayering(appLayers)
}

// Package.swift has to declare exactly what the sources import: a missing dependency is a build
// error waiting to happen, an unused one is dead weight.
//
// Only the production sources: the test target declares `LuchCrashProbe` so SwiftPM builds that
// executable for the tests to spawn (AutoReportsTests), which is a binary dependency, not an import.
let packageSources = Codebase(
  root: .automatic(),
  including: ["Sources/**"]
)

Rule("package-dependencies", "Package.swift matches source imports") {
  try await packageSources.checkPackageDependencies()
}
