import CoreLocation
import Foundation

/// A planned stop along a drive (traffic light that's red when we get there, stop sign, …).
struct DriveStop: Equatable {
    enum Kind: String { case trafficLight, stopSign, turn }
    var distance: CLLocationDistance   // meters along the route
    var dwell: TimeInterval            // seconds held at zero speed
    var kind: Kind
}

/// A cruise-speed band along the route, e.g. one MKRoute step.
struct CruiseRange {
    var start: CLLocationDistance
    var end: CLLocationDistance
    var speed: CLLocationSpeed          // m/s
}

/// Time-parameterised drive: speed profile with acceleration/braking limits,
/// slowing for corners and holding at stops. Pure math, no MapKit, so it is cheap to rebuild.
///
/// Algorithm (mirrors docs/drive_proto.py):
///  1. Resample the polyline every `step` meters.
///  2. Speed cap per sample = min(cruise × k, corner limit √(a_lat·r)), 0 at stops and both ends.
///  3. Forward pass limits acceleration, backward pass limits braking.
///  4. Integrate arrival time per sample, adding dwell at stops.
///  5. If a target duration is given (Apple's ETA), scale k until total time matches.
struct DriveProfile {
    let points: [CLLocationCoordinate2D]
    let distances: [CLLocationDistance]
    let speeds: [CLLocationSpeed]
    let arrivals: [TimeInterval]
    let dwellAt: [Int: TimeInterval]
    let stopKindAt: [Int: DriveStop.Kind]

    var duration: TimeInterval { arrivals.last ?? 0 }
    var length: CLLocationDistance { distances.last ?? 0 }

    struct Sample {
        var coordinate: CLLocationCoordinate2D
        var speed: CLLocationSpeed
        var distance: CLLocationDistance
        var holding: DriveStop.Kind?
        var finished: Bool
    }

    init(
        path: [CLLocationCoordinate2D],
        cruise: [CruiseRange],
        stops: [DriveStop],
        targetDuration: TimeInterval? = nil,
        step: CLLocationDistance = 5,
        acceleration: Double = 1.8,
        braking: Double = 2.4,
        lateral: Double = 2.2,
        maxSpeed: CLLocationSpeed = 125 / 3.6
    ) {
        let (p, s) = Self.resample(path, step: step)
        let n = p.count
        points = p
        distances = s

        func cruiseAt(_ x: CLLocationDistance) -> CLLocationSpeed {
            cruise.first(where: { x >= $0.start && x <= $0.end })?.speed ?? cruise.last?.speed ?? 13
        }
        let base = s.map(cruiseAt)

        // Corner limit from heading change across a ~30 m window.
        var turn = [Double](repeating: .greatestFiniteMagnitude, count: n)
        let w = 3
        if n > 2 * w {
            for i in w..<(n - w) {
                let h1 = Self.bearing(p[i - w], p[i])
                let h2 = Self.bearing(p[i], p[i + w])
                var d = (h2 - h1 + .pi).truncatingRemainder(dividingBy: 2 * .pi)
                if d < 0 { d += 2 * .pi }
                d = abs(d - .pi)
                if d > 8 * .pi / 180 {
                    let radius = Double(2 * w) * step / d
                    turn[i] = max(3, (lateral * radius).squareRoot())
                }
            }
        }

        var dwell: [Int: TimeInterval] = [:]
        var kinds: [Int: DriveStop.Kind] = [:]
        for stop in stops where stop.dwell > 0 {
            let i = Self.nearestIndex(s, to: stop.distance)
            dwell[i, default: 0] += stop.dwell
            kinds[i] = stop.kind
        }
        dwellAt = dwell
        stopKindAt = kinds

        func profile(_ k: Double) -> ([Double], [Double]) {
            guard n > 1 else { return ([0], [0]) }
            var v = (0..<n).map { min(base[$0] * k, turn[$0], maxSpeed) }
            for i in dwell.keys { v[i] = 0 }
            v[0] = 0
            v[n - 1] = 0
            for i in 1..<n {
                let ds = s[i] - s[i - 1]
                v[i] = min(v[i], (v[i - 1] * v[i - 1] + 2 * acceleration * ds).squareRoot())
            }
            for i in stride(from: n - 2, through: 0, by: -1) {
                let ds = s[i + 1] - s[i]
                v[i] = min(v[i], (v[i + 1] * v[i + 1] + 2 * braking * ds).squareRoot())
            }
            var t = [Double](repeating: 0, count: n)
            for i in 1..<n {
                let avg = max(0.6, (v[i - 1] + v[i]) / 2)
                t[i] = t[i - 1] + (s[i] - s[i - 1]) / avg + (dwell[i - 1] ?? 0)
            }
            return (v, t)
        }

        var k = 1.0
        var (v, t) = profile(k)
        if let target = targetDuration, target > 0, n > 1 {
            let totalDwell = dwell.values.reduce(0, +)
            for _ in 0..<6 {
                let moving = t[n - 1] - totalDwell
                let want = max(target - totalDwell, moving * 0.6)
                k = min(1.35, max(0.75, k * moving / want))
                (v, t) = profile(k)
            }
        }
        speeds = v
        arrivals = t
    }

