import Foundation

// Offline experiment with documentation addresses. Never load these fixtures on a host.
// Model only locally originated outbound packets. Assume no earlier quick/skip rules.
enum Phase: String, CaseIterable {
    case locked, connecting, tunnel, homeCandidate
}

struct Packet {
    let device: String
    let source: String
    var transport = "tcp"
    var target = "203.0.113.8"
    var port = 443
    var uid = 501
}

// All inputs are fixed fixtures, never strings supplied by a profile or the network.
struct Permit {
    let device: String
    var source: String?
    var transport: String?
    var target: String?
    var port: Int?
    var uid: Int?

    var rule: String {
        var line = "pass out quick on " + device
        if let address = source ?? target {
            line += address.contains(":") ? " inet6" : " inet"
        }
        if let transport { line += " proto " + transport }
        line += " from " + (source ?? "any") + " to " + (target ?? "any")
        if let port { line += " port \(port)" }
        if let uid { line += " user \(uid)" }
        return line + " no state"
    }

    func matches(_ packet: Packet) -> Bool {
        device == packet.device &&
        (source == nil || source == packet.source) &&
        (transport == nil || transport == packet.transport) &&
        (target == nil || target == packet.target) &&
        (port == nil || port == packet.port) &&
        (uid == nil || uid == packet.uid)
    }
}

func permits(_ phase: Phase) -> [Permit] {
    var list = [Permit(device: "lo0")]
    switch phase {
    case .locked: break
    case .homeCandidate:
        // Deliberately unsafe negative control. Same source address can recur elsewhere.
        list.append(Permit(device: "en0", source: "192.0.2.77"))
        list.append(Permit(device: "en0", source: "2001:db8:1::77"))
    case .connecting, .tunnel:
        // Hypothetical dedicated effective UID, NOT the root lxd service or a login UID.
        list.append(Permit(device: "en0", transport: "tcp", target: "198.51.100.7", port: 443, uid: 399))
        list.append(Permit(device: "en0", transport: "udp", target: "2001:db8:2::7", port: 51820, uid: 399))
        if phase == .tunnel {
            list.append(Permit(device: "utun77", source: "172.19.0.1"))
            list.append(Permit(device: "utun77", source: "fd00::1"))
        }
    }
    return list
}

// The default deny must survive an empty dynamic anchor. This is a standalone
// parser fixture, NOT a replacement for the Apple ruleset.
func fixture(_ phase: Phase, empty: Bool = false) -> String {
    let lines = empty ? [] : permits(phase).map { "  " + $0.rule }
    let anchor = "anchor \"dev.lxpilot.probe\" out"
    return (["block drop out all"] + (empty ? [anchor] : [anchor + " {"] + lines + ["}"])).joined(separator: "\n") + "\n"
}

func parse(_ input: String, printRules: Bool) throws {
    let task = Process(), data = Pipe(), result = Pipe()
    task.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
    task.arguments = ["-n", "-v", "-o", "none", "-f", "-"]
    task.standardInput = data
    task.standardOutput = result
    task.standardError = result
    try task.run()
    data.fileHandleForWriting.write(Data(input.utf8))
    data.fileHandleForWriting.closeFile()
    let output = String(decoding: result.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    task.waitUntilExit()
    let passes = output.split(separator: "\n").filter { $0.contains("pass out") }
    guard task.terminationStatus == 0, output.contains("block drop out all"),
          passes.count == input.components(separatedBy: "pass out").count - 1,
          passes.allSatisfy({ $0.contains("no state") }) else {
        FileHandle.standardError.write(Data(output.utf8))
        exit(1)
    }
    if printRules { print(output) }
}

let verbose = CommandLine.arguments.contains("--verbose")
try parse(fixture(.locked, empty: true), printRules: verbose)
for phase in Phase.allCases {
    try parse(fixture(phase), printRules: verbose)
    print("pfctl -n OK:", phase.rawValue)
}

var checks = 0
@MainActor func expect(_ phase: Phase, _ packet: Packet, _ expected: Bool, priorState: Bool = false) {
    // pf.conf(5): a matching state bypasses the rules. No actual kernel state is touched.
    let allowed = priorState || permits(phase).contains { $0.matches(packet) }
    precondition(allowed == expected, "\(phase) \(packet)")
    checks += 1
}

for (source, other, remote, tun, peer, proto, port) in [
    ("192.0.2.77", "192.0.2.78", "203.0.113.8", "172.19.0.1", "198.51.100.7", "tcp", 443),
    ("2001:db8:1::77", "2001:db8:1::78", "2001:db8:3::8", "fd00::1", "2001:db8:2::7", "udp", 51820)
] {
    for transport in ["tcp", "udp"] {
        let direct = Packet(device: "en0", source: source, transport: transport, target: remote)
        for phase in [Phase.locked, .connecting, .tunnel] {
            expect(phase, direct, false)
            expect(phase, Packet(device: "en0", source: source, transport: transport, target: remote, port: 53), false)
        }
        expect(.homeCandidate, Packet(device: "en1", source: source, transport: transport, target: remote), false)
        expect(.homeCandidate, Packet(device: "en0", source: other, transport: transport, target: remote), false)
        expect(.homeCandidate, direct, true) // same tuple on a foreign network
        expect(.locked, direct, true, priorState: true)
        let inner = Packet(device: "utun77", source: tun, transport: transport, target: remote)
        expect(.connecting, inner, false)
        expect(.tunnel, inner, true)
        expect(.tunnel, Packet(device: "utun78", source: tun, transport: transport, target: remote), false)
    }
    var outer = Packet(device: "en0", source: source, transport: proto, target: peer, port: port, uid: 399)
    expect(.locked, outer, false)
    expect(.connecting, outer, true)
    expect(.tunnel, outer, true)
    outer.port += 1
    expect(.tunnel, outer, false)
    outer.port = port
    for uid in [0, 501] {
        outer.uid = uid
        expect(.tunnel, outer, false)
    }
}
print("Model:", checks, "checks OK, including two counterexamples: same address and existing PF state.")
print("Offline only. No rules installed. DHCP, NDP, return traffic and actual handover not tested.")
