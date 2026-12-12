import SwiftUI

@main
struct BusPilotApp: App {
    var body: some Scene {
        WindowGroup {
            DriverScreen()
                .environment(\.layoutDirection, .rightToLeft)
                .environment(\.locale, Locale(identifier: "he_IL"))
        }
    }
}

private enum Panel: String, Identifiable {
    case search, stations, start, sources, componentLab, racheli, fixedCourse, mapLab, mapCities, diagnostics
    var id: String { rawValue }
}

struct DriverScreen: View {
    @State private var model = DriverModel()
    @State private var panel: Panel?
    @State private var selectedStop: Stop?
    @AppStorage("buspilot-favorites") private var favorites = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var drivingLayout: Bool {
        if let replay = model.fixedReplay { return replay.tracker.phase != .arrived }
        return model.isTracking && model.tracker?.phase != .arrived
    }

    var body: some View {
        ZStack {
            DriverMap(model: model) { selectedStop = $0 }
                .ignoresSafeArea()
                .accessibilityIdentifier("driver-map")
            VStack(spacing: drivingLayout ? 6 : 12) {
                header
                Spacer()
                if model.mapStatus == .failed { mapError }
                if model.localRoads.map == nil, let progress = model.localRoads.progress {
                    ProgressView(progress.stage.rawValue)
                        .padding(12).background(.regularMaterial, in: Capsule())
                } else if model.localRoads.map == nil, model.localRoads.error != nil {
                    Button { panel = .sources } label: {
                        Label("לא ניתן לפתוח את המפה המקומית", systemImage: "exclamationmark.triangle")
                            .font(.footnote.weight(.semibold))
                            .padding(10).background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                if let issue = model.locationIssue {
                    Label(issue, systemImage: "location.slash")
                        .font(.footnote.weight(.semibold))
                        .padding(10)
                        .background(.regularMaterial, in: Capsule())
                }
                if model.isTrip && model.voiceUnavailable && !model.isMuted {
                    Label("קול עברי לא זמין במכשיר", systemImage: "speaker.slash")
                        .font(.footnote.weight(.semibold))
                        .padding(10)
                        .background(.regularMaterial, in: Capsule())
                }
                controls
                footer
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 7)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.26), value: drivingLayout)
        .preferredColorScheme(model.isNight ? .dark : .light)
        .sheet(item: $panel) { item in
            NavigationStack {
                Group {
                    switch item {
                    case .search:
                        RouteSearch(routes: model.routes, favorites: $favorites) { route in
                            model.showRoute(route)
                            panel = nil
                        }
                    case .stations:
                        if let route = model.route {
                            StationList(route: route, visited: model.tracker?.visits ?? 0)
                        }
                    case .start:
                        if let route = model.route { startOptions(route) }
                    case .sources:
                        sources
                    case .componentLab:
                        ComponentLabScreen(reference: model.routes.first(where: { $0.id == "28085" })?.geometry ?? [])
                    case .mapCities:
                        MapCities { point in
                            panel = nil
                            model.showCity(point)
                        }
                    case .diagnostics:
                        List {
                            Button("מעבדת מסלול קבוע") { panel = .fixedCourse }
                            Button("מעבדת תצוגת מפה") { panel = .mapLab }
                            Button("מעבדת רכיבים") { panel = .componentLab }
                            Button("כלי Racheli") { panel = .racheli }
                            if let url = model.latestFieldLog {
                                ShareLink(item: url) { Text("שיתוף יומן בדיקת GPS") }
                            }
                        }
                        .navigationTitle("כלי בדיקה")
                    case .mapLab:
                        StandaloneMapLab(roads: model.localRoads.map)
                    case .racheli:
                        RacheliScreen(voice: model.racheli)
                    case .fixedCourse:
                        List {
                            ForEach(FixedCourse.allCases) { course in
                                Button(course.title) {
                                    if model.startFixedReplay(course) { panel = nil }
                                }
                                .accessibilityIdentifier("fixed-course-\(course.rawValue)")
                            }
                            if let error = model.fixedError {
                                Label(error, systemImage: "exclamationmark.triangle")
                                    .accessibilityIdentifier("fixed-map-unavailable")
                            }
                            Text("סימולציה מקומית · נהיגה חיה חסומה")
                                .foregroundStyle(.secondary)
                        }
                        .navigationTitle("מעבדת מסלול קבוע")
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("סגירה") { panel = nil }
                    }
                }
            }
            .tint(Palette.teal)
            .presentationDragIndicator(.visible)
            .presentationDetents(item == .start || item == .sources ? [.medium, .large] : [.large])
        }
        .sheet(item: $selectedStop) { stop in
            NavigationStack {
                StationDetail(stop: stop, visited: stop.sequence <= (model.tracker?.visits ?? 0))
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("סגירה") { selectedStop = nil }
                        }
                    }
            }
            .tint(Palette.teal)
            .presentationDetents([.medium])
        }
        .task { await model.racheli.load() }
        .task { await model.localRoads.load(corridor: model.localMapBounds) }
        .onChange(of: model.isMuted) { _, muted in if muted { model.pauseVoice() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                model.pauseVoice()
                model.saveCheckpoint(force: true)
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        if let replay = model.fixedReplay {
            FixedManeuverCard(replay: replay)
        } else if model.mode == .observation {
            FieldStatusCard(model: model)
        } else if model.isTrip {
            ManeuverCard(model: model)
        } else if model.mode == .preview, let route = model.route {
            HStack(spacing: 12) {
                LineBadge(number: route.number)
                VStack(alignment: .leading, spacing: 4) {
                    Text("לכיוון \(route.destination)").font(.headline)
                    Text(route.agency).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button { model.showBrowse() } label: {
                    Image(systemName: "xmark").font(.headline)
                        .frame(width: 44, height: 44)
                        .background(.quaternary, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("סגירת תצוגת הקו")
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 23))
        } else {
            Button {
                panel = .search
            } label: {
                HStack(spacing: 13) {
                    Image(systemName: "bus.fill")
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 46)
                        .background(Palette.teal, in: RoundedRectangle(cornerRadius: 15))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("מסלול האוטובוס").font(.title3.weight(.bold))
                        Text("חיפוש לפי מספר קו").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "magnifyingglass").font(.title3)
                        .foregroundStyle(Palette.teal)
                        .padding(.horizontal, 6)
                }
                .padding(11)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("open-search")
            if let saved = model.checkpoint, let route = model.routes.first(where: saved.matches) {
                Button {
                    model.resumeTrip()
                } label: {
                    Label(saved.kind == .observation ? "המשך בדיקת GPS · קו \(route.number)" :
                            "המשך סימולציה · קו \(route.number)", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("resume-trip")
            }
            #if DEBUG
            if let route = model.routes.first(where: { $0.id == "28085" }) {
                Button("בדיקת נתיבים בירושלים") {
                    model.showRoute(route)
                    model.startSimulation(.laneApproach)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("direct-jerusalem-lanes")
            }
            #endif
        }
    }

    private var controls: some View {
        HStack(alignment: .bottom) {
            VStack(spacing: 8) {
                Menu {
                    if !model.isTracking {
                        Button("כלי בדיקה", systemImage: "wrench.and.screwdriver") { panel = .diagnostics }
                    }
                    #if DEBUG
                    if !model.isTracking {
                        Button("מעבדת מסלול קבוע", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                            panel = .fixedCourse
                        }
                        .accessibilityIdentifier("open-fixed-lab")
                    }
                    Button("מעבדת תצוגת מפה", systemImage: "map") { panel = .mapLab }
                    #endif
                    Button("ערים וכיסוי מפה", systemImage: "mappin.and.ellipse") { panel = .mapCities }
                    Button(model.isNight ? "תצוגת יום" : "תצוגת לילה", systemImage: model.isNight ? "sun.max" : "moon") {
                        model.mapStatus = .loading
                        model.isNight.toggle()
                    }
                    .accessibilityIdentifier("map-theme")
                    Button(model.isPitched ? "תצוגה דו־ממדית" : "תצוגה תלת־ממדית", systemImage: "cube") {
                        model.isPitched.toggle()
                    }
                    .accessibilityIdentifier("map-pitch")
                    Button("הגדלת המפה", systemImage: "plus.magnifyingglass") { model.zoom(by: 1) }
                        .accessibilityIdentifier("map-zoom-in")
                    Button("הקטנת המפה", systemImage: "minus.magnifyingglass") { model.zoom(by: -1) }
                        .accessibilityIdentifier("map-zoom-out")
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("תצוגת המפה")
                .accessibilityValue(model.mapStatus == .ready ? "המפה נטענה" : "המפה בטעינה")
                .accessibilityIdentifier("map-display")
                if !drivingLayout || !model.following {
                    roundButton(model.mode != .preview
                                ? (model.following ? "location.fill" : "location")
                                : "arrow.up.left.and.arrow.down.right",
                                label: model.mode == .preview ? "הצגת המסלול המלא" : "מעקב אחר המיקום", id: "recenter") {
                        if model.mode == .preview { model.showRoute() }
                        else { model.recenter() }
                    }
                    .accessibilityValue(model.following ? "במעקב" : "תצוגה חופשית")
                    .transition(.opacity)
                }
            }
            Spacer()
            SpeedDial(speed: model.speedKPH)
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let replay = model.fixedReplay {
            HStack {
                Menu {
                    Button(model.fixedPaused ? "המשך" : "השהיה", systemImage: model.fixedPaused ? "play.fill" : "pause.fill") {
                        model.fixedPaused.toggle()
                    }
                    .accessibilityIdentifier("pause-fixed-replay")
                    if replay.canArmBranch {
                        Button("בדיקת סטייה", systemImage: "arrow.triangle.branch") { model.armFixedDeviation() }
                            .accessibilityIdentifier("fixed-deviation")
                    }
                } label: {
                    Label("סימולציה", systemImage: "ellipsis.circle")
                        .frame(minHeight: 32)
                }
                .accessibilityIdentifier("fixed-replay-options")
                Spacer()
                Button("סיום", systemImage: "stop.fill") { model.showBrowse() }
                    .accessibilityIdentifier("close-fixed-replay")
            }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.bordered)
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        } else if model.mode == .observation {
            FieldStatusFooter(model: model, finish: model.finishTrip)
        } else if model.isTrip {
            TripFooter(model: model, stations: { panel = .stations }, close: model.finishTrip)
        } else if model.mode == .preview, let route = model.route {
            VStack(alignment: .leading, spacing: 13) {
                RouteSummary(route: route)
                if !route.allowsLiveNavigation {
                    Label("הקו הסגול מציג את המסלול · ההנחיות חלקיות", systemImage: "line.diagonal")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Button { panel = .start } label: {
                        Label("התחלת נסיעה", systemImage: "location.fill")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(PrimaryButton())
                    .accessibilityIdentifier("start-options")
                    Button { panel = .stations } label: {
                        Label("תחנות", systemImage: "list.number")
                            .font(.subheadline.weight(.semibold))
                            .frame(minHeight: 44)
                            .padding(.horizontal, 10)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("stations")
                }
            }
            .padding(15)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        }
        if !drivingLayout { HStack {
            Button { panel = .sources } label: {
                Text("מפת WZDF מקומית")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("מקורות המפה והמסלול")
            .accessibilityValue(model.mapStatus == .ready ? "המפה נטענה" : "המפה בטעינה")
            .accessibilityIdentifier("map-sources")
            #if DEBUG
            if model.mode == .browse {
                Spacer()
                Button { panel = .racheli } label: {
                    Label("Racheli", systemImage: "speaker.wave.2")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("קול Racheli")
                .accessibilityIdentifier("open-racheli")
                Button { panel = .componentLab } label: {
                    Label("מעבדה", systemImage: "testtube.2")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("open-component-lab")
            }
            #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var mapError: some View {
        HStack {
            Label("לא ניתן לטעון את המפה", systemImage: "wifi.slash").font(.footnote)
            Button("טעינה מחדש") {
                model.mapStatus = .loading
                model.mapReload += 1
            }
            .font(.footnote.bold())
        }
        .padding(10)
        .background(.regularMaterial, in: Capsule())
    }

    private func startOptions(_ route: BusRoute) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("קו \(route.number) · לכיוון \(route.destination)", systemImage: "bus.fill").font(.headline)
                if model.canStartLive {
                    Button {
                        panel = nil
                        model.startLive()
                    } label: {
                        Label("ניווט לפי מיקום המכשיר", systemImage: "location.fill")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(PrimaryButton())
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("ניווט בזמן אמת אינו זמין", systemImage: "exclamationmark.shield")
                            .font(.headline)
                            .accessibilityIdentifier("live-blocked")
                        Text(route.audit.reason).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
                }
                Button {
                    panel = nil
                    model.startSimulation()
                } label: {
                    Label("הפעלת סימולציה", systemImage: "play.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(PrimaryButton())
                .accessibilityIdentifier("start-simulation")
                Button {
                    panel = nil
                    model.startObservation()
                } label: {
                    Label("התחלת בדיקת GPS פסיבית", systemImage: "location.viewfinder")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("start-field-observation")
                Text("הבדיקה מתעדת מיקום ביומן מקומי, גם כשהמסך נעול אם הותרה גישה. אין הנחיות נהיגה במצב זה.")
                    .font(.footnote).foregroundStyle(.secondary)
                if model.hasRecoveryScenario {
                    Button {
                        panel = nil
                        model.startSimulation(.recordedRecovery)
                    } label: {
                        Label("סימולציית חזרה למסלול", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("start-recovery-simulation")
                }
                if route.sections.contains(where: { $0.maneuvers.contains(where: { [20, 21].contains($0.type) }) }) {
                    Button("בדיקת יציאה מהכביש") {
                        panel = nil
                        model.startSimulation(.highwayExit)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("start-highway-exit")
                }
                if model.hasLaneScenario {
                    Button {
                        panel = nil
                        model.startSimulation(.laneApproach)
                    } label: {
                        Label("בדיקת הכוונת נתיבים", systemImage: "arrow.triangle.branch")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("start-lane-simulation")
                }
                Text("הסימולציה משתמשת בתוואי הרשמי. הנחיות מושמעות רק בקטעים שעברו אימות מול רשת הכבישים.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(22)
        }
        .navigationTitle("התחלת נסיעה")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var sources: some View {
        MapSourceControls(store: model.localRoads, bounds: model.localMapBounds, route: model.route)
    }

    private func roundButton(_ symbol: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 48, height: 48)
                .background(.regularMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

enum Palette {
    static let teal = Color(red: 0.03, green: 0.40, blue: 0.36)
    static let ink = Color(red: 0.05, green: 0.16, blue: 0.20)
    static let mint = Color(red: 0.38, green: 0.91, blue: 0.72)
}

struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.bold))
            .padding(.horizontal, 10)
            .foregroundStyle(.white)
            .background(Palette.teal.opacity(configuration.isPressed ? 0.78 : 1),
                        in: RoundedRectangle(cornerRadius: 14))
    }
}

struct LineBadge: View {
    let number: String
    var body: some View {
        Text(number).font(.system(.title2, design: .rounded, weight: .black))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(minWidth: 60, minHeight: 45)
            .background(Palette.teal, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct SpeedDial: View {
    let speed: Int?
    var body: some View {
        VStack(spacing: 0) {
            Text(speed.map(String.init) ?? "–").font(.system(size: 24, weight: .heavy, design: .rounded))
                .monospacedDigit()
            Text("קמ״ש").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
        }
        .frame(width: 62, height: 62)
        .background(.regularMaterial, in: Circle())
        .overlay(Circle().strokeBorder(Palette.teal.opacity(0.5), lineWidth: 2))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("speed")
    }
}
