import Foundation

package typealias JSON = [String: Any]

package struct AppError: LocalizedError {
    package let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

// MARK: - Paths

package enum Paths {
    package static let appSupport: URL = make(root)

    private static var root: URL {
        #if DEBUG
        // A development build can be pointed at a folder of its own, so that a scripted run never
        // touches the real profiles, settings or core (`LXPILOT_SELFTEST_CORE`).
        if let home = ProcessInfo.processInfo.environment["LXPILOT_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LxPilot", isDirectory: true)
    }

    package static let binDir = make(appSupport.appendingPathComponent("bin", isDirectory: true))
    package static let profilesDir = make(appSupport.appendingPathComponent("profiles", isDirectory: true))
    package static let runtimeDir = make(appSupport.appendingPathComponent("runtime", isDirectory: true))

    /// lxd keeps its own log next to the state directory (`<parent of state-dir>/lxd.log`).
    package static let lxdUserHome = make(appSupport.appendingPathComponent("lxd-user", isDirectory: true))
    package static let lxdRootHome = make(appSupport.appendingPathComponent("lxd-root", isDirectory: true))
    package static let lxdUserState = make(lxdUserHome.appendingPathComponent("state", isDirectory: true))
    package static let lxdRootState = make(lxdRootHome.appendingPathComponent("state", isDirectory: true))

    package static let coreBinary = binDir.appendingPathComponent("sing-box")
    package static let runConfig = runtimeDir.appendingPathComponent("config.json")
    package static let candidateConfig = runtimeDir.appendingPathComponent("candidate.json")
    package static let rootScript = runtimeDir.appendingPathComponent("root-launch.sh")
    package static let rootLog = runtimeDir.appendingPathComponent("root-core.log")
    package static let stopFlag = runtimeDir.appendingPathComponent("stop.flag")
    package static let rootPid = runtimeDir.appendingPathComponent("root-core.pid")
    /// Client certificate for the system service (client.p12, client-cert.pem, client-key.pem; 0600).
    package static let serviceDir = make(appSupport.appendingPathComponent("service", isDirectory: true))
    package static let settingsFile = appSupport.appendingPathComponent("settings.json")
    package static let profilesIndex = appSupport.appendingPathComponent("profiles.json")

    /// Root and user runs must not share a cache file: a root-owned one is not writable by the user run.
    package static func cacheDB(root: Bool) -> URL {
        runtimeDir.appendingPathComponent(root ? "cache-root.db" : "cache-user.db")
    }

    package static func lxdLog(root: Bool) -> URL {
        (root ? lxdRootHome : lxdUserHome).appendingPathComponent("lxd.log")
    }

    private static func make(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

package func stripANSI(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
}

// MARK: - Formatting

package func formatBytes(_ value: Int64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var x = Double(max(value, 0))
    var i = 0
    while x >= 1024 && i < units.count - 1 {
        x /= 1024
        i += 1
    }
    if i == 0 { return "\(Int(x)) B" }
    return String(format: "%.1f", x) + " " + units[i]
}

/// "532 B/s", "7.3 KB/s", "742 KB/s", "9.8 MB/s", "125 MB/s": tenths only while the number is
/// below 10, where they still carry information.
package func formatSpeed(_ bytesPerSecond: Double) -> String {
    let units = ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"]
    var x = max(bytesPerSecond, 0)
    var i = 0
    while x >= 1000 && i < units.count - 1 {
        x /= 1024
        i += 1
    }
    if i == 0 { return "\(Int(x)) B/s" }
    return (x < 10 ? String(format: "%.1f", x) : String(format: "%.0f", x)) + " " + units[i]
}

/// Short fixed-width form for the menu bar: "0 KB/s", "7.3 KB/s", "742 KB/s", "9.8 MB/s", "125 MB/s".
/// Tenths only below 10; idle traffic is reported in KB/s rather than bytes to keep the column calm.
package func compactSpeed(_ bytesPerSecond: Double) -> String {
    let kb = max(bytesPerSecond, 0) / 1024
    if kb == 0 { return "0 KB/s" }
    if kb < 1000 { return (kb < 10 ? String(format: "%.1f", kb) : String(format: "%.0f", kb)) + " KB/s" }
    let mb = kb / 1024
    if mb < 1000 { return (mb < 10 ? String(format: "%.1f", mb) : String(format: "%.0f", mb)) + " MB/s" }
    let gb = mb / 1024
    return (gb < 10 ? String(format: "%.1f", gb) : String(format: "%.0f", gb)) + " GB/s"
}

package func formatDuration(_ interval: TimeInterval) -> String {
    let total = Int(max(interval, 0))
    return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
}

/// Russian plural form: plural(3, "правило", "правила", "правил").
package func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
    let m10 = n % 10, m100 = n % 100
    if m10 == 1 && m100 != 11 { return one }
    if (2...4).contains(m10) && !(12...14).contains(m100) { return few }
    return many
}

/// A list typed into one text field: "a, b; c" → ["a", "b", "c"]. Spaces separate only where the
/// entries cannot contain them (addresses), which the caller says.
package func listEntries(_ text: String, spacesSeparate: Bool = false) -> [String] {
    text.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" || (spacesSeparate && $0 == " ") })
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
}
