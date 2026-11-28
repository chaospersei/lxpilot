import Foundation
import LxPilotCore

/// First IPv4 address of an `en*` interface (Wi-Fi / Ethernet).
func localIPv4() -> String? {
    var pointer: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
    defer { freeifaddrs(pointer) }
    for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let interface = item.pointee
        guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
        let name = String(cString: interface.ifa_name)
        guard name.hasPrefix("en") else { continue }
        if let host = numericHost(address) { return host }
    }
    return nil
}

/// A socket address as text ("192.168.1.20", "fe80::1").
func numericHost(_ address: UnsafePointer<sockaddr>) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

/// Whether the Mac has IPv6 that leads somewhere: a global address (2000::/3) on a real interface.
/// Link-local and unique-local ones do not count — a router with no IPv6 uplink still hands those
/// out, together with a default route. Tunnels are skipped: direct traffic leaves by the physical link.
func hostHasGlobalIPv6() -> Bool {
    var pointer: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&pointer) == 0, let first = pointer else { return false }
    defer { freeifaddrs(pointer) }
    let skipped = UInt32(IFF_LOOPBACK | IFF_POINTOPOINT)
    for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let interface = item.pointee
        guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET6),
              interface.ifa_flags & UInt32(IFF_UP) != 0, interface.ifa_flags & skipped == 0 else { continue }
        let leading = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
            $0.pointee.sin6_addr.__u6_addr.__u6_addr8.0
        }
        if leading & 0xE0 == 0x20 { return true }
    }
    return false
}

enum Ports {
    /// True when something accepts TCP connections on 127.0.0.1:port. A loopback connect answers at
    /// once, so this is cheap enough to poll.
    static func inUse(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        // A reset means a listener exists but is swamped or closing: still not ours to take.
        return result == 0 || errno == ECONNRESET
    }

    /// Whether a process with this pid exists, even one we may not signal (a root core): ESRCH is the
    /// only answer that means "gone".
    static func processExists(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}
