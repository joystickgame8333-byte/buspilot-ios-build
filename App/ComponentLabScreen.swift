import AVFoundation
import Observation
import SwiftUI
import UniformTypeIdentifiers
import UIKit

private enum LabComponent: Sendable {
    case cache, audio, dictionary, shield
}

struct ComponentLabScreen: View {
    let reference: [Point]
    @State private var model = ComponentLabModel()
    @State private var selected = LabComponent.cache
    @State private var picker = false
    @State private var focusRoute = false

    var body: some View {
        List {
            Section {
                Text("בחר קבצים בודדים לבדיקה מקומית. תוצאות המעבדה מופרדות ממסלול הקו ומהנחיות הנהיגה.")
                    .font(.footnote)
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-test-component-lab") {
                    Button("טעינת נתוני בדיקה סינתטיים") { model.demo() }.accessibilityIdentifier("lab-demo")
                }
                #endif
                if model.isBusy { ProgressView("הבדיקה מתבצעת…") }
                if let error = model.error { Label(error, systemImage: "exclamationmark.triangle") }
            }
            Section("מטמון אריחים") {
                pick("פתיחת tiles_nt.db", component: .cache, id: "lab-open-cache")
                if let audit = model.cache {
                    LabeledContent("רשומות", value: String(audit.rows)).accessibilityIdentifier("lab-rows")
                    LabeledContent("מעטפות שפוענחו", value: String(audit.decoded)).accessibilityIdentifier("lab-decoded")
                    LabeledContent("טבלאות היסטים שנבדקו", value: String(audit.directories))
                    LabeledContent("נקודות ניסוי ייחודיות", value: String(audit.points.count))
                        .accessibilityIdentifier("lab-cache-points")
                    if !audit.points.isEmpty {
                        ComponentLabMap(points: audit.points, reference: reference, focusRoute: focusRoute)
                            .frame(height: 250)
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                            .accessibilityIdentifier("lab-point-map")
                        Toggle("מיקוד בקו 381", isOn: $focusRoute)
                        Text("סגול: נקודות מהמטמון שסוגן אינו ידוע. טורקיז: תוואי GTFS הרשמי. התצוגה פועלת ללא רשת.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("שמע מקומי") {
                pick("בחירת קטעי TTS או MP3", component: .audio, id: "lab-open-audio")
                if !model.clips.isEmpty {
                    LabeledContent("קטעים שמוכנים לניגון", value: String(model.clips.count))
                        .accessibilityIdentifier("lab-audio-clips")
                    ForEach(Array(model.clips.enumerated()), id: \.element.id) { i, _ in
                        if model.clips.count > 1 {
                            HStack {
                                Text("קטע \(i + 1)")
                                Spacer()
                                Button("העבר למעלה", systemImage: "arrow.up") { model.raiseClip(i) }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                    .disabled(i == 0 || model.playing)
                            }
                        }
                    }
                    Button(model.playing ? "עצירה" : "ניגון לפי הסדר") {
                        if model.playing { model.stop() } else { model.play() }
                    }
                    .accessibilityIdentifier("lab-play")
                }
            }
            Section("תבניות והכוונה בעברית") {
                pick("פתיחת מילון עברי", component: .dictionary, id: "lab-open-dictionary")
                if let dict = model.dictionary {
                    LabeledContent("שורות מפתח וערך", value: String(dict.entries))
                        .accessibilityIdentifier("lab-dictionary-entries")
                    LabeledContent("מפתחות ייחודיים", value: String(dict.unique))
                    LabeledContent("מקומות להצבת ערכים", value: String(dict.stringSlots + dict.integerSlots))
                }
                Button("השמעת דוגמת BusPilot בעברית") { model.speakExample() }
            }
            Section("תצוגת שלט") {
                pick("בחירת קובץ PNG", component: .shield, id: "lab-open-shield")
                if let shield = model.shield {
                    Image(uiImage: UIImage(cgImage: shield))
                        .resizable().scaledToFit().frame(maxWidth: 100, maxHeight: 100)
                        .accessibilityLabel("השלט המקומי")
                        .accessibilityIdentifier("lab-shield")
                }
            }
        }
        .navigationTitle("מעבדת רכיבים")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picker, allowedContentTypes: selected == .shield ? [.png] : [.data],
                      allowsMultipleSelection: selected == .audio) { model.importFiles($0, as: selected) }
        .onDisappear { model.finish() }
    }

    private func pick(_ label: String, component: LabComponent, id: String) -> some View {
        Button(label) {
            selected = component
            picker = true
        }
        .disabled(model.isBusy)
        .accessibilityIdentifier(id)
    }
}

@MainActor
@Observable
private final class ComponentLabModel: NSObject, @preconcurrency AVAudioPlayerDelegate {
    private(set) var cache: CacheAudit?
    private(set) var dictionary: DictionaryAudit?
    private(set) var shield: CGImage?
    private(set) var clips = [LabAudioClip]()
    private(set) var error: String?
    private(set) var isBusy = false
    private(set) var playing = false
    private let voice = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var clipIndex = 0
    private var ownsAudioSession = false
    private var loading: Task<Void, Never>?

