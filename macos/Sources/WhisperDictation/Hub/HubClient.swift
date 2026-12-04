import CryptoKit
import Foundation
import Security

// Connection to the Whisper Hub on the home NAS (hub/API.md). Only private addresses, HTTPS with
// a pinned certificate fingerprint, a per-device token kept in the Keychain.

nonisolated enum HubError: LocalizedError {
    case notPaired
    case notPrivate(String)
    case pinning
    case http(Int, String)
    case badLink

    var errorDescription: String? {
        switch self {
        case .notPaired: "Nicht mit dem Heimserver gekoppelt."
        case .notPrivate(let h): "„\(h)“ ist keine Adresse im Heimnetz – aus Sicherheitsgründen gesperrt."
        case .pinning: "Das Zertifikat des Servers passt nicht zum gekoppelten Heimserver. Verbindung abgelehnt."
        case .http(let code, let body): "Heimserver antwortet \(code): \(body.prefix(160))"
        case .badLink: "Kopplungslink ungültig."
        }
    }
}

nonisolated struct HubEndpoint: Sendable, Equatable {
    var host: String
    var port: Int
    var fingerprint: String

    var base: URL { URL(string: "https://\(host):\(port)/v1")! }

    /// Only RFC 1918 / link-local / `.local` – never anything that could leave the home network.
    static func isPrivate(_ host: String) -> Bool {
        if host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (192, 168), (127, _), (169, 254): return true
        case (172, 16...31): return true
        default: return false
        }
    }

    /// `whisperhub://pair?host=…&port=…&fp=…&code=…&name=…`
    static func parse(link: String) -> (HubEndpoint, code: String)? {
        guard let comps = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              comps.scheme == "whisperhub" else { return nil }
        var q: [String: String] = [:]
        for item in comps.queryItems ?? [] { q[item.name] = item.value }
        guard let host = q["host"], let fp = q["fp"], let code = q["code"] else { return nil }
        return (HubEndpoint(host: host, port: Int(q["port"] ?? "") ?? 8765, fingerprint: fp.lowercased()), code)
    }
}

nonisolated enum HubKeychain {
    static let service = "io.whisperdictation.hub"

    static func save(_ token: String) {
        delete()
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: "token", kSecValueData as String: Data(token.utf8),
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        SecItemAdd(item as CFDictionary, nil)
    }

    static func load() -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: "token", kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: "token"] as CFDictionary)
    }
}

/// Accepts exactly one certificate: the one whose SHA-256 was stored at pairing.
nonisolated final class PinningDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    let fingerprint: String
    init(fingerprint: String) { self.fingerprint = fingerprint.lowercased() }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let hash = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        if hash == fingerprint {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

nonisolated struct HubChange: Decodable, Sendable {
    let path: String
    let rev: Int
    let sha256: String
    let size: Int
    let deleted: Bool
}

nonisolated struct HubJob: Decodable, Sendable {
    let id: Int
    let kind: String
    let base: String
    let params: [String: String]?

    enum CodingKeys: String, CodingKey { case id, kind, base, params }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        base = try c.decode(String.self, forKey: .base)
        // params values may be strings or other JSON – keep the strings.
        if let raw = try? c.decode([String: AnyDecodable].self, forKey: .params) {
            params = raw.compactMapValues { $0.string }
        } else { params = nil }
    }
}

nonisolated struct AnyDecodable: Decodable, Sendable {
    let string: String?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { string = s }
        else if let b = try? c.decode(Bool.self) { string = b ? "true" : "false" }
        else if let d = try? c.decode(Double.self) { string = String(d) }
        else { string = nil }
    }
}

