import AVFoundation
import CoreLocation
import Foundation
import Observation
import UIKit

@MainActor
@Observable
final class DriverModel {
    enum Mode { case browse, preview, driving, simulation, observation, fixedLab }
    enum Demo { case fullRoute, recordedRecovery, laneApproach, highwayExit }

    let routes: [BusRoute]
    let localRoads = LocalRoadMaps()
    private(set) var route: BusRoute?
    private(set) var mode = Mode.browse
    private(set) var verifiedExitIDs = Set<String>()
    private(set) var tracker: TripTracker?
    private(set) var sample: LocationSample?
    private(set) var following = false
    private(set) var cameraRequest = 0
    private(set) var fitRequest = 0
    private(set) var zoomSteps = 0
    private(set) var speechCount = 0
    private(set) var voiceUnavailable = false
    private(set) var spokenVoice: String?
    private(set) var simulatedDeviation = false
    private(set) var hasRecovered = false
    private(set) var recovery: RecoveryPlan?
    private(set) var locationIssue: String?
    private(set) var fixedReplay: FixedRouteReplay?
    private(set) var fixedError: String?
    var fixedPaused = false
    #if DEBUG
    var legacyReplayPausedForTests = false
    #endif
    var isNight = false
    var isPitched = false
    var isMuted = false
    var replayRate = 1.0
    var mapStatus = MapStatus.loading
    var mapReload = 0

    enum MapStatus { case loading, ready, failed }

    private let gps = DeviceLocation()
    private var fieldLog: FieldLog?
    private(set) var latestFieldLog: URL?
    private(set) var checkpoint: TripCheckpoint?
    private var checkpointTime = 0.0
    private let checkpointKey = "buspilot-trip-checkpoint"
    private let voice = AVSpeechSynthesizer()
    let racheli = RacheliVoice()
    private var guidance = Guidance()
    private var playback: Task<Void, Never>?
    private var locationWatchdog: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var recoveryAttempt = 0
    private var simulationMotion = SimulationMotion()
    private var simulatorTravel = 0.0
    private var simulatorClock = 0.0
    private var simulatedDeviationTime = 0.0
    private var requestPending = false
    private var resumeIdleTimer = false
    private var recoveryAlong = 0.0
    private var armedScenario: RecoveryScenario?
    private var activeScenario: RecoveryScenario?

