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
    private let auditedLanes: (meters: Double, guide: LaneGuide)?

    init(course: FixedCourse, map: WZDFRoadMap, official: BusRoute? = nil) throws {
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
        auditedLanes = course == .city && official?.id == "28085" ? Self.bindLanes(route, official: official) : nil
        if course == .roundabout, let edge = roads.first(where: { $0.id == 0 && $0.forward && $0.backward }),
           let junction = edge.path.points.last {
            branch = RoutePath(Array(edge.path.points.reversed()))
            branchAt = route.path.project(junction, from: 0, to: route.path.length)?.meters
        } else {
            branch = nil
            branchAt = nil
        }
    }

    private static func bindLanes(_ route: FixedRoute, official: BusRoute?) -> (Double, LaneGuide)? {
        guard let official else { return nil }
        let reference = RoutePath(official.geometry)
        let guides = official.sections.flatMap(\.maneuvers).filter { $0.type == 10 && $0.laneGuide?.isComplete == true }
        for turn in guides {
            guard let guide = turn.laneGuide else { continue }
            let path = route.path
            for junction in route.maneuvers where junction.kind == .right {
                guard junction.meters >= 22, path.length - junction.meters >= 22,
                      path.position(at: junction.meters).distance(to: reference.position(at: turn.meters)) <= 12
                else { continue }
                let before = route.path.position(at: junction.meters - 22)
                let after = route.path.position(at: junction.meters + 22)
                guard let entry = reference.project(before, from: turn.meters - 55, to: turn.meters - 5),
                      let exit = reference.project(after, from: turn.meters + 5, to: turn.meters + 55),
                      entry.offset <= 11, exit.offset <= 11,
                      angularDifference(path.bearing(at: junction.meters - 22), entry.bearing) <= 28,
                      angularDifference(path.bearing(at: junction.meters + 22), exit.bearing) <= 28
                else { continue }
                return (junction.meters, LaneGuide(beginMeters: max(0, junction.meters - (turn.meters - guide.beginMeters)),
                                                  lanes: guide.lanes))
            }
        }
        return nil
    }

    var laneGuide: LaneGuide? {
        guard let auditedLanes, tracker.next?.maneuver.meters == auditedLanes.meters,
              auditedLanes.guide.isVisible(at: tracker.progress, turnMeters: auditedLanes.meters,
                                           speed: sample?.speed ?? 0, kind: .street)
        else { return nil }
        return auditedLanes.guide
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

// Index the official trip by location, then accept only unambiguous, connected directed edges.
enum OfficialRoadMatch {
    private struct Node: Hashable { let tile: Int; let index: Int }
    private struct Edge {
        let start: Node
        let end: Node
        let low: Double
        let high: Double
        let level: Int
        let points: [Point]
    }

    static func verifiedExits(_ official: BusRoute, map: WZDFRoadMap) -> Set<String> {
        struct Arc {
            let target: Node
            let path: RoutePath
            let ring: Bool
            let level: Int
        }
        let rings = map.roads.filter { $0.roundabout }
        let ringTiles = Set(rings.compactMap { $0.topology?.key.tile })
        var outgoing = [Node: [Arc]]()
        var entrances = Set<Node>()
        for road in map.roads {
            guard let t = road.topology, ringTiles.contains(t.key.tile), road.vertices.count >= 2 else { continue }
            let a = Node(tile: t.key.tile, index: t.fromIndex)
            let b = Node(tile: t.key.tile, index: t.toIndex)
            let points = road.vertices.map { Point(lat: $0.lat, lon: $0.lon) }
            if t.forward {
                outgoing[a, default: []].append(Arc(target: b, path: RoutePath(points), ring: road.roundabout, level: t.level))
                if !road.roundabout { entrances.insert(b) }
            }
            if t.backward {
                outgoing[b, default: []].append(Arc(target: a, path: RoutePath(Array(points.reversed())), ring: road.roundabout, level: t.level))
                if !road.roundabout { entrances.insert(a) }
            }
        }
        let reference = RoutePath(official.geometry)
        let entries = entrances.filter { outgoing[$0]?.contains(where: { $0.ring }) == true }
        var verified = Set<String>()
        for section in official.sections {
            for (turn, exit) in zip(section.maneuvers, section.maneuvers.dropFirst()) {
                guard turn.type == 26, exit.type == 27, let number = turn.roundaboutExit else { continue }
                let entryPoint = reference.position(at: turn.meters)
                let exitPoint = reference.position(at: exit.meters)
                let candidates = entries.filter { node in
                    outgoing[node]?.first?.path.points.first.map { $0.distance(to: entryPoint) <= 9 } == true
                }
                guard candidates.count == 1, var node = candidates.first else { continue }
                var visited = Set<Node>()
                var count = 0
                while visited.insert(node).inserted {
                    let next = (outgoing[node] ?? []).filter { $0.ring }
                    guard next.count == 1, let arc = next.first, let end = arc.path.points.last else { break }
                    node = arc.target
                    let branches = (outgoing[node] ?? []).filter { !$0.ring && $0.level == arc.level }
                    guard branches.count <= 1 else { break }
                    if let branch = branches.first {
                        count += 1
                        if end.distance(to: exitPoint) <= 9 {
                            let heading = reference.bearing(at: exit.meters + 12)
                            if count == number && angularDifference(branch.path.bearing(at: 8), heading) < 30 {
                                verified.insert(turn.id)
                            }
                            break
                        }
                    }
                }
            }
        }
        return verified
    }

    // Surveyed route 381 exits on Road 50. Require directed connectivity and agreement with GTFS on both legs.
    static func road50Exit(route: BusRoute, map: WZDFRoadMap, path: RoutePath)
        -> (path: RoutePath, id: String, meters: Double, ramp: [Point])? {
        let north = route.id == "28085"
        guard north || route.id == "28084" else { return nil }
        let tile = north ? 387354174 : 387354176
        let id = north ? "1-0-19-869" : "0-0-7-162"
        guard let turn = route.sections.flatMap(\.maneuvers).first(where: { $0.id == id && $0.type == 20 }) else { return nil }
        func directed(_ line: Int, reverse: Bool) -> (RoutePath, Int, Int, Int)? {
            guard let road = map.roads.first(where: { $0.topology?.key == .init(tile: tile, line: line) }),
                  let t = road.topology, reverse ? t.backward : t.forward, road.vertices.count >= 2 else { return nil }
            let vertices = road.vertices.map { Point(lat: $0.lat, lon: $0.lon) }
            return (RoutePath(reverse ? Array(vertices.reversed()) : vertices),
                    reverse ? t.toIndex : t.fromIndex, reverse ? t.fromIndex : t.toIndex, t.level)
        }
        guard let incoming = directed(north ? 6 : 9, reverse: !north),
              let ramp = directed(north ? 10 : 33, reverse: !north),
              let main = directed(north ? 8 : 10, reverse: north),
              incoming.2 == ramp.1, main.1 == ramp.1, incoming.3 == ramp.3,
              let fork = ramp.0.points.first, incoming.0.points.last == fork,
              main.0.points.first == fork else { return nil }
        let reference = RoutePath(route.geometry)
        let band = max(0,turn.meters-220)...min(reference.length,turn.meters+230)
        guard let node = reference.project(fork, from: band.lowerBound, to: band.upperBound), node.offset <= 10 else { return nil }
        let approach = incoming.0.slice(max(0,incoming.0.length-105)...incoming.0.length)
        let departure = ramp.0.slice(0...min(95,ramp.0.length))
        let road = RoutePath(approach + departure.dropFirst())
        guard reference.aligned(to: road, within: band) != nil,
              let aligned = path.aligned(to: road, within: band),
              let anchor = aligned.project(fork, from: node.meters-15, to: node.meters+15),
              anchor.offset < 1 else { return nil }
        return (aligned, id, anchor.meters, departure)
    }

    static func build(_ official: BusRoute, map: WZDFRoadMap) -> RoutePath {
        let reference = RoutePath(official.geometry)
        var grid: [Int: [Double]] = [:]
        func cell(_ lat: Int, _ lon: Int) -> Int { lat * 1_000_000 + lon }
        for m in stride(from: 0.0, through: reference.length, by: 10) {
            let point = reference.position(at: m)
            grid[cell(Int(point.lat * 2000), Int(point.lon * 2000)), default: []].append(m)
        }
        func anchor(_ point: Point) -> RouteProjection? {
            let lat = Int(point.lat * 2000), lon = Int(point.lon * 2000)
            var nearby = [Double]()
            for y in (lat-1)...(lat+1) {
                for x in (lon-1)...(lon+1) { nearby += grid[cell(y,x)] ?? [] }
            }
            guard let low = nearby.min(), let high = nearby.max(), high-low < 450,
                  let p = reference.project(point, from: low-12, to: high+12), p.offset <= 13
            else { return nil }
            return p
        }
        var edges: [Edge] = []
        for road in map.roads {
            guard let t = road.topology, let first = road.vertices.first, let last = road.vertices.last,
                  let a = anchor(Point(lat: first.lat, lon: first.lon)),
                  let b = anchor(Point(lat: last.lat, lon: last.lon)) else { continue }
            let forward = a.meters < b.meters
            guard forward ? t.forward : t.backward else { continue }
            let points = road.vertices.map { Point(lat: $0.lat, lon: $0.lon) }
            let directed = RoutePath(forward ? points : Array(points.reversed()))
            let low = min(a.meters,b.meters), high = max(a.meters,b.meters)
            let span = high - low
            guard span > 3, abs(directed.length-span) < max(4, span*0.07) else { continue }
            // A candidate must follow the official shape through its interior, in the same direction.
            let intervals = max(7, Int(ceil(directed.length / 8)))
            let samples = (1..<intervals).map { Double($0) / Double(intervals) }
            guard samples.allSatisfy({ fraction in
                let predicted = low + span * fraction
                let roadDistance = directed.length * fraction
                let spot = directed.position(at: roadDistance)
                guard let hit = reference.project(spot, from: max(low, predicted-18),
                                                   to: min(high, predicted+18), expected: predicted)
                else { return false }
                return hit.offset <= 13
                    && angularDifference(directed.bearing(at: roadDistance), hit.bearing) < 34
            }) else { continue }
            edges.append(Edge(start: Node(tile: t.key.tile, index: forward ? t.fromIndex : t.toIndex),
                              end: Node(tile: t.key.tile, index: forward ? t.toIndex : t.fromIndex),
                              low: low, high: high, level: t.level, points: directed.points))
        }
        edges.sort { $0.low < $1.low }
        var unique: [Edge] = []
        var farthest = -Double.infinity
        for (i,e) in edges.enumerated() {
            let overlapBefore = farthest > e.low+1
            let overlapAfter = i+1 < edges.count && edges[i+1].low < e.high-1
            farthest = max(farthest,e.high)
            if !overlapBefore && !overlapAfter { unique.append(e) }
        }
        var result = reference
        var chain: [Edge] = []
        func apply() {
            guard let first = chain.first, let last = chain.last,
                  first.low > 2, last.high < reference.length-2 else { return }
            // A lone long curve is usable only when both joins and the full interior agree.
            if chain.count == 1 {
                guard first.high - first.low >= 50, first.points.count >= 3,
                      let a = first.points.first, let b = first.points.last,
                      a.distance(to: reference.position(at: first.low)) < 3,
                      b.distance(to: reference.position(at: first.high)) < 3 else { return }
                let road = RoutePath(first.points)
                for m in stride(from: 0.0, through: road.length, by: 4.0) {
                    let predicted = first.low + (first.high - first.low) * m / road.length
                    guard road.position(at: m).distance(to: reference.position(at: predicted)) < 6 else { return }
                }
            }
            let points = first.points + chain.dropFirst().flatMap { Array($0.points.dropFirst()) }
            let band = max(0,first.low-10)...min(reference.length,last.high+10)
            if let path = result.aligned(to: RoutePath(points), within: band, checkJoins: true) { result = path }
        }
        for e in unique {
            if let previous = chain.last,
               (previous.end != e.start && previous.end.tile == e.start.tile)
                || abs(previous.high - e.low) > 0.5 || previous.level != e.level
                || previous.points.last != e.points.first {
                apply()
                chain.removeAll(keepingCapacity: true)
            }
            chain.append(e)
        }
        apply()
        return result
    }
}
