import Foundation

enum JunctionKind {
    case street, exit, roundabout

    func approachDistance(at speed: Double) -> Double {
        let velocity = min(36, max(0, speed))
        switch self {
        case .street: return 65 + velocity * 5
        case .exit: return 120 + velocity * 7
        case .roundabout: return 105 + velocity * 6
        }
    }

    func focus(distance: Double, speed: Double) -> Double {
        let span = approachDistance(at: speed) + 40 + min(36, max(0, speed)) * 1.5
        let x = distance >= 0 ? min(1, max(0, (span - distance) / (span - 12)))
            : max(0, 1 + distance / 30)
        return x * x * (3 - 2 * x)
    }
}

struct JunctionCue {
    let meters: Double
    let kind: JunctionKind

    static func strongest<S: Sequence>(_ cues: S, progress: Double, speed: Double) -> Self?
    where S.Element == Self {
        let local = cues.filter { abs($0.meters - progress) <= 400 }
        return local.max {
            $0.kind.focus(distance: $0.meters - progress, speed: speed)
                < $1.kind.focus(distance: $1.meters - progress, speed: speed)
        }.flatMap {
            $0.kind.focus(distance: $0.meters - progress, speed: speed) > 0 ? $0 : nil
        }
    }
}

struct DriveCamera {
    static let markerFraction = 0.70
    let heading: Double
    let altitude: Double
    let pitch: Double

    init(course: Double, path: RoutePath?, progress: Double, speed: Double, remaining: Double?,
         pitched: Bool, elapsed: Double, previous: Self?, junction: JunctionKind = .street) {
        let speed = min(36, max(0, speed))
        let approach = remaining.map { junction.focus(distance: $0, speed: speed) } ?? 0
        let lookahead = 22 + speed * 1.65 - approach * 5
        let upcoming = path.map { road -> Double in
            let start = road.position(at: progress)
            let end = road.position(at: min(road.length, progress + lookahead))
            return start.distance(to: end) > 4 ? start.bearing(to: end) : course
        } ?? course
        let bend = Self.delta(upcoming, from: course)
        let target = course + min(64, max(-64, bend)) * (0.32 + approach * 0.38)
        let dt = min(0.6, max(0.06, elapsed))
        let alpha = 1 - exp(-dt / 0.42)
        let change = previous.map { Self.delta(target, from: $0.heading) * alpha } ?? 0
        heading = ((previous.map { $0.heading + min(72 * dt, max(-72 * dt, change)) } ?? course) + 360)
            .truncatingRemainder(dividingBy: 360)
        let targetAltitude = 272 + speed * 12 - approach * (84 + speed * 2)
        altitude = previous.map { $0.altitude + (targetAltitude - $0.altitude) * alpha } ?? targetAltitude
        let targetPitch = 50 + speed * 0.19 - approach * 10
        let initialPitch = previous?.pitch ?? targetPitch
        pitch = pitched ? (initialPitch > 0 ? initialPitch + (targetPitch - initialPitch) * alpha : targetPitch) : 0
    }

    private static func delta(_ a: Double, from b: Double) -> Double {
        ((a - b + 540).truncatingRemainder(dividingBy: 360)) - 180
    }
}
