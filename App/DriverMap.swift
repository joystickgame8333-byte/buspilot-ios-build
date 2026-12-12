import CoreLocation
import MapLibre
import SwiftUI
import UIKit

struct DriverMap: UIViewRepresentable {
    let model: DriverModel
    let selectStop: (Stop) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(model: model, selectStop: selectStop) }

    func makeUIView(context: Context) -> MLNMapView {
        let map = MLNMapView(frame: .zero, styleURL: context.coordinator.styleURL)
        map.delegate = context.coordinator
        map.accessibilityIdentifier = "native-map"
        map.accessibilityLabel = "מפת המסלול"
        map.backgroundColor = UIColor(red: 0.89, green: 0.93, blue: 0.90, alpha: 1)
        map.minimumZoomLevel = 4
        map.maximumZoomLevel = 20
        map.automaticallyAdjustsContentInset = false
        map.attributionButton.isHidden = true
        map.compassViewPosition = .topLeft
        map.compassViewMargins = CGPoint(x: 18, y: 175)
        map.compassView.accessibilityLabel = "מצפן"
        map.logoView.isHidden = true
        map.setCenter(CLLocationCoordinate2D(latitude: 31.778, longitude: 35.235), zoomLevel: 12, animated: false)
        return map
    }

    func updateUIView(_ map: MLNMapView, context: Context) {
        let newStopHandler = selectStop
        context.coordinator.selectStop = newStopHandler
        context.coordinator.sync(map)
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate {
        let model: DriverModel
        var selectStop: (Stop) -> Void
        private let roadSigns = TurnSigns()
        private var stops = [StopPin]()
        private var visibleStops = [StopPin]()
        private let bus = BusPin()
        private var busOnMap = false
        private var cityRequest = 0
        private var routeID: String?
        private var needRouteRedraw = true
        private var destinationSource: MLNShapeSource?
        private var progressSource: MLNShapeSource?
        private var returnSource: MLNShapeSource?
        private var gapSource: MLNShapeSource?
        private var maneuverSource: MLNShapeSource?
        private var junctionSource: MLNShapeSource?
        private var lastJunction: Double?
        private var lastManeuverPoint: Point?
        private var lastProgress = -1.0
        private var lastVisits = -1
        private var lastRecoveryPoints: [Point] = []
        private var fitRequest = 0
        private var cameraRequest = 0
        private var lastTime: Double?
        private var pitched = false
        private var night = false
        private var reload = 0
        private var local = false
        private var localRevision = 0
        private var zoomSteps = 0
        private struct Viewport: Equatable {
            let x: Int
            let y: Int
            let size: Int

            var bounds: WZDFBounds {
                let west = x * size, south = y * size
                return WZDFBounds(west: west - size, south: south - size,
                                  east: west + size * 2, north: south + size * 2)
            }
        }
        private var viewport: Viewport?
        private var viewportMap: WZDFRoadMap?
        private var viewportWork: Task<Void, Never>?
        private var numberLabels: WZDFNumberLabels?
        private var smoothedHeading: Double?
        private var drivingFrame: DriveCamera?
        private var markerHeading: Double {
            model.following ? (smoothedHeading ?? model.heading) : model.heading
        }

        var styleURL: URL {
            Bundle.main.url(forResource: night ? "WZDFNight" : "WZDFDay", withExtension: "json")!
        }

        init(model: DriverModel, selectStop: @escaping (Stop) -> Void) {
            self.model = model
            self.selectStop = selectStop
            night = model.isNight
            local = model.localRoads.isActive
            localRevision = model.localRoads.revision
        }

        func sync(_ map: MLNMapView) {
            let newLocal = model.localRoads.isActive
            if night != model.isNight || reload != model.mapReload || local != newLocal
                || (newLocal && localRevision != model.localRoads.revision) {
                night = model.isNight
                reload = model.mapReload
                local = newLocal
                localRevision = model.localRoads.revision
                destinationSource = nil
                progressSource = nil
                returnSource = nil
                gapSource = nil
                maneuverSource = nil
                junctionSource = nil
                numberLabels = nil
                if map.styleURL == styleURL { map.reloadStyle(nil) }
                else { map.styleURL = styleURL }
            }
            if cityRequest != model.cityRequest {
                cityRequest = model.cityRequest
                if let point = model.cityCenter {
                    map.setCenter(point.coordinate, zoomLevel: 13, direction: 0, animated: false)
                }
            }
            let displayedID = model.fixedReplay.map { "fixed-" + $0.course.rawValue } ?? model.displayedRoute.map { $0.id + (model.isTracking ? "-trip" : "-preview") }
            if routeID != displayedID {
                if !visibleStops.isEmpty { map.removeAnnotations(visibleStops) }
                visibleStops = []
                stops = model.fixedReplay == nil ? model.displayedRoute?.stops.map(StopPin.init) ?? [] : []
                routeID = displayedID
                lastJunction = nil
                junctionSource?.shape = nil
                needRouteRedraw = true
            }
            updateGeometry(map)
            updateBus(map)
            updateCamera(map)
            updateStopVisibility(map)
            roadSigns.refresh(on: map, model: model)
        }

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            if local, let map = viewportMap ?? model.localRoads.map {
                numberLabels = WZDFRoadLayers.add(map, to: style, night: night)
                numberLabels?.update(on: mapView, force: true)
            }
            destinationSource = addRouteLayers(to: style, night: night)
            progressSource = style.source(withIdentifier: "pilot-traveled") as? MLNShapeSource
            returnSource = style.source(withIdentifier: "pilot-rejoin") as? MLNShapeSource
            gapSource = style.source(withIdentifier: "pilot-unverified") as? MLNShapeSource
            maneuverSource = style.source(withIdentifier: "pilot-maneuver") as? MLNShapeSource
            junctionSource = style.source(withIdentifier: "pilot-junction") as? MLNShapeSource
            lastJunction = nil
            needRouteRedraw = true
            lastProgress = -1
            lastRecoveryPoints = []
            lastManeuverPoint = nil
            updateGeometry(mapView)
            updateViewport(mapView)
            Task { model.mapStatus = .ready }
        }

        func mapViewDidFinishLoadingMap(_ mapView: MLNMapView) {
            Task { model.mapStatus = .ready }
        }

        func mapViewDidFailLoadingMap(_ mapView: MLNMapView, withError error: Error) {
            Task { model.mapStatus = .failed }
        }

        func mapView(_ mapView: MLNMapView, regionWillChangeWith reason: MLNCameraChangeReason, animated: Bool) {
            let gestures: MLNCameraChangeReason = [.gesturePan, .gesturePinch, .gestureRotate,
                                                  .gestureZoomIn, .gestureZoomOut, .gestureTilt,
                                                  .gestureOneFingerZoom, .resetNorth]
            if !reason.intersection(gestures).isEmpty {
                model.mapMovedByDriver()
            }
        }

        func mapViewRegionIsChanging(_ mapView: MLNMapView) {
            rotateBus(mapView)
            roadSigns.layout(on: mapView)
            numberLabels?.update(on: mapView)
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeAnimated animated: Bool) {
            numberLabels?.update(on: mapView, force: true)
            updateStopVisibility(mapView)
            roadSigns.layout(on: mapView)
            updateViewport(mapView)
        }

        private func updateViewport(_ map: MLNMapView) {
            guard let database = model.localRoads.viewportDatabase, let style = map.style else { return }
            let center = map.centerCoordinate
            guard center.longitude.isFinite && center.latitude.isFinite else { return }
            let size = map.zoomLevel < 12 ? 65_000 : 30_000
            let next = Viewport(x: Int(floor(center.longitude * 1_000_000 / Double(size))),
                                y: Int(floor(center.latitude * 1_000_000 / Double(size))), size: size)
            guard next != viewport else { return }
            viewport = next
            viewportWork?.cancel()
            let bounds = next.bounds
            viewportWork = Task { [weak self, weak map, weak style] in
                let worker = Task.detached(priority: .utility) {
                    try WZDFRoadMap.read(database, corridor: bounds, allowEmpty: true)
                }
                let loaded = await withTaskCancellationHandler {
                    await worker.result
                } onCancel: {
                    worker.cancel()
                }
                guard let self, let map, !Task.isCancelled, self.viewport == next else { return }
                guard case .success(let roads) = loaded else {
                    self.viewport = nil
                    return
                }
                self.viewportMap = roads
                guard let style, map.style === style else {
                    // A theme reload replaced the style while the database was being read.
                    if let current = map.style, current.source(withIdentifier: "pilot-itinerary") != nil {
                        self.replaceViewport(roads, in: current, on: map)
                    }
                    return
                }
                self.replaceViewport(roads, in: style, on: map)
            }
        }

        private func replaceViewport(_ roads: WZDFRoadMap, in style: MLNStyle, on map: MLNMapView) {
            for layer in style.layers where layer.identifier.hasPrefix("wzdf-") {
                style.removeLayer(layer)
            }
            for source in style.sources where source.identifier.hasPrefix("wzdf-") && source.identifier != "wzdf-overview" {
                style.removeSource(source)
            }
            numberLabels = WZDFRoadLayers.add(roads, to: style, night: night)
            numberLabels?.update(on: map, force: true)
        }

        func mapView(_ mapView: MLNMapView, viewFor annotation: MLNAnnotation) -> MLNAnnotationView? {
            if annotation is BusPin {
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: "pilot-bus") as? BusPinView)
                    ?? BusPinView(reuseIdentifier: "pilot-bus")
                view.render(angle: markerHeading - mapView.direction)
                return view
            }
            guard let stop = annotation as? StopPin else { return nil }
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: "pilot-stop") as? StopPinView)
                ?? StopPinView(reuseIdentifier: "pilot-stop")
            view.show(stop.stop, visited: stop.stop.sequence <= lastVisits)
            return view
        }

        func mapView(_ mapView: MLNMapView, didSelect annotation: MLNAnnotation) {
            guard let stop = annotation as? StopPin else { return }
            selectStop(stop.stop)
            mapView.deselectAnnotation(stop, animated: false)
        }

        private func updateGeometry(_ map: MLNMapView) {
            if needRouteRedraw, let destinationSource {
                if let replay = model.fixedReplay {
                    destinationSource.shape = line(replay.tracker.route.path.points)
                    gapSource?.shape = nil
                } else if let route = model.displayedRoute {
                    let path = model.tracker?.path ?? RoutePath(route.geometry)
                    let bands = route.sections.map { $0.start...$0.end }
                    destinationSource.shape = route.isGeometryOnly ? line(path.points)
                        : traces(path, within: bands, upTo: path.length)
                    gapSource?.shape = route.isGeometryOnly ? nil
                        : traces(path, within: route.unverifiedIntervals(length: path.length), upTo: path.length)
                } else {
                    destinationSource.shape = nil
                    gapSource?.shape = nil
                }
                needRouteRedraw = false
            }
            let progress = model.fixedReplay?.tracker.progress ?? model.tracker?.progress ?? 0
            if let progressSource, abs(lastProgress - progress) > 3 || (progress == 0 && lastProgress != 0)
                || model.tracker?.phase == .arrived && progress != lastProgress {
                if let replay = model.fixedReplay {
                    progressSource.shape = line(replay.tracker.route.path.prefix(to: progress))
                } else if let tracker = model.tracker {
                    progressSource.shape = tracker.route.isGeometryOnly ? line(tracker.path.prefix(to: progress))
                        : traces(tracker.path, within: tracker.route.sections.map { $0.start...$0.end },
                                 upTo: progress)
                } else {
                    progressSource.shape = nil
                }
                lastProgress = progress
            }
            let visits = model.tracker?.visits ?? 0
            if lastVisits != visits {
                lastVisits = visits
                for pin in stops {
                    (map.view(for: pin) as? StopPinView)?.show(pin.stop, visited: pin.stop.sequence <= visits)
                }
            }
            let recoveryPoints = model.recovery?.path.points ?? []
            if recoveryPoints != lastRecoveryPoints, let returnSource {
                returnSource.shape = line(recoveryPoints)
                lastRecoveryPoints = recoveryPoints
            }
            let maneuver = model.fixedReplay.flatMap { replay in
                replay.tracker.next.map { replay.tracker.route.path.position(at: $0.maneuver.meters) }
            } ?? model.nearbyManeuverPoint
            if maneuver != lastManeuverPoint, let maneuverSource {
                maneuverSource.shape = maneuver.map { point in
                    let marker = MLNPointFeature()
                    marker.coordinate = point.coordinate
                    return marker
                }
                lastManeuverPoint = maneuver
            }
            let replay = model.fixedReplay
            let junction = replay.flatMap { $0.tracker.junctionCue(speed: $0.sample?.speed ?? 0) }
            let exit = model.exitBranch
            let nearby = model.isTrip && model.recovery == nil && (model.instructionDistance ?? .infinity) <= 260
                ? model.nextInstruction : nil
            let showExit = exit != nil && exit?.id == nearby?.id
            let branch = showExit ? exit?.points : nearby?.roadGeometry
            let focusMeters = branch != nil ? nearby?.meters : junction?.meters
            if focusMeters != lastJunction, let junctionSource {
                if let branch {
                    junctionSource.shape = line(branch)
                } else if let junction, let path = replay?.tracker.route.path {
                    // This is the connected WZDF roadway centerline.
                    let bounds = max(0, junction.meters - 4)...min(path.length, junction.meters + 42)
                    junctionSource.shape = line(path.slice(bounds))
                } else {
                    junctionSource.shape = nil
                }
                lastJunction = focusMeters
            }
        }

        private func updateBus(_ map: MLNMapView) {
            if let position = model.displayedPosition {
                bus.coordinate = position.coordinate
                if !busOnMap { map.addAnnotation(bus); busOnMap = true }
                rotateBus(map)
            } else if busOnMap {
                map.removeAnnotation(bus)
                busOnMap = false
                smoothedHeading = nil
            }
        }

        private func rotateBus(_ map: MLNMapView) {
            (map.view(for: bus) as? BusPinView)?.render(angle: markerHeading - map.direction)
        }

        private func updateStopVisibility(_ map: MLNMapView) {
            let pins: [StopPin]
            if model.isTracking, let tracker = model.tracker {
                let next = tracker.nextStop?.sequence
                pins = stops.filter { pin in
                    pin.stop.sequence >= (next ?? Int.max) && pin.stop.meters <= tracker.progress + 1200
                        && pin.stop.point.distance(to: model.displayedPosition ?? pin.stop.point) > 26
                }
            } else if map.zoomLevel >= 13.2 {
                pins = stops
            } else {
                let next = model.tracker?.nextStop?.id
                pins = stops.filter { $0 === stops.first || $0 === stops.last || $0.stop.id == next }
            }
            let old = Set(visibleStops.map { $0.stop.id })
            let new = Set(pins.map { $0.stop.id })
            guard old != new else { return }
            let removed = visibleStops.filter { !new.contains($0.stop.id) }
            let added = pins.filter { !old.contains($0.stop.id) }
            if !removed.isEmpty { map.removeAnnotations(removed) }
            if !added.isEmpty { map.addAnnotations(added) }
            visibleStops = pins
        }

        private func updateCamera(_ map: MLNMapView) {
            let pitchChanged = pitched != model.isPitched
            pitched = model.isPitched
            if zoomSteps != model.zoomSteps {
                let zoom = map.zoomLevel + Double(model.zoomSteps - zoomSteps)
                zoomSteps = model.zoomSteps
                map.setZoomLevel(min(map.maximumZoomLevel, max(map.minimumZoomLevel, zoom)), animated: true)
            }
            if let replay = model.fixedReplay {
                if let fix = replay.sample, let match = replay.tracker.match {
                    let tracking = replay.tracker.phase == .tracking || replay.tracker.phase == .arrived
                    if !tracking, let point = model.displayedPosition {
                        followDrive(map, point: point, fix: fix, course: fix.course ?? match.bearing,
                                    path: nil, progress: replay.tracker.progress, junction: nil,
                                    pitchChanged: pitchChanged)
                    } else {
                        followDrive(map, point: match.point, fix: fix, course: match.bearing,
                                    path: replay.tracker.route.path, progress: replay.tracker.progress,
                                    junction: replay.tracker.junctionCue(speed: fix.speed), pitchChanged: pitchChanged)
                    }
                }
                return
            }
            if model.isTracking, let fix = model.sample, let point = model.displayedPosition {
                followDrive(map, point: point, fix: fix, course: model.heading,
                            path: model.tracker?.matched == nil ? nil : model.cameraPath,
                            progress: model.cameraProgress, junction: model.junctionCue,
                            pitchChanged: pitchChanged)
                return
            }
            drivingFrame = nil
            if fitRequest != model.fitRequest, let route = model.displayedRoute {
                fitRequest = model.fitRequest
                map.setDirection(0, animated: false)
                let camera = map.camera
                camera.pitch = 0
                map.setCamera(camera, animated: false)
                let coordinates = (route.geometry + route.stops.map(\.point)).map(\.coordinate)
                coordinates.withUnsafeBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return }
                    map.setVisibleCoordinates(base, count: UInt(buffer.count),
                                              edgePadding: UIEdgeInsets(top: 136, left: 36, bottom: 235, right: 36),
                                              animated: true)
                }
                return
            }
            if model.following, let point = model.displayedPosition,
               lastTime != model.sample?.time || cameraRequest != model.cameraRequest || pitchChanged {
                lastTime = model.sample?.time
                let first = cameraRequest != model.cameraRequest
                cameraRequest = model.cameraRequest
                smoothedHeading = nil
                let camera = MLNMapCamera(lookingAtCenter: point.coordinate, altitude: 900,
                                          pitch: pitched ? 53 : 0, heading: map.direction)
                map.setCamera(camera, withDuration: first ? 0.55 : 0.36,
                              animationTimingFunction: CAMediaTimingFunction(name: .easeOut),
                              completionHandler: nil)
            } else if pitchChanged {
                let camera = map.camera
                camera.pitch = pitched ? 54 : 0
                map.setCamera(camera, animated: true)
            }
        }

        private func followDrive(_ map: MLNMapView, point: Point, fix: LocationSample, course: Double,
                                 path: RoutePath?, progress: Double, junction: JunctionCue?, pitchChanged: Bool) {
            guard model.following else {
                if pitchChanged {
                    let current = map.camera
                    current.pitch = model.isPitched ? 48 : 0
                    map.setCamera(current, animated: true)
                }
                return
            }
            let first = cameraRequest != model.cameraRequest
            guard first || pitchChanged || lastTime != fix.time else { return }
            let dt = model.fixedReplay != nil ? 0.35 : min(0.45, max(0.16, fix.time - (lastTime ?? fix.time)))
            lastTime = fix.time
            cameraRequest = model.cameraRequest
            smoothedHeading = model.heading
            let camera = DriveCamera(course: course, path: path, progress: progress, speed: fix.speed,
                                     remaining: junction.map { $0.meters - progress }, pitched: pitched, elapsed: dt,
                                     previous: first ? nil : drivingFrame, junction: junction?.kind ?? .street)
            drivingFrame = camera
            let next = MLNMapCamera(lookingAtCenter: point.coordinate, altitude: camera.altitude,
                                    pitch: camera.pitch, heading: camera.heading)
            let inset = map.bounds.height * CGFloat((DriveCamera.markerFraction - 0.5) * 2)
            map.setCamera(next, withDuration: first ? 0.55 : dt * 0.83,
                          animationTimingFunction: CAMediaTimingFunction(name: first ? .easeInEaseOut : .linear),
                          edgePadding: UIEdgeInsets(top: inset, left: 0, bottom: 0, right: 0),
                          completionHandler: nil)
        }

        private func traces(_ path: RoutePath, within bands: [ClosedRange<Double>], upTo progress: Double) -> MLNShape? {
            let shapes = bands.compactMap { band -> MLNPolylineFeature? in
                let end = min(band.upperBound, progress)
                guard end > band.lowerBound else { return nil }
                return line(path.slice(band.lowerBound...end))
            }
            return shapes.isEmpty ? nil : MLNShapeCollectionFeature(shapes: shapes)
        }

        private func line(_ points: [Point]) -> MLNPolylineFeature? {
            guard points.count >= 2 else { return nil }
            var coordinates = points.map(\.coordinate)
            let count = UInt(coordinates.count)
            return MLNPolylineFeature(coordinates: &coordinates, count: count)
        }

        private func addRouteLayers(to style: MLNStyle, night: Bool) -> MLNShapeSource {
            let itinerary = MLNShapeSource(identifier: "pilot-itinerary", shape: nil, options: [.simplificationTolerance: 0])
            let traveled = MLNShapeSource(identifier: "pilot-traveled", shape: nil, options: [.simplificationTolerance: 0])
            let rejoin = MLNShapeSource(identifier: "pilot-rejoin", shape: nil, options: [.simplificationTolerance: 0])
            let unverified = MLNShapeSource(identifier: "pilot-unverified", shape: nil, options: [.simplificationTolerance: 0])
            let junction = MLNShapeSource(identifier: "pilot-junction", shape: nil, options: [.simplificationTolerance: 0])
            [itinerary, traveled, rejoin, unverified, junction].forEach(style.addSource)
            let active = night ? UIColor(red: 0.74, green: 0.60, blue: 1.0, alpha: 1)
                : UIColor(red: 0.39, green: 0.21, blue: 0.82, alpha: 1)
            let traveledColor = UIColor(red: 0.47, green: 0.43, blue: 0.57, alpha: 1)
            let border = night ? UIColor(red: 0.03, green: 0.15, blue: 0.18, alpha: 1) : .white
            let roadLabels = style.layers.first {
                $0.identifier.hasPrefix("highway-name") || $0.identifier.hasPrefix("highway_name")
                    || $0.identifier.hasPrefix("wzdf-label-")
            }
            for (id, source, color, width) in [("pilot-casing", itinerary, border, 12.0),
                                               ("pilot-line", itinerary, active, 9.0),
                                               ("pilot-done", traveled, traveledColor, 7.0),
                                               ("pilot-gaps", unverified, UIColor.systemPink, 5.0),
                                               ("pilot-alternate", rejoin, UIColor.systemOrange, 6.0),
                                               ("pilot-junction-outline", junction, border, 13.0),
                                               ("pilot-junction-branch", junction, active, 10.5)] {
                let layer = MLNLineStyleLayer(identifier: id, source: source)
                layer.lineJoin = NSExpression(forConstantValue: "round")
                layer.lineCap = NSExpression(forConstantValue: "round")
                layer.lineColor = NSExpression(forConstantValue: color)
                layer.lineWidth = NSExpression(forMLNInterpolating: .zoomLevelVariable, curveType: .linear,
                                              parameters: nil,
                                              stops: NSExpression(forConstantValue: [9: width * 0.47, 13: width * 0.68,
                                                                                      16: width, 19: width * 1.38]))
                if id == "pilot-alternate" || id == "pilot-gaps" {
                    layer.lineDashPattern = NSExpression(forConstantValue: [2, 2])
                }
                if let labels = roadLabels {
                    style.insertLayer(layer, below: labels)
                } else {
                    style.addLayer(layer)
                }
            }
            let maneuver = MLNShapeSource(identifier: "pilot-maneuver", shape: nil, options: nil)
            style.addSource(maneuver)
            let marker = MLNCircleStyleLayer(identifier: "pilot-maneuver-marker", source: maneuver)
            marker.circleColor = NSExpression(forConstantValue: active)
            marker.circleRadius = NSExpression(forConstantValue: 6.0)
            marker.circleStrokeColor = NSExpression(forConstantValue: UIColor.white)
            marker.circleStrokeWidth = NSExpression(forConstantValue: 2.0)
            style.addLayer(marker)
            return itinerary
        }
    }
}

