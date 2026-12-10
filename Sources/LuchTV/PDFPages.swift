// A PDF's pages as pictures for a TV without Luch (luch-win b318bd2, luchd 0f797b38 and 98fc5705): each page drawn
// 1920 px wide (1080p's width) as a JPEG by PDFKit, written into a folder of its own as it is about to be shown (the
// page asked for now, the next one on the side), and served by the FileServer like any photo. The TV turns them as an
// album (Album.swift); `page` next/prev turns them from the menu and luchctl.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ImageIO
import LuchProto
import PDFKit
import UniformTypeIdentifiers

public final class PDFPages: @unchecked Sendable {
    /// How wide a page is made for a TV: 1080p's width.
    public static let width = 1920

    public let count: Int
    public let folder: URL
    private let doc: PDFDocument
    private let lock = NSCondition()
    private var made = Set<Int>()
    private var making = Set<Int>()
    /// PDFKit's document is not drawn from two threads at once (a page asked for while the next is drawn aside).
    private let drawing = NSLock()
    private var drawingNow = 0
    /// The most pages drawn at the same moment (a test's: one).
    private(set) var mostAtOnce = 0

    public init(_ url: URL) throws {
        guard let d = PDFDocument(url: url) else { throw TVError("\(url.lastPathComponent): not a PDF that opens") }
        guard d.pageCount > 0 else { throw TVError("\(url.lastPathComponent) has no pages") }
        guard !d.isLocked else { throw TVError("\(url.lastPathComponent) is locked with a password") }
        doc = d
        count = d.pageCount
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("luch-pages-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Where page `n` (from 0) is written.
    public func file(_ n: Int) -> URL { folder.appendingPathComponent(String(format: "page-%03d.jpg", n + 1)) }

    /// Page `n` drawn now (if it is not yet), the next one after it on the side; its file.
    @discardableResult
    public func ready(_ n: Int) throws -> URL {
        guard (0..<count).contains(n) else { throw TVError("page \(n + 1) of \(count): there is no such") }
        try make(n)
        if n + 1 < count {
            let next = n + 1
            DispatchQueue.global(qos: .utility).async { [self] in
                do { try make(next) } catch { log("tv: PDF page \(next + 1): \(error.localizedDescription)") }
            }
        }
        return file(n)
    }

    /// Whether page `n` is drawn within `seconds` (a test's).
    func wait(made n: Int, within seconds: Double) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        lock.lock()
        defer { lock.unlock() }
        while !made.contains(n) {
            if !lock.wait(until: until) { return made.contains(n) }
        }
        return true
    }

    private func make(_ n: Int) throws {
        lock.lock()
        while making.contains(n) { lock.wait() }
        if made.contains(n) {
            lock.unlock()
            return
        }
        making.insert(n)
        lock.unlock()
        defer {
            lock.lock()
            making.remove(n)
            lock.broadcast()
            lock.unlock()
        }
        try drawing.withLock {
            drawingNow += 1
            mostAtOnce = max(mostAtOnce, drawingNow)
            defer { drawingNow -= 1 }
            try draw(n)
        }
        lock.lock()
        made.insert(n)
        lock.unlock()
    }

    private func draw(_ n: Int) throws {
        guard let page = doc.page(at: n) else { throw TVError("page \(n + 1) could not be read") }
        var box = page.bounds(for: .cropBox)
        if page.rotation % 180 != 0 { box = CGRect(x: 0, y: 0, width: box.height, height: box.width) }
        let w = Self.width
        let h = max(1, Int((Double(w) * box.height / max(box.width, 1)).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw TVError("no room to draw page \(n + 1)")
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        let k = CGFloat(w) / box.width
        ctx.scaleBy(x: k, y: k)
        page.draw(with: .cropBox, to: ctx)
        guard let img = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(file(n) as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw TVError("page \(n + 1) could not be drawn") }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw TVError("page \(n + 1) could not be written") }
    }
}
