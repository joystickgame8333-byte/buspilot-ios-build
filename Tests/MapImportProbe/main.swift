import Foundation

func require(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fatalError(message) }
}

struct RouteBoundsInput: Decodable {
    struct Coordinate: Decodable { let lat: Double; let lon: Double }
    let geometry: [Coordinate]
}

func equal(_ a: WZDFRoadMap, _ b: WZDFRoadMap) -> Bool {
    a.tileCount == b.tileCount && a.areas == b.areas && a.roads.count == b.roads.count && zip(a.roads, b.roads).allSatisfy {
        $0.vertices == $1.vertices && $0.name == $1.name && $0.kind == $1.kind
            && $0.roundabout == $1.roundabout && $0.topology == $1.topology
    }
}

let args = CommandLine.arguments
guard args.count == 7 else { fatalError("Usage: MapImportProbe DB ZIP ROUTE RETURN EXPECTED_ROADS EXPECTED_TILES") }
guard let expectedRoads = Int(args[5]), let expectedTiles = Int(args[6]), expectedRoads >= 0, expectedTiles >= 0
else { fatalError("Enter a positive expected count or zero to report an unknown count") }
let urls = args[1...4].map { URL(fileURLWithPath: $0) }
let points = try urls[2...3].flatMap { try JSONDecoder().decode(RouteBoundsInput.self, from: Data(contentsOf: $0)).geometry }
let x = points.map { Int($0.lon * 1_000_000) }, y = points.map { Int($0.lat * 1_000_000) }
let bounds = WZDFBounds(west: x.min()! - 18_000, south: y.min()! - 18_000,
                        east: x.max()! + 18_000, north: y.max()! + 18_000)
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: root) }
let empty = try WZDFMapImport.load(from: root)
require(empty == nil, "A new folder must have no saved map")

var imported: [WZDFRoadMap] = []
for (index, url) in urls.prefix(2).enumerated() {
    let store = root.appendingPathComponent("map-\(index)")
    var updates: [WZDFImportProgress] = []
    let roads = try WZDFMapImport.run(url, corridor: bounds, saveTo: store) { updates.append($0) }
    require(!roads.roads.isEmpty && roads.tileCount > 0, "No road geometry was imported")
    require(expectedRoads == 0 || roads.roads.count == expectedRoads,
            "Expected \(expectedRoads) roads and imported \(roads.roads.count)")
    require(expectedTiles == 0 || roads.tileCount == expectedTiles,
            "Expected \(expectedTiles) tiles and imported \(roads.tileCount)")
    let reopened = try WZDFMapImport.load(from: store)
    require(reopened.map { equal($0, roads) } == true, "Map geometry and names did not survive persistence")
    let fractions = updates.compactMap(\.fraction)
    require(fractions.last == 1 && zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 },
            "Progress must increase to completion")
    require(updates.contains { $0.stage == .unpacking } == (index == 1), "ZIP extraction progress")
    guard let scan = updates.last(where: { $0.stage == .decoding }) else { fatalError("Missing tile progress") }
    require(scan.tiles == scan.totalTiles && (scan.tiles ?? 0) > 0, "Tile progress did not reach the total")
    let areas = Dictionary(grouping: roads.areas, by: \.kind).mapValues(\.count)
    print("PASS \(index == 0 ? "DB" : "ZIP"): \(roads.roads.count) roads, \(roads.tileCount) map tiles, \(scan.tiles!) rows, "
          + "areas land=\(areas[.land, default: 0]) green=\(areas[.vegetation, default: 0]) water=\(areas[.water, default: 0]) building=\(areas[.building, default: 0]), save and reopen")
    imported.append(roads)
}
require(equal(imported[0], imported[1]), "DB and ZIP must produce identical geometry and attributes")

let corrupt = root.appendingPathComponent("invalid.db")
try Data("not a database".utf8).write(to: corrupt)
let existing = root.appendingPathComponent("map-0")
do {
    _ = try WZDFMapImport.run(corrupt, corridor: bounds, saveTo: existing)
    fatalError("Corrupt database was accepted")
} catch let failure as WZDFImportFailure {
    require(failure.stage == .decoding && failure.error is WZDFImportInputError, "Expected a detailed SQLite header failure")
}
let preserved = try WZDFMapImport.load(from: existing)
require(preserved.map { equal($0, imported[0]) } == true, "A failed replacement lost the saved map")
print("PASS identical DB/ZIP output, failed replacement leaves the saved map usable")
try verifyFixedTrackerControls()
if expectedRoads > 30_000 {
    let cities = [("Jerusalem", 35_235_000, 31_778_000, true),
                  ("Beer Sheva", 34_791_000, 31_252_000, true),
                  ("Rahat", 34_754_000, 31_393_000, true),
                  ("Ramallah", 35_204_000, 31_903_000, true),
                  ("Haifa", 34_989_000, 32_795_000, false),
                  ("Eilat", 34_951_000, 29_557_000, false)]
    for (city, x, y, expectedRoad) in cities {
        let bounds = WZDFBounds(west: x - 20_000, south: y - 20_000, east: x + 20_000, north: y + 20_000)
        let viewport = try WZDFRoadMap.read(urls[0], corridor: bounds, allowEmpty: true)
        require((!viewport.roads.isEmpty) == expectedRoad, "Unexpected detailed coverage at " + city)
        print("WZDF viewport \(city) tiles=\(viewport.tileCount) roads=\(viewport.roads.count)")
    }
    try verifyFixedLocalReplay(imported[0], routeURL: urls[2])
    for url in urls[2...3] {
        let trip = try JSONDecoder().decode(BusRoute.self, from: Data(contentsOf: url))
        let path = OfficialRoadMatch.build(trip, map: imported[0])
        guard let fork = OfficialRoadMatch.road50Exit(route: trip, map: imported[0], path: path),
              let start = fork.ramp.first else { fatalError("Missing real Road 50 fork for " + trip.id) }
        require(fork.path.position(at: fork.meters).distance(to: start) < 1, "Road 50 marker must coincide with the ramp")
        print("PASS Road 50 " + trip.id + " fork at " + String(fork.meters))
    }
} else if urls[0].lastPathComponent == "ComponentTestFixed.db" {
    var replay = try FixedRouteReplay(course: .roundabout, map: imported[0])
    for _ in 0..<5 { replay.tick(pitched: true) }
    require(replay.tracker.phase == .tracking && replay.tracker.next?.maneuver.kind == .enterRoundabout,
            "The UI fixture must acquire the roundabout approach and compute its next cue")
    print("PASS fixed-route simulator fixture and first maneuver")
}