    /// Position after `elapsed` seconds of driving.
    func sample(at elapsed: TimeInterval) -> Sample {
        guard let last = points.last else {
            return Sample(coordinate: .init(), speed: 0, distance: 0, holding: nil, finished: true)
        }
        if elapsed >= duration {
            return Sample(coordinate: last, speed: 0, distance: length, holding: nil, finished: true)
        }
        var lo = 0
        var hi = arrivals.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if arrivals[mid] <= elapsed { lo = mid } else { hi = mid }
        }
        let dwell = dwellAt[lo] ?? 0
        if elapsed < arrivals[lo] + dwell {
            return Sample(coordinate: points[lo], speed: 0, distance: distances[lo], holding: stopKindAt[lo], finished: false)
        }
        let segment = arrivals[hi] - (arrivals[lo] + dwell)
        let f = segment > 0 ? (elapsed - arrivals[lo] - dwell) / segment : 1
        return Sample(
            coordinate: Self.lerp(points[lo], points[hi], f),
            speed: speeds[lo] + (speeds[hi] - speeds[lo]) * f,
            distance: distances[lo] + (distances[hi] - distances[lo]) * f,
            holding: nil,
            finished: false
        )
    }

    // MARK: - Geometry

    static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        let r = 6_378_137.0
        let la1 = a.latitude * .pi / 180, la2 = b.latitude * .pi / 180
        let dla = la2 - la1, dlo = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dla / 2) * sin(dla / 2) + cos(la1) * cos(la2) * sin(dlo / 2) * sin(dlo / 2)
        return 2 * r * asin(min(1, h.squareRoot()))
    }

    static func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let la1 = a.latitude * .pi / 180, la2 = b.latitude * .pi / 180
        let dlo = (b.longitude - a.longitude) * .pi / 180
        return atan2(sin(dlo) * cos(la2), cos(la1) * sin(la2) - sin(la1) * cos(la2) * cos(dlo))
    }

    static func lerp(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ t: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                               longitude: a.longitude + (b.longitude - a.longitude) * t)
    }

    static func resample(_ path: [CLLocationCoordinate2D], step: CLLocationDistance) -> ([CLLocationCoordinate2D], [CLLocationDistance]) {
        guard let first = path.first else { return ([], []) }
        var out = [first]
        var s: [CLLocationDistance] = [0]
        var total: CLLocationDistance = 0
        var carry: CLLocationDistance = 0
        for (a, b) in zip(path, path.dropFirst()) {
            let d = distance(a, b)
            guard d > 0 else { continue }
            var pos = step - carry
            while pos <= d {
                out.append(lerp(a, b, pos / d))
                s.append(total + pos)
                pos += step
            }
            carry = d - (pos - step)
            total += d
        }
        if total - (s.last ?? 0) > 0.5, let last = path.last {
            out.append(last)
            s.append(total)
        }
        return (out, s)
    }

    static func nearestIndex(_ sorted: [CLLocationDistance], to x: CLLocationDistance) -> Int {
        var lo = 0, hi = sorted.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if sorted[mid] <= x { lo = mid } else { hi = mid }
        }
        return abs(sorted[lo] - x) <= abs(sorted[hi] - x) ? lo : hi
    }
}
