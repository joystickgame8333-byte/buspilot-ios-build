import Foundation

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        FileHandle.standardError.write(Data(("FAIL: " + message + "\n").utf8))
        exit(1)
    }
}

let route = try JSONDecoder().decode(BusRoute.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
try route.validate()
check(route.geometry.count == 1360, "Official geometry must retain 1360 points")
check(route.stops.count == 30, "Official stop sequence must retain 30 stations")
check(route.matches(query: "٣٨١") && route.matches(query: "381") && !route.matches(query: "999"),
      "Arabic/Latin line-number search")
check(!route.allowsLiveNavigation, "Disconnected trace must never enable live driving")
check(route.sections.flatMap(\.maneuvers).count == 53, "Expected retained Valhalla maneuvers")
let outboundTurns = route.sections.flatMap(\.maneuvers)
check(outboundTurns.contains { $0.type == 26 && $0.roundaboutExit == 2 }, "Roundabout exit count is missing")
let laneTurns = outboundTurns.filter { $0.laneGuide != nil }
check(laneTurns.count == 1, "Only the strictly correlated lane approach should be displayed")
let laneTurn = laneTurns[0]
check(laneTurn.laneGuide?.lanes.map(\.active) == [false, false, false, true],
      "Jerusalem approach must preserve the physical left-to-right lane order")
check(laneTurn.displayInstruction.contains("הצבי"), "Lane data is assigned to the wrong maneuver")
check(laneTurn.roadTitle == "הצבי", "Road sign must use only the destination street")
check(outboundTurns.contains { $0.roadTitle == "שדרות כלב בן יפונה" }, "Missing roundabout road name")
let verifiedGuide = laneTurn.laneGuide!
check(verifiedGuide.isVisible(at: laneTurn.meters - 130, turnMeters: laneTurn.meters, speed: 17, kind: .street)
      && !verifiedGuide.isVisible(at: laneTurn.meters - 130, turnMeters: laneTurn.meters, speed: 6, kind: .street)
      && !verifiedGuide.isVisible(at: laneTurn.meters + 2, turnMeters: laneTurn.meters, speed: 17, kind: .street),
      "Show lane guidance earlier at speed and clear it immediately after the turn")
let usable = LaneGuide.Lane(indications: ["straight", "slight right"], active: true, valid: true)
let unsuitable = LaneGuide.Lane(indications: ["left"], active: false, valid: false)
for laneCount in [2, 3, 4, 5, 6, 8] {
    let guide = LaneGuide(beginMeters: 20, lanes: Array(repeating: unsuitable, count: laneCount - 1) + [usable])
    check(guide.isComplete && guide.lanes.count == laneCount, "Preserve each known lane and its directions")
}
let unknown = LaneGuide.Lane(indications: ["none"], active: false, valid: false)
check(!LaneGuide(beginMeters: 0, lanes: [unknown, usable]).isComplete, "Unknown lanes must suppress the entire strip")
check(JunctionKind.exit.approachDistance(at: 24) > JunctionKind.street.approachDistance(at: 24)
      && JunctionKind.roundabout.focus(distance: 0, speed: 12) == 1
      && JunctionKind.roundabout.focus(distance: -14, speed: 12) < 1
      && JunctionKind.roundabout.focus(distance: -30, speed: 12) == 0,
      "Junction focus must start early and fade on departure")

check(route.unverifiedIntervals(length: RoutePath(route.geometry).length).contains(where: { $0.contains(5_100) }),
      "The restricted roundabout approach must remain visibly unverified")
check(route.stops[0].name == "בית רומנו" && route.destination == "ירושלים",
      "Stop names and directions must use the official Hebrew metadata")
check(route.scheduledTimeRemaining(at: 0) == 3960, "Official end-to-end scheduled duration")

var tracker = TripTracker(route: route)
let path = tracker.path
var speech = Guidance()
var cues = Set<String>()
var progress = 0.0
var visited = [Int]()
var clocks = 1.0
var sawAuditGap = false
var exercisedRecovery = false
var sawLaneApproach = false

func sample(at meters: Double, offset: Double = 0, accuracy: Double = 4, course: Double? = nil,
            speed: Double = 17) -> LocationSample {
    clocks += 0.25
    let point = path.position(at: meters)
    return LocationSample(point: Point(lat: point.lat + offset, lon: point.lon),
                          course: course ?? path.bearing(at: meters), speed: speed,
                          accuracy: accuracy, time: clocks)
}

tracker.ingest(sample(at: route.stops[20].meters))
check(tracker.phase == .waitingForStart && tracker.visits == 0, "Starting near a later stop must not advance")

var meters = 0.0
while meters < path.length {
    let previousVisits = tracker.visits
    tracker.ingest(sample(at: meters))
    check(tracker.progress + 0.001 >= progress, "Trip progress moved backward")
    progress = tracker.progress
    if tracker.visits != previousVisits {
        check(tracker.visits == previousVisits + 1, "The tracker skipped a station")
        visited.append(tracker.visits)
        if tracker.visits == 6 { check(tracker.nextStop?.sequence == 7, "Nearby station 12 must not cause a jump") }
    }
    if (5070...5160).contains(progress) {
        sawAuditGap = true
        check(tracker.activeSection == nil && tracker.nextManeuver == nil,
              "There must be no instructions inside the Valhalla discontinuity")
    }
    if let cue = speech.cue(for: tracker, speed: 17) { cues.insert(cue.text) }
    if let turn = tracker.nextManeuver, turn.id == laneTurn.id,
       let guide = turn.laneGuide, tracker.progress >= guide.beginMeters { sawLaneApproach = true }
    if meters > 160 && !exercisedRecovery {
        let before = tracker.progress
        tracker.ingest(sample(at: meters, accuracy: 75))
        check(tracker.phase == .inaccurate && tracker.progress == before, "Inaccurate GPS advanced the trip")
        for _ in 0..<4 { tracker.ingest(sample(at: meters, offset: 0.00115)) }
        check(tracker.phase == .offRoute && tracker.progress == before, "Off-route fixes advanced the trip")
        check(tracker.visits == 1, "Off-route fixes skipped a required stop")
        check(tracker.recoveryTarget.map { $0 < route.stops[1].meters - 40 } == true,
              "Recovery target must precede the next required station")
        check(speech.cue(for: tracker, speed: 17) == nil, "Off-route fix emitted ordinary instructions")
        tracker.ingest(sample(at: meters))
        check(tracker.phase == .offRoute, "A single fix incorrectly restored the route")
        tracker.ingest(sample(at: meters))
        check(tracker.phase == .onRoute && tracker.visits == 1, "Two close on-route fixes did not restore the trip")
        exercisedRecovery = true
    }
    meters += 4.25
}
let previousVisits = tracker.visits
tracker.ingest(sample(at: path.length))
if previousVisits < tracker.visits { visited.append(tracker.visits) }
check(visited == Array(1...30), "Replay did not visit every official stop in order (\(visited))")
check(tracker.phase == .arrived && tracker.remainingMeters == 0, "Replay did not arrive")
check(cues.count > 25, "Hebrew synthesis requests absent")
check(cues.contains { $0.hasPrefix("בעוד ") }, "Advance speech must include an upcoming distance")
check(sawLaneApproach, "The lane strip never became eligible on the official approach")
check(sawAuditGap && exercisedRecovery, "Required trace and deviation assertions did not run")

var shortcutTracker = TripTracker(route: route)
shortcutTracker.ingest(sample(at: 0))
shortcutTracker.ingest(sample(at: 4))
for _ in 0..<3 { shortcutTracker.ingest(sample(at: route.stops[6].meters)) }
check(shortcutTracker.visits == 1 && shortcutTracker.progress < 10, "Large GPS jump skipped stations")

print("PASS: 1,360 points, 30 sequential visits, \(cues.count) distinct speech cues, gap suppression, GPS deviation and re-acquisition.")

let returnRoute = try JSONDecoder().decode(BusRoute.self,
                                          from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
try returnRoute.validate()
check(returnRoute.id != route.id && returnRoute.direction != route.direction, "The return trip must have its own route")
check(returnRoute.geometry.count == 1349 && returnRoute.stops.count == 31, "Official return geometry and stops")
check(!returnRoute.allowsLiveNavigation, "Return trace also contains discontinuities")
var returning = TripTracker(route: returnRoute)
var returnMeters = 0.0
var time = 0.0
while true {
    time += 0.25
    let position = returning.path.position(at: returnMeters)
    returning.ingest(LocationSample(point: position, course: returning.path.bearing(at: returnMeters),
                                    speed: 17, accuracy: 4, time: time))
    if returnMeters >= returning.path.length { break }
    returnMeters = min(returning.path.length, returnMeters + 4.25)
}
check(returning.phase == .arrived && returning.visits == 31, "Return replay missed an official station")
print("PASS: 1,349 points and 31 sequential visits in the official return direction.")

let sceneBytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]))
let scenario = try RecoveryScenario.load(sceneBytes, for: route)
check((1_240...1_280).contains(scenario.plan.path.length), "Recovery path does not match the audited Valhalla response")
check(scenario.plan.maneuvers.count == 9, "Recovery instructions absent")
check(scenario.target < route.stops[1].meters - 45, "Recorded diversion skips the pending stop")

