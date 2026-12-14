// Private loopback resolver. It never uses the default resolver, including on failure.
import Foundation
import Darwin
import CryptoKit
import Security
import Synchronization

// Only consume one bounded, regular file. Check permissions on the same descriptor we read.
func readFile(_ path: String, limit: Int, allowed: (stat) -> Bool) -> Data? {
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
          st.st_size > 0, st.st_size <= limit, allowed(st) else { return nil }
    var data = Data(count: Int(st.st_size) + 1)
    let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
    guard count == st.st_size else { return nil }
    return data.prefix(count)
}

func hex(_ string: String, _ count: Int) -> Bool {
    string.utf8.count == count && string.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

enum Gate: Equatable {
    case road(String)
    case home(revision: String, generation: String, ipv6: Bool)

    static func current() -> Self? {
        guard let path = readinessFile else { return .road("standalone") }
        // The legacy, root-only gate was an empty file. Never interpret a torn
        // publication of a new home-capable session as permission to use road DNS.
        if !homeConfigured {
            var st = stat()
            if lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size == 0 {
                return .road("\(st.st_ino)-\(st.st_ctimespec.tv_sec)-\(st.st_ctimespec.tv_nsec)")
            }
        }
        var fresh = false
        guard let data = readFile(path, limit: 64, allowed: { st in
            let age = Date().timeIntervalSince1970 - Double(st.st_mtimespec.tv_sec)
                - Double(st.st_mtimespec.tv_nsec) / 1e9
            fresh = (0..<12).contains(age)
            return (st.st_uid == 0 || st.st_uid == geteuid()) && st.st_mode & 0o022 == 0
        }), data.last == 10 else { return nil }
        let fields = String(decoding: data.dropLast(), as: UTF8.self)
            .components(separatedBy: " ")
        if fields.count == 2, fields[0] == "road", hex(fields[1], 16) { return .road(fields[1]) }
        guard fresh, fields.count == 3, fields[0] == "home" || fields[0] == "home4",
              hex(fields[1], 16), hex(fields[2], 16) else { return nil }
        return .home(revision: fields[1], generation: fields[2], ipv6: fields[0] == "home")
    }
}

private final class PinnedTLS: NSObject, URLSessionTaskDelegate {
    let pin: String
    init(_ pin: String) { self.pin = pin }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map({ String(format: "%02x", $0) }).joined() == pin
        else { return completionHandler(.cancelAuthenticationChallenge, nil) }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct HomeResolver: Sendable {
    private struct Access: Decodable {
        let gateway, port, fingerprint, token: String
    }
    private struct Answer: Decodable {
        let api_version: Int
        let revision, name, type, address: String
    }
    private let url: URL
    private let token: String
    private let session: URLSession
    // LxWrt accepts at most four concurrent FakeIP lookups, including both IP families.
    private let requests = DispatchSemaphore(value: 4)

    private static func validGateway(_ ip: String) -> Bool {
        var address = in_addr()
        guard !ip.utf8.contains(0), inet_pton(AF_INET, ip, &address) == 1 else { return false }
        #if LXPILOT_DNS_LOOPBACK_TEST
        return ip == "127.0.0.1"
        #else
        let n = UInt32(bigEndian: address.s_addr)
        return n >> 24 == 10 || n >> 20 == 0xac1 || n >> 16 == 0xc0a8
        #endif
    }

    init?(_ file: String) {
        guard let data = readFile(file, limit: 2048, allowed: { st in
            let mode = st.st_mode & 0o7777
            let dnsGroup = geteuid() == 0 ? getgrnam("nobody")?.pointee.gr_gid : getegid()
            return (st.st_uid == 0 && st.st_gid == dnsGroup && mode == 0o640)
                || (st.st_uid == geteuid() && mode == 0o600)
        }), let access = try? JSONDecoder().decode(Access.self, from: data),
              Self.validGateway(access.gateway), let port = UInt16(access.port), port > 0, String(port) == access.port,
              hex(access.fingerprint, 64), hex(access.token, 64),
              let url = URL(string: "https://\(access.gateway):\(port)/api/lxpilot/dns") else { return nil }
        self.url = url
        token = access.token
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForResource = 0.75
        config.timeoutIntervalForRequest = 0.75
        session = URLSession(configuration: config, delegate: PinnedTLS(access.fingerprint), delegateQueue: nil)
    }

    private func resolve(name: String, kind: String, revision: String) async throws -> [UInt8]? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "api_version": 1, "revision": revision, "name": name, "type": kind
        ])
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              http.expectedContentLength <= 2048 else { return nil }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 2048 else { return nil }
            data.append(byte)
        }
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        guard answer.api_version == 1, answer.revision == revision,
              answer.name == name, answer.type == kind, !answer.address.utf8.contains(0) else { return nil }
        let ipv4 = kind == "A"
        var ip = [UInt8](repeating: 0, count: ipv4 ? 4 : 16)
        let prefix: [UInt8] = ipv4 ? [198, 18] : [0x20, 1, 0, 2, 0, 0]
        guard inet_pton(ipv4 ? AF_INET : AF_INET6, answer.address, &ip) == 1, ip.starts(with: prefix) else { return nil }
        return ip
    }

    // Called only on the bounded DNS worker queue. Return an empty DNS answer
    // before the client's own timeout, even if the network stack stalls.
    func lookup(name: String, kind: String, revision: String, gate: Gate? = nil) -> [UInt8]? {
        let deadline = DispatchTime.now() + .milliseconds(850)
        guard requests.wait(timeout: deadline) == .success else { return nil }
        // A queued request must still belong to the same home network when it leaves.
        if let gate, Gate.current() != gate {
            requests.signal()
            return nil
        }
        let result = Mutex<[UInt8]?>(nil)
        let done = DispatchSemaphore(value: 0)
        let job = Task.detached {
            defer { requests.signal() }
            let value = try? await resolve(name: name, kind: kind, revision: revision)
            result.withLock { $0 = value }
            done.signal()
        }
        guard done.wait(timeout: deadline) == .success else {
            job.cancel()
            return nil
        }
        return result.withLock { $0 }
    }
}

