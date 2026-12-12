// Several receivers in step (PROTOCOL.md 4k): one capture and one encode, sent to every member on its own sockets
// with the playout delay D in each packet; each member gets the streams of its role, its clock requests are answered,
// and D follows what the members report, chosen by SyncPolicy as luchd chooses it. Members join and leave while it
// plays, as luchd's: one that joins starts at the next keyframe and OpusHead, at the group's D; the last one out
// ends the group. This Mac's own speakers can play along (ThisMac.swift): a speaker attached to the group, with its
// need in D and its own correction.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
import LuchMedia
import LuchNet
import LuchProto

/// The last second's numbers of a group, in luchd's shape: the sender's own (`sender`), the first member's
/// (`receiver`), the estimated delay (`estMs`) and the group block (`group`).
public struct GroupStats: Sendable, Equatable {
    public var sender: SenderStatsPayload
    public var receiver: StatsPayload
    public var estMs: Double
    public var group: GroupBlock
    public init(sender: SenderStatsPayload = SenderStatsPayload(), receiver: StatsPayload = StatsPayload(),
                estMs: Double = 0, group: GroupBlock = GroupBlock()) {
        self.sender = sender
        self.receiver = receiver
        self.estMs = estMs
        self.group = group
    }
}

/// What the group plays and how far apart its members are, as `group` in luchd's stats.
public struct GroupBlock: Sendable, Equatable {
    public var id: String
    public var mode: String
    public var soundOnly: Bool
    public var videoMs: Double
    public var audioMs: Double
    public var members: [GroupMemberStats]
    /// This Mac's own speakers while they play along (`this_mac` in the local API's stats): their output's numbers.
    public var thisMac: [String: JSONValue]?
    public init(id: String = "", mode: String = "", soundOnly: Bool = false, videoMs: Double = 0,
                audioMs: Double = 0, members: [GroupMemberStats] = [], thisMac: [String: JSONValue]? = nil) {
        self.id = id
        self.mode = mode
        self.soundOnly = soundOnly
        self.videoMs = videoMs
        self.audioMs = audioMs
        self.members = members
        self.thisMac = thisMac
    }
}

/// One member of a group, as `group.members` in luchd's stats.
public struct GroupMemberStats: Sendable, Equatable {
    public var id: String
    public var name: String
    public var role: String
    public var present: Bool
    public var needMs: Double?
    public var videoPtsMs: Double?
    public var route: String?
    public var offsetMs: Double
    public init(id: String = "", name: String = "", role: String = "", present: Bool = false,
                needMs: Double? = nil, videoPtsMs: Double? = nil, route: String? = nil, offsetMs: Double = 0) {
        self.id = id
        self.name = name
        self.role = role
        self.present = present
        self.needMs = needMs
        self.videoPtsMs = videoPtsMs
        self.route = route
        self.offsetMs = offsetMs
    }
}

/// A receiver of a group and what it presents.
public struct GroupMember {
    public var receiver: Receiver
    public var role: GroupRole

    public init(_ receiver: Receiver, role: GroupRole) {
        self.receiver = receiver
        self.role = role
    }
}

