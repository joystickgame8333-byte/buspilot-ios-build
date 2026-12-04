import AVFoundation
import Foundation
import ZIPFoundation

enum RacheliArchive {
    private static let maxZipBytes = 128 * 1024 * 1024

    static func read(_ url: URL) throws -> RacheliCatalog {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey, .isRegularFileKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, (1...maxZipBytes).contains(size)
        else { throw RacheliError.invalidPack }
        let archive = try Archive(url: url, accessMode: .read)
        var entries: [String: Entry] = [:]
        for entry in archive where entry.type != .directory {
            try Task.checkCancellation()
            let path = entry.path
            guard path == RacheliIndex.databasePath || path.hasPrefix(RacheliIndex.clipPath) else { continue }
            guard entry.type == .file, entries.updateValue(entry, forKey: path) == nil,
                  entries.count <= RacheliCatalog.clipLimit + 1 else { throw RacheliError.invalidPack }
        }
        guard let index = entries[RacheliIndex.databasePath] else { throw RacheliError.invalidPack }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let database = temporary.appendingPathComponent("tts.db")
        try bytes(index, from: archive, limit: 1024 * 1024)
            .write(to: database, options: [.atomic, .completeFileProtection])
        let list = try RacheliIndex.read(database)
        guard list.count + 1 == entries.count else { throw RacheliError.invalidPack }

        var remaining = RacheliCatalog.packByteLimit
        var clips: [RacheliClip] = []
        for (phrase, path) in list {
            try Task.checkCancellation()
            guard let entry = entries[path] else { throw RacheliError.invalidPack }
            let data = try bytes(entry, from: archive, limit: min(remaining, RacheliCatalog.clipByteLimit))
            remaining -= data.count
            let clip = RacheliClip(phrase: phrase, bytes: data)
            _ = try player(for: clip)
            clips.append(clip)
        }
        return try RacheliCatalog(clips)
    }

    static func player(for clip: RacheliClip) throws -> AVAudioPlayer {
        guard let player = try? AVAudioPlayer(data: clip.bytes, fileTypeHint: AVFileType.mp3.rawValue),
              player.duration.isFinite, (0.02...40).contains(player.duration)
        else { throw RacheliError.invalidRecording }
        return player
    }

    private static func bytes(_ entry: Entry, from archive: Archive, limit: Int) throws -> Data {
        guard entry.uncompressedSize > 0, entry.uncompressedSize <= UInt64(limit) else {
            throw RacheliError.invalidPack
        }
        var data = Data()
        let checksum = try archive.extract(entry) { chunk in
            try Task.checkCancellation()
            guard chunk.count <= limit - data.count else { throw RacheliError.invalidPack }
            data.append(chunk)
        }
        guard checksum == entry.checksum, UInt64(data.count) == entry.uncompressedSize else {
            throw RacheliError.invalidPack
        }
        return data
    }
}

enum RacheliStorage {
    static func load(from url: URL) throws -> RacheliCatalog? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let bytes = try LabLocalFile.read(url, limit: RacheliCatalog.packByteLimit + 2 * 1024 * 1024)
        return try RacheliCatalog(PropertyListDecoder().decode([RacheliClip].self, from: bytes))
    }

    static func save(_ catalog: RacheliCatalog, to url: URL) throws {
        var directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(catalog.clips).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
