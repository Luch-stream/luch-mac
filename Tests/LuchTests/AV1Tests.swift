// AV1 on the receiving side: OBUs out of a temporal unit, av1C from the sequence header, the codec the welcome
// prefers, and (on a Mac that decodes AV1 in hardware) a stream through the whole receiver.
// The fixture is 20 frames at 640x360 from SVT-AV1 in its low-delay mode (one key frame, then inter frames, as a
// real-time encoder sends them): ffmpeg -f lavfi -i testsrc2=size=640x360:rate=30 -frames:v 20 -pix_fmt yuv420p
// -c:v libsvtav1 -preset 8 -crf 55 -g 300 -svtav1-params pred-struct=1:scd=0 av1-640x360.ivf
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
import LuchEngine
import LuchMedia
import LuchProto
import LuchReceive
import XCTest

/// The temporal units of an IVF file: a 32-byte file header, then a 12-byte header per frame.
func ivfFrames(_ data: [UInt8]) -> [[UInt8]] {
    guard data.count >= 32 else { return [] }
    let headerLength = Int(data[6]) | Int(data[7]) << 8
    var frames: [[UInt8]] = []
    var i = headerLength
    while i + 12 <= data.count {
        let size = Int(data[i]) | Int(data[i + 1]) << 8 | Int(data[i + 2]) << 16 | Int(data[i + 3]) << 24
        i += 12
        guard i + size <= data.count else { break }
        frames.append(Array(data[i..<(i + size)]))
        i += size
    }
    return frames
}

private func fixtureFrames() throws -> [[UInt8]] {
    let frames = ivfFrames([UInt8](try Data(contentsOf: fixture("av1-640x360.ivf"))))
    XCTAssertEqual(frames.count, 20)
    return frames
}

private func hex(_ text: String) -> [UInt8] {
    var out: [UInt8] = []
    var index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        out.append(UInt8(text[index..<next], radix: 16)!)
        index = next
    }
    return out
}

final class AV1Tests: XCTestCase {
    /// The fixture's sequence header OBU, as ffmpeg's MP4 muxer puts it in av1C.
    private let sequenceHeaderOBU = hex("0a0b0000000cc4ff671abe6010")

    func testATemporalUnitSplitsIntoItsOBUs() throws {
        let first = try fixtureFrames()[0]
        let obus = AV1.obus(first)
        XCTAssertEqual(obus.first?.type, AV1.temporalDelimiter)
        XCTAssertEqual(obus.dropFirst().first?.type, AV1.sequenceHeader)
        XCTAssertEqual(obus.reduce(0) { $0 + $1.bytes.count }, first.count, "the OBUs cover the unit")
        XCTAssertEqual(obus[1].bytes, sequenceHeaderOBU)
    }

    func testTheSampleLeavesOutTheTemporalDelimiter() throws {
        let frames = try fixtureFrames()
        let (sample, header) = AV1.sample(frames[0])
        XCTAssertEqual(header, sequenceHeaderOBU)
        XCTAssertEqual(Array(sample.prefix(sequenceHeaderOBU.count)), sequenceHeaderOBU)
        XCTAssertEqual(sample.count, frames[0].count - 2, "only the two bytes of the temporal delimiter go")
        let (inter, none) = AV1.sample(frames[1])
        XCTAssertNil(none, "an inter frame carries no sequence header")
        XCTAssertFalse(AV1.obus(inter).contains { $0.type == AV1.temporalDelimiter })
    }

    func testAnOBUWithoutASizeFieldGetsOne() {
        // A temporal delimiter, then a frame OBU (type 6) without obu_has_size_field: it runs to the end.
        let unit: [UInt8] = [0x12, 0x00, 0x30, 0xAA, 0xBB, 0xCC]
        let obus = AV1.obus(unit)
        XCTAssertEqual(obus.map(\.type), [2, 6])
        XCTAssertFalse(obus[1].hasSizeField)
        XCTAssertEqual(AV1.sample(unit).sample, [0x32, 0x03, 0xAA, 0xBB, 0xCC])
    }

    func testATruncatedUnitKeepsTheWholeOBUsBeforeTheBreak() {
        let unit: [UInt8] = [0x12, 0x00, 0x32, 0x05, 0xAA]  // says five bytes, has one
        XCTAssertEqual(AV1.obus(unit).map(\.type), [2])
    }

    func testTheSequenceHeaderOfTheFixture() throws {
        let obu = try XCTUnwrap(AV1.obus(sequenceHeaderOBU).first)
        let header = try XCTUnwrap(AV1.parseSequenceHeader(obu.payload))
        XCTAssertEqual(header.profile, 0)
        XCTAssertEqual(header.width, 640)
        XCTAssertEqual(header.height, 360)
        XCTAssertFalse(header.highBitDepth)
        XCTAssertTrue(header.subsamplingX && header.subsamplingY)
        XCTAssertFalse(header.fullRange)
    }

