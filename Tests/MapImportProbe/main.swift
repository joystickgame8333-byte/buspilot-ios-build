import Foundation

let root = URL(fileURLWithPath: "/inputs/")
func decode<T: Decodable>(_ filename: String, as type: T.Type) throws -> T {
    try JSONDecoder().decode(type, from: Data(contentsOf: root.appendingPathComponent(filename)))
}
let inventories = try decode("BusPilotLaneCounts.json", as: [String:LaneInventory].self)
let extra = try decode("BusPilotLocalGuidance.json", as: [String:[InstructionSection]].self)
let routes = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("Route") }.sorted()
let points = try routes.flatMap { try decode($0, as: BusRoute.self).geometry }
let x = points.map { Int($0.lon * 1_000_000) }, y = points.map { Int($0.lat * 1_000_000) }
let bounds = WZDFBounds(west: x.min()! - 18_000, south: y.min()! - 18_000,
                        east: x.max()! + 18_000, north: y.max()! + 18_000)
let roadMap: WZDFRoadMap?
do {
    roadMap = try WZDFRoadMap.read(root.appendingPathComponent("TILES_NT.DB"), corridor: bounds)
    print("MAP", roadMap!.roads.count,roadMap!.tileCount)
} catch {
    print("MAP FAILURE",error)
    roadMap = nil
}
for filename in routes {
    var route = try decode(filename, as: BusRoute.self)
    route.sections = (route.sections + (extra[route.id] ?? [])).sorted { $0.start < $1.start }
    try route.validate()
    guard let inventory = inventories[route.id], inventory.matches(route) else { fatalError("lane bands") }
    route.laneInventory = inventory
    var observed = Set<Double>()
    var camera: DriveCamera?
        var path = roadMap.map { OfficialRoadMatch.build(route, map: $0) } ?? RoutePath(route.geometry)
        if route.id == "28085", let map = roadMap {
            for course in FixedCourse.allCases {
                guard let replay = try? FixedRouteReplay(course: course, map: map) else { continue }
                let band = course == .city ? 45_400.0...46_250.0 : 8_800.0...10_800.0
                path = path.aligned(to: replay.tracker.route.path, within: band) ?? path
            }
        }
        for turn in route.sections.lazy.flatMap(\.maneuvers) where turn.type == 26 {
            guard let vertices = turn.roadGeometry, vertices.count >= 2, vertices.allSatisfy(\.valid) else { continue }
            let ring = RoutePath(vertices)
            let lower = max(0, turn.meters - 15)
            let upper = min(path.length, turn.meters + ring.length + 25)
            path = path.aligned(to: ring, within: lower...upper) ?? path
        }
        var visualRoute = route

        if let map = roadMap, let exit = OfficialRoadMatch.road50Exit(route: route, map: map, path: path) {
            for section in visualRoute.sections.indices {
                if let index = visualRoute.sections[section].maneuvers.firstIndex(where: { $0.id == exit.id }) {
                    visualRoute.sections[section].maneuvers[index].meters = exit.meters
                }
            }
            path = exit.path

        }

    let reference = RoutePath(route.geometry)
    var maximum = 0.0
    var kinks = 0
    for m in stride(from: 5.0, to: path.length-5, by: 2) {
        maximum = max(maximum,path.position(at:m).distance(to:reference.position(at:m)))
        let a = path.position(at:m-5), b = path.position(at:m), c = path.position(at:m+5)
        let d = reference.position(at:m-5), e = reference.position(at:m), f = reference.position(at:m+5)
        if angularDifference(a.bearing(to:b),b.bearing(to:c)) > 50 && angularDifference(d.bearing(to:e),e.bearing(to:f)) < 15 { kinks += 1 }
    }
    print("TRACE",route.id,maximum,kinks)
    for section in route.sections {
        for (i,t) in section.maneuvers.enumerated() where t.type == 26 && t.id.hasPrefix("wzdf-") {
            let loop = t.circleGeometry!, arc = t.roadGeometry!
            require(loop.first == loop.last && loop.starts(with:arc),"wrong ring")
            require(i+1 < section.maneuvers.count && section.maneuvers[i+1].type == 27, "missing exit")
        }
    }
    var tracker = TripTracker(route: visualRoute, roadPath: path)
    var motion = SimulationMotion()
    var position = 0.0
    var seen = Set<String>()
    var gaps = 0.0
    var lanes = Set<String>()
    var stopMismatch = 0
    var prev = 0.0
    var fast = Set<String>()
    var medium = Set<String>()
    var maxStep = 0.0
    var lastFrame = 0.0
    var fastest = 0.0
    var passed = Set<String>()
    let cues = route.sections.flatMap { $0.maneuvers }
    var permitted = OfficialRoadMatch.verifiedExits(route, map: roadMap!)
    permitted.formUnion(cues.filter { $0.id.hasPrefix("wzdf-") && $0.roundaboutExit != nil }.map { $0.id })
    let rings = cues.filter { $0.type == 26 }
    print("RINGS",route.id,rings.count,rings.filter { permitted.contains($0.id) && $0.roundaboutExit != nil }.count)
    for i in 0...80000 {
        let tick = motion.advance(from: position, path: path, stops: route.stops, maneuver: tracker.nextManeuver)
        position = tick.meters
        let sample = LocationSample(point: path.position(at: position), course: path.bearing(at: position), speed: tick.speed, accuracy: 4, time: Double(i)/4)
        tracker.ingest(sample)
        if let count = tracker.segmentLaneCount {
            guard let band = inventory.bands.first(where: { $0.start <= tracker.progress && $0.end >= tracker.progress }),
                  band.count == count else { fatalError("stale lane count") }
            observed.insert(band.start)
        }
        let cue = tracker.nextManeuver
        let nextFrame = DriveCamera(course:sample.course!,path:path,progress:position,speed:tick.speed,
            remaining:cue.map{$0.meters-position},pitched:true,elapsed:0.25,previous:camera,junction:cue?.junctionKind ?? .street)
        require((185...775).contains(nextFrame.altitude) && (40...58).contains(nextFrame.pitch),"camera range")
        if let prior = camera { require(angularDifference(nextFrame.heading,prior.heading) <= 18.001,"camera jump") }
        camera = nextFrame
        if position < 5000 { fastest = max(fastest,tick.speed) }
        if (i+1)%12 == 0 {
            maxStep = max(maxStep,position-lastFrame)
            lastFrame = position
            if let t = tracker.nextManeuver { fast.insert(t.id) }
        }
        if (i+1)%4 == 0, let t = tracker.nextManeuver { medium.insert(t.id) }
        if let stop = tracker.nextStop, position < stop.meters { passed.insert(stop.code) }
        if let turn = tracker.nextManeuver {
            seen.insert(turn.id)
            if let guide = turn.laneGuide, guide.isVisible(at: tracker.progress, turnMeters: turn.meters, speed: tick.speed, kind: turn.junctionKind ?? .street) {
                lanes.insert(turn.id)
            }
        } else { gaps += position - prev }
        if tick.speed == 0 && route.stops.contains(where: { abs($0.meters-position)<0.2 && $0.sequence == tracker.visits }) { stopMismatch += 1 }
        prev = position
        if tracker.phase == .arrived || position >= path.length { break }
    }
    print("LANEBANDS",route.id, observed.count,inventory.bands.count)
    print("CADENCE",route.id,seen.count,medium.count,fast.count,maxStep,fastest*3.6)
    for t in cues where !seen.contains(t.id) { print("SKIPPED",route.id,t.id,t.meters,t.type) }
    print("REPLAY", route.id, tracker.phase, tracker.visits, route.stops.count, "cues",seen.count, "lanes",lanes.count, "gapM", Int(gaps), "dwellNextFrames",stopMismatch)
    if route.id == "27925-v1" {
        func fix(_ m: Double, _ v: Double, _ time: Double) -> LocationSample {
            LocationSample(point: path.position(at: m), course: nil, speed: v, accuracy: 4, time: time)
        }
        var field = TripTracker(route: route, roadPath: path, confirmStopDeparture: true)
        field.ingest(fix(route.stops[0].meters, 0, 1))
        let saved = TripCheckpoint(kind: .observation, tracker: field)
        var resumed = TripTracker(route: route, roadPath: path, confirmStopDeparture: true)
        resumed.restore(saved)
        for m in stride(from: 15.0, through: 135.0, by: 10) {
            resumed.ingest(fix(m, 10, m/10+1))
            field.ingest(fix(m, 10, m/10+1))
        }
        print("FIELD after restore", resumed.phase,resumed.visits,"continuous",field.phase,field.visits)
        for gap in [30.0,60,90,120,150,180,210,240,290] {
            var test = field
            test.loseLocation()
            for m in stride(from: 135+gap, through: 225+gap, by: 10) { test.ingest(fix(m,10,m/10+1)) }
            print("GAP",gap,test.phase,test.progress)
        }
        field.loseLocation()
        for m in stride(from: 425.0, through: 515.0, by: 10) { field.ingest(fix(m, 10, m/10+1)) }
        print("FIELD after GPS gap",field.phase,field.progress)
    }
}

func require(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fatalError(message) }
}
