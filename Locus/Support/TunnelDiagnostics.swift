import Foundation
import Network
import UIKit

/// One concrete thing that's wrong, with the exact fix.
struct SetupProblem: Identifiable, Equatable {
    enum Action: Equatable {
        case openPairing        // in-app Settings sheet (pair / re-pair / tunnel IP)
        case openLocalDevVPN
        case installLocalDevVPN
        case openSystemSettings
    }

    enum Severity { case blocking, warning }

    let id: String
    let title: String
    let summary: String
    let steps: [String]
    var action: Action?
    var actionTitle: String?
    var severity: Severity = .blocking
}

/// Figures out *why* spoofing can't start or keep running, in the order a user would fix it:
/// pairing → LocalDevVPN installed → connected → traffic reaching the phone's developer service →
/// what the engine itself reported.
@MainActor
final class TunnelDiagnostics: ObservableObject {
    @Published private(set) var problem: SetupProblem?
    @Published private(set) var isChecking = false
    @Published private(set) var lastProbe: ProbeResult?

    enum ProbeResult: Equatable {
        case open, refused, unreachable, timedOut
    }

    /// Port the RPPairing tunnel connects to (see LocationEngine).
    static let remotePairingPort: UInt16 = 49152

    func check(session: SpoofSession, pairing: PairingStore) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        problem = await diagnose(session: session, pairing: pairing)
    }

    func dismiss() { problem = nil }

    private func diagnose(session: SpoofSession, pairing: PairingStore) async -> SetupProblem? {
        if !pairing.hasPairingFile {
            return Self.notPaired
        }
        // Everything working: don't open extra probe connections while spoofing.
        if session.status == .active && session.lastEngineError == nil {
            lastProbe = nil
            return nil
        }
        if !LocalDevVPN.isInstalled {
            return Self.vpnMissing
        }
        if !LocalDevVPN.isConnected {
            return Self.vpnOff
        }
        if let snap = session.network.snapshot, !snap.satisfied {
            return Self.noNetwork
        }
        // Mid-recovery the tunnel is expected to be down for a few seconds; the status bar
        // already says "Restoring location…". Full diagnosis runs if recovery gives up.
        if session.status == .reconnecting {
            lastProbe = nil
            return nil
        }

        let probe = await Self.probe(host: TunnelConfig.targetIP, port: Self.remotePairingPort)
        lastProbe = probe
        switch probe {
        case .timedOut, .unreachable:
            return Self.vpnNotPassingTraffic(onCellular: session.network.snapshot.map { $0.cellular && !$0.wifi } ?? false)
        case .refused:
            return Self.developerServiceDown
        case .open:
            break
        }

        // Tunnel reaches the phone, so whatever's left is pairing / developer services.
        switch session.lastEngineError {
        case .pairingRead?, .tunnelCreate?:
            return Self.pairingRejected
        case .remoteServer?:
            return Self.remoteServerFailed
        case .simulationCreate?:
            return Self.simulationUnavailable
        case .invalidIP?:
            return Self.badTunnelIP
        case .locationSet?, .locationClear?, .notActive?, nil:
            if session.lastEngineError != nil {
                return SetupProblem(
                    id: "generic",
                    title: "Couldn't set the location",
                    summary: "The developer connection opened, but the phone rejected the coordinate.",
                    steps: ["Tap Teleport again.", "If it keeps failing, restart your iPhone and reconnect LocalDevVPN."],
                    action: nil
                )
            }
            return nil
        }
    }

    // MARK: - Probe

    /// TCP connect to the tunnel peer: tells "VPN up but nothing gets through" apart from
    /// "phone answered but refused" and "all good".
    static func probe(host: String, port: UInt16, timeout: TimeInterval = 2.5) async -> ProbeResult {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return .unreachable }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "roam.diagnostics.probe")
        let once = ResumeOnce()

        return await withCheckedContinuation { continuation in
            @Sendable func finish(_ result: ProbeResult) {
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: result)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.open)
                case .failed(let error), .waiting(let error):
                    if case .posix(let code) = error {
                        switch code {
                        case .ECONNREFUSED: finish(.refused)
                        case .ENETUNREACH, .EHOSTUNREACH, .ENETDOWN: finish(.unreachable)
                        default: if case .failed = state { finish(.timedOut) }
                        }
                    } else if case .failed = state {
                        finish(.timedOut)
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(.timedOut) }
        }
    }

    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    // MARK: - Problem catalogue

    static var notPaired: SetupProblem {
        let onDevice: Bool
        if #available(iOS 27.0, *) { onDevice = true } else { onDevice = false }
        return SetupProblem(
            id: "not-paired",
            title: "iPhone isn't paired yet",
            summary: "Roam needs a developer pairing with this iPhone before it can set the location.",
            steps: onDevice
                ? ["Open Settings in Roam → Pair on this iPhone → Start pairing.",
                   "Go to iOS Settings › Privacy & Security › Developer Mode › Pair with Host and pick Roam.",
                   "Enter your passcode, then the 6-digit code Roam shows."]
                : ["On a computer, run idevice_pair and create an RPPairing file.",
                   "AirDrop it to this iPhone and open it in Roam (or Settings → Import)."],
            action: .openPairing,
            actionTitle: onDevice ? "Pair now" : "Import pairing file"
        )
    }

    static let vpnMissing = SetupProblem(
        id: "vpn-missing",
        title: "LocalDevVPN isn't installed",
        summary: "LocalDevVPN (free on the App Store) creates the local tunnel Roam uses to talk to your iPhone's developer services. Nothing leaves your phone.",
        steps: ["Install LocalDevVPN from the App Store.", "Open it and tap Connect.", "Come back to Roam."],
        action: .installLocalDevVPN,
        actionTitle: "Get LocalDevVPN"
    )

    static let vpnOff = SetupProblem(
        id: "vpn-off",
        title: "LocalDevVPN is off",
        summary: "The tunnel isn't connected, so Roam can't reach the location service.",
        steps: ["Open LocalDevVPN and tap Connect.", "Allow the VPN configuration if iOS asks.", "Roam returns here automatically."],
        action: .openLocalDevVPN,
        actionTitle: "Open LocalDevVPN"
    )

    static let noNetwork = SetupProblem(
        id: "no-network",
        title: "No network connection",
        summary: "iOS tears the VPN tunnel down when there's no network at all. Roam will reconnect as soon as Wi‑Fi or cellular comes back.",
        steps: ["Turn off Airplane Mode or join a Wi‑Fi network."],
        action: nil,
        severity: .warning
    )

    static func vpnNotPassingTraffic(onCellular: Bool) -> SetupProblem {
        var steps = [
            "In LocalDevVPN, tap Disconnect, then Connect again.",
            "Check Roam → Settings → Tunnel IP matches the address LocalDevVPN shows (usually 10.7.0.1).",
            "Turn off any other VPN, and iCloud Private Relay if it's on.",
        ]
        if onCellular {
            steps.insert("Join Wi‑Fi to start. Once running, Roam keeps working and reconnects on cellular.", at: 0)
        }
        return SetupProblem(
            id: "vpn-no-traffic",
            title: "LocalDevVPN is on, but traffic isn't getting through",
            summary: "The VPN reports connected, but nothing answers at \(TunnelConfig.targetIP):\(remotePairingPort). This usually means the tunnel got stuck after a network change.",
            steps: steps,
            action: .openLocalDevVPN,
            actionTitle: "Open LocalDevVPN"
        )
    }

    static let developerServiceDown = SetupProblem(
        id: "dev-service-refused",
        title: "Developer services aren't running",
        summary: "The tunnel works, but your iPhone refused the connection. Developer Mode is probably off, or the phone needs a restart after turning it on.",
        steps: [
            "Open iOS Settings › Privacy & Security › Developer Mode and turn it on.",
            "Restart when iOS asks, then confirm Turn On after unlocking.",
            "Reconnect LocalDevVPN and tap Teleport.",
        ],
        action: .openSystemSettings,
        actionTitle: "Open iOS Settings"
    )

    static let pairingRejected = SetupProblem(
        id: "pairing-rejected",
        title: "Your iPhone rejected the pairing",
        summary: "The tunnel reaches your phone, but the saved pairing isn't accepted anymore. This happens after an iOS update, after Reset Location & Privacy, or if the pairing was made for another device.",
        steps: [
            "Open Roam → Settings → Remove pairing file.",
            "Pair again (on iOS 27: Pair on this iPhone; otherwise a fresh RPPairing file from idevice_pair).",
        ],
        action: .openPairing,
        actionTitle: "Re-pair"
    )

    static let remoteServerFailed = SetupProblem(
        id: "rsd-failed",
        title: "Developer services didn't respond",
        summary: "Pairing worked, but the developer service handshake failed. A restart almost always fixes this.",
        steps: ["Restart your iPhone.", "Connect LocalDevVPN.", "Open Roam and tap Teleport."],
        action: nil
    )

    static let simulationUnavailable = SetupProblem(
        id: "sim-unavailable",
        title: "Location simulation is unavailable",
        summary: "Your iPhone didn't open Apple's location simulation service.",
        steps: [
            "Check iOS Settings › Privacy & Security › Developer Mode is on.",
            "Restart your iPhone.",
            "If it still fails, remove and redo the pairing.",
        ],
        action: .openSystemSettings,
        actionTitle: "Open iOS Settings"
    )

    static let badTunnelIP = SetupProblem(
        id: "bad-ip",
        title: "Tunnel IP isn't valid",
        summary: "Roam → Settings → Tunnel IP must be an IPv4 address like 10.7.0.1.",
        steps: ["Open Settings in Roam and set Tunnel IP to the address LocalDevVPN shows."],
        action: .openPairing,
        actionTitle: "Open Settings"
    )
}

extension Notification.Name {
    /// Ask RootView to present the in-app Settings sheet.
    static let roamOpenSettings = Notification.Name("roamOpenSettings")
}
