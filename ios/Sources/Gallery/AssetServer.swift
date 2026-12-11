// What the TV fetches from the phone (PROTOCOL.md 4a, 4b): each photo and video as its original file, over the same
// file server as the Mac's (LuchCast's FileServer: a random token per link, only to that TV, HTTP Range). A photo is
// made only when the TV asks for it (a list of 200 goes at once); one in iCloud is downloaded first, a HEIC turned
// into a full-size JPEG for a TV that does not read HEIF. A video is served from the library's own file when the
// TV decodes it, re-encoded only when it cannot.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import CoreMedia
import ImageIO
import LuchCast
import LuchGallery
import LuchProto
import Photos
import UniformTypeIdentifiers

/// What is being fetched or made for the TV, for the progress on screen.
struct Preparing: Equatable {
    enum Stage: Equatable { case download, convert, export, send }
    var assetID: String
    var stage: Stage
    var fraction: Double
}

/// What went to the TV, in words for the controller: "HEIC → JPEG", "Original HEVC 10-bit 4K".
struct SentForm: Equatable {
    var original: Bool
    var text: String
}

enum AssetError: LocalizedError {
    case unavailable(String)
    var errorDescription: String? {
        switch self { case .unavailable(let why): return why }
    }
}

final class AssetServer: @unchecked Sendable {
    static let shared = AssetServer()

    let files = FileServer()
    /// Progress of downloads and conversions; called on any thread.
    var onProgress: (@Sendable (Preparing?) -> Void)?

