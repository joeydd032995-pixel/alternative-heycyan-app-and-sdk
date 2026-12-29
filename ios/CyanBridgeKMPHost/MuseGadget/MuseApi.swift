import CryptoKit
import Foundation

/// HTTPS device API: fetch_vms, device_token/refresh (journaled rotation),
/// vm/wake. Same-origin redirects only so bearer tokens never leak.
enum MuseApi {
    static let defaultBase = "https://api.muse.ai"
    static let allowedBases: Set<String> = ["https://api.muse.ai", "https://hatch-api.meta.ai"]
    static let allowedNoiseHost = "hatch.metaaivm.com"
    static let userAgent = "musegadget/0.2.0 (yo1plus-glasses; iOS arm64) Swift"

    static func base(_ pairing: GadgetStore.Pairing?) -> String {
        if let url = pairing?.apiUrlV2, allowedBases.contains(url) { return url }
        return defaultBase
    }

    static func noiseHost(_ pairing: GadgetStore.Pairing?) -> String {
        if let host = pairing?.noiseHost, host == allowedNoiseHost { return host }
        return allowedNoiseHost
    }

    final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard let from = task.originalRequest?.url, let to = request.url,
                  from.scheme == to.scheme, from.host == to.host, from.port == to.port
            else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private static let guardDelegate = RedirectGuard()
    private static let session = URLSession(configuration: .ephemeral, delegate: guardDelegate, delegateQueue: nil)

    struct Response {
        var status: Int // 0 = transport failure, no usable answer
        var body: Data
        var headers: [String: String]
        var reachedServer: Bool // false = provably never used (connect/TLS/send failure)
    }

