// Слой, в который приходят уже декодированные кадры.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import LuchProto
import LuchReceive
import SwiftUI
import UIKit

/// `enqueue` comes from the decoder thread while `flush` comes from the main actor when a session
/// ends. AVSampleBufferDisplayLayer is not safe for those two at once, so both run on one serial
/// queue; the debug counters are read through the same queue.
final class VideoSurfaceView: UIView, @preconcurrency VideoSink {
    private let displayLayer = AVSampleBufferDisplayLayer()
    private let layerQueue = DispatchQueue(label: "dev.luch.video-surface")
    private var enqueuedCount = 0
    private var status = ""
    private var frameSize = CGSize.zero
    var onBroken: (() -> Void)?

    // The person driving the sender from this screen (SurfaceInput.swift).
    /// The receiver's input; nil while no receiver runs.
    var input: ReceiverInput?
    /// The control switch in the stream's toolbar: touches, the Pencil, keys and the pointer go to the sender.
    var controlEnabled = false {
        didSet { controlChanged(from: oldValue) }
    }
    /// Contacts down now, by touch: their wire id.
    var contactIDs: [ObjectIdentifier: UInt8] = [:]
    var contactTouches: [ObjectIdentifier: UITouch] = [:]
    /// The Pencil hovering (iPad Pro M2 and later): its contact while near.
    var hovering: (contact: InputWire.Contact, pen: InputWire.Pen)?
    /// Squeeze held and a double-tap's pulse (UIPencilInteraction), for the pen record's buttons.
    var pencilButtons: UInt8 = 0
    var pointerButtons: UInt8 = 0
    /// The pointer is locked: a mouse or trackpad goes as relative motion (PointerLock.swift), not as touches here.
    var pointerLocked = false
    var scrollLast = CGPoint.zero
    var hoverRecognizer: UIHoverGestureRecognizer?
    var scrollRecognizer: UIPanGestureRecognizer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(displayLayer)
        isMultipleTouchEnabled = true
        setUpInput()
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = bounds
        layerQueue.sync {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            displayLayer.frame = bounds
            CATransaction.commit()
        }
    }

    var enqueued: Int { layerQueue.sync { enqueuedCount } }
    var lastStatus: String { layerQueue.sync { status } }
    var displayLayerFrame: CGRect { layerQueue.sync { displayLayer.frame } }
    /// The video frame as sent, from the last picture: what input positions are measured against.
    var pictureSize: CGSize { layerQueue.sync { frameSize } }

    func enqueue(_ sample: CMSampleBuffer) {
        var broke = false
        let dims = CMSampleBufferGetFormatDescription(sample).map(CMVideoFormatDescriptionGetDimensions)
        layerQueue.sync {
            if let dims { frameSize = CGSize(width: Int(dims.width), height: Int(dims.height)) }
            enqueuedCount += 1
            status =
                displayLayer.status == .failed
                ? "failed" : (displayLayer.status == .rendering ? "render" : "wait")
            if displayLayer.status == .failed {
                displayLayer.flush()
                broke = true
            }
            displayLayer.enqueue(sample)
        }
        // Never call back into the app while the layer queue is held: the handler hops to main.
        if broke { onBroken?() }
    }

    func flush() {
        layerQueue.sync { displayLayer.flush() }
    }
}

struct VideoSurface: UIViewRepresentable {
    let onReady: (VideoSurfaceView) -> Void
    var onDismantle: (VideoSurfaceView) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(onDismantle: onDismantle)
    }

    func makeUIView(context: Context) -> VideoSurfaceView {
        let view = VideoSurfaceView()
        onReady(view)
        return view
    }

    func updateUIView(_ view: VideoSurfaceView, context: Context) {}

    static func dismantleUIView(_ view: VideoSurfaceView, coordinator: Coordinator) {
        view.onBroken = nil
        coordinator.onDismantle(view)
    }

    final class Coordinator {
        let onDismantle: (VideoSurfaceView) -> Void

        init(onDismantle: @escaping (VideoSurfaceView) -> Void) {
            self.onDismantle = onDismantle
        }
    }
}
