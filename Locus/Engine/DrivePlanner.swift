import CoreLocation
import Foundation
import MapKit

/// A ready-to-play realistic drive.
struct DrivePlan {
    let profile: DriveProfile
    let polyline: [CLLocationCoordinate2D]
    let appleETA: TimeInterval
    let trafficLights: Int
    let redLights: Int
    let stopSigns: Int
    let usedOpenStreetMap: Bool

    var summary: String {
        let minutes = Int((profile.duration / 60).rounded())
        let miles = Locale.current.measurementSystem != .metric
        let length = profile.length / (miles ? 1609.344 : 1000)
        var parts = [String(format: "%.1f %@ · ~%d min", length, miles ? "mi" : "km", minutes)]
        if usedOpenStreetMap {
            parts.append("\(trafficLights) lights (\(redLights) red), \(stopSigns) stop signs")
        } else {
            parts.append("stops at turns (traffic-light data unavailable)")
        }
        return parts.joined(separator: " · ")
    }
}

/// Builds a `DrivePlan`: Apple Maps driving route, cruise speeds per step calibrated to Apple's ETA,
/// traffic signals / stop signs from OpenStreetMap, randomised red lights.
enum DrivePlanner {
    static let useOSMKey = "roam.drive.useOpenStreetMap"
    static let overpassURL = URL(string: "https://overpass-api.de/api/interpreter")!

    static var useOpenStreetMap: Bool {
        UserDefaults.standard.object(forKey: useOSMKey) as? Bool ?? true
    }

