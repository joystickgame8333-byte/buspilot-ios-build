import SwiftUI

struct ManeuverCard: View {
    let model: DriverModel

    var body: some View {
        VStack(spacing: 5) {
            maneuver
            if let second = model.secondInstruction {
                Text("ואז · \(second.compactInstruction)")
                    .font(.caption.weight(.semibold)).lineLimit(1)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .accessibilityIdentifier("second-maneuver")
            }
            if let guide = model.laneGuide {
                LaneStrip(guide: guide)
            } else if let count = model.currentLaneCount {
                HStack(spacing: 10) {
                    HStack(spacing: 3) {
                        ForEach(0..<count, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.50))
                                .frame(width: 6, height: 19)
                        }
                    }
                    .accessibilityHidden(true)
                    Text("\(count) נתיבים").font(.subheadline.bold())
                    Spacer(minLength: 0)
                    Text("מספר נתיבים בלבד · אין המלצה").font(.caption)
                }
                .lineLimit(1).minimumScaleFactor(0.8)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .foregroundStyle(.white)
                .background(Palette.ink, in: RoundedRectangle(cornerRadius: 13))
                .accessibilityIdentifier("segment-lane-count")
            } else if let turn = model.nextInstruction, [10, 15].contains(turn.type),
                      let meters = model.instructionDistance, meters <= 210, turn.roadTitle != nil {
                Label(turn.type == 10 ? "פנייה ימינה" : "פנייה שמאלה",
                      systemImage: turn.type == 10 ? "arrow.turn.up.right" : "arrow.turn.up.left")
                    .environment(\.layoutDirection, .leftToRight)
                    .font(.headline.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .foregroundStyle(.white)
                    .background(Color(red: 0.32, green: 0.15, blue: 0.59), in: RoundedRectangle(cornerRadius: 13))
            } else if let turn = model.nextInstruction, [20, 21].contains(turn.type),
                      let distance = model.instructionDistance, distance <= 3000 {
                let right = turn.type == 20
                HStack {
                    Image(systemName: right ? "arrow.up.right" : "arrow.up.left")
                        .environment(\.layoutDirection, .leftToRight)
                    Text(right ? "היציאה מימין" : "היציאה משמאל").bold()
                    Spacer()
                    Text("אין מידע מאומת על נתיבים").font(.caption)
                }
                .foregroundStyle(.white)
                .padding(10)
                .background(Color(red: 0.30, green: 0.17, blue: 0.51), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityIdentifier("exit-side")
            }
        }
    }

    private var maneuver: some View {
        HStack(alignment: .center, spacing: 13) {
            Group {
                if let sketch = RoundaboutSketch(model: model) {
                    sketch.frame(width: 78, height: 78)
                } else {
                    Image(systemName: symbol).frame(width: 50, height: 52)
                }
            }
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(Color(red: 0.83, green: 0.75, blue: 1))
                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                if let distance = model.instructionDistance {
                    Text(distance < 5 ? "כעת" : metric(distance)).font(.system(.title2, design: .rounded, weight: .black))
                        .monospacedDigit()
                }
                Text(model.nextInstruction?.roadTitle ?? headline)
                    .font(.system(model.nextInstruction?.roadTitle == nil ? .headline : .title2, weight: .bold))
                    .foregroundStyle(model.nextInstruction?.roadTitle == nil ? Color.white : Color.cyan)
                    .minimumScaleFactor(0.78)
                    .accessibilityLabel(headline)
                    .lineLimit(2)
                    .accessibilityIdentifier("maneuver-text")
                if let turn = model.nextInstruction, turn.roadTitle != nil,
                   ![10, 15].contains(turn.type) || (model.instructionDistance ?? 0) > 210 || model.laneGuide != nil || model.currentLaneCount != nil {
                    Text(turn.compactInstruction.components(separatedBy: " אל ").first ?? headline)
                        .font(.subheadline.weight(.medium)).lineLimit(1)
                }
                if let turn = model.nextInstruction, turn.type == 26,
                   turn.roundaboutExit == nil || !model.verifiedExitIDs.contains(turn.id) {
                    Text("מספר היציאה לא אומת").font(.caption.weight(.medium))
                }
                if let turn = model.nextInstruction, model.verifiedExitIDs.contains(turn.id), let exit = turn.roundaboutExit {
                    Text("יציאה \(exit)")
                        .font(.subheadline.weight(.black))
                        .foregroundStyle(Palette.ink)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Palette.mint, in: Capsule())
                        .accessibilityIdentifier("roundabout-exit")
                }
                if model.mode == .simulation {
                    Text("סימולציה").font(.caption2.weight(.semibold)).foregroundStyle(Palette.mint)
                        .accessibilityIdentifier("simulation-status")
                }
                if model.recovery != nil {
                    Text("חזרה למסלול הקו").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
                        .accessibilityIdentifier("recovery-route")
                }
            }
            Spacer(minLength: 0)
        }
        .padding(11)
        .foregroundStyle(.white)
        .background(Palette.ink, in: RoundedRectangle(cornerRadius: 24))
    }

    private var headline: String {
        if let turn = model.nextInstruction { return turn.compactInstruction }
        switch model.tracker?.phase {
        case .arrived: return "הגעת לתחנה הסופית"
        case .offRoute: return "חרגת ממסלול הקו"
        case .missedStop: return "יש לחזור לתחנה שהוחמצה"
        case .waitingForStart: return "יש להגיע לתחנת המוצא"
        case .inaccurate: return "ממתין למיקום מדויק"
        case .onRoute:
            if model.tracker?.activeSection == nil && model.recovery == nil { return "אין הנחיות מאומתות בקטע זה" }
            return model.recovery == nil ? "המשך במסלול הקו" : "חזרה למסלול"
        default: return "ממתין למיקום"
        }
    }

    private var symbol: String {
        guard let turn = model.nextInstruction else {
            switch model.tracker?.phase {
            case .arrived: return "flag.checkered"
            case .offRoute, .missedStop: return "exclamationmark.triangle.fill"
            default: return "location.north.line.fill"
            }
        }
        switch turn.type {
        case 9, 10, 11, 18, 20, 23: return "arrow.turn.up.right"
        case 14, 15, 16, 19, 21, 24: return "arrow.turn.up.left"
        case 12: return "arrow.uturn.right"
        case 13: return "arrow.uturn.left"
        case 26, 27: return "arrow.counterclockwise.circle"
        default: return "arrow.up"
        }
    }
}

