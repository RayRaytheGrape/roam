import Foundation
import Network

/// Watches for Wi‑Fi ⇄ cellular switches, network loss/regain and VPN interface changes.
/// Any of these usually kills the developer tunnel, which makes iOS drop the simulated
/// location; `SpoofSession` uses the callback to re-establish it.
@MainActor
final class NetworkWatcher: ObservableObject {
    struct Snapshot: Equatable {
        var satisfied: Bool
        var wifi: Bool
        var cellular: Bool
        var wired: Bool
        var interfaces: [String]

        var label: String {
            guard satisfied else { return "No network" }
            if wifi { return "Wi‑Fi" }
            if cellular { return "Cellular" }
            if wired { return "Wired" }
            return "Other"
        }
    }

    @Published private(set) var snapshot: Snapshot?

    /// Called (debounced) after the path changes in a way that matters.
    var onChange: ((_ old: Snapshot, _ new: Snapshot) -> Void)?

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "roam.network-watcher")
    private var debounce: Task<Void, Never>?
    private var lastReported: Snapshot?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let snap = Snapshot(
                satisfied: path.status == .satisfied,
                wifi: path.usesInterfaceType(.wifi),
                cellular: path.usesInterfaceType(.cellular),
                wired: path.usesInterfaceType(.wiredEthernet),
                interfaces: path.availableInterfaces.map(\.name).sorted()
            )
            Task { @MainActor in self?.receive(snap) }
        }
        monitor.start(queue: queue)
    }

    deinit { monitor.cancel() }

    private func receive(_ snap: Snapshot) {
        snapshot = snap
        guard let previous = lastReported else {
            lastReported = snap
            return
        }
        guard previous != snap else { return }
        // Interfaces flap for a second or two during a handover; report the settled state.
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self, let settled = self.snapshot else { return }
            guard let old = self.lastReported, old != settled else { return }
            self.lastReported = settled
            self.onChange?(old, settled)
        }
    }
}
