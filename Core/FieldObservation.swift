import Foundation

struct TripCheckpoint: Codable {
    enum Kind: String, Codable { case simulation, observation }
    let kind: Kind
    let routeID: String
    let shapeID: String
    let stopAnchors: [Double]
    let progress: Double
    let visits: Int
    let arrivalCode: String?
    let logID: UUID?

    init(kind: Kind, tracker: TripTracker, logID: UUID? = nil) {
        self.kind = kind
        routeID = tracker.route.id
        shapeID = tracker.route.shapeID
        stopAnchors = tracker.route.stops.map(\.meters)
        progress = tracker.progress
        visits = tracker.visits
        arrivalCode = tracker.stopArrivalCode
        self.logID = logID
    }

    func matches(_ route: BusRoute) -> Bool {
        route.id == routeID && route.shapeID == shapeID && route.stops.map(\.meters) == stopAnchors
            && progress.isFinite && progress >= 0 && progress <= RoutePath(route.geometry).length
            && (0..<route.stops.count).contains(visits)
    }
}

struct FieldObservation: Encodable {
    let routeID: String
    let shapeID: String
    let time: Double
    let point: Point?
    let speed: Double?
    let accuracy: Double?
    let course: Double?
    let matchedPoint: Point?
    let matchOffset: Double?
    let along: Double
    let nextStopMeters: Double?
    let nextManeuverMeters: Double?
    let nextStopCode: String?
    let visited: Int
    let phase: String
    let event: String

    init(_ tracker: TripTracker, sample: LocationSample?, event: String) {
        routeID = tracker.route.id
        shapeID = tracker.route.shapeID
        time = sample?.time ?? Date().timeIntervalSince1970
        point = sample?.point
        speed = sample?.speed
        accuracy = sample?.accuracy
        course = sample?.course
        matchedPoint = tracker.matched?.point
        matchOffset = tracker.matched?.offset
        along = tracker.progress
        nextStopMeters = tracker.matched.flatMap { match in
            tracker.nextStop.map { max(0, $0.meters - match.meters) }
        }
        nextManeuverMeters = tracker.matched.flatMap { match in
            tracker.nextManeuver.map { max(0, $0.meters - match.meters) }
        }
        nextStopCode = tracker.nextStop?.code
        visited = tracker.visits
        phase = String(describing: tracker.phase)
        self.event = event
    }
}