struct Policy: Sendable {
    let domains: Set<String>
    let sample: String

    init?(_ file: String) {
        struct List: Decodable { let domains: [String] }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)),
              let list = try? JSONDecoder().decode(List.self, from: data),
              let first = list.domains.first, !first.isEmpty, first.utf8.count <= 253 else { return nil }
        domains = Set(list.domains)
        sample = first
    }

    func matches(_ name: String) -> Bool {
        var rest = name[...]
        while !rest.isEmpty {
            if domains.contains(String(rest)) { return true }
            guard let dot = rest.firstIndex(of: ".") else { return false }
            rest = rest[rest.index(after: dot)...]
        }
        return false
    }
}

func word(_ data: [UInt8], _ offset: Int) -> Int {
    Int(data[offset]) << 8 | Int(data[offset + 1])
}

struct Question {
    let name: String
    let type: Int
    let wire: [UInt8]

    init?(_ bytes: [UInt8]) {
        guard bytes.count >= 17, bytes[2] & 0xf8 == 0, word(bytes, 4) == 1 else { return nil }
        var i = 12, labels = [String]()
        while i < bytes.count && bytes[i] != 0 {
            let count = Int(bytes[i])
            i += 1
            guard count <= 63, i + count <= bytes.count, i + count <= 266 else { return nil }
            let label = bytes[i..<(i + count)]
            guard label.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                                    (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
            labels.append(String(decoding: label, as: UTF8.self).lowercased())
            i += count
        }
        guard !labels.isEmpty, i + 5 <= bytes.count, word(bytes, i + 3) == 1 else { return nil }
        name = labels.joined(separator: ".")
        type = word(bytes, i + 1)
        // Do not forward EDNS metadata, additional questions or client-supplied records.
        wire = [bytes[0], bytes[1], bytes[2] & 1, 0, 0, 1, 0, 0, 0, 0, 0, 0] + bytes[12..<(i + 5)]
    }

    func address(_ reply: [UInt8]) -> [UInt8]? {
        let n = wire.count
        guard reply.count >= n + 12, reply.prefix(2) == wire.prefix(2),
              reply[2] & 0xfa == 0x80, reply[3] & 15 == 0, word(reply, 4) == 1, word(reply, 6) == 1,
              reply[12..<n] == wire[12..<n] else { return nil }
        var offset = n
        if word(reply, offset) == 0xc00c {
            offset += 2
        } else {
            guard reply.count >= n + n - 16, reply[n..<(n + n - 16)] == wire[12..<(n - 4)] else { return nil }
            offset += n - 16
        }
        let length = type == 1 ? 4 : 16
        guard reply.count >= offset + 10 + length, word(reply, offset) == type,
              word(reply, offset + 2) == 1, word(reply, offset + 8) == length else { return nil }
        let ip = Array(reply[(offset + 10)..<(offset + 10 + length)])
        let prefix: [UInt8] = type == 1 ? [198, 19] : [0xfd, 0x7a, 0x6c, 0x78, 0x70, 0x69, 0, 1]
        return ip.starts(with: prefix) ? ip : nil
    }

    func respond(_ policy: Policy, upstream: UInt16) -> [UInt8] {
        var answer = wire
        answer[2] |= 128
        answer[3] = 128
        guard (type == 1 || type == 28), policy.matches(name), let gate = Gate.current() else { return answer }
        let value: [UInt8]?
        switch gate {
        case .road:
            value = address(lookup(wire, port: upstream))
        case let .home(revision, _, ipv6):
            guard type == 1 || ipv6 else { return answer }
            value = homeResolver?.lookup(name: name, kind: type == 1 ? "A" : "AAAA", revision: revision, gate: gate)
        }
        guard let ip = value, Gate.current() == gate else {
            if ProcessInfo.processInfo.environment["LXPILOT_DNS_PROBE"] == "1" {
                FileHandle.standardOutput.write(Data("nodata\n".utf8))
            }
            return answer
        }
        answer[7] = 1
        // Synthesize the sole verified answer, with no authority, hints or long-lived cache.
        answer += [192, 12, 0, UInt8(type), 0, 1, 0, 0, 0, 1, 0, UInt8(ip.count)]
        return answer + ip
    }
}

func local(_ fd: Int32, _ port: UInt16, bindSocket: Bool) -> Bool {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
    addr.sin_port = port.bigEndian
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            let size = socklen_t(MemoryLayout<sockaddr_in>.size)
            return (bindSocket ? bind(fd, $0, size) : connect(fd, $0, size)) == 0
        }
    }
}

