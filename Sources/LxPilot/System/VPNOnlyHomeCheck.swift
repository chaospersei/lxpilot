#if LXPILOT_PRIVATE
import Foundation
import LxPilotCore

private final class HomeDelegate: NSObject, URLSessionTaskDelegate {
    let pin: PinnedSessionDelegate

    init(_ fingerprint: String) {
        pin = PinnedSessionDelegate(fingerprint: fingerprint, identity: nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        pin.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        pin.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum VPNOnlyHomeCheck {
    static func path(_ router: VPNOnlyHome) async -> VPNOnlyHome.Path? {
        let route = await Shell.run("/sbin/route", ["-n", "get", "default"])
        guard route.ok, let path = VPNOnlyHome.Path(route: route.stdout), path.gateway == router.gateway else { return nil }
        return path
    }

    static func fetch(_ router: VPNOnlyHome, token: String) async throws(VPNOnlyHome.Status) -> VPNOnlyHome.Snapshot {
        guard VPNOnlyHome.validToken(token) else { throw .unauthorized }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 3
        let pin = HomeDelegate(router.fingerprint)
        let session = URLSession(configuration: config, delegate: pin, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: router.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.url == router.url else { throw VPNOnlyHome.Status.invalid }
            if [401, 403].contains(http.statusCode) { throw VPNOnlyHome.Status.unauthorized }
            if http.statusCode == 404 { throw VPNOnlyHome.Status.unsupportedAPI }
            guard http.statusCode == 200 else { throw VPNOnlyHome.Status.invalid }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 131072 else { throw VPNOnlyHome.Status.invalid }
                data.append(byte)
            }
            return try VPNOnlyHome.Snapshot(data)
        } catch let status as VPNOnlyHome.Status {
            throw status
        } catch let error as URLError where error.code == .timedOut {
            throw .timedOut
        } catch { throw .unreachable }
    }
}
#endif
