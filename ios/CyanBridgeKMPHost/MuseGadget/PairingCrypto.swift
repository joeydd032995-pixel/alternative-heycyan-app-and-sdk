import Security
import CryptoKit
import Foundation

/// Link-setup v5 pairing crypto, reimplemented from the SDK protocol spec
/// (pairing-spec.md): P-256 ECDH, HKDF-SHA256 session secret, expand-only
/// directional keys, AES-256-GCM records with directional counters.
final class PairingSession {
    enum State { case waitFinished, ready, provisioning }
    private(set) var state: State = .waitFinished
    private(set) var deadline = Date().addingTimeInterval(60)

    let sessionIdB64: String
    private let rxKey: SymmetricKey // mobile -> device (decrypt inbound)
    private let txKey: SymmetricKey // device -> mobile (encrypt outbound)
    private var rxCounter: UInt64 = 0
    private var txCounter: UInt64 = 0

    private init(sessionIdB64: String, rxKey: SymmetricKey, txKey: SymmetricKey) {
        self.sessionIdB64 = sessionIdB64
        self.rxKey = rxKey
        self.txKey = txKey
    }

    var expired: Bool { Date() > deadline }
    var rxCount: UInt64 { rxCounter }

    func markReady() { state = .ready; deadline = Date().addingTimeInterval(120) }
    func markProvisioning() { state = .provisioning; deadline = Date().addingTimeInterval(120) }
    func extendProvisioning() { deadline = Date().addingTimeInterval(120) }

    /// Validate hello, derive keys, return (session, pairing_ready JSON string).
    static func start(hello: [String: Any]) -> (PairingSession, String)? {
        guard let version = hello["version"] as? NSNumber,
              !(hello["version"] is Bool), version.doubleValue == 5,
              hello["pairing_auth"] as? String == "none",
              hello["pairing_policy"] as? String == "confirm_app",
              let mobilePubB64 = hello["mobile_pub"] as? String,
              let mobileNonceB64 = hello["mobile_nonce"] as? String,
              let mobilePubData = B64Url.decode(mobilePubB64), mobilePubData.count == 65,
              mobilePubData.first == 0x04,
              let mobileNonce = B64Url.decode(mobileNonceB64), mobileNonce.count == 16,
              let mobilePub = try? P256.KeyAgreement.PublicKey(x963Representation: mobilePubData)
        else { return nil }

        let devicePriv = P256.KeyAgreement.PrivateKey()
        let devicePubData = devicePriv.publicKey.x963Representation
        var deviceNonce = Data(count: 16)
        _ = deviceNonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }

        // Canonical re-encoding for transcript lines.
        let mobilePubCanon = B64Url.encode(mobilePubData)
        let devicePubCanon = B64Url.encode(devicePubData)
        let mobileNonceCanon = B64Url.encode(mobileNonce)
        let deviceNonceCanon = B64Url.encode(deviceNonce)

        let transcript = [
            "hatch-link-pairing-v5",
            "version=5",
            "initiator_role=mobile",
            "responder_role=link",
            "device_id=\(GadgetStore.deviceId)",
            "node_id=\(GadgetStore.nodeId)",
            "mac=\(GadgetStore.mac)",
            "model=hatch_link",
            "firmware_version=\(GadgetStore.firmwareVersion)",
            "selected_cipher_suite=p256-hkdf-sha256-aes-gcm-v1",
            "pairing_auth=none",
            "pairing_auth_epoch=0",
            "pairing_policy=confirm_app",
            "confirm_timeout_seconds=0",
            "mobile_pub=\(mobilePubCanon)",
            "device_pub=\(devicePubCanon)",
            "mobile_nonce=\(mobileNonceCanon)",
            "device_nonce=\(deviceNonceCanon)",
        ].joined(separator: "\n")
        let transcriptHash = Data(SHA256.hash(data: Data(transcript.utf8)))

        guard let shared = try? devicePriv.sharedSecretFromKeyAgreement(with: mobilePub) else { return nil }
        let ecdh = shared.withUnsafeBytes { Data($0) }
        guard ecdh.count == 32 else { return nil }

        var saltInput = Data()
        saltInput.append(mobileNonce)
        saltInput.append(deviceNonce)
        saltInput.append(transcriptHash)
        let salt = Data(SHA256.hash(data: saltInput))

