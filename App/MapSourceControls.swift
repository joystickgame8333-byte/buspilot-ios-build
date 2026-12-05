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
                Text("הכיסוי תלוי באריחים הזמינים במסד המקומי. ניתן לעיין בכיסוי דרך תפריט המפה.")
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

private struct BundledMapInventory: Decodable {
    struct Place: Decodable, Identifiable {
        let name: String
        let latitude: Double
        let longitude: Double
        let detail: Int
        let center: Bool
        var id: String { name }
    }

    let records: Int
    let levels: [String: Int]
    let places: [Place]

    static let local: Self? = {
        guard let url = Bundle.main.url(forResource: "BusPilotMapInventory", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }()
}

struct MapCities: View {
    let select: (Point) -> Void

    var body: some View {
        List {
            if let inventory = BundledMapInventory.local {
                Section("ערים") {
                    ForEach(inventory.places) { city in
                        Button {
                            select(Point(lat: city.latitude, lon: city.longitude))
                        } label: {
                            VStack(alignment: .leading) {
                                Text(city.name)
                                Text(city.detail == 0 ? "אין אריחי פירוט בסביבה" :
                                     "אריחי פירוט בסביבה: \(city.detail)/25 · \(city.center ? "המרכז מכוסה" : "המרכז חסר")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("אבחון מסד WZDF") {
                    Text("\(inventory.records) רשומות")
                    ForEach(inventory.levels.keys.sorted(), id: \.self) { level in
                        Text("רמה \(level): \(inventory.levels[level, default: 0]) אריחים במבנה מזוהה")
                    }
                    Text("בדיקת הערים סופרת אריחי פירוט ליד נקודת הייחוס, מתוך רשת של 25 אריחים.")
                        .font(.caption)
                }
            } else {
                Text("דוח כיסוי מקומי אינו זמין")
            }
        }
        .navigationTitle("ערים וכיסוי מפה")
    }
}
