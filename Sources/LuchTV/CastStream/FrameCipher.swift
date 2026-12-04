// Cast Streaming's frame encryption: AES-128 in counter mode, the key and the IV mask from the OFFER. Every frame
// starts its own counter at the mask with the frame id XORed into bytes 8..12, big-endian (Open Screen's
// `FrameCrypto::Crypt`); the 128-bit counter then counts up one per block. Counter mode is its own inverse, so the
// fake receiver decrypts with the same call. The same as luchd/src/tv/cast_stream/crypto.rs, with CommonCrypto's AES.
// SPDX-License-Identifier: GPL-3.0-or-later
import CommonCrypto
import Foundation

/// One stream's cipher. Not shared between threads: the sender keeps it under its own lock.
public final class FrameCipher {
    private var cryptor: CCCryptorRef?
    private let mask: [UInt8]

    public init(key: [UInt8], mask: [UInt8]) {
        precondition(key.count == 16 && mask.count == 16, "AES-128: a 16-byte key and mask")
        self.mask = mask
        // ECB over counter blocks made here: the counter's carry runs through all 128 bits, as Open Screen's does.
        let status = CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                                     key, key.count, nil, &cryptor)
        precondition(status == kCCSuccess, "AES-128 with a 16-byte key is always valid")
    }

    deinit {
        if let cryptor { CCCryptorRelease(cryptor) }
    }

    /// Encrypts (or decrypts) `data` in place as frame `frameID`.
    public func apply(_ frameID: UInt32, _ data: inout [UInt8]) {
        guard !data.isEmpty else { return }
        var start = mask
        withUnsafeBytes(of: frameID.bigEndian) { id in
            for i in 0..<4 { start[8 + i] ^= id[i] }
        }
        let blocks = (data.count + 15) / 16
        var counter = start
        var stream = [UInt8](repeating: 0, count: blocks * 16)
        for b in 0..<blocks {
            stream.replaceSubrange(b * 16..<b * 16 + 16, with: counter)
            // +1 on the 128-bit big-endian count.
            var i = 15
            while i >= 0 {
                counter[i] &+= 1
                if counter[i] != 0 { break }
                i -= 1
            }
        }
        var moved = 0
        let n = stream.count
        stream.withUnsafeMutableBytes { buf in
            _ = CCCryptorUpdate(cryptor, buf.baseAddress, n, buf.baseAddress, n, &moved)
        }
        for i in 0..<data.count { data[i] ^= stream[i] }
    }
}