    static func plan(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) async throws -> DrivePlan {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: start))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: end))
        request.transportType = .automobile
        request.requestsAlternateRoutes = false
        let response = try await MKDirections(request: request).calculate()
        guard let route = response.routes.first else {
            throw NSError(domain: "Roam", code: 1, userInfo: [NSLocalizedDescriptionKey: "No driving route found."])
        }
        return await plan(route: route)
    }

    static func plan(route: MKRoute) async -> DrivePlan {
        let path = coordinates(of: route.polyline)
        let (resampled, along) = DriveProfile.resample(path, step: 5)

        // Cruise speed per step. MKRoute.Step has no per-step time, so guess from road
        // type cues, then DriveProfile scales everything to match Apple's total ETA.
        var cruise: [CruiseRange] = []
        var turnPoints: [CLLocationDistance] = []
        var cursor: CLLocationDistance = 0
        for step in route.steps where step.distance > 0 {
            let speed = cruiseGuess(for: step) * Double.random(in: 0.93...1.05)
            cruise.append(CruiseRange(start: cursor, end: cursor + step.distance, speed: speed))
            cursor += step.distance
            turnPoints.append(cursor)
        }
        if cruise.isEmpty {
            cruise = [CruiseRange(start: 0, end: route.distance, speed: 13.4)]
        }
        // Step distances are rounded; stretch the last band to cover the real polyline.
        cruise[cruise.count - 1].end = max(cruise[cruise.count - 1].end, along.last ?? 0) + 1

        var stops: [DriveStop] = []
        var lights = 0, reds = 0, stopSigns = 0
        var usedOSM = false

        if useOpenStreetMap, route.distance < 80_000,
           let features = try? await fetchControls(around: resampled) {
            usedOSM = true
            for feature in project(features, onto: resampled, along: along) {
                switch feature.kind {
                case .trafficLight:
                    lights += 1
                    // Roughly half of lights are red on arrival; red waits vary a lot.
                    if Double.random(in: 0...1) < 0.48 {
                        reds += 1
                        stops.append(DriveStop(distance: feature.distance,
                                               dwell: Double.random(in: 8...55),
                                               kind: .trafficLight))
                    }
                case .stopSign:
                    stopSigns += 1
                    stops.append(DriveStop(distance: feature.distance,
                                           dwell: Double.random(in: 1.5...4),
                                           kind: .stopSign))
                case .turn:
                    break
                }
            }
        } else {
            // Fallback: brief stops at a share of urban turns, standing in for lights.
            for (i, point) in turnPoints.dropLast().enumerated() where cruise[i].speed < 17 {
                if Double.random(in: 0...1) < 0.35 {
                    stops.append(DriveStop(distance: point, dwell: Double.random(in: 5...35), kind: .turn))
                }
            }
        }

        let target = route.expectedTravelTime * Double.random(in: 0.96...1.08)
        let profile = DriveProfile(path: path, cruise: cruise, stops: stops, targetDuration: target)
        return DrivePlan(
            profile: profile,
            polyline: path,
            appleETA: route.expectedTravelTime,
            trafficLights: lights,
            redLights: reds,
            stopSigns: stopSigns,
            usedOpenStreetMap: usedOSM
        )
    }

    // MARK: - Speeds

    private static func cruiseGuess(for step: MKRoute.Step) -> CLLocationSpeed {
        let text = step.instructions.lowercased()
        let highwayCues = ["highway", "freeway", "motorway", "expressway", "interstate", "turnpike",
                           "autobahn", "autoroute", "autopista", " i-", " us-", "exit", "ramp"]
        if highwayCues.contains(where: { text.contains($0) }) || step.distance > 5_000 {
            return 105 / 3.6
        }
        switch step.distance {
        case ..<250: return 28 / 3.6
        case ..<800: return 40 / 3.6
        case ..<2_000: return 52 / 3.6
        default: return 70 / 3.6
        }
    }

    // MARK: - OpenStreetMap traffic controls

    struct Control {
        var coordinate: CLLocationCoordinate2D
        var kind: DriveStop.Kind
    }

    struct Projected {
        var distance: CLLocationDistance
        var kind: DriveStop.Kind
    }

    /// Fetches `highway=traffic_signals` and `highway=stop` nodes in the route's bounding box.
    /// Only the bounding box is sent — never the route itself or the device's location history.
    static func fetchControls(around path: [CLLocationCoordinate2D]) async throws -> [Control] {
        guard !path.isEmpty else { return [] }
        let pad = 0.002
        let south = path.map(\.latitude).min()! - pad
        let north = path.map(\.latitude).max()! + pad
        let west = path.map(\.longitude).min()! - pad
        let east = path.map(\.longitude).max()! + pad
        let bbox = String(format: "%.5f,%.5f,%.5f,%.5f", south, west, north, east)
        let query = """
        [out:json][timeout:20];
        (node["highway"="traffic_signals"](\(bbox));node["highway"="stop"](\(bbox)););
        out body;
        """
        var request = URLRequest(url: overpassURL, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Roam-iOS/1.0 (traffic-light lookup)", forHTTPHeaderField: "User-Agent")
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "data", value: query)]
        request.httpBody = form.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        struct Reply: Decodable {
            struct Element: Decodable {
                let lat: Double
                let lon: Double
                let tags: [String: String]?
            }
            let elements: [Element]
        }
        return try JSONDecoder().decode(Reply.self, from: data).elements.compactMap { element in
            let kind: DriveStop.Kind
            switch element.tags?["highway"] {
            case "traffic_signals": kind = .trafficLight
            case "stop": kind = .stopSign
            default: return nil
            }
            return Control(coordinate: .init(latitude: element.lat, longitude: element.lon), kind: kind)
        }
    }

    /// Keeps controls within 12 m of the route, maps each to its distance along the route and
    /// merges ones closer than 60 m (one junction has a signal node per approach).
    static func project(_ controls: [Control], onto path: [CLLocationCoordinate2D], along: [CLLocationDistance]) -> [Projected] {
        guard path.count > 1 else { return [] }
        // Coarse grid so long routes don't cost O(controls × samples).
        let cell = 0.001
        var grid: [Int64: [Int]] = [:]
        func key(_ c: CLLocationCoordinate2D) -> Int64 {
            (Int64((c.latitude / cell).rounded(.down)) << 32) ^ (Int64((c.longitude / cell).rounded(.down)) & 0xFFFF_FFFF)
        }
        for (i, point) in path.enumerated() { grid[key(point), default: []].append(i) }

        var hits: [Projected] = []
        for control in controls {
            var best: (d: Double, i: Int)?
            for dLat in -1...1 {
                for dLon in -1...1 {
                    let probe = CLLocationCoordinate2D(latitude: control.coordinate.latitude + Double(dLat) * cell,
                                                       longitude: control.coordinate.longitude + Double(dLon) * cell)
                    for i in grid[key(probe)] ?? [] {
                        let d = DriveProfile.distance(control.coordinate, path[i])
                        if d < (best?.d ?? .greatestFiniteMagnitude) { best = (d, i) }
                    }
                }
            }
            if let best, best.d <= 12 {
                // Stop just before the junction, not in the middle of it.
                hits.append(Projected(distance: max(0, along[best.i] - 6), kind: control.kind))
            }
        }
        hits.sort { $0.distance < $1.distance }
        var merged: [Projected] = []
        for hit in hits {
            if let last = merged.last, hit.distance - last.distance < 60 {
                // A signal beats a stop sign at the same junction.
                if hit.kind == .trafficLight { merged[merged.count - 1].kind = .trafficLight }
                continue
            }
            merged.append(hit)
        }
        // Skip anything right at the start or end: we're already stopped there.
        let total = along.last ?? 0
        return merged.filter { $0.distance > 25 && $0.distance < total - 25 }
    }

    static func coordinates(of polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        var coords = [CLLocationCoordinate2D](repeating: .init(), count: polyline.pointCount)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: polyline.pointCount))
        return coords
    }
}
