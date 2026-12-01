// Putting a checked Luch.app in place of the running one: unpacked next to it (the same volume), the quarantine
// attribute taken off (the update was checked here, not by a browser's download), then the two folders swapped in one
// rename, so there is never a moment without an app. And where the app runs from: macOS runs a downloaded app that
// was not moved from a random read-only copy (App Translocation), which must not be updated nor linked to.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

public enum Install {
    /// Unpacks a zip made by `ditto -c -k --keepParent` into `dir`.
    public static func unzip(_ zip: URL, into dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zip.path, dir.path]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw UpdateError("the download does not unpack: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    /// The one app at the top of an unpacked zip.
    public static func app(in dir: URL) throws -> URL {
        let apps = (try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1 else { throw UpdateError("the download holds \(apps.count) apps, not one") }
        return apps[0]
    }

    /// Takes `com.apple.quarantine` off the bundle and everything in it.
    public static func dequarantine(_ url: URL) {
        removexattr(url.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        guard let walk = FileManager.default.enumerator(atPath: url.path) else { return }
        for case let rel as String in walk {
            removexattr(url.appendingPathComponent(rel).path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }

    public static func quarantined(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// A new, empty folder beside `target` (so on its volume) to unpack into; hidden, removed after.
    public static func staging(beside target: URL) throws -> URL {
        let dir = target.deletingLastPathComponent()
            .appendingPathComponent(".Luch-update-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    /// What an update that never finished left beside `target` (the app quit or crashed while unpacking).
    public static func cleanStaging(beside target: URL) {
        let dir = target.deletingLastPathComponent()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix(".Luch-update-") {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// Whether this user may put a new app at `target`.
    public static func canReplace(_ target: URL) -> Bool {
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: target.deletingLastPathComponent().path) else { return false }
        return !fm.fileExists(atPath: target.path) || fm.isWritableFile(atPath: target.path)
    }

    /// Puts `new` at `target` in one step. The app that was there is then at `new`'s old path (returned, for the
    /// caller to remove once nothing runs from it); nil when there was none.
    @discardableResult
    public static func swap(_ new: URL, into target: URL) throws -> URL? {
        let exists = FileManager.default.fileExists(atPath: target.path)
        let flags = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(new.path, target.path, flags) == 0 else {
            throw UpdateError("cannot put the new Luch at \(target.path): \(String(cString: strerror(errno)))")
        }
        return exists ? new : nil
    }

    // MARK: - App Translocation

    private typealias IsTranslocated = @convention(c) (CFURL, UnsafeMutablePointer<DarwinBoolean>,
                                                        UnsafeMutablePointer<Unmanaged<CFError>?>?) -> DarwinBoolean
    private typealias OriginalPath = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?)
        -> Unmanaged<CFURL>?
    /// `nonisolated(unsafe)`: a dlopen handle, set once and only read.
    nonisolated(unsafe) private static let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY)

    /// Whether macOS runs this bundle from a translocated copy (a downloaded app run where it was unpacked).
    public static func translocated(_ url: URL) -> Bool {
        if let sym = dlsym(security, "SecTranslocateIsTranslocatedURL") {
            let f = unsafeBitCast(sym, to: IsTranslocated.self)
            var yes: DarwinBoolean = false
            if f(url as CFURL, &yes, nil).boolValue { return yes.boolValue }
        }
        return url.path.contains("/AppTranslocation/")
    }

    /// Where a translocated bundle really is (in Downloads, say); the bundle itself otherwise.
    public static func original(_ url: URL) -> URL {
        guard translocated(url), let sym = dlsym(security, "SecTranslocateCreateOriginalPathForURL"),
              let out = unsafeBitCast(sym, to: OriginalPath.self)(url as CFURL, nil) else { return url }
        return out.takeRetainedValue() as URL
    }

    /// In /Applications or ~/Applications (or a folder inside either).
    public static func inApplications(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let homeApps = home.appendingPathComponent("Applications").standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasPrefix("/Applications/") || path.hasPrefix(homeApps + "/")
    }
}
