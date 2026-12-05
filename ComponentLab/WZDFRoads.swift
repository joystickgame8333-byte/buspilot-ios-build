import Foundation

struct WZDFRoad: Codable, Sendable {
    let vertices: [CachePoint]
    let kind: UInt8
    let name: String?
    let roundabout: Bool
    var topology: WZDFRoadTopology? = nil
    var tunnel: Bool? = nil

    var number: String? {
        guard kind <= 5, let token = name?.split(separator: " ").first,
              (1...4).contains(token.count), token.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return String(token)
    }
}

struct WZDFRoadTopology: Codable, Equatable, Sendable {
    struct Key: Codable, Hashable, Sendable {
        let tile: Int
        let line: Int
    }

    let key: Key
    let fromIndex: Int
    let toIndex: Int
    let forward: Bool
    let backward: Bool
    let level: Int
    let laneCode: UInt8?
}

struct WZDFRoadMap: Codable, Sendable {
    let roads: [WZDFRoad]
    let tileCount: Int
    let areas: [WZDFArea]

    init(roads: [WZDFRoad], tileCount: Int, areas: [WZDFArea] = []) {
        self.roads = roads
        self.tileCount = tileCount
        self.areas = areas
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        roads = try values.decode([WZDFRoad].self, forKey: .roads)
        tileCount = try values.decode(Int.self, forKey: .tileCount)
        areas = try values.decodeIfPresent([WZDFArea].self, forKey: .areas) ?? []
    }

    static func read(_ database: URL, corridor: WZDFBounds,
                     allowEmpty: Bool = false, progress: ((Int, Int) -> Void)? = nil) throws -> Self {
        var roads: [WZDFRoad] = []
        var areas: [WZDFArea] = []
        var tileCount = 0
        _ = try CacheDatabase.scan(database, select: { id in
            guard let tile = WZDFTile(id: id) else { return false }
            return corridor.intersects(tile)
        }, progress: progress) { id, envelope in
            guard let tile = WZDFTile(id: id), let points = envelope.detailedPoints(for: tile) else { return }
            let lines = envelope.roadLines(tile: tile, pointTable: points) ?? []
            let polygons = envelope.areas(tile: tile, pointTable: points)
            guard roads.count + lines.count <= 120_000, areas.count + polygons.count <= 25_000 else {
                throw LabInputError.excessiveSize
            }
            areas.append(contentsOf: polygons)
            if !lines.isEmpty {
                roads.append(contentsOf: lines)
                tileCount += 1
            }
        }
        guard allowEmpty || !roads.isEmpty else { throw LabInputError.noRoads }
        return Self(roads: roads, tileCount: tileCount, areas: areas)
    }
}

struct WZDFArea: Codable, Equatable, Sendable {
    enum Kind: Int, Codable, Sendable { case land, vegetation, water, building }
    let vertices: [CachePoint]
    let kind: Kind
}

struct WZDFBounds: Sendable {
    let west: Int, south: Int, east: Int, north: Int

    func intersects(_ tile: WZDFTile) -> Bool {
        tile.west <= east && tile.west + WZDFTile.side >= west
            && tile.south <= north && tile.south + WZDFTile.side >= south
    }
}

struct WZDFTile {
    static let side = 10_000
    let id: Int
    let west: Int
    let south: Int

    // Detailed tiles are one hundredth of a degree, indexed by column then row.
    init?(id: Int) {
        let rows = 18_000
        guard (0..<(rows * 36_000)).contains(id) else { return nil }
        self.id = id
        west = (id / rows - 18_000) * Self.side
        south = (id % rows - 9_000) * Self.side
    }

    func coordinate(x: Int, y: Int) -> CachePoint? {
        guard (0...Self.side).contains(x), (0...Self.side).contains(y) else { return nil }
        return CachePoint(latMicro: Int32(south + y), lonMicro: Int32(west + x))
    }
}