private extension Point {
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }
}

private final class BusPin: MLNPointAnnotation {}

private final class StopPin: MLNPointAnnotation {
    let stop: Stop
    init(_ stop: Stop) {
        self.stop = stop
        super.init()
        coordinate = stop.point.coordinate
        title = stop.name
    }

    required init?(coder: NSCoder) { nil }
}

private final class StopPinView: MLNAnnotationView {
    private let number = UILabel()

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)
        bounds = CGRect(x: 0, y: 0, width: 31, height: 31)
        number.frame = CGRect(x: 3, y: 3, width: 25, height: 25)
        number.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        number.textAlignment = .center
        number.layer.cornerRadius = 12.5
        number.layer.borderWidth = 2
        number.layer.borderColor = UIColor.white.cgColor
        number.clipsToBounds = true
        addSubview(number)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { nil }

    func show(_ stop: Stop, visited: Bool) {
        number.text = String(stop.sequence)
        number.textColor = .white
        number.backgroundColor = visited ? .systemGray : UIColor(red: 0.03, green: 0.35, blue: 0.32, alpha: 1)
        accessibilityLabel = "\(stop.sequence) \(stop.name)"
    }
}

private final class BusPinView: MLNAnnotationView {
    private let arrow = ArrowView(frame: CGRect(x: 0, y: 0, width: 48, height: 48))

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)
        bounds = arrow.bounds
        arrow.backgroundColor = .clear
        addSubview(arrow)
        isEnabled = false
        isAccessibilityElement = true
        accessibilityLabel = "מיקום האוטובוס"
        accessibilityIdentifier = "bus-marker"
    }

    required init?(coder: NSCoder) { nil }

    func render(angle: Double) {
        arrow.transform = CGAffineTransform(rotationAngle: angle * .pi / 180)
    }
}

