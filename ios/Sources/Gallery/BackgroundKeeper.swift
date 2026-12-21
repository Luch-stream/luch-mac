// The TV fetches a video from the phone for as long as it plays, so the phone must keep serving after the person
// switches apps or locks it. iOS suspends an app soon after it leaves the screen: a background task buys about 30
// seconds, which is enough for a photo; for a video Luch keeps a silent, mixable audio session running (the "audio"
// background mode), as players that hand a video to a TV do. Nothing is heard: the engine plays zeros at volume 0.
// Limits: iOS may still end the app under memory pressure, and the person can turn this off in Settings.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import UIKit

@MainActor
final class BackgroundKeeper {
    static let shared = BackgroundKeeper()

    /// Settings: keep a video playing on the TV while Luch is in the background.
    static var keepsVideo: Bool {
        get { UserDefaults.standard.object(forKey: "gallery.background") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "gallery.background") }
    }

    private enum Need { case none, photo, video }
    private var need = Need.none
    /// A browser is a receiver: its page and the WebReceiver server must stay up while the person starts the
    /// broadcast and while it runs, also when the app goes to the background.
    private var webActive = false
    private var task: UIBackgroundTaskIdentifier = .invalid
    private var engine: AVAudioEngine?
    private var observers: [NSObjectProtocol] = []

    private init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                        queue: .main) { _ in MainActor.assumeIsolated { Self.shared.background() } })
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                        queue: .main) { _ in MainActor.assumeIsolated { Self.shared.foreground() } })
    }

    /// What the TV shows from this phone now: a photo list, a video, or nothing.
    func showing(video: Bool?) {
        need = video.map { $0 ? .video : .photo } ?? .none
        wake()
    }

    /// A browser became a receiver or went away.
    func browser(_ on: Bool) {
        webActive = on
        wake()
    }

    private func wake() {
        if need == .none && !webActive { foreground() }
        else if UIApplication.shared.applicationState == .background { background() }
    }

    private func background() {
        guard need != .none || webActive else { return }
        if task == .invalid {
            task = UIApplication.shared.beginBackgroundTask(withName: "luch-serve") { [weak self] in
                MainActor.assumeIsolated { self?.endTask() }
            }
        }
        if webActive || (need == .video && Self.keepsVideo) { startSilence() }
    }

    private func foreground() {
        stopSilence()
        endTask()
    }

    private func endTask() {
        if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        task = .invalid
    }

    private func startSilence() {
        guard engine == nil else { return }
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback, options: [.mixWithOthers])
            try s.setActive(true)
            let e = AVAudioEngine()
            let format = e.outputNode.inputFormat(forBus: 0)
            let silence = AVAudioSourceNode(format: format) { isSilence, _, _, buffers in
                isSilence.pointee = true
                for b in UnsafeMutableAudioBufferListPointer(buffers) {
                    if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
                }
                return noErr
            }
            e.attach(silence)
            e.connect(silence, to: e.mainMixerNode, format: format)
            e.mainMixerNode.outputVolume = 0
            try e.start()
            engine = e
        } catch {
            NSLog("Luch gallery: no background audio session: %@", error.localizedDescription)
        }
    }

    private func stopSilence() {
        guard let e = engine else { return }
        e.stop()
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
