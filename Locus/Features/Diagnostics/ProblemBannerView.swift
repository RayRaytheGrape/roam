import SwiftUI
import UIKit

/// Small banner under the status bar when something blocks spoofing. Tap for the exact fix.
struct ProblemBannerView: View {
    @EnvironmentObject private var diagnostics: TunnelDiagnostics
    @EnvironmentObject private var session: SpoofSession
    @EnvironmentObject private var pairing: PairingStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var showDetail = false
    /// Last problem shown, so the open sheet doesn't vanish if a re-check briefly clears it.
    @State private var shownProblem: SetupProblem?

    var body: some View {
        Group {
            if let problem = diagnostics.problem {
                Button { showDetail = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: problem.severity == .blocking ? "exclamationmark.triangle.fill" : "wifi.exclamationmark")
                            .foregroundStyle(problem.severity == .blocking ? LocusTheme.statusBad : LocusTheme.statusWarn)
                        Text(problem.title)
                            .font(.footnote.weight(.semibold))
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                        Spacer(minLength: 6)
                        Text("Fix")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(LocusTheme.accent)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .locusGlass(.clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .sheet(isPresented: $showDetail) {
            if let problem = diagnostics.problem ?? shownProblem {
                ProblemDetailSheet(problem: problem)
                    .presentationDetents([.medium, .large])
            }
        }
        .onChange(of: diagnostics.problem) { _, problem in
            if let problem { shownProblem = problem }
        }
        .animation(.snappy, value: diagnostics.problem)
        .task { await recheck() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                session.verifyConnection()
                Task { await recheck() }
            }
        }
        .onChange(of: session.status) { _, _ in Task { await recheck() } }
        .onChange(of: pairing.hasPairingFile) { _, _ in Task { await recheck() } }
        .onChange(of: session.startFailureCount) { _, _ in
            Task {
                await recheck()
                if diagnostics.problem != nil {
                    showDetail = true
                } else if let error = session.lastEngineError {
                    // Nothing specific found: still say what failed.
                    session.lastError = error.localizedDescription
                }
            }
        }
        // While a problem is showing, keep re-checking so it clears itself once fixed.
        .task(id: diagnostics.problem?.id) {
            guard diagnostics.problem != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard scenePhase == .active else { continue }
                await recheck()
            }
        }
    }

    private func recheck() async {
        await diagnostics.check(session: session, pairing: pairing)
    }
}

struct ProblemDetailSheet: View {
    let problem: SetupProblem
    @EnvironmentObject private var diagnostics: TunnelDiagnostics
    @EnvironmentObject private var session: SpoofSession
    @EnvironmentObject private var pairing: PairingStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(problem.summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Section("How to fix it") {
                    ForEach(Array(problem.steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text("\(index + 1)")
                                .font(.footnote.weight(.bold).monospacedDigit())
                                .foregroundStyle(.black)
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(LocusTheme.accent))
                            Text(step).font(.subheadline)
                        }
                    }
                }
                Section {
                    if let action = problem.action, let title = problem.actionTitle {
                        Button {
                            perform(action)
                        } label: {
                            Label(title, systemImage: icon(for: action))
                                .font(.body.weight(.semibold))
                        }
                    }
                    Button {
                        Task {
                            await diagnostics.check(session: session, pairing: pairing)
                            if diagnostics.problem == nil { dismiss() }
                        }
                    } label: {
                        HStack {
                            Label("Check again", systemImage: "arrow.clockwise")
                            if diagnostics.isChecking {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(diagnostics.isChecking)
                }
                if let probe = diagnostics.lastProbe {
                    Section("Details") {
                        LabeledContent("Tunnel peer", value: "\(TunnelConfig.targetIP):\(TunnelDiagnostics.remotePairingPort)")
                        LabeledContent("Probe", value: label(probe))
                        LabeledContent("Network", value: session.network.snapshot?.label ?? "—")
                        if let error = session.lastEngineError {
                            Text(error.localizedDescription).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(problem.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func perform(_ action: SetupProblem.Action) {
        switch action {
        case .openPairing:
            dismiss()
            // Let this sheet finish dismissing before RootView presents Settings.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(name: .roamOpenSettings, object: nil)
            }
        case .openLocalDevVPN:
            LocalDevVPN.openInstalled()
        case .installLocalDevVPN:
            LocalDevVPN.openAppStore()
        case .openSystemSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        }
    }

    private func icon(for action: SetupProblem.Action) -> String {
        switch action {
        case .openPairing: return "iphone.gen3.radiowaves.left.and.right"
        case .openLocalDevVPN: return "lock.shield.fill"
        case .installLocalDevVPN: return "arrow.down.app.fill"
        case .openSystemSettings: return "gearshape.fill"
        }
    }

    private func label(_ probe: TunnelDiagnostics.ProbeResult) -> String {
        switch probe {
        case .open: return "Reachable"
        case .refused: return "Refused"
        case .unreachable: return "No route"
        case .timedOut: return "No answer"
        }
    }
}
