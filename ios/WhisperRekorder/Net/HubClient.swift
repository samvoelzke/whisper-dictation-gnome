import Foundation

nonisolated enum HubError: LocalizedError, Sendable {
    case notPaired
    case notPrivate(String)
    case pinMismatch
    case unreachable
    case unauthorized
    case badCode
    case conflict(Int?)
    case http(Int, String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notPaired: "Nicht mit dem Heimserver gekoppelt."
        case .notPrivate(let host): "„\(host)“ ist keine Adresse im Heimnetz oder VPN – Verbindung verweigert."
        case .pinMismatch: "Das Zertifikat des Servers passt nicht zum gespeicherten Fingerabdruck. Verbindung abgelehnt."
        case .unreachable: "Heimserver nicht erreichbar. Bist du im WLAN zu Hause oder im VPN?"
        case .unauthorized: "Dieses iPhone ist nicht mehr am Heimserver angemeldet. Bitte neu koppeln."
        case .badCode: "Kopplungscode ungültig oder abgelaufen."
        case .conflict: "Die Datei wurde inzwischen geändert."
        case .http(let code, let msg): "Serverfehler \(code)\(msg.isEmpty ? "" : ": \(msg)")"
        case .badResponse: "Unerwartete Antwort vom Server."
        }
    }

    /// Worth retrying later (network), as opposed to a permanent refusal.
    var isConnectivity: Bool {
        switch self {
        case .unreachable: true
        default: false
        }
    }
}

/// One host of the hub with the pinned session. All paths are relative to `/v1`.
nonisolated struct HubClient: Sendable {
    let host: String
    let port: Int
    let token: String?
    let session: URLSession

    init(host: String, port: Int, token: String?, session: URLSession) throws {
        guard HubSecurity.isPrivateHost(host) else { throw HubError.notPrivate(host) }
        self.host = host; self.port = port; self.token = token; self.session = session
    }

    static func encodePath(_ path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#;%")
        return path.split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
    }

    func url(_ path: String, query: [URLQueryItem] = []) throws -> URL {
        var c = URLComponents()
        c.scheme = "https"
        c.host = host
        c.port = port
        c.percentEncodedPath = "/v1/" + Self.encodePath(path)
        if !query.isEmpty { c.queryItems = query }
        guard let url = c.url, let h = url.host(), HubSecurity.isPrivateHost(h) else { throw HubError.notPrivate(host) }
        return url
    }

    func request(_ method: String, _ path: String, query: [URLQueryItem] = [], timeout: TimeInterval = 20) throws -> URLRequest {
        var r = URLRequest(url: try url(path, query: query), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        r.httpMethod = method
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        r.setValue("WhisperRekorder-iOS", forHTTPHeaderField: "User-Agent")
        return r
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw HubError.badResponse }
            return (data, http)
        } catch let error as URLError {
            throw Self.map(error)
        }
    }

    static func map(_ error: URLError) -> HubError {
        if error.code == .cancelled && PinLog.failedRecently() { return .pinMismatch }
        if error.code == .serverCertificateUntrusted || error.code == .serverCertificateHasUnknownRoot
            || error.code == .secureConnectionFailed, PinLog.failedRecently() { return .pinMismatch }
        return .unreachable
    }

    @discardableResult
    func check(_ data: Data, _ http: HTTPURLResponse) throws -> Data {
        switch http.statusCode {
        case 200..<300: return data
        case 401: throw HubError.unauthorized
        case 409:
            let rev = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["rev"] as? Int
            throw HubError.conflict(rev)
        default:
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String ?? ""
            throw HubError.http(http.statusCode, detail)
        }
    }

    func json<T: Decodable>(_ type: T.Type, _ request: URLRequest) async throws -> T {
        let (data, http) = try await send(request)
        try check(data, http)
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw HubError.badResponse }
    }

    func jsonBody(_ request: inout URLRequest, _ object: [String: Any]) {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: object)
    }

    // MARK: Endpoints

    func health(timeout: TimeInterval = 5) async throws -> HubHealth {
        try await json(HubHealth.self, request("GET", "health", timeout: timeout))
    }

    func pair(code: String, device: String) async throws -> PairResponse {
        var r = try request("POST", "pair")
        jsonBody(&r, ["code": code, "device": device, "platform": "ios"])
        let (data, http) = try await send(r)
        if http.statusCode == 403 { throw HubError.badCode }
        try check(data, http)
        guard let out = try? JSONDecoder().decode(PairResponse.self, from: data) else { throw HubError.badResponse }
        return out
    }

    func changes(since: Int, wait: Int) async throws -> HubChanges {
        try await json(HubChanges.self, request("GET", "changes",
                                                query: [.init(name: "since", value: "\(since)"), .init(name: "wait", value: "\(wait)")],
                                                timeout: TimeInterval(wait + 20)))
    }

    /// File contents, or nil if it does not exist (404).
    func file(_ path: String) async throws -> Data? {
        let (data, http) = try await send(request("GET", "files/" + path, timeout: 60))
        if http.statusCode == 404 { return nil }
        return try check(data, http)
    }

    /// Downloads a (large) file to `destination`.
    func download(_ path: String, to destination: URL) async throws {
        let r = try request("GET", "files/" + path, timeout: 120)
        do {
            let (tmp, response) = try await session.download(for: r)
            guard let http = response as? HTTPURLResponse else { throw HubError.badResponse }
            if !(200..<300).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: tmp)
                throw http.statusCode == 401 ? HubError.unauthorized : HubError.http(http.statusCode, "")
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: tmp, to: destination)
        } catch let error as URLError {
            throw Self.map(error)
        }
    }

    /// PUT with optimistic locking. Returns the new rev.
    func put(_ path: String, data: Data, ifMatch: Int?) async throws -> Int {
        var r = try request("PUT", "files/" + path, timeout: 60)
        if let ifMatch { r.setValue("\(ifMatch)", forHTTPHeaderField: "If-Match") }
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        r.httpBody = data
        let (body, http) = try await send(r)
        try check(body, http)
        guard let rev = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["rev"] as? Int else { throw HubError.badResponse }
        return rev
    }

    func enqueue(kind: String, base: String, params: [String: Any]) async throws -> Int {
        var r = try request("POST", "jobs/enqueue")
        jsonBody(&r, ["kind": kind, "base": base, "params": params])
        let (data, http) = try await send(r)
        try check(data, http)
        guard let id = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["job_id"] as? Int else { throw HubError.badResponse }
        return id
    }

    func job(_ id: Int) async throws -> HubJob? {
        let (data, http) = try await send(request("GET", "jobs/\(id)"))
        if http.statusCode == 404 { return nil }
        try check(data, http)
        return try? JSONDecoder().decode(HubJob.self, from: data)
    }

    /// Job status incl. `result` as raw JSON.
    func jobRaw(_ id: Int) async throws -> [String: Any]? {
        let (data, http) = try await send(request("GET", "jobs/\(id)"))
        if http.statusCode == 404 { return nil }
        try check(data, http)
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    func deleteRecording(_ base: String) async throws {
        let (data, http) = try await send(request("DELETE", "recordings/" + base))
        try check(data, http)
    }
}
