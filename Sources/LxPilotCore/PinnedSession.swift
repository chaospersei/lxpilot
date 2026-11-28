import Foundation
import CryptoKit
import Security

/// URLSession that trusts exactly one server certificate (by SHA-256 of its DER) and, when given
/// an identity, answers the client-certificate challenge with it. Both fields are set once; the
/// identity is an immutable Security object the framework itself hands between threads, though
/// its type is not marked sendable.
package final class PinnedSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    package let fingerprint: String
    package let identity: SecIdentity?

    package init(fingerprint: String, identity: SecIdentity?) {
        self.fingerprint = fingerprint
        self.identity = identity
    }

    package func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = space.serverTrust, Self.fingerprint(of: trust) == fingerprint else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            if let identity {
                completionHandler(.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }

    package static func fingerprint(of trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }
}

/// One session per (fingerprint, identity): sessions hold threads and must not be made per request.
@MainActor
package enum PinnedSessions {
    private static var cache: [String: URLSession] = [:]

    package static func session(fingerprint: String, identity: SecIdentity?) -> URLSession {
        let key = fingerprint + (identity.map { "+\(Unmanaged.passUnretained($0).toOpaque())" } ?? "")
        if let session = cache[key] { return session }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 10
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: PinnedSessionDelegate(fingerprint: fingerprint, identity: identity), delegateQueue: nil)
        cache[key] = session
        return session
    }
}
