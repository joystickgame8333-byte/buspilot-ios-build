import Foundation

func verifyFixedTrackerControls() throws {
    func p(_ x: Double, _ y: Double) -> Point {
        Point(lat: 31.54 + y / 111_195, lon: 35.13 + x / 94_900)
    }
    func road(_ id: Int, _ a: Int, _ b: Int, _ points: [Point], level: Int = 0) -> FixedRoad {
        FixedRoad(id: id, from: a, to: b, path: RoutePath(points), forward: true, backward: true,
                  level: level, roundabout: false, name: nil, laneCode: nil)
    }
    let main = road(1, 1, 2, [p(0, 0), p(0, 160)])
    let parallel = road(2, 3, 4, [p(13, 0), p(13, 160)])
    let bridge = road(3, 5, 6, [p(-80, 70), p(80, 70)], level: 1)
    do {
        _ = try FixedRoute(roads: [main, bridge], legs: [.init(id: 1), .init(id: 3)])
        fatalError("A geometric overpass must not produce a route connection")
    } catch FixedRouteError.disconnected {}
    let route = try FixedRoute(roads: [main, parallel, bridge], legs: [.init(id: 1)])
    require(route.maneuvers.isEmpty, "An overpass or parallel road must not produce a turn")
    var tracker = FixedRouteTracker(route: route)
    var time = 0.0
    func feed(_ x: Double, _ y: Double, _ course: Double? = 0) {
        time += 0.5
        tracker.ingest(LocationSample(point: p(x, y), course: course, speed: 10, accuracy: 5, time: time))
    }
    feed(0, 4); feed(0, 9)
    require(tracker.phase == .tracking && tracker.progress > 8, "Acquire only after a consistent approach")
    let good = tracker.progress
    feed(13, 13); feed(13, 18); feed(13, 23); feed(13, 28)
    require(tracker.phase == .offRoute && tracker.progress == good && tracker.next == nil,
            "Parallel carriageway departure must freeze progress")
    feed(0, 30); feed(0, 35)
    require(tracker.phase == .tracking && tracker.progress > good, "Reacquire the actual carriageway")
    feed(0, 48); feed(0, 59)
    feed(0, 70, nil)
    require(tracker.phase == .uncertain, "An unresolved overpass fix must not force a match")
    feed(0, 72); feed(0, 78)
    require(tracker.phase == .tracking && tracker.progress > 75, "Use heading to resolve the overpass")
    let far = FixedCamera(path: route.path, at: 40, speed: 17, remaining: 180, pitched: true, previous: nil)
    let near = FixedCamera(path: route.path, at: 45, speed: 17, remaining: 30, pitched: true, previous: far)
    let flat = FixedCamera(path: route.path, at: 45, speed: 17, remaining: 30, pitched: false, previous: nil)
    require(far.altitude > near.altitude && far.pitch > near.pitch && flat.pitch == 0,
            "Camera must zoom progressively for a maneuver and support 2D")
    let cruise = DriveCamera(course: 359, path: nil, progress: 0, speed: 22,
                            remaining: nil, pitched: true, elapsed: 0.25, previous: nil)
    let corner = DriveCamera(course: 2, path: nil, progress: 0, speed: 12,
                            remaining: 25, pitched: true, elapsed: 0.25, previous: cruise)
    require(angularDifference(cruise.heading, corner.heading) < 3 && corner.altitude < cruise.altitude
            && corner.pitch < cruise.pitch && DriveCamera.markerFraction == 0.70,
            "Drive framing must take the short turn across north and smoothly zoom into a maneuver")
    print("PASS fixed route controls: parallel drift, grade separation, ambiguity, reacquisition and camera")
}

