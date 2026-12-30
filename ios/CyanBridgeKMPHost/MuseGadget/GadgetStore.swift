import Foundation
import Security

/// Keychain persistence for Muse Gadget pairing: SDK token, device tokens,
/// rotation journal. Nothing here is ever logged or committed.
enum GadgetStore {
    private static let service = "com.cyanbridge.musegadget"

    static func set(_ account: String, _ value: String?) {
        delete(account)
        guard let value, !value.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data(value.utf8),
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // Identity: stable locally-administered MAC-shaped value (spike key kept
    // so MuseGadgetF79800 identity survives the upgrade).
    static var mac: String {
        let key = "museGadgetSpikeMac"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        var octets = (0..<6).map { _ in UInt8.random(in: 0...255) }
        octets[0] = (octets[0] & 0xFC) | 0x02
        let value = octets.map { String(format: "%02x", $0) }.joined(separator: ":")
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    static var suffix: String { String(mac.replacingOccurrences(of: ":", with: "").suffix(6)) }
    static var nodeId: String { Self.get("node_id") ?? ("gadget-" + suffix) }
    static var bleName: String { "MuseGadget" + suffix.uppercased() }
    static var deviceId: String { "hatch-link:" + mac }
    static let firmwareVersion = "0.2.0-ember"

    // Ember endpoint (watch triggers / object memory checks). URL is
    // the stable proxy; token is the same bearer key as the remote
    // model server, pasted once in the panel, Keychain only.
    static var endpointUrl: String {
        get {
            UserDefaults.standard.string(forKey: "museGadgetEndpointUrl")
                ?? "https://ember-glasses-proxy.vercel.app"
        }
        set { UserDefaults.standard.set(newValue, forKey: "museGadgetEndpointUrl") }
    }

    static var endpointToken: String? {
        get { Self.get("endpoint_token") }
        set { Self.set("endpoint_token", newValue) }
    }

    static var sdkToken: String? {
        get { Self.get("sdk_token") }
        set { Self.set("sdk_token", newValue) }
    }

    struct Pairing: Codable {
        var accessToken: String
        var refreshToken: String
        var savedAt: Double
        var nodeId: String
        var username: String
        var apiUrlV2: String
        var noiseHost: String
        var preferredVmId: String
    }

    static var pairing: Pairing? {
        get {
            guard let raw = get("pairing"),
                  let data = raw.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(Pairing.self, from: data)
        }
        set {
            guard let newValue,
                  let data = try? JSONEncoder().encode(newValue) else {
                set("pairing", nil)
                return
            }
            set("pairing", String(decoding: data, as: UTF8.self))
            set("node_id", newValue.nodeId)
        }
    }

    static var isPaired: Bool { pairing != nil }

    static func unpair() {
        set("pairing", nil)
        set("journal", nil)
    }

    // Rotation journal: {"hash": "...", "started_at": unix}
    static var journal: [String: Any]? {
        get {
            guard let raw = get("journal"),
                  let data = raw.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        set {
            guard let newValue,
                  let data = try? JSONSerialization.data(withJSONObject: newValue) else {
                set("journal", nil)
                return
            }
            set("journal", String(decoding: data, as: UTF8.self))
        }
    }
}

enum B64Url {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ string: String, maxLength: Int = 4096) -> Data? {
        guard !string.isEmpty, string.count <= maxLength, string.count % 4 != 1,
              string.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        else { return nil }
        var b64 = string.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64.append("=") }
        return Data(base64Encoded: b64)
    }
}
