import CoreLocation
import MapKit

struct Maneuver {
    let index: Int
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
        guard line.pointCount > 0 else {
            coordinates = []
            cumulative = []
            maneuvers = []
            totalDistance = route.distance
            return
        }

        var points = Array(repeating: kCLLocationCoordinate2DInvalid, count: line.pointCount)
        line.getCoordinates(&points, range: NSRange(location: 0, length: line.pointCount))
        coordinates = points
        cumulative = [0]

        if points.count > 1 {
            for index in 1..<points.count {
                let prev = CLLocation(latitude: points[index - 1].latitude, longitude: points[index - 1].longitude)
                let curr = CLLocation(latitude: points[index].latitude, longitude: points[index].longitude)
                cumulative.append(cumulative[index - 1] + prev.distance(from: curr))
            }
        }
        totalDistance = cumulative.last ?? route.distance

        var loadedManeuvers: [Maneuver] = []
        var searchStartIndex = 0

        for step in route.steps {
            let trimmed = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, step.polyline.pointCount > 0 else { continue }

            var first = kCLLocationCoordinate2DInvalid
            step.polyline.getCoordinates(&first, range: NSRange(location: 0, length: 1))
            guard CLLocationCoordinate2DIsValid(first) else { continue }

            let matchIndex = sequentialNearestIndex(to: first, startingAt: searchStartIndex)
            searchStartIndex = matchIndex

            loadedManeuvers.append(
                Maneuver(
                    index: loadedManeuvers.count,
                    coordinate: first,
                    distanceAlongRoute: cumulative[matchIndex],
                    instruction: trimmed,
                    direction: Self.direction(in: trimmed)
                )
            )
        }

