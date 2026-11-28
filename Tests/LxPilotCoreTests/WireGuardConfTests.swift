import Foundation
import Testing
@testable import LxPilotCore

@Suite struct WireGuardConfTests {
    static let keyA = Data(repeating: 1, count: 32).base64EncodedString()
    static let keyB = Data(repeating: 2, count: 32).base64EncodedString()

    static let plain = """
    [Interface]
    PrivateKey = \(keyA)
    Address = 10.8.0.2, fd00::2
    DNS = 1.1.1.1   # not carried over: the template has its own DNS
    MTU = 1420

    [Peer]
    PublicKey = \(keyB)
    PresharedKey = \(keyA)
    Endpoint = vpn.example.org:51820
    PersistentKeepalive = 25
    """

    static let amnezia = """
    [interface]
    privatekey = \(keyA)
    address = 10.8.0.2/32
    mtu = 1420
    Jc = 4
    Jmin = 40
    Jmax = 70
    S1 = 50
    S4 = 20
    H1 = 100-200
    I1 =

    [Peer]
    PublicKey = \(keyB)
    Endpoint = [2001:db8::1]:443
    AllowedIPs = 0.0.0.0/0
    """

    @Test func plainWireGuard() throws {
        #expect(WireGuardConf.looksLikeConf(Self.plain))
        let node = try WireGuardConf.endpoint(from: Self.plain, name: nil)
        #expect(node["type"] as? String == "wireguard")
        #expect(node["tag"] as? String == "wg vpn.example.org")
        #expect(node["address"] as? [String] == ["10.8.0.2/32", "fd00::2/128"])
        #expect(node["mtu"] as? Int == 1420)
        #expect(node["dns"] == nil)
        let peer = try #require((node["peers"] as? [JSON])?.first)
        #expect(peer["address"] as? String == "vpn.example.org")
        #expect(peer["port"] as? Int == 51820)
        #expect(peer["pre_shared_key"] as? String == Self.keyA)
        #expect(peer["allowed_ips"] as? [String] == ["0.0.0.0/0", "::/0"])
        #expect(peer["persistent_keepalive_interval"] as? Int == 25)
    }

    /// S4 is added to every data packet: an MTU above 1432 − S4 lets the handshake pass and data fail.
    @Test func amneziaParametersAndMTUBudget() throws {
        let node = try WireGuardConf.endpoint(from: Self.amnezia, name: nil)
        #expect(node["tag"] as? String == "awg 2001:db8::1")
        #expect(node["jc"] as? Int == 4)
        #expect(node["s4"] as? Int == 20)
        #expect(node["h1"] as? String == "100-200")
        #expect(node["i1"] == nil)          // an empty value is a template placeholder
        #expect(node["mtu"] as? Int == 1412)
        #expect(((node["peers"] as? [JSON])?.first)?["port"] as? Int == 443)
    }

    @Test func nameFromTheWindowWinsAndReservedTagsAreAvoided() throws {
        #expect(try WireGuardConf.endpoint(from: Self.plain, name: "Дом")["tag"] as? String == "Дом")
        #expect(try WireGuardConf.endpoint(from: Self.plain, name: "proxy")["tag"] as? String == "proxy 2")
    }

    @Test func brokenConfigsSayWhatIsMissing() {
        #expect(throws: AppError.self) { try WireGuardConf.endpoint(from: "[Interface]\nPrivateKey = \(Self.keyA)\nAddress = 10.0.0.2", name: nil) }
        #expect(throws: AppError.self) { try WireGuardConf.endpoint(from: Self.plain.replacingOccurrences(of: Self.keyB, with: "short"), name: nil) }
        #expect(!WireGuardConf.looksLikeConf("vless://x@y:1"))
    }
}

@Suite struct AmneziaLinkTests {
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// What the Amnezia app exports, uncompressed (the form old versions produce).
    static func exportJSON() throws -> Data {
        let last: JSON = ["config": WireGuardConfTests.amnezia, "hostName": "203.0.113.9", "port": 443]
        let lastText = String(data: try JSONSerialization.data(withJSONObject: last), encoding: .utf8)!
        let root: JSON = ["description": "Мой сервер", "hostName": "203.0.113.9",
                          "containers": [["container": "amnezia-awg", "awg": ["last_config": lastText, "port": "443"]]]]
        return try JSONSerialization.data(withJSONObject: root)
    }

    @Test func linkGivesTheConfTheNameAndTheServer() throws {
        let link = "vpn://" + Self.base64URL(try Self.exportJSON())
        #expect(AmneziaLink.isLink(link))
        let export = try AmneziaLink.decode(link)
        #expect(WireGuardConf.looksLikeConf(export.conf))
        #expect(export.name == "Мой сервер")
        #expect(export.endpoint?.host == "203.0.113.9")
        #expect(export.endpoint?.port == 443)
    }

    @Test func linkWithoutWireGuardIsRefused() throws {
        let root: JSON = ["containers": [["container": "amnezia-xray", "xray": ["last_config": "{}"]]]]
        let link = "vpn://" + Self.base64URL(try JSONSerialization.data(withJSONObject: root))
        #expect(throws: AppError.self) { try AmneziaLink.decode(link) }
        #expect(throws: AppError.self) { try AmneziaLink.decode("vpn://***") }
    }

    /// One QR of the animated series: `int16 1984, uint8 count, uint8 index, QByteArray chunk`.
    static func qrPart(_ chunk: Data, index: Int, of count: Int) -> String {
        var record = Data([0x07, 0xC0, UInt8(count), UInt8(index)])
        let length = UInt32(chunk.count)
        record.append(contentsOf: [UInt8(length >> 24), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
        record.append(chunk)
        return base64URL(record)
    }

    @Test func seriesOfQRCodesBecomesTheSameLink() throws {
        let data = try Self.exportJSON()
        let third = data.count / 3
        let chunks = [data.prefix(third), data.dropFirst(third).prefix(third), data.dropFirst(2 * third)].map { Data($0) }
        let parts = chunks.enumerated().map { Self.qrPart($0.element, index: $0.offset, of: 3) }

        // The order the pictures were picked in does not matter.
        let link = try #require(try AmneziaLink.link(fromQRParts: [parts[2], parts[0], parts[1]]))
        #expect(link == "vpn://" + Self.base64URL(data))
        #expect(try AmneziaLink.decode(link).name == "Мой сервер")

        #expect(throws: AppError.self) { try AmneziaLink.link(fromQRParts: [parts[0], parts[2]]) }
        #expect(try AmneziaLink.link(fromQRParts: ["vless://not-a-series"]) == nil)
    }
}
