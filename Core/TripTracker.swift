import Foundation

struct LocationSample: Equatable, Sendable {
    let point: Point
    let course: Double?
    let speed: Double
    let accuracy: Double
    let time: Double
}

enum TripPhase: Equatable {
    case waitingForStart, onRoute, inaccurate, offRoute, missedStop, arrived
}

struct TripTracker {
    let route: BusRoute
    let path: RoutePath
    private(set) var phase = TripPhase.waitingForStart
    private(set) var progress = 0.0
    private(set) var visits = 0
    private(set) var matched: RouteProjection?
    private var latestTime: Double?
    private var misses = 0
    private var recoveringMatches = 0
    private var sawStop = false
    private var lastGoodTime: Double?
    private var candidate: (meters: Double, time: Double)?
    private var searching = false
    private let confirmStopDeparture: Bool
    private(set) var stopArrivalCode: String?
    private var lastAccepted: RouteProjection?
    private var missedCheckpoint = false

    init(route: BusRoute, roadPath: RoutePath? = nil, confirmStopDeparture: Bool = false) {
        self.route = route
        self.confirmStopDeparture = confirmStopDeparture
        path = roadPath ?? RoutePath(route.geometry)
    }

    mutating func restore(_ checkpoint: TripCheckpoint) {
        guard checkpoint.matches(route) else { return }
        progress = checkpoint.progress
        visits = checkpoint.visits
        if confirmStopDeparture, checkpoint.kind == .observation,
           let stop = nextStop, checkpoint.arrivalCode == stop.code,
           abs(stop.meters - progress) <= 27 {
            sawStop = true
            stopArrivalCode = stop.code
        }
        lastAccepted = RouteProjection(point: path.position(at: progress), meters: progress,
                                       offset: 0, bearing: path.bearing(at: progress))
    }

    var nextStop: Stop? { route.stops.dropFirst(visits).first }
    var segmentLaneCount: Int? {
        guard phase == .onRoute, let match = matched, match.offset <= 8,
              abs(match.meters - progress) <= 5 else { return nil }
        return route.laneInventory?.bands.first {
            $0.start <= match.meters && match.meters <= $0.end
        }?.count
    }

    var remainingMeters: Double { max(0, path.length - progress) }
    var activeSection: InstructionSection? { route.sections.first { $0.start <= progress && progress <= $0.end } }
    var nextManeuver: Maneuver? {
        guard let matched, matched.meters >= progress - 20 else { return nil }
        return activeSection?.maneuvers.first { $0.meters >= progress - 0.05 }
    }

    mutating func ingest(_ sample: LocationSample) {
        guard phase != .arrived, sample.time.isFinite, sample.time > (latestTime ?? -.infinity) else { return }
        let elapsed = min(sample.time - (latestTime ?? sample.time), 8)
        latestTime = sample.time
        guard sample.point.valid, (0...45).contains(sample.accuracy),
              sample.speed.isFinite, sample.course?.isFinite != false else {
            matched = nil
            candidate = nil
            searching = confirmStopDeparture
            phase = .inaccurate
            return
        }
        let direction = sample.speed >= 2.5 ? sample.course : nil
        let speed = max(0, sample.speed)
        let lastAlong = lastAccepted?.meters ?? 0
        let expected = lastAlong + speed * elapsed
        let forward = min(185, max(36, speed * elapsed * 1.43 + min(sample.accuracy, 25) + 19))
        let backtrack = phase == .offRoute || phase == .missedStop || phase == .inaccurate ? 125.0 : 45.0
        let lower = lastAccepted == nil ? 0 : max(0, lastAlong - backtrack)
        let upper = lastAccepted == nil ? 48 : progress + forward
        // Only passive observation can recover across an outage. Never skip a required stop.
        if confirmStopDeparture, let time = lastGoodTime, sample.time - time >= 8 { searching = true }
        if searching, let time = lastGoodTime, let stop = nextStop,
           sample.accuracy <= 12, speed >= 2.5, !missedCheckpoint {
            let radius = min(650, max(80, (sample.time - time) * max(12, speed * 1.6)))
            let limit = min(progress + radius, stop.meters + 8)
            if let hit = path.project(sample.point, from: progress, to: limit, course: direction),
               hit.meters > progress + forward, hit.offset <= 10,
               direction.map({ angularDifference($0, hit.bearing) <= 32 }) ?? true {
                let rivals = [path.project(sample.point, from: lower, to: hit.meters - 30),
                              path.project(sample.point, from: hit.meters + 30, to: limit)]
                let previous = candidate
                candidate = nil
                matched = nil
                phase = .inaccurate
                guard !rivals.contains(where: { ($0?.offset ?? .infinity) <= hit.offset + 7 }) else { return }
                candidate = (hit.meters, sample.time)
                guard let previous, (0.2...4).contains(sample.time - previous.time),
                      hit.meters > previous.meters,
                      abs(hit.meters - previous.meters - speed * (sample.time - previous.time)) < 12 else { return }
                progress = hit.meters
                lastAccepted = hit
                matched = hit
                lastGoodTime = sample.time
                candidate = nil
                searching = false
                misses = 0
                recoveringMatches = 0
                phase = .onRoute
                return
            }
        }
        candidate = nil
        let threshold = min(34, max(17, sample.accuracy * 1.25))
        guard let projection = path.project(sample.point, from: lower, to: upper,
                                            course: direction, expected: lastAccepted == nil ? 0 : expected),
              projection.offset <= threshold else {
            matched = nil
            recoveringMatches = 0
            misses += 1
            if lastAccepted == nil { phase = .waitingForStart }
            else if missedCheckpoint { phase = .missedStop }
            else if misses >= 3 { phase = .offRoute }
            return
        }
        if let stop = nextStop, projection.meters > stop.meters + 42, !sawStop {
            missedCheckpoint = true
            phase = .missedStop
            matched = nil
            recoveringMatches = 0
            return
        }
        if phase == .offRoute || missedCheckpoint {
            recoveringMatches += 1
            guard recoveringMatches >= 2 else { return }
        }
        misses = 0
        recoveringMatches = 0
        missedCheckpoint = false
        lastGoodTime = sample.time
        searching = false
        lastAccepted = projection
        matched = projection
        phase = .onRoute
        progress = max(progress, projection.meters)
        visitIfObserved(projection, sample: sample)
        if visits == route.stops.count, progress >= path.length - 15 {
            progress = path.length
            phase = .arrived
        }
    }

