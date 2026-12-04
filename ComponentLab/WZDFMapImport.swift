import Foundation
import ZIPFoundation

enum WZDFImportStage: String, Sendable {
    case selection = "בחירת קובץ"
    case copying = "קריאת הקובץ"
    case unpacking = "חילוץ מסד הנתונים מה־ZIP"
    case decoding = "פענוח אריחי WZDF"
    case saving = "שמירת המפה במכשיר"
    case restoring = "פתיחת המפה השמורה"
}

struct WZDFImportProgress: Sendable {
    let stage: WZDFImportStage
    let fraction: Double?
    let tiles: Int?
    let totalTiles: Int?

    init(_ stage: WZDFImportStage, _ fraction: Double?, tiles: Int? = nil, totalTiles: Int? = nil) {
        self.stage = stage
        self.fraction = fraction
        self.tiles = tiles
        self.totalTiles = totalTiles
    }
}

struct WZDFImportFailure: LocalizedError {
    let stage: WZDFImportStage
    let error: any Error

    var errorDescription: String? {
        let cause = error as NSError
        return "\(stage.rawValue): \(cause.localizedDescription) [\(cause.domain):\(cause.code)]"
    }
}

enum WZDFImportInputError: LocalizedError {
    case extensionMismatch, emptyFile, tooLarge(Int), badSQLiteHeader
    case missingArchiveDatabase, ambiguousArchiveDatabase, invalidArchiveDatabase, inboxEmpty, inboxMultiple, noSelection

    var errorDescription: String? {
        switch self {
        case .extensionMismatch: "יש לבחור קובץ DB, SQLite או ZIP."
        case .emptyFile: "הקובץ ריק."
        case .tooLarge(let bytes): "גודל הקובץ חורג מהמגבלה של \(bytes / (1024 * 1024)) MB."
        case .badSQLiteHeader: "הקובץ אינו מסד SQLite תקין. נדרש הקובץ tiles_nt.db."
        case .missingArchiveDatabase: "לא נמצא tiles_nt.db בארכיון."
        case .ambiguousArchiveDatabase: "נמצאו כמה עותקים של tiles_nt.db בארכיון."
        case .invalidArchiveDatabase: "קובץ מסד הנתונים בארכיון פגום או שאינו קובץ רגיל."
        case .inboxEmpty: "לא נמצא tiles_nt.db או tiles_nt.zip בתיקייה Documents/MapImport."
        case .inboxMultiple: "יש להשאיר בתיקייה Documents/MapImport רק קובץ DB או ZIP אחד."
        case .noSelection: "בורר הקבצים לא העביר קובץ. אפשר להשתמש בתיקיית הייבוא המקומית."
        }
    }
}

enum WZDFMapImport {
    static let storeName = "roads-v1.plist"
    private static let zipLimit = 128 * 1024 * 1024
    private static let signature = Data("SQLite format 3\0".utf8)

    static func run(_ source: URL, corridor: WZDFBounds, saveTo folder: URL?,
                    coordinate: Bool = false, progress: @escaping (WZDFImportProgress) -> Void = { _ in }) throws -> WZDFRoadMap {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var stage = WZDFImportStage.copying
        do {
            let ext = source.pathExtension.lowercased()
            guard ["db", "sqlite", "sqlite3", "zip"].contains(ext) else { throw WZDFImportInputError.extensionMismatch }
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let database = work.appendingPathComponent("tiles_nt.db")
            let input = ext == "zip" ? work.appendingPathComponent("import.zip") : database
            progress(WZDFImportProgress(.copying, nil))
            try coordinatedCopy(source, to: input, limit: ext == "zip" ? zipLimit : CacheDatabase.fileLimit,
                                coordinate: coordinate, progress: progress)
            if ext == "zip" {
                stage = .unpacking
                progress(WZDFImportProgress(.unpacking, 0.36))
                try extractDatabase(input, to: database, progress: progress)
            }
            stage = .decoding
            let handle = try FileHandle(forReadingFrom: database)
            let header = try handle.read(upToCount: signature.count)
            try handle.close()
            guard header == signature else { throw WZDFImportInputError.badSQLiteHeader }
            let map = try WZDFRoadMap.read(database, corridor: corridor) { done, total in
                progress(WZDFImportProgress(.decoding, 0.54 + 0.38 * Double(done) / Double(total),
                                            tiles: done, totalTiles: total))
            }
            if let folder {
                stage = .saving
                progress(WZDFImportProgress(.saving, 0.96))
                try save(map, to: folder)
            }
            progress(WZDFImportProgress(stage, 1))
            return map
        } catch {
            throw WZDFImportFailure(stage: stage, error: error)
        }
    }

