// Catching a crash as it happens: luch_crash.c's signal handlers (SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE and
// SIGTRAP, which a failed Swift check raises), and an uncaught Objective-C exception's name, reason and frames
// written to the same record before abort() raises SIGABRT. Also the frames of an exception that did not end the
// app, resolved here and now with dladdr.
// SPDX-License-Identifier: GPL-3.0-or-later
import CLuchCrash
import Darwin
import Foundation
import MachO

public enum CrashCatcher {
    /// Set once by `install` before any crash can happen; never written again.
    nonisolated(unsafe) private static var previousHandler: (@convention(c) (NSException) -> Void)?

    /// Installs the handlers writing to `file`; `exitCode` other than 0 ends the process with it after writing (the
    /// tests: then macOS writes no report of its own).
    @discardableResult
    public static func install(file: URL, header: String, exitCode: Int32 = 0) -> Bool {
        guard luch_crash_install(file.path, header, exitCode) == 0 else { return false }
        previousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { e in
            let text = CrashRecord.exceptionLines(name: e.name.rawValue, reason: e.reason ?? "",
                                                  frames: CrashCatcher.frames(e.callStackReturnAddresses.map(\.uintValue)))
            text.utf8CString.withUnsafeBufferPointer { b in
                luch_crash_append(b.baseAddress, b.count - 1)
            }
            CrashCatcher.previousHandler?(e)
        }
        return true
    }

    public static func uninstall() {
        NSSetUncaughtExceptionHandler(previousHandler)
        previousHandler = nil
        luch_crash_uninstall()
    }

    /// Return addresses as frames: the image each is in, where in it, and the nearest symbol dyld knows.
    public static func frames(_ addresses: [UInt]) -> [Frame] {
        let main = mainImage()
        return addresses.prefix(Incident.maxFrames).map { a in
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: a), &info) != 0, let base = info.dli_fbase else {
                return Frame(image: "", address: UInt64(a))
            }
            let name = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? ""
            let symbol = info.dli_sname.map { demangle(String(cString: $0)) }
            return Frame(image: name, address: UInt64(a), offset: UInt64(a) &- UInt64(UInt(bitPattern: base)),
                         symbol: symbol, inApp: UnsafeRawPointer(base) == main)
        }
    }

    /// The images the frames are in, for the event's debug_meta.
    public static func images(for frames: [Frame]) -> [Image] {
        var out: [Image] = []
        var seen: Set<String> = []
        for i in 0..<_dyld_image_count() {
            guard let header = _dyld_get_image_header(i), let path = _dyld_get_image_name(i) else { continue }
            let name = (String(cString: path) as NSString).lastPathComponent
            let main = header.pointee.filetype == UInt32(MH_EXECUTE)
            guard main || frames.contains(where: { $0.image == name }), !seen.contains(name) else { continue }
            seen.insert(name)
            let (uuid, size) = describe(header)
            out.append(Image(name: name, uuid: uuid, base: UInt64(UInt(bitPattern: header)), size: size, main: main))
        }
        return out
    }

    static func mainImage() -> UnsafeRawPointer? {
        for i in 0..<_dyld_image_count() {
            if let h = _dyld_get_image_header(i), h.pointee.filetype == UInt32(MH_EXECUTE) { return UnsafeRawPointer(h) }
        }
        return nil
    }

    /// An image's UUID and the size of its __TEXT.
    static func describe(_ header: UnsafePointer<mach_header>) -> (String, UInt64) {
        guard header.pointee.magic == MH_MAGIC_64 else { return ("", 0) }
        var p = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        var uuid = ""
        var size: UInt64 = 0
        for _ in 0..<header.pointee.ncmds {
            let lc = p.load(as: load_command.self)
            if lc.cmd == UInt32(LC_UUID) {
                let u = p.load(as: uuid_command.self).uuid
                uuid = UUID(uuid: u).uuidString
            } else if lc.cmd == UInt32(LC_SEGMENT_64) {
                let seg = p.load(as: segment_command_64.self)
                let name = withUnsafeBytes(of: seg.segname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                if name == "__TEXT" { size = seg.vmsize }
            }
            p = p.advanced(by: Int(lc.cmdsize))
        }
        return (uuid, size)
    }

    @_silgen_name("swift_demangle")
    private static func swiftDemangle(_ mangled: UnsafePointer<CChar>?, _ length: Int, _ out: UnsafeMutablePointer<CChar>?,
                                      _ outLength: UnsafeMutablePointer<Int>?, _ flags: UInt32) -> UnsafeMutablePointer<CChar>?

    /// A Swift symbol in words ("AppDelegate.beginMirror(…)"); any other as it is.
    static func demangle(_ s: String) -> String {
        guard s.hasPrefix("$s") || s.hasPrefix("_$s") || s.hasPrefix("$S") || s.hasPrefix("_T") else { return s }
        let r: String? = s.withCString { c in
            guard let out = swiftDemangle(c, strlen(c), nil, nil, 0) else { return nil }
            defer { free(out) }
            return String(cString: out)
        }
        return r ?? s
    }
}
