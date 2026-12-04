// The sink's side of MS-MICE's DTLS handshake, for the fake sink and the DTLS tests: luchd's dtls.rs `Server`
// ported. A cookie round first, a certificate request (split in two fragments, as a stack with a small MTU sends it)
// when `askCert`.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
@testable import LuchTV

final class DTLSServer {
    typealias D = DTLS
    var layer = DTLS.Layer()
    let me = DTLS.Identity(name: "Living room TV")
    let cookie = DTLS.random(16)
    let askCert: Bool
    let random = DTLS.random(32)
    private var clientRandom: [UInt8] = []
    private var key: P256.KeyAgreement.PrivateKey?
    private var master: [UInt8] = []
    private var clientCert: [UInt8] = []

    init(askCert: Bool) {
        self.askCert = askCert
    }

    func handle(_ d: [UInt8]) throws -> (send: [[UInt8]], done: DTLS.Session?) {
        var send: [[UInt8]] = []
        for rec in try D.split(d) {
            var none: [[UInt8]] = []
            for (ht, m) in try layer.takeIn(rec, app: &none) {
                let body = Array(m[12...])
                switch ht {
                case D.htClientHello:
                    clientRandom = Array(body[2..<34])
                    let (_, at) = try D.vec(body, 34, 1)
                    let (theirs, at2) = try D.vec(body, at, 1)
                    let (suites, _) = try D.vec(body, at2, 2)
                    if theirs != cookie {
                        var hv = D.version
                        D.putVec(&hv, 1, cookie)
                        layer.handshake(D.htHelloVerify, hv, keep: false)
                        send.append(layer.take())
                        continue
                    }
                    guard stride(from: 0, to: suites.count, by: 2).contains(where: {
                        Array(suites[$0..<$0 + 2]) == D.be16(Int(D.ecdheECDSA))
                    }) else { throw D.Failure("the client offers no ECDHE-ECDSA-AES128-GCM") }
                    layer.transcript = m
                    var sh = D.version + random + [0] + D.be16(Int(D.ecdheECDSA)) + [0]
                    var ext = D.be16(0xff01)
                    D.putVec(&ext, 2, [0])
                    D.putVec(&sh, 2, ext)
                    layer.handshake(D.htServerHello, sh)
                    layer.handshake(D.htCertificate, me.certificateMsg)
                    let k = P256.KeyAgreement.PrivateKey()
                    key = k
                    var params: [UInt8] = [3] + D.be16(Int(D.secp256r1))
                    D.putVec(&params, 1, Array(k.publicKey.x963Representation))
                    var ske = params + D.be16(Int(D.ecdsaSHA256))
                    D.putVec(&ske, 2, me.sign(clientRandom + random + params))
                    layer.handshake(D.htServerKeyExchange, ske)
                    if askCert {
                        var cr: [UInt8] = [1, 64] // rsa_sign, ecdsa_sign
                        D.putVec(&cr, 2, D.be16(Int(D.ecdsaSHA256)))
                        D.putVec(&cr, 2, [])
                        let seq = layer.sendMsgSeq
                        layer.transcript += DTLS.Layer.header(D.htCertificateRequest, cr.count, seq) + cr
                        layer.sendMsgSeq += 1
                        for (off, part) in [(0, Array(cr[0..<3])), (3, Array(cr[3...]))] {
                            let f = [D.htCertificateRequest] + D.be24(cr.count) + D.be16(seq) + D.be24(off)
                                + D.be24(part.count) + part
                            layer.record(D.ctHandshake, f)
                        }
                    }
                    layer.handshake(D.htServerHelloDone, [])
                    send.append(layer.take())
                case D.htCertificate:
                    layer.transcript += m
                    let (list, _) = try D.vec(body, 0, 3)
                    clientCert = try D.vec(list, 0, 3).0
                case D.htClientKeyExchange:
                    layer.transcript += m
                    let (point, _) = try D.vec(body, 0, 1)
                    let peer = try P256.KeyAgreement.PublicKey(x963Representation: point)
                    let pms = try key!.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Array($0) }
                    master = D.masterSecret(pms, client: clientRandom, server: random)
                    let (cw, sw) = D.keys(master, client: clientRandom, server: random)
                    layer.read = cw
                    layer.write = sw
                case D.htCertificateVerify:
                    let alg = UInt16(try D.u16(body, 0))
                    let (sig, _) = try D.vec(body, 2, 2)
                    try D.verify(cert: clientCert, alg: alg, msg: layer.transcript, sig: sig)
                    layer.transcript += m
                case D.htFinished:
                    if askCert && clientCert.isEmpty { throw D.Failure("the client sent no certificate") }
                    guard body == D.prf(master, "client finished", layer.hash, 12) else {
                        throw D.Failure("the client's Finished does not match")
                    }
                    layer.transcript += m
                    layer.changeCipher()
                    layer.handshake(D.htFinished, D.prf(master, "server finished", layer.hash, 12))
                    send.append(layer.take())
                    let s = DTLS.Session(layer: layer, master: master, clientRandom: clientRandom, serverRandom: random)
                    layer = DTLS.Layer()
                    return (send, s)
                default:
                    throw D.Failure("handshake message \(ht) out of turn")
                }
            }
        }
        return (send, nil)
    }
}
