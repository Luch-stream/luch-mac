// The receiving half of a mirror session: two UDP sockets, shard reassembly, and one sample buffer per
// access unit. The display layer does the decoding.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
import LuchProto

public protocol VideoSink: AnyObject {
    func enqueue(_ sample: CMSampleBuffer)
    /// The picture is broken: flush and wait for a keyframe.
    func flush()
}

/// Its reader thread and the control server both hold it; the socket and the decoder are the only
/// shared state and they are touched in one order.
public final class VideoSession: @unchecked Sendable {
    public let videoPort: UInt16
    public let audioPort: UInt16
    public private(set) var decoderName = "VideoToolbox"

    public var onNeedsKeyframe: (() -> Void)?

    private let sink: VideoSink
    private let width: Int
    private let height: Int
    private let fps: Int
    private let codec: AnnexB.Codec
    /// The session's media key (a TLS sender's, PROTOCOL.md 4): every frame is opened with it before anything in it
    /// counts. Nil: plain media, from the plain port.
    private let seal: MediaSeal?
    /// The header of the frame being put together, for its seal.
    private var frameHeader: [UInt8] = []
    /// The MIME type this session decodes, for the benchmark memory.
    public var codecMime: String { codec.mime }

    private var videoFD: Int32 = -1
    private var audioFD: Int32 = -1
    /// The sender's address (network order): datagrams from anywhere else are dropped; 0 takes any.
    private let peer: in_addr_t
    private let peerText: String?
    /// Where the video comes from (the sender's address and port): the receiver's input goes back there, from this
    /// socket, as the answer of the flow the sender opened (PROTOCOL.md 4i).
    private var source: sockaddr_in?
    private var running = true

    private let decoder = VideoDecoder()
    private var format: CMVideoFormatDescription?
    private var lastParameterSets: [[UInt8]] = []
    private var needKeyframe = true
    /// When the keyframe was last asked for: one that got lost on the way is asked for again.
    private var askedKeyframeAt: UInt64 = 0
    /// The number of the last frame whose first datagram came. A frame whose first datagram is lost never starts: its
    /// other datagrams are dropped as another frame's, and only the gap in the numbers tells it was there.
    private var lastSeq: UInt32?
    /// Set by the decoder's thread when a frame did not decode; the reader thread acts on it.
    private var decodeFailed = false

    private var buffer: [UInt8] = []
    private var frameSeq: UInt32 = 0
    private var frameLen = 0
    private var expectedShards = 0
    private var gotShards = 0
    private var frameIsIDR = false
    private var frameStart: UInt64 = 0

    private let lock = NSLock()
    private var framesIn = 0
    private var lostCount = 0
    private var droppedCount = 0
    private var decodeMsSum: Double = 0
    private var decodeSamples = 0
    /// Datagrams that reached the video socket (any kind) and sound packets taken, for the end's line.
    private var datagrams = 0
    private var soundPackets = 0
    /// Whether a datagram from the sender came (the first is logged and tells the judge).
    private var sawVideo = false
    private var completed = 0

    /// The session's start, ms of uptime: the judge of a missing picture counts from it.
    public let startedAt = uptimeMs()
    /// Sound and no picture (PROTOCOL.md 4, "When sound comes and no picture"): whether to say so, and why.
    public let noPicture: NoPicture
    /// False for a sound-only session: no picture is to come, nothing is said of it.
    public var judgesPicture = true
    /// Sound packets counted when `takeHeard` last looked, and whether a `sender_stats` came since.
    private var soundSeen = 0
    private var statsSince = false
    /// The sender's latest `sender_stats` (its fps and capture as it sent them), for the log's line.
    private var latestStats: (fps: Any?, capture: Any?)?

