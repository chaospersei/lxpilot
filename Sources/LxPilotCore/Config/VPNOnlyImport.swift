#if LXPILOT_PRIVATE
import Foundation

/// A snapshot of the saved LxWrt list. It makes no claim about active router protection.
package struct VPNOnlyImport: Sendable {
    package let revision: String
    package let incoming: VPNOnlyPolicy
    package let merged: VPNOnlyPolicy
    package let additions: [String]

    package init(snapshot: VPNOnlyHome.Snapshot, local: VPNOnlyPolicy) throws {
        let source = snapshot.policy
        let combined = try VPNOnlyPolicy(domains: local.domains + source.domains,
                                         addresses: local.addresses + source.addresses)
        let existing = Set(local.domains + local.addresses)
        revision = snapshot.revision
        incoming = source
        merged = combined
        additions = (combined.domains + combined.addresses).filter { !existing.contains($0) }
    }
}
#endif
