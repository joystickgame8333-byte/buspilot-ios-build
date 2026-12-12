import CoreLocation
import MapLibre
import UIKit

@MainActor
enum WZDFRoadLayers {
    private static let profiles: [String: [String: Double]] = {
        guard let url = Bundle.main.url(forResource: "BusPilotWZDFStrokes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let profiles = try? JSONDecoder().decode([String: [String: Double]].self, from: data)
        else { return [:] }
        return profiles
    }()

    static func add(_ roads: WZDFRoadMap, to style: MLNStyle, night: Bool) -> WZDFNumberLabels {
        // Hide matched detail only during the zoom bands covered by the overview.
        let hasOverview = style.source(withIdentifier: "wzdf-overview") != nil
        let coverage = hasOverview ? overviewCoverage[night ? "night" : "day"] ?? [:] : [:]
        if let ground = style.layer(withIdentifier: "ground") as? MLNBackgroundStyleLayer {
            ground.backgroundColor = NSExpression(forConstantValue: palette("map_background", night: night,
                day: 0xfafafa, dark: 0x555a60))
        }
        addAreas(roads.areas, to: style, night: night, floor: 0)
        var features: [MLNPolylineFeature] = []
        features.reserveCapacity(roads.roads.count)
        var levelKinds: [Int: Set<Int>] = [:]
        for road in roads.roads {
            guard road.vertices.count >= 2 else { continue }
            var coordinates = road.vertices.map(\.coordinate)
            let feature = MLNPolylineFeature(coordinates: &coordinates, count: UInt(coordinates.count))
            let elevation = road.topology?.level ?? 0
            let raw = road.tunnel == true ? min(-1, elevation) : elevation
            let level = (-12...12).contains(raw) ? raw : 0
            levelKinds[level, default: []].insert(Int(road.kind))
            feature.attributes = ["kind": Int(road.kind), "level": level,
                                  "overviewFloor": overlapFloor(road, level: level, coverage: coverage)]
            features.append(feature)
        }
        let source = MLNShapeSource(identifier: "wzdf-roads", shape: MLNShapeCollectionFeature(shapes: features), options: [.simplificationTolerance: 0])
        style.addSource(source)

        // Class mapping follows the existing overview experiment. It is provisional,
        // not evidence of lane-level semantics. Width curves remain calibrated estimates.
        let classes: [RoadPaint] = [
            .init(id: "other", kinds: [9, 15, 16], paletteKey: "private", day: 0xd8dcd0, dark: 0x343f46,
                  widths: [14: 1.0, 17: 2.2, 20: 5], minimum: 13),
            .init(id: "minor", kinds: [7], paletteKey: "street", day: 0xd5d9d0, dark: 0x343b41,
                  widths: [12: 1.0, 15: 3, 18: 7, 20: 12], minimum: 11),
            .init(id: "collector", kinds: [5, 6], paletteKey: "secondary", day: 0xc4d4ca, dark: 0x30373c,
                  widths: [9: 1, 13: 2.3, 16: 5.5, 20: 16], minimum: 9),
            .init(id: "ramp", kinds: [4], paletteKey: "ramps", day: 0xc5cab6, dark: 0x262e36,
                  widths: [10: 1, 15: 3, 18: 6, 20: 12], minimum: 10),
            .init(id: "highway", kinds: [3], paletteKey: "highways", day: 0xbcbfb2, dark: 0x33363d,
                  widths: [8: 1, 13: 2.3, 16: 5.5, 20: 16], minimum: 6),
            .init(id: "primary", kinds: [2], paletteKey: "primary", day: 0xa7b7a9, dark: 0x272d34,
                  widths: [8: 1, 12: 2.4, 16: 6, 20: 18], minimum: 5),
            .init(id: "freeway", kinds: [1], paletteKey: "freeways", day: 0x99a28a, dark: 0x2b2e33,
                  widths: [8: 1.3, 12: 2.8, 16: 7, 20: 21], minimum: 4)
        ]
        // Compose each elevation independently: every casing first, every fill second.
        // This avoids cross-class casing seams on same-level intersections while keeping
        // bridge decks above surface roads. Roundabouts retain their real road class and
        // geometry; do not paint a second roundabout layer over the same segments.
        for level in levelKinds.keys.sorted() {
            for casing in [true, false] {
                for roadClass in classes where !(levelKinds[level] ?? []).isDisjoint(with: roadClass.kinds) {
                    let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                        NSPredicate(format: "kind IN %@", Array(roadClass.kinds)), NSPredicate(format: "level == %d", level)])
                    let color = palette(roadClass.paletteKey, night: night, day: roadClass.day, dark: roadClass.dark)
                    let fill = level < 0 ? color.withAlphaComponent(0.68) : color
                    let stroke = casing ? shade(color, factor: night ? 0.63 : 0.79) : fill
                    let widths = roadClass.widths.mapValues { width in
                        let widened = width + min(2.4, max(0, width - 1) * 0.33)
                        return casing ? widened + min(2.2, 0.9 + width * 0.15) : widened
                    }
                    let group = roadClass.overviewGroup
                    let coarse = coverage["2-\(level)-\(group)"]?.minimum
                    let regional = coverage["1-\(level)-\(group)"]?.minimum
                    addRoad("\(level)-\(roadClass.id)-\(casing ? "casing" : "fill")", to: style, source: source,
                            predicate: predicate, color: stroke, widths: widths,
                            minimum: roadClass.minimum, coarse: coarse, regional: regional)
                }
            }
        }
        return addLabels(roads.roads, to: style, night: night, floor: 0)
    }

    private struct RoadPaint {
        let id: String
        let kinds: Set<Int>
        let paletteKey: String
        let day: UInt32
        let dark: UInt32
        let widths: [Double: Double]
        let minimum: Float

        var overviewGroup: String {
            switch id {
            case "minor": "Streets"
            case "collector": "Secondary"
            case "ramp": "Ramps"
            case "highway": "Highways"
            case "primary": "Primary"
            case "freeway": "Freeways"
            default: ""
            }
        }
    }

    private static func palette(_ key: String, night: Bool, day: UInt32, dark: UInt32) -> UIColor {
        let original = profiles[night ? "night" : "day"]?["palette.\(key)"]
        let fallback = night ? dark : day
        let rgb = original.flatMap { value in
            value.isFinite && value >= 0 && value <= 0xffffff ? UInt32(value) : nil
        } ?? fallback
        return tint(day: rgb, night: rgb, dark: night)
    }

    // Host color.* Lua functions are not known; this casing shade is an approximation.
    private static func shade(_ color: UIColor, factor: CGFloat) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &alpha) else { return color }
        return UIColor(red: r * factor, green: g * factor, blue: b * factor, alpha: alpha)
    }

    private static func addAreas(_ areas: [WZDFArea], to style: MLNStyle, night: Bool, floor: Float) {
        guard !areas.isEmpty else { return }
        let features = areas.map { area in
            var points = area.vertices.map(\.coordinate)
            let shape = MLNPolygonFeature(coordinates: &points, count: UInt(points.count))
            shape.attributes = ["kind": area.kind.rawValue]
            return shape
        }
        let source = MLNShapeSource(identifier: "wzdf-areas", shape: MLNShapeCollectionFeature(shapes: features), options: nil)
        style.addSource(source)
        let groups: [(WZDFArea.Kind, UInt32, UInt32, Float)] = [
            (.land, 0xf3f2ef, 0x50565b, 9), (.vegetation, 0xb4eda0, 0x537e6d, 10),
            (.water, 0x9cd8eb, 0x536c7c, 10), (.building, 0xe8e8e6, 0x464b52, 14)
        ]
        for (kind, day, dark, zoom) in groups {
            let layer = MLNFillStyleLayer(identifier: "wzdf-area-\(kind.rawValue)", source: source)
            layer.predicate = NSPredicate(format: "kind == %d", kind.rawValue)
            layer.minimumZoomLevel = max(floor, zoom)
            layer.fillColor = NSExpression(forConstantValue: tint(day: day, night: dark, dark: night))
            if kind == .building {
                layer.fillOutlineColor = NSExpression(forConstantValue: tint(day: 0xbfb6aa, night: 0x556875, dark: night))
            }
            if let firstOverview = style.layers.first(where: { $0.identifier.hasPrefix("overview-") }) {
                style.insertLayer(layer, below: firstOverview)
            } else {
                addBaseLayer(layer, to: style)
            }
        }
    }

    private static func addRoad(_ id: String, to style: MLNStyle, source: MLNShapeSource,
                                predicate: NSPredicate, color: UIColor,
                                widths: [Double: Double], minimum: Float, coarse: Float?, regional: Float?) {
        let bands: [(Float, Float, NSPredicate?)]
        if let coarse, let regional {
            bands = [(0, coarse, nil), (coarse, 10, NSPredicate(format: "overviewFloor < 2")),
                     (10, regional, nil), (regional, 13, NSPredicate(format: "overviewFloor IN {0, 2}")),
                     (13, 24, nil)]
        } else if let coarse {
            bands = [(0, coarse, nil), (coarse, 10, NSPredicate(format: "overviewFloor < 2")), (10, 24, nil)]
        } else if let regional {
            bands = [(0, regional, nil), (regional, 13, NSPredicate(format: "overviewFloor IN {0, 2}")), (13, 24, nil)]
        } else {
            bands = [(0, 24, nil)]
        }
        for (index, band) in bands.enumerated() where max(band.0, minimum) < band.1 {
            let layer = MLNLineStyleLayer(identifier: "wzdf-\(id)-\(index)", source: source)
            if let mask = band.2 {
                layer.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate, mask])
            } else {
                layer.predicate = predicate
            }
            layer.minimumZoomLevel = max(band.0, minimum)
            layer.maximumZoomLevel = band.1
            layer.lineJoin = NSExpression(forConstantValue: "round")
            layer.lineCap = NSExpression(forConstantValue: "round")
            layer.lineColor = NSExpression(forConstantValue: color)
            layer.lineWidth = NSExpression(forMLNInterpolating: .zoomLevelVariable, curveType: .linear,
                                           parameters: nil, stops: NSExpression(forConstantValue: widths))
            addBaseLayer(layer, to: style)
        }
    }

    private static func addBaseLayer(_ layer: MLNStyleLayer, to style: MLNStyle) {
        if let route = style.layer(withIdentifier: "pilot-casing") {
            style.insertLayer(layer, below: route)
        } else {
            style.addLayer(layer)
        }
    }

    private struct OverviewBand: Decodable {
        let minimum: Float
        let cells: Set<String>
    }

    private static let overviewCoverage: [String: [String: OverviewBand]] = {
        guard let url = Bundle.main.url(forResource: "BusPilotOverviewCoverage", withExtension: "json"),
              let data = try? Data(contentsOf: url)
        else { return [:] }
        return (try? JSONDecoder().decode([String: [String: OverviewBand]].self, from: data)) ?? [:]
    }()

    private static func overlapFloor(_ road: WZDFRoad, level: Int, coverage: [String: OverviewBand]) -> Int {
        guard !coverage.isEmpty else { return 0 }
        // Only major classes drawn for an entire overview band suppress matching detail.
        let groups: [UInt8: String] = [1: "Freeways", 2: "Primary", 3: "Highways",
                                       4: "Ramps", 5: "Secondary", 6: "Secondary", 7: "Streets"]
        guard let group = groups[road.kind] else { return 0 }
        var flags = 0
        for (scale, size, flag) in [(1, 40_000, 1), (2, 160_000, 2)] {
            let key = "\(scale)-\(level)-\(group)"
            guard let cells = coverage[key]?.cells else { continue }
            let covered = road.vertices.allSatisfy { point in
                let x = (Int(point.lonMicro) + 180_000_000) / size
                let y = (Int(point.latMicro) + 90_000_000) / size
                return cells.contains("\(x),\(y)")
            }
            if covered { flags += flag }
        }
        return flags
    }

    private static func addLabels(_ roads: [WZDFRoad], to style: MLNStyle, night: Bool, floor: Float) -> WZDFNumberLabels {
        var numbers: [WZDFNumberLabels.Entry] = []
        var streetPins: [MLNPointFeature] = []
        var registered: [String: String] = [:]
        var placements: [String: [CachePoint]] = [:]
        let candidates = roads.compactMap { road -> LabelCandidate? in
            guard let name = road.name, let (point, length) = labelAnchor(road.vertices),
                  length >= (road.number == nil ? 240 : 170) else { return nil }
            return LabelCandidate(number: road.number, name: name, point: point, length: length)
        }.sorted { $0.priority < $1.priority }
        for candidate in candidates {
            let number = candidate.number
            let name = candidate.name
            let point = candidate.point
            let label = number ?? name
            let key = (number == nil ? "street:" : "number:") + label
                .replacingOccurrences(of: "׳", with: "'").replacingOccurrences(of: "״", with: "\"")
            let spacing = number == nil ? 3_150.0 : 3_800.0
            guard !(placements[key] ?? []).contains(where: {
                hypot(Double($0.latMicro - point.latMicro), Double($0.lonMicro - point.lonMicro) * 0.85) < spacing
            }) else { continue }
            placements[key, default: []].append(point)
            let imageName: String
            if let known = registered[key] {
                imageName = known
            } else {
                guard registered.count < 640 else { continue }
                imageName = "wzdf-icon-\(registered.count)"
                registered[key] = imageName
                style.setImage(labelImage(label, number: number != nil, night: night), forName: imageName)
            }
            let feature = MLNPointFeature()
            feature.coordinate = point.coordinate
            feature.attributes = ["icon": imageName]
            if let number { numbers.append(.init(number: number, feature: feature)) }
            else { streetPins.append(feature) }
        }
        var numberSource: MLNShapeSource?
        for (id, pins, zoom) in [("numbers", [MLNPointFeature](), Float(10.5)), ("streets", streetPins, Float(13.5))] {
            let source = MLNShapeSource(identifier: "wzdf-label-source-\(id)",
                                        shape: MLNShapeCollectionFeature(shapes: pins), options: nil)
            style.addSource(source)
            let layer = MLNSymbolStyleLayer(identifier: "wzdf-label-\(id)", source: source)
            layer.minimumZoomLevel = zoom
            layer.iconImageName = NSExpression(forKeyPath: "icon")
            layer.iconAllowsOverlap = NSExpression(forConstantValue: false)
            style.addLayer(layer)
            if id == "numbers" { numberSource = source }
        }
        return WZDFNumberLabels(source: numberSource, entries: numbers)
    }

    private struct LabelCandidate {
        let number: String?
        let name: String
        let point: CachePoint
        let priority: (Int, Int, Int)

        init(number: String?, name: String, point: CachePoint, length: Int) {
            self.number = number
            self.name = name
            self.point = point
            let hebrew = name.unicodeScalars.contains { (0x0590...0x05ff).contains($0.value) }
            priority = (number == nil ? 1 : 0, hebrew ? 0 : 1, -length)
        }
    }

    private static func labelAnchor(_ points: [CachePoint]) -> (CachePoint, Int)? {
        let legs = zip(points, points.dropFirst()).map {
            hypot(Double($0.1.latMicro - $0.0.latMicro), Double($0.1.lonMicro - $0.0.lonMicro) * 0.85)
        }
        let length = legs.reduce(0, +)
        var distance = length / 2
        for (i, leg) in legs.enumerated() {
            if distance <= leg && leg > 0 {
                let a = points[i], b = points[i + 1], fraction = distance / leg
                return (CachePoint(latMicro: a.latMicro + Int32(Double(b.latMicro - a.latMicro) * fraction),
                                   lonMicro: a.lonMicro + Int32(Double(b.lonMicro - a.lonMicro) * fraction)), Int(length))
            }
            distance -= leg
        }
        return nil
    }

    private static func tint(day: UInt32, night: UInt32, dark: Bool) -> UIColor {
        let rgb = dark ? night : day
        return UIColor(red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    private static func labelImage(_ title: String, number: Bool, night: Bool) -> UIImage {
        let text = String(title.prefix(25))
        let font = number ? UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
            : UIFont.systemFont(ofSize: 11, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.baseWritingDirection = text.unicodeScalars.contains { (0x0590...0x08ff).contains($0.value) }
            ? .rightToLeft : .natural
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: night || number ? UIColor.white : UIColor(white: 0.16, alpha: 1),
            .paragraphStyle: paragraph
        ]
        let value = NSAttributedString(string: text, attributes: attributes)
        let size = value.size()
        let bounds = CGRect(x: 0, y: 0, width: ceil(size.width) + 10, height: ceil(size.height) + 4)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
            let fill = number ? UIColor(red: 0.13, green: 0.33, blue: 0.40, alpha: 1)
                : (night ? UIColor(white: 0.12, alpha: 0.94) : UIColor(white: 1, alpha: 0.94))
            if number {
                fill.setFill()
                UIBezierPath(roundedRect: bounds, cornerRadius: 4).fill()
            } else {
                var halo = attributes
                halo[.strokeColor] = fill
                halo[.strokeWidth] = 28
                NSAttributedString(string: text, attributes: halo).draw(at: CGPoint(x: 5, y: 2))
            }
            value.draw(at: CGPoint(x: 5, y: 2))
        }
    }
}

