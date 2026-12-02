// The keys a receiver sends (PROTOCOL.md 4i): Linux evdev KEY_* numbers, by position on the keyboard, whatever the
// layout: the sender's own input source makes the character, as a keyboard plugged into it would. From a Mac's virtual
// key codes (kVK_*, the inverse of the Mac sender's KeyMap) and from USB HID usages (iPadOS's UIKey and GCKeyboard).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum EvdevKeys {
    /// KEY_LEFTCTRL, KEY_LEFTSHIFT, KEY_LEFTALT, KEY_LEFTMETA and the right ones.
    public static let leftCtrl: UInt16 = 29, rightCtrl: UInt16 = 97
    public static let leftAlt: UInt16 = 56, rightAlt: UInt16 = 100
    public static let capsLock: UInt16 = 58

    /// The evdev number of a Mac key (kVK_*), nil for none.
    public static func fromMac(_ keyCode: UInt16) -> UInt16? { mac[keyCode] }

    /// The evdev number of a USB HID keyboard usage (page 7), nil for none.
    public static func fromHID(_ usage: Int) -> UInt16? { hid[usage] }

    private static let mac: [UInt16: UInt16] = [
        0x35: 1,                                                          // Esc
        0x12: 2, 0x13: 3, 0x14: 4, 0x15: 5, 0x17: 6, 0x16: 7, 0x1A: 8, 0x1C: 9, 0x19: 10, 0x1D: 11, // 1..0
        0x1B: 12, 0x18: 13, 0x33: 14, 0x30: 15,                           // - = Backspace Tab
        0x0C: 16, 0x0D: 17, 0x0E: 18, 0x0F: 19, 0x11: 20, 0x10: 21, 0x20: 22, 0x22: 23, 0x1F: 24, 0x23: 25, // Q..P
        0x21: 26, 0x1E: 27, 0x24: 28, 0x3B: 29,                           // [ ] Return LeftCtrl
        0x00: 30, 0x01: 31, 0x02: 32, 0x03: 33, 0x05: 34, 0x04: 35, 0x26: 36, 0x28: 37, 0x25: 38, // A..L
        0x29: 39, 0x27: 40, 0x32: 41, 0x38: 42, 0x2A: 43,                 // ; ' ` LeftShift backslash
        0x06: 44, 0x07: 45, 0x08: 46, 0x09: 47, 0x0B: 48, 0x2D: 49, 0x2E: 50, // Z..M
        0x2B: 51, 0x2F: 52, 0x2C: 53, 0x3C: 54, 0x43: 55,                 // , . / RightShift KP*
        0x3A: 56, 0x31: 57, 0x39: 58,                                     // LeftOption Space CapsLock
        0x7A: 59, 0x78: 60, 0x63: 61, 0x76: 62, 0x60: 63, 0x61: 64, 0x62: 65, 0x64: 66, 0x65: 67, 0x6D: 68, // F1..F10
        0x47: 69,                                                         // Clear (NumLock)
        0x59: 71, 0x5B: 72, 0x5C: 73, 0x4E: 74, 0x56: 75, 0x57: 76, 0x58: 77, 0x45: 78, // KP7 KP8 KP9 KP- KP4..6 KP+
        0x53: 79, 0x54: 80, 0x55: 81, 0x52: 82, 0x41: 83,                 // KP1..3 KP0 KP.
        0x0A: 86, 0x67: 87, 0x6F: 88, 0x5E: 89,                           // ISO key, F11, F12, JIS _
        0x4C: 96, 0x3E: 97, 0x4B: 98, 0x3D: 100,                          // KPEnter RightCtrl KP/ RightOption
        0x73: 102, 0x7E: 103, 0x74: 104, 0x7B: 105, 0x7C: 106, 0x77: 107, 0x7D: 108, 0x79: 109, // Home ↑ PgUp ← → End ↓ PgDn
        0x72: 110, 0x75: 111,                                             // Help (Insert) ForwardDelete
        0x4A: 113, 0x49: 114, 0x48: 115,                                  // Mute VolumeDown VolumeUp
        0x51: 117, 0x5F: 121,                                             // KP= KP,
        0x68: 122, 0x66: 123, 0x5D: 124,                                  // Kana (Hangeul) Eisu (Hanja) Yen
        0x37: 125, 0x36: 126, 0x6E: 127,                                  // LeftCommand RightCommand (Meta) ContextMenu
        0x69: 183, 0x6B: 184, 0x71: 185, 0x6A: 186, 0x40: 187, 0x4F: 188, 0x50: 189, 0x5A: 190, // F13..F20
        0x3F: 464,                                                        // Fn
    ]

    private static let hid: [Int: UInt16] = {
        var m: [Int: UInt16] = [:]
        // a..z
        let letters: [UInt16] = [30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47,
                                 17, 45, 21, 44]
        for (i, k) in letters.enumerated() { m[0x04 + i] = k }
        for i in 0..<9 { m[0x1E + i] = UInt16(2 + i) }  // 1..9
        m[0x27] = 11                                     // 0
        let rest: [Int: UInt16] = [
            0x28: 28, 0x29: 1, 0x2A: 14, 0x2B: 15, 0x2C: 57, 0x2D: 12, 0x2E: 13, 0x2F: 26, 0x30: 27, 0x31: 43,
            0x32: 43, 0x33: 39, 0x34: 40, 0x35: 41, 0x36: 51, 0x37: 52, 0x38: 53, 0x39: 58,
            0x3A: 59, 0x3B: 60, 0x3C: 61, 0x3D: 62, 0x3E: 63, 0x3F: 64, 0x40: 65, 0x41: 66, 0x42: 67, 0x43: 68,
            0x44: 87, 0x45: 88,
            0x46: 99, 0x47: 70, 0x48: 119, 0x49: 110, 0x4A: 102, 0x4B: 104, 0x4C: 111, 0x4D: 107, 0x4E: 109,
            0x4F: 106, 0x50: 105, 0x51: 108, 0x52: 103,
            0x53: 69, 0x54: 98, 0x55: 55, 0x56: 74, 0x57: 78, 0x58: 96,
            0x59: 79, 0x5A: 80, 0x5B: 81, 0x5C: 75, 0x5D: 76, 0x5E: 77, 0x5F: 71, 0x60: 72, 0x61: 73, 0x62: 82,
            0x63: 83, 0x64: 86, 0x65: 127, 0x66: 116, 0x67: 117,
            0x68: 183, 0x69: 184, 0x6A: 185, 0x6B: 186, 0x6C: 187, 0x6D: 188, 0x6E: 189, 0x6F: 190, 0x70: 191,
            0x71: 192, 0x72: 193, 0x73: 194,
            0x7F: 113, 0x80: 115, 0x81: 114, 0x85: 121, 0x87: 89, 0x88: 93, 0x89: 124, 0x90: 122, 0x91: 123,
            0xE0: 29, 0xE1: 42, 0xE2: 56, 0xE3: 125, 0xE4: 97, 0xE5: 54, 0xE6: 100, 0xE7: 126,
        ]
        m.merge(rest) { $1 }
        return m
    }()
}

