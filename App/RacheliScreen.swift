import SwiftUI
import UniformTypeIdentifiers

struct RacheliScreen: View {
    let voice: RacheliVoice
    @State private var choosingArchive = false
    @State private var category = RacheliCategory.turn
    @State private var lastPreview: String?

    var body: some View {
        List {
            Section {
                if voice.isLoading {
                    ProgressView("טוען הקלטות…")
                }
                if let catalog = voice.catalog {
                    Text("\(catalog.clips.count) הקלטות במכשיר")
                        .accessibilityIdentifier("racheli-count")
                    Button(voice.isPlaying ? "עצירת ההשמעה" : "בדיקת הקלטת Racheli המקורית",
                           systemImage: voice.isPlaying ? "stop.fill" : "play.fill") {
                        if voice.isPlaying {
                            voice.stop()
                        } else {
                            let sample = catalog.playlist(text: "פנה ימינה")?.first
                                ?? catalog.clips.first { $0.category == .turn }
                                ?? catalog.clips.first
                            if let sample { preview(sample) }
                        }
                    }
                    .accessibilityIdentifier(voice.isPlaying ? "racheli-stop" : "racheli-play")
                    if let lastPreview {
                        LabeledContent("הקלטה אחרונה", value: lastPreview)
                            .accessibilityIdentifier("racheli-previewed")
                    }
                    Text("בנסיעה מדומה, הקלטה תואמת תושמע אוטומטית. להנחיה ללא הקלטה תואמת יושמע קול iOS מסונתז.")
                        .font(.footnote)
                } else {
                    Text("בחר פעם אחת את Library.zip או את ארכיון ההקלטות של Racheli. ההקלטות יישמרו במכשיר לשימוש חוזר.")
                        .font(.footnote)
                }
                Button(voice.catalog == nil ? "ייבוא ארכיון Racheli" : "החלפת ארכיון Racheli",
                       systemImage: "square.and.arrow.down") {
                    choosingArchive = true
                }
                .disabled(voice.isLoading)
                .accessibilityIdentifier("racheli-import")
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-test-racheli"),
                   let fixture = Bundle.main.url(forResource: "ComponentTestRacheli", withExtension: "zip") {
                    Button("טעינת נתוני שמע לבדיקה סינתטית") { Task { await voice.importArchive(fixture) } }
                        .disabled(voice.isLoading)
                        .accessibilityIdentifier("racheli-fixture")
                }
                #endif
                if let error = voice.error { Label(error, systemImage: "exclamationmark.triangle") }
            }
            if let catalog = voice.catalog {
                Section {
                    Picker("סוג ההקלטה", selection: $category) {
                        ForEach(RacheliCategory.allCases, id: \.self) { group in
                            Text("\(group.title) (\(catalog.clips.filter { $0.category == group }.count))").tag(group)
                        }
                    }
                    .accessibilityIdentifier("racheli-category")
                    ForEach(catalog.clips.filter { $0.category == category }) { clip in
                        Button(clip.phrase, systemImage: "play.circle") { preview(clip) }
                    }
                }
            }
        }
        .navigationTitle("קול Racheli")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $choosingArchive, allowedContentTypes: [.zip]) { result in
            if case .success(let url) = result { Task { await voice.importArchive(url) } }
        }
        .onDisappear { voice.stop() }
    }

    private func preview(_ clip: RacheliClip) {
        voice.play([clip], onStart: { lastPreview = clip.phrase })
    }
}