@MainActor
final class WZDFNumberLabels {
    struct Entry { let number: String; let feature: MLNPointFeature }
    private let source: MLNShapeSource?
    private let entries: [Entry]
    private var visible = [Int]()
    private var lastUpdate = -Double.infinity

    init(source: MLNShapeSource?, entries: [Entry]) {
        self.source = source
        self.entries = entries
    }

    func update(on map: MLNMapView, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastUpdate >= 0.3 else { return }
        lastUpdate = now
        let inset = map.bounds.insetBy(dx: 14, dy: 48)
        let center = CGPoint(x: inset.midX, y: inset.midY)
        var selections: [String: (Int, CGFloat)] = [:]
        if map.zoomLevel >= 10.5, !inset.isEmpty {
            for (index, entry) in entries.enumerated() {
                let point = map.convert(entry.feature.coordinate, toPointTo: map)
                guard inset.contains(point) else { continue }
                let distance = hypot(point.x - center.x, point.y - center.y)
                if selections[entry.number]?.1 ?? .infinity > distance {
                    selections[entry.number] = (index, distance)
                }
            }
        }
        let indices = selections.values.map(\.0).sorted()
        guard indices != visible else { return }
        visible = indices
        source?.shape = indices.isEmpty ? nil : MLNShapeCollectionFeature(shapes: indices.map { entries[$0].feature })
    }
}

private extension CachePoint {
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }
}