var recoveryTracker = TripTracker(route: route)
var officialMeters = 0.0
while officialMeters <= scenario.trigger {
    recoveryTracker.ingest(sample(at: officialMeters))
    officialMeters += 4.25
}
let pausedProgress = recoveryTracker.progress
for _ in 0..<3 {
    clocks += 0.25
    recoveryTracker.ingest(LocationSample(point: scenario.plan.path.position(at: 0), course: nil,
                                          speed: 0, accuracy: 4, time: clocks))
}
check(recoveryTracker.phase == .offRoute, "The recorded diversion failed to trigger the deviation")
check(recoveryTracker.progress == pausedProgress && recoveryTracker.visits == 1, "Official progress advanced during deviation")
var detourVoice = Guidance()
var detourCues = 0
var detourMeters = 0.0
while detourMeters < scenario.plan.path.length {
    if let turn = scenario.plan.maneuvers.first(where: { $0.meters >= detourMeters - 7 }),
       detourVoice.cue(for: turn, at: detourMeters, speed: 17) != nil { detourCues += 1 }
    detourMeters += 4.25
}
recoveryTracker.ingest(sample(at: scenario.target))
recoveryTracker.ingest(sample(at: scenario.target + 4.25))
check(recoveryTracker.phase == .onRoute && recoveryTracker.visits == 1 && detourCues >= 9,
      "The recorded route did not rejoin ahead of the required station")