private final class ArrowView: UIView {
    override func draw(_ rect: CGRect) {
        let halo = UIBezierPath(ovalIn: CGRect(x: 5, y: 5, width: 38, height: 38))
        UIColor(red: 0.05, green: 0.42, blue: 0.48, alpha: 0.21).setFill()
        halo.fill()
        let path = UIBezierPath()
        path.move(to: CGPoint(x: 24, y: 5))
        path.addLine(to: CGPoint(x: 39, y: 38))
        path.addLine(to: CGPoint(x: 24, y: 32))
        path.addLine(to: CGPoint(x: 9, y: 38))
        path.close()
        path.lineJoinStyle = .round
        path.lineWidth = 3
        let context = UIGraphicsGetCurrentContext()
        context?.saveGState()
        context?.setShadow(offset: CGSize(width: 0, height: 2), blur: 5, color: UIColor.black.withAlphaComponent(0.45).cgColor)
        UIColor(red: 0.30, green: 0.10, blue: 0.74, alpha: 1).setFill()
        UIColor.white.setStroke()
        path.fill()
        context?.restoreGState()
        path.stroke()
        let edge = UIBezierPath()
        edge.move(to: CGPoint(x: 24, y: 13))
        edge.addLine(to: CGPoint(x: 34, y: 33))
        edge.addLine(to: CGPoint(x: 24, y: 29))
        edge.close()
        UIColor(red: 0.78, green: 0.66, blue: 1.0, alpha: 1).setFill()
        edge.fill()
    }
}

