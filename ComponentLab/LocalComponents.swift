import AVFoundation
import Foundation
import ImageIO

enum LabLocalFile {
    static func read(_ url: URL, limit: Int) throws -> Data {
        let permission = url.startAccessingSecurityScopedResource()
        defer { if permission { url.stopAccessingSecurityScopedResource() } }
        let options = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard options.isRegularFile == true, options.isSymbolicLink != true else { throw LabInputError.unexpectedFile }
        guard let fileSize = options.fileSize, fileSize <= limit else { throw LabInputError.excessiveSize }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var result = Data()
        while let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - result.count)), !chunk.isEmpty {
            try Task.checkCancellation()
            result.append(chunk)
            if result.count > limit { throw LabInputError.excessiveSize }
        }
        return result
    }

    static func cache(_ url: URL) throws -> CacheAudit {
        guard url.lastPathComponent.lowercased() == "tiles_nt.db" else { throw LabInputError.unexpectedFile }
        let data = try read(url, limit: CacheDatabase.fileLimit)
        return try cache(data)
    }

    static func cache(_ data: Data) throws -> CacheAudit {
        try withCacheDatabase(data, operation: CacheDatabase.inspect)
    }

    static func withCacheDatabase<Result>(_ data: Data, operation: (URL) throws -> Result) throws -> Result {
        guard data.prefix(16) == Data("SQLite format 3\0".utf8) else { throw LabInputError.invalidCache }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("tiles_nt.db")
        #if os(iOS)
        try data.write(to: database, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: database, options: .atomic)
        #endif
        return try operation(database)
    }

    static func dictionary(_ url: URL) throws -> DictionaryAudit {
        guard ["lang.heb_tts", "lang.heb_tts_v2"].contains(url.lastPathComponent.lowercased())
        else { throw LabInputError.unexpectedFile }
        return try DictionaryAudit(read(url, limit: 1_000_000))
    }

    static func shield(_ url: URL) throws -> CGImage {
        guard url.pathExtension.lowercased() == "png" else { throw LabInputError.unexpectedFile }
        return try shield(read(url, limit: 1_000_000))
    }

    static func shield(_ data: Data) throws -> CGImage {
        guard data.prefix(8) == Data([137, 80, 78, 71, 13, 10, 26, 10]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = props[kCGImagePropertyPixelWidth as String] as? Int,
              let height = props[kCGImagePropertyPixelHeight as String] as? Int,
              (1...512).contains(width), (1...512).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { throw LabInputError.invalidPNG }
        return image
    }
}

struct DictionaryAudit: Sendable {
    let entries: Int
    let unique: Int
    let stringSlots: Int
    let integerSlots: Int

    init(_ data: Data) throws {
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw LabInputError.invalidText
        }
        var names = Set<String>()
        var count = 0, strings = 0, integers = 0
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), !trimmed.hasPrefix(";"), !trimmed.hasPrefix("//"),
                  let mark = trimmed.firstIndex(of: "=") else { continue }
            let name = trimmed[..<mark].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            count += 1
            names.insert(name)
            let value = trimmed[trimmed.index(after: mark)...]
            var iterator = value.makeIterator()
            while let item = iterator.next() {
                guard item == "%", let next = iterator.next() else { continue }
                if next == "s" { strings += 1 }
                if next == "d" { integers += 1 }
            }
        }
        guard count > 0 else { throw LabInputError.invalidText }
        entries = count
        unique = names.count
        stringSlots = strings
        integerSlots = integers
    }
}

struct LabAudioClip: Identifiable, Sendable {
    let id = UUID()
    let data: Data

    init(localFile: URL) throws {
        guard ["mp3", "tts"].contains(localFile.pathExtension.lowercased()) else {
            throw LabInputError.unexpectedFile
        }
        data = try LabLocalFile.read(localFile, limit: 2_000_000)
    }

    init(testTone data: Data) { self.data = data }

    func makePlayer() throws -> AVAudioPlayer {
        let player = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.mp3.rawValue)
        guard player.duration.isFinite, (0.02...40).contains(player.duration), player.prepareToPlay()
        else { throw LabInputError.invalidAudio }
        return player
    }
}
