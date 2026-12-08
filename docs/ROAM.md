# Roam: what's added on top of Locus

Roam is a fork of [Locus](https://github.com/ChrisMack32/Locus) (MIT). It uses the same engine:
idevice's DVT location simulation over an on-device developer tunnel. This file lists what's new
and what's still only designed.

## Built

### Survives network changes
`Engine/NetworkWatcher.swift` and the recovery parts of `Engine/SpoofSession.swift`.

- `NWPathMonitor` watches for Wi‑Fi ⇄ cellular, network loss/regain and interface changes,
  debounced 1.5 s so a handover settles first.
- After a change, Roam probes the existing session twice, 2.5 s apart. A socket that died in the
  handover often only fails on the second write. If either probe fails, it rebuilds the tunnel.
- Reconnects run off the main thread (`LocationEngine.setAsync`/`reset`) with backoff
  0, 1, 2, 3, 5, 8, 13, 20, 30, 30, 45, 60, 60 s (about 5 min). After that, a 15 s health timer
  keeps trying slowly.
- While reconnecting, joystick and drive moves only update the target. When the tunnel comes back,
  the latest coordinate is applied, so a drive continues from where it should be.
- The 8 s keep-alive is now a real liveness check: a failed send triggers a reconnect instead of
  being ignored.
- Notifications are sent on drop (once) and on "Location restored" when in the background.

### Realistic drive mode
`Engine/DriveProfile.swift` (pure math), `Engine/DrivePlanner.swift` (MapKit + OSM),
`Features/Routes/DriveStatusCard.swift`, and the "Realistic drive" section in the route sheet.

- Uses the Apple Maps driving route. Cruise speed per step is guessed from road cues, then
  everything is scaled so the total time is Apple's ETA ±5–8 %.
- Accelerates at 1.8 m/s² and brakes at 2.4 m/s². Corners are limited by lateral acceleration
  (√(a·r)), so a 90° turn is taken at about 20–25 km/h.
- Traffic lights and stop signs come from OpenStreetMap (Overpass API). Only the route's bounding
  box is sent. About 48 % of lights are red on arrival, with an 8–55 s wait; stop signs mean a full
  stop of 1.5–4 s. Without OSM, it stops at some urban turns instead.
- Playback is driven by the wall clock at 1 Hz, so a brief suspension catches up instead of lagging.
- **Leave later**: Roam parks at the start, counts down, then departs, with notifications on
  departure and arrival.
- **Pause / resume** mid-drive (the location stays parked while paused). Speed is capped at
  125 km/h. Speed and distance are shown in mph/miles where the device locale isn't metric.
- A manual teleport or the joystick takes over from a running drive. Changing the route's
  start or end throws away a stale plan.
- `docs/drive_proto.py` is a line-for-line Python reference of `DriveProfile`. Run it to see
  speeds, stop time and calibration on a synthetic route.

### Clear problem screens
`Support/TunnelDiagnostics.swift` and `Features/Diagnostics/ProblemBannerView.swift`.

Checks run in the order a user would fix them: pairing → LocalDevVPN installed → connected →
network present → TCP probe to the tunnel peer (`10.7.0.1:49152`) → the engine's own error. Each
result is a banner under the status bar, and tapping it opens numbered steps plus a one-tap action
(Open LocalDevVPN, Re-pair, Open iOS Settings…). The banner re-checks every 4 s, clears itself once
fixed, and opens automatically when a first teleport fails. During automatic recovery it stays
quiet: the status bar shows "Restoring location…" and a full diagnosis runs only if recovery gives
up. Settings → Tunnel → **Run connection check** runs the same checks on demand.

| Detected | Banner |
|---|---|
| No pairing file | iPhone isn't paired yet |
| VPN app missing / off | LocalDevVPN isn't installed / is off |
| VPN "connected" but probe times out | LocalDevVPN is on, but traffic isn't getting through |
| Probe refused | Developer services aren't running (Developer Mode) |
| Probe OK, tunnel/pairing rejected | Your iPhone rejected the pairing → re-pair |
| RSD handshake failed | Developer services didn't respond → restart |
| Simulation service failed | Location simulation is unavailable |

## Not built yet: one-command install and self-renewal

These are the hard parts, and they can't be built or tested without a Mac and a device.

**What's needed**

1. **Apple ID sign-in (GSA)**: SRP-6a login to Apple's auth service, plus 2FA, which needs
   *anisette* data (device-identity headers). SideStore gets these from an anisette server.
   Generating them on-device is the hard part.
2. **Developer services**: with the session token, call Apple's developer services to register the
   device, create or reuse a development certificate (keep its private key in the Keychain), create
   an App ID, and download a 7-day provisioning profile.
3. **Code signing**: re-sign the app bundle (and any extensions) with that certificate and profile,
   as zsign / ldid do.
4. **Install**: upload the signed IPA over AFC to `PublicStaging`, then
   `installation_proxy_upgrade`. Both already exist in the vendored idevice FFI
   (`afc_*`, `installation_proxy_upgrade`) and run over the same RSD tunnel Roam already opens.

**Self-renewal** is steps 2–4 run by the app itself every ~6 days, using a cached copy of its own
unsigned IPA in the app container. Trigger it with `BGProcessingTask` or at foreground when the
profile has less than 48 h left. Expect the app to be killed when its own upgrade lands, and
relaunch it via a notification.

**One-command bootstrap (iOS 27)**: a script for a-Shell mini that advertises the
`_remotepairing-pairable-host` service (as `PairOnDeviceService` does), serves a local page for the
Apple ID steps, signs, and installs. That needs a Python/JS port of steps 1–4, or a bundled WASM build.

**Licensing and trust notes**

- SideStore / AltSign are **AGPL-3.0**. Reusing their code in a closed-source or paid app isn't
  allowed unless you release the source.
- You'd be handling users' Apple ID credentials. Keep them on-device only, store tokens in the
  Keychain, and say so plainly.