print("PASS: replayed a 1.26 km Valhalla bus recovery with \(detourCues) voice requests and no skipped checkpoint.")

let routeURLs = CommandLine.arguments.dropFirst(4).map { URL(fileURLWithPath: $0) }
if !routeURLs.isEmpty {
    var directions: [String: Set<String>] = [:]
    var ids = Set<String>()
    for url in routeURLs {
        let variant = try JSONDecoder().decode(BusRoute.self, from: Data(contentsOf: url))
        try variant.validate()
        check(ids.insert(variant.id).inserted && variant.isGeometryOnly && !variant.allowsLiveNavigation,
              "Imported trip must have a unique ID and remain simulation-only")
        directions[variant.number, default: []].insert(variant.destination)
        var trip = TripTracker(route: variant)
        var position = 0.0
        var elapsed = 0.0
        check(abs(trip.path.length - (variant.lengthMeters ?? 0)) < 0.1, "Imported route length differs")
        while trip.phase != .arrived {
            elapsed += 0.25
            let fix = LocationSample(point: trip.path.position(at: position),
                                     course: trip.path.bearing(at: position), speed: 17, accuracy: 4, time: elapsed)
            trip.ingest(fix)
            check(trip.nextManeuver == nil, "Unaudited maneuvers must stay absent")
            if position == trip.path.length { break }
            position = min(trip.path.length, position + 4.25)
        }
        check(trip.phase == .arrived && trip.visits == variant.stops.count,
              "Replay missed stations on \(variant.id) (visited \(trip.visits) of \(variant.stops.count))")
        var motion = SimulationMotion()
        var replay = TripTracker(route: variant)
        var meters = 0.0
        var count = 0
        var stopped = 0
        var peak = 0.0
        while replay.phase != .arrived && count < 80_000 {
            count += 1
            let tick = motion.advance(from: meters, path: replay.path, stops: variant.stops,
                                      maneuver: replay.nextManeuver)
            check(tick.meters >= meters, "Simulation moved backward")
            if tick.speed == 0 { stopped += 1 }
            peak = max(peak, tick.speed)
            meters = tick.meters
            replay.ingest(LocationSample(point: replay.path.position(at: meters), course: replay.path.bearing(at: meters),
                                         speed: tick.speed, accuracy: 4, time: Double(count) / 4))
        }
        check(replay.phase == .arrived && replay.visits == variant.stops.count
                 && stopped >= variant.stops.count - 1 && peak > 17,
              "Variable-speed replay failed for \(variant.id) (visited \(replay.visits) of \(variant.stops.count))")
        print("PASS official route \(variant.number) \(variant.id) · \(trip.visits) stops")
    }
    check(Set(directions.keys) == ["250", "252", "253", "254", "440"]
          && directions.values.allSatisfy { $0.count == 2 }, "Missing official directions")
}

var passiveTracker = TripTracker(route: route, confirmStopDeparture: true)
let firstStop = route.stops[0]
func observationFix(_ meters: Double, speed: Double, accuracy: Double = 4, time: Double) -> LocationSample {
    LocationSample(point: passiveTracker.path.position(at: meters), course: passiveTracker.path.bearing(at: meters),
                   speed: speed, accuracy: accuracy, time: time)
}
passiveTracker.ingest(observationFix(firstStop.meters, speed: 0, time: 1))
check(passiveTracker.stopArrivalCode == firstStop.code && passiveTracker.visits == 0,
      "Passive recording must observe an arrival without inventing a departure")
passiveTracker.ingest(observationFix(firstStop.meters + 14, speed: 4, accuracy: 75, time: 2))
check(passiveTracker.phase == .inaccurate && passiveTracker.visits == 0, "Inaccurate fix moved past a stop")
passiveTracker.ingest(observationFix(firstStop.meters + 16, speed: 4, time: 3))
check(passiveTracker.visits == 1 && passiveTracker.stopArrivalCode == nil, "Confirmed departure did not advance the stop")
let checkpoint = TripCheckpoint(kind: .observation, tracker: passiveTracker)
var restored = TripTracker(route: route, confirmStopDeparture: true)
restored.restore(checkpoint)
check(restored.progress == passiveTracker.progress && restored.visits == 1 && restored.matched == nil,
      "Resumption must preserve progression and wait for a fresh fix")
print("PASS passive GPS stop arrival/departure, accuracy and safe restoration")
