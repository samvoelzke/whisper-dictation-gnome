import Foundation
import Observation
import UIKit

/// What pairing stored: addresses (LAN first, VPN second), port and the pinned fingerprint.
/// The token itself lives in the Keychain.
nonisolated struct HubConfig: Codable, Sendable, Equatable {
    var hosts: [String]
    var port: Int
    var fingerprint: String
    var deviceName: String
    var deviceId: String

    static let defaultsKey = "hubConfig"

    static func load() -> HubConfig? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(HubConfig.self, from: data)
    }

    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.defaultsKey) }
}

/// Data from a `whisperhub://pair?…` link / QR code or typed in by hand.
nonisolated struct PairingRequest: Equatable, Sendable, Identifiable {
    var host = ""
    var port = 8765
    var fingerprint = ""
    var code = ""
    var name = ""
    var id: String { host + fingerprint + code }

    init() {}

    init?(url: URL) {
        guard url.scheme?.lowercased() == "whisperhub", url.host()?.lowercased() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func v(_ k: String) -> String { items.first { $0.name == k }?.value ?? "" }
        host = v("host"); fingerprint = v("fp"); code = v("code"); name = v("name")
        port = Int(v("port")) ?? 8765
    }
}

@Observable
final class HubConnection {
    static let shared = HubConnection()

    enum Status: Equatable { case unpaired, checking, online, offline }

    private(set) var config: HubConfig?
    private(set) var status: Status = .unpaired
    private(set) var health: HubHealth?
    private(set) var activeHost: String?
    private(set) var lastError: String?
    private(set) var lastCheck: Date?

    private var token: String?
    private var session: URLSession?
    private var probing: Task<String?, Never>?

    var isPaired: Bool { config != nil && token != nil }
    var isOnline: Bool { status == .online }

    private init() {
        Self.importPreconfiguredPairing()
        config = HubConfig.load()
        token = Keychain.get("token")
        if config == nil || token == nil { config = nil; token = nil }
        rebuildSession()
        status = isPaired ? .checking : .unpaired
    }

    /// One-time import of a pairing that was pushed into the app's Documents folder from the Mac
    /// (`devicectl device copy to … Documents/preconfigured-hub.json`). The token goes into the
    /// Keychain and the file is deleted right away, so it never stays on disk or in the app bundle.
    private static func importPreconfiguredPairing() {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let file = docs.appending(path: "preconfigured-hub.json")
        guard let data = try? Data(contentsOf: file) else { return }
        defer { try? FileManager.default.removeItem(at: file) }
        struct Pre: Decodable { let hosts: [String]; let port: Int; let fingerprint: String; let deviceName: String; let deviceId: String; let token: String }
        guard let p = try? JSONDecoder().decode(Pre.self, from: data),
              p.hosts.allSatisfy(HubSecurity.isPrivateHost),
              let fp = HubSecurity.normalizeFingerprint(p.fingerprint), !p.token.isEmpty else { return }
        Keychain.set(p.token, account: "token")
        HubConfig(hosts: p.hosts, port: p.port, fingerprint: fp, deviceName: p.deviceName, deviceId: p.deviceId).save()
    }

    private func rebuildSession() {
        session?.finishTasksAndInvalidate()
        session = config.map { URLSession(configuration: .hub(), delegate: PinningDelegate(fingerprint: $0.fingerprint), delegateQueue: nil) }
        activeHost = nil
    }

    var tokenForUpload: String? { token }

    /// A client for the reachable host (probes LAN and VPN address in order).
    func client() async throws -> HubClient {
        guard let config, let token, let session else { throw HubError.notPaired }
        if let host = activeHost { return try HubClient(host: host, port: config.port, token: token, session: session) }
        guard let host = await probe() else { throw HubError.unreachable }
        return try HubClient(host: host, port: config.port, token: token, session: session)
    }

    /// Re-checks reachability and the server state.
    @discardableResult
    func refresh() async -> Bool {
        activeHost = nil
        return await probe() != nil
    }