    mutating func loseLocation() {
        guard phase != .arrived else { return }
        matched = nil
        recoveringMatches = 0
        searching = confirmStopDeparture
        candidate = nil
        phase = .inaccurate
    }

    private mutating func visitIfObserved(_ projection: RouteProjection, sample: LocationSample) {
        guard let stop = nextStop else { return }
        let along = projection.meters - stop.meters
        let reference = path.position(at: stop.meters)
        if abs(along) <= 27 && sample.point.distance(to: reference) <= 36
            && sample.point.distance(to: stop.point) <= max(55, reference.distance(to: stop.point) + 24) {
            if !confirmStopDeparture || (0...2).contains(sample.speed) {
                sawStop = true
                stopArrivalCode = stop.code
            }
        }
        if confirmStopDeparture {
            let terminal = stop.sequence == route.stops.count
            let departed = along >= 14 && sample.speed >= 2.5
            if sawStop && (terminal || departed) {
                visits += 1
                sawStop = false
                stopArrivalCode = nil
            }
            return
        }
        let terminal = stop.sequence == route.stops.count && projection.meters >= path.length - 12
        let movingStart = stop.sequence == 1 && sample.speed > 2 && along >= -7
        if sawStop && (along >= 0.5 || movingStart || terminal) {
            visits += 1
            sawStop = false
            stopArrivalCode = nil
        }
    }

    var recoveryTarget: Double? {
        guard (phase == .offRoute || phase == .missedStop), let stop = nextStop, visits > 0 else { return nil }
        let candidate = min(progress + 40, stop.meters - 45)
        guard candidate >= max(route.stops[visits - 1].meters + 12, progress - 110),
              route.sections.contains(where: { candidate > $0.start + 10 && candidate < $0.end - 10 })
        else { return nil }
        return candidate
    }
}

struct SpeechCue: Equatable {
    let text: String
    let language: String
    var recordingParts: [String]? = nil
}

struct Guidance {
    private var announced = Set<String>()

    mutating func cue(for tracker: TripTracker, speed: Double) -> SpeechCue? {
        guard tracker.phase == .onRoute, tracker.matched != nil,
              let turn = tracker.nextManeuver else { return nil }
        return cue(for: turn, at: tracker.progress, speed: speed)
    }

    mutating func cue(for turn: Maneuver, at meters: Double, speed: Double) -> SpeechCue? {
        let distance = turn.meters - meters
        let advance = min(max(speed * 11, 90), 285)
        let commit = min(max(speed * 2.2, 22), 65)
        if distance <= commit {
            guard announced.insert("turn-" + turn.id).inserted else { return nil }
            return SpeechCue(text: turn.spokenInstruction, language: "he-IL")
        }
        if distance <= advance, turn.type >= 8, turn.type != 27,
           announced.insert("alert-" + turn.id).inserted {
            let estimate = Int((distance / 10).rounded()) * 10
            let distanceText = "בעוד \(estimate) מטרים"
            return SpeechCue(text: "\(distanceText). \(turn.advanceInstruction)", language: "he-IL",
                             recordingParts: [distanceText, turn.advanceInstruction])
        }
        return nil
    }
}

struct SimulationMotion {
    private var stopIndex = 0
    private var dwell = 0
    private var speed = 0.0

    mutating func skipStops(before meters: Double, in stops: [Stop]) {
        stopIndex = stops.firstIndex { $0.meters >= meters } ?? stops.count
    }

    mutating func advance(from meters: Double, path: RoutePath, stops: [Stop], maneuver: Maneuver?)
        -> (meters: Double, speed: Double) {
        if dwell > 0 {
            dwell -= 1
            return (meters, 0)
        }
        let ahead = min(path.length, meters + 45)
        let bend = angularDifference(path.bearing(at: meters), path.bearing(at: ahead))
        // Simulation profile only, never a posted speed limit.
        let spacing = stops.indices.contains(stopIndex) && stopIndex > 0
            ? stops[stopIndex].meters - stops[stopIndex - 1].meters : 0
        let urban = spacing < 1500 || (stopIndex < 3 && spacing < 2500)
        var target = min(urban ? 13.5 : 23.0, max(7.5, 23 - bend * 0.48))
        if let maneuver, maneuver.type != 8, (0...105).contains(maneuver.meters - meters) {
            let approach = max(0, maneuver.meters - meters)
            let cornerSpeed = maneuver.junctionKind == .exit ? 13.0 : 6.5
            target = min(target, sqrt(cornerSpeed * cornerSpeed + 2.2 * approach))
        }
        let stop = stops.indices.contains(stopIndex) ? stops[stopIndex] : nil
        if let stop {
            let distance = max(0, stop.meters - meters)
            if distance < 0.7 {
                dwell = 11
                stopIndex += 1
                speed = 0
                return (stop.meters, 0)
            }
            target = min(target, sqrt(2.6 * distance))
        }
        speed += max(-1.2, min(0.55, target - speed))
        let stopLimit = stop?.meters ?? path.length
        return (min(path.length, stopLimit, meters + speed * 0.25), speed)
    }
}
