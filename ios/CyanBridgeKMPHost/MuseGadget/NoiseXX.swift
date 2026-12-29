import CryptoKit
import Foundation

/// Noise_XX_25519_AESGCM_SHA256 initiator + transport, reimplemented from
/// the SDK protocol spec (session-spec.md §2). Fresh ephemeral and static
/// per session; authentication is the WSS upgrade bearer.
final class NoiseXX {
    private var h: Data
    private var ck: Data
    private var k: SymmetricKey?
    private var nonce: UInt64 = 0
    private var ephemeral: Curve25519.KeyAgreement.PrivateKey?
    private var remoteEphemeral: Data?

    private var sendKey: SymmetricKey?
    private var recvKey: SymmetricKey?
    private var sendNonce: UInt64 = 0
    private var recvNonce: UInt64 = 0
    private(set) var established = false

    init() {
        var name = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
        while name.count < 32 { name.append(0) }
        h = name
        ck = name
        mixHash(Data()) // empty prologue
    }

    private func mixHash(_ data: Data) {
        var input = h
        input.append(data)
        h = Data(SHA256.hash(data: input))
    }

    private func mixKey(_ ikm: Data) {
        let temp = Data(HMAC<SHA256>.authenticationCode(for: ikm, using: SymmetricKey(data: ck)))
        ck = Data(HMAC<SHA256>.authenticationCode(for: Data([0x01]), using: SymmetricKey(data: temp)))
        var msg = ck
        msg.append(0x02)
        k = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: temp))))
        nonce = 0
    }

    private func encryptAndHash(_ plaintext: Data) -> Data? {
        let ciphertext: Data
        if let k {
            guard let sealed = seal(plaintext, key: k, counter: nonce, aad: h) else { return nil }
            ciphertext = sealed
            nonce += 1
        } else {
            ciphertext = plaintext
        }
        mixHash(ciphertext)
        return ciphertext
    }

    private func decryptAndHash(_ ciphertext: Data) -> Data? {
        let plaintext: Data
        if let k {
            guard let opened = open(ciphertext, key: k, counter: nonce, aad: h) else { return nil }
            plaintext = opened
            nonce += 1
        } else {
            plaintext = ciphertext
        }
        mixHash(ciphertext)
        return plaintext
    }

    private func seal(_ plaintext: Data, key: SymmetricKey, counter: UInt64, aad: Data) -> Data? {
        var nonceBytes = Data([0, 0, 0, 0])
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { nonceBytes.append(contentsOf: $0) }
        guard let gcmNonce = try? AES.GCM.Nonce(data: nonceBytes),
              let box = try? AES.GCM.seal(plaintext, using: key, nonce: gcmNonce, authenticating: aad)
        else { return nil }
        return box.ciphertext + box.tag
    }

    private func open(_ ciphertext: Data, key: SymmetricKey, counter: UInt64, aad: Data) -> Data? {
        guard ciphertext.count >= 16 else { return nil }
        var nonceBytes = Data([0, 0, 0, 0])
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { nonceBytes.append(contentsOf: $0) }
        guard let gcmNonce = try? AES.GCM.Nonce(data: nonceBytes),
              let box = try? AES.GCM.SealedBox(
                  nonce: gcmNonce,
                  ciphertext: ciphertext.prefix(ciphertext.count - 16),
                  tag: ciphertext.suffix(16))
        else { return nil }
        return try? AES.GCM.open(box, using: key, authenticating: aad)
    }

    private func dh(_ priv: Curve25519.KeyAgreement.PrivateKey, _ pubData: Data) -> Data? {
        guard pubData.count == 32, !Self.lowOrder.contains(pubData),
              let pub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: pubData),
              let shared = try? priv.sharedSecretFromKeyAgreement(with: pub)
        else { return nil }
        let bytes = shared.withUnsafeBytes { Data($0) }
        guard bytes.contains(where: { $0 != 0 }) else { return nil }
        return bytes
    }

    private static let lowOrder: Set<Data> = [
        Data(repeating: 0, count: 32),
        Data([1] + [UInt8](repeating: 0, count: 31)),
        Data([0xe0, 0xeb, 0x7a, 0x7c, 0x3b, 0x41, 0xb8, 0xae, 0x16, 0x56, 0xe3, 0xfa, 0xf1, 0x9f, 0xc4, 0x6a,
              0xda, 0x09, 0x8d, 0xeb, 0x9c, 0x32, 0xb1, 0xfd, 0x86, 0x62, 0x05, 0x16, 0x5f, 0x49, 0xb8, 0x00]),
        Data([0x5f, 0x9c, 0x95, 0xbc, 0xa3, 0x50, 0x8c, 0x24, 0xb1, 0xd0, 0xb1, 0x55, 0x9c, 0x83, 0xef, 0x5b,
              0x04, 0x44, 0x5c, 0xc4, 0x58, 0x1c, 0x8e, 0x86, 0xd8, 0x22, 0x4e, 0xdd, 0xd0, 0x9f, 0x11, 0x57]),
        Data([0xec] + [UInt8](repeating: 0xff, count: 30) + [0x7f]),
        Data([0xed] + [UInt8](repeating: 0xff, count: 30) + [0x7f]),
        Data([0xee] + [UInt8](repeating: 0xff, count: 30) + [0x7f]),
    ]

    /// -> msg1: e_pub (32B)
    func writeMessage1() -> Data? {
        let e = Curve25519.KeyAgreement.PrivateKey()
        ephemeral = e
        let ePub = e.publicKey.rawRepresentation
        mixHash(ePub)
        guard encryptAndHash(Data()) != nil else { return nil }
        var msg = Data()
        msg.append(ePub)
        return msg
    }

    /// <- msg2, then -> msg3. Returns msg3 or nil on any failure.
    func readMessage2WriteMessage3(_ msg2: Data) -> Data? {
        guard let e = ephemeral, msg2.count >= 96 else { return nil }
        let rePub = Data(msg2.prefix(32))
        remoteEphemeral = rePub
        mixHash(rePub)
        guard let ee = dh(e, rePub) else { return nil }
        mixKey(ee)
        guard let rsPub = decryptAndHash(Data(msg2[32..<80])), rsPub.count == 32 else { return nil }
        guard let es = dh(e, rsPub) else { return nil }
        mixKey(es)
        guard decryptAndHash(Data(msg2[80...])) != nil else { return nil }

        let s = Curve25519.KeyAgreement.PrivateKey()
        guard let encStatic = encryptAndHash(s.publicKey.rawRepresentation) else { return nil }
        guard let se = dh(s, rePub) else { return nil }
        mixKey(se)
        guard let encPayload = encryptAndHash(Data()) else { return nil }

        // split: k1 send, k2 recv; HKDF(ck, ikm="")
        let temp = Data(HMAC<SHA256>.authenticationCode(for: Data(), using: SymmetricKey(data: ck)))
        let k1 = Data(HMAC<SHA256>.authenticationCode(for: Data([0x01]), using: SymmetricKey(data: temp)))
        var msg = k1
        msg.append(0x02)
        let k2 = Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: temp)))
        sendKey = SymmetricKey(data: k1)
        recvKey = SymmetricKey(data: k2)
        sendNonce = 0
        recvNonce = 0
        established = true

        var out = Data()
        out.append(encStatic)
        out.append(encPayload)
        return out
    }

    func encryptTransport(_ plaintext: Data) -> Data? {
        guard established, let sendKey else { return nil }
        let sealed = seal(plaintext, key: sendKey, counter: sendNonce, aad: Data())
        if sealed != nil { sendNonce += 1 }
        return sealed
    }

    func decryptTransport(_ ciphertext: Data) -> Data? {
        guard established, let recvKey else { return nil }
        let opened = open(ciphertext, key: recvKey, counter: recvNonce, aad: Data())
        if opened != nil { recvNonce += 1 }
        return opened
    }
}
