// Checks of a downloaded update before it replaces the app: its SHA-256 against the one published with the release,
// its code signature (whole and unaltered), and who signed it. Once the running app is signed with a Developer ID,
// an update must be signed with a Developer ID of the same team; an app signed ad hoc (as the releases are until
// they are notarized) or by a developer's own certificate takes any intact signature.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Security

public enum Digest {
    /// The file's SHA-256 in lowercase hex, read a megabyte at a time.
    public static func sha256(of file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hash = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Who signed a bundle.
public struct Signer: Equatable, Sendable {
    /// The team of an Apple-issued certificate; nil when ad hoc or unsigned.
    public var team: String?
    /// A Developer ID Application certificate (the one for apps given out outside the App Store).
    public var developerID: Bool
    public var adHoc: Bool

    public init(team: String?, developerID: Bool, adHoc: Bool) {
        self.team = team
        self.developerID = developerID
        self.adHoc = adHoc
    }

    public var words: String {
        developerID ? "the Developer ID of team \(team ?? "?")" : adHoc ? "no developer (ad hoc)"
            : team.map { "a development certificate of team \($0)" } ?? "no one"
    }
}

public enum CodeSignature {
    /// Apple's requirement for a Developer ID Application signature.
    static let developerIDRequirement = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    private static func code(_ url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard status == errSecSuccess, let code else { throw UpdateError("\(url.lastPathComponent) cannot be read (\(status))") }
        return code
    }

    /// Throws unless every file the signature covers is as signed, nested code included.
    public static func check(_ url: URL) throws {
        let c = try code(url)
        var error: Unmanaged<CFError>?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidityWithErrors(c, flags, nil, &error)
        guard status == errSecSuccess else {
            let why = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "\(status)"
            throw UpdateError("the new Luch's signature does not hold: \(why)")
        }
    }

    public static func signer(of url: URL) throws -> Signer {
        let c = try code(url)
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(c, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return Signer(team: nil, developerID: false, adHoc: false) }
        let flags = (dict[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let adHoc = flags & SecCodeSignatureFlags.adhoc.rawValue != 0
        let team = adHoc ? nil : dict[kSecCodeInfoTeamIdentifier as String] as? String
        var developerID = false
        var req: SecRequirement?
        if !adHoc, SecRequirementCreateWithString(developerIDRequirement as CFString, [], &req) == errSecSuccess, let req {
            developerID = SecStaticCodeCheckValidity(c, [], req) == errSecSuccess
        }
        return Signer(team: team, developerID: developerID, adHoc: adHoc)
    }

    /// Why `new` may not replace an app signed by `running`; nil when it may.
    public static func refusal(new: Signer, running: Signer) -> String? {
        guard running.developerID else { return nil }
        guard new.developerID, new.team != nil, new.team == running.team else {
            return "the new Luch is signed by \(new.words), not by the developer of this one (\(running.words))"
        }
        return nil
    }
}
