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

    private static func widths(_ values: [Double: Double], group: String, night: Bool,
                               reference: Double) -> [Double: Double] {
        let profile = profiles[night ? "night" : "day"]
        guard let original = profile?[group], let maximum = profile?["Freeways"], maximum > 0 else { return values }
        let scale = min(1.35, max(0.7, original / maximum / reference))
        return values.mapValues { $0 * scale }
    }

    static func add(_ roads: WZDFRoadMap, to style: MLNStyle, night: Bool) -> WZDFNumberLabels {
        addAreas(roads.areas, to: style, night: night)
        var features: [MLNPolylineFeature] = []
        features.reserveCapacity(roads.roads.count)
        for road in roads.roads {
            var coordinates = road.vertices.map(\.coordinate)
            let feature = MLNPolylineFeature(coordinates: &coordinates, count: UInt(coordinates.count))
            let level = road.topology?.level ?? 0
            feature.attributes = ["kind": Int(road.kind), "roundabout": road.roundabout,
                                  "level": (-12...12).contains(level) ? level : 0]
            features.append(feature)
        }
        let source = MLNShapeSource(identifier: "wzdf-roads", shape: MLNShapeCollectionFeature(shapes: features), options: nil)
        style.addSource(source)

        let minor = tint(day: 0xffffff, night: 0x455764, dark: night)
        let collector = tint(day: 0xe5e8e8, night: 0x607784, dark: night)
        let primary = tint(day: 0xc9b281, night: 0xbaa378, dark: night)
        let casing = tint(day: 0x9ba7ac, night: 0x1c2a33, dark: night)
        addRoad("service", to: style, source: source, predicate: NSPredicate(format: "kind >= 9 AND level <= 0"),
                color: tint(day: 0xf2f0e9, night: 0x3a4c58, dark: night),
                casing: casing, widths: [14: 0.6, 17: 1.8, 20: 4.0], minimum: 13)
        addRoad("minor", to: style, source: source, predicate: NSPredicate(format: "kind == 7 AND level <= 0"), color: minor,
                casing: casing, widths: widths([12: 0.7, 15: 2.2, 18: 4.8, 20: 8], group: "Streets",
                                               night: night, reference: 0.31), minimum: 11)
        addRoad("collector", to: style, source: source,
                predicate: NSPredicate(format: "kind >= 5 AND kind < 7 AND level <= 0"), color: collector,
                casing: casing, widths: widths([9: 0.8, 13: 1.8, 16: 4.5, 20: 9.5], group: "Secondary",
                                               night: night, reference: 0.72), minimum: 9)
        addRoad("primary", to: style, source: source, predicate: NSPredicate(format: "kind >= 3 AND kind < 5 AND level <= 0"),
                color: primary, casing: casing,
                widths: widths([8: 1, 12: 2, 15: 3.6, 20: 10], group: "Highways",
                               night: night, reference: 0.48), minimum: 6)
        addRoad("highway", to: style, source: source, predicate: NSPredicate(format: "kind < 3 AND level <= 0"), color: primary,
                casing: tint(day: 0xb29868, night: 0x40392c, dark: night),
                widths: [8: 1.0, 12: 2.2, 15: 4.2, 18: 7.8, 20: 12.5], minimum: 4)
        addRoad("roundabout", to: style, source: source,
                predicate: NSPredicate(format: "roundabout == YES AND level <= 0"), color: collector,
                casing: casing, widths: [13: 1.7, 16: 5.0, 20: 10.0], minimum: 13)
        for level in Set(roads.roads.compactMap { $0.topology?.level }).filter({ (1...12).contains($0) }).sorted() {
            addRoad("deck-\(level)", to: style, source: source,
                    predicate: NSPredicate(format: "level == %d", level), color: collector,
                    casing: tint(day: 0xa0aaa6, night: 0x172029, dark: night),
                    widths: [11: 1.0, 14: 2.5, 18: 6, 20: 9], minimum: 10)
        }
        return addLabels(roads.roads, to: style, night: night)
    }

    private static func addAreas(_ areas: [WZDFArea], to style: MLNStyle, night: Bool) {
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
            (.land, 0xeaeadb, 0x2a382f, 9), (.vegetation, 0xd0e3b7, 0x294936, 10),
            (.water, 0xb7dce5, 0x285574, 10), (.building, 0xdfd9cf, 0x384750, 14)
        ]
        for (kind, day, dark, zoom) in groups {
            let layer = MLNFillStyleLayer(identifier: "wzdf-area-\(kind.rawValue)", source: source)
            layer.predicate = NSPredicate(format: "kind == %d", kind.rawValue)
            layer.minimumZoomLevel = zoom
            layer.fillColor = NSExpression(forConstantValue: tint(day: day, night: dark, dark: night))
            if kind == .building {
                layer.fillOutlineColor = NSExpression(forConstantValue: tint(day: 0xbfb6aa, night: 0x556875, dark: night))
            }
            style.addLayer(layer)
        }
    }

    private static func addRoad(_ id: String, to style: MLNStyle, source: MLNShapeSource,
                                predicate: NSPredicate, color: UIColor, casing: UIColor,
                                widths: [Double: Double], minimum: Float) {
        for (suffix, tint, stroke) in [("casing", casing, widths.mapValues { $0 + 1.2 }), ("fill", color, widths)] {
            let layer = MLNLineStyleLayer(identifier: "wzdf-\(id)-\(suffix)", source: source)
            layer.predicate = predicate
            layer.minimumZoomLevel = minimum
            layer.lineColor = NSExpression(forConstantValue: tint)
            layer.lineWidth = NSExpression(forMLNInterpolating: .zoomLevelVariable, curveType: .linear,
                                           parameters: nil, stops: NSExpression(forConstantValue: stroke))
            style.addLayer(layer)
        }
    }

    private static func addLabels(_ roads: [WZDFRoad], to style: MLNStyle, night: Bool) -> WZDFNumberLabels {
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
            let spacing = number == nil ? 2_600.0 : 2_200.0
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
            fill.setFill()
            UIBezierPath(roundedRect: bounds, cornerRadius: number ? 4 : 3).fill()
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
