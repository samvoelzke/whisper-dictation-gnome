import CryptoKit
import Foundation
import Security
import Synchronization

// Two hard rules for every connection:
//  1. only private IPv4 addresses (10/8, 172.16/12, 192.168/16) – never a public host or DNS name,
//  2. TLS with the hub's self-signed leaf certificate pinned by its SHA-256 (DER) – no system trust.

nonisolated enum HubSecurity {
    /// True for an IPv4 literal in 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16.
    static func isPrivateHost(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 3, p.allSatisfy(\.isASCII), p.allSatisfy(\.isNumber), let v = Int(p), v <= 255 else { return false }
            octets.append(v)
        }
        switch (octets[0], octets[1]) {
        case (10, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        default: return false
        }
    }

    /// "8F:53:0C…" / "8f530c…" → 64 lowercase hex chars, or nil.
    static func normalizeFingerprint(_ raw: String) -> String? {
        let hex = raw.lowercased().filter { $0.isHexDigit && $0.isASCII }
        let stripped = raw.lowercased().filter { !$0.isWhitespace && $0 != ":" }
        guard hex.count == 64, stripped.count == 64 else { return nil }
        return hex
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Constant-time comparison of two hex strings.
    static func equal(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    /// Evaluates a TLS server-trust challenge against the pinned fingerprint.
    static func evaluate(_ challenge: URLAuthenticationChallenge, fingerprint: String) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            return (.cancelAuthenticationChallenge, nil)   // no client certs, no basic auth
        }
        guard isPrivateHost(space.host), let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            PinLog.recordFailure()
            return (.cancelAuthenticationChallenge, nil)
        }
        let der = SecCertificateCopyData(leaf) as Data
        guard !fingerprint.isEmpty, equal(sha256Hex(der), fingerprint) else {
            PinLog.recordFailure()
            return (.cancelAuthenticationChallenge, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}

/// Remembers the last pin failure so a cancelled request can be explained to the user.
nonisolated enum PinLog {
    private static let last = Mutex<Date?>(nil)
    static func recordFailure() { last.withLock { $0 = .now } }
    static func failedRecently() -> Bool { last.withLock { ($0?.timeIntervalSinceNow ?? -100) > -10 } }
}

/// Delegate for foreground sessions.
nonisolated final class PinningDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, Sendable {
    let fingerprint: String

    init(fingerprint: String) { self.fingerprint = fingerprint }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (d, c) = HubSecurity.evaluate(challenge, fingerprint: fingerprint)
        completionHandler(d, c)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (d, c) = HubSecurity.evaluate(challenge, fingerprint: fingerprint)
        completionHandler(d, c)
    }

    /// Never follow redirects (they could point outside the home network).
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension URLSessionConfiguration {
    /// No cookies, no cache, no credential storage.
    nonisolated static func hub() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCredentialStorage = nil
        c.timeoutIntervalForRequest = 20
        c.waitsForConnectivity = false
        c.tlsMinimumSupportedProtocolVersion = .TLSv12
        return c
    }
}