struct LaneStrip: View {
    let guide: LaneGuide

    var body: some View {
        VStack(spacing: 4) {
            let indexes = guide.lanes.indices
            ForEach(Array(stride(from: 0, to: indexes.count, by: 6)), id: \.self) { start in
                HStack(spacing: 4) {
                    ForEach(start..<min(start + 6, indexes.count), id: \.self) { index in
                        laneCell(guide.lanes[index], index: index)
                    }
                }
            }
        }
        .padding(6)
        .background(Palette.ink, in: RoundedRectangle(cornerRadius: 15))
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("הכוונת נתיבים, \(guide.lanes.count) נתיבים")
        .accessibilityIdentifier("verified-lanes")
    }

    private func laneCell(_ lane: LaneGuide.Lane, index: Int) -> some View {
        let eligible = lane.valid
        let tint = eligible ? Color(red: 0.85, green: 0.75, blue: 1) : Color(white: 0.71)
        return HStack(spacing: 2) {
            ForEach(Array(lane.indications.enumerated()), id: \.offset) { _, direction in
                Image(systemName: directionInfo(direction).icon)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 15, maxHeight: 16)
            }
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, minHeight: 36)
        .foregroundStyle(tint)
        .background(eligible ? Color(red: 0.31, green: 0.16, blue: 0.59) : .white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("נתיב \(index + 1) משמאל")
        .accessibilityValue((lane.active ? "מומלץ" : (eligible ? "אפשרי" : "אינו מוביל לפנייה")))
        .accessibilityHint(lane.indications.map { directionInfo($0).label }.joined(separator: ", "))
    }

    private func directionInfo(_ indication: String) -> (icon: String, label: String) {
        switch indication {
        case "left", "sharp left": ("arrow.turn.up.left", "שמאלה")
        case "right", "sharp right": ("arrow.turn.up.right", "ימינה")
        case "slight left": ("arrow.up.left", "מעט שמאלה")
        case "slight right": ("arrow.up.right", "מעט ימינה")
        case "uturn": ("arrow.uturn.left", "פרסה")
        default: ("arrow.up", "ישר")
        }
    }
}

