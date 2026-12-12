import Foundation

struct Stop: Codable, Identifiable, Sendable {
    let sequence: Int
    let code: String
    let stopID: String
    let arabic: String
    let hebrew: String
    let point: Point
    let meters: Double
    let seconds: Double

    var id: Int { sequence }
    var name: String { hebrew }
}

struct Maneuver: Codable, Identifiable, Sendable {
    let id: String
    var meters: Double
    let type: Int
    let instruction: String
    let alertSpeech: String?
    let turnSpeech: String
    var roundaboutExit: Int? = nil
    var laneGuide: LaneGuide? = nil
    var streetName: String? = nil
    var roadGeometry: [Point]? = nil
    var circleGeometry: [Point]? = nil

    var displayInstruction: String { hebrewOnly(instruction) }
    var compactInstruction: String {
        if type == 26 { return "היכנס לכיכר" }
        let text = displayInstruction
        if let stop = text.firstIndex(of: ".") { return String(text[..<stop]) }
        return text
    }
    var roadTitle: String? {
        guard junctionKind != nil else { return nil }
        let destination = displayInstruction.components(separatedBy: " אל ").dropFirst().first?
            .components(separatedBy: ". ").first
        guard let value = streetName ?? destination else { return nil }
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !name.isEmpty, name.unicodeScalars.allSatisfy({
            !CharacterSet.letters.contains($0) || (0x0590...0x05FF).contains($0.value)
        }) else { return nil }
        return name.allSatisfy(\.isNumber) ? "כביש " + name : name
    }

    var junctionKind: JunctionKind? {
        switch type {
        case 8 where id.hasPrefix("wzdf-"): .street
        case 9...16, 22...24, 37, 38: .street
        case 17...21, 25: .exit
        case 26, 27: .roundabout
        default: nil
        }
    }
    var advanceInstruction: String { hebrewOnly(alertSpeech ?? instruction) }
    var spokenInstruction: String { hebrewOnly(turnSpeech) }

    private func hebrewOnly(_ text: String) -> String {
        let containsForeignLetters = text.unicodeScalars.contains {
            CharacterSet.letters.contains($0) && !(0x0590...0x05FF).contains($0.value)
        }
        guard containsForeignLetters else { return text }
        if let roundaboutExit { return "בכיכר, צא ביציאה מספר \(roundaboutExit)" }
        switch type {
        case 9, 10, 11, 18, 20, 23, 37: return "פנה ימינה"
        case 14, 15, 16, 19, 21, 24, 38: return "פנה שמאלה"
        case 12, 13: return "בצע פניית פרסה"
        case 26: return "היכנס לכיכר"
        case 27: return "צא מהכיכר"
        default: return "המשך במסלול הקו"
        }
    }
}

struct LaneGuide: Codable, Equatable, Sendable {
    struct Lane: Codable, Equatable, Sendable {
        let indications: [String]
        let active: Bool
        let valid: Bool
    }

    let beginMeters: Double
    let lanes: [Lane]

    static let supportedIndications: Set<String> = [
        "left", "right", "slight left", "slight right", "sharp left", "sharp right", "straight", "uturn"
    ]

    var isComplete: Bool {
        lanes.count >= 2 && lanes.contains(where: { $0.active && $0.valid })
            && lanes.allSatisfy { lane in
                !lane.indications.isEmpty && lane.indications.allSatisfy(Self.supportedIndications.contains)
                    && (!lane.active || lane.valid)
            }
    }

    func isVisible(at progress: Double, turnMeters: Double, speed: Double, kind: JunctionKind) -> Bool {
        isComplete && progress >= beginMeters && progress <= turnMeters
            && turnMeters - progress <= kind.approachDistance(at: speed)
    }
}

struct InstructionSection: Codable, Sendable {
    let start: Double
    let end: Double
    var maneuvers: [Maneuver]
}

struct RouteAudit: Codable, Sendable {
    let engine: String
    let costing: String
    let checkedAt: String
    let verdict: String
    let worstOffset: Double
    let reason: String
    var fieldApproved: Bool? = nil
}

// Count-only road data. Never synthesize LaneGuide arrows from a lane count.
struct LaneInventory: Codable, Sendable {
    struct Band: Codable, Sendable {
        let start: Double
        let end: Double
        let count: Int
    }
    let shapeID: String
    let bands: [Band]

