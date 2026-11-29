// The picture of a sender's screen: an AVSampleBufferDisplayLayer fed with frames VideoToolbox has already decoded
// (LuchReceive's VideoDecoder), so the layer only composites.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import AppKit
import LuchProto
import LuchReceive

/// The decoder's side of the picture: frames arrive on the decoder's thread, so this is not the view (AppKit's
/// views belong to the main thread) but the layer behind it, which takes samples from any thread.
final class LayerSink: VideoSink, @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    /// The layer failed: the session should ask the sender for a keyframe.
    var onBroken: (@Sendable () -> Void)?
    private let snapshot = Snapshot()
    private let lock = NSLock()
    private var enqueued = 0

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        layer.isOpaque = true
    }

    func enqueue(_ sample: CMSampleBuffer) {
        let count = lock.withLock {
            enqueued += 1
            return enqueued
        }
        if count == 1 { log("receive: first picture") }
        if count % 600 == 0 {
            log("receive: \(count) frames, layer status \(layer.status.rawValue)")
        }
        snapshot.maybeSave(sample)
        if layer.status == .failed {
            layer.flush()
            onBroken?()
        }
        // The layer wants the buffer handed over (`sending`); nothing here touches it after this call.
        nonisolated(unsafe) let handed = sample
        layer.enqueue(handed)
    }

    func flush() {
        log("receive: flush, waiting for a keyframe")
        layer.flush()
    }

    func reset() {
        lock.withLock { enqueued = 0 }
        layer.flushAndRemoveImage()
    }
}

/// The view that shows the layer.
final class VideoView: NSView {
    let sink: LayerSink

    init(frame: NSRect, sink: LayerSink) {
        self.sink = sink
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer { sink.layer }
}
