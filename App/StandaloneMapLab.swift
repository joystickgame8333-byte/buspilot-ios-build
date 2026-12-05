import CoreLocation
import MapLibre
import SwiftUI

struct StandaloneMapLab: View {
    let roads: WZDFRoadMap?
    @State private var night = false
    @State private var camera = ReferenceCamera.jerusalem
    @State private var actual = ""

    var body: some View {
        ZStack(alignment: .bottom) {
            if let roads {
                MapLabCanvas(roads: roads, night: night, reference: camera) { actual = $0 }
            } else {
                Label("המפה המקומית בטעינה", systemImage: "map")
            }
            HStack {
                Button(night ? "יום" : "לילה") { night.toggle() }
                Menu("מצלמה") {
                    Button("ירושלים · 2D") { camera = .jerusalem }
                    Button("ירושלים · 3D") { camera = .perspective }
                }
                Text(actual).monospacedDigit().font(.caption)
                    .environment(\.layoutDirection, .leftToRight)
            }
            .padding(10)
            .background(.regularMaterial, in: Capsule())
            .padding()
        }
        .navigationTitle("מעבדת תצוגת מפה")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ReferenceCamera: Equatable {
    let zoom: Double
    let pitch: Double
    let bearing: Double
    static let jerusalem = Self(zoom: 16, pitch: 0, bearing: 0)
    static let perspective = Self(zoom: 16, pitch: 50, bearing: 35)
}

private struct MapLabCanvas: UIViewRepresentable {
    let roads: WZDFRoadMap
    let night: Bool
    let reference: ReferenceCamera
    let cameraChanged: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MLNMapView {
        let map = MLNMapView(frame: .zero, styleURL: theme)
        map.delegate = context.coordinator
        context.coordinator.apply(reference, to: map)
        return map
    }

    func updateUIView(_ map: MLNMapView, context: Context) {
        let coordinator = context.coordinator
        let previous = coordinator.owner
        coordinator.owner = self
        if previous.night != night { map.styleURL = theme }
        if previous.reference != reference { coordinator.apply(reference, to: map) }
    }

    private var theme: URL? {
        Bundle.main.url(forResource: night ? "WZDFNight" : "WZDFDay", withExtension: "json")
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate {
        var owner: MapLabCanvas
        private var labels: WZDFNumberLabels?
        init(_ owner: MapLabCanvas) { self.owner = owner }

        func apply(_ reference: ReferenceCamera, to map: MLNMapView) {
            map.setCenter(CLLocationCoordinate2D(latitude: 31.790616, longitude: 35.201106),
                          zoomLevel: reference.zoom, direction: reference.bearing, animated: false)
            let camera = map.camera
            camera.pitch = reference.pitch
            map.setCamera(camera, animated: false)
        }

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            labels = WZDFRoadLayers.add(owner.roads, to: style, night: owner.night)
            report(mapView)
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeAnimated animated: Bool) {
            report(mapView)
        }

        private func report(_ map: MLNMapView) {
            labels?.update(on: map, force: true)
            let point = map.centerCoordinate
            let text = String(format: "%.5f, %.5f · z%.2f · %.0f° / %.0f°",
                              point.latitude, point.longitude, map.zoomLevel, map.camera.pitch, map.direction)
            Task { owner.cameraChanged(text) }
        }
    }
}
