import SwiftUI

struct FieldStatusCard: View {
    let model: DriverModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("בדיקת GPS פסיבית", systemImage: "location.viewfinder").font(.headline)
                .accessibilityIdentifier("field-mode-status")
            Text(status).font(.subheadline.weight(.medium))
            if let fix = model.sample, fix.accuracy >= 0 {
                Text("דיוק מדווח: \(Int(fix.accuracy.rounded())) מ׳").font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .foregroundStyle(.white)
        .background(Palette.ink, in: RoundedRectangle(cornerRadius: 22))
    }

    private var status: String {
        switch model.tracker?.phase {
        case .onRoute: return model.tracker?.matched == nil ? "בודק התאמה למסלול" : "המיקום תואם לתוואי"
        case .offRoute: return "זוהתה סטייה מהתוואי"
        case .missedStop: return "התחנה הבאה לא נקלטה"
        case .arrived: return "הבדיקה הגיעה לסוף המסלול"
        case .inaccurate: return "ממתין לאות מיקום מדויק"
        default: return "ממתין להתאמה סמוך לתחנת המוצא"
        }
    }
}

struct FieldStatusFooter: View {
    let model: DriverModel
    let finish: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let tracker = model.tracker {
                if let stop = tracker.nextStop {
                    Text(stop.name).font(.headline)
                    if tracker.matched != nil {
                        Text("מרחק לאורך הקו: \(Int(max(0, stop.meters - tracker.progress).rounded())) מ׳")
                    }
                }
                Text("תחנות שנקלטו: \(tracker.visits)/\(tracker.route.stops.count)")
            }
            HStack {
                if let url = model.latestFieldLog {
                    ShareLink(item: url) { Label("שיתוף יומן", systemImage: "square.and.arrow.up") }
                }
                Spacer()
                Button("סיום בדיקה", systemImage: "stop.fill", action: finish)
                    .accessibilityIdentifier("finish-field-observation")
            }
            .buttonStyle(.bordered)
        }
        .font(.subheadline)
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}