struct TripFooter: View {
    @Bindable var model: DriverModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var expanded = false
    let stations: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Button(action: stations) {
                    Image(systemName: "bus.fill").font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 44)
                        .background(Palette.teal, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("רשימת תחנות")
                .accessibilityIdentifier("stations")
                VStack(alignment: .leading, spacing: 1) {
                    if let stop = model.tracker?.nextStop {
                        Text(stop.name).font(.subheadline.weight(.bold)).lineLimit(1)
                        if let tracker = model.tracker {
                            let distance = max(0, stop.meters - tracker.progress)
                            Text("\(min(tracker.visits + 1, tracker.route.stops.count))/\(tracker.route.stops.count) · #\(stop.code) · \(metric(distance))")
                                .font(.caption.weight(.medium)).monospacedDigit()
                                .foregroundStyle(distance < 50 ? Palette.teal : Color.primary)
                                .accessibilityIdentifier("next-stop")
                        }
                    } else { Text("סוף המסלול").font(.subheadline.weight(.bold)) }
                }
                Spacer(minLength: 2)
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "ellipsis")
                        .font(.title3.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "סגירת פרטי הנסיעה" : "פרטי הנסיעה")
                .accessibilityIdentifier("trip-options")
                Button(action: close) {
                    Image(systemName: "stop.fill").font(.headline)
                        .foregroundStyle(.red)
                        .frame(width: 44, height: 44)
                        .background(.quaternary, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("סיום הנסיעה")
                .accessibilityIdentifier("end-trip")
            }
            if let tracker = model.tracker, tracker.phase != .arrived {
                HStack(spacing: 6) {
                    if let stop = tracker.nextStop, stop.meters - tracker.progress < 50 {
                        Label(abs(stop.meters - tracker.progress) <= 1 && (model.sample?.speed ?? 1) < 0.5 ? "בתחנה" : "מתקרבים לתחנה", systemImage: "bell.badge")
                            .foregroundStyle(Palette.teal)
                            .accessibilityIdentifier("station-approach")
                    }
                    Spacer(minLength: 0)
                    Text(metric(tracker.remainingMeters))
                    Text("· \(Int(ceil(tracker.route.scheduledTimeRemaining(at: tracker.progress) / 60))) דק׳ לפי הלו״ז")
                }
                .font(.caption2.weight(.semibold)).padding(.horizontal, 4)
            }
            if expanded {
                details
                    .transition(.opacity)
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 19))
        .onChange(of: model.tracker?.phase) { _, phase in
            if phase == .arrived { withAnimation(.easeInOut(duration: 0.2)) { expanded = true } }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let tracker = model.tracker {
                ProgressView(value: tracker.progress, total: max(tracker.path.length, 1))
                    .tint(Palette.teal)
                    .accessibilityIdentifier("trip-progress")
                HStack(spacing: 10) {
                    Label("\(tracker.visits) / \(tracker.route.stops.count)", systemImage: "checklist")
                        .accessibilityIdentifier("visited-progress")
                    Spacer(minLength: 0)
                    Text(metric(tracker.remainingMeters))
                    Text("\(Int(ceil(tracker.route.scheduledTimeRemaining(at: tracker.progress) / 60))) דק׳ לפי הלו״ז")
                        .foregroundStyle(.secondary)
                }
                .font(.caption.weight(.semibold)).monospacedDigit()
            }
            if let source = model.spokenVoice, !model.isMuted {
                Label(source, systemImage: "speaker.wave.2")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(source)
                    .accessibilityIdentifier("guidance-voice-source")
            }
            Button(model.isMuted ? "הפעלת קול" : "השתקת קול",
                   systemImage: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                model.isMuted.toggle()
            }
            .font(.caption)
            .accessibilityIdentifier("mute-voice")
            if model.mode == .simulation {
                HStack(spacing: 10) {
                    ForEach([1.0, 4.0, 12.0], id: \.self) { rate in
                        Button("×\(Int(rate))") { model.replayRate = rate }
                            .fontWeight(model.replayRate == rate ? .bold : .regular)
                            .frame(minHeight: 32)
                            .accessibilityAddTraits(model.replayRate == rate ? .isSelected : [])
                    }
                    Spacer(minLength: 0)
                    if model.hasRecovered {
                        Label("המעקב חודש", systemImage: "checkmark")
                            .accessibilityIdentifier("simulation-recovered")
                    }
                    Button("בדיקת סטייה") { model.injectDeviation() }
                        .disabled(model.simulatedDeviation || model.tracker?.phase != .onRoute)
                        .accessibilityIdentifier("simulate-deviation")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(colorScheme == .dark ? Palette.mint : Palette.teal)
                if let route = model.route {
                    Menu("דילוג בסימולציה", systemImage: "forward.end") {
                        if let band = route.laneInventory?.bands.first(where: { $0.count >= 4 && $0.end - $0.start >= 65 }) {
                            Button("בדיקת מספר נתיבים · \(band.count)") {
                                model.startSimulation(jumpTo: band.start + 2)
                            }
                        }
                        if let ring = route.sections.flatMap(\.maneuvers).first(where: { $0.circleGeometry != nil }) {
                            Button("בדיקת כיכר") { model.startSimulation(jumpTo: max(0, ring.meters - 140)) }
                        }
                        Menu("תחנות") {
                            ForEach(route.stops) { stop in
                                Button("\(stop.sequence) · \(stop.name)") {
                                    model.startSimulation(jumpTo: max(0, stop.meters - 80))
                                }
                            }
                        }
                        let maneuvers = route.sections.flatMap(\.maneuvers)
                        if !maneuvers.isEmpty {
                            Menu("תמרונים") {
                                ForEach(maneuvers) { turn in
                                    Button("\(metric(turn.meters)) · \(turn.compactInstruction)") {
                                        model.startSimulation(jumpTo: max(0, turn.meters - 105))
                                    }
                                }
                            }
                        }
                    }
                    .font(.caption)
                    .accessibilityIdentifier("simulation-jump")
                }
                if ProcessInfo.processInfo.arguments.contains("-ui-testing") {
                    Text("הנחיות קוליות \(model.speechCount)")
                        .font(.caption2)
                        .accessibilityIdentifier("speech-count")
                }
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-pause-legacy-replay-for-ui-test") {
                    Button(model.legacyReplayPausedForTests ? "המשך בדיקה" : "השהיית בדיקה") {
                        model.legacyReplayPausedForTests.toggle()
                    }
                    .font(.caption2)
                    .accessibilityIdentifier("pause-legacy-replay-for-ui-test")
                }
                #endif
            }
        }
    }
}

