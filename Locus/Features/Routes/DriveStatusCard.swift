import SwiftUI

/// Live progress for a realistic drive: countdown before departure, then speed / stop / ETA.
struct DriveStatusCard: View {
    @EnvironmentObject private var session: SpoofSession

    var body: some View {
        if let drive = session.drive {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: 12) {
                    Image(systemName: icon(drive))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(LocusTheme.accent)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(headline(drive, now: context.date))
                            .font(.subheadline.weight(.semibold))
                        Text(detail(drive, now: context.date))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    if !drive.isWaitingToDepart {
                        Button {
                            session.toggleDrivePause()
                        } label: {
                            Image(systemName: drive.isPaused ? "play.fill" : "pause.fill")
                        }
                        .font(.footnote.weight(.bold))
                        .buttonStyle(.bordered)
                    }
                    Button("End") { session.cancelDrive() }
                        .font(.footnote.weight(.bold))
                        .buttonStyle(.bordered)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.primary.opacity(0.06)))
            }
        }
    }

    private func icon(_ drive: SpoofSession.DriveState) -> String {
        if drive.isWaitingToDepart { return "clock.fill" }
        if drive.isPaused { return "parkingsign.circle.fill" }
        switch drive.sample?.holding {
        case .trafficLight?: return "light.beacon.max.fill"
        case .stopSign?: return "octagon.fill"
        case .turn?: return "pause.circle.fill"
        case nil: return "car.fill"
        }
    }

    private func headline(_ drive: SpoofSession.DriveState, now: Date) -> String {
        if drive.isWaitingToDepart {
            if let departAt = drive.departAt {
                return "Leaving \(departAt.formatted(date: .omitted, time: .shortened))"
            }
            return "Starting…"
        }
        if drive.isPaused { return "Paused (parked)" }
        switch drive.sample?.holding {
        case .trafficLight?: return "Waiting at a red light"
        case .stopSign?: return "Stop sign"
        case .turn?: return "Stopped"
        case nil:
            let speed = drive.sample?.speed ?? 0
            return usesMiles
                ? "Driving · \(Int((speed * 2.23694).rounded())) mph"
                : "Driving · \(Int((speed * 3.6).rounded())) km/h"
        }
    }

    private func detail(_ drive: SpoofSession.DriveState, now: Date) -> String {
        let profile = drive.plan.profile
        if drive.isWaitingToDepart, let departAt = drive.departAt {
            let wait = max(0, departAt.timeIntervalSince(now))
            return "Departs in \(format(wait)) · trip ~\(format(profile.duration))"
        }
        guard drive.startedAt != nil else { return drive.plan.summary }
        let remaining = max(0, profile.duration - drive.elapsed(at: now))
        let unit = usesMiles ? 1609.344 : 1000
        let done = (drive.sample?.distance ?? 0) / unit
        return String(format: "%.1f / %.1f %@ · ", done, profile.length / unit, usesMiles ? "mi" : "km")
            + "\(format(remaining)) left"
    }

    private var usesMiles: Bool {
        Locale.current.measurementSystem != .metric
    }

    private func format(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