/// `@unchecked Sendable`: every mutable field is read and written under `lock`.
public final class GroupSession: @unchecked Sendable {
    /// What the group is about: the picture's latency (interactive) or one delay for all (watching).
    public let mode: SyncMode
    /// The Mac's sound only, every member a speaker; else the screen and its sound.
    public let soundOnly: Bool
    public let id = UUID().uuidString
    /// Each member's receiver id, those playing now, in the order they came.
    public var receiverIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return parts.filter(\.present).map(\.receiver.id)
    }
    public var onStats: ((GroupStats) -> Void)?
    /// The session ended on its own (the last member left, capture failed).
    public var onStopped: ((String) -> Void)?
    /// A member's person is asked to Allow this Mac (PROTOCOL.md 3a).
    public var onWaitingForAllow: ((String) -> Void)?
    /// A member's other messages, with its receiver id: a calibration's probe_done or error.
    public var onMessage: ((String, Message) async -> Void)?
    /// What a member shows (PROTOCOL.md 4o) when it moved, with its receiver id: its welcome's show, then every
    /// show_state, as Engine's onShow; nil when the member's part ended here (left, removed, the group stopped), so
    /// what it said is forgotten as a single session's end forgets it. Called on the group's tasks.
    public var onShow: ((String, TVShowing?) -> Void)?
    /// The attached speaker (this Mac) gave up by itself, and why: the group plays on without it.
    public var onSpeakerEnded: ((String) -> Void)?

    /// Picture tolerance and the watching floor, as luchd's.
    static let toleranceMs = 20.0
    static let floorMs = 150.0

    private let options: MirrorOptions
    private let store: SyncStore
    private let timeline = UInt32.random(in: 0...UInt32.max)
    private var parts: [Part]
    private let lock = NSLock()
    private var policy: SyncPolicy
    private var started = Date()
    private var d = (video: 0.0, audio: 0.0)
    private var pending: [(Int, Double)] = []
    private var last = GroupStats()
    private var running = false
    private var stopping = false

    private var plan: CodecPlan?
    /// The one format the group's sound goes in (SoundFormat.agree), nil for none: every speaker gets the same packets.
    private var sound: String?
    /// Every member with sound reads copies of earlier frames (`hw.audio_red`): agreed on as the format is.
    private var redundant = false
    private var encoder: VideoEncoder?
    private var audio: OpusAudio?
    private var capture: ScreenCapture?
    private var timers: [DispatchSourceTimer] = []
    /// The clock responders on each member's sockets, by member.
    private var clocks: [(part: Part, clock: ClockResponder)] = []
    private let wantIDR = Flag()
    private let needHead = Flag()
    private var lastAU: (data: Data, flags: PacketFlags, hostLat: UInt16)?
    private var lastSentAt = Date.distantPast
    /// The pts clock's zero: every pts and every clock reply of the session counts from it, on the host clock.
    private var base = CMClockGetTime(CMClockGetHostTimeClock())
    private var lastFrames: UInt64 = 0
    private var lastBytes: UInt64 = 0
    private var lastLatency: UInt64 = 0
    /// This Mac's own speakers playing along, and their correction for the output they play to.
    private var speaker: GroupSpeaker?
    private var speakerOffset = 0.0

    /// One member: its connection, its sockets and what it reported.
    private final class Part {
        /// At the address its control connection was made to, once made.
        var receiver: Receiver
        let role: GroupRole
        var control: AsyncControlChannel?
        /// The member's events, one task for its channel.
        var events: Task<Void, Never>?
        var caps: ReceiverCaps?
        var video: UdpSender?
        var audio: UdpSender?
        var report = SyncReport()
        var stats = StatsPayload()
        var present = true
        /// It joined a running group: no picture before an IDR, no sound before an OpusHead.
        var waitVideo = false
        var waitAudio = false
        /// The correction in use and the route it was chosen for.
        var offset: (ms: Double, route: String?)
        /// What it shows, as its connection hears it (PROTOCOL.md 4o).
        var show = TVShowing()
        /// Its part ended and what it showed was forgotten: nothing it says later brings it back.
        var forgotten = false

        init(_ m: GroupMember, offset: Double) {
            receiver = m.receiver
            role = m.role
            self.offset = (offset, nil)
        }
    }

    public init(members: [GroupMember], mode: SyncMode, soundOnly: Bool, options: MirrorOptions,
                store: SyncStore = .shared) {
        self.mode = mode
        self.soundOnly = soundOnly
        self.options = options
        self.store = store
        // Sound only: every member is a speaker, whatever was asked.
        parts = members.map { Part(soundOnly ? GroupMember($0.receiver, role: .audio) : $0,
                                   offset: store.currentOffset($0.receiver.id)) }
        policy = SyncPolicy(mode: mode, toleranceMs: Self.toleranceMs, floorMs: Self.floorMs)
    }

    // MARK: - lifecycle

    /// Connects to every member, starts each with its part of the group, then capture and the streams. Returns once
    /// all are playing or one refused (then none plays).
    public func start() async throws {
        guard parts.count >= 2 else { throw EngineError.refused("two or more receivers, one role each") }
        guard Set(parts.map(\.receiver.id)).count == parts.count else {
            throw EngineError.refused("a receiver is in the group twice")
        }
        if !soundOnly && !parts[0].role.video {
            throw EngineError.refused("the first receiver shows the picture: role video or both")
        }
        do {
            try await connectAll()
            try await startAll()
        } catch {
            for p in parts {
                await p.control?.send(.stop(StopPayload()))
                await p.control?.bye()
            }
            for k in locked(lock, { parts.indices.filter { parts[$0].control != nil } }) { forgetShow(k) }
            throw error
        }
        running = true
        startTimers()
        do {
            try await startMedia()
        } catch {
            await stop(reason: "capture: \(error.localizedDescription)")
            throw error
        }
        log("group: \(parts.map { "\($0.receiver.name) (\($0.role.rawValue))" }.joined(separator: ", ")), " +
            "\(mode.wire)\(soundOnly ? ", sound only" : "")")
    }

    public func stop(reason: String) async {
        let wasRunning = locked(lock) { () -> Bool in
            guard running, !stopping else { return false }
            stopping = true
            return true
        }
        guard wasRunning else { return }
        log("group: finishing: \(reason)")
        for k in locked(lock, { parts.indices.filter { parts[$0].control != nil } }) { forgetShow(k) }
        for p in parts {
            await p.control?.send(.stop(StopPayload()))
            await p.control?.bye()
        }
        timers.forEach { $0.cancel() }
        timers = []
        await capture?.stop()
        // The responders' threads end and let their senders go; the senders themselves go with the group (other
        // threads read a member's senders without the lock).
        let done = locked(lock) { () -> [ClockResponder] in
            let c = clocks.map(\.clock)
            clocks = []
            return c
        }
        done.forEach { $0.stop() }
        let speaker = locked(lock) { () -> GroupSpeaker? in
            running = false
            let speaker = self.speaker
            self.speaker = nil
            return speaker
        }
        speaker?.stop()
        onStopped?(reason)
    }

    /// A member's own correction, at once (`luchctl offset`, the slider); false when it is not in this group.
    @discardableResult
    public func setOffset(_ ms: Double, for receiverID: String) async -> Bool {
        let (part, speaker, at) = locked(lock) { () -> (Part?, GroupSpeaker?, Double) in
            if let s = self.speaker, s.id == receiverID {
                speakerOffset = ms
                return (nil, s, speakerDelay())
            }
            guard let p = parts.first(where: { $0.receiver.id == receiverID && $0.present }) else { return (nil, nil, 0) }
            p.offset.ms = ms
            return (p, nil, 0)
        }
        if let speaker {
            speaker.setDelay(ms: at)
            return true
        }
        guard let part else { return false }
        await part.control?.send(.offset(OffsetPayload(ms: ms)))
        return true
    }

    /// Sends a control message to one member (the latency lab's flag); false when it is not in this group.
    @discardableResult
    public func send(_ message: Message, to receiverID: String) async -> Bool {
        let (part, s) = locked(lock) {
            (parts.first { $0.present && $0.receiver.id == receiverID }, speaker?.id == receiverID ? speaker : nil)
        }
        if let s {
            // This Mac answers a calibration's probe as a receiver does; nothing else is for it.
            guard case let .probe(probe) = message else { return false }
            s.probe(probe, clockZero: clockZero) { [weak self] answer in
                Task { await self?.onMessage?(receiverID, answer) }
            }
            return true
        }
        guard let c = part?.control else { return false }
        return await c.send(message)
    }

    /// The last second's numbers in luchd's shape: `sender`, `receiver` (the first member's), `est_ms` and `group`
    /// (`d_video_ms`, `d_audio_ms`, `members`).
    public var stats: GroupStats {
        locked(lock) { last }
    }

    /// The members still playing, with their roles.
    public var members: [GroupMember] {
        lock.lock()
        defer { lock.unlock() }
        return parts.filter(\.present).map { GroupMember($0.receiver, role: $0.role) }
    }

    /// Who plays the sound, with their names: the receivers of role audio or both, then this Mac when it plays along.
    public var sounding: [(id: String, name: String)] {
        lock.lock()
        defer { lock.unlock() }
        var all = parts.filter { $0.present && $0.role.audio }.map { ($0.receiver.id, $0.receiver.name) }
        if let s = speaker { all.append((s.id, s.name)) }
        return all
    }

    // MARK: - this Mac's own speakers

    /// The speaker playing along, if any.
    public var attached: GroupSpeaker? {
        lock.lock()
        defer { lock.unlock() }
        return speaker
    }

    /// This Mac's speakers play along from now on, at the group's D plus their correction for the output they play
    /// to (kept as a receiver's per route). A speaker already attached is stopped, and so is this one when the group
    /// has ended.
    public func attach(_ s: GroupSpeaker) {
        lock.lock()
        // A group that has ended (or is ending) takes no one: the speaker is let go at once.
        guard running, !stopping else {
            lock.unlock()
            s.stop()
            return
        }
        let old = speaker
        speaker = s
        lock.unlock()
        if let old, old !== s { old.stop() }
        speakerRouteChanged()
        log("group: \(s.name) plays along on \(s.route)")
    }

    /// Takes the speaker out and stops it: the Mac plays at once again.
    @discardableResult
    public func detach() -> GroupSpeaker? {
        lock.lock()
        let s = speaker
        speaker = nil
        lock.unlock()
        s?.stop()
        if let s { log("group: \(s.name) plays at once again") }
        return s
    }

    /// The speaker's output changed (another device became the default): its correction for that one.
    public func speakerRouteChanged() {
        lock.lock()
        guard let s = speaker else { lock.unlock(); return }
        let route = s.route
        if store.route(s.id) != route { store.rememberRoute(route, for: s.id) }
        speakerOffset = store.offset(Sync.offsetKey(s.id, route: route)) ?? 0
        let at = speakerDelay()
        lock.unlock()
        s.setDelay(ms: at)
    }

    /// Where the speaker plays: D (the sound's) plus its correction, never sooner than it can. Under the lock.
    private func speakerDelay() -> Double {
        let need = min(speaker?.needMs ?? 0, ThisMac.needCapMs)
        return max(d.audio + speakerOffset, need)
    }

    /// The pts clock's zero on the host clock, in seconds: pts µs p is host time clockZero + p / 1e6.
    public var clockZero: Double { CMTimeGetSeconds(base) }

    /// D now, in ms: the picture's and the sound's.
    public var delay: (video: Double, audio: Double) {
        lock.lock()
        defer { lock.unlock() }
        return d
    }

    // MARK: - start

    private func connectAll() async throws {
        for (k, p) in parts.enumerated() { try await connect(p, k) }
    }

    /// Opens member `k`'s control channel and checks it can play its part.
    private func connect(_ p: Part, _ k: Int) async throws {
        let identity = senderIdentity()
        let r = p.receiver
        // Each member over TLS and paired when it offers that (Connector), asked for its code as any connection is.
        let c = try await Connector.shared.open(r, hello: HelloPayload(app: Proto.app, id: identity.id,
                                                                      name: identity.name, v: Int(Proto.version),
                                                                      want: ["mirror", "reports", "show"]))
        let ctl = c.channel
        p.control = ctl
        // The media goes where the control connection was made (of all its addresses, the first that answered).
        p.receiver = c.receiver
        // "show": the TV pushes what it shows (PROTOCOL.md 4o) only to a connection that asks; its welcome says it now.
        noteShow(k) { $0.apply(welcome: c.welcome.dictionary.jsonObject) }
        let stream = await ctl.eventStream()
        p.events = Task { [weak self] in
            for await event in stream { await self?.handle(k, event) }
        }
        guard let caps = ReceiverCaps(welcome: c.welcome) else { throw EngineError.noWelcome }
        p.caps = caps
        guard caps.canSync else { throw EngineError.refused("\(r.name) cannot play in step yet: update it") }
        if p.role.audio && (soundOnly || k > 0) && caps.audioCodec == nil {
            throw EngineError.refused("\(r.name) cannot play this Mac's sound (no Opus or PCM)")
        }
        if soundOnly && !caps.modes.contains("audio") {
            throw EngineError.refused("\(r.name) cannot play sound only yet: update it")
        }
    }

    /// The group's picture, one stream for every member that shows it (`members`, the first leads): the first
    /// member's plan, in H.264 when another cannot decode its codec; at the smallest size any member's own plan in
    /// that codec has (each member's screen, real mode and decoder: PROTOCOL.md 5), as luch-win's group does.
    public static func planPicture(members: [ReceiverCaps], firstID: String?, options: MirrorOptions) -> CodecPlan? {
        guard let caps = members.first else { return nil }
        var o = options
        var plan = CodecPlanner.plan(caps: caps, receiverID: firstID, options: o)
        if members.contains(where: { !$0.canDecode(plan.codec) }) {
            o.codec = .h264
            plan = CodecPlanner.plan(caps: caps, receiverID: firstID, options: o)
        }
        o.codec = plan.codec == .hevc ? .hevc : .h264
        for m in members.dropFirst() {
            let own = CodecPlanner.plan(caps: m, receiverID: nil, options: o)
            guard own.codec == plan.codec, own.width * own.height < plan.width * plan.height else { continue }
            (plan.width, plan.height) = (own.width, own.height)
            plan.fps = min(plan.fps, own.fps)
            plan.reason += "; held to \(m.name)'s \(own.width)x\(own.height)"
        }
        return plan
    }

    /// The codec and size every picture member decodes (planPicture).
    private func planVideo() -> CodecPlan? {
        guard !soundOnly, parts[0].caps != nil else { return nil }
        let shown = parts.enumerated().filter { $0.offset == 0 || $0.element.role.video }.compactMap { $0.element.caps }
        return Self.planPicture(members: shown, firstID: parts[0].receiver.id, options: options)
    }

    /// The group's sound format: the person's choice for the first member with sound, when every member with sound
    /// plays it; else the first of that member's own order they all play. A speaker that plays none of it is
    /// refused in a group of sound only, else it shows the picture without sound (said in the log).
    private func agreeSound() throws {
        let speakers = parts.filter { $0.role.audio }
        guard let first = speakers.first else { return }
        let choice = store.effectiveSoundFormat(first.receiver.id)
        sound = choice.agree(speakers.map { $0.caps?.audio ?? [] })
        redundant = Self.copiesAgreed(speakers.map(\.caps), sound: sound)
        if redundant { log("group: every member reads copies of earlier frames: each sound packet carries them") }
        if let chosen = choice.codec, let sound, chosen != sound {
            log("group: not every member plays \(chosen): the sound goes in \(sound)")
        }
        for p in speakers where !(p.caps?.audio ?? []).contains(sound ?? "") {
            if soundOnly { throw EngineError.refused("\(p.receiver.name) cannot play this group's sound (\(sound ?? "none"))") }
            log("group: \(p.receiver.name) plays no \(sound ?? "sound"): no sound for it")
        }
    }

    /// Copies of earlier frames go in the group's sound packets when every member that plays its format reads them
    /// (`hw.audio_red`): the members get the same packets, as they get the same format.
    static func copiesAgreed(_ members: [ReceiverCaps?], sound: String?) -> Bool {
        guard let sound else { return false }
        let playing = members.filter { $0?.audio.contains(sound) == true }
        return !playing.isEmpty && playing.allSatisfy { $0?.audioRed == true }
    }

    private func startAll() async throws {
        plan = planVideo()
        try agreeSound()
        for (k, p) in parts.enumerated() { try await start(p, k) }
        base = CMClockGetTime(CMClockGetHostTimeClock())
        started = Date()
        for p in parts { answerClock(p) }
    }

    /// Member `k`'s start, the streams of its role and the group, and its senders once it is ready.
    private func start(_ p: Part, _ k: Int) async throws {
        guard let ctl = p.control, let caps = p.caps else { return }
        let video = p.role.video ? plan.map { plan -> StartVideoPayload in
            var video = StartVideoPayload(codec: plan.codec.rawValue, width: plan.width, height: plan.height,
                                          fps: plan.fps)
            // One picture for every TV of the group: SDR BT.709, as its encoder writes it.
            StreamColor.sdr.put(in: &video)
            return video
        } : nil
        // The first member's sound is its own choice (luchd: the mirroring target's); the others' plays as it comes.
        let audioMode = k == 0 && !soundOnly ? store.audioMode(p.receiver.id) : .on
        let wantsSound = (soundOnly || options.audio) && sound.map(caps.audio.contains) == true
        let frameMs = sound == OpusAudio.pcmCodec ? min(options.audioFrameMs, 5) : options.audioFrameMs
        let audioBlock = wantsSound
            ? audioMode.startBlock(limits: caps.limits, frameMs: frameMs, codec: sound ?? OpusAudio.opusCodec) : nil
        let start = StartMessage.make(
            video: video, audio: p.role.audio ? audioBlock : nil,
            group: StartGroup(id: id, timeline: Int(timeline), role: p.role.rawValue, mode: mode.wire,
                              tolerance_ms: Self.toleranceMs, offset_ms: p.offset.ms),
            watchDevice: options.watchDevice)
        let ready = try await startWhenAllowed(ctl, .start(start), name: p.receiver.name)
        let r = p.receiver
        // Each member's media sealed with the key of its own ready (PROTOCOL.md 4).
        let seal = try MediaSeal.key(ready: ready).flatMap { MediaSeal(key: $0) }
        if start.video != nil, let port = ready.video_port.map({ UInt16(truncatingIfNeeded: $0) }), port > 0 {
            p.video = UdpSender.open(kind: .video, ip: r.address, port: port, interfaceIndex: r.interfaceIndex,
                                     dscp: 40, seal: seal, from: ctl.localAddress)
            if p.video == nil { throw EngineError.socket }
        }
        if start.audio != nil, let port = ready.audio_port.map({ UInt16(truncatingIfNeeded: $0) }), port > 0 {
            p.audio = UdpSender.open(kind: .audio, ip: r.address, port: port, interfaceIndex: r.interfaceIndex,
                                     dscp: 48, seal: seal, from: ctl.localAddress)
            if p.audio == nil { throw EngineError.socket }
            // A member that joins later gets copies only when the group has them and it reads them.
            if redundant, caps.audioRed { p.audio?.sendCopies(frameMs: frameMs) }
        }
        log("group: \(r.name) ready (\(p.role.rawValue))")
    }

    /// A member's clock requests answered on its sockets, on the session's pts clock: the host clock from its zero.
    private func answerClock(_ p: Part) {
        let base = self.base
        let now: () -> UInt64? = {
            let us = (CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) - CMTimeGetSeconds(base)) * 1e6
            return UInt64(max(0, us))
        }
        for tx in [p.video, p.audio].compactMap({ $0 }) {
            tx.startTimeline()
            let c = ClockResponder(on: tx, now: now)
            lock.lock()
            clocks.append((p, c))
            lock.unlock()
        }
    }

    // MARK: - joining and leaving while it plays

    /// The role a receiver joining gets when none is asked for: a speaker in a group of sound only, else the picture
    /// and its sound.
    public var defaultJoinRole: GroupRole { soundOnly ? .audio : .both }

    /// Puts a receiver into the playing group: connected (paired as any connection), started with the group's
    /// timeline, it gets the current D and nothing before the next keyframe and OpusHead, which are asked for at once;
    /// D rises for everyone once if it needs more. Returns once it plays or refused.
    public func add(_ member: GroupMember) async throws {
        let r = member.receiver
        let already = locked(lock) { parts.contains(where: { $0.present && $0.receiver.id == r.id }) }
        guard (locked(lock) { running && !stopping }) else {
            throw EngineError.refused("the group has ended")
        }
        guard !already else {
            throw EngineError.refused("\(r.name) is playing already: stop it first")
        }
        if soundOnly && member.role != .audio {
            throw EngineError.refused("this group plays sound only: \(r.name) can join it as a speaker")
        }
        if member.role.audio && audio == nil { throw EngineError.refused("this group plays no sound") }
        if member.role.video && encoder == nil { throw EngineError.refused("this group plays no picture") }
        let p = Part(member, offset: store.currentOffset(r.id))
        p.present = false
        let k = locked(lock) { () -> Int in
            let k = parts.count
            parts.append(p)
            return k
        }
        do {
            try await connect(p, k)
            if soundOnly, let sound, p.caps?.audio.contains(sound) == false {
                throw EngineError.refused("\(r.name) cannot play this group's sound (\(sound))")
            }
            if member.role.video, let plan, p.caps?.canDecode(plan.codec) == false {
                throw EngineError.refused("\(r.name) cannot decode \(plan.codec == .hevc ? "HEVC" : "H.264"), " +
                                          "the picture of this group")
            }
            try await start(p, k)
        } catch {
            await p.control?.send(.stop(StopPayload()))
            await p.control?.bye()
            forgetShow(k)
            throw error
        }
        answerClock(p)
        locked(lock) {
            let d = self.d
            p.video?.setDelay(Sync.headerUnits(d.video))
            p.audio?.setDelay(Sync.headerUnits(d.audio))
            (p.waitVideo, p.waitAudio, p.present) = (p.video != nil, p.audio != nil, true)
        }
        if p.video != nil { wantIDR.set() }
        if p.audio != nil { needHead.set() }
        log("group: \(r.name) joined (\(member.role.rawValue))")
    }

    /// Takes a member out: it stops, the others play on; the last one out ends the group. Nil when it is not in the
    /// group, else whether the group ended with it.
    @discardableResult
    public func remove(_ receiverID: String) async -> Bool? {
        let (part, nowEmpty) = locked(lock) { () -> (Part?, Bool) in
            guard let p = parts.first(where: { $0.present && $0.receiver.id == receiverID }) else { return (nil, false) }
            p.present = false
            return (p, !parts.contains(where: \.present))
        }
        guard let p = part else { return nil }
        if let k = locked(lock, { parts.firstIndex { $0 === p } }) { forgetShow(k) }
        // Its clock responders (a thread on each of its sockets) end with it, not with the group.
        let gone = locked(lock) { () -> [ClockResponder] in
            let c = clocks.filter { $0.part === p }.map(\.clock)
            clocks.removeAll { $0.part === p }
            return c
        }
        gone.forEach { $0.stop() }
        await p.control?.send(.stop(StopPayload()))
        await p.control?.bye()
        log("group: \(p.receiver.name) removed")
        if nowEmpty { await stop(reason: "the last receiver left") }
        return nowEmpty
    }

    /// The video senders this frame goes to: a member that joined waits for an IDR.
    private func videoSenders(idr: Bool) -> [UdpSender] {
        lock.lock()
        defer { lock.unlock() }
        return parts.filter(\.present).compactMap { p in
            guard let tx = p.video else { return nil }
            if p.waitVideo {
                guard idr else { return nil }
                p.waitVideo = false
            }
            return tx
        }
    }

    /// The audio senders this frame goes to, and whether each gets the OpusHead first: a member that joined waits
    /// for it.
    private func audioSenders(head: Bool) -> [UdpSender] {
        lock.lock()
        defer { lock.unlock() }
        return parts.filter(\.present).compactMap { p in
            guard let tx = p.audio else { return nil }
            if p.waitAudio {
                guard head else { return nil }
                p.waitAudio = false
            }
            return tx
        }
    }

    /// As Engine's: the start again every 1.5 s while the receiver's person is asked, for a minute.
    private func startWhenAllowed(_ ctl: AsyncControlChannel, _ start: Message,
                                  name: String) async throws -> ReadyPayload {
        let until = Date().addingTimeInterval(60)
        var told = false
        while Date() < until {
            await ctl.send(start)
            guard let r = await startAnswer(ctl, within: 5) else {
                throw EngineError.refused("\(name) did not answer start")
            }
            if case let .ready(ready) = r { return ready }
            guard case let .error(e) = r else { throw EngineError.refused("\(name): refused") }
            let detail = e.detail ?? e.code ?? "refused"
            guard e.code == "not_allowed", !detail.contains("refused") else {
                throw EngineError.refused("\(name): \(detail)")
            }
            if !told {
                told = true
                onWaitingForAllow?(name)
            }
            try? await Task.sleep(for: .seconds(1.5))
            if await ctl.isClosed { throw EngineError.refused("refused on \(name)") }
        }
        throw EngineError.refused("nobody pressed Allow on \(name)")
    }

    /// The answer to a start: its ready, or an error for it. An error for something else (another connection's
    /// media_cmd refused, PROTOCOL.md 4o) is not taken for it, as CastSession's; a show_state is no answer either.
    private func startAnswer(_ ctl: AsyncControlChannel, within timeout: TimeInterval) async -> Message? {
        let until = Date().addingTimeInterval(timeout)
        while let m = await ctl.waitFor(["ready", "error"], timeout: max(0, until.timeIntervalSinceNow)) {
            if case let .error(e) = m, let about = e.for, about != "start" { continue }
            return m
        }
        return nil
    }

    // MARK: - media: one capture, one encode, a send per member

    private func live<T>(_ kind: KeyPath<Part, T?>) -> [T] {
        lock.lock()
        defer { lock.unlock() }
        return parts.filter(\.present).compactMap { $0[keyPath: kind] }
    }

    private func startMedia() async throws {
        let videos = live(\.video)
        if !videos.isEmpty, let plan {
            guard let encoder = VideoEncoder(codec: plan.codec, width: plan.width, height: plan.height, fps: plan.fps,
                                             kbps: options.videoKbps(plan), profile: options.profile) else {
                throw EngineError.encoder
            }
            self.encoder = encoder
            encoder.onPacket = { [weak self] data, idr, pts in
                guard let self else { return }
                if idr { self.needHead.set() }
                let flags: PacketFlags = idr ? .idr : []
                let hostLat = self.hostLatency(pts)
                let bytes = [UInt8](data)
                for tx in self.videoSenders(idr: idr) {
                    tx.send(frame: bytes, flags: flags, ptsUS: self.relativeUS(pts), hostLat: hostLat)
                }
                self.lastAU = (data, flags, hostLat)
                self.lastSentAt = Date()
            }
        }
        if !live(\.audio).isEmpty {
            guard let audio = OpusAudio(bitrate: options.audioBps, frameMs: options.audioFrameMs,
                                        pcm: sound == OpusAudio.pcmCodec) else {
                throw EngineError.socket
            }
            self.audio = audio
            needHead.set()
            // `audio` weakly: the encoder holds this closure, and a strong reference kept every session's encoder.
            audio.onPacket = { [weak self, weak audio] data, pts in
                guard let self, let audio else { return }
                let head = self.needHead.take()
                let bytes = [UInt8](data)
                for tx in self.audioSenders(head: head) {
                    if head && audio.needsHead {
                        tx.send(frame: [UInt8](audio.head), flags: .config, ptsUS: self.relativeUS(pts), hostLat: 0)
                    }
                    tx.send(frame: bytes, flags: [], ptsUS: self.relativeUS(pts), hostLat: self.hostLatency(pts))
                }
            }
        }
        if options.synthetic {
            startSynthetic()
            return
        }
        let capture = ScreenCapture()
        self.capture = capture
        capture.onFrame = { [weak self] buffer, pts in
            guard let self, let encoder = self.encoder else { return }
            WarmFilter.apply(buffer, strength: self.options.warmth)
            encoder.encode(buffer, pts: pts, forceIDR: self.wantIDR.take())
        }
        capture.onAudio = { [weak self] sample in self?.audio?.push(sample) }
        capture.onStop = { [weak self] why in Task { await self?.stop(reason: "capture: \(why)") } }
        // ScreenCaptureKit hands out sound only from a screen stream; for sound only it is a tiny one, unused.
        let size = plan.map { (w: $0.width, h: $0.height, fps: $0.fps) } ?? (w: 64, h: 36, fps: 1)
        let withAudio = audio != nil
        try await capture.start(displayIndex: options.display, width: size.w, height: size.h, fps: size.fps,
                                audio: withAudio, fit: options.fit)
    }

    /// Test frames or silence at the real pace, without capture: the whole path runs and nothing is seen or heard.
    private func startSynthetic() {
        let queue = DispatchQueue(label: "luch.group.synthetic", qos: .userInteractive)
        if let audio {
            let ms = options.audioFrameMs
            let silence = [Float](repeating: 0, count: 48 * ms * 2)
            timers.append(repeating(.milliseconds(ms), on: queue) {
                audio.emit(silence, pts: CMClockGetTime(CMClockGetHostTimeClock()))
            })
        }
        if let encoder, let plan {
            var index = 0
            timers.append(repeating(.nanoseconds(1_000_000_000 / plan.fps), on: queue) { [weak self] in
                guard let self, let frame = SyntheticFrame.make(width: plan.width, height: plan.height, index: index) else {
                    return
                }
                index += 1
                encoder.encode(frame, pts: CMClockGetTime(CMClockGetHostTimeClock()), forceIDR: self.wantIDR.take())
            })
        }
    }

    private func repeating(_ every: DispatchTimeInterval, on queue: DispatchQueue,
                           _ run: @escaping () -> Void) -> DispatchSourceTimer {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: every)
        t.setEventHandler(handler: run)
        t.resume()
        return t
    }

    // MARK: - events

    private func handle(_ k: Int, _ event: ControlEvent) async {
        switch event {
        case let .message(msg):
            await handle(k, msg)
        case .reports:
            // Taken by the connector, as they come (Reports.take).
            break
        case let .closed(why):
            await left(k, why)
        }
    }

    private func handle(_ k: Int, _ msg: Message) async {
        switch msg {
        case .keyframe:
            wantIDR.set()
        case let .stats(stats):
            report(k, stats)
        case let .mediaKey(key):
            // The TV's remote, for the player on this Mac (PROTOCOL.md 4d).
            MediaKeys.post(key.key ?? "")
        case .showState:
            noteShow(k) { $0.apply(message: msg) }
        case let .error(e) where e.for == "media_cmd":
            // Another connection's command refused (PROTOCOL.md 4o): not this group's, nor a calibration's.
            break
        case let .stop(s) where s.reason == "stopped_elsewhere":
            // Another paired device stopped the show (PROTOCOL.md 4o): when the last one goes, its person is told who.
            await left(k, TVShowing.stoppedElsewhere + OneLine.text(s.extra["who"]?.string ?? "", limit: TVShowing.maxText))
        case .stop, .bye:
            await left(k, msg.type)
        default:
            let id = locked(lock) { parts[k].receiver.id }
            await onMessage?(id, msg)
        }
    }

    /// Changes what member `k` shows and tells `onShow` when it moved.
    private func noteShow(_ k: Int, _ change: (inout TVShowing) -> Void) {
        let (id, now, moved) = locked(lock) { () -> (String, TVShowing, Bool) in
            let p = parts[k]
            guard !p.forgotten else { return (p.receiver.id, p.show, false) }
            let before = p.show
            change(&p.show)
            return (p.receiver.id, p.show, p.show != before)
        }
        if moved { onShow?(id, now) }
    }

    /// Member `k`'s part ended here: what it showed is forgotten (`onShow` with nil), once; a show_state it sends
    /// after that is not taken.
    private func forgetShow(_ k: Int) {
        let id = locked(lock) { () -> String? in
            let p = parts[k]
            guard !p.forgotten else { return nil }
            p.forgotten = true
            p.show = TVShowing()
            return p.receiver.id
        }
        if let id { onShow?(id, nil) }
    }

    /// A member that left: the others play on; the last one out ends the group.
    private func left(_ k: Int, _ why: String) async {
        let (wasRunning, present, name, nowEmpty) = locked(lock) {
            () -> (Bool, Bool, String, Bool) in
            let wasRunning = running && !stopping
            let p = parts[k]
            let present = p.present
            p.present = false
            return (wasRunning, present, p.receiver.name, !parts.contains(where: \.present))
        }
        guard wasRunning, present else { return }
        forgetShow(k)
        if nowEmpty {
            await stop(reason: why.hasPrefix(TVShowing.stoppedElsewhere) ? why : "\(name) stopped")
        } else {
            log("group: \(name) left (\(why))")
        }
    }

    /// A member's stats: what the policy needs, and a new output route's own correction (a soundbar turned on).
    private func report(_ k: Int, _ stats: StatsPayload) {
        lock.lock()
        defer { lock.unlock() }
        let p = parts[k]
        p.stats = stats
        p.report = SyncReport(needMs: stats.need_ms, videoPtsMs: stats.out?.video_pts_ms,
                              route: stats.out?.route, audioMs: stats.out?.audio_ms)
        guard let route = p.report.route, p.offset.route != route else { return }
        if store.route(p.receiver.id) != route { store.rememberRoute(route, for: p.receiver.id) }
        let ms = store.offset(Sync.offsetKey(p.receiver.id, route: route))
            ?? Sync.routePresetMs(route, audioMs: p.report.audioMs)
        p.offset = (ms, route)
        pending.append((k, ms))
    }

    // MARK: - once a second

    private func startTimers() {
        timers.append(repeating(.seconds(1), on: DispatchQueue(label: "luch.group.stats")) { [weak self] in
            Task { await self?.tick() }
        })
        timers.append(repeating(.milliseconds(100), on: DispatchQueue(label: "luch.group.keepalive")) { [weak self] in
            self?.keepalive()
        })
    }

    /// D from what the members reported, into every packet from now on; the numbers to every member and to the app.
    private func tick() async {
        let (dv, da, offsets, live, primary, speaker, speakerAt, speakerOffset, audio) = locked(lock) {
            () -> (UInt16, UInt16, [(Part, Double)], [Part], StatsPayload, GroupSpeaker?, Double, Double, OpusAudio?) in
            let video = parts.filter { $0.present && $0.role.video }.compactMap(\.report.videoPtsMs)
            var need = parts.filter { $0.present && (mode == .watching || $0.role.audio) }.compactMap(\.report.needMs)
            // This Mac's speakers count as one more speaker, unless their output is too slow to wait for.
            if let n = self.speaker?.needMs, n <= ThisMac.needCapMs { need.append(n) }
            d = policy.update(nowS: Date().timeIntervalSince(started), videoPtsMs: video, needMs: need)
            let offsets = pending.map { (parts[$0.0], $0.1) }
            pending = []
            let live = parts.filter(\.present)
            // The receiver's numbers are the first member's still playing.
            return (Sync.headerUnits(d.video), Sync.headerUnits(d.audio), offsets, live,
                    live.first?.stats ?? StatsPayload(), self.speaker, speakerDelay(), self.speakerOffset, self.audio)
        }

        for p in live {
            p.video?.setDelay(dv)
            p.audio?.setDelay(da)
        }
        for (p, ms) in offsets { await p.control?.send(.offset(OffsetPayload(ms: ms))) }
        var thisMac: [String: JSONValue]?
        if let speaker {
            // Read outside the group's lock: the encoder's callback takes it while it holds the encoder's.
            let heard = (audio?.lastSoundAt).map { Date().timeIntervalSince($0) < 2 } ?? false
            if speaker.check(sourceHeard: heard) {
                speaker.setDelay(ms: speakerAt)
                var mac = speaker.json
                mac["offset_ms"] = speakerOffset
                mac["playing"] = true
                thisMac = JSONValue.values(mac)
            } else {
                let why = speaker.why ?? "it stopped"
                locked(lock) { if self.speaker === speaker { self.speaker = nil } }
                speaker.stop()
                log("group: \(speaker.name) plays at once again: \(why)")
                onSpeakerEnded?(why)
            }
        }

        let first = live.compactMap { $0.video ?? $0.audio }.first
        let snap = first?.snapshot()
        let (frames, bytes, latency) = (snap?.frames ?? 0, snap?.bytes ?? 0, snap?.latencySum ?? 0)
        let df = frames >= lastFrames ? frames - lastFrames : frames
        let db = bytes >= lastBytes ? bytes - lastBytes : bytes
        let dl = latency >= lastLatency ? latency - lastLatency : latency
        (lastFrames, lastBytes, lastLatency) = (frames, bytes, latency)
        let hostMs = df > 0 ? Double(dl) / Double(df) / 10 : 0
        var rtt = 0.0
        if let ctl = live.first?.control { rtt = await ctl.rttMs }
        func r1(_ x: Double) -> Double { (x * 10).rounded() / 10 }
        var sender = SenderStatsPayload(fps: Double(df), host_ms: r1(hostMs), mbps: r1(Double(db) * 8 / 1e6), rtt_ms: r1(rtt))
        if let plan {
            sender.encoder = plan.codec == .hevc ? "hevc_videotoolbox" : "h264_videotoolbox"
            sender.res = "\(plan.width)x\(plan.height)"
        }
        for p in live { await p.control?.send(.senderStats(sender)) }

        let block = locked(lock) {
            () -> GroupBlock in
            var block = GroupBlock(id: id, mode: mode.wire, soundOnly: soundOnly,
                                   videoMs: d.video, audioMs: d.audio)
            block.members = parts.filter(\.present).map { p in
                GroupMemberStats(id: p.receiver.id, name: p.receiver.name, role: p.role.rawValue, present: p.present,
                                 needMs: p.report.needMs, videoPtsMs: p.report.videoPtsMs, route: p.report.route,
                                 offsetMs: p.offset.ms)
            }
            block.thisMac = thisMac
            return block
        }
        let all = GroupStats(sender: sender, receiver: primary, estMs: r1(hostMs + rtt / 2 + (primary.decode_ms ?? 0)),
                             group: block)
        locked(lock) { last = all }
        onStats?(all)
    }

    /// ScreenCaptureKit is change-driven: on a still desktop the last access unit is sent again, as Engine does, so no
    /// receiver ends the session for want of a picture.
    private func keepalive() {
        guard let last = lastAU, Date().timeIntervalSince(lastSentAt) > Engine.keepaliveInterval(isIDR: last.flags.contains(.idr))
        else { return }
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let bytes = [UInt8](last.data)
        for tx in videoSenders(idr: last.flags.contains(.idr)) {
            tx.send(frame: bytes, flags: last.flags, ptsUS: relativeUS(pts), hostLat: last.hostLat)
        }
        lastSentAt = Date()
    }

    // MARK: - time

    private func relativeUS(_ pts: CMTime) -> UInt32 {
        let us = (CMTimeGetSeconds(pts) - CMTimeGetSeconds(base)) * 1_000_000
        return UInt32(truncatingIfNeeded: max(0, Int64(us)))
    }

    private func hostLatency(_ pts: CMTime) -> UInt16 {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let us = max(0, (CMTimeGetSeconds(now) - CMTimeGetSeconds(pts)) * 1_000_000)
        return UInt16(min(Double(UInt16.max), us / 100))
    }
}