        maneuvers = loadedManeuvers
    }

    func progress(for coordinate: CLLocationCoordinate2D, hintDistance: CLLocationDistance? = nil) -> RouteProgress {
        guard coordinates.count > 1 else {
            return RouteProgress(distanceAlongRoute: 0, crossTrackDistance: .greatestFiniteMagnitude)
        }

        // 先在目前進度附近的局部視窗搜尋，避免折返或自交路線誤跳到另一段
        if let hint = hintDistance {
            let minDist = max(0, hint - 40)
            let maxDist = hint + 120
            if let local = project(coordinate, minDistance: minDist, maxDistance: maxDist),
               local.crossTrackDistance <= 45 {
                return local
            }
        }

        return project(coordinate, minDistance: nil, maxDistance: nil)
            ?? RouteProgress(distanceAlongRoute: 0, crossTrackDistance: .greatestFiniteMagnitude)
    }

    func nextManeuver(after progress: CLLocationDistance, epsilon: CLLocationDistance = 4) -> Maneuver? {
        maneuvers.first { $0.distanceAlongRoute > progress + epsilon }
    }

    func coordinate(at distanceAlongRoute: CLLocationDistance) -> CLLocationCoordinate2D? {
        guard !coordinates.isEmpty else { return nil }
        if coordinates.count == 1 || distanceAlongRoute <= 0 {
            return coordinates.first
        }
        if distanceAlongRoute >= totalDistance {
            return coordinates.last
        }
        for index in 1..<coordinates.count {
            let segStart = cumulative[index - 1]
            let segEnd = cumulative[index]
            if distanceAlongRoute <= segEnd {
                let len = segEnd - segStart
                let t = len > 0 ? (distanceAlongRoute - segStart) / len : 0
                let a = coordinates[index - 1]
                let b = coordinates[index]
                return CLLocationCoordinate2D(
                    latitude: a.latitude + (b.latitude - a.latitude) * t,
                    longitude: a.longitude + (b.longitude - a.longitude) * t
                )
            }
        }
        return coordinates.last
    }

    func walkedIndex(at distanceAlongRoute: CLLocationDistance) -> Int {
        guard cumulative.count > 1 else { return 0 }
        for index in 1..<cumulative.count {
            if cumulative[index] >= distanceAlongRoute {
                return index - 1
            }
        }
        return cumulative.count - 1
    }

    func routeBearing(at progress: CLLocationDistance, lookahead: CLLocationDistance = 20) -> CLLocationDirection? {
        guard coordinates.count > 1 else { return nil }
        let startDist = min(max(0, progress), max(0, totalDistance - 1))
        let endDist = min(totalDistance, startDist + max(6, lookahead))
        guard endDist > startDist + 0.5,
              let from = coordinate(at: startDist),
              let to = coordinate(at: endDist)
        else { return nil }
        return Self.bearing(from: from, to: to)
    }

    static func bearing(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> CLLocationDirection {
        let lat1 = from.latitude * .pi / 180
        let lat2 = to.latitude * .pi / 180
        let dLon = (to.longitude - from.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let rad = atan2(y, x)
        let deg = rad * 180 / .pi
        return deg >= 0 ? deg : deg + 360
    }

    private func project(
        _ coordinate: CLLocationCoordinate2D,
        minDistance: CLLocationDistance?,
        maxDistance: CLLocationDistance?
    ) -> RouteProgress? {
        let latScale = 111_320.0
        let lonScale = latScale * cos(coordinate.latitude * .pi / 180)
        var bestDistance = CLLocationDistance.greatestFiniteMagnitude
        var bestAlong: CLLocationDistance = 0
        var found = false

        for index in 1..<coordinates.count {
            let segStart = cumulative[index - 1]
            let segEnd = cumulative[index]
            if let minDistance, segEnd < minDistance { continue }
            if let maxDistance, segStart > maxDistance { break }

            let a = coordinates[index - 1]
            let b = coordinates[index]
            let ax = (a.longitude - coordinate.longitude) * lonScale
            let ay = (a.latitude - coordinate.latitude) * latScale
            let bx = (b.longitude - coordinate.longitude) * lonScale
            let by = (b.latitude - coordinate.latitude) * latScale
            let dx = bx - ax
            let dy = by - ay
            let denom = dx * dx + dy * dy
            let t = denom == 0 ? 0 : min(1, max(0, -(ax * dx + ay * dy) / denom))
            let cross = hypot(ax + t * dx, ay + t * dy)

            if cross < bestDistance {
                bestDistance = cross
                bestAlong = segStart + t * (segEnd - segStart)
                found = true
            }
        }

        return found ? RouteProgress(distanceAlongRoute: bestAlong, crossTrackDistance: bestDistance) : nil
    }

    private func sequentialNearestIndex(to coordinate: CLLocationCoordinate2D, startingAt startIndex: Int) -> Int {
        guard !coordinates.isEmpty else { return 0 }
        let safeStart = min(max(0, startIndex), coordinates.count - 1)
        let target = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)

        var bestIndex = safeStart
        var bestDistance = CLLocationDistance.greatestFiniteMagnitude
        var foundCloseMatch = false

        for index in safeStart..<coordinates.count {
            let point = CLLocation(latitude: coordinates[index].latitude, longitude: coordinates[index].longitude)
            let distance = target.distance(from: point)
            if distance < bestDistance {
                bestDistance = distance
                bestIndex = index
                if distance <= 15 {
                    foundCloseMatch = true
                }
            } else if foundCloseMatch && distance > bestDistance + 20 {
                // 已通過該處局部最近點，避免被折返後半段的同路口拉走
                break
            }
        }

        return bestIndex
    }

    static func direction(in text: String) -> String {
        if text.contains("到達") || text.contains("抵達") || text.contains("目的地") { return "到達" }
        if text.contains("迴轉") || text.contains("掉頭") { return "迴轉" }
        if text.contains("向右微轉") || text.contains("微向右轉") || text.contains("稍向右轉") || text.contains("微右") { return "微右轉" }
        if text.contains("向左微轉") || text.contains("微向左轉") || text.contains("稍向左轉") || text.contains("微左") { return "微左轉" }
        if text.contains("向右急轉") || text.contains("急向右轉") || text.contains("右轉") || text.contains("往右") { return "右轉" }
        if text.contains("向左急轉") || text.contains("急向左轉") || text.contains("左轉") || text.contains("往左") { return "左轉" }
        if text.contains("靠右") { return "靠右" }
        if text.contains("靠左") { return "靠左" }
        if text.contains("圓環") || text.contains("環島") { return "進圓環" }
        if text.contains("直行") || text.contains("直走") || text.contains("繼續") { return "直行" }
        return "前方"
    }
}