    /// The same bytes ffmpeg writes into an MP4 of these streams (`-c copy` to .mp4, then the av1C box).
    func testAv1CIsWhatFFmpegWrites() throws {
        let obu = try XCTUnwrap(AV1.obus(sequenceHeaderOBU).first)
        let header = try XCTUnwrap(AV1.parseSequenceHeader(obu.payload))
        XCTAssertEqual(AV1.av1C(header, sequenceHeaderOBU: sequenceHeaderOBU), hex("81010c00") + sequenceHeaderOBU)

        // Luch's 1080p60 bench clip on Android (bench/av1.ivf): level 4.1.
        let bench = hex("0a0b0000004aabbfc3712be401")
        let benchHeader = try XCTUnwrap(AV1.parseSequenceHeader(try XCTUnwrap(AV1.obus(bench).first).payload))
        XCTAssertEqual(AV1.av1C(benchHeader, sequenceHeaderOBU: bench), hex("81090c00") + bench)
        XCTAssertEqual(benchHeader.width, 1920)
        XCTAssertEqual(benchHeader.height, 1080)
    }

    func testACutSequenceHeaderIsNoHeader() throws {
        let obu = try XCTUnwrap(AV1.obus(sequenceHeaderOBU).first)
        XCTAssertNil(AV1.parseSequenceHeader(obu.payload.prefix(4)))
        XCTAssertNil(AV1.formatDescription(sequenceHeaderOBU: [0x32, 0x00]), "not a sequence header")
    }

