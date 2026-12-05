import Foundation

struct FixedRoad {
    let id: Int
    let from: Int
    let to: Int
    let path: RoutePath
    let forward: Bool
    let backward: Bool
    let level: Int
    let roundabout: Bool
    let name: String?
    let laneCode: UInt8?
}

struct FixedLeg {
    let id: Int
    var reverse = false

    func start(on road: FixedRoad) -> Int { reverse ? road.to : road.from }
    func end(on road: FixedRoad) -> Int { reverse ? road.from : road.to }
    func orderedPath(on road: FixedRoad) -> RoutePath {
        reverse ? RoutePath(Array(road.path.points.reversed())) : road.path
    }
}

struct FixedManeuver: Identifiable {
    enum Kind: String { case left, right, junction, enterRoundabout, exitRoundabout }
    let meters: Double
    let kind: Kind
    let street: String?
    var id: Double { meters }
    var junctionKind: JunctionKind {
        switch kind {
        case .enterRoundabout, .exitRoundabout: .roundabout
        case .junction: .exit
        case .left, .right: .street
        }
    }
}

struct FixedRoute {
    let path: RoutePath
    let roads: [FixedRoad]
    let maneuvers: [FixedManeuver]

    init(roads: [FixedRoad], legs: [FixedLeg]) throws {
        let byID = Dictionary(grouping: roads, by: \.id)
        guard !legs.isEmpty else { throw FixedRouteError.missingRoad }
        var points: [Point] = []
        var transitions: [(Double, Int, FixedRoad, FixedRoad)] = []
        var previous: (FixedLeg, FixedRoad)?
        var distance = 0.0
        for leg in legs {
            guard let matches = byID[leg.id], matches.count == 1, let road = matches.first,
                  road.path.points.count >= 2, road.path.length > 0.5,
                  leg.reverse ? road.backward : road.forward
            else { throw FixedRouteError.missingRoad }
            let legPath = leg.orderedPath(on: road)
            if let (lastLeg, lastRoad) = previous {
                let node = leg.start(on: road)
                guard lastLeg.end(on: lastRoad) == node, points.last == legPath.points.first
                else { throw FixedRouteError.disconnected }
                transitions.append((distance, node, lastRoad, road))
                points.append(contentsOf: legPath.points.dropFirst())
            } else {
                points.append(contentsOf: legPath.points)
            }
            previous = (leg, road)
            distance += legPath.length
        }
        let path = RoutePath(points)
        self.path = path
        let plannedIDs = Set(legs.map(\.id))
        self.roads = roads.filter { !plannedIDs.contains($0.id) && $0.path.points.count >= 2 && $0.path.length > 0.5 }
        maneuvers = transitions.compactMap { meters, node, incoming, outgoing in
            let kind: FixedManeuver.Kind
            if incoming.roundabout != outgoing.roundabout {
                kind = outgoing.roundabout ? .enterRoundabout : .exitRoundabout
            } else {
                guard !incoming.roundabout,
                      roads.contains(where: { alternative in
                          alternative.id != incoming.id && alternative.id != outgoing.id
                              && alternative.level == outgoing.level
                              && ((alternative.from == node && alternative.forward)
                                  || (alternative.to == node && alternative.backward))
                      })
                else { return nil }
                let enter = path.position(at: max(0, meters - 12)).bearing(to: path.position(at: meters))
                let leave = path.position(at: meters).bearing(to: path.position(at: min(path.length, meters + 12)))
                let change = signedHeadingChange(from: enter, to: leave)
                if change > 32 { kind = .right }
                else if change < -32 { kind = .left }
                else { kind = .junction }
            }
            return FixedManeuver(meters: meters, kind: kind, street: outgoing.name)
        }
    }
}

enum FixedRouteError: Error { case missingRoad, disconnected }

struct FixedRouteTracker {
    enum Phase: Equatable { case acquiring, tracking, uncertain, offRoute, arrived }

    let route: FixedRoute
    private(set) var phase = Phase.acquiring
    private(set) var progress = 0.0
    private(set) var match: RouteProjection?
    private var lastTime: Double?
    private var lastTrustedTime: Double?
    private var consecutiveGood = 0
    private var consecutiveMisses = 0

    init(route: FixedRoute) {
        self.route = route
    }

    var next: (maneuver: FixedManeuver, remaining: Double)? {
        guard phase == .tracking,
              let maneuver = route.maneuvers.first(where: { $0.meters >= progress - 3 })
        else { return nil }
        return (maneuver, max(0, maneuver.meters - progress))
    }