/// Where a point of the view is in the picture (PROTOCOL.md 4i): the picture is fitted into the view with bars (the
/// layer's resize-aspect), and the wire wants 0…65535 across the video frame as sent, the bars taken out.
public struct PictureMap: Equatable, Sendable {
    /// The view's size and the video frame's, in any units each.
    public var view: CGSize
    public var picture: CGSize

    public init(view: CGSize, picture: CGSize) {
        self.view = view
        self.picture = picture
    }

    /// The part of the view the picture covers.
    public var shown: CGRect {
        guard view.width > 0, view.height > 0, picture.width > 0, picture.height > 0 else {
            return CGRect(origin: .zero, size: view)
        }
        let s = min(view.width / picture.width, view.height / picture.height)
        let w = picture.width * s, h = picture.height * s
        return CGRect(x: (view.width - w) / 2, y: (view.height - h) / 2, width: w, height: h)
    }

    /// A point of the view (top-left origin) as the wire's x, y; a point on the bars lands on the picture's edge.
    public func wire(_ p: CGPoint) -> (x: UInt16, y: UInt16) {
        let r = shown
        guard r.width > 0, r.height > 0 else { return (0, 0) }
        return (Self.norm((p.x - r.minX) / r.width), Self.norm((p.y - r.minY) / r.height))
    }

    /// Whether the point is on the picture, not on a bar.
    public func onPicture(_ p: CGPoint) -> Bool { shown.contains(p) }

    /// 0…1 as 0…65535.
    public static func norm(_ f: Double) -> UInt16 {
        f.isNaN ? 0 : UInt16(max(0, min(65535, (f * 65535).rounded())))
    }
}