@MainActor
private final class TurnSigns {
    private struct Sign {
        let title: String
        let point: CLLocationCoordinate2D
    }

    private var signs = [Sign]()
    private var views = [TurnSignView]()
    private var busPoint: CLLocationCoordinate2D?
    private var top: CGFloat = 0

    func refresh(on map: MLNMapView, model: DriverModel) {
        signs.removeAll(keepingCapacity: true)
        busPoint = model.displayedPosition?.coordinate
        guard model.mode == .simulation, let tracker = model.tracker, tracker.phase == .onRoute,
              tracker.matched != nil, model.recovery == nil else {
            layout(on: map)
            return
        }
        top = model.laneGuide != nil || model.secondInstruction != nil ? 250 : 195
        var seen = Set<String>()
        for turn in tracker.route.sections.lazy.flatMap(\.maneuvers) {
            let distance = turn.meters - tracker.progress
            if distance > 2500 { break }
            guard distance > 0, let title = turn.roadTitle else { continue }
            // Anchor the outgoing road at its exit when a paired roundabout instruction exists.
            if turn.type == 26, turn.roundaboutExit != nil { continue }
            guard seen.insert(title).inserted else { continue }
            signs.append(Sign(title: title, point: tracker.path.position(at: turn.meters).coordinate))
            if signs.count == 6 { break }
        }
        layout(on: map)
    }

