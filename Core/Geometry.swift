import Foundation

struct Point: Codable, Equatable, Sendable {
    let lat: Double
    let lon: Double

    var valid: Bool {
        lat.isFinite && lon.isFinite && abs(lat) <= 90 && abs(lon) <= 180
    }

    func distance(to other: Self) -> Double {
        let longitudeScale = 111_195 * cos((lat + other.lat) * .pi / 360)
        return hypot((other.lon - lon) * longitudeScale, (other.lat - lat) * 111_195)
    }

    func bearing(to other: Self) -> Double {
        let x = (other.lon - lon) * cos((lat + other.lat) * .pi / 360)
        return (atan2(x, other.lat - lat) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    func interpolate(to other: Self, fraction: Double) -> Self {
        Self(lat: lat + (other.lat - lat) * fraction, lon: lon + (other.lon - lon) * fraction)
    }
}

struct RouteProjection {
    let point: Point
    let meters: Double
    let offset: Double
    let bearing: Double
}

struct RoutePath {
    let points: [Point]
    let distances: [Double]
    var length: Double { distances.last ?? 0 }

    init(_ points: [Point]) {
        self.points = points
        var accumulated = [0.0]
        for (start, end) in zip(points, points.dropFirst()) {
            accumulated.append(accumulated[accumulated.count - 1] + start.distance(to: end))
        }
        distances = accumulated
    }

    // Preserve official GTFS chainage for stops and maneuvers while drawing original road vertices.
    func aligned(to road: RoutePath, within band: ClosedRange<Double>, checkJoins: Bool = false) -> RoutePath? {
        guard road.points.count >= 2, road.length > 15 else { return nil }
        var measures: [Double] = []
        for (i, point) in road.points.enumerated() {
            let expected = measures.last.map { $0 + road.distances[i] - road.distances[i - 1] }
            let low = max(band.lowerBound, measures.last ?? band.lowerBound)
            let high = min(band.upperBound, (expected ?? band.upperBound) + 35)
            guard let hit = project(point, from: low, to: high, expected: expected),
                  hit.offset <= 14, hit.meters > (measures.last ?? -1) + 0.02
            else { return nil }
            measures.append(hit.meters)
        }
        guard let first = measures.first, let last = measures.last,
              abs(last - first - road.length) < max(12, road.length * 0.05) else { return nil }
        // Reject shapes that cut across an intervening bend between otherwise close endpoints.
        for i in 1..<measures.count {
            let span = measures[i] - measures[i-1]
            for d in stride(from: 0.0, to: span, by: 5) {
                let reference = position(at: measures[i-1] + d)
                let candidate = road.points[i-1].interpolate(to: road.points[i], fraction: d / span)
                guard reference.distance(to: candidate) <= 15 else { return nil }
            }
        }
        let before = distances.prefix { $0 < first - 1 }.count
        let after = distances.firstIndex { $0 > last + 1 } ?? points.count
        if checkJoins {
            // Reject a side jump at a splice. Check the actual displayed connector
            // against the original course, including the first and last short legs.
            func safeJoin(_ start: Double, _ end: Double, _ a: Point, _ b: Point) -> Bool {
                let oldA = position(at: start), oldB = position(at: end)
                let chord = oldA.distance(to: oldB)
                let replacement = a.distance(to: b)
                guard chord > 0.1, replacement > 0.1,
                      replacement <= chord * 1.2 + 0.5,
                      angularDifference(oldA.bearing(to: oldB), a.bearing(to: b)) <= 24 else { return false }
                return true
            }
            guard before > 0, after < points.count,
                  safeJoin(distances[before-1], first, points[before-1], road.points[0]),
                  safeJoin(last, distances[after], road.points[road.points.count-1], points[after]) else { return nil }
            for i in 1..<measures.count {
                let span = measures[i] - measures[i-1]
                let physical = road.points[i-1].distance(to: road.points[i])
                guard physical <= span * 1.45 + 0.5, span <= physical * 1.45 + 0.5 else { return nil }
            }
        }
        return RoutePath(points: Array(points.prefix(before)) + road.points + Array(points.dropFirst(after)),
                         distances: Array(distances.prefix(before)) + measures + Array(distances.dropFirst(after)))
    }

    private init(points: [Point], distances: [Double]) {
        self.points = points
        self.distances = distances
    }

    private func segment(at meters: Double) -> Int {
        var lower = 0
        var upper = points.count - 1
        while upper - lower > 1 {
            let middle = (lower + upper) / 2
            if distances[middle] <= meters { lower = middle } else { upper = middle }
        }
        return lower
    }

    func position(at meters: Double) -> Point {
        let clamped = min(max(meters, 0), length)
        let i = segment(at: clamped)
        let step = distances[i + 1] - distances[i]
        let fraction = step > 0 ? (clamped - distances[i]) / step : 0
        return points[i].interpolate(to: points[i + 1], fraction: fraction)
    }

    func bearing(at meters: Double) -> Double {
        position(at: max(0, meters - 5)).bearing(to: position(at: min(length, meters + 8)))
    }

    func prefix(to meters: Double) -> [Point] {
        guard meters > 0 else { return [] }
        let i = segment(at: min(meters, length))
        return Array(points[...i]) + [position(at: meters)]
    }

    func slice(_ bounds: ClosedRange<Double>) -> [Point] {
        let start = segment(at: bounds.lowerBound)
        let end = segment(at: bounds.upperBound)
        let middle = start < end ? Array(points[(start + 1)...end]) : []
        return [position(at: bounds.lowerBound)] + middle + [position(at: bounds.upperBound)]
    }

    func project(_ point: Point, from start: Double, to end: Double, course: Double? = nil,
                 expected: Double? = nil) -> RouteProjection? {
        let low = max(0, start)
        let high = min(end, length)
        guard low <= high else { return nil }
        var best: RouteProjection?
        var bestScore = Double.infinity
        let scale = cos(point.lat * .pi / 180)
        for i in segment(at: low)...segment(at: high) {
            let a = points[i]
            let b = points[i + 1]
            let step = distances[i + 1] - distances[i]
            guard step > 0.01 else { continue }
            let x = (b.lon - a.lon) * scale
            let y = b.lat - a.lat
            let fraction = ((point.lon - a.lon) * scale * x + (point.lat - a.lat) * y) / (x * x + y * y)
            let availableStart = max(0, (low - distances[i]) / step)
            let availableEnd = min(1, (high - distances[i]) / step)
            let f = min(max(fraction, availableStart), availableEnd)
            let location = a.interpolate(to: b, fraction: f)
            let along = distances[i] + step * f
            let direction = a.bearing(to: b)
            let difference = course.map { angularDifference($0, direction) } ?? 0
            if difference > 108 { continue }
            let offset = point.distance(to: location)
            let continuity = expected.map { abs(along - $0) * 0.08 } ?? 0
            let score = offset + difference * 0.065 + continuity
            if score < bestScore {
                bestScore = score
                best = RouteProjection(point: location, meters: along, offset: offset, bearing: direction)
            }
        }
        return best
    }
}

func angularDifference(_ a: Double, _ b: Double) -> Double {
    let delta = abs(a - b).truncatingRemainder(dividingBy: 360)
    return min(delta, 360 - delta)
}