func limit(_ fd: Int32) {
    var timeout = timeval(tv_sec: 0, tv_usec: 550000)
    for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
        setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
}

func lookup(_ query: [UInt8], port: UInt16) -> [UInt8] {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return [] }
    defer { close(fd) }
    limit(fd)
    guard local(fd, port, bindSocket: false), send(fd, query, query.count, 0) == query.count else { return [] }
    var data = [UInt8](repeating: 0, count: 4096)
    let n = recv(fd, &data, data.count, 0)
    return n > 0 ? Array(data.prefix(n)) : []
}

func tcpQuery(_ fd: Int32, policy: Policy, upstream: UInt16) {
    defer { close(fd) }
    limit(fd)
    var header: [UInt8] = [0, 0]
    guard recv(fd, &header, 2, MSG_WAITALL) == 2 else { return }
    let n = word(header, 0)
    guard (17...4096).contains(n) else { return }
    var data = [UInt8](repeating: 0, count: n)
    guard recv(fd, &data, n, MSG_WAITALL) == n, let q = Question(data) else { return }
    let answer = q.respond(policy, upstream: upstream)
    let frame = [UInt8(answer.count >> 8), UInt8(answer.count & 255)] + answer
    _ = send(fd, frame, frame.count, 0)
}

func serve(policy: Policy, port: UInt16, upstream: UInt16) -> Never {
    signal(SIGPIPE, SIG_IGN)
    let udp = socket(AF_INET, SOCK_DGRAM, 0), tcp = socket(AF_INET, SOCK_STREAM, 0)
    guard local(udp, port, bindSocket: true), local(tcp, port, bindSocket: true), listen(tcp, 32) == 0 else { exit(71) }
    let slots = DispatchSemaphore(value: 32)
    let queue = DispatchQueue.global(qos: .userInitiated)
    var fds = [udp, tcp].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
    while true {
        guard poll(&fds, 2, -1) > 0 else { if errno == EINTR { continue }; exit(72) }
        if fds[0].revents & Int16(POLLIN) != 0 {
            var data = [UInt8](repeating: 0, count: 4096)
            var peer = sockaddr()
            var size = socklen_t(MemoryLayout<sockaddr>.size)
            let n = recvfrom(udp, &data, data.count, 0, &peer, &size)
            if n > 0, let q = Question(Array(data.prefix(n))), slots.wait(timeout: .now()) == .success {
                queue.async { [peer, size] in
                    defer { slots.signal() }
                    let answer = q.respond(policy, upstream: upstream)
                    var target = peer
                    _ = sendto(udp, answer, answer.count, 0, &target, size)
                }
            }
        }
        if fds[1].revents & Int16(POLLIN) != 0 {
            let fd = accept(tcp, nil, nil)
            guard fd >= 0 else { continue }
            guard slots.wait(timeout: .now()) == .success else { close(fd); continue }
            queue.async {
                defer { slots.signal() }
                tcpQuery(fd, policy: policy, upstream: upstream)
            }
        }
    }
}

let args = CommandLine.arguments
// Preflight only. No listener, resolver changes, names or credentials on stdout.
if args.count > 1 && args[1] == "--verify-home" {
    guard args.count == 6, hex(args[4], 16), ["A", "AAAA"].contains(args[5]),
          let policy = Policy(args[3]), let resolver = HomeResolver(args[2]) else { exit(64) }
    exit(resolver.lookup(name: policy.sample, kind: args[5], revision: args[4]) == nil ? 1 : 0)
}
nonisolated let readinessFile: String? = args.count >= 5 ? args[4] : nil
nonisolated let homeConfigured = args.count == 6
nonisolated let homeResolver = homeConfigured ? HomeResolver(args[5]) : nil
guard (4...6).contains(args.count), let port = UInt16(args[1]), let upstream = UInt16(args[2]),
      port > 1023, upstream > 1023, port != upstream, let policy = Policy(args[3]) else { exit(64) }
serve(policy: policy, port: port, upstream: upstream)
