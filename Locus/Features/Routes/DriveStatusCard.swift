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
        switch drive.sample?.holding {
        case .trafficLight?: return "Waiting at a red light"
        case .stopSign?: return "Stop sign"
        case .turn?: return "Stopped"
        case nil:
            let kmh = Int(((drive.sample?.speed ?? 0) * 3.6).rounded())
            return "Driving · \(kmh) km/h"
        }
    }

    private func detail(_ drive: SpoofSession.DriveState, now: Date) -> String {
        let profile = drive.plan.profile
        if drive.isWaitingToDepart, let departAt = drive.departAt {
            let wait = max(0, departAt.timeIntervalSince(now))
            return "Departs in \(format(wait)) · trip ~\(format(profile.duration))"
        }
        guard let started = drive.startedAt else { return drive.plan.summary }
        let remaining = max(0, profile.duration - now.timeIntervalSince(started))
        let doneKm = (drive.sample?.distance ?? 0) / 1000
        return String(format: "%.1f / %.1f km · ", doneKm, profile.length / 1000) + "\(format(remaining)) left"
    }

    private func format(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