    private let lock = NSLock()
    private var running: [String: Task<URL, Error>] = [:]
    private var started = false
    private let cache: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Gallery", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private init() {
        files.provide = { [weak self] key in self?.file(for: key) }
        // A photo on its way to the TV, in whole percents (a video is fetched in ranges as it plays: not told).
        let told = Told()
        files.sending = { [weak self] key, sent, total in
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0] == "photo" || parts[0] == "jpeg", total > 0 else { return }
            let percent = Int(sent * 100 / total)
            guard told.change(key, percent) else { return }
            self?.onProgress?(sent >= total ? nil
                : Preparing(assetID: parts[1], stage: .send, fraction: Double(sent) / Double(total)))
        }
    }

    func start() throws {
        try lock.withLock {
            guard !started else { return }
            // With a test receiver on this Mac (simulator screenshots) nothing listens beyond loopback.
            try files.start(address: GalleryDebug.fakeTV == nil ? "0.0.0.0" : "127.0.0.1")
            started = true
        }
    }

    /// The TV is done with everything (the show ended): links stop working, made files go.
    func forget(client: String) {
        files.forget(client: client)
        let tasks = lock.withLock { () -> [Task<URL, Error>] in
            defer { running.removeAll() }
            return Array(running.values)
        }
        tasks.forEach { $0.cancel() }
        try? FileManager.default.removeItem(at: cache)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    }

    // MARK: - photos

    /// The resource that is the photo as the person sees it: the edited one when there is one.
    static func photoResource(_ a: PHAsset) -> PHAssetResource? {
        let all = PHAssetResource.assetResources(for: a)
        return all.first { $0.type == .fullSizePhoto } ?? all.first { $0.type == .photo }
    }

    static func format(_ a: PHAsset, for r: ReceiverAbilities) -> PhotoFormat {
        Formats.photo(uti: photoResource(a)?.uniformTypeIdentifier ?? "", for: r)
    }

    /// The list entry for a photo: a link made now, the file only when the TV asks for it.
    func photoItem(_ a: PHAsset, for r: ReceiverAbilities, client: String, host: String) -> (PhotoItem, SentForm) {
        let resource = Self.photoResource(a)
        var name = resource?.originalFilename ?? "IMG.jpg"
        let format = Self.format(a, for: r)
        let mime: String
        let key: String
        let form: SentForm
        let kind = Self.kindName(resource?.uniformTypeIdentifier)
        switch format {
        case let .original(m):
            mime = m
            key = "photo|" + a.localIdentifier
            form = SentForm(original: true, text: tr("Оригинал \(kind) · \(Self.megapixels(a))",
                                                     uk: "Оригінал \(kind) · \(Self.megapixels(a))"))
        case .jpeg:
            mime = "image/jpeg"
            key = "jpeg|" + a.localIdentifier
            name = (name as NSString).deletingPathExtension + ".JPG"
            let size = Self.megapixels(a)
            form = SentForm(original: false, text: tr("\(kind) → JPEG · \(size), телевизор не читает \(kind)",
                                                      uk: "\(kind) → JPEG · \(size), телевізор не читає \(kind)"))
        }
        let token = files.share(.provided(key: key), client: client, mime: mime)
        return (PhotoItem(url: files.url(host: host, token: token, name: name), mime: mime, name: name), form)
    }

    /// Makes the file of a photo ahead of the TV's request (the one up now, and its neighbours).
    func prefetch(_ a: PHAsset, for r: ReceiverAbilities) async throws {
        let prefix = Self.format(a, for: r) == .jpeg ? "jpeg|" : "photo|"
        _ = try await prepare(prefix + a.localIdentifier)
    }

    // MARK: - videos

    /// Everything about a video the TV needs to play it: the file (the library's own, or one re-encoded for this
    /// TV), its size and codec, and what was done to it.
    func video(_ a: PHAsset, for r: ReceiverAbilities, client: String,
               host: String) async throws -> (MediaPayload, SentForm) {
        let (asset, url) = try await Self.avAsset(a) { [weak self] f in
            self?.onProgress?(Preparing(assetID: a.localIdentifier, stage: .download, fraction: f))
        }
        let info = try await Self.info(asset, url: url)
        var file: URL
        var mime: String
        var form: SentForm
        var codec = info.codec
        var (w, h) = (info.width, info.height)
        switch Formats.video(info, for: r) {
        case .unplayable:
            throw AssetError.unavailable(tr("Этот приёмник не показывает видео", uk: "Цей приймач не показує відео"))
        case let .original(m) where url != nil:
            file = url!
            mime = m
            form = SentForm(original: true, text: tr("Оригинал · \(Self.describe(info))",
                                                     uk: "Оригінал · \(Self.describe(info))"))
        case let .original(m):
            // An edited video (a slow-motion one, a trim) has no file of its own: exported once at its size, as is.
            let plan = ExportPlan(codec: info.decoderMime == "video/hevc" ? "hevc" : "avc",
                                  longSide: max(info.width, info.height) > 1920 ? 3840 : 1920, hdr: info.tenBit)
            file = try await export(asset, plan, a.localIdentifier)
            mime = m == "video/quicktime" ? "video/mp4" : m
            form = SentForm(original: false, text: tr("Сохранено с правками · \(Self.describe(info))",
                                                      uk: "Збережено зі змінами · \(Self.describe(info))"))
        case let .export(plan, why):
            file = try await export(asset, plan, a.localIdentifier)
            mime = "video/mp4"
            codec = plan.codec
            let scale = Double(plan.longSide) / Double(max(info.width, info.height))
            if scale < 1 { (w, h) = (Int((Double(w) * scale).rounded()), Int((Double(h) * scale).rounded())) }
            let made = "\(plan.codec == "hevc" ? "HEVC" : "H.264") \(min(w, h))p: \(why)"
            form = SentForm(original: false, text: tr("Перекодировано в \(made)", uk: "Перекодовано в \(made)"))
        }
        onProgress?(nil)
        let name = PHAssetResource.assetResources(for: a).first { $0.type == .video }?.originalFilename
            ?? file.lastPathComponent
        let token = files.share(.file(file), client: client, mime: mime)
        let title = (name as NSString).deletingPathExtension
        let src = MediaSource(url: files.url(host: host, token: token, name: name), mime: mime, w: w, h: h,
                              codec: Self.protocolCodec(codec))
        return (MediaPayload(src: [src], title: title, via: "sender"), form)
    }

    /// PROTOCOL.md 4b's names: "hevc", "avc", "av01".
    static func protocolCodec(_ c: String) -> String {
        switch c {
        case "hvc1", "hev1", "dvh1", "dvhe", "hevc": return "hevc"
        case "avc1", "avc3", "avc": return "avc"
        default: return c
        }
    }

    /// The library's video: its own file when it has one (no copy), else the asset to export from. iCloud-only
    /// videos are downloaded first.
    static func avAsset(_ a: PHAsset, progress: @escaping @Sendable (Double) -> Void) async throws -> (AVAsset, URL?) {
        let o = PHVideoRequestOptions()
        o.version = .current
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = true
        o.progressHandler = { p, _, _, _ in progress(p) }
        return try await withCheckedThrowingContinuation { c in
            PHImageManager.default().requestAVAsset(forVideo: a, options: o) { asset, _, info in
                if let asset {
                    c.resume(returning: (asset, (asset as? AVURLAsset)?.url))
                } else {
                    let e = info?[PHImageErrorKey] as? Error
                    c.resume(throwing: AssetError.unavailable(e?.localizedDescription ?? tr("Видео недоступно", uk: "Відео недоступне")))
                }
            }
        }
    }

    /// What the first video track holds.
    static func info(_ asset: AVAsset, url: URL?) async throws -> VideoInfo {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw AssetError.unavailable(tr("В файле нет видео", uk: "У файлі немає відео"))
        }
        let (formats, size, transform, fps) = try await track.load(.formatDescriptions, .naturalSize,
                                                                    .preferredTransform, .nominalFrameRate)
        let shown = size.applying(transform)
        var info = VideoInfo(codec: "avc", width: Int(abs(shown.width).rounded()), height: Int(abs(shown.height).rounded()),
                             fps: Double(fps), container: url?.pathExtension.lowercased() == "mp4" ? "video/mp4"
                                 : "video/quicktime")
        if let f = formats.first {
            info.codec = fourCC(CMFormatDescriptionGetMediaSubType(f))
            let ext = { (k: CFString) in CMFormatDescriptionGetExtension(f, extensionKey: k) }
            let bits = (ext(kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber)?.intValue ?? 8
            let transfer = ext(kCMFormatDescriptionExtension_TransferFunction) as? String
            let hdr = transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
                || transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            info.hdr = hdr
            info.tenBit = bits >= 10 || hdr
        }
        return info
    }

    static func fourCC(_ v: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((v >> $0) & 0xff) }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    static func describe(_ v: VideoInfo) -> String {
        let codec = ["video/hevc": "HEVC", "video/avc": "H.264", "video/av01": "AV1"][v.decoderMime] ?? v.codec
        var parts = [codec + (v.tenBit ? tr(" 10 бит", uk: " 10 біт") : "") + (v.hdr ? " HDR" : "")]
        parts.append("\(v.width)×\(v.height)")
        if v.fps > 0 { parts.append("\(Int(v.fps.rounded())) к/с") }
        return parts.joined(separator: " · ")
    }

    private func export(_ asset: AVAsset, _ plan: ExportPlan, _ id: String) async throws -> URL {
        let preset: String
        switch (plan.codec, plan.longSide >= 3840) {
        case ("hevc", true): preset = AVAssetExportPresetHEVC3840x2160
        case ("hevc", false): preset = AVAssetExportPresetHEVC1920x1080
        case (_, true): preset = AVAssetExportPreset3840x2160
        default: preset = AVAssetExportPreset1920x1080
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw AssetError.unavailable(tr("Не получилось перекодировать видео", uk: "Не вдалося перекодувати відео"))
        }
        if !plan.hdr {
            // Tone-mapped to SDR in BT.709: a TV without a 10-bit decoder shows washed-out colours otherwise.
            let comp = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
            comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            session.videoComposition = comp
        }
        let out = cache.appendingPathComponent(UUID().uuidString + ".mp4")
        session.shouldOptimizeForNetworkUse = true
        let report = Task { [weak self] in
            while !Task.isCancelled {
                self?.onProgress?(Preparing(assetID: id, stage: .export, fraction: Double(session.progress)))
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { report.cancel() }
        try await session.export(to: out, as: .mp4)
        return out
    }

    // MARK: - making files

    /// Runs on the file server's thread for the TV's request: waits for the file (it may be downloading).
    private func file(for key: String) -> URL? {
        let done = DispatchSemaphore(value: 0)
        let box = Box()
        Task.detached { [self] in
            box.url = try? await prepare(key)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 180)
        return box.url
    }

    private final class Box: @unchecked Sendable { var url: URL? }

    /// The last percent told of each key's answer.
    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var last: [String: Int] = [:]
        func change(_ key: String, _ percent: Int) -> Bool {
            lock.withLock {
                if last[key] == percent { return false }
                last[key] = percent == 100 ? nil : percent
                return true
            }
        }
    }

    /// The file for `key`, made once however many times it is asked for.
    private func prepare(_ key: String) async throws -> URL {
        let task = lock.withLock { () -> Task<URL, Error> in
            if let t = running[key] { return t }
            let t = Task { try await make(key) }
            running[key] = t
            return t
        }
        do {
            return try await task.value
        } catch {
            // A failure is not kept: the next request tries again (the network may be back).
            lock.withLock { if running[key] == task { running[key] = nil } }
            throw error
        }
    }

    private func make(_ key: String) async throws -> URL {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              let a = PHAsset.fetchAssets(withLocalIdentifiers: [parts[1]], options: nil).firstObject else {
            throw AssetError.unavailable(tr("Фото больше нет в медиатеке", uk: "Фото вже немає в медіатеці"))
        }
        defer { onProgress?(nil) }
        switch parts[0] {
        case "photo": return try await original(a)
        default: return try await jpeg(a)
        }
    }

    /// The photo's own file, byte for byte; downloaded from iCloud when it is only there.
    private func original(_ a: PHAsset) async throws -> URL {
        guard let r = Self.photoResource(a) else {
            throw AssetError.unavailable(tr("У фото нет файла", uk: "У фото немає файлу"))
        }
        let out = cache.appendingPathComponent(UUID().uuidString + "-" + r.originalFilename)
        let o = PHAssetResourceRequestOptions()
        o.isNetworkAccessAllowed = true
        let id = a.localIdentifier
        o.progressHandler = { [weak self] p in
            self?.onProgress?(Preparing(assetID: id, stage: .download, fraction: p))
        }
        try await PHAssetResourceManager.default().writeData(for: r, toFile: out, options: o)
        return out
    }

    /// The photo as a JPEG at its full resolution, its metadata (orientation, colour profile) kept.
    private func jpeg(_ a: PHAsset) async throws -> URL {
        let o = PHImageRequestOptions()
        o.version = .current
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = true
        let id = a.localIdentifier
        o.progressHandler = { [weak self] p, _, _, _ in
            self?.onProgress?(Preparing(assetID: id, stage: .download, fraction: p))
        }
        let data: Data = try await withCheckedThrowingContinuation { c in
            PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { data, _, _, info in
                if let data { c.resume(returning: data) } else {
                    let e = info?[PHImageErrorKey] as? Error
                    c.resume(throwing: AssetError.unavailable(e?.localizedDescription ?? tr("Фото недоступно", uk: "Фото недоступне")))
                }
            }
        }
        onProgress?(Preparing(assetID: id, stage: .convert, fraction: 0))
        let out = cache.appendingPathComponent(UUID().uuidString + ".jpg")
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let dst = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AssetError.unavailable(tr("Не получилось прочитать фото", uk: "Не вдалося прочитати фото"))
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
        CGImageDestinationAddImageFromSource(dst, src, 0, options as CFDictionary)
        guard CGImageDestinationFinalize(dst) else {
            throw AssetError.unavailable(tr("Не получилось сделать JPEG", uk: "Не вдалося зробити JPEG"))
        }
        return out
    }

    static func kindName(_ uti: String?) -> String {
        switch Formats.imageMime(uti: uti ?? "") {
        case "image/heif": return "HEIC"
        case "image/jpeg": return "JPEG"
        case "image/png": return "PNG"
        case "image/gif": return "GIF"
        case "image/webp": return "WebP"
        case "image/avif": return "AVIF"
        case "": return (uti ?? "").contains("raw") ? "RAW" : "фото"
        default: return "фото"
        }
    }

    static func megapixels(_ a: PHAsset) -> String {
        let mp = Double(a.pixelWidth * a.pixelHeight) / 1_000_000
        return "\(a.pixelWidth)×\(a.pixelHeight), \(mp >= 10 ? String(Int(mp.rounded())) : String(format: "%.1f", mp)) Мп"
    }
}