    override init() {
        super.init()
        voice.usesApplicationAudioSession = false
    }

    func importFiles(_ result: Result<[URL], any Error>, as component: LabComponent) {
        guard case .success(let urls) = result, let first = urls.first else { return }
        load {
            switch component {
            case .cache: return .cache(try LabLocalFile.cache(first))
            case .dictionary: return .dictionary(try LabLocalFile.dictionary(first))
            case .shield: return .shield(try LabLocalFile.shield(first))
            case .audio:
                guard urls.count <= 6 else { throw LabInputError.excessiveSize }
                return .audio(try urls.map(LabAudioClip.init(localFile:)))
            }
        }
    }

    private enum Inspection: @unchecked Sendable {
        case cache(CacheAudit), dictionary(DictionaryAudit), shield(CGImage), audio([LabAudioClip])
    }

    private func load(_ operation: @escaping @Sendable () throws -> Inspection) {
        guard !isBusy else { return }
        isBusy = true
        error = nil
        stop()
        let worker = Task.detached(priority: .userInitiated, operation: operation)
        loading = Task { [weak self] in
            await withTaskCancellationHandler {
                do {
                    let data = try await worker.value
                    try Task.checkCancellation()
                    guard let self else { return }
                    switch data {
                    case .cache(let value): self.cache = value
                    case .dictionary(let value): self.dictionary = value
                    case .shield(let value): self.shield = value
                    case .audio(let values):
                        for value in values { _ = try value.makePlayer() }
                        self.clips = values
                    }
                    self.isBusy = false
                } catch is CancellationError {
                    self?.isBusy = false
                } catch {
                    self?.error = (error as? LabInputError)?.errorDescription ?? "הקובץ לא עבר את הבדיקה."
                    self?.isBusy = false
                }
            } onCancel: {
                worker.cancel()
            }
        }
    }

    #if DEBUG
    func demo() {
        guard let url = Bundle.main.url(forResource: "ComponentTestCache", withExtension: "db"),
              let words = Bundle.main.url(forResource: "ComponentTestDictionary", withExtension: "txt"),
              let image = Bundle.main.url(forResource: "ComponentTestShield", withExtension: "png"),
              let sound = Bundle.main.url(forResource: "ComponentTestTone", withExtension: "mp3") else { return }
        do {
            cache = try LabLocalFile.cache(Data(contentsOf: url))
            dictionary = try DictionaryAudit(Data(contentsOf: words))
            shield = try LabLocalFile.shield(Data(contentsOf: image))
            let clip = LabAudioClip(testTone: try Data(contentsOf: sound))
            _ = try clip.makePlayer()
            clips = [clip]
        } catch { self.error = "נתוני הבדיקה לא נטענו." }
    }
    #endif

    func raiseClip(_ index: Int) {
        guard !playing, index > 0, clips.indices.contains(index) else { return }
        clips.swapAt(index, index - 1)
    }

    func play() {
        stop()
        clipIndex = 0
        advance()
    }

    func stop() {
        player?.stop()
        player = nil
        playing = false
        voice.stopSpeaking(at: .immediate)
        if ownsAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ownsAudioSession = false
        }
    }

    func finish() {
        stop()
        loading?.cancel()
    }

    func speakExample() {
        stop()
        guard let selected = AVSpeechSynthesisVoice(language: "he-IL") else {
            error = "קול עברי לא זמין במכשיר."
            return
        }
        let distance = 180, exit = 2
        let utterance = AVSpeechUtterance(string: "בעוד \(distance) מטרים, בכיכר, צא ביציאה מספר \(exit).")
        utterance.voice = selected
        voice.speak(utterance)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard self.player === player else { return }
        if flag {
            clipIndex += 1
            advance()
        } else {
            stop()
            error = "ניגון הקטע הופסק."
        }
    }

    private func advance() {
        guard clips.indices.contains(clipIndex) else { stop(); return }
        do {
            let next = try clips[clipIndex].makePlayer()
            next.delegate = self
            if !ownsAudioSession {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default)
                try session.setActive(true)
                ownsAudioSession = true
            }
            player = next
            playing = next.play()
            if !playing { throw LabInputError.invalidAudio }
        } catch {
            stop()
            self.error = "לא ניתן לנגן את קטע השמע."
        }
    }
}