    init() {
        let files = Bundle.main.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? []
        let inventory = Bundle.main.url(forResource: "BusPilotLaneCounts", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: LaneInventory].self, from: $0) } ?? [:]
        let supplemental = Bundle.main.url(forResource: "BusPilotLocalGuidance", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: [InstructionSection]].self, from: $0) } ?? [:]
        routes = files.filter { $0.lastPathComponent.hasPrefix("Route") }.compactMap { url in
            do {
                var route = try JSONDecoder().decode(BusRoute.self, from: Data(contentsOf: url))
                try route.validate()
                if let lanes = inventory[route.id], lanes.matches(route) { route.laneInventory = lanes }
                if let additional = supplemental[route.id] {
                    var combined = route
                    combined.sections = (route.sections + additional).sorted { $0.start < $1.start }
                    if (try? combined.validate()) != nil { route = combined }
                }
                return route
            } catch {
                return nil
            }
        }.sorted { ($0.number, $0.direction, $0.id) > ($1.number, $1.direction, $1.id) }
        if let data = UserDefaults.standard.data(forKey: checkpointKey),
           let saved = try? JSONDecoder().decode(TripCheckpoint.self, from: data),
           routes.contains(where: saved.matches) {
            checkpoint = saved
            if let id = saved.logID { latestFieldLog = try? FieldLog(id: id).url }
        }
        voice.usesApplicationAudioSession = false
        gps.onLocation = { [weak self] sample in self?.receiveGPS(sample) }
        gps.onIssue = { [weak self] issue in self?.locationFailed(issue) }
    }

    var isTrip: Bool { mode == .driving || mode == .simulation }
    var isTracking: Bool { isTrip || mode == .observation }
    var canStartLive: Bool {
        #if COMPONENT_LAB
        false
        #else
        route?.allowsLiveNavigation == true
        #endif
    }
    private(set) var cityRequest = 0
    private(set) var cityCenter: Point?

    func showCity(_ point: Point) {
        showBrowse()
        cityCenter = point
        cityRequest += 1
    }

    var displayedRoute: BusRoute? { mode == .browse ? nil : route }
    var localMapBounds: WZDFBounds? {
        let geometry = routes.flatMap(\.geometry)
        guard let first = geometry.first else { return nil }
        let limits = geometry.reduce((west: first.lon, south: first.lat, east: first.lon, north: first.lat)) {
            (min($0.west, $1.lon), min($0.south, $1.lat), max($0.east, $1.lon), max($0.north, $1.lat))
        }
        let margin = 18_000
        return WZDFBounds(west: Int(limits.west * 1_000_000) - margin,
                          south: Int(limits.south * 1_000_000) - margin,
                          east: Int(limits.east * 1_000_000) + margin,
                          north: Int(limits.north * 1_000_000) + margin)
    }
    var heading: Double {
        if let fixedReplay { return fixedReplay.tracker.match?.bearing ?? fixedReplay.sample?.course ?? 0 }
        if let sample, sample.speed >= 2, let course = sample.course { return course }
        return tracker?.matched?.bearing ?? 0
    }
    var speedKPH: Int? {
        guard let sample = fixedReplay?.sample ?? sample, (0...100).contains(sample.speed),
              (0...45).contains(sample.accuracy) else { return nil }
        return Int((sample.speed * 3.6).rounded())
    }
    var displayedPosition: Point? {
        if let fixedReplay {
            if fixedReplay.tracker.phase == .tracking || fixedReplay.tracker.phase == .arrived {
                return fixedReplay.tracker.match?.point
            }
            return fixedReplay.sample?.point
        }
        if mode == .observation && tracker?.phase == .inaccurate { return nil }
        return tracker?.matched?.point ?? sample?.point
    }
    var nextInstruction: Maneuver? {
        guard let tracker else { return nil }
        if let recovery { return recovery.maneuvers.first { $0.meters >= recoveryAlong - 7 } }
        return tracker.matched == nil ? nil : tracker.nextManeuver
    }
    // Keep the preview separate from lane arrows, camera focus and spoken cues.
    var routePreview: Maneuver? {
        guard mode == .simulation, recovery == nil, let tracker, tracker.phase == .onRoute,
              tracker.matched != nil, nextInstruction == nil else { return nil }
        return tracker.route.sections.lazy.flatMap(\.maneuvers).first {
            $0.meters > tracker.progress && $0.meters - tracker.progress <= 850 && $0.junctionKind != nil && $0.type != 27
        }
    }

    var secondInstruction: Maneuver? {
        guard recovery == nil, let first = nextInstruction, let tracker,
              first.meters - tracker.progress <= 120 else { return nil }
        return tracker.activeSection?.maneuvers
            .first { $0.meters > first.meters && $0.meters - first.meters <= 110 }
    }

    private(set) var exitBranch: (id: String, points: [Point])?
    var hasRecoveryScenario: Bool {
        route?.id == "28085" && Bundle.main.url(forResource: "SimulationRecovery381", withExtension: "json") != nil
    }
    var hasLaneScenario: Bool { route.map { firstLaneApproach($0) != nil } ?? false }
    var instructionDistance: Double? {
        nextInstruction.map { max(0, $0.meters - (recovery == nil ? tracker?.progress ?? 0 : recoveryAlong)) }
    }
    var cameraPath: RoutePath? { recovery?.path ?? tracker?.path }
    var cameraProgress: Double { recovery == nil ? tracker?.progress ?? 0 : recoveryAlong }
    var nearbyManeuverPoint: Point? {
        guard let maneuver = nextInstruction, let distance = instructionDistance, distance <= 350 else { return nil }
        return (recovery?.path ?? tracker?.path)?.position(at: maneuver.meters)
    }
    var currentLaneCount: Int? {
        guard mode == .simulation, recovery == nil, laneGuide == nil else { return nil }
        return tracker?.segmentLaneCount
    }

    var laneGuide: LaneGuide? {
        guard let maneuver = nextInstruction, let guide = maneuver.laneGuide, let tracker,
              let match = tracker.matched, match.offset <= 10,
              abs(match.meters - tracker.progress) <= 8, recovery == nil,
              guide.isVisible(at: tracker.progress, turnMeters: maneuver.meters,
                              speed: sample?.speed ?? 0, kind: maneuver.junctionKind ?? .street)
        else { return nil }
        return guide
    }

    var junctionCue: JunctionCue? {
        guard let sample else { return nil }
        if let recovery {
            let cues = recovery.maneuvers.compactMap { turn in
                turn.junctionKind.map { JunctionCue(meters: turn.meters, kind: $0) }
            }
            return JunctionCue.strongest(cues, progress: recoveryAlong, speed: sample.speed)
        }
        guard let tracker, tracker.phase == .onRoute, tracker.matched != nil,
              let section = tracker.activeSection else { return nil }
        let cues = section.maneuvers.filter { $0.type != 8 }.compactMap { turn in
            turn.junctionKind.map { JunctionCue(meters: turn.meters, kind: $0) }
        }
        return JunctionCue.strongest(cues, progress: tracker.progress, speed: sample.speed)
    }

    func showRoute() {
        guard route != nil else { return }
        endTrip()
        mode = .preview
        following = false
        isPitched = false
        fitRequest += 1
    }

    func showRoute(_ route: BusRoute) {
        self.route = route
        showRoute()
    }

    func showBrowse() {
        endTrip()
        mode = .browse
        following = false
    }

    func startObservation(resuming saved: TripCheckpoint? = nil) {
        guard let route else { return }
        begin(route, mode: .observation)
        if let saved, saved.kind == .observation { tracker?.restore(saved) }
        do {
            let log = try FieldLog(id: saved?.logID ?? UUID())
            guard let tracker else { return }
            try log.append(FieldObservation(tracker, sample: nil, event: saved == nil ? "start" : "resume"))
            fieldLog = log
            latestFieldLog = log.url
        } catch {
            showRoute()
            locationIssue = "לא ניתן לשמור את יומן בדיקת המיקום"
            return
        }
        saveCheckpoint(force: true)
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-test-passive-screen") { return }
        #endif
        gps.start(background: true)
        armLocationWatchdog()
    }

    func resumeTrip() {
        guard let saved = checkpoint, let selected = routes.first(where: saved.matches) else { return }
        route = selected
        switch saved.kind {
        case .simulation: startSimulation(resume: saved)
        case .observation: startObservation(resuming: saved)
        }
    }

    func finishTrip() {
        if mode == .observation { logObservation(nil, event: "end") }
        clearCheckpoint()
        showRoute()
    }

    private func clearCheckpoint() {
        checkpoint = nil
        UserDefaults.standard.removeObject(forKey: checkpointKey)
    }

    func saveCheckpoint(force: Bool = false) {
        guard mode == .simulation || mode == .observation, let tracker else { return }
        if tracker.phase == .arrived {
            clearCheckpoint()
            return
        }
        let time = Date().timeIntervalSince1970
        guard force || time - checkpointTime >= 3 else { return }
        checkpointTime = time
        let saved = TripCheckpoint(kind: mode == .observation ? .observation : .simulation,
                                   tracker: tracker, logID: fieldLog?.id)
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: checkpointKey)
            checkpoint = saved
        }
    }

    private func logObservation(_ sample: LocationSample?, event: String) {
        guard let fieldLog, let tracker else { return }
        do {
            try fieldLog.append(FieldObservation(tracker, sample: sample, event: event))
        } catch {
            gps.stop()
            locationWatchdog?.cancel()
            trackerUnavailable()
            self.fieldLog = nil
            locationIssue = "תיעוד המיקום הופסק: לא ניתן לכתוב ליומן."
        }
    }

    private func trackerUnavailable() {
        tracker?.loseLocation()
        sample = nil
    }

    func startLive() {
        guard let route, canStartLive else { return }
        begin(route, mode: .driving)
        gps.start()
    }

    func startSimulation(_ demo: Demo = .fullRoute, jumpTo target: Double? = nil, resume saved: TripCheckpoint? = nil) {
        guard let route else { return }
        begin(route, mode: .simulation)
        if demo == .recordedRecovery, let url = Bundle.main.url(forResource: "SimulationRecovery381", withExtension: "json"),
           let data = try? Data(contentsOf: url) {
            armedScenario = try? RecoveryScenario.load(data, for: route)
        }
        simulatorTravel = 0
        simulationMotion = SimulationMotion()
        simulatorClock = 0
        simulatedDeviation = false
        simulatedDeviationTime = 0
        hasRecovered = false
        var replayStart = target
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-test-preview-roundabout"),
           let turn = route.sections.flatMap(\.maneuvers).first(where: { $0.type == 26 }) {
            replayStart = max(0, turn.meters - 170)
        }
        #endif
        if let saved, saved.matches(route) {
            tracker?.restore(saved)
            simulatorTravel = saved.progress
            simulationMotion.skipStops(before: saved.progress, in: route.stops)
            acceptSimulation(at: saved.progress, elapsed: 1, speed: 0)
        } else if let replayStart {
            prepareReplay(to: replayStart, route: route)
        } else if demo == .highwayExit, let turn = route.sections.flatMap(\.maneuvers).first(where: { [20, 21].contains($0.type) }) {
            prepareReplay(to: max(0, turn.meters - 150), route: route)
        } else if demo == .laneApproach, let approach = firstLaneApproach(route) {
            prepareReplay(to: max(0, approach.beginMeters - 18), route: route)
        } else {
            acceptSimulation(at: 0, elapsed: 1, speed: 0)
        }
        simulationMotion.skipStops(before: simulatorTravel, in: route.stops)
        playback = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { break }
                guard let self, self.mode == .simulation else { break }
                #if DEBUG
                if self.legacyReplayPausedForTests { continue }
                #endif
                self.tickSimulation()
                if self.tracker?.phase == .arrived { break }
            }
        }
    }

    func startFixedReplay(_ course: FixedCourse) -> Bool {
        let official = routes.first { $0.id == "28085" }
        guard let map = localRoads.map, var replay = try? FixedRouteReplay(course: course, map: map, official: official) else {
            fixedError = "נתוני הכבישים למקטע אינם זמינים במפה המקומית"
            return false
        }
        endTrip()
        fixedError = nil
        fixedPaused = false
        mode = .fixedLab
        following = true
        isPitched = true
        cameraRequest += 1
        replay.tick(pitched: true)
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-test-fixed-route") {
            for _ in 0..<4 { replay.tick(pitched: true) }
            fixedPaused = true
        }
        #endif
        fixedReplay = replay
        playback = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { break }
                guard let self, self.mode == .fixedLab, var replay = self.fixedReplay else { break }
                if self.fixedPaused { continue }
                for _ in 0..<4 where replay.tracker.phase != .arrived { replay.tick(pitched: self.isPitched) }
                self.fixedReplay = replay
                if replay.tracker.phase == .arrived { break }
            }
        }
        return true
    }

    func armFixedDeviation() { fixedReplay?.armBranch() }

    private func firstLaneApproach(_ route: BusRoute) -> LaneGuide? {
        route.sections.lazy.flatMap(\.maneuvers).compactMap(\.laneGuide).first { $0.isComplete }
    }

    private func prepareReplay(to target: Double, route: BusRoute) {
        var replay = TripTracker(route: tracker?.route ?? route, roadPath: tracker?.path)
        let path = replay.path
        var fix: LocationSample
        repeat {
            simulatorClock += 0.25
            fix = LocationSample(point: path.position(at: simulatorTravel), course: path.bearing(at: simulatorTravel),
                                 speed: 17, accuracy: 4, time: simulatorClock)
            replay.ingest(fix)
            if simulatorTravel >= target { break }
            simulatorTravel = min(target, simulatorTravel + 4.25)
        } while true
        sample = fix
        tracker = replay
    }

    func recenter() {
        following = true
        cameraRequest += 1
        if !isTracking && mode != .fixedLab && sample == nil { gps.start() }
    }

    func mapMovedByDriver() { following = false }

    func zoom(by steps: Int) {
        following = false
        zoomSteps += steps
    }

    func injectDeviation() {
        guard mode == .simulation, tracker?.phase == .onRoute else { return }
        simulatedDeviationTime = 6
        simulatedDeviation = true
        hasRecovered = false
    }

    func pauseVoice() {
        racheli.stop()
        voice.stopSpeaking(at: .immediate)
    }

    private func begin(_ route: BusRoute, mode: Mode) {
        endTrip()
        #if DEBUG
        legacyReplayPausedForTests = false
        #endif
        self.mode = mode
        verifiedExitIDs = localRoads.map.map { OfficialRoadMatch.verifiedExits(route, map: $0) } ?? []
        verifiedExitIDs.formUnion(route.sections.flatMap(\.maneuvers).filter {
            $0.id.hasPrefix("wzdf-") && $0.roundaboutExit != nil
        }.map(\.id))
        var path = localRoads.map.map { OfficialRoadMatch.build(route, map: $0) } ?? RoutePath(route.geometry)
        if route.id == "28085", let map = localRoads.map {
            for course in FixedCourse.allCases {
                guard let replay = try? FixedRouteReplay(course: course, map: map) else { continue }
                let band = course == .city ? 45_400.0...46_250.0 : 8_800.0...10_800.0
                path = path.aligned(to: replay.tracker.route.path, within: band) ?? path
            }
        }
        for turn in route.sections.lazy.flatMap(\.maneuvers) where turn.type == 26 {
            guard let vertices = turn.roadGeometry, vertices.count >= 2, vertices.allSatisfy(\.valid) else { continue }
            let ring = RoutePath(vertices)
            let lower = max(0, turn.meters - 15)
            let upper = min(path.length, turn.meters + ring.length + 25)
            path = path.aligned(to: ring, within: lower...upper) ?? path
        }
        var visualRoute = route
        exitBranch = nil
        if let map = localRoads.map, let exit = OfficialRoadMatch.road50Exit(route: route, map: map, path: path) {
            for section in visualRoute.sections.indices {
                if let index = visualRoute.sections[section].maneuvers.firstIndex(where: { $0.id == exit.id }) {
                    visualRoute.sections[section].maneuvers[index].meters = exit.meters
                }
            }
            path = exit.path
            exitBranch = (exit.id, exit.ramp)
        }
        tracker = TripTracker(route: visualRoute, roadPath: path, confirmStopDeparture: mode == .observation)
        sample = nil
        guidance = Guidance()
        speechCount = 0
        voiceUnavailable = false
        spokenVoice = nil
        following = true
        requestPending = false
        cameraRequest += 1
        isPitched = true
        resumeIdleTimer = UIApplication.shared.isIdleTimerDisabled
        if mode != .observation { UIApplication.shared.isIdleTimerDisabled = true }
    }

    private func endTrip() {
        if isTrip { UIApplication.shared.isIdleTimerDisabled = resumeIdleTimer }
        playback?.cancel()
        playback = nil
        locationWatchdog?.cancel()
        locationWatchdog = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        recovery = nil
        recoveryAlong = 0
        armedScenario = nil
        activeScenario = nil
        requestPending = false
        recoveryAttempt += 1
        tracker = nil
        fixedReplay = nil
        sample = nil
        locationIssue = nil
        gps.stop()
        fieldLog = nil
        pauseVoice()
    }

    private func tickSimulation() {
        guard let path = tracker?.path else { return }
        if simulatedDeviationTime > 0 {
            simulatedDeviationTime -= 0.25
            acceptSimulation(at: simulatorTravel, elapsed: 1, displaced: true)
            return
        }
        let stepCount = Int(replayRate)
        var useRecordedCadence = armedScenario != nil
        #if DEBUG
        // Playback used by the existing voice-file regression has a recorded timing baseline.
        useRecordedCadence = useRecordedCadence || ProcessInfo.processInfo.arguments.contains("-test-racheli")
        #endif
        for _ in 0..<stepCount {
            if let scenario = activeScenario {
                advanceRecoveryReplay(scenario)
            } else {
                guard let current = tracker else { break }
                // Recorded recovery keeps its capture timing. Free playback uses a variable-speed profile.
                let motion = useRecordedCadence
                    ? (meters: min(path.length, simulatorTravel + 4.25), speed: 17.0)
                    : simulationMotion.advance(from: simulatorTravel, path: path,
                                               stops: current.route.stops, maneuver: nextInstruction)
                simulatorTravel = motion.meters
                acceptSimulation(at: simulatorTravel, elapsed: 0.25, speed: motion.speed)
                if let scenario = armedScenario, simulatorTravel >= scenario.trigger { beginRecoveryReplay(scenario) }
            }
            if tracker?.phase == .arrived { break }
            // Yield a screen update at short turns even during accelerated playback.
            if let next = tracker?.nextManeuver, next.meters - simulatorTravel < 18 { break }
        }
    }

    private func beginRecoveryReplay(_ scenario: RecoveryScenario) {
        armedScenario = nil
        simulatedDeviation = true
        for _ in 0..<3 {
            simulatorClock += 0.25
            receive(LocationSample(point: scenario.plan.path.position(at: 0), course: nil,
                                   speed: 0, accuracy: 4, time: simulatorClock))
        }
        if tracker?.phase != .offRoute {
            simulatedDeviation = false
            return
        }
        activeScenario = scenario
        recovery = scenario.plan
        recoveryAlong = 0
    }

    private func advanceRecoveryReplay(_ scenario: RecoveryScenario) {
        let path = scenario.plan.path
        let meters = min(path.length, recoveryAlong + 4.25)
        recoveryAlong = meters
        simulatorClock += 0.25
        let course = path.bearing(at: meters)
        let location = LocationSample(point: path.position(at: meters), course: course,
                                      speed: 17, accuracy: 4, time: simulatorClock)
        sample = location
        if let turn = nextInstruction, let cue = guidance.cue(for: turn, at: meters, speed: 17) { speak(cue) }
        if meters == path.length {
            activeScenario = nil
            recovery = nil
            recoveryAlong = 0
            simulatorTravel = scenario.target
            acceptSimulation(at: simulatorTravel, elapsed: 0.25)
        }
    }

    private func acceptSimulation(at meters: Double, elapsed: Double, displaced: Bool = false, speed: Double = 17) {
        guard let path = tracker?.path else { return }
        simulatorClock += elapsed
        let actual = path.position(at: meters)
        let point = displaced ? Point(lat: actual.lat + 0.0011, lon: actual.lon) : actual
        receive(LocationSample(point: point, course: path.bearing(at: meters), speed: speed,
                               accuracy: 4, time: simulatorClock))
    }

    private func receiveGPS(_ sample: LocationSample) {
        guard mode != .simulation else { return }
        locationIssue = nil
        receive(sample)
        if !isTracking { gps.stop(); return }
        if tracker?.phase != .arrived && (mode != .observation || fieldLog != nil) {
            armLocationWatchdog()
        }
    }

    private func armLocationWatchdog() {
        locationWatchdog?.cancel()
        locationWatchdog = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.locationFailed("אות המיקום חלש")
        }
    }

    private func locationFailed(_ issue: String) {
        if mode == .simulation { return }
        locationIssue = issue
        trackerUnavailable()
        logObservation(nil, event: "locationUnavailable")
        recovery = nil
        pauseVoice()
    }

    private func receive(_ sample: LocationSample) {
        self.sample = sample
        guard var tracker else { return }
        let before = tracker.phase
        let visitsBefore = tracker.visits
        let arrivedStop = tracker.stopArrivalCode
        tracker.ingest(sample)
        self.tracker = tracker
        if mode == .observation {
            let event: String
            if tracker.visits > visitsBefore { event = tracker.phase == .arrived ? "terminalArrival" : "stopDeparture" }
            else if tracker.stopArrivalCode != arrivedStop { event = "stopArrival" }
            else { event = "fix" }
            logObservation(sample, event: event)
            saveCheckpoint(force: event != "fix")
            if tracker.phase == .arrived {
                gps.stop()
                locationWatchdog?.cancel()
            }
            return
        }
        if mode == .simulation { saveCheckpoint() }
        if tracker.phase == .onRoute && tracker.matched != nil {
            if simulatedDeviation && before == .offRoute {
                simulatedDeviation = false
                hasRecovered = true
            }
            if before == .offRoute || before == .missedStop {
                recovery = nil
                recoveryAlong = 0
                recoveryTask?.cancel()
                requestPending = false
                recoveryAttempt += 1
            }
            if tracker.nextManeuver?.id.hasPrefix("wzdf-") != true,
               let cue = guidance.cue(for: tracker, speed: max(0, sample.speed)) { speak(cue) }
        } else if before != tracker.phase, tracker.phase == .offRoute || tracker.phase == .missedStop {
            pauseVoice()
            if mode == .driving, let meters = tracker.recoveryTarget { requestRecovery(sample, meters: meters) }
        }
        if let recovery, let match = recovery.path.project(sample.point, from: max(0, recoveryAlong - 35),
                                                           to: recoveryAlong + 190, course: sample.course,
                                                           expected: recoveryAlong + max(0, sample.speed)) {
            if match.offset <= 27 {
                recoveryAlong = max(recoveryAlong, match.meters)
                if let turn = nextInstruction,
                   let cue = guidance.cue(for: turn, at: recoveryAlong, speed: max(0, sample.speed)) {
                    speak(cue)
                }
            }
            else if match.offset > 45 { self.recovery = nil; recoveryAlong = 0 }
        }
        if tracker.phase == .arrived {
            if mode == .driving { gps.stop() }
            locationWatchdog?.cancel()
            UIApplication.shared.isIdleTimerDisabled = resumeIdleTimer
        }
    }

    private func speak(_ cue: SpeechCue) {
        guard !isMuted else { return }
        pauseVoice()
        voiceUnavailable = false
        if let clips = racheli.catalog?.playlist(text: cue.text, parts: cue.recordingParts) {
            racheli.play(clips, onStart: { [weak self] in
                self?.spokenVoice = "הקלטת Racheli"
                self?.speechCount += 1
            }, onFailure: { [weak self] in self?.speakUsingSystem(cue) })
            return
        }
        speakUsingSystem(cue)
    }

    private func speakUsingSystem(_ cue: SpeechCue) {
        guard let selectedVoice = AVSpeechSynthesisVoice(language: cue.language) else {
            voiceUnavailable = true
            spokenVoice = nil
            return
        }
        voiceUnavailable = false
        let utterance = AVSpeechUtterance(string: cue.text)
        utterance.voice = selectedVoice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.91
        voice.speak(utterance)
        speechCount += 1
        spokenVoice = "קול iOS מסונתז"
    }

    private func requestRecovery(_ sample: LocationSample, meters: Double) {
        guard !requestPending, let tracker, let service = ValhallaRecovery.configured else { return }
        requestPending = true
        recoveryAttempt += 1
        let attempt = recoveryAttempt
        let target = tracker.path.position(at: meters)
        let targetBearing = tracker.path.bearing(at: meters)
        recoveryTask = Task { [weak self] in
            let plan = try? await service.plan(from: sample, target: target, bearing: targetBearing)
            guard let self, !Task.isCancelled, self.recoveryAttempt == attempt else { return }
            self.requestPending = false
            guard self.mode == .driving, self.tracker?.recoveryTarget == meters,
                  let current = self.sample, current.point.distance(to: sample.point) < 85 else { return }
            self.recovery = plan
            self.recoveryAlong = 0
        }
    }
}

