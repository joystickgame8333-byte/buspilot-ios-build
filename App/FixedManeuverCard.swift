import SwiftUI

struct FixedManeuverCard: View {
    let replay: FixedRouteReplay

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(replay.course.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let next = replay.tracker.next {
                Label {
                    Text(instruction(next.maneuver))
                } icon: {
                    Image(systemName: icon(next.maneuver.kind))
                        .environment(\.layoutDirection, .leftToRight)
                }
                .font(.title3.bold())
                .accessibilityIdentifier("fixed-maneuver")
                if let street = next.maneuver.street { Text(street).font(.subheadline) }
                Text("בעוד \(Int(next.remaining.rounded())) מ׳").font(.headline.monospacedDigit())
                    .accessibilityIdentifier("fixed-maneuver-distance")
            }
            Text(status)
                .font(.footnote.weight(.medium))
                .accessibilityIdentifier("fixed-match-status")
            if replay.hasLaneMetadata {
                Text("נתוני נתיבים חלקיים · בחירת נתיב אינה מאומתת")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("fixed-unverified-lanes")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
    }

    private var status: String {
        switch replay.tracker.phase {
        case .acquiring: "סימולציה · מאתר מסלול"
        case .tracking: "סימולציה · על המסלול"
        case .uncertain: "סימולציה · מיקום לא ודאי"
        case .offRoute: "סימולציה · סטייה מהמסלול"
        case .arrived: "סימולציה · הושלם"
        }
    }

    private func instruction(_ maneuver: FixedManeuver) -> String {
        switch maneuver.kind {
        case .left: "פנה שמאלה"
        case .right: "פנה ימינה"
        case .junction: "המשך בצומת"
        case .enterRoundabout: "היכנס לכיכר"
        case .exitRoundabout: "צא מהכיכר"
        }
    }

    private func icon(_ kind: FixedManeuver.Kind) -> String {
        switch kind {
        case .left: "arrow.turn.up.left"
        case .right: "arrow.turn.up.right"
        case .junction: "arrow.up"
        case .enterRoundabout, .exitRoundabout: "arrow.clockwise"
        }
    }
}