    func matches(_ route: BusRoute) -> Bool {
        guard shapeID == route.shapeID else { return false }
        let length = RoutePath(route.geometry).length
        return bands.allSatisfy { $0.start >= 0 && $0.end <= length && $0.end - $0.start >= 35
            && (2...12).contains($0.count) }
            && zip(bands, bands.dropFirst()).allSatisfy { $0.end < $1.start }
    }
}

struct BusRoute: Codable, Identifiable, Sendable {
    let id: String
    let number: String
    let agency: String
    let direction: String
    let directionTitle: String?
    let tripID: String
    let shapeID: String
    let feedDate: String
    let source: URL
    let geometry: [Point]
    let stops: [Stop]
    let audit: RouteAudit
    var sections: [InstructionSection]

    var laneInventory: LaneInventory? = nil
    var catalogGroup: String? = nil
    var variant: Int? = nil
    var variantCount: Int? = nil
    var lengthMeters: Double? = nil

    var isGeometryOnly: Bool { audit.verdict == "geometry-only" }

    var destination: String { directionTitle ?? stops.last?.name ?? "" }

    var allowsLiveNavigation: Bool {
        guard audit.fieldApproved == true, audit.verdict == "continuous", audit.costing == "bus", audit.worstOffset <= 25,
              sections.count == 1, let section = sections.first else { return false }
        return !section.maneuvers.isEmpty && section.start <= 8
            && section.end >= RoutePath(geometry).length - 8
    }

    func validate() throws {
        guard geometry.count > 1, geometry.allSatisfy(\.valid), stops.count >= 2 else {
            throw RouteError.invalidPackage
        }
        let path = RoutePath(geometry)
        guard path.length > 0,
              stops.map(\.sequence) == Array(1...stops.count),
              stops.allSatisfy({ $0.point.valid && !$0.code.isEmpty && $0.meters >= 0
                  && $0.meters <= path.length + 1 && $0.seconds >= 0 }),
              zip(stops, stops.dropFirst()).allSatisfy({ $0.0.meters < $0.1.meters && $0.0.seconds <= $0.1.seconds }),
              zip(sections, sections.dropFirst()).allSatisfy({ $0.0.end <= $0.1.start })
        else { throw RouteError.invalidPackage }
        for section in sections {
            guard section.start >= 0, section.start < section.end, section.end <= path.length + 1,
                  !section.maneuvers.isEmpty,
                  zip(section.maneuvers, section.maneuvers.dropFirst()).allSatisfy({ $0.0.meters <= $0.1.meters }),
                  section.maneuvers.allSatisfy({ $0.meters >= section.start && $0.meters <= section.end
                      && !$0.instruction.isEmpty && !$0.turnSpeech.isEmpty
                      && ($0.roundaboutExit.map { $0 >= 1 && $0 <= 12 } ?? true)
                      && ($0.laneGuide.map { $0.beginMeters >= section.start && $0.lanes.contains(where: \.active) } ?? true) })
            else { throw RouteError.invalidPackage }
        }
    }

    func unverifiedIntervals(length: Double) -> [ClosedRange<Double>] {
        var ends = 0.0
        var missing = [ClosedRange<Double>]()
        for section in sections {
            if section.start - ends > 0.01 { missing.append(ends...section.start) }
            ends = section.end
        }
        if length - ends > 0.01 { missing.append(ends...length) }
        return missing
    }

    func scheduledTimeRemaining(at progress: Double) -> Double {
        guard let end = stops.last else { return 0 }
        for (a, b) in zip(stops, stops.dropFirst()) where progress <= b.meters {
            let fraction = min(max((progress - a.meters) / (b.meters - a.meters), 0), 1)
            return max(0, end.seconds - (a.seconds + (b.seconds - a.seconds) * fraction))
        }
        return 0
    }

    func matches(query: String) -> Bool {
        let digits = query.trimmingCharacters(in: .whitespacesAndNewlines).map {
            $0.wholeNumberValue.map(String.init) ?? String($0)
        }.joined()
        return digits.isEmpty || number.contains(digits)
    }
}

enum RouteError: Error { case invalidPackage }