    public init(
        width: Int, height: Int, fps: Int, codec: AnnexB.Codec, sink: VideoSink, seal: MediaSeal? = nil,
        peer: String? = nil
    ) throws {
        self.seal = seal
        self.peerText = peer
        self.peer = peer.flatMap(AudioInput.ipv4) ?? 0
        self.width = width
        self.height = height
        self.fps = fps
        self.codec = codec
        self.sink = sink
        self.noPicture = NoPicture(start: startedAt)
        let video = try VideoSession.openSocket()
        // DSCP EF and the voice service type (Wi-Fi's voice queue) for what goes back on it: the receiver's input.
        NetClass.mark(video.fd, dscp: 46)
        self.videoFD = video.fd
        self.videoPort = video.port
        let audio = try Self.openSocket()
        self.audioFD = audio.fd
        self.audioPort = audio.port
        decoder.onDecoded = { [weak self] image in self?.sink.enqueue(image) }
        decoder.onDecodeError = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.decodeFailed = true
            self.lock.unlock()
        }
        decoder.onDecodeTime = { [weak self] ms in
            guard let self, ms >= 0 else { return }
            self.lock.lock()
            self.decodeMsSum += ms
            self.decodeSamples += 1
            self.lock.unlock()
        }
    }

    public struct Stats {
        public var decodeMs: Double
        public var fps: Double
        public var lost: Int
        public var dropped: Int
        public var decoder: String
    }

    /// Counters for the last second, then reset, so the sender sees the live picture.
    public func takeStats() -> Stats {
        lock.lock()
        let frames = framesIn
        let sum = decodeMsSum
        let samples = decodeSamples
        let lost = lostCount
        let dropped = droppedCount
        framesIn = 0
        lostCount = 0
        droppedCount = 0
        decodeMsSum = 0
        decodeSamples = 0
        lock.unlock()
        let ms = samples > 0 ? sum / Double(samples) : 0
        return Stats(decodeMs: ms, fps: Double(frames), lost: lost, dropped: dropped, decoder: decoderName)
    }

    public func start() {
        askKeyframe()  // the sender should start with an IDR
        Thread.detachNewThread { [weak self] in self?.readLoop() }
    }

    public func stop() {
        running = false
        decoder.reset()
        if videoFD >= 0 {
            close(videoFD)
            videoFD = -1
        }
        if let audio = takeAudioFD() { close(audio) }
    }

    /// A datagram back to the sender on the video flow (the receiver's input); false before any video came, or when
    /// it did not go out.
    @discardableResult
    public func sendBack(_ bytes: [UInt8]) -> Bool {
        lock.lock()
        let to = source
        let fd = videoFD
        lock.unlock()
        guard var to, fd >= 0 else { return false }
        let n = withUnsafePointer(to: &to) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return n == bytes.count
    }

    /// The session's sound, for its sink: the socket, from the sender only, opened with the session's key. Handed
    /// over once; the sink's `AudioInput` then closes it.
    public func audioInput() -> AudioInput? {
        takeAudioFD().map {
            let input = AudioInput(fd: $0, seal: seal, peer: peerText)
            input.onPacket = { [weak self] in self?.heardSound() }
            return input
        }
    }

    /// A sound packet came: counted, and the first one tells the judge.
    private func heardSound() {
        let first = lock.withLock {
            soundPackets += 1
            return soundPackets == 1
        }
        if first { noPicture.audio(uptimeMs()) }
    }

    /// The sender's `sender_stats`: its fps and capture go to the judge.
    public func senderStats(_ message: [String: Any]) {
        let fps = message["fps"] as? NSNumber
        lock.withLock {
            latestStats = (message["fps"], message["capture"])
            statsSince = true
        }
        noPicture.senderStats(fps: fps?.doubleValue, capture: message["capture"] as? String)
    }

    /// Whether sound or a `sender_stats` came since the last look: the sender is there though no picture comes.
    public func takeHeard() -> Bool {
        lock.withLock {
            defer {
                soundSeen = soundPackets
                statsSince = false
            }
            return soundPackets > soundSeen || statsSince
        }
    }

    /// The video datagrams and sound packets so far.
    public var counts: (datagrams: Int, sound: Int) { lock.withLock { (datagrams, soundPackets) } }

    /// The frames that came whole and went to the decoder.
    public var framesTotal: Int { lock.withLock { completed } }

    /// The log's line for a verdict of the judge (PROTOCOL.md 4), as luch-android writes it.
    public func noPictureLine(_ why: NoPicture.Why, now: Int64) -> String {
        let (c, stats) = lock.withLock { ((datagrams, soundPackets), latestStats) }
        return NoPicture.line(
            why, seconds: (now - startedAt) / 1000, sound: c.1, datagrams: c.0,
            stats: stats.map { (NoPicture.wireText($0.fps), $0.capture.map(NoPicture.wireText)) })
    }

    private func takeAudioFD() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard audioFD >= 0 else { return nil }
        let fd = audioFD
        audioFD = -1
        return fd
    }

    // MARK: - sockets

    private static func openSocket() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var size: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        // Fixed ports, as the Linux receiver does, so a firewall can be opened for them; the
        // numbers are a preference, an ephemeral port is still the fallback.
        var ports: [UInt16] = [0]
        if ProcessInfo.processInfo.environment["LUCH_FIXED_MEDIA_PORTS"] == "1" {
            ports = [47802, 47803, 0]
        }
        var bound: Int32 = -1
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_ANY
        for port in ports {
            addr.sin_port = port.bigEndian
            bound = withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound == 0 { break }
        }
        guard bound == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }
        return (fd, actual.sin_port.bigEndian)
    }

    // MARK: - receive

    private func readLoop() {
        var datagram = [UInt8](repeating: 0, count: 64 * 1024)
        while running, videoFD >= 0 {
            var from = sockaddr_in()
            // One from another address is counted (as Android counts any datagram that reaches the socket) and
            // dropped unread.
            let n = MediaSource.receive(
                videoFD, &datagram, from: peer, source: &from,
                dropped: { [weak self] in self?.lock.withLock { self?.datagrams += 1 } })
            if n > 0, from.sin_port != 0 {
                lock.lock()
                source = from
                lock.unlock()
            }
            if n <= 0 {
                if !running { break }
                continue
            }
            if lock.withLock({ () -> Bool in
                datagrams += 1
                defer { sawVideo = true }
                return !sawVideo
            }) {
                firstVideo(from)
            }
            handle(datagram, count: n)
        }
    }

    /// The first video datagram: the log says how long after the start, and late when no picture was said.
    private func firstVideo(_ from: sockaddr_in) {
        let now = uptimeMs()
        let late = noPicture.video(now)
        var a = from.sin_addr
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a, &text, socklen_t(INET_ADDRSTRLEN))
        let address = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        log(
            "viewer: "
                + NoPicture.videoLine(
                    address: address, port: Int(UInt16(bigEndian: from.sin_port)),
                    ms: now - startedAt, late: late != nil))
    }

    private func handle(_ bytes: [UInt8], count: Int) {
        guard count > Proto.headerSize else { return }
        guard bytes[0] == MediaKind.video.rawValue else { return }
        let flags = PacketFlags(rawValue: bytes[1])
        let shard = Int(bytes.be16(2))
        let shards = Int(bytes.be16(4))
        let seq = bytes.be32(8)
        let length = Int(bytes.be32(16))
        let payload = bytes[Proto.headerSize..<count]

        if shard == 0 {
            if !buffer.isEmpty {
                incomplete()
            } else if Self.skipped(after: lastSeq, seq) {
                lost()  // a whole frame never came, so the next ones decode against a picture we do not have
            }
            lastSeq = seq
            frameHeader = Array(bytes[0..<Proto.headerSize])
            buffer = Array(payload)
            frameSeq = seq
            frameLen = length
            expectedShards = max(1, shards)
            gotShards = 1
            frameIsIDR = flags.contains(.idr)
            frameStart = DispatchTime.now().uptimeNanoseconds
        } else if !buffer.isEmpty, seq == frameSeq {
            buffer.append(contentsOf: payload)
            gotShards += 1
        } else {
            return
        }
        if !buffer.isEmpty, gotShards >= expectedShards || buffer.count >= frameLen {
            complete()
        }
    }

    private func incomplete() {
        buffer = []
        lost()
    }

    /// A frame is missing: what follows it cannot decode until the next keyframe, so flush and ask for one.
    private func lost() {
        lock.lock()
        lostCount += 1
        lock.unlock()
        if !needKeyframe {
            needKeyframe = true
            sink.flush()
            askKeyframe()
        }
    }

    private func askKeyframe() {
        askedKeyframeAt = DispatchTime.now().uptimeNanoseconds
        onNeedsKeyframe?()
    }

    /// Whether frame `seq` skips over at least one frame after `previous` (the numbers wrap at 2^32).
    public static func skipped(after previous: UInt32?, _ seq: UInt32) -> Bool {
        guard let previous else { return false }
        let ahead = seq &- previous
        return ahead > 1 && ahead < 1 << 31
    }

    private func complete() {
        var data = buffer
        buffer = []
        // The frame is its shards joined and cut to its length (PROTOCOL.md 4); a sealed one opens, or it is lost.
        if frameLen > 0, data.count > frameLen { data.removeLast(data.count - frameLen) }
        if let seal {
            guard let plain = seal.open(header: frameHeader, sealed: data) else {
                lost()
                return
            }
            data = plain
        }
        let isIDR = frameIsIDR
        let started = frameStart
        lock.lock()
        let failed = decodeFailed
        decodeFailed = false
        lock.unlock()
        if failed {
            lost()
        }
        if needKeyframe && !isIDR {
            lock.lock()
            droppedCount += 1
            lock.unlock()
            // The keyframe asked for may have been lost too: ask again rather than wait for good.
            if DispatchTime.now().uptimeNanoseconds - askedKeyframeAt > 1_000_000_000 {
                askKeyframe()
            }
            return
        }
        let (sample, sets) = AnnexB.avcc(data, codec: codec)
        if !sets.isEmpty, sets != lastParameterSets {
            if let description = AnnexB.formatDescription(codec: codec, parameterSets: sets) {
                format = description
                lastParameterSets = sets
            }
        }
        guard let format,
            let sampleBuffer = AnnexB.sampleBuffer(
                sample, format: format,
                pts: CMTime(
                    value: CMTimeValue(DispatchTime.now().uptimeNanoseconds / 1000),
                    timescale: 1_000_000),
                timescale: CMTimeScale(max(1, fps)))
        else {
            lock.lock()
            droppedCount += 1
            lock.unlock()
            return
        }
        decoder.decode(sampleBuffer, format: format)
        needKeyframe = false
        lock.lock()
        completed += 1
        framesIn += 1
        lock.unlock()
    }
}

/// Milliseconds of uptime: the clock of a session's start and of the judge of a missing picture.
public func uptimeMs() -> Int64 {
    Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
}

extension Array where Element == UInt8 {
    public func be16(_ offset: Int) -> UInt16 {
        (UInt16(self[offset]) << 8) | UInt16(self[offset + 1])
    }

    public func be32(_ offset: Int) -> UInt32 {
        (UInt32(self[offset]) << 24) | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8) | UInt32(self[offset + 3])
    }
}
