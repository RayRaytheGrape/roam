import CoreLocation
import SwiftUI

struct RoutePlannerSheet: View {
    @Binding var start: CLLocationCoordinate2D?
    @Binding var end: CLLocationCoordinate2D?
    @Binding var isRouting: Bool
    var onBuild: () -> Void
    var onPlay: () -> Void
    var onImportGPX: () -> Void
    var onExportGPX: () -> Void
    var onUseDrawn: () -> Void
    var onDrivePlanned: (DrivePlan) -> Void = { _ in }

    @EnvironmentObject private var session: SpoofSession
    @EnvironmentObject private var pairing: PairingStore
    @State private var drivePlan: DrivePlan?
    @State private var isPlanningDrive = false
    @State private var driveError: String?
    @State private var leaveLater = false
    @State private var departAt = Date().addingTimeInterval(15 * 60)
    @AppStorage(DrivePlanner.useOSMKey) private var useOpenStreetMap = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Road route") {
                    Button("Use current pin / spoof as start") {
                        start = session.simulated ?? session.pin
                    }
                    Button("Use current pin as end") {
                        end = session.pin
                    }
                    LabeledContent("Start") {
                        Text(coordText(start)).font(.caption.monospaced())
                    }
                    LabeledContent("End") {
                        Text(coordText(end)).font(.caption.monospaced())
                    }
                    Button {
                        onBuild()
                    } label: {
                        if isRouting {
                            ProgressView()
                        } else {
                            Label("Build walk/drive route on roads", systemImage: "road.lanes")
                        }
                    }
                    .disabled(isRouting)
                }

                Section {
                    Button {
                        planDrive()
                    } label: {
                        if isPlanningDrive {
                            HStack { ProgressView(); Text("Planning route, finding traffic lights…") }
                        } else {
                            Label(drivePlan == nil ? "Plan realistic drive" : "Re-plan drive", systemImage: "car.side.fill")
                        }
                    }
                    .disabled(isPlanningDrive || end == nil)

                    if let drivePlan {
                        Text(drivePlan.summary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        Toggle("Leave later", isOn: $leaveLater)
                        if leaveLater {
                            DatePicker("Depart at", selection: $departAt, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                        }

                        Button {
                            session.startDrive(drivePlan, departAt: leaveLater ? departAt : nil, pairing: pairing)
                            dismiss()
                        } label: {
                            Label(leaveLater ? "Schedule drive" : "Start drive now", systemImage: leaveLater ? "clock.fill" : "play.fill")
                                .font(.body.weight(.semibold))
                        }
                    }
                    if let driveError {
                        Text(driveError).font(.footnote).foregroundStyle(LocusTheme.statusBad)
                    }
                    Toggle("Stop at real traffic lights", isOn: $useOpenStreetMap)
                } header: {
                    Text("Realistic drive")
                } footer: {
                    Text("Drives the Apple Maps route at real road speeds: accelerates, brakes, slows for corners, waits at red lights and stop signs, and takes about as long as Apple's ETA. Traffic-light positions come from OpenStreetMap. Only the route's bounding box is sent to overpass-api.de. Turn that off to stop at some turns instead.")
                }

                Section("Play / draw / GPX") {
                    Button {
                        onUseDrawn()
                    } label: {
                        Label("Use drawn path from map", systemImage: "pencil.tip")
                    }
                    Button(action: onPlay) {
                        Label("Follow route", systemImage: "play.fill")
                    }
                    Button(action: onImportGPX) {
                        Label("Import GPX", systemImage: "square.and.arrow.down")
                    }
                    Button(action: onExportGPX) {
                        Label("Export GPX", systemImage: "square.and.arrow.up")
                    }
                }

                Section {
                    Text("Routes follow Apple Maps roads/footpaths for the selected travel mode. Speed gets light random variation so motion looks less robotic.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: start.map { [$0.latitude, $0.longitude] }) { _, _ in drivePlan = nil }
            .onChange(of: end.map { [$0.latitude, $0.longitude] }) { _, _ in drivePlan = nil }
            .navigationTitle("Routes")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func planDrive() {
        guard let from = start ?? session.simulated ?? session.pin, let to = end else {
            driveError = "Set a start and end first."
            return
        }
        isPlanningDrive = true
        driveError = nil
        Task {
            do {
                let plan = try await DrivePlanner.plan(from: from, to: to)
                drivePlan = plan
                onDrivePlanned(plan)
            } catch {
                driveError = error.localizedDescription
            }
            isPlanningDrive = false
        }
    }

    private func coordText(_ c: CLLocationCoordinate2D?) -> String {
        guard let c else { return "—" }
        return String(format: "%.5f, %.5f", c.latitude, c.longitude)
    }
}