    static func request(method: String, url: String, bearer: String?,
                        jsonBody: [String: Any]?, apiVersion: Bool,
                        timeout: TimeInterval = 15) async -> Response {
        guard let endpoint = URL(string: url) else {
            return Response(status: 0, body: Data(), headers: [:], reachedServer: false)
        }
        var req = URLRequest(url: endpoint, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let bearer { req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        if apiVersion { req.setValue("1.0.0", forHTTPHeaderField: "X-API-Version") }
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: jsonBody)
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                return Response(status: 0, body: data, headers: [:], reachedServer: true)
            }
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                headers[String(describing: key).lowercased()] = String(describing: value)
            }
            return Response(status: http.statusCode, body: data, headers: headers, reachedServer: true)
        } catch let error as URLError {
            // Connect/TLS/send failures: request provably never used whole.
            let notUsed: Set<URLError.Code> = [
                .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                .secureConnectionFailed, .serverCertificateUntrusted,
                .notConnectedToInternet, .networkConnectionLost,
            ]
            let reached = !notUsed.contains(error.code)
            return Response(status: 0, body: Data(), headers: [:], reachedServer: reached)
        } catch {
            return Response(status: 0, body: Data(), headers: [:], reachedServer: true)
        }
    }

    struct Vm {
        var id: String
        var authToken: String
        var isDefault: Bool
    }

    /// Returns (status, vms). Status 0 = transport failure.
    static func fetchVms(base: String, accessToken: String) async -> (Int, [Vm]) {
        let resp = await request(method: "GET", url: base + "/fetch_vms",
                                 bearer: accessToken, jsonBody: nil, apiVersion: true)
        guard resp.status == 200,
              let obj = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any]
        else { return (resp.status, []) }
        if (obj["error_title"] as? String)?.isEmpty == false
            || (obj["backend_error_code"] as? String)?.isEmpty == false {
            return (resp.status, [])
        }
        guard let list = obj["vm_list"] as? [[String: Any]] else { return (resp.status, []) }
        var vms: [Vm] = []
        for entry in list {
            let url = (entry["vm_ws_url"] as? String) ?? (entry["vm_url"] as? String) ?? ""
            let token = entry["vm_auth_token"] as? String ?? ""
            guard !url.isEmpty, !token.isEmpty else { continue }
            var id = entry["vm_id"] as? String ?? ""
            if id.isEmpty, let host = URL(string: url)?.host, host.contains(".") {
                let label = String(host.split(separator: ".").first ?? "")
                if label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) { id = label }
            }
            guard !id.isEmpty else { continue }
            vms.append(Vm(id: id, authToken: token, isDefault: entry["default"] as? Bool ?? false))
        }
        return (resp.status, vms)
    }

    static func selectVm(_ vms: [Vm], preferred: String) -> Vm? {
        if !preferred.isEmpty, let match = vms.first(where: { $0.id == preferred }) { return match }
        if let def = vms.first(where: { $0.isDefault }) { return def }
        return vms.first
    }

    enum RefreshOutcome {
        case rotated
        case notUsed // provably not consumed; keep current pair
        case mayHaveRotated // journal stays; wait 300s before re-presenting
        case revoked // 401; unpair
    }

    private static var lastRefreshAttempt = Date.distantPast
    private static var refreshHoldUntil = Date.distantPast

    /// One attempt, journaled before send. Never blind-retries.
    static func refreshIfNeeded(force: Bool, log: @escaping (String) -> Void) async -> RefreshOutcome {
        guard var pairing = GadgetStore.pairing else { return .revoked }
        let age = Date().timeIntervalSince1970 - pairing.savedAt
        if !force && age < 3 * 3600 { return .notUsed }
        if Date() < refreshHoldUntil {
            log("refresh held until \(refreshHoldUntil)")
            return .mayHaveRotated
        }
        if !force && Date().timeIntervalSince(lastRefreshAttempt) < 300 { return .notUsed }
        lastRefreshAttempt = Date()

        let rawRefresh = pairing.refreshToken
        let hash = SHA256.hash(data: Data(rawRefresh.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let shortHash = String(hash.prefix(32))
        let cutBefore = (GadgetStore.journal?["hash"] as? String) == shortHash
        GadgetStore.journal = ["hash": shortHash, "started_at": Date().timeIntervalSince1970]
        guard GadgetStore.journal != nil else {
            log("refresh journal save failed; not sending")
            return .notUsed
        }

        let stripped = rawRefresh.split(separator: ":").last.map(String.init) ?? rawRefresh
        var body: [String: Any] = ["device_id": pairing.nodeId]
        if let sdk = GadgetStore.sdkToken, !sdk.isEmpty { body["sdk_token"] = sdk }
        let resp = await request(method: "POST", url: base(pairing) + "/device_token/refresh",
                                 bearer: "hatch_refresh:" + stripped,
                                 jsonBody: body, apiVersion: false)

        if resp.status == 200,
           let obj = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any] {
            let payload = (obj["payload"] as? [String: Any]) ?? obj
            if let access = payload["access_token"] as? String, !access.isEmpty,
               let refresh = payload["refresh_token"] as? String, !refresh.isEmpty {
                pairing.accessToken = access
                pairing.refreshToken = refresh
                pairing.savedAt = Date().timeIntervalSince1970
                GadgetStore.pairing = pairing
                GadgetStore.journal = nil
                log("device token rotated")
                return .rotated
            }
        }
        if resp.status == 401 {
            log(cutBefore ? "refresh 401 after cut-short rotation; unpairing (held)"
                          : "refresh 401; pairing revoked, unpairing")
            GadgetStore.unpair()
            return .revoked
        }
        let provablyNotUsed = !resp.reachedServer
            || (300...499).contains(resp.status)
            || resp.status == 503
        if provablyNotUsed {
            if !cutBefore { GadgetStore.journal = nil }
            log("refresh not used (status \(resp.status)); keeping current pair")
            return .notUsed
        }
        refreshHoldUntil = Date().addingTimeInterval(300)
        log("refresh may have rotated (status \(resp.status)); holding 300s")
        return .mayHaveRotated
    }

    private static var lastWake = Date.distantPast
    private static var wakeHolds: [String: Date] = [:]

    static func wake(vmId: String, log: @escaping (String) -> Void) async {
        guard let pairing = GadgetStore.pairing else { return }
        if Date().timeIntervalSince(lastWake) < 30 { return }
        if let hold = wakeHolds[vmId], Date() < hold { return }
        lastWake = Date()
        let resp = await request(method: "POST", url: base(pairing) + "/vm/wake",
                                 bearer: pairing.accessToken,
                                 jsonBody: ["vm_id": vmId], apiVersion: true, timeout: 10)
        log("vm wake \(vmId): status \(resp.status)")
        switch resp.status {
        case 401, 403, 404:
            wakeHolds[vmId] = Date().addingTimeInterval(600)
        case 429:
            let retry = Double(resp.headers["retry-after"] ?? "") ?? 60
            wakeHolds[vmId] = Date().addingTimeInterval(min(max(retry, 30), 3600))
        case 503:
            if let retry = Double(resp.headers["retry-after"] ?? "") {
                wakeHolds[vmId] = Date().addingTimeInterval(min(max(retry, 30), 3600))
            }
        default:
            break
        }
    }
}
