// Manual integration test for an already provisioned router. Read the token only from a pipe.
// Never print the token, remote domains, IPs, revision or fingerprint.
import Darwin
import Foundation
import LxPilotCore

@main
struct RouterCheck {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 4, isatty(STDIN_FILENO) == 0,
              let home = VPNOnlyHome(gateway: args[1], port: args[2], fingerprint: args[3]),
              let token = readLine(), VPNOnlyHome.validToken(token) else {
            print("Expected: gateway HTTPS-port certificate-SHA256, and token on stdin")
            exit(2)
        }
        let file = Paths.appSupport.appendingPathComponent("vpn-only.json")
        guard let local = try? VPNOnlyPolicy.load(from: file) else {
            print("Local list unavailable")
            exit(3)
        }
        var monitor = VPNOnlyHome.Monitor()
        for attempt in 1...4 {
            guard let before = await VPNOnlyHomeCheck.path(home) else {
                print("Home path unavailable")
                exit(4)
            }
            do {
                let snapshot = try await VPNOnlyHomeCheck.fetch(home, token: token)
                guard let after = await VPNOnlyHomeCheck.path(home), before == after else {
                    print("Network changed")
                    exit(5)
                }
                let preview = try VPNOnlyImport(snapshot: snapshot, local: local)
                print("Read-only preview: domains", preview.incoming.domains.count,
                      "addresses", preview.incoming.addresses.count, "new", preview.additions.count)
                switch monitor.record(snapshot.assess(local), before: before, after: after) {
                case .verifying: break
                case .matches:
                    print("PASS: verified TLS, bearer API v1 and coverage in two observations")
                    return
                default:
                    print("Guard status or coverage not confirmed")
                    exit(6)
                }
            } catch VPNOnlyHome.Status.timedOut {
                monitor = VPNOnlyHome.Monitor()
                print("Timeout at attempt", attempt)
            } catch VPNOnlyHome.Status.unreachable {
                monitor = VPNOnlyHome.Monitor()
                print("Connection failed at attempt", attempt)
            } catch VPNOnlyHome.Status.unauthorized {
                print("Token rejected")
                exit(7)
            } catch {
                print("Invalid API response or policy")
                exit(8)
            }
            try? await Task.sleep(for: .seconds(1))
        }
        exit(9)
    }
}