    func layout(on map: MLNMapView) {
        var occupied = [CGRect]()
        if let busPoint, !signs.isEmpty {
            let point = map.convert(busPoint, toPointTo: map)
            occupied.append(CGRect(x: point.x - 29, y: point.y - 29, width: 58, height: 58))
        }
        let area = map.bounds.inset(by: UIEdgeInsets(top: top, left: 8, bottom: 155, right: 8))
        var count = 0
        for sign in signs where count < 3 {
            let anchor = map.convert(sign.point, toPointTo: map)
            guard area.contains(anchor) else { continue }
            if count == views.count {
                let view = TurnSignView()
                views.append(view)
                map.addSubview(view)
            }
            let view = views[count]
            view.text = sign.title
            let width = min(185, ceil(view.intrinsicContentSize.width) + 18)
            let centered = max(area.minX, min(anchor.x - width / 2, area.maxX - width))
            let positions = [centered, anchor.x + 32, anchor.x - width - 32]
            guard let frame = positions.map({ CGRect(x: $0, y: anchor.y - 42, width: width, height: 33) })
                .first(where: { box in area.contains(box) && !occupied.contains(where: { $0.intersects(box) }) })
            else { continue }
            view.frame = frame
            view.pointTo(anchor.x - frame.minX)
            view.isHidden = false
            occupied.append(frame.insetBy(dx: -6, dy: -11))
            count += 1
        }
        for view in views.dropFirst(count) { view.isHidden = true }
    }
}

