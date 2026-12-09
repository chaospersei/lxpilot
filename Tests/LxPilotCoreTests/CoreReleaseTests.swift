import Foundation
import Testing
@testable import LxPilotCore

/// What the core releases after 1.14.4-lx.37 changed for a client: versions on two upstream lines,
/// a second macOS archive, named commands of the daemon, modes of `urltest` groups. The JSON is
/// what a 1.14.8-lx.52 daemon answered.
@Suite struct CoreReleaseTests {
    @Test func versionsCompareByBaseThenLxThenCandidate() throws {
        let v48 = try #require(CoreVersion("1.14.7-lx.48"))
        let v52 = try #require(CoreVersion("sing-box version 1.14.8-lx.52"))
        #expect(v48 < v52)
        #expect(v52 == CoreVersion("1.14.8-lx.52"))
        // The lx counter restarts on a new upstream line.
        #expect(try #require(CoreVersion("1.14.8-lx.52")) < #require(CoreVersion("1.15.0-lx.1")))
        #expect(try #require(CoreVersion("1.14.4-lx.9")) < #require(CoreVersion("1.14.4-lx.10")))
        // A release is newer than its candidates.
        let rc = try #require(CoreVersion("1.14.7-lx.44-rc.2"))
        #expect(rc.candidate == 2)
        #expect(rc < CoreVersion("1.14.7-lx.44")!)
        #expect(CoreVersion("1.14.6-lx.43")! < rc)
        #expect(CoreVersion("1.14.7-lx.44-rc.1")! < rc)
    }

    @Test func aVersionWithoutTheLxPartIsNotOne() {
        #expect(CoreVersion("") == nil)
        #expect(CoreVersion("1.14.8") == nil)
        #expect(CoreVersion("sing-box version unknown") == nil)
    }

    @Test func theArchiveForThisMacIsNotTheLegacyOne() {
        // The order of the assets in the 1.14.8-lx.52 release.
        let names = [
            "SHA256SUMS",
            "libbox-1.14.8-lx.52.aar",
            "sing-box-1.14.8-lx.52-darwin-amd64-legacy-macos-10.13.tar.gz",
            "sing-box-1.14.8-lx.52-darwin-amd64.tar.gz",
            "sing-box-1.14.8-lx.52-darwin-arm64.tar.gz",
            "sing-box-1.14.8-lx.52-linux-arm64.tar.gz",
            "sing-box-1.14.8-lx.52-linux-arm64.upx.tar.gz",
        ]
        #expect(CoreAssets.archive(in: names, architecture: "amd64") == "sing-box-1.14.8-lx.52-darwin-amd64.tar.gz")
        #expect(CoreAssets.archive(in: names, architecture: "arm64") == "sing-box-1.14.8-lx.52-darwin-arm64.tar.gz")
        #expect(CoreAssets.archive(in: ["sing-box-1.14.8-lx.52-linux-arm64.tar.gz"], architecture: "arm64") == nil)
    }

