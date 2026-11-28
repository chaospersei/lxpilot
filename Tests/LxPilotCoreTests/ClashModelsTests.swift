import Foundation
import Testing
@testable import LxPilotCore

/// Response shapes recorded from a live 1.14.4-lx.33 core; addresses and ids are made up.
@Suite struct ClashModelsTests {
    @Test func connectionsResponse() throws {
        let body = """
        {"downloadTotal": 4096, "uploadTotal": 1024, "memory": 52428800, "connections": [
          {"id": "c1", "upload": 10, "download": 500, "start": "2026-11-22T21:10:23.345703+04:00",
           "chains": ["node-1", "proxy"], "rule": "final", "rulePayload": "",
           "metadata": {"network": "tcp", "type": "mixed/mixed-in", "sourceIP": "127.0.0.1", "sourcePort": "51234",
                        "destinationIP": "203.0.113.5", "destinationPort": "443", "host": "example.org",
                        "processPath": "/Applications/Firefox.app/Contents/MacOS/firefox", "dnsMode": "normal"}},
          {"id": "c2", "upload": 1, "download": 2, "start": "2026-11-22T17:10:23Z", "chains": ["direct-out"],
           "rule": "rule_set", "rulePayload": "geoip-ru",
           "metadata": {"network": "udp", "type": "tun/tun-in", "sourceIP": "172.19.0.1", "sourcePort": "5353",
                        "destinationIP": "2001:db8::8a", "destinationPort": "443", "host": ""}}
        ]}
        """
        let response = try JSONDecoder().decode(ClashConnectionsResponse.self, from: Data(body.utf8))
        #expect(response.downloadTotal == 4096)
        #expect(response.memory == 52_428_800)
        let first = try #require(response.connections?.first)
        #expect(first.hostText == "example.org:443")
        #expect(first.chainText == "proxy → node-1")
        #expect(first.ruleText == "final")
        #expect(first.processText == "firefox")
        #expect(first.networkText == "TCP")
        #expect(first.totalBytes == 510)
        // Microseconds and a zone offset: the plain ISO parser alone rejects this form.
        let start = try #require(first.startDate)
        #expect(abs(start.timeIntervalSince1970 - 1_795_367_423.345703) < 0.001)

        let second = try #require(response.connections?.last)
        #expect(second.hostText == "[2001:db8::8a]:443")   // an IPv6 address needs brackets before a port
        #expect(second.ruleText == "rule_set (geoip-ru)")
        #expect(second.processText == "")
        #expect(second.startDate != nil)
    }

    @Test func idleCoreSendsNoConnectionList() throws {
        let response = try JSONDecoder().decode(ClashConnectionsResponse.self, from: Data(#"{"downloadTotal":0,"uploadTotal":0,"connections":null}"#.utf8))
        #expect(response.connections == nil)
        #expect(response.memory == nil)
    }

    @Test func proxiesAndModes() throws {
        let proxies = #"{"proxies":{"GLOBAL":{"type":"Fallback","now":"proxy","all":["proxy","node-1","direct-out"],"history":[]},"proxy":{"type":"Selector","now":"node-1","all":["node-1"],"history":[]},"node-1":{"type":"VLESS","history":[{"time":"2026-11-12T10:00:00Z","delay":142}]}}}"#
        let decoded = try JSONDecoder().decode(ClashProxiesResponse.self, from: Data(proxies.utf8))
        #expect(decoded.proxies["GLOBAL"]?.all == ["proxy", "node-1", "direct-out"])
        #expect(decoded.proxies["proxy"]?.now == "node-1")
        #expect(decoded.proxies["node-1"]?.history?.last?.delay == 142)
        #expect(decoded.proxies["node-1"]?.all == nil)

        let modes = try JSONDecoder().decode(ClashConfigResponse.self, from: Data(#"{"mode":"Rule","mode-list":["Rule","Работа"]}"#.utf8))
        #expect(modes.mode == "Rule")
        #expect(modes.modeList == ["Rule", "Работа"])
    }
}