    func testTheFormatDescriptionCarriesAv1C() throws {
        let description = try XCTUnwrap(AV1.formatDescription(sequenceHeaderOBU: sequenceHeaderOBU))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), kCMVideoCodecType_AV1)
        let size = CMVideoFormatDescriptionGetDimensions(description)
        XCTAssertEqual(size.width, 640)
        XCTAssertEqual(size.height, 360)
        let atoms =
            CMFormatDescriptionGetExtension(
                description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            as? [String: Any]
        XCTAssertEqual((atoms?["av1C"] as? Data).map { [UInt8]($0) }, hex("81010c00") + sequenceHeaderOBU)
    }

    func testTheCodecNamesAreAndroids() {
        XCTAssertEqual(AnnexB.Codec(mime: "video/av01"), .av1)
        XCTAssertEqual(AnnexB.Codec.av1.mime, "video/av01")
        XCTAssertNil(AnnexB.Codec(mime: "video/x-vnd.on2.vp9"))
        XCTAssertEqual(ReceiveCaps.shortDecoderNames(["video/avc", "video/hevc", "video/av01"]), "avc,hevc,av1")
    }

    // MARK: - prefer

    func testPreferGoesToTheBestCompressionWithinHalfAMillisecond() {
        let all = ["video/avc", "video/hevc", "video/av01"]
        XCTAssertEqual(ReceiveCaps.preferred(decoders: all, measured: [:]), "video/av01", "nothing measured")
        XCTAssertEqual(
            ReceiveCaps.preferred(decoders: all, measured: ["video/av01": 3.4, "video/hevc": 3.0]), "video/av01")
        XCTAssertEqual(
            ReceiveCaps.preferred(decoders: all, measured: ["video/av01": 3.6, "video/hevc": 3.0]), "video/hevc",
            "AV1 slower by more than the noise")
        XCTAssertEqual(
            ReceiveCaps.preferred(decoders: all, measured: ["video/avc": 2.0, "video/hevc": 2.4, "video/av01": 9]),
            "video/hevc")
        XCTAssertEqual(
            ReceiveCaps.preferred(decoders: all, measured: ["video/avc": 2.0, "video/hevc": 5, "video/av01": 9]),
            "video/avc")
    }

    func testANeverMeasuredCodecCountsAsTied() {
        let all = ["video/avc", "video/hevc", "video/av01"]
        XCTAssertEqual(ReceiveCaps.preferred(decoders: all, measured: ["video/hevc": 3.0]), "video/av01")
        XCTAssertEqual(
            ReceiveCaps.preferred(decoders: ["video/avc", "video/hevc"], measured: ["video/avc": 3.0]), "video/hevc")
    }

    func testTheChosenCodecWinsWhenItDecodesHere() {
        let all = ["video/avc", "video/hevc"]
        XCTAssertEqual(ReceiveCaps.preferred(decoders: all, measured: [:], choice: "video/avc"), "video/avc")
        XCTAssertEqual(ReceiveCaps.preferred(decoders: all, measured: [:], choice: "video/av01"), "video/hevc")
        XCTAssertNil(ReceiveCaps.preferred(decoders: [], measured: [:]))
    }

    // MARK: - the Mac's sender and a receiver that prefers AV1

    /// No Apple silicon encodes AV1: a receiver that prefers it gets HEVC, and the plan says why.
    func testTheSenderAnswersAnAV1ReceiverWithHEVC() throws {
        let entry: [String: Any] = ["decoder": "d", "max": "3840x2160", "1080p60": true, "low_latency": true]
        let caps = try XCTUnwrap(
            ReceiverCaps(welcome: message([
                "t": "welcome", "name": "pc", "model": "m", "max": "3840x2160", "modes": ["mirror"],
                "decoders": ["video/av01", "video/hevc", "video/avc"],
                "hw": ["video": ["video/av01": entry, "video/hevc": entry, "video/avc": entry]],
                "bench": [
                    "prefer": "video/av01", "video/av01": ["ms": 2.0], "video/hevc": ["ms": 2.2],
                    "video/avc": ["ms": 2.1],
                ],
            ])))
        XCTAssertEqual(caps.cap(.hevc)?.benchMs, 2.2)
        XCTAssertEqual(caps.video["video/av01"]?.benchMs, 2.0)
        XCTAssertTrue(caps.describe().contains("video/av01"))
        var options = MirrorOptions()
        options.codec = .auto
        let plan = CodecPlanner.plan(caps: caps, receiverID: nil, options: options)
        if VideoEncoder.hasHardwareEncoder(kCMVideoCodecType_HEVC) {
            XCTAssertEqual(plan.codec, .hevc)
        }
        XCTAssertTrue(plan.reason.contains("receiver preferred AV1"), plan.reason)
        XCTAssertFalse(VideoCodec.allCases.map(\.rawValue).contains("video/av01"), "nothing here encodes AV1")
    }

    /// The Android TV emulator: its bench timed a software HEVC decoder, its hardware list has only H.264.
    func testAPreferWithoutAHardwareDecoderSaysSo() throws {
        let caps = try XCTUnwrap(
            ReceiverCaps(welcome: message([
                "t": "welcome", "name": "emulator", "modes": ["mirror"], "decoders": ["video/avc"],
                "hw": ["video": ["video/avc": ["decoder": "c2.goldfish.h264.decoder", "max": "4096x4096"]]],
                "bench": ["prefer": "video/hevc", "video/avc": ["ms": 4.0]],
            ])))
        var options = MirrorOptions()
        options.codec = .auto
        let plan = CodecPlanner.plan(caps: caps, receiverID: nil, options: options)
        XCTAssertEqual(plan.codec, .h264)
        XCTAssertTrue(plan.reason.contains("lists no hardware decoder"), plan.reason)
    }

    // MARK: - on the hardware

    private func requireAV1Hardware() throws {
        guard AV1.hardwareDecode else { throw XCTSkip("no hardware AV1 decoder here (M3 and later have one)") }
        // CI's macOS runners are virtual machines: VideoToolbox there says it decodes AV1 in hardware, then decodes
        // no frame of it.
        var vm: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.hv_vmm_present", &vm, &size, nil, 0) == 0, vm == 1 {
            throw XCTSkip("a virtual machine: its paravirtual VideoToolbox decodes no AV1")
        }
    }

    func testTheWelcomeAnnouncesAV1WhereTheHardwareDecodesIt() throws {
        try requireAV1Hardware()
        let w = ReceiveCaps.welcome(name: "Test Mac", id: "x", accepting: true)
        XCTAssertTrue((w["decoders"] as? [String] ?? []).contains("video/av01"))
        let video = (w["hw"] as? [String: Any])?["video"] as? [String: Any]
        XCTAssertEqual((video?["video/av01"] as? [String: Any])?["decoder"] as? String, "VideoToolbox AV1")
    }

    /// Every frame of the fixture through the session's decoder, in hardware.
    func testVideoToolboxDecodesTheFixture() throws {
        try requireAV1Hardware()
        let decoder = VideoDecoder()
        let decoded = expectation(description: "all frames decoded")
        decoded.expectedFulfillmentCount = 20
        let sizes = Locked<Set<String>>([])
        decoder.onDecoded = { sample in
            if let image = CMSampleBufferGetImageBuffer(sample) {
                sizes.value.insert("\(CVPixelBufferGetWidth(image))x\(CVPixelBufferGetHeight(image))")
            }
            decoded.fulfill()
        }
        var format: CMVideoFormatDescription?
        for (index, frame) in try fixtureFrames().enumerated() {
            let (sample, sets) = AnnexB.avcc(frame, codec: .av1)
            if !sets.isEmpty { format = AnnexB.formatDescription(codec: .av1, parameterSets: sets) }
            let description = try XCTUnwrap(format)
            let buffer = try XCTUnwrap(
                AnnexB.sampleBuffer(
                    sample, format: description, pts: CMTime(value: CMTimeValue(index), timescale: 30), timescale: 30))
            decoder.decode(buffer, format: description)
        }
        wait(for: [decoded], timeout: 10)
        XCTAssertEqual(sizes.value, ["640x360"])
        decoder.reset()
    }

    /// A sender of the fixture against the receiver: hello, start with video/av01, the frames cut into shards on
    /// UDP, and the decoded pictures counted.
    func testAnAV1StreamThroughTheReceiver() throws {
        try requireAV1Hardware()
        let sink = PictureCounter()
        let receiver = LuchReceive.Receiver(
            name: "Test Mac", sink: sink, port: 0, announce: false, id: UUID().uuidString)
        try receiver.start()
        defer { receiver.stop() }

        let control = try LineSocket(port: receiver.port)
        defer { control.close() }
        // The welcome reads this Mac's screen on the main thread: wait for it off the main thread.
        let welcome = Locked<[String: Any]?>(nil)
        let ready = Locked<[String: Any]?>(nil)
        let done = expectation(description: "ready")
        DispatchQueue.global().async {
            control.send(["t": "hello", "v": 0, "name": "AV1 test", "id": UUID().uuidString])
            welcome.value = control.read(type: "welcome")
            control.send([
                "t": "start", "mode": "mirror",
                "video": ["codec": "video/av01", "width": 640, "height": 360, "fps": 30],
            ])
            ready.value = control.read(type: "ready")
            done.fulfill()
        }
        let until = Date().addingTimeInterval(10)
        while ready.value == nil, Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        wait(for: [done], timeout: 1)
        XCTAssertTrue((welcome.value?["decoders"] as? [String] ?? []).contains("video/av01"))
        let port = try XCTUnwrap(ready.value?["video_port"] as? Int)

        let frames = try fixtureFrames()
        let udp = socket(AF_INET, SOCK_DGRAM, 0)
        defer { Darwin.close(udp) }
        var to = sockaddr_in()
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = UInt16(port).bigEndian
        to.sin_addr.s_addr = inet_addr("127.0.0.1")
        for (seq, frame) in frames.enumerated() {
            for datagram in shards(frame, seq: UInt32(seq), idr: seq == 0) {
                _ = datagram.withUnsafeBytes { raw in
                    withUnsafePointer(to: &to) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(udp, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
            Thread.sleep(forTimeInterval: 1.0 / 30)
        }
        let deadline = Date().addingTimeInterval(5)
        while sink.count < frames.count, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(sink.count, frames.count, "every frame decoded and handed to the picture")
        XCTAssertEqual(sink.seen, ["640x360"])
    }

    /// PROTOCOL.md 4: a 24-byte header, then up to 1376 bytes of the frame.
    private func shards(_ frame: [UInt8], seq: UInt32, idr: Bool) -> [[UInt8]] {
        let size = 1376
        let count = max(1, (frame.count + size - 1) / size)
        func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        func be32(_ v: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(v >> $0 & 0xFF) } }
        return (0..<count).map { index in
            var packet: [UInt8] = [1, idr ? 1 : 0]
            packet += be16(index) + be16(count) + be16(0) + be32(seq) + be32(seq * 33_333)
            packet += be32(UInt32(frame.count)) + be16(0) + be16(0)
            packet += frame[(index * size)..<min(frame.count, (index + 1) * size)]
            return packet
        }
    }
}

/// Counts the decoded pictures and their sizes.
private final class PictureCounter: VideoSink, @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var sizes: Set<String> = []

    var count: Int { lock.withLock { frames } }
    var seen: Set<String> { lock.withLock { sizes } }

    func enqueue(_ sample: CMSampleBuffer) {
        var size = ""
        if let image = CMSampleBufferGetImageBuffer(sample) {
            size = "\(CVPixelBufferGetWidth(image))x\(CVPixelBufferGetHeight(image))"
        }
        lock.withLock {
            frames += 1
            if !size.isEmpty { sizes.insert(size) }
        }
    }

    func flush() {}
}

/// The control channel from the sender's side: JSON lines over TCP.
private final class LineSocket: @unchecked Sendable {
    private let fd: Int32
    private var pending = Data()

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    func send(_ object: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: object) else { return }
        line.append(0x0A)
        _ = line.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    /// The next message of this type; nil when the connection ends first.
    func read(type: String) -> [String: Any]? {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                pending.removeSubrange(pending.startIndex...newline)
                if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                    object["t"] as? String == type
                {
                    return object
                }
            }
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { return nil }
            pending.append(contentsOf: buffer[0..<n])
        }
    }

    func close() { Darwin.close(fd) }
}

/// A value two threads share in a test.
private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ v: T) { stored = v }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
