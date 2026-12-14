import Network
import NetworkExtension
import Synchronization

/// Experimental egress gate. Epochs belong to the controller, not to the OS packet.
final class Gate: Sendable {
    private struct Grant {
        var epoch: UInt64 = 0
        var home: Int?
        var expires: UInt64 = 0
    }

    private let state = Mutex(Grant())

    func invalidate() -> UInt64 {
        state.withLock {
            $0.epoch += 1
            $0.home = nil
            return $0.epoch
        }
    }

    func confirm(epoch: UInt64, interface: Int, expires: UInt64) {
        state.withLock {
            guard epoch == $0.epoch, interface > 0 else { return }
            $0.home = interface
            $0.expires = expires
        }
    }

    func verdict(interface: Int, now: UInt64) -> NEFilterPacketProvider.Verdict {
        state.withLock { $0.home == interface && now < $0.expires ? .allow : .drop }
    }
}

/// Compile-only adapter. No registration or system configuration. In a lab, restrict
/// the experiment to one dedicated test interface. All other traffic is out of scope.
final class ProbeProvider: NEFilterPacketProvider {
    let gate = Gate()

    override func startFilter(completionHandler: @escaping (Error?) -> Void) {
        guard let lab = filterConfiguration.vendorConfiguration?["labIfIndex"] as? Int, lab > 0 else {
            completionHandler(NSError(domain: "GuardProbe", code: 1))
            return
        }
        let policy = gate
        handler = { _, interface, direction, _ in
            guard direction == .outbound, interface.index == lab else { return .allow }
            return policy.verdict(interface: interface.index, now: DispatchTime.now().uptimeNanoseconds)
        }
        completionHandler(nil)
    }
}