private final class TurnSignView: UILabel {
    private let pointer = CAShapeLayer()

    init() {
        super.init(frame: .zero)
        font = .systemFont(ofSize: 15, weight: .bold)
        textAlignment = .center
        textColor = .white
        backgroundColor = UIColor(red: 0.30, green: 0.10, blue: 0.59, alpha: 1)
        layer.cornerRadius = 9
        layer.backgroundColor = backgroundColor?.cgColor
        pointer.fillColor = backgroundColor?.cgColor
        layer.addSublayer(pointer)
        layer.shadowOpacity = 0.28
        layer.shadowOffset = CGSize(width: 0, height: 2)
        layer.shadowRadius = 3
        clipsToBounds = false
        isUserInteractionEnabled = false
        adjustsFontSizeToFitWidth = true
        minimumScaleFactor = 0.8
        accessibilityIdentifier = "route-road-sign"
    }

    required init?(coder: NSCoder) { fatalError("Programmatic road sign") }

    func pointTo(_ x: CGFloat) {
        let center = max(13, min(bounds.width - 13, x))
        let path = UIBezierPath()
        path.move(to: CGPoint(x: center - 7, y: bounds.height - 1))
        path.addLine(to: CGPoint(x: x, y: bounds.height + 9))
        path.addLine(to: CGPoint(x: center + 7, y: bounds.height - 1))
        path.close()
        pointer.path = path.cgPath
    }
}
