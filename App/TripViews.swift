import SwiftUI

struct ManeuverCard: View {
    let model: DriverModel

    var body: some View {
        HStack(alignment: .center, spacing: 13) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(Color(red: 0.83, green: 0.75, blue: 1))
                .frame(width: 50, height: 52)
                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                if let distance = model.instructionDistance {
                    Text(metric(distance)).font(.system(.title2, design: .rounded, weight: .black))
                        .monospacedDigit()
                }
                Text(headline)
                    .font(.system(model.nextInstruction == nil ? .headline : .subheadline, weight: .bold))
                    .lineLimit(2)
                    .accessibilityIdentifier("maneuver-text")
                if let exit = model.nextInstruction?.roundaboutExit {
                    Text("יציאה \(exit)")
                        .font(.subheadline.weight(.black))
                        .foregroundStyle(Palette.ink)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Palette.mint, in: Capsule())
                        .accessibilityIdentifier("roundabout-exit")
                }
                if let guide = model.laneGuide {
                    LaneStrip(guide: guide)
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
        if let turn = model.nextInstruction { return turn.displayInstruction }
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
        case 26, 27: return "arrow.trianglehead.clockwise.rotate.90"
        default: return "arrow.up"
        }
    }
}

private struct LaneStrip: View {
    let guide: LaneGuide

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(guide.lanes.enumerated()), id: \.offset) { index, lane in
                HStack(spacing: 1) {
                    ForEach(lane.indications, id: \.self) { indication in
                        Image(systemName: symbol(indication))
                    }
                }
                .font(.system(size: 15, weight: .bold))
                .padding(.horizontal, 5)
                .frame(minWidth: 27, minHeight: 32)
                .foregroundStyle(lane.active ? Palette.mint : .white.opacity(lane.valid ? 0.85 : 0.43))
                .background(.white.opacity(lane.active ? 0.16 : 0.06), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("נתיב \(index + 1) משמאל")
                .accessibilityValue(lane.active ? "מומלץ" : (lane.valid ? "אפשרי" : "אינו מוביל לפנייה"))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("הכוונת נתיבים")
        .accessibilityIdentifier("verified-lanes")
    }

    private func symbol(_ indication: String) -> String {
        if indication.contains("left") { return "arrow.turn.up.left" }
        if indication.contains("right") { return "arrow.turn.up.right" }
        if indication == "uturn" { return "arrow.uturn.left" }
        return "arrow.up"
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
                            Text("#\(stop.code) · \(metric(max(0, stop.meters - tracker.progress)))")
                                .font(.caption.weight(.medium)).monospacedDigit()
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
                    Menu {
                        ForEach([1.0, 4.0, 12.0], id: \.self) { rate in
                            Button("×\(Int(rate))") { model.replayRate = rate }
                        }
                    } label: {
                        Label("×\(Int(model.replayRate))", systemImage: "gauge.with.dots.needle.33percent")
                            .frame(minWidth: 54, minHeight: 34)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("simulation-rate")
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
