// AirPlay from a Mac goes through the system's own screen mirroring, the one Control Center's Screen Mirroring and
// Displays settings start (docs/other-tvs.md, "AirPlay from a Mac", says why it is not a sender of ours). The app asks
// the system to mirror to the TV picked in its menu: AVFoundation's screen output context (AVOutputContext's
// `sharedSystemScreenContext`, what AirPlayUIAgent drives) is given the AirPlay device found by its `deviceid`. That
// interface is not public: every step is looked up at run time, and where any is missing, or the device is not found
// within a few seconds, the system's own picker is opened (Displays settings, "+") with the TV's name to choose.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import AVFoundation
import Foundation
import LuchProto

enum SystemAirPlay {
    /// The device features asked of discovery: audio, screen and video, the system's own mirroring list.
    static let allFeatures: UInt64 = 0b111
    /// AVOutputDeviceDiscoverySession's detailed mode: every route, as the picker shows them.
    static let detailedDiscovery = 2

    /// The runtime pieces, when this macOS has them all.
    struct Route {
        let context: NSObject
        let discovery: NSObject
    }

    /// The screen context and a discovery session, or nil when this macOS lacks either.
    static func route() -> Route? {
        guard let contextClass = NSClassFromString("AVOutputContext") as? NSObject.Type,
              contextClass.responds(to: NSSelectorFromString("sharedSystemScreenContext")),
              let context = contextClass.perform(NSSelectorFromString("sharedSystemScreenContext"))?
                .takeUnretainedValue() as? NSObject,
              context.responds(to: NSSelectorFromString("setOutputDevice:options:")),
              let discoveryClass = NSClassFromString("AVOutputDeviceDiscoverySession") as? NSObject.Type else { return nil }
        let initSel = NSSelectorFromString("initWithDeviceFeatures:")
        let modeSel = NSSelectorFromString("setDiscoveryMode:")
        guard let initIMP = class_getMethodImplementation(discoveryClass, initSel),
              discoveryClass.instancesRespond(to: initSel), discoveryClass.instancesRespond(to: modeSel),
              discoveryClass.instancesRespond(to: NSSelectorFromString("availableOutputDevices")) else { return nil }
        typealias Init = @convention(c) (AnyObject, Selector, UInt64) -> Unmanaged<NSObject>?
        let blank = discoveryClass.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        guard let discovery = unsafeBitCast(initIMP, to: Init.self)(blank, initSel, allFeatures)?.takeRetainedValue(),
              let modeIMP = discovery.method(for: modeSel) else { return nil }
        typealias SetMode = @convention(c) (AnyObject, Selector, Int) -> Void
        unsafeBitCast(modeIMP, to: SetMode.self)(discovery, modeSel, detailedDiscovery)
        return Route(context: context, discovery: discovery)
    }

    /// Whether macOS mirrors this screen to an AirPlay device now: the system screen context has an output device.
    static func mirroring() -> Bool {
        guard let contextClass = NSClassFromString("AVOutputContext") as? NSObject.Type,
              contextClass.responds(to: NSSelectorFromString("sharedSystemScreenContext")),
              let context = contextClass.perform(NSSelectorFromString("sharedSystemScreenContext"))?
                .takeUnretainedValue() as? NSObject,
              context.responds(to: NSSelectorFromString("outputDevice")) else { return false }
        return context.value(forKey: "outputDevice") != nil
    }

    /// The `deviceid` as the system's output devices carry it: the hex digits, lowercase.
    static func key(_ deviceID: String) -> String { deviceID.lowercased().filter(\.isHexDigit) }

    /// Of the system's output devices, the one for `deviceID`, else the only one named `name`.
    static func match(_ devices: [(id: String, name: String)], deviceID: String, name: String) -> Int? {
        let want = key(deviceID)
        if let i = devices.firstIndex(where: { key($0.id).contains(want) && !want.isEmpty }) { return i }
        let named = devices.indices.filter { devices[$0].name == name }
        return named.count == 1 ? named[0] : nil
    }

    /// Asks the system to mirror this screen to the AirPlay device `deviceID` (`name` as the list shows it); calls
    /// `done` on the main thread with nil once asked, or the words for the person when the picker was opened instead.
    static func mirror(deviceID: String, name: String, done: @escaping (String?) -> Void) {
        guard let route = route() else {
            openPicker(name: name, done: done)
            return
        }
        // Discovery takes a moment to list the network's devices: looked at every 0.2 s for 4 s, on the main thread
        // like the rest of the menu (the objects are the system's, not ours to share across threads).
        var tries = 20
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { timer in
            let found = (route.discovery.value(forKey: "availableOutputDevices") as? [NSObject]) ?? []
            let listed = found.map {
                (id: $0.value(forKey: "deviceID") as? String ?? "", name: $0.value(forKey: "name") as? String ?? "")
            }
            if let i = match(listed, deviceID: deviceID, name: name) {
                timer.invalidate()
                route.context.perform(NSSelectorFromString("setOutputDevice:options:"), with: found[i], with: nil)
                log("airplay: asked the system to mirror to \(name)")
                done(nil)
                return
            }
            tries -= 1
            if tries == 0 {
                timer.invalidate()
                openPicker(name: name, done: done)
            }
        }
    }

    /// The system's own place to choose a screen: Displays settings, whose "+" lists AirPlay screens.
    static func openPicker(name: String, done: @escaping (String?) -> Void) {
        log("airplay: the system's mirroring could not be asked directly; opening Displays settings")
        if let pane = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(pane)
        }
        done("Choose \(name) under + in Displays settings, or in Control Center ▸ Screen Mirroring")
    }
}