    func junctionCue(speed: Double) -> JunctionCue? {
        guard phase == .tracking else { return nil }
        return JunctionCue.strongest(route.maneuvers.lazy.map { JunctionCue(meters: $0.meters, kind: $0.junctionKind) },
                                     progress: progress, speed: speed)
    }

    mutating func ingest(_ fix: LocationSample) {
        guard phase != .arrived, fix.time.isFinite, fix.time > (lastTime ?? -.infinity)
        else { return }
        let dt = min(6, max(0.25, fix.time - (lastTrustedTime ?? fix.time)))
        lastTime = fix.time
        guard fix.point.valid, (0...24).contains(fix.accuracy), fix.speed.isFinite else {
            miss(ambiguous: true)
            return
        }
        let radius = min(22, max(8, fix.accuracy * 1.8))
        let speed = min(40, max(0, fix.speed))
        let course = speed >= 2 ? fix.course.flatMap { $0.isFinite && $0 >= 0 && $0 < 360 ? $0 : nil } : nil
        let reach = lastTrustedTime == nil ? 42 : min(88, max(19, speed * dt + 14))
        let estimate = progress + speed * dt
        guard let candidate = route.path.project(fix.point, from: progress - 13, to: progress + reach,
                                                  course: course, expected: estimate),
              candidate.offset <= radius,
              course.map({ angularDifference($0, candidate.bearing) < 82 }) ?? true
        else {
            miss(ambiguous: false)
            return
        }

        let tolerance = max(3, fix.accuracy * 0.55)
        let passedTolerance = max(4, fix.accuracy * 0.8)
        if phase == .tracking, candidate.meters < progress - passedTolerance, candidate.offset > passedTolerance {
            miss(ambiguous: true)
            return
        }
        var stronger = false
        var unclear = false
        for road in route.roads {
            guard road.forward || road.backward, let closest = road.path.project(fix.point, from: 0, to: road.path.length),
                  closest.offset <= radius
            else { continue }
            if let course {
                let forward = road.forward ? angularDifference(course, closest.bearing) : .infinity
                let backward = road.backward ? angularDifference(course, closest.bearing + 180) : .infinity
                if min(forward, backward) >= 65 { continue }
            }
            let advantage = candidate.offset - closest.offset
            if advantage > tolerance { stronger = true; break }
            if abs(advantage) <= tolerance,
               course == nil || road.level != 0 || candidate.point.distance(to: closest.point) > 4 {
                unclear = true
            }
        }
        if stronger || unclear {
            miss(ambiguous: !stronger)
            return
        }

        consecutiveMisses = 0
        consecutiveGood += 1
        guard phase == .tracking || consecutiveGood >= 2 else { return }
        progress = max(progress, candidate.meters)
        match = RouteProjection(point: route.path.position(at: progress), meters: progress,
                                offset: candidate.offset, bearing: route.path.bearing(at: progress))
        lastTrustedTime = fix.time
        phase = route.path.length - progress <= 2 && fix.point.distance(to: route.path.position(at: route.path.length)) <= radius
            ? .arrived : .tracking
    }

    private mutating func miss(ambiguous: Bool) {
        consecutiveGood = 0
        if ambiguous {
            consecutiveMisses = 0
            if phase != .offRoute { phase = .uncertain }
        } else {
            consecutiveMisses += 1
            phase = (phase == .offRoute || consecutiveMisses >= 3) ? .offRoute : .uncertain
        }
    }
}

struct FixedCamera {
    let center: Point
    let heading: Double
    let altitude: Double
    let pitch: Double

    init(path: RoutePath, at progress: Double, speed: Double, remaining: Double?,
         pitched: Bool, previous: Self?) {
        let metersPerSecond = min(25, max(0, speed))
        let approach = min(1, max(0, (150 - (remaining ?? 150)) / 120))
        let forward = min(115, max(23, 26 + metersPerSecond * 3.0 - approach * 19))
        center = path.position(at: min(path.length, progress + forward))
        let target = path.bearing(at: progress)
        let angle = previous.map { $0.heading + signedHeadingChange(from: $0.heading, to: target) * 0.40 } ?? target
        heading = (angle + 360).truncatingRemainder(dividingBy: 360)
        let targetAltitude = 350 + metersPerSecond * 10 - approach * 115
        altitude = previous.map { $0.altitude + (targetAltitude - $0.altitude) * 0.38 } ?? targetAltitude
        pitch = pitched ? 51 - approach * 7 : 0
    }
}

private func signedHeadingChange(from: Double, to: Double) -> Double {
    (to - from + 540).truncatingRemainder(dividingBy: 360) - 180
}