private extension CacheEnvelope {
    func detailedPoints(for tile: WZDFTile) -> Range<Int>? {
        // Section layouts cross-checked against michei69/waze-stuff (MIT) and the actual cache.
        guard sectionCount == 46, let square = section(26), square.count == 12,
              Int(u32(square.lowerBound)) == tile.id, u32(square.lowerBound + 4) == 0,
              let pointTable = section(13), hasCompletePointRecords(pointTable) else { return nil }
        return pointTable
    }

    func roadLines(tile: WZDFTile, pointTable: Range<Int>) -> [WZDFRoad]? {
        guard let shapes = section(8), let lineTable = section(9), lineTable.count.isMultiple(of: 8),
              let rings = section(12), rings.count.isMultiple(of: 2),
              let kinds = section(30), kinds.count >= lineTable.count / 8,
              let streets = section(16), let ranges = section(24) else { return nil }

        let roundaboutIDs = Set(stride(from: rings.lowerBound, to: rings.upperBound, by: 2).map { u16($0) })
        let pools = [0, 1, 3, 4].map { section($0) }
        let names: [String?] = (0..<(streets.count / 10)).map { index in
            let record = streets.lowerBound + index * 10
            let name = pools.enumerated().compactMap { i, pool in string(in: pool, at: u16(record + i * 2)) }
                .joined(separator: " ")
            return name.isEmpty ? nil : name
        }
        let accepted: Set<UInt8> = [1, 2, 3, 4, 5, 6, 7, 9, 15, 16]
        let directions = section(15)
        let levels = section(32)
        let lanes = section(43)
        let attributes = section(36)
        return (0..<(lineTable.count / 8)).compactMap { index in
            let kind = bytes[kinds.lowerBound + index]
            let record = lineTable.lowerBound + index * 8
            guard accepted.contains(kind),
                  let vertices = vertices(at: record, tile: tile, points: pointTable, shapes: shapes) else { return nil }
            let street = u16(record + 6)
            let streetIndex: Int
            if street & 0x8000 != 0 {
                streetIndex = street & 0x7fff
            } else if street < ranges.count / 6 {
                streetIndex = u16(ranges.lowerBound + street * 6) & 0x3fff
            } else {
                streetIndex = street
            }
            return WZDFRoad(vertices: vertices, kind: kind,
                            name: street != 0xffff && names.indices.contains(streetIndex) ? names[streetIndex] : nil,
                            roundabout: roundaboutIDs.contains(index),
                            topology: topology(tile: tile, index: index, record: record,
                                               directions: directions, levels: levels, lanes: lanes),
                            tunnel: attributes.flatMap { $0.count / 4 > index ? bytes[$0.lowerBound + index * 4] & 1 != 0 : nil })
        }
    }

    func topology(tile: WZDFTile, index: Int, record: Int, directions: Range<Int>?,
                  levels: Range<Int>?, lanes: Range<Int>?) -> WZDFRoadTopology? {
        guard let directions, directions.count / 4 > index, let levels, levels.count > index else { return nil }
        let flags = directions.lowerBound + index * 4
        return WZDFRoadTopology(key: .init(tile: tile.id, line: index),
                                fromIndex: u16(record) & 0x7fff, toIndex: u16(record + 2) & 0x7fff,
                                forward: bytes[flags] & 1 != 0, backward: bytes[flags + 1] & 1 != 0,
                                level: Int(Int8(bitPattern: bytes[levels.lowerBound + index])),
                                laneCode: lanes.flatMap { $0.count > index ? bytes[$0.lowerBound + index] : nil })
    }

