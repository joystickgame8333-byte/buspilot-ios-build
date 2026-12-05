import Foundation

struct DriveCamera {
    static let markerFraction = 0.70
    let heading: Double
    let altitude: Double
    let pitch: Double

    init(course: Double, path: RoutePath?, progress: Double, speed: Double, remaining: Double?,
         pitched: Bool, elapsed: Double, previous: Self?) {
        let speed = min(36, max(0, speed))
        let approach = remaining.map { min(1, max(0, (150 - $0) / 135)) } ?? 0
        let upcoming = path.map { $0.bearing(at: min($0.length, progress + 18 + speed * 1.7)) } ?? course
        let bend = Self.delta(upcoming, from: course)
        let target = course + min(75, max(-75, bend)) * (0.18 + approach * 0.46)
        let dt = min(0.6, max(0.06, elapsed))
        let alpha = 1 - exp(-dt / 0.42)
        let change = previous.map { Self.delta(target, from: $0.heading) * alpha } ?? 0
        heading = ((previous.map { $0.heading + min(115 * dt, max(-115 * dt, change)) } ?? course) + 360)
            .truncatingRemainder(dividingBy: 360)
        let targetAltitude = 305 + speed * 13 - approach * 105
        altitude = previous.map { $0.altitude + (targetAltitude - $0.altitude) * alpha } ?? targetAltitude
        let targetPitch = 49 + speed * 0.20 - approach * 8
        let initialPitch = previous?.pitch ?? targetPitch
        pitch = pitched ? (initialPitch > 0 ? initialPitch + (targetPitch - initialPitch) * alpha : targetPitch) : 0
    }

    private static func delta(_ a: Double, from b: Double) -> Double {
        ((a - b + 540).truncatingRemainder(dividingBy: 360)) - 180
    }
}
