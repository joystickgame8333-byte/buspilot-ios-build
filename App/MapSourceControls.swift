import SwiftUI
import UniformTypeIdentifiers

struct MapSourceControls: View {
    let store: LocalRoadMaps
    let bounds: WZDFBounds?
    let route: BusRoute?
    @State private var picker = false
    @State private var awaitingSelection = false

    private var fileTypes: [UTType] {
        let names = ["db", "sqlite", "sqlite3"].compactMap { UTType(filenameExtension: $0, conformingTo: .data) }
        return names + [.zip, .data]
    }

    var body: some View {
        List {
            mapSection
            if let route {
                Link("GTFS · משרד התחבורה", destination: route.source)
                Text("תאריך נתוני הקו \(route.feedDate)")
                Text("בדיקת ההנחיות \(route.audit.checkedAt) · \(route.audit.engine)")
            }
        }
        .navigationTitle("מקורות הנתונים")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picker, allowedContentTypes: fileTypes, allowsMultipleSelection: false) { result in
            awaitingSelection = false
            guard let bounds else { return }
            store.received(result.flatMap { urls in
                urls.first.map(Result.success) ?? .failure(WZDFImportInputError.noSelection)
            }, corridor: bounds)
        } onCancellation: {
            awaitingSelection = false
        }
        .onChange(of: picker) { _, open in
            if !open && awaitingSelection {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(700))
                    if awaitingSelection && !picker {
                        awaitingSelection = false
                        store.selectionFailed(WZDFImportInputError.noSelection)
                    }
                }
            }
        }
    }

    private var mapSection: some View {
        Section("בסיס המפה") {
            if let map = store.map {
                Text("\(map.roads.count) מקטעי כביש ב־\(map.tileCount) אריחים")
                    .font(.subheadline)
                    .accessibilityIdentifier("local-road-count")
                Text("\(map.areas.count) שטחים ומבני מפה")
                    .font(.subheadline)
                    .accessibilityIdentifier("local-area-count")
                Text("הכיסוי מוגבל לאריחים שנשמרו בסביבת קו 381. הוראות הניווט מבוססות על בדיקות המסלול הקיימות.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if store.bundledMap {
                Label("מפת WZDF מותקנת עם האפליקציה", systemImage: "map")
                    .accessibilityIdentifier("bundled-wzdf")
            } else {
                Button(store.map == nil ? "ייבוא מפת WZDF" : "החלפת מפת WZDF", systemImage: "square.and.arrow.down") {
                    store.clearError()
                    awaitingSelection = true
                    picker = true
                }
                .accessibilityIdentifier("local-map-import")
                .disabled(store.busy || bounds == nil)
                Button("ייבוא מתיקיית הנתונים", systemImage: "folder") {
                    if let bounds { store.importFromInbox(corridor: bounds) }
                }
                .accessibilityIdentifier("local-map-inbox")
                .disabled(store.busy || bounds == nil)
            }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-test-wzdf-persistence"), let bounds,
               let fixture = Bundle.main.url(forResource: "ComponentTestRoads", withExtension: "zip") {
                Button("ייבוא קובץ ZIP סינתטי לבדיקה") {
                    store.received(.success(fixture), corridor: bounds)
                }
                .accessibilityIdentifier("local-map-test-zip")
                .disabled(store.busy)
            }
            if ProcessInfo.processInfo.arguments.contains("-test-wzdf-roads"), let bounds,
               let fixture = Bundle.main.url(forResource: "ComponentTestRoads", withExtension: "db") {
                Button("טעינת כבישי בדיקה סינתטיים") {
                    store.read(fixture, corridor: bounds, source: .fixture)
                }
                .accessibilityIdentifier("local-map-test-fixture")
                .disabled(store.busy)
            }
            #endif
            if let progress = store.progress {
                VStack(alignment: .leading, spacing: 5) {
                    if let fraction = progress.fraction {
                        ProgressView(progress.stage.rawValue, value: fraction)
                    } else {
                        ProgressView(progress.stage.rawValue)
                    }
                    if let tiles = progress.tiles, let total = progress.totalTiles {
                        Text("\(tiles) מתוך \(total) רשומות").font(.caption).monospacedDigit()
                    }
                }
                .accessibilityIdentifier("local-map-progress")
            }
            if let error = store.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("local-map-error")
            }
        }
    }
}