        let label = Data("hatch-link ble setup v1".utf8)
        let sessionSecret = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ecdh),
            salt: salt, info: label, outputByteCount: 32)

        func expand(_ info: String) -> SymmetricKey {
            var msg = Data(info.utf8)
            msg.append(0x01)
            let mac = HMAC<SHA256>.authenticationCode(for: msg, using: sessionSecret)
            return SymmetricKey(data: Data(mac))
        }
        let rxKey = expand("mobile->device")
        let txKey = expand("device->mobile")

        var sidInput = Data("hatch-link session id v1".utf8)
        sidInput.append(transcriptHash)
        sidInput.append(ecdh)
        let sessionId = Data(SHA256.hash(data: sidInput).prefix(16))
        let sessionIdB64 = B64Url.encode(sessionId)

        let ready = "{\"type\":\"pairing_ready\",\"version\":5,"
            + "\"device_id\":\"\(GadgetStore.deviceId)\","
            + "\"node_id\":\"\(GadgetStore.nodeId)\","
            + "\"mac\":\"\(GadgetStore.mac)\","
            + "\"model\":\"hatch_link\","
            + "\"firmware_version\":\"\(GadgetStore.firmwareVersion)\","
            + "\"pairing_auth\":\"none\",\"pairing_auth_epoch\":0,"
            + "\"pairing_policy\":\"confirm_app\","
            + "\"device_pub\":\"\(devicePubCanon)\","
            + "\"device_nonce\":\"\(deviceNonceCanon)\","
            + "\"transcript_hash\":\"\(B64Url.encode(transcriptHash))\","
            + "\"session_id\":\"\(sessionIdB64)\"}"

        return (PairingSession(sessionIdB64: sessionIdB64, rxKey: rxKey, txKey: txKey), ready)
    }

    private func nonce(direction: UInt8, counter: UInt64) -> AES.GCM.Nonce? {
        var bytes = Data([direction, 0, 0, 0])
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { bytes.append(contentsOf: $0) }
        return try? AES.GCM.Nonce(data: bytes)
    }

    /// Decrypt an inbound pairing_encrypted envelope; nil = fatal, reset.
    func open(envelope: [String: Any]) -> Data? {
        guard !expired,
              envelope["session_id"] as? String == sessionIdB64,
              let counterStr = envelope["counter"] as? String,
              let counter = UInt64(counterStr), counter == rxCounter,
              let ctB64 = envelope["ciphertext"] as? String,
              let tagB64 = envelope["tag"] as? String,
              let ciphertext = B64Url.decode(ctB64, maxLength: 16384),
              let tag = B64Url.decode(tagB64), tag.count == 16,
              let nonce = nonce(direction: 0, counter: counter),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        else { return nil }
        let aad = Data("hatch-link ble setup v1|\(sessionIdB64)|m2d|\(counter)".utf8)
        guard let plain = try? AES.GCM.open(box, using: rxKey, authenticating: aad) else { return nil }
        rxCounter += 1
        return plain
    }

    /// Encrypt a plaintext JSON string into an outbound envelope JSON string.
    func seal(plaintext: String) -> String? {
        guard let nonce = nonce(direction: 1, counter: txCounter) else { return nil }
        let aad = Data("hatch-link ble setup v1|\(sessionIdB64)|d2m|\(txCounter)".utf8)
        guard let box = try? AES.GCM.seal(Data(plaintext.utf8), using: txKey, nonce: nonce, authenticating: aad)
        else { return nil }
        let counter = txCounter
        txCounter += 1
        return "{\"type\":\"pairing_encrypted\",\"session_id\":\"\(sessionIdB64)\","
            + "\"counter\":\"\(counter)\","
            + "\"ciphertext\":\"\(B64Url.encode(box.ciphertext))\","
            + "\"tag\":\"\(B64Url.encode(box.tag))\"}"
    }

    func sealStatus(_ status: String, sdkToken: String? = nil) -> String? {
        var plain = "{\"type\":\"status\",\"status\":\"\(status)\""
        if let sdkToken, !sdkToken.isEmpty {
            plain += ",\"sdk_token\":\"\(sdkToken)\""
        }
        plain += "}"
        return seal(plaintext: plain)
    }
}
