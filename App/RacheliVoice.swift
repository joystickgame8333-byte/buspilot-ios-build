import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class RacheliVoice: NSObject, AVAudioPlayerDelegate {
    private(set) var catalog: RacheliCatalog?
    private(set) var isLoading = true
    private(set) var isPlaying = false
    private(set) var error: String?
    private let storage: URL
    private let audioQueue = DispatchQueue(label: "app.buspilot.racheli.audio")
    private var loaded = false
    private var playbackID = UUID()
    private var players: [AVAudioPlayer] = []
    private var current = 0
    private var onStart: (() -> Void)?
    private var onFailure: (() -> Void)?
    private var hasSession = false

    override init() {
        var name = "Racheli"
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-test-racheli") { name = "Racheli-Tests" }
        #endif
        storage = URL.applicationSupportDirectory.appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("recordings.plist")
        super.init()
    }

    func load() async {
        guard !loaded else { return }
        loaded = true
        let file = storage
        do {
            catalog = try await Task.detached(priority: .utility) {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-reset-racheli-test-store") {
                    try? FileManager.default.removeItem(at: file)
                }
                #endif
                return try RacheliStorage.load(from: file)
            }.value
        } catch {
            self.error = "לא ניתן לקרוא את ההקלטות השמורות."
        }
        isLoading = false
    }

    func importArchive(_ url: URL) async {
        guard !isLoading else { return }
        stop()
        isLoading = true
        error = nil
        defer { isLoading = false }
        let file = storage
        do {
            catalog = try await Task.detached(priority: .userInitiated) {
                let imported = try RacheliArchive.read(url)
                try RacheliStorage.save(imported, to: file)
                return imported
            }.value
        } catch {
            self.error = (error as? RacheliError ?? .invalidPack).errorDescription
        }
    }

    func play(_ clips: [RacheliClip], onStart: (() -> Void)? = nil, onFailure: (() -> Void)? = nil) {
        stop()
        error = nil
        guard !clips.isEmpty else { return }
        self.onStart = onStart
        self.onFailure = onFailure
        do {
            players = try clips.map(RacheliArchive.player)
        } catch {
            failed(fallback: true)
            return
        }
        let id = playbackID
        isPlaying = true
        hasSession = true
        audioQueue.async { [weak self] in
            let session = AVAudioSession.sharedInstance()
            let activated: Bool
            do {
                try session.setCategory(.playback, mode: .voicePrompt, options: .duckOthers)
                try session.setActive(true)
                activated = true
            } catch {
                activated = false
            }
            Task { @MainActor [weak self] in
                guard let self, self.playbackID == id else { return }
                guard activated, self.startCurrent() else { self.failed(fallback: true); return }
                self.onStart?()
                self.onStart = nil
            }
        }
    }

    func stop() {
        playbackID = UUID()
        for player in players { player.stop() }
        players = []
        current = 0
        isPlaying = false
        onStart = nil
        onFailure = nil
        if hasSession {
            audioQueue.async {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            hasSession = false
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let playerID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.players.indices.contains(self.current),
                  ObjectIdentifier(self.players[self.current]) == playerID else { return }
            guard flag else { self.failed(fallback: false); return }
            self.current += 1
            if self.current == self.players.count {
                self.stop()
            } else if !self.startCurrent() {
                self.failed(fallback: false)
            }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        audioPlayerDidFinishPlaying(player, successfully: false)
    }

    private func startCurrent() -> Bool {
        let player = players[current]
        player.delegate = self
        return player.play()
    }

    private func failed(fallback: Bool) {
        let callback = onFailure
        stop()
        error = RacheliError.playback.errorDescription
        if fallback { callback?() }
    }
}