    func areas(tile: WZDFTile, pointTable: Range<Int>) -> [WZDFArea] {
        guard let heads = section(18), let references = section(19) else { return [] }
        let names = section(7)
        return (0..<(heads.count / 16)).compactMap { index in
            let entry = heads.lowerBound + index * 16
            let start = u16(entry)
            let count = u16(entry + 2)
            guard (3...2048).contains(count), start + count <= references.count / 2,
                  let kind = areaKind(bytes[entry + 6], name: string(in: names, at: u16(entry + 4)))
            else { return nil }
            var vertices: [CachePoint] = []
            for offset in start..<(start + count) {
                let vertex = u16(references.lowerBound + offset * 2) & 0x7fff
                guard vertex < pointTable.count / 4 else { return nil }
                let point = pointTable.lowerBound + vertex * 4
                guard let coordinate = tile.coordinate(x: u16(point), y: u16(point + 2)) else { return nil }
                if vertices.last != coordinate { vertices.append(coordinate) }
            }
            guard let first = vertices.first, vertices.count >= 3 else { return nil }
            if vertices.last != first { vertices.append(first) }
            let area = zip(vertices, vertices.dropFirst()).reduce(Int64(0)) { area, edge in
                area + Int64(edge.0.lonMicro - first.lonMicro) * Int64(edge.1.latMicro - first.latMicro)
                    - Int64(edge.1.lonMicro - first.lonMicro) * Int64(edge.0.latMicro - first.latMicro)
            }
            guard area != 0 else { return nil }
            if area < 0 { vertices.reverse() }
            return WZDFArea(vertices: vertices, kind: kind)
        }
    }

    func areaKind(_ kind: UInt8, name: String?) -> WZDFArea.Kind? {
        switch kind {
        case 10, 11, 13, 14, 20: return .water
        case 15, 30: return .building
        case 21, 22: return .vegetation
        case 12:
            let words = name?.lowercased().split { !$0.isLetter } ?? []
            let vegetation: Set<Substring> = ["פארק", "יער", "חורשה", "park", "forest", "حديقة", "منتزه", "متنزه", "غابة"]
            return words.contains(where: vegetation.contains) ? .vegetation : .land
        default: return nil
        }
    }

    func hasCompletePointRecords(_ range: Range<Int>) -> Bool {
        if range.count.isMultiple(of: 4) { return true }
        // Some aligned point tables in the cache expose a two-byte 0xfffe trailer.
        return range.count % 4 == 2 && u16(range.upperBound - 2) == 0xfffe
    }

    func vertices(at record: Int, tile: WZDFTile, points: Range<Int>, shapes: Range<Int>) -> [CachePoint]? {
        let first = u16(record) & 0x7fff
        let last = u16(record + 2) & 0x7fff
        let shape = Int(Int16(bitPattern: UInt16(u16(record + 4))))
        guard first < points.count / 4, last < points.count / 4 else { return nil }
        let start = points.lowerBound + first * 4
        let end = points.lowerBound + last * 4
        var x = u16(start), y = u16(start + 2)
        guard let from = tile.coordinate(x: x, y: y),
              let to = tile.coordinate(x: u16(end), y: u16(end + 2)) else { return nil }
        var track = [from]
        if shape >= 0 {
            let marker = shapes.lowerBound + shape * 4
            guard shape < shapes.count / 4, u16(marker) == 0 else { return nil }
            let count = u16(marker + 2)
            guard count > 0, shape + count < shapes.count / 4 else { return nil }
            for index in 1...count {
                let offset = marker + index * 4
                x += Int(Int16(bitPattern: UInt16(u16(offset))))
                y += Int(Int16(bitPattern: UInt16(u16(offset + 2))))
                guard let point = tile.coordinate(x: x, y: y) else { return nil }
                if track.last != point { track.append(point) }
            }
        } else if shape != -1 {
            return nil
        }
        if track.last != to { track.append(to) }
        return track.count > 1 ? track : nil
    }

    func string(in pool: Range<Int>?, at index: Int) -> String? {
        guard let pool, index > 0, index < pool.count else { return nil }
        let start = pool.lowerBound + index
        guard bytes[start - 1] == 0,
              let end = bytes[start..<min(pool.upperBound, start + 256)].firstIndex(of: 0), end > start,
              let text = String(bytes: bytes[start..<end], encoding: .utf8),
              text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return text
    }

    func u16(_ index: Int) -> Int {
        Int(bytes[index]) | (Int(bytes[index + 1]) << 8)
    }

    func u32(_ index: Int) -> UInt32 {
        UInt32(u16(index)) | (UInt32(u16(index + 2)) << 16)
    }
}