    private func object(_ text: String) throws -> JSON {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSON)
    }

    @Test func daemonInfoCarriesTheVersion() throws {
        let info = try #require(LxdInfo(try object(#"""
        {"executable":"/Library/PrivilegedHelperTools/sing-box-lxd","executable_sha256":"6856a3d1","fingerprint":"","goarch":"arm64",
         "goos":"darwin","init_system":"launchd","listen":"127.0.0.1:39191","log_path":"/x/lxd.log","packed":false,"pid":74414,
         "platform":"darwin-arm64","service":true,"state_dir":"/x/state","tls":false,"uptime_seconds":6,"version":"1.14.8-lx.52"}
        """#)))
        #expect(info.version == "1.14.8-lx.52")
        #expect(info.pid == 74414)
        #expect(info.platform == "darwin-arm64")
        // Older daemons: no platform card, and the pid is all the app used to read.
        let old = try #require(LxdInfo(try object(#"{"version":"1.14.4-lx.33","pid":12}"#)))
        #expect(old.platform.isEmpty)
        #expect(LxdInfo(try object(#"{"version":"1.14.4-lx.33"}"#)) == nil)
    }

    @Test func aNamedCommandReportsItsRun() throws {
        let idle = try #require(LxdCommand(try object(#"""
        {"name":"update","command":"/Library/PrivilegedHelperTools/sing-box-lxd lxd update","state":"idle","started_at":"","finished_at":"","exit_code":null,"client":""}
        """#)))
        #expect(idle.state == "idle")
        #expect(idle.exitCode == nil)
        #expect(!idle.isRunning)
        #expect(idle.lastLine.isEmpty)

        let running = try #require(LxdCommand(try object(#"""
        {"name":"update","command":"x","state":"running","started_at":"2026-12-09T14:27:38Z","finished_at":"","exit_code":null,"client":"LxPilot",
         "log":"installed 1.14.7-lx.48, available 1.14.8-lx.52\ndownloading sing-box-1.14.8-lx.52-darwin-arm64.tar.gz: 3.2 / 26.6 MiB (12%)\n"}
        """#)))
        #expect(running.isRunning)
        #expect(running.lastLine == "downloading sing-box-1.14.8-lx.52-darwin-arm64.tar.gz: 3.2 / 26.6 MiB (12%)")

        let failed = try #require(LxdCommand(try object(#"""
        {"name":"update","command":"x","state":"done","started_at":"2026-12-09T14:27:38Z","finished_at":"2026-12-09T14:27:41Z","exit_code":2,"client":"LxPilot",
         "log":"\u001b[31mERROR\u001b[0m 1.14.8-lx.52 is up but the core did not start\nrolled back\n"}
        """#)))
        #expect(failed.state == "done")
        #expect(failed.exitCode == 2)
        #expect(!failed.log.contains("\u{1b}"))
        #expect(failed.lastLine == "rolled back")

        #expect(LxdCommand(try object(#"{"error":"no such command"}"#)) == nil)
    }

    @Test func groupModesComeFromTheConfig() {
        let config: JSON = ["outbounds": [
            ["type": "selector", "tag": "proxy", "outbounds": ["auto"]] as JSON,
            ["type": "urltest", "tag": "auto", "outbounds": ["a", "b"]] as JSON,
            ["type": "urltest", "tag": "explicit", "mode": "fastest", "tolerance": 80] as JSON,
            ["type": "urltest", "tag": "hold", "tolerance": false] as JSON,
            ["type": "urltest", "tag": "reserve", "mode": "failover"] as JSON,
            ["type": "urltest", "tag": "spread", "mode": "balancer"] as JSON,
            ["type": "urltest", "tag": "old-fast", "mode": "least_test"] as JSON,
            ["type": "urltest", "tag": "old-spread", "mode": "round_robin"] as JSON,
            ["type": "direct", "tag": "direct"] as JSON,
        ]]
        let modes = ConfigBuilder.groupModes(config)
        #expect(modes == ["auto": .fastest, "explicit": .fastest, "hold": .hold, "reserve": .failover,
                          "spread": .balancer, "old-fast": .fastest, "old-spread": .balancer])
        #expect(ConfigBuilder.groupModes(nil).isEmpty)
    }

    @Test func aFailoverGroupDoesNotAskTheNodesBelowTheLiveOne() {
        let members = ["a", "b", "c", "d"]
        let known = ["a": 120, "b": 0, "c": 90, "d": 300, "elsewhere": 55]
        // `a` did not answer, `b` did: the group stopped there, `c` and `d` were not asked.
        let failover = ProxyGroups.delays(known, after: ["b": 210], members: members, mode: .failover)
        #expect(failover == ["a": 0, "b": 210, "elsewhere": 55])
        // Any other group asks everyone: a member without an answer timed out.
        let fastest = ProxyGroups.delays(known, after: ["b": 210], members: members, mode: .fastest)
        #expect(fastest == ["a": 0, "b": 210, "c": 0, "d": 0, "elsewhere": 55])
        let selector = ProxyGroups.delays(known, after: ["a": 100, "d": 400], members: members, mode: nil)
        #expect(selector == ["a": 100, "b": 0, "c": 0, "d": 400, "elsewhere": 55])
    }
}