    static func load(from folder: URL) throws -> WZDFRoadMap? {
        let file = folder.appendingPathComponent(storeName)
        do {
            let values = try file.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values.fileSize, (1...CacheDatabase.fileLimit).contains(size) else {
                throw WZDFImportInputError.tooLarge(CacheDatabase.fileLimit)
            }
            return try PropertyListDecoder().decode(WZDFRoadMap.self, from: Data(contentsOf: file))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
                && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return nil
        } catch {
            throw WZDFImportFailure(stage: .restoring, error: error)
        }
    }

    private static func save(_ map: WZDFRoadMap, to folder: URL) throws {
        var directory = folder
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if canImport(Darwin)
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        // Host virtualization may not support this metadata on the guest directory.
        try? directory.setResourceValues(options)
        #endif
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(map)
        guard bytes.count <= CacheDatabase.fileLimit else { throw WZDFImportInputError.tooLarge(CacheDatabase.fileLimit) }
        try bytes.write(to: directory.appendingPathComponent(storeName), options: .atomic)
    }

    private static func coordinatedCopy(_ source: URL, to target: URL, limit: Int, coordinate: Bool,
                                        progress: @escaping (WZDFImportProgress) -> Void) throws {
        #if canImport(Darwin)
        if coordinate {
            var coordinationError: NSError?
            var result: Result<Void, Error>?
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinationError) { resolved in
                result = Result { try copy(resolved, to: target, limit: limit, progress: progress) }
            }
            if let result { return try result.get() }
            do {
                try copy(source, to: target, limit: limit, progress: progress)
            } catch {
                if let coordinationError {
                    let direct = error as NSError
                    let policy = "\(coordinationError.localizedDescription) [\(coordinationError.domain):\(coordinationError.code)]"
                    throw NSError(domain: direct.domain, code: direct.code, userInfo: [
                        NSLocalizedDescriptionKey: "\(direct.localizedDescription) • תיאום הקובץ: \(policy)"
                    ])
                }
                throw error
            }
            return
        }
        #endif
        try copy(source, to: target, limit: limit, progress: progress)
    }

    private static func copy(_ source: URL, to target: URL, limit: Int,
                             progress: (WZDFImportProgress) -> Void) throws {
        let total = (try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        if let total, total > limit { throw WZDFImportInputError.tooLarge(limit) }
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let writer = try newFile(at: target)
        defer { try? writer.close() }
        var bytes = 0
        while let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= limit - bytes else { throw WZDFImportInputError.tooLarge(limit) }
            try writer.write(contentsOf: chunk)
            bytes += chunk.count
            if let total, total > 0 {
                progress(WZDFImportProgress(.copying, 0.04 + 0.29 * min(1, Double(bytes) / Double(total))))
            }
        }
        guard bytes > 0 else { throw WZDFImportInputError.emptyFile }
    }

    private static func extractDatabase(_ zip: URL, to database: URL, progress: (WZDFImportProgress) -> Void) throws {
        let archive = try Archive(url: zip, accessMode: .read)
        var match: Entry?
        for entry in archive {
            try Task.checkCancellation()
            let name = entry.path.split(separator: "/").last?.lowercased()
            guard name == "tiles_nt.db", !entry.path.hasPrefix("__MACOSX/") else { continue }
            guard match == nil else { throw WZDFImportInputError.ambiguousArchiveDatabase }
            guard entry.type == .file, entry.uncompressedSize > 0 else { throw WZDFImportInputError.invalidArchiveDatabase }
            match = entry
        }
        guard let entry = match else { throw WZDFImportInputError.missingArchiveDatabase }
        guard entry.uncompressedSize <= CacheDatabase.fileLimit else {
            throw WZDFImportInputError.tooLarge(CacheDatabase.fileLimit)
        }
        let writer = try newFile(at: database)
        defer { try? writer.close() }
        var written: UInt64 = 0
        let checksum = try archive.extract(entry, bufferSize: 256 * 1024) { chunk in
            try Task.checkCancellation()
            guard UInt64(chunk.count) <= entry.uncompressedSize - written else {
                throw WZDFImportInputError.invalidArchiveDatabase
            }
            try writer.write(contentsOf: chunk)
            written += UInt64(chunk.count)
            progress(WZDFImportProgress(.unpacking, 0.36 + 0.16 * Double(written) / Double(entry.uncompressedSize)))
        }
        guard written == entry.uncompressedSize, checksum == entry.checksum else {
            throw WZDFImportInputError.invalidArchiveDatabase
        }
    }

    private static func newFile(at url: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try FileHandle(forWritingTo: url)
    }
}