private func metric(_ meters: Double) -> String {
    if meters < 1000 { return "\(Int(meters.rounded())) מ׳" }
    return "\((meters / 1000).formatted(.number.precision(.fractionLength(1)))) ק״מ"
}

// Draw only the mapped ring and the selected route, never inferred arms or lane arrows.
@MainActor
private struct RoundaboutSketch: View {
    let circle: [Point]
    let route: [Point]
    let heading: Double

    init?(model: DriverModel) {
        guard model.mode == .simulation, model.recovery == nil, let tracker = model.tracker,
              let turn = model.nextInstruction, turn.type == 26 || turn.type == 27,
              let cues = tracker.activeSection?.maneuvers,
              let i = cues.firstIndex(where: { $0.id == turn.id }) else { return nil }
        let index = turn.type == 26 ? i : i - 1
        guard index >= 0, index + 1 < cues.count else { return nil }
        let entry = cues[index], exit = cues[index+1]
        guard entry.type == 26, exit.type == 27, exit.meters > entry.meters,
              let loop = entry.circleGeometry, let arc = entry.roadGeometry,
              loop.count >= 4, loop.first == loop.last, arc.count >= 2,
              loop.starts(with: arc), loop.allSatisfy({ $0.valid }),
              let first = arc.first, let last = arc.last else { return nil }
        let approach = tracker.path.position(at: max(0,entry.meters - 18))
        let departure = tracker.path.position(at: min(tracker.path.length,exit.meters + 18))
        guard approach.distance(to: first) > 6, last.distance(to: departure) > 6 else { return nil }
        circle = loop
        route = [approach] + arc + [departure]
        heading = approach.bearing(to: first)
    }

    var body: some View {
        Canvas { context, size in
            let origin = circle[0]
            func project(_ p: Point) -> CGPoint {
                let a = (origin.bearing(to: p) - heading) * Double.pi / 180
                let d = origin.distance(to: p)
                return CGPoint(x: d * sin(a), y: -d * cos(a))
            }
            let all = (circle + route).map(project)
            let bounds = all.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
            let scale = (min(size.width,size.height) - 18) / max(1,max(bounds.width,bounds.height))
            func screen(_ p: Point) -> CGPoint {
                let q = project(p)
                return CGPoint(x: size.width/2 + (q.x-bounds.midX)*scale,
                               y: size.height/2 + (q.y-bounds.midY)*scale)
            }
            var loop = Path()
            loop.addLines(circle.map(screen))
            context.stroke(loop, with: .color(.white.opacity(0.45)), lineWidth: 3)
            let points = route.map(screen)
            var line = Path()
            line.addLines(points)
            let tip = points[points.count-1], back = points[points.count-2]
            let a = atan2(tip.y-back.y,tip.x-back.x)
            for offset: CGFloat in [-0.62,0.62] {
                line.move(to: tip)
                line.addLine(to: CGPoint(x: tip.x-7*cos(a+offset), y: tip.y-7*sin(a+offset)))
            }
            context.stroke(line, with: .color(.cyan), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        }
        .accessibilityIdentifier("mapped-roundabout")
    }
}