    /// Called by users of `client()` after a connectivity failure.
    func reportFailure(_ error: Error) {
        if let e = error as? HubError {
            switch e {
            case .unreachable, .pinMismatch:
                activeHost = nil
                status = isPaired ? .offline : .unpaired
                lastError = e.localizedDescription
            case .unauthorized:
                lastError = e.localizedDescription
                status = .offline
            default: break
            }
        }
    }

    private func probe() async -> String? {
        if let probing { return await probing.value }
        guard let config, let session else { return nil }
        if status != .online { status = .checking }
        let task = Task<String?, Never> { [config, session] in
            var lastError: Error?
            for host in config.hosts where HubSecurity.isPrivateHost(host) {
                do {
                    let client = try HubClient(host: host, port: config.port, token: nil, session: session)
                    let health = try await client.health(timeout: 4)
                    await MainActor.run {
                        self.health = health
                        self.activeHost = host
                        self.status = .online
                        self.lastError = nil
                        self.lastCheck = .now
                    }
                    return host
                } catch {
                    lastError = error
                }
            }
            await MainActor.run {
                self.status = self.isPaired ? .offline : .unpaired
                self.lastError = (lastError as? HubError)?.localizedDescription ?? HubError.unreachable.localizedDescription
                self.lastCheck = .now
            }
            return nil
        }
        probing = task
        let host = await task.value
        probing = nil
        return host
    }

    // MARK: Pairing

    func pair(_ request: PairingRequest, vpnHost: String?) async throws {
        let host = request.host.trimmingCharacters(in: .whitespaces)
        guard HubSecurity.isPrivateHost(host) else { throw HubError.notPrivate(host) }
        guard let fp = HubSecurity.normalizeFingerprint(request.fingerprint) else {
            throw PairingError.badFingerprint
        }
        let code = request.code.filter(\.isNumber)
        guard code.count == 6 else { throw PairingError.badCode }
        let name = request.name.trimmingCharacters(in: .whitespaces).isEmpty ? UIDevice.current.name : request.name
        let tmp = URLSession(configuration: .hub(), delegate: PinningDelegate(fingerprint: fp), delegateQueue: nil)
        defer { tmp.finishTasksAndInvalidate() }
        let client = try HubClient(host: host, port: request.port, token: nil, session: tmp)
        let response = try await client.pair(code: code, device: name)

        var hosts = [host]
        if let vpn = vpnHost?.trimmingCharacters(in: .whitespaces), !vpn.isEmpty, vpn != host, HubSecurity.isPrivateHost(vpn) {
            hosts.append(vpn)
        }
        let config = HubConfig(hosts: hosts, port: request.port, fingerprint: fp, deviceName: name, deviceId: response.deviceId)
        Keychain.set(response.token, account: "token")
        config.save()
        self.config = config
        self.token = response.token
        rebuildSession()
        await refresh()
    }

    /// Forget the hub on this phone (the device stays listed on the hub until revoked there).
    func unpair() {
        Keychain.delete("token")
        UserDefaults.standard.removeObject(forKey: HubConfig.defaultsKey)
        config = nil
        token = nil
        health = nil
        rebuildSession()
        status = .unpaired
    }

    func setVPNHost(_ vpn: String) throws {
        guard var config else { return }
        let v = vpn.trimmingCharacters(in: .whitespaces)
        if !v.isEmpty && !HubSecurity.isPrivateHost(v) { throw HubError.notPrivate(v) }
        config.hosts = [config.hosts.first ?? ""] + (v.isEmpty || v == config.hosts.first ? [] : [v])
        config.save()
        self.config = config
        activeHost = nil
    }
}

nonisolated enum PairingError: LocalizedError {
    case badFingerprint, badCode
    var errorDescription: String? {
        switch self {
        case .badFingerprint: "Der Fingerabdruck muss 64 Hex-Zeichen haben (SHA-256)."
        case .badCode: "Der Kopplungscode hat 6 Ziffern."
        }
    }
}
