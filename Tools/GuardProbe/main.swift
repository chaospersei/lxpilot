import Darwin
import NetworkExtension

// Real loopback sockets. The gate is called by this sender, never installed in macOS.
// Path events and time are scripted so the race can be reproduced without changing Wi-Fi.
func checked(_ value: Int32) -> Int32 {
    if value < 0 { perror("GuardProbe"); exit(1) }
    return value
}

func exercise(_ host: String, _ kind: Int32) {
    var hints = addrinfo()
    hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
    hints.ai_socktype = kind
    var addresses: UnsafeMutablePointer<addrinfo>?
    precondition(getaddrinfo(host, "0", &hints, &addresses) == 0)
    guard let addresses else { fatalError("no loopback address") }
    defer { freeaddrinfo(addresses) }
    let addr = addresses.pointee
    let listener = checked(socket(addr.ai_family, kind, 0))
    let client = checked(socket(addr.ai_family, kind, 0))
    defer { close(client); close(listener) }
    _ = checked(bind(listener, addr.ai_addr, addr.ai_addrlen))
    var size = addr.ai_addrlen
    _ = checked(getsockname(listener, addr.ai_addr, &size))
    if kind == SOCK_STREAM { _ = checked(listen(listener, 1)) }
    _ = checked(connect(client, addr.ai_addr, size))
    let server = kind == SOCK_STREAM ? checked(accept(listener, nil, nil)) : listener
    defer { if server != listener { close(server) } }

    let gate = Gate()
    let home = 4 // synthetic interface index
    var marker: UInt8 = 0
    func attempt(_ index: Int, _ now: UInt64, expected: Bool) {
        marker += 1
        if gate.verdict(interface: index, now: now) == .allow {
            precondition(send(client, &marker, 1, 0) == 1)
        }
        var fd = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
        let delivered = checked(poll(&fd, 1, expected ? 1000 : 25)) == 1
        precondition(delivered == expected, "marker \(marker) unexpected delivery")
        if delivered {
            var received: UInt8 = 0
            precondition(recv(server, &received, 1, 0) == 1 && received == marker)
        }
    }

    attempt(home, 0, expected: false)
    let epoch = gate.invalidate()
    gate.confirm(epoch: epoch, interface: home, expires: 100)
    attempt(home, 1, expected: true)
    attempt(home + 1, 2, expected: false)
    // Counterexample: different network, same interface. No notification yet.
    attempt(home, 3, expected: true)
    let next = gate.invalidate()
    attempt(home, 4, expected: false)
    gate.confirm(epoch: epoch, interface: home, expires: 200)
    attempt(home, 5, expected: false)
    gate.confirm(epoch: next, interface: home, expires: 10)
    attempt(home, 9, expected: true)
    attempt(home, 10, expected: false)
    print(host, kind == SOCK_STREAM ? "TCP" : "UDP",
          "reproduced: same-index marker delivered before hint; blocked after invalidation, stale reply and expiry")
}

for host in ["127.0.0.1", "::1"] {
    for kind in [SOCK_STREAM, SOCK_DGRAM] { exercise(host, kind) }
}
