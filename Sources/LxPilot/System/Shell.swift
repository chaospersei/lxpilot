import Foundation
import LxPilotCore

// MARK: - Shell

struct ShellResult {
    let status: Int32
    let stdout: String
    let stderr: String
    var ok: Bool { status == 0 }
    var combined: String {
        let text = [stdout, stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return stripANSI(text)
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}

enum Shell {
    @discardableResult
    static func runSync(_ exe: String, _ args: [String], cwd: URL? = nil) -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = args
        if let cwd { process.currentDirectoryURL = cwd }
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            return ShellResult(status: -1, stdout: "", stderr: error.localizedDescription)
        }
        // Drain stderr on another queue so a chatty process cannot block on a full pipe.
        let box = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            box.data = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        return ShellResult(
            status: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: box.data, encoding: .utf8) ?? "")
    }

    static func run(_ exe: String, _ args: [String], cwd: URL? = nil) async -> ShellResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runSync(exe, args, cwd: cwd))
            }
        }
    }

    /// Single-quote a value for /bin/sh.
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Runs a shell script file as root, detached, after the system password prompt.
    /// Runs one command as root through the system password prompt and waits for it: stdout comes
    /// back as the result, a failure arrives as osascript's "execution error: <stderr> (<code>)".
    static func runAsAdmin(command: String, prompt: String) async -> ShellResult {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let source = "do shell script \"\(esc(command)) 2>&1\" with prompt \"\(esc(prompt))\" with administrator privileges"
        return await run("/usr/bin/osascript", ["-e", source])
    }

    static func runScriptAsAdmin(path: String, prompt: String) async -> ShellResult {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let source = "do shell script \"/bin/sh \" & quoted form of \"\(esc(path))\" & \" > /dev/null 2>&1 &\" "
            + "with prompt \"\(esc(prompt))\" with administrator privileges"
        return await run("/usr/bin/osascript", ["-e", source])
    }
}