func verifyFixedLocalReplay(_ map: WZDFRoadMap, routeURL: URL) throws {
    let official = try JSONDecoder().decode(BusRoute.self, from: Data(contentsOf: routeURL))
    let reference = RoutePath(official.geometry)
    let aligned = OfficialRoadMatch.build(official, map: map)
    require(aligned.points != reference.points && abs(aligned.length-reference.length) < 0.01,
            "Connected original road edges must refine the full trip without shifting its stop distances")
    print("REAL aligned vertices=\(aligned.points.count) original=\(reference.points.count)")
    for course in FixedCourse.allCases {
        var replay = try FixedRouteReplay(course: course, map: map, official: official)
        let path = replay.tracker.route.path
        let kinds = replay.tracker.route.maneuvers.map(\.kind)
        if course == .roundabout {
            require(kinds.contains(.enterRoundabout) && kinds.contains(.exitRoundabout) && kinds.contains(.left),
                    "Roundabout entry, exit and the following left turn must come from the connected WZDF road sequence")
            replay.armBranch()
            require(replay.branchArmed, "The real branch must be available")
        } else {
            require(kinds.contains(.right) && replay.hasLaneMetadata, "Expected the real junction and lane-code evidence")
        }
        let band = course == .roundabout ? 8_800.0...10_800.0 : 45_400.0...46_250.0
        var maxDistance = 0.0
        var offset = 0.0
        while offset <= path.length {
            guard let difference = reference.project(path.position(at: offset), from: band.lowerBound,
                                                     to: band.upperBound)?.offset else { fatalError("No GTFS comparison") }
            maxDistance = max(maxDistance, difference)
            offset += 4
        }
        require(maxDistance <= 30, "WZDF course exceeds 30 m from the official geometry: \(maxDistance)")
        var sawLanes = false
        var sawDeviation = false
        var sawRecovery = false
        var tracked = 0
        var steps = 0
        var maxProgressError = 0.0
        var camera: DriveCamera?
        for i in 0..<500 {
            let traveledBefore = replay.traveled
            replay.tick(pitched: true)
            steps = i + 1
            if let guide = replay.laneGuide {
                require(course == .city && guide.lanes.map(\.valid) == [false, false, false, true]
                        && replay.tracker.next?.maneuver.street == "הצבי",
                        "Only the verified approach and outbound WZDF edge can show the four-lane plate")
                sawLanes = true
            }
            if replay.tracker.phase == .offRoute { sawDeviation = true }
            if replay.tracker.phase == .tracking {
                let focus = replay.tracker.junctionCue(speed: replay.sample?.speed ?? 0)
                let next = DriveCamera(course: replay.tracker.match?.bearing ?? 0, path: path,
                                       progress: replay.tracker.progress, speed: replay.sample?.speed ?? 0,
                                       remaining: focus.map { $0.meters - replay.tracker.progress },
                                       pitched: true, elapsed: 0.35, previous: camera, junction: focus?.kind ?? .street)
                require((185...775).contains(next.altitude) && (40...58).contains(next.pitch), "Camera framing left bounds")
                if let camera {
                    require(angularDifference(next.heading, camera.heading) <= 41, "Camera jumped between replay samples")
                }
                camera = next
                if sawDeviation { sawRecovery = true }
                if replay.branchDistance == 0 {
                    tracked += 1
                    maxProgressError = max(maxProgressError, abs(replay.tracker.progress - traveledBefore))
                }
            }
            if replay.tracker.phase == .arrived { break }
        }
        print("FIXED \(course.rawValue) phase=\(replay.tracker.phase) length=\(path.length) GTFS worst=\(maxDistance) "
              + "progressError=\(maxProgressError) tracked=\(tracked)/\(steps) deviation=\(sawDeviation) recovery=\(sawRecovery) "
              + "verifiedLanePlate=\(sawLanes) maneuvers=\(kinds.map(\.rawValue).joined(separator: ","))")
        require(replay.tracker.phase == .arrived && maxProgressError <= 9 && tracked >= 12, "Real WZDF replay must finish with bounded progress error")
        require(sawLanes == (course == .city) && replay.laneGuide == nil, "Lane plate must appear only on the audited approach and clear at arrival")
        require(course == .city || (sawDeviation && sawRecovery), "Expected detection and recovery on the real alternate branch")
    }
}
