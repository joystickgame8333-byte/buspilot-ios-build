import Foundation

enum FixedCourse: String, CaseIterable, Identifiable {
    case roundabout, city
    var id: Self { self }
    var title: String {
        switch self {
        case .roundabout: "כיכר וכביש 60"
        case .city: "נתיבים בירמיהו והצבי"
        }
    }

    var tile: Int { self == .roundabout ? 387246154 : 387372179 }
    var legs: [FixedLeg] {
        switch self {
        case .roundabout: [.init(id: 5, reverse: true), .init(id: 4), .init(id: 12, reverse: true),
                           .init(id: 1), .init(id: 3, reverse: true)]
        case .city: [.init(id: 105), .init(id: 17), .init(id: 125), .init(id: 130)]
        }
    }
}

struct FixedRouteReplay {
    let course: FixedCourse
    private(set) var tracker: FixedRouteTracker
    private(set) var camera: FixedCamera?
    private(set) var sample: LocationSample?
    private(set) var traveled = 0.0
    private(set) var branchDistance = 0.0
    private(set) var branchArmed = false
    private(set) var branchReturning = false
    private var branchUsed = false
    private var time = 0.0
    private let branch: RoutePath?
    private let branchAt: Double?
    let hasLaneMetadata: Bool

    init(course: FixedCourse, map: WZDFRoadMap) throws {
        self.course = course
        let roads = map.roads.compactMap { road -> FixedRoad? in
            guard let topology = road.topology, topology.key.tile == course.tile else { return nil }
            return FixedRoad(id: topology.key.line, from: topology.fromIndex, to: topology.toIndex,
                             path: RoutePath(road.vertices.map { Point(lat: $0.lat, lon: $0.lon) }),
                             forward: topology.forward, backward: topology.backward, level: topology.level,
                             roundabout: road.roundabout, name: road.name, laneCode: topology.laneCode)
        }
        let courseIDs = Set(course.legs.map(\.id))
        hasLaneMetadata = roads.contains { courseIDs.contains($0.id) && ($0.laneCode ?? 0) != 0 }
        let route = try FixedRoute(roads: roads, legs: course.legs)
        tracker = FixedRouteTracker(route: route)
        if course == .roundabout, let edge = roads.first(where: { $0.id == 0 && $0.forward && $0.backward }),
           let junction = edge.path.points.last {
            branch = RoutePath(Array(edge.path.points.reversed()))
            branchAt = route.path.project(junction, from: 0, to: route.path.length)?.meters
        } else {
            branch = nil
            branchAt = nil
        }
    }

    var canArmBranch: Bool { branchAt.map { traveled + 5 < $0 } == true && !branchArmed && !branchUsed }
    mutating func armBranch() { if canArmBranch { branchArmed = true } }

    mutating func tick(pitched: Bool) {
        let step = 4.2
        let plan = tracker.route.path
        let movement: (point: Point, heading: Double)
        if branchArmed, let branch, let branchAt, traveled + step >= branchAt {
            traveled = branchAt
            if branchReturning {
                branchDistance = max(0, branchDistance - step)
                if branchDistance == 0 { branchArmed = false; branchUsed = true }
            } else {
                branchDistance = min(70, branchDistance + step)
            }
            let bearing = branch.bearing(at: branchDistance) + (branchReturning ? 180 : 0)
            movement = (branch.position(at: branchDistance), bearing.truncatingRemainder(dividingBy: 360))
            if branchDistance >= 70 { branchReturning = true }
        } else {
            movement = (plan.position(at: traveled), plan.bearing(at: traveled))
            traveled = min(plan.length, traveled + step)
        }
        time += 0.35
        let drift = sin(time * 2) * 2.0 / 111_195
        let point = Point(lat: movement.point.lat + drift, lon: movement.point.lon - drift * 0.5)
        let fix = LocationSample(point: point, course: movement.heading, speed: 12, accuracy: 5, time: time)
        sample = fix
        tracker.ingest(fix)
        if tracker.phase == .tracking || tracker.phase == .arrived || camera == nil {
            camera = FixedCamera(path: plan, at: tracker.progress, speed: fix.speed,
                                 remaining: tracker.next?.remaining, pitched: pitched, previous: camera)
        }
    }
}
