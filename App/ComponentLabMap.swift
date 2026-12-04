import CoreLocation
import MapLibre
import SwiftUI

struct ComponentLabMap: UIViewRepresentable {
    let points: [CachePoint]
    let reference: [Point]
    let focusRoute: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MLNMapView {
        let style = Bundle.main.url(forResource: "ComponentLabStyle", withExtension: "json")
        let map = MLNMapView(frame: .zero, styleURL: style)
        map.delegate = context.coordinator
        map.logoView.isHidden = true
        map.accessibilityLabel = "מפת נקודות ניסוי"
        map.setCenter(CLLocationCoordinate2D(latitude: 31.66, longitude: 35.14), zoomLevel: 9, animated: false)
        return map
    }

    func updateUIView(_ map: MLNMapView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.points != points || coordinator.reference != reference {
            coordinator.points = points
            coordinator.reference = reference
            coordinator.render()
        }
        if coordinator.focusRoute != focusRoute {
            coordinator.focusRoute = focusRoute
            coordinator.position(map)
        }
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate {
        var points = [CachePoint]()
        var reference = [Point]()
        var focusRoute = false
        private var source: MLNShapeSource?
        private var route: MLNShapeSource?

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            let routeSource = MLNShapeSource(identifier: "lab-reference", shape: nil, options: nil)
            let pointSource = MLNShapeSource(identifier: "lab-points", shape: nil, options: nil)
            style.addSource(routeSource)
            style.addSource(pointSource)
            let line = MLNLineStyleLayer(identifier: "lab-reference-line", source: routeSource)
            line.lineColor = NSExpression(forConstantValue: UIColor.systemTeal)
            line.lineWidth = NSExpression(forConstantValue: 4.0)
            style.addLayer(line)
            let circles = MLNCircleStyleLayer(identifier: "lab-cache-points", source: pointSource)
            circles.circleRadius = NSExpression(forConstantValue: 4.5)
            circles.circleColor = NSExpression(forConstantValue: UIColor.systemPurple)
            circles.circleStrokeColor = NSExpression(forConstantValue: UIColor.white)
            circles.circleStrokeWidth = NSExpression(forConstantValue: 1.0)
            style.addLayer(circles)
            route = routeSource
            source = pointSource
            render()
            position(mapView)
        }

        func render() {
            let features = points.map { point in
                let feature = MLNPointFeature()
                feature.coordinate = CLLocationCoordinate2D(latitude: point.lat, longitude: point.lon)
                return feature
            }
            source?.shape = features.isEmpty ? nil : MLNShapeCollectionFeature(shapes: features)
            if reference.count > 1 {
                var coordinates = reference.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
                let count = UInt(coordinates.count)
                route?.shape = MLNPolylineFeature(coordinates: &coordinates, count: count)
            }
        }

        func position(_ map: MLNMapView) {
            guard map.bounds.width > 0, map.bounds.height > 0 else { return }
            let coordinates = focusRoute
                ? reference.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
                : points.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
            if coordinates.count == 1, let point = coordinates.first {
                map.setCenter(point, zoomLevel: 13, animated: false)
                return
            }
            guard coordinates.count > 1 else { return }
            coordinates.withUnsafeBufferPointer { buffer in
                guard let start = buffer.baseAddress else { return }
                map.setVisibleCoordinates(start, count: UInt(buffer.count),
                                          edgePadding: UIEdgeInsets(top: 22, left: 22, bottom: 28, right: 22),
                                          animated: false)
            }
        }
    }
}