nonisolated final class HubClient: @unchecked Sendable {
    let endpoint: HubEndpoint
    private let token: String?
    private let session: URLSession

    init(endpoint: HubEndpoint, token: String?) throws {
        guard HubEndpoint.isPrivate(endpoint.host) else { throw HubError.notPrivate(endpoint.host) }
        self.endpoint = endpoint
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        config.waitsForConnectivity = false
        session = URLSession(configuration: config, delegate: PinningDelegate(fingerprint: endpoint.fingerprint), delegateQueue: nil)
    }

    /// Paired client from the stored settings, or nil.
    @MainActor static func current() -> HubClient? {
        let c = ConfigStore.shared.config
        guard c.hubEnabled, !c.hubHost.isEmpty, !c.hubFingerprint.isEmpty, let token = HubKeychain.load() else { return nil }
        return try? HubClient(endpoint: HubEndpoint(host: c.hubHost, port: c.hubPort, fingerprint: c.hubFingerprint), token: token)
    }

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil,
                         contentType: String? = "application/json", headers: [String: String] = [:],
                         timeout: TimeInterval = 60) async throws -> (Data, Int) {
        var comps = URLComponents(url: endpoint.base.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let contentType, body != nil { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        do {
            let (data, response) = try await session.data(for: req)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch let error as URLError where error.code == .cancelled || error.code == .serverCertificateUntrusted
                                                || error.code == .secureConnectionFailed {
            throw HubError.pinning
        }
    }

    private func json(_ method: String, _ path: String, _ object: [String: Any]? = nil, query: [URLQueryItem] = [],
                      timeout: TimeInterval = 60) async throws -> [String: Any] {
        let body = try object.map { try JSONSerialization.data(withJSONObject: $0) }
        let (data, status) = try await request(method, path, query: query, body: body, timeout: timeout)
        guard (200..<300).contains(status) else { throw HubError.http(status, String(decoding: data, as: UTF8.self)) }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func health() async throws -> [String: Any] { try await json("GET", "health", timeout: 6) }

    func pair(code: String, device: String) async throws -> String {
        let r = try await json("POST", "pair", ["code": code, "device": device, "platform": "macos"])
        guard let token = r["token"] as? String else { throw HubError.http(0, "kein Token") }
        return token
    }

    func changes(since: Int, wait: Int) async throws -> (rev: Int, files: [HubChange]) {
        let (data, status) = try await request("GET", "changes", query: [.init(name: "since", value: String(since)),
                                                                          .init(name: "wait", value: String(wait))],
                                               timeout: TimeInterval(wait + 30))
        guard status == 200 else { throw HubError.http(status, String(decoding: data, as: UTF8.self)) }
        struct R: Decodable { let rev: Int; let files: [HubChange] }
        let r = try JSONDecoder().decode(R.self, from: data)
        return (r.rev, r.files)
    }

    func download(_ path: String) async throws -> Data {
        let (data, status) = try await request("GET", "files/\(path)", timeout: 1800)
        guard status == 200 else { throw HubError.http(status, String(decoding: data.prefix(200), as: UTF8.self)) }
        return data
    }

    /// PUT a file; returns its new rev, or nil on a 409 conflict.
    func upload(_ path: String, data: Data, ifMatch: Int?) async throws -> Int? {
        var headers: [String: String] = [:]
        if let ifMatch { headers["If-Match"] = String(ifMatch) }
        let (body, status) = try await request("PUT", "files/\(path)", body: data, contentType: "application/octet-stream",
                                               headers: headers, timeout: 1800)
        if status == 409 { return nil }
        guard status == 200 else { throw HubError.http(status, String(decoding: body, as: UTF8.self)) }
        return (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["rev"] as? Int
    }

    func delete(_ path: String) async throws {
        let (body, status) = try await request("DELETE", "files/\(path)")
        guard status == 200 || status == 404 else { throw HubError.http(status, String(decoding: body, as: UTF8.self)) }
    }

    func claim(worker: String, kinds: [String], speed: Double) async throws -> HubJob? {
        let body = try JSONSerialization.data(withJSONObject: ["worker": worker, "kinds": kinds, "speed": speed])
        let (data, status) = try await request("POST", "jobs/claim", body: body)
        if status == 204 { return nil }
        guard status == 200 else { throw HubError.http(status, String(decoding: data, as: UTF8.self)) }
        return try JSONDecoder().decode(HubJob.self, from: data)
    }

    func heartbeat(_ job: Int) async throws {
        _ = try await json("POST", "jobs/\(job)/progress", [:])
    }

    func done(_ job: Int, postDone: Bool, result: [String: Any]? = nil) async throws {
        var body: [String: Any] = ["post_done": postDone]
        if let result { body["result"] = result }
        _ = try await json("POST", "jobs/\(job)/done", body)
    }

    func fail(_ job: Int, error: String) async throws {
        _ = try await json("POST", "jobs/\(job)/fail", ["error": error])
    }
}
