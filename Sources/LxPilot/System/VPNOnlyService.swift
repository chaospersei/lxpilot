#if LXPILOT_PRIVATE
import CryptoKit
import Darwin
import Foundation
import LxPilotCore

enum VPNOnlyService {
    static let root = "/private/var/run/lxpilot-guard"
    static var exists: Bool { FileManager.default.fileExists(atPath: root) }
    static func read(_ key: String) -> String? {
        try? String(contentsOfFile: root + "/" + key, encoding: .utf8).trimmingCharacters(in: .newlines)
    }

    private static let authorization = """
    on run argv
        set cmd to "/bin/sh -c " & quoted form of (item 1 of argv) & " guard"
        repeat with i from 2 to count of argv
            set cmd to cmd & " " & quoted form of (item i of argv)
        end repeat
        return do shell script cmd with administrator privileges
    end run
    """

    private static func authorize(_ arguments: [String]) async throws {
        guard let url = Bundle.main.url(forResource: "session", withExtension: "sh") else {
            throw AppError("session.sh")
        }
        let script = try String(contentsOf: url, encoding: .utf8)
        let result = await Shell.run("/usr/bin/osascript", ["-e", authorization, script] + arguments)
        if !result.ok && result.combined.contains("LXP_PF_CONFLICT") {
            throw AppError(tr("Не удалось безопасно подключить защиту к PF. Проверьте порядок правил и открытые соединения к выбранным целям."))
        }
        guard result.ok else { throw AppError(result.combined) }
    }

    static func stop(_ id: String) async throws {
        try await authorize(["stop", id])
    }

    static func start(profile: Data, policy: VPNOnlyPolicy, ipv6: Bool, home: VPNOnlyHomeAccess? = nil) async throws {
        let version = await Shell.run("/Library/PrivilegedHelperTools/sing-box-lxd", ["version"])
        guard version.ok, let core = CoreVersion(version.stdout),
              let controller = Bundle.main.url(forResource: "controller", withExtension: "sh"),
              let helper = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("LxGuardDNS"),
              let source = ConfigBuilder.parseJSON(String(decoding: profile, as: UTF8.self)) else {
            throw AppError("LxPilot.app / LxGuardDNS / sing-box-lxd")
        }
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
        let folder = URL(fileURLWithPath: "/private/tmp/lxp-plan-" + id)
        guard mkdir(folder.path, 0o700) == 0 else { throw AppError("mkdir") }
        defer { try? FileManager.default.removeItem(at: folder) }
        let front = Int.random(in: 49152...55999)
        let upstream = Int.random(in: 56000...65535)
        var files = try VPNOnlySession(profile: source, policy: policy, version: core,
                                       dnsPort: upstream, ipv6: ipv6, autoHome: home != nil).files
        files["controller"] = try Data(contentsOf: controller)
        files["LxGuardDNS"] = try Data(contentsOf: helper)
        var args = ["session", id, String(front), String(upstream)]
        guard let filter = Bundle.main.url(forResource: "filter", withExtension: "sh") else { throw AppError("filter.sh") }
        files["filter.sh"] = try Data(contentsOf: filter)
        files["LxGuardHome"] = try Data(contentsOf: helper.deletingLastPathComponent().appendingPathComponent("LxGuardHome"))
        var names = ["controller", "LxGuardDNS", "config.json", "policy.json", "domains", "targets", "closed", "open",
                     "filter.sh", "LxGuardHome"]
        if let home {
            guard home.router != nil else { throw VPNOnlyError.unsupported("home") }
            files["home.json"] = try JSONEncoder().encode(home)
            names += ["home.json", "home4", "home"]
        }
        for key in names {
            guard let data = files[key] else { throw AppError(key) }
            let destination = folder.appendingPathComponent(key)
            try data.write(to: destination, options: .withoutOverwriting)
            if key == "home.json" { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path) }
            args.append(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        try await authorize(args)
    }
}
#endif
