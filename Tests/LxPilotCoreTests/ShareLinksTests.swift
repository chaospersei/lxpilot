import Foundation
import Testing
@testable import LxPilotCore

@Suite struct ShareLinksTests {
    let uuid = "11111111-2222-3333-4444-555555555555"

    @Test func vlessWithTLSAndName() throws {
        let node = try #require(ShareLinks.parse("vless://\(uuid)@example.org:443?security=tls&sni=cdn.example.org#My%20Node"))
        #expect(node["type"] as? String == "vless")
        #expect(node["server"] as? String == "example.org")
        #expect(node["server_port"] as? Int == 443)
        #expect(node["uuid"] as? String == uuid)
        #expect(node["tag"] as? String == "My Node")
        let tls = try #require(node["tls"] as? JSON)
        #expect(tls["enabled"] as? Bool == true)
        #expect(tls["server_name"] as? String == "cdn.example.org")
    }

    @Test func vlessReality() throws {
        let node = try #require(ShareLinks.parse("vless://\(uuid)@198.51.100.7:8443?security=reality&pbk=PUBLICKEY&sid=ab12&sni=example.org&fp=chrome&flow=xtls-rprx-vision#r"))
        let reality = try #require((node["tls"] as? JSON)?["reality"] as? JSON)
        #expect(reality["enabled"] as? Bool == true)
        #expect(reality["public_key"] as? String == "PUBLICKEY")
        #expect(reality["short_id"] as? String == "ab12")
        #expect(node["flow"] as? String == "xtls-rprx-vision")
    }

    @Test func trojan() throws {
        let node = try #require(ShareLinks.parse("trojan://secret@example.org:8443?sni=example.org#T"))
        #expect(node["type"] as? String == "trojan")
        #expect(node["password"] as? String == "secret")
        #expect(node["server_port"] as? Int == 8443)
    }

    @Test func shadowsocksWithEncodedUserInfo() throws {
        let userInfo = Data("aes-256-gcm:pass".utf8).base64EncodedString()
        let node = try #require(ShareLinks.parse("ss://\(userInfo)@example.org:8388#S"))
        #expect(node["type"] as? String == "shadowsocks")
        #expect(node["method"] as? String == "aes-256-gcm")
        #expect(node["password"] as? String == "pass")
        #expect(node["server"] as? String == "example.org")
    }

    @Test func hysteria2() throws {
        let node = try #require(ShareLinks.parse("hysteria2://secret@example.org:443?sni=example.org&insecure=1#H"))
        #expect(node["type"] as? String == "hysteria2")
        #expect(node["password"] as? String == "secret")
        #expect((node["tls"] as? JSON)?["insecure"] as? Bool == true)
    }

    @Test func garbageIsNotALink() {
        #expect(ShareLinks.parse("just some text") == nil)
        #expect(ShareLinks.parse("vless://no-at-sign") == nil)
    }

    /// `proxy`, `auto` and `direct` belong to the template: a node may not take them, and two
    /// nodes may not share a tag.
    @Test func tagsAreUniqueAndNeverReserved() {
        let links = ["trojan://a@one.example.org:443#proxy", "trojan://b@two.example.org:443#dup", "trojan://c@three.example.org:443#dup"]
        let tags = ShareLinks.parseAll(links.joined(separator: "\n")).compactMap { $0["tag"] as? String }
        #expect(tags.count == 3)
        #expect(Set(tags).count == 3)
        #expect(ShareLinks.reservedTags.isDisjoint(with: tags))
        #expect(tags == ["proxy 2", "dup", "dup 2"])
    }

    @Test func base64SubscriptionBody() {
        let body = Data("trojan://a@one.example.org:443#one\ntrojan://b@two.example.org:443#two\n".utf8).base64EncodedString()
        #expect(ShareLinks.parseAll(body).compactMap { $0["tag"] as? String } == ["one", "two"])
    }
}
