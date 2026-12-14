// One read-only observation. Only a validated revision may reach the controller.
import Darwin
import Foundation
import LxPilotCore

@main
struct HomeCheck {
    static func main() async {
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--states" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            let auto = FileManager.default.fileExists(atPath: directory.appendingPathComponent("auto-home").path)
            guard let policy = try? VPNOnlyPolicy.load(from: directory.appendingPathComponent("policy.json")),
                  let check = try? VPNOnlyPF.StateCheck(policy, includeHome: auto) else { exit(10) }
            while let line = readLine() {
                if !check.allows(line) { exit(11) }
            }
            return
        }
        guard CommandLine.arguments.count == 2 else { exit(2) }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("home.json")),
              let access = try? JSONDecoder().decode(VPNOnlyHomeAccess.self, from: data),
              let router = access.router,
              let local = try? VPNOnlyPolicy.load(from: directory.appendingPathComponent("policy.json")),
              !local.domains.isEmpty, local.addresses.isEmpty else { exit(3) }
        guard let before = await VPNOnlyHomeCheck.path(router) else { exit(4) }
        let snapshot: VPNOnlyHome.Snapshot
        do {
            snapshot = try await VPNOnlyHomeCheck.fetch(router, token: access.token)
        } catch VPNOnlyHome.Status.timedOut { exit(5) }
        catch VPNOnlyHome.Status.unauthorized { exit(6) }
        catch { exit(7) }
        guard let revision = snapshot.homeRevision(for: local) else { exit(8) }
        guard await VPNOnlyHomeCheck.path(router) == before else { exit(9) }
        print(revision)
    }
}
