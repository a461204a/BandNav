import CoreLocation
import MapKit

struct Maneuver {
    let coordinate: CLLocationCoordinate2D
    let distanceAlongRoute: CLLocationDistance
    let instruction: String
    let direction: String
}

struct RouteProgress {
    let distanceAlongRoute: CLLocationDistance
    let crossTrackDistance: CLLocationDistance
}

struct RouteFollowingEngine {
    private(set) var coordinates: [CLLocationCoordinate2D] = []
    private(set) var cumulative: [CLLocationDistance] = []
    private(set) var maneuvers: [Maneuver] = []
    private(set) var totalDistance: CLLocationDistance = 0

    mutating func load(_ route: MKRoute) {
        let line = route.polyline
        guard line.pointCount > 0 else { coordinates = []; cumulative = []; maneuvers = []; totalDistance = route.distance; return }
        var points = Array(repeating: kCLLocationCoordinate2DInvalid, count: line.pointCount)
        line.getCoordinates(&points, range: NSRange(location: 0, length: line.pointCount))
        coordinates = points
        cumulative = [0]
        if points.count > 1 {
            for index in 1..<points.count {
                cumulative.append(cumulative[index - 1] + CLLocation(latitude: points[index - 1].latitude, longitude: points[index - 1].longitude).distance(from: CLLocation(latitude: points[index].latitude, longitude: points[index].longitude)))
            }
        }
        totalDistance = cumulative.last ?? route.distance
        maneuvers = route.steps.filter { !$0.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.compactMap { step in
            guard step.polyline.pointCount > 0 else { return nil }
            var first = kCLLocationCoordinate2DInvalid
            step.polyline.getCoordinates(&first, range: NSRange(location: 0, length: 1))
            guard CLLocationCoordinate2DIsValid(first) else { return nil }
            let position = nearestPosition(to: first)
            return Maneuver(coordinate: first, distanceAlongRoute: position, instruction: step.instructions, direction: Self.direction(in: step.instructions))
        }
    }

    func progress(for coordinate: CLLocationCoordinate2D) -> RouteProgress {
        guard coordinates.count > 1 else { return RouteProgress(distanceAlongRoute: 0, crossTrackDistance: .greatestFiniteMagnitude) }
        let point = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        var bestDistance = CLLocationDistance.greatestFiniteMagnitude
        var bestAlong: CLLocationDistance = 0
        for index in 1..<coordinates.count {
            let a = coordinates[index - 1], b = coordinates[index]
            let latScale = 111_320.0
            let lonScale = latScale * cos(coordinate.latitude * .pi / 180)
            let ax = (a.longitude - coordinate.longitude) * lonScale, ay = (a.latitude - coordinate.latitude) * latScale
            let bx = (b.longitude - coordinate.longitude) * lonScale, by = (b.latitude - coordinate.latitude) * latScale
            let dx = bx - ax, dy = by - ay
            let denom = dx * dx + dy * dy
            let t = denom == 0 ? 0 : min(1, max(0, -(ax * dx + ay * dy) / denom))
            let cross = hypot(ax + t * dx, ay + t * dy)
            if cross < bestDistance { bestDistance = cross; bestAlong = cumulative[index - 1] + t * (cumulative[index] - cumulative[index - 1]) }
        }
        _ = point
        return RouteProgress(distanceAlongRoute: bestAlong, crossTrackDistance: bestDistance)
    }

    func nextManeuver(after progress: CLLocationDistance, epsilon: CLLocationDistance = 4) -> Maneuver? {
        maneuvers.first { $0.distanceAlongRoute > progress + epsilon }
    }

    private func nearestPosition(to coordinate: CLLocationCoordinate2D) -> CLLocationDistance {
        guard !coordinates.isEmpty else { return 0 }
        let target = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let index = coordinates.indices.min { i, j in
            target.distance(from: CLLocation(latitude: coordinates[i].latitude, longitude: coordinates[i].longitude)) < target.distance(from: CLLocation(latitude: coordinates[j].latitude, longitude: coordinates[j].longitude))
        } ?? 0
        return cumulative[index]
    }

    static func direction(in text: String) -> String {
        for word in ["迴轉", "左轉", "右轉", "靠左", "靠右", "直行", "到達"] where text.contains(word) { return word }
        return "前方"
    }
}
