import Foundation
import Observation

@MainActor
@Observable
final class LocalRoadMaps {
    private(set) var map: WZDFRoadMap?
    private(set) var error: String?
    private(set) var progress: WZDFImportProgress?
    var busy: Bool { progress != nil }
    var isActive: Bool { map != nil }
    private(set) var bundledMap = false
    private(set) var revision = 0
    private var loaded = false
    private let folder: URL
    private let inbox = URL.documentsDirectory.appendingPathComponent("MapImport", isDirectory: true)

    init() {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        let testStore = args.contains("-test-wzdf-persistence") || args.contains("-test-wzdf-bundled")
            || args.contains("-test-fixed-route")
        #else
        let testStore = false
        #endif
        folder = URL.applicationSupportDirectory
            .appendingPathComponent(testStore ? "LocalRoadMaps-Test" : "LocalRoadMaps", isDirectory: true)
    }

    func load(corridor: WZDFBounds?) async {
        guard !loaded else { return }
        loaded = true
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-reset-wzdf-persistence") {
            try? FileManager.default.removeItem(at: folder)
        } else if ProcessInfo.processInfo.arguments.contains("-test-wzdf-roads") { return }
        #endif
        let folder = self.folder
        let bundled = Self.bundledDatabase
        bundledMap = bundled != nil
        progress = WZDFImportProgress(.restoring, nil)
        let (updates, continuation) = AsyncStream.makeStream(of: WZDFImportProgress.self, bufferingPolicy: .bufferingNewest(1))
        let updateUI = Task { [weak self] in
            for await value in updates { self?.progress = value }
        }
        defer { updateUI.cancel(); progress = nil }
        do {
            let started = try await Task.detached(priority: .userInitiated) {
                defer { continuation.finish() }
                guard let bundled, let corridor else {
                    return (try WZDFMapImport.load(from: folder), nil as String?)
                }
                let marker = folder.appendingPathComponent("bundle-revision.txt")
                do {
                    if (try? String(contentsOf: marker, encoding: .utf8)) == bundled.revision,
                       let restored = try? WZDFMapImport.load(from: folder) {
                        return (restored, nil as String?)
                    }
                    let imported = try WZDFMapImport.run(bundled.url, corridor: corridor, saveTo: folder) {
                        continuation.yield($0)
                    }
                    try Data(bundled.revision.utf8).write(to: marker, options: .atomic)
                    return (imported, nil as String?)
                } catch {
                    return (try? WZDFMapImport.load(from: folder), error.localizedDescription)
                }
            }.value
            await updateUI.value
            map = started.0
            error = started.1
            revision += 1
        } catch {
            await updateUI.value
            self.error = error.localizedDescription
        }
    }

    var viewportDatabase: URL? {
        guard bundledMap else { return nil }
        return Bundle.main.url(forResource: "tiles_nt", withExtension: "db")
    }

    private static var bundledDatabase: (url: URL, revision: String)? {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-test-fixed-route"),
           let fixture = Bundle.main.url(forResource: "ComponentTestFixed", withExtension: "db") {
            return (fixture, "fixture-fixed-06")
        }
        if ProcessInfo.processInfo.arguments.contains("-test-wzdf-bundled"),
           let fixture = Bundle.main.url(forResource: "ComponentTestRoads", withExtension: "db") {
            return (fixture, "fixture-05")
        }
        #endif
        guard let cache = Bundle.main.url(forResource: "tiles_nt", withExtension: "db"),
              let revisionFile = Bundle.main.url(forResource: "BusPilotWZDFIndex", withExtension: "txt"),
              let identifier = try? String(contentsOf: revisionFile, encoding: .utf8) else { return nil }
        return (cache, "map-v4:" + identifier)
    }

    func received(_ result: Result<URL, any Error>, corridor: WZDFBounds) {
        switch result {
        case .success(let url): read(url, corridor: corridor, source: .picker)
        case .failure(let error): selectionFailed(error)
        }
    }

    func selectionFailed(_ error: any Error) {
        self.error = WZDFImportFailure(stage: .selection, error: error).localizedDescription
    }

    func clearError() { error = nil }

    func importFromInbox(corridor: WZDFBounds) {
        guard !busy else { return }
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let files = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isRegularFileKey])
            let sources = files.filter { ["tiles_nt.db", "tiles_nt.zip"].contains($0.lastPathComponent.lowercased()) }
            guard let source = sources.first else { throw WZDFImportInputError.inboxEmpty }
            guard sources.count == 1 else { throw WZDFImportInputError.inboxMultiple }
            read(source, corridor: corridor, source: .inbox)
        } catch {
            selectionFailed(error)
        }
    }

    enum Source {
        case picker, inbox
        #if DEBUG
        case fixture
        #endif
    }

    func read(_ url: URL, corridor: WZDFBounds, source: Source) {
        guard !busy else { return }
        error = nil
        progress = WZDFImportProgress(.copying, nil)
        let external = source == .picker
        // Acquire the provider grant in the picker callback. A local or copied URL may not need a grant.
        let scoped = external && url.startAccessingSecurityScopedResource()
        let saveTo: URL?
        #if DEBUG
        saveTo = source == .fixture ? nil : folder
        #else
        saveTo = folder
        #endif
        let (updates, continuation) = AsyncStream.makeStream(of: WZDFImportProgress.self, bufferingPolicy: .bufferingNewest(1))
        let updateUI = Task { [weak self] in
            for await value in updates { self?.progress = value }
        }

        Task {
            defer {
                updateUI.cancel()
                progress = nil
            }
            do {
                let imported = try await Task.detached(priority: .userInitiated) {
                    defer {
                        if scoped { url.stopAccessingSecurityScopedResource() }
                        continuation.finish()
                    }
                    return try WZDFMapImport.run(url, corridor: corridor, saveTo: saveTo, coordinate: external) {
                        continuation.yield($0)
                    }
                }.value
                await updateUI.value
                map = imported
                revision += 1
            } catch {
                await updateUI.value
                self.error = error.localizedDescription
            }
        }
    }
}