@MainActor
private final class DeviceLocation: NSObject, @preconcurrency CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var active = false
    var onLocation: ((LocationSample) -> Void)?
    var onIssue: ((String) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = .automotiveNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start(background: Bool = false) {
        let permitsBackground = (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?
            .contains("location") == true
        manager.allowsBackgroundLocationUpdates = background && permitsBackground
        manager.showsBackgroundLocationIndicator = background && permitsBackground
        active = true
        updateAuthorization()
    }

    func stop() {
        active = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
    }

    private func updateAuthorization() {
        guard active else { return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            guard manager.accuracyAuthorization == .fullAccuracy else {
                onIssue?("יש להפעיל ״מיקום מדויק״ בהגדרות ה־iPhone.")
                return
            }
            manager.startUpdatingLocation()
        default: onIssue?("יש לאפשר גישה למיקום בהגדרות.")
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { updateAuthorization() }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard active else { return }
        for location in locations.suffix(4) where abs(location.timestamp.timeIntervalSinceNow) <= 8 {
            let bearing = location.course >= 0 && location.courseAccuracy >= 0 && location.courseAccuracy <= 38
                ? location.course : nil
            onLocation?(LocationSample(point: Point(lat: location.coordinate.latitude,
                                                   lon: location.coordinate.longitude),
                                       course: bearing, speed: location.speed, accuracy: location.horizontalAccuracy,
                                       time: location.timestamp.timeIntervalSince1970))
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if active { onIssue?("לא ניתן לאתר את האוטובוס כרגע.") }
    }
}
