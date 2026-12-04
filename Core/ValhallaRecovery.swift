import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct RecoveryPlan {
    let path: RoutePath
    let maneuvers: [Maneuver]
}

struct RecoveryScenario {
    let trigger: Double
    let target: Double
    let plan: RecoveryPlan

    static func load(_ data: Data, for route: BusRoute) throws -> Self {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["routeID"] as? String == route.id,
              let trigger = object["triggerMeters"] as? Double, let target = object["targetMeters"] as? Double,
              let origin = object["origin"] as? [String: Double], let lat = origin["lat"], let lon = origin["lon"],
              let engine = object["engineResponse"],
              let preceding = route.stops.last(where: { $0.meters <= trigger }),
              let required = route.stops.first(where: { $0.meters > trigger }),
              trigger > preceding.meters + 20, target > trigger, target < required.meters - 45,
              route.sections.contains(where: { $0.start < trigger && $0.end > target })
        else { throw RecoveryError.unverified }
        let path = RoutePath(route.geometry)
        let plan = try ValhallaRecovery.parse(JSONSerialization.data(withJSONObject: engine),
                                              origin: Point(lat: lat, lon: lon),
                                              target: path.position(at: target), bearing: path.bearing(at: target))
        return Self(trigger: trigger, target: target, plan: plan)
    }
}

struct ValhallaRecovery {
    let endpoint: URL
    let height: Double
    let width: Double
    let length: Double
    let weight: Double

    // Deployment settings are absent until the operator provisions its own gateway and bus dimensions.
    static var configured: Self? {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let raw = info["BusPilotValhallaURL"] as? String, let url = URL(string: raw),
              url.scheme == "https", let host = url.host, !host.isEmpty,
              !host.hasSuffix("openstreetmap.de"), url.user == nil, url.password == nil
        else { return nil }
        let values = ["Height", "Width", "Length", "Weight"].compactMap { key -> Double? in
            guard let value = info["BusPilot" + key] as? String else { return nil }
            return Double(value)
        }
        guard values.count == 4, (2...5).contains(values[0]), (1.8...3.5).contains(values[1]),
              (4...30).contains(values[2]), (2...45).contains(values[3]) else { return nil }
        return Self(endpoint: url, height: values[0], width: values[1], length: values[2], weight: values[3])
    }

    func plan(from sample: LocationSample, target: Point, bearing: Double) async throws -> RecoveryPlan {
        var origin: [String: Any] = ["lat": sample.point.lat, "lon": sample.point.lon, "radius": 30,
                                     "search_cutoff": 40]
        if let course = sample.course, sample.speed >= 3 {
            origin["heading"] = course
            origin["heading_tolerance"] = 35
        }
        let destination: [String: Any] = ["lat": target.lat, "lon": target.lon, "heading": bearing,
                                          "heading_tolerance": 25, "radius": 15, "search_cutoff": 22]
        let body: [String: Any] = ["costing": "bus", "date_time": ["type": 0],
                                   "units": "kilometers", "language": "he-IL",
                                   "locations": [origin, destination],
                                   "recostings": [["name": "vehicle_clearance", "costing": "truck",
                                                   "height": height, "width": width, "length": length,
                                                   "weight": weight]]]
        var request = URLRequest(url: endpoint.appendingPathComponent("route"), timeoutInterval: 6)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host == endpoint.host, data.count < 512_000
        else { throw RecoveryError.unverified }
        return try Self.parse(data, origin: sample.point, target: target, bearing: bearing)
    }

    static func parse(_ data: Data, origin: Point, target: Point, bearing: Double) throws -> RecoveryPlan {
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.trip.status == 0, response.trip.legs.count == 1, let leg = response.trip.legs.first,
              let clearance = response.trip.summary.clearance, clearance.isFinite, clearance > 0,
              !response.trip.summary.hasFerry
        else { throw RecoveryError.unverified }
        let points = try decodePolyline(leg.shape)
        let path = RoutePath(points)
        guard let first = points.first, let last = points.last, (25...2_500).contains(path.length),
              first.distance(to: origin) <= 27, last.distance(to: target) <= 15,
              angularDifference(path.bearing(at: path.length - 5), bearing) <= 32
        else { throw RecoveryError.unverified }
        let maneuvers = try leg.maneuvers.enumerated().compactMap { index, item -> Maneuver? in
            guard item.travelType == "bus", path.distances.indices.contains(item.begin),
                  !item.instruction.isEmpty else { throw RecoveryError.unverified }
            guard item.type != 4 && item.type != 5 && item.type != 6 else { return nil }
            return Maneuver(id: "recovery-\(index)", meters: path.distances[item.begin], type: item.type,
                            instruction: item.instruction, alertSpeech: item.alertSpeech,
                            turnSpeech: item.turnSpeech ?? item.instruction, roundaboutExit: item.roundaboutExit)
        }
        guard !maneuvers.isEmpty else { throw RecoveryError.unverified }
        return RecoveryPlan(path: path, maneuvers: maneuvers)
    }

    private struct Response: Decodable {
        let trip: Trip
    }

    private struct Trip: Decodable {
        let status: Int
        let summary: Summary
        let legs: [Leg]
    }

    private struct Summary: Decodable {
        let clearance: Double?
        let hasFerry: Bool

        enum CodingKeys: String, CodingKey {
            case clearance = "time_vehicle_clearance"
            case hasFerry = "has_ferry"
        }
    }

    private struct Leg: Decodable {
        let shape: String
        let maneuvers: [Turn]
    }

    private struct Turn: Decodable {
        let type: Int
        let begin: Int
        let travelType: String
        let instruction: String
        let alertSpeech: String?
        let turnSpeech: String?
        let roundaboutExit: Int?

        enum CodingKeys: String, CodingKey {
            case type, instruction
            case begin = "begin_shape_index"
            case travelType = "travel_type"
            case alertSpeech = "verbal_transition_alert_instruction"
            case turnSpeech = "verbal_pre_transition_instruction"
            case roundaboutExit = "roundabout_exit_count"
        }
    }
}

enum RecoveryError: Error { case unverified }

private func decodePolyline(_ encoded: String) throws -> [Point] {
    var source = encoded.utf8.makeIterator()
    var output = [Point]()
    var latitude = 0
    var longitude = 0
    func delta(first: UInt8) throws -> Int {
        var value = 0
        var byte = first
        var shift = 0
        while true {
            guard (63...126).contains(byte), shift <= 30 else { throw RecoveryError.unverified }
            let bits = Int(byte - 63)
            value |= (bits & 31) << shift
            if bits < 32 { break }
            shift += 5
            guard let next = source.next() else { throw RecoveryError.unverified }
            byte = next
        }
        return value & 1 == 0 ? value >> 1 : ~(value >> 1)
    }
    while let next = source.next() {
        latitude += try delta(first: next)
        guard let next = source.next() else { throw RecoveryError.unverified }
        longitude += try delta(first: next)
        let point = Point(lat: Double(latitude) / 1e6, lon: Double(longitude) / 1e6)
        guard point.valid else { throw RecoveryError.unverified }
        output.append(point)
    }
    guard output.count >= 2 else { throw RecoveryError.unverified }
    return output
}
